import AppKit
import Sparkle
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let store = UsageStore()
    private let notificationManager = GaugeletNotificationManager()
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let popover = NSPopover()
    private let updaterController = SPUStandardUpdaterController(
        startingUpdater: GaugeletSparkleConfiguration.isReleaseConfigured(
            infoDictionary: Bundle.main.infoDictionary
        ),
        updaterDelegate: nil,
        userDriverDelegate: nil
    )

    private var hoverResponder: StatusHoverResponder?
    private var openWorkItem: DispatchWorkItem?
    private var closeWorkItem: DispatchWorkItem?
    private var refreshTimer: Timer?
    private var statusAppearanceObservation: NSKeyValueObservation?
    private var qaWindow: NSWindow?
    private var isPinned = false
    private let powerSourceMonitor = PowerSourceMonitor()
    private var energyPolicy: GaugeletEnergyPolicy = .default
    private var appliedStatusPresentation: StatusItemPresentation?

    func applicationDidFinishLaunching(_ notification: Notification) {
        qaLog("applicationDidFinishLaunching")
        GaugeletSystemIcon.clearLegacyFinderOverride()
        configureStatusItem()
        configurePopover()

        store.onStatusPresentationChange = { [weak self] in
            self?.updateStatusItem()
            // Snapshot publishes (including the first live fetch) can introduce an
            // upcoming reset; Demo disables automatic refresh entirely.
            self?.scheduleRefreshTimer()
        }
        store.onNotificationPreferenceChanged = { [weak self] enabled in
            self?.notificationPreferenceChanged(enabled)
        }
        store.onUsageAlert = { [weak self] alert in
            self?.deliverUsageAlert(alert)
        }
        updateStatusItem()
        store.refresh()
        powerSourceMonitor.start { [weak self] policy in
            self?.applyEnergyPolicy(policy)
        }

        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil)

        if ProcessInfo.processInfo.environment["GAUGELET_OPEN_ON_LAUNCH"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                self?.showQAPreviewWindow()
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        openWorkItem?.cancel()
        closeWorkItem?.cancel()
        refreshTimer?.invalidate()
        powerSourceMonitor.stop()
        statusAppearanceObservation?.invalidate()
        store.cancelRefresh()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    private func configureStatusItem() {
        guard let button = statusItem.button else { return }
        button.image = GaugeletAppIcon.menuBarImage(
            for: store.iconStyle,
            mode: .loading,
            isDark: isStatusBarDark(button)
        )
        button.imagePosition = .imageLeading
        button.imageScaling = .scaleProportionallyDown
        button.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        button.target = self
        button.action = #selector(statusItemPressed(_:))
        button.sendAction(on: [.leftMouseUp])
        button.toolTip = "Gaugelet — ChatGPT plan usage"

        let responder = StatusHoverResponder(
            onEntered: { [weak self] in self?.statusItemEntered() },
            onExited: { [weak self] in self?.statusItemExited() }
        )
        let trackingArea = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: responder,
            userInfo: nil
        )
        button.addTrackingArea(trackingArea)
        hoverResponder = responder
        statusAppearanceObservation = button.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.updateStatusItem()
            }
        }
        qaLog("status item configured")
    }

    private func configurePopover() {
        let rootView = UsagePopoverRoot(
            store: store,
            onHoverChanged: { [weak self] isHovering in
                self?.popoverHoverChanged(isHovering)
            },
            onCheckForUpdates: { [weak self] in
                self?.checkForUpdates()
            },
            usesStandaloneGlass: false
        )

        popover.behavior = .transient
        popover.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        popover.delegate = self
        popover.contentSize = NSSize(width: 336, height: 420)
        let hostingController = NSHostingController(rootView: rootView)
        hostingController.sizingOptions = [.preferredContentSize]
        hostingController.view.wantsLayer = true
        hostingController.view.layer?.backgroundColor = NSColor.clear.cgColor
        popover.contentViewController = hostingController
    }

    private func updateStatusItem() {
        guard let button = statusItem.button else { return }
        let isDark = isStatusBarDark(button)
        let state = store.menuBarUsageState
        let iconState = GaugeletMenuBarPresentation.iconState(for: state, pinnedID: store.pinnedLimitID)
        let titleBody = GaugeletMenuBarStatus.title(
            chatgpt: store.state,
            cursor: store.cursorState,
            cursorEnabled: store.cursorUsageEnabled,
            showPercentage: store.showPercentageInMenuBar
        )
        let title = titleBody.isEmpty ? "" : "  \(titleBody)"
        let tip = GaugeletMenuBarStatus.toolTip(
            chatgpt: store.state,
            cursor: store.cursorState,
            cursorEnabled: store.cursorUsageEnabled
        )
        let presentation = StatusItemPresentation(
            title: title,
            toolTip: tip,
            iconMode: iconState.mode,
            percent: iconState.percent,
            isDark: isDark,
            iconStyle: store.iconStyle
        )
        // Assigning title/image every tick forces NSStatusItem replicant redraws.
        guard appliedStatusPresentation != presentation else { return }
        appliedStatusPresentation = presentation

        button.image = GaugeletAppIcon.menuBarImage(
            for: presentation.iconStyle,
            mode: presentation.iconMode,
            percent: presentation.percent,
            isDark: presentation.isDark
        )
        button.title = presentation.title
        button.toolTip = presentation.toolTip
        button.setAccessibilityLabel(presentation.toolTip)
    }

    private func applyEnergyPolicy(_ policy: GaugeletEnergyPolicy) {
        let shouldReschedule = refreshTimer == nil || policy != energyPolicy
        energyPolicy = policy
        if shouldReschedule {
            scheduleRefreshTimer()
        }
        qaLog(
            "energy policy \(policy.mode.rawValue) timer=\(Int(policy.timerInterval))s refresh=\(Int(policy.backgroundRefreshInterval))s batteryInstalled=\(policy.hasInternalBattery)"
        )
    }

    private func scheduleRefreshTimer() {
        refreshTimer?.invalidate()
        refreshTimer = nil
        // Demo (and any non-live source) never advances lastRefreshAttempt via
        // refreshIfDue, so a deadline-based wake would spin at minimumWakeDelay.
        guard store.automaticBackgroundRefreshEnabled else { return }

        let delay = energyPolicy.delayUntilNextWake(
            lastAttempt: store.lastRefreshAttemptDate,
            upcomingReset: store.upcomingResetDate
        )
        let timer = Timer(
            timeInterval: delay,
            target: self,
            selector: #selector(refreshUsage),
            userInfo: nil,
            repeats: false
        )
        timer.tolerance = min(energyPolicy.timerTolerance, max(delay * 0.2, 0))
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
    }

    private func notificationPreferenceChanged(_ enabled: Bool) {
        guard enabled else { return }

        Task { [weak self] in
            guard let self else { return }
            let granted = await notificationManager.requestAuthorization()
            guard !granted, store.usageNotificationsEnabled else { return }
            store.usageNotificationsEnabled = false
        }
    }

    private func deliverUsageAlert(_ alert: GaugeletUsageAlert) {
        guard store.usageNotificationsEnabled else { return }

        Task { [notificationManager] in
            await notificationManager.deliver(alert)
        }
    }

    private func checkForUpdates() {
        guard GaugeletSparkleConfiguration.isReleaseConfigured(
            infoDictionary: Bundle.main.infoDictionary
        ) else {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Updates are not configured in this development build."
            alert.informativeText = "Replace the release-blocking Sparkle public-key placeholder before packaging Gaugelet."
            alert.addButton(withTitle: "OK")
            alert.runModal()
            return
        }

        updaterController.checkForUpdates(nil)
    }

    private func isStatusBarDark(_ button: NSStatusBarButton) -> Bool {
        button.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    }

    @objc
    private func refreshUsage() {
        // Provider publish paths already call updateStatusItem via onStatusPresentationChange.
        // Do not touch the status item here when readings are unchanged.
        store.refreshIfDue(minimumInterval: energyPolicy.backgroundRefreshInterval)
        scheduleRefreshTimer()
    }

    @objc private func didWake() {
        applyEnergyPolicy(PowerSourceMonitor.currentPolicy())
        store.refreshIfNeeded(maximumAge: 0)
        scheduleRefreshTimer()
    }

    @objc
    private func statusItemPressed(_ sender: NSStatusBarButton) {
        openWorkItem?.cancel()
        closeWorkItem?.cancel()

        if popover.isShown {
            if isPinned {
                popover.performClose(sender)
            } else {
                isPinned = true
                popover.contentViewController?.view.window?.makeKey()
            }
            return
        }

        showPopover(pinned: true)
    }

    private func statusItemEntered() {
        closeWorkItem?.cancel()
        guard store.hoverToOpen, !popover.isShown else { return }

        openWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            self?.showPopover(pinned: false)
        }
        openWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: workItem)
    }

    private func statusItemExited() {
        openWorkItem?.cancel()
        scheduleHoverClose()
    }

    private func popoverHoverChanged(_ isHovering: Bool) {
        if isHovering {
            closeWorkItem?.cancel()
        } else {
            scheduleHoverClose()
        }
    }

    private func scheduleHoverClose() {
        guard popover.isShown, !isPinned else { return }

        closeWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self, !self.isPinned else { return }
            self.popover.performClose(nil)
        }
        closeWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: workItem)
    }

    private func showPopover(pinned: Bool) {
        store.refreshIfNeeded()
        guard let button = statusItem.button else {
            qaLog("status item button unavailable")
            return
        }
        isPinned = pinned
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        qaLog("popover show requested")

        if pinned {
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    private func showQAPreviewWindow() {
        let rootView = UsagePopoverRoot(
            store: store,
            onHoverChanged: { _ in },
            onCheckForUpdates: { [weak self] in
                self?.checkForUpdates()
            },
            usesStandaloneGlass: true,
            initiallyShowsSettings: ProcessInfo.processInfo.environment["GAUGELET_QA_VIEW"] == "settings"
        )
        let hostingController = NSHostingController(rootView: rootView)
        let window = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 336, height: 466),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )

        window.title = "Gaugelet Preview"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isOpaque = false
        window.backgroundColor = .clear
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.hidesOnDeactivate = false
        window.contentViewController = hostingController
        window.center()
        window.orderFrontRegardless()
        NSApp.activate(ignoringOtherApps: true)
        qaWindow = window
        qaLog("QA preview window shown (visible: \(window.isVisible))")

        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self, weak window] in
            window?.orderFrontRegardless()
            self?.qaLog("QA preview window refreshed (visible: \(window?.isVisible == true))")
        }
    }

    func popoverDidClose(_ notification: Notification) {
        isPinned = false
        closeWorkItem?.cancel()
    }

    private func qaLog(_ message: String) {
        guard ProcessInfo.processInfo.environment["GAUGELET_OPEN_ON_LAUNCH"] == "1" else { return }
        FileHandle.standardError.write(Data("Gaugelet QA: \(message)\n".utf8))
    }
}

private struct StatusItemPresentation: Equatable {
    var title: String
    var toolTip: String
    var iconMode: GaugeletMenuBarIconMode
    var percent: Int?
    var isDark: Bool
    var iconStyle: GaugeletIconStyle
}

private final class StatusHoverResponder: NSResponder {
    private let onEntered: () -> Void
    private let onExited: () -> Void

    init(onEntered: @escaping () -> Void, onExited: @escaping () -> Void) {
        self.onEntered = onEntered
        self.onExited = onExited
        super.init()
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func mouseEntered(with event: NSEvent) {
        onEntered()
    }

    override func mouseExited(with event: NSEvent) {
        onExited()
    }
}

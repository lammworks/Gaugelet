import Foundation

/// Adaptive refresh and timer cadence based on power source and Low Power Mode.
///
/// Desktop Macs without a battery stay on the AC profile, but still use
/// App Nap–friendly timer tolerances and skip unchanged status-item redraws.
struct GaugeletEnergyPolicy: Equatable, Sendable {
    enum PowerMode: String, Equatable, Sendable {
        case ac
        case battery
        case lowPower
    }

    /// Floor for one-shot idle wakes so a due refresh still yields to the run loop.
    static let minimumWakeDelay: TimeInterval = 1

    /// Extra stale retention after a failed refresh. Low Power Mode polls every
    /// 15 minutes, which matches the base cache lifetime — without this grace a
    /// timed-out poll at the boundary would drop the last successful reading.
    static let staleCacheGracePeriod: TimeInterval = 5 * 60

    let mode: PowerMode
    /// True when IOKit reports at least one internal battery power source.
    let hasInternalBattery: Bool

    /// Historical idle poll cadence. Prefer `delayUntilNextWake` so refresh
    /// deadlines land on the intended interval instead of the next poll after it.
    var timerInterval: TimeInterval {
        switch mode {
        case .ac: 60
        case .battery: 180
        case .lowPower: 300
        }
    }

    /// Timer tolerance so the run loop can coalesce wakes (App Nap friendly).
    var timerTolerance: TimeInterval {
        switch mode {
        case .ac: 15
        case .battery: 45
        case .lowPower: 90
        }
    }

    /// Minimum age before `refreshIfDue` starts a background provider fetch.
    var backgroundRefreshInterval: TimeInterval {
        switch mode {
        case .ac: 5 * 60
        case .battery: 10 * 60
        case .lowPower: 15 * 60
        }
    }

    /// How long a last-good reading may remain visible after a failed refresh.
    var staleCacheRetention: TimeInterval {
        backgroundRefreshInterval + Self.staleCacheGracePeriod
    }

    static let `default` = GaugeletEnergyPolicy(mode: .ac, hasInternalBattery: false)

    static func resolve(
        usingBatteryPower: Bool,
        hasInternalBattery: Bool,
        lowPowerModeEnabled: Bool
    ) -> GaugeletEnergyPolicy {
        let mode: PowerMode
        if lowPowerModeEnabled {
            mode = .lowPower
        } else if usingBatteryPower {
            mode = .battery
        } else {
            mode = .ac
        }
        return GaugeletEnergyPolicy(mode: mode, hasInternalBattery: hasInternalBattery)
    }

    /// Seconds until the idle timer should wake for the next refresh decision.
    ///
    /// Scheduling against the refresh deadline (instead of a fixed poll that can
    /// land just before it) keeps battery refreshes near the intended 10 minutes.
    /// An upcoming allowance reset can pull the wake earlier.
    func delayUntilNextWake(
        lastAttempt: Date?,
        upcomingReset: Date? = nil,
        now: Date = Date()
    ) -> TimeInterval {
        let last = lastAttempt ?? .distantPast
        var deadline = last.addingTimeInterval(backgroundRefreshInterval)

        if let upcomingReset, upcomingReset > last {
            deadline = min(deadline, upcomingReset)
        }

        return max(deadline.timeIntervalSince(now), Self.minimumWakeDelay)
    }
}

import XCTest
@testable import Gaugelet

final class EnergyPolicyTests: XCTestCase {
    func testACProfileKeepsFiveMinuteRefresh() {
        let policy = GaugeletEnergyPolicy.resolve(
            usingBatteryPower: false,
            hasInternalBattery: false,
            lowPowerModeEnabled: false
        )
        XCTAssertEqual(policy.mode, .ac)
        XCTAssertFalse(policy.hasInternalBattery)
        XCTAssertEqual(policy.timerInterval, 60)
        XCTAssertEqual(policy.timerTolerance, 15)
        XCTAssertEqual(policy.backgroundRefreshInterval, 5 * 60)
        XCTAssertEqual(policy.staleCacheRetention, 5 * 60 + GaugeletEnergyPolicy.staleCacheGracePeriod)
    }

    func testBatteryProfileLengthensIdleWork() {
        let policy = GaugeletEnergyPolicy.resolve(
            usingBatteryPower: true,
            hasInternalBattery: true,
            lowPowerModeEnabled: false
        )
        XCTAssertEqual(policy.mode, .battery)
        XCTAssertTrue(policy.hasInternalBattery)
        XCTAssertEqual(policy.timerInterval, 180)
        XCTAssertEqual(policy.timerTolerance, 45)
        XCTAssertEqual(policy.backgroundRefreshInterval, 10 * 60)
    }

    func testLowPowerModeOverridesBatteryAndAC() {
        let onAC = GaugeletEnergyPolicy.resolve(
            usingBatteryPower: false,
            hasInternalBattery: true,
            lowPowerModeEnabled: true
        )
        let onBattery = GaugeletEnergyPolicy.resolve(
            usingBatteryPower: true,
            hasInternalBattery: true,
            lowPowerModeEnabled: true
        )
        XCTAssertEqual(onAC.mode, .lowPower)
        XCTAssertEqual(onBattery.mode, .lowPower)
        XCTAssertEqual(onAC.timerInterval, 300)
        XCTAssertEqual(onAC.backgroundRefreshInterval, 15 * 60)
        XCTAssertGreaterThan(onAC.timerTolerance, 0)
        XCTAssertGreaterThan(
            onAC.staleCacheRetention,
            onAC.backgroundRefreshInterval,
            "Grace keeps a timed-out Low Power Mode poll from dropping the last reading."
        )
    }

    func testDesktopMacWithoutBatteryStillUsesACCadence() {
        let policy = GaugeletEnergyPolicy.resolve(
            usingBatteryPower: false,
            hasInternalBattery: false,
            lowPowerModeEnabled: false
        )
        XCTAssertEqual(policy, .default)
        XCTAssertGreaterThan(policy.timerTolerance, 0, "Tolerance keeps the idle timer App Nap friendly on always-AC Macs.")
    }

    func testBatteryWakeSchedulesAgainstTenMinuteRefreshDeadline() {
        let policy = GaugeletEnergyPolicy.resolve(
            usingBatteryPower: true,
            hasInternalBattery: true,
            lowPowerModeEnabled: false
        )
        let lastAttempt = Date(timeIntervalSince1970: 1_800_000_000)

        // A fixed 3-minute poll would wake at minute nine (too early) and only
        // fetch around minute twelve. Deadline scheduling lands on minute ten.
        let nineMinutesLater = lastAttempt.addingTimeInterval(9 * 60)
        XCTAssertEqual(
            policy.delayUntilNextWake(lastAttempt: lastAttempt, now: nineMinutesLater),
            60,
            accuracy: 0.001
        )

        let exactlyDue = lastAttempt.addingTimeInterval(10 * 60)
        XCTAssertEqual(
            policy.delayUntilNextWake(lastAttempt: lastAttempt, now: exactlyDue),
            GaugeletEnergyPolicy.minimumWakeDelay,
            accuracy: 0.001
        )
    }

    func testUpcomingResetCanPullWakeEarlierThanRefreshDeadline() {
        let policy = GaugeletEnergyPolicy.default
        let lastAttempt = Date(timeIntervalSince1970: 1_800_000_000)
        let reset = lastAttempt.addingTimeInterval(90)
        let now = lastAttempt.addingTimeInterval(30)

        XCTAssertEqual(
            policy.delayUntilNextWake(lastAttempt: lastAttempt, upcomingReset: reset, now: now),
            60,
            accuracy: 0.001
        )
    }

    func testMissingLastAttemptWakesImmediately() {
        let policy = GaugeletEnergyPolicy.default
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(
            policy.delayUntilNextWake(lastAttempt: nil, now: now),
            GaugeletEnergyPolicy.minimumWakeDelay,
            accuracy: 0.001
        )
    }
}

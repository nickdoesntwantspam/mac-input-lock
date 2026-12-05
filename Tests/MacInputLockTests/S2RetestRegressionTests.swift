import AppKit
import XCTest
@testable import MacInputLock

/// Regression tests for Nick's S2 real-Mac retest (2026-12-04): bug A (⌃⌥⌘D never locked
/// unless the app was active) and bug E (keys blocked at the lock screen after lid close).
@MainActor
final class S2RetestRegressionTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() async throws {
        suiteName = "MacInputLockTests.S2Retest.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
    }

    private func makeModel() -> AppModel {
        AppModel(
            blocker: InputBlocker(),
            defaults: defaults,
            hotKey: GlobalHotKey(startsMonitoring: false),
            layoutProvider: { nil },
            observesInputSourceChanges: false,
            observesSystemLockEvents: false
        )
    }

    // MARK: - Bug A: lock hotkey

    func testFreshPressIsHandledEvenWhenEventClockDisagreesWithUptime() {
        // Global-monitor events stamped on a clock that ran during sleep look hours old.
        XCTAssertTrue(HotKeyPressFilter.shouldHandle(isRepeat: false, eventTimestamp: 100, now: 100 + 3 * 3600))
        // ...or from the future.
        XCTAssertTrue(HotKeyPressFilter.shouldHandle(isRepeat: false, eventTimestamp: 5000, now: 100))
    }

    func testQueuedPressAndRepeatsAreStillDropped() {
        XCTAssertFalse(HotKeyPressFilter.shouldHandle(isRepeat: false, eventTimestamp: 100, now: 102))
        XCTAssertFalse(HotKeyPressFilter.shouldHandle(isRepeat: true, eventTimestamp: 100, now: 100))
        XCTAssertTrue(HotKeyPressFilter.shouldHandle(isRepeat: false, eventTimestamp: 100, now: 100.5))
    }

    func testMonitorsInstalledBeforeTrustAreReinstalledWhenTrustArrives() {
        var trusted = false
        let hotKey = GlobalHotKey(startsMonitoring: true, isTrusted: { trusted })
        defer { hotKey.stop() }
        XCTAssertTrue(hotKey.isWaitingForTrust, "untrusted at launch must keep watching for the grant")
        XCTAssertFalse(hotKey.reinstallIfTrustArrived(), "nothing to do until trust arrives")

        trusted = true
        XCTAssertTrue(hotKey.reinstallIfTrustArrived(), "the global monitor must be re-installed after the grant")
        XCTAssertFalse(hotKey.isWaitingForTrust)
        XCTAssertFalse(hotKey.reinstallIfTrustArrived())
    }

    func testMonitorsInstalledWhileTrustedDoNotPoll() {
        let hotKey = GlobalHotKey(startsMonitoring: true, isTrusted: { true })
        defer { hotKey.stop() }
        XCTAssertFalse(hotKey.isWaitingForTrust)
    }

    // MARK: - Bug E: sleep / lock screen

    func testEverySystemTriggerHasAnObservedNotification() {
        for trigger in SystemReleaseTrigger.allCases {
            XCTAssertTrue(
                (trigger.workspaceNotification != nil) != (trigger.distributedNotification != nil),
                "\(trigger) must map to exactly one notification"
            )
        }
        XCTAssertEqual(SystemReleaseTrigger.willSleep.workspaceNotification, NSWorkspace.willSleepNotification)
        XCTAssertEqual(SystemReleaseTrigger.screensDidSleep.workspaceNotification, NSWorkspace.screensDidSleepNotification)
        XCTAssertEqual(SystemReleaseTrigger.sessionDidResignActive.workspaceNotification, NSWorkspace.sessionDidResignActiveNotification)
        XCTAssertEqual(SystemReleaseTrigger.screensaverDidStart.distributedNotification?.rawValue, "com.apple.screensaver.didstart")
        XCTAssertEqual(SystemReleaseTrigger.screenIsLocked.distributedNotification?.rawValue, "com.apple.screenIsLocked")
    }

    func testSystemTriggersUnlockAndStopTheTap() {
        for trigger in SystemReleaseTrigger.allCases {
            let model = makeModel()
            model.state = .locked
            model.releaseForSystemEvent(trigger)
            XCTAssertEqual(model.state, .idle, "\(trigger)")
            XCTAssertEqual(model.lastSystemRelease, trigger)
        }
    }

    func testSystemTriggerCancelsArming() {
        let model = makeModel()
        model.state = .arming(secondsRemaining: 3)
        model.releaseForSystemEvent(.willSleep)
        XCTAssertEqual(model.state, .idle)
    }

    func testSystemTriggerWhileIdleIsHarmless() {
        let model = makeModel()
        model.releaseForSystemEvent(.screenIsLocked)
        XCTAssertEqual(model.state, .idle)
        XCTAssertNil(model.lastSystemRelease)
    }

    func testSystemLockGuardForwardsRealNotifications() {
        var received: [SystemReleaseTrigger] = []
        let guardObject = SystemLockGuard { received.append($0) }
        defer { guardObject.invalidate() }
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        XCTAssertEqual(received, [.willSleep, .sessionDidResignActive])
    }

    func testTapPassesKeysThroughAtLockScreenAndLoginWindow() {
        var state = SessionInputState.unlockedDesktop
        XCTAssertFalse(state.requiresRelease)

        state.screenIsLocked = true
        XCTAssertTrue(state.requiresRelease, "lock screen")

        state = .unlockedDesktop
        state.onConsole = false
        XCTAssertTrue(state.requiresRelease, "fast user switch")

        state = .unlockedDesktop
        state.secureInputEnabled = true
        state.secureInputOwnerIsLoginWindow = true
        XCTAssertTrue(state.requiresRelease, "loginwindow owns Secure Input")
    }

    func testPasswordFieldInAnOrdinaryAppStaysBlocked() {
        var state = SessionInputState.unlockedDesktop
        state.secureInputEnabled = true
        state.secureInputOwnerIsLoginWindow = false
        XCTAssertFalse(state.requiresRelease, "S2 test D: a locked Mac must not type into a password field")
    }

    func testLoginWindowPathDetection() {
        XCTAssertTrue(SessionInputState.isLoginWindowPath("/System/Library/CoreServices/loginwindow.app/Contents/MacOS/loginwindow"))
        XCTAssertFalse(SessionInputState.isLoginWindowPath("/Applications/Safari.app/Contents/MacOS/Safari"))
    }

    func testCurrentSessionStateOnThisMachineDoesNotRequireRelease() {
        // CI runner / dev Mac: signed in and unlocked.
        let state = SessionInputState.current()
        XCTAssertFalse(state.screenIsLocked)
    }
}

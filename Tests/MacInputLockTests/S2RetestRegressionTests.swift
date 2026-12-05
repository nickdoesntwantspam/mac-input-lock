import AppKit
import CoreGraphics
import XCTest
@testable import MacInputLock

private final class FakeDisplaySleepAssertion: DisplaySleepAssertion {
    private(set) var isHeld = false
    private(set) var createCount = 0
    private(set) var releaseCount = 0

    func acquire() {
        guard !isHeld else { return }
        isHeld = true
        createCount += 1
    }

    func release() {
        guard isHeld else { return }
        isHeld = false
        releaseCount += 1
    }
}

/// Regression tests for Nick's S2 real-Mac retest (2026-12-04): bug A (⌃⌥⌘D never locked
/// unless the app was active, after a grant that arrived after launch), bug E (keys blocked at
/// the lock screen after lid close), the display-awake assertion and UX's release notice.
@MainActor
final class S2RetestRegressionTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!
    private var assertion: FakeDisplaySleepAssertion!

    override func setUp() async throws {
        suiteName = "MacInputLockTests.S2Retest.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        assertion = FakeDisplaySleepAssertion()
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
    }

    private func makeModel(
        hotKey: GlobalHotKey = GlobalHotKey(startsMonitoring: false),
        accessibilityGranted: Bool = false
    ) -> AppModel {
        AppModel(
            blocker: InputBlocker(),
            defaults: defaults,
            hotKey: hotKey,
            layoutProvider: { nil },
            observesInputSourceChanges: false,
            observesSystemLockEvents: false,
            displaySleepAssertion: assertion,
            accessibilityGranted: { accessibilityGranted },
            requestAccessibility: {}
        )
    }

    // MARK: - Bug A: lock hotkey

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

    func testLockPathReinstallsMonitorsOnceAccessibilityPasses() throws {
        var trusted = false
        let hotKey = GlobalHotKey(startsMonitoring: true, isTrusted: { trusted })
        defer { hotKey.stop() }
        let model = makeModel(hotKey: hotKey, accessibilityGranted: true)
        XCTAssertTrue(hotKey.isWaitingForTrust)

        trusted = true
        _ = try model.preparedSequence()
        XCTAssertFalse(hotKey.isWaitingForTrust, "a lock that passes the Accessibility check re-installs the monitors")
    }

    func testLockPathWithoutAccessibilityLeavesMonitorsWaiting() {
        let hotKey = GlobalHotKey(startsMonitoring: true, isTrusted: { false })
        defer { hotKey.stop() }
        let model = makeModel(hotKey: hotKey, accessibilityGranted: false)
        XCTAssertThrowsError(try model.preparedSequence())
        XCTAssertTrue(hotKey.isWaitingForTrust)
    }

    // MARK: - Bug E: triggers

    func testTriggersAreSleepScreenLockUserSwitchAndPowerOffOnly() {
        XCTAssertEqual(Set(SystemReleaseTrigger.allCases), [.willSleep, .screenIsLocked, .sessionDidResignActive, .willPowerOff])
        for trigger in SystemReleaseTrigger.allCases {
            XCTAssertTrue(
                (trigger.workspaceNotification != nil) != (trigger.distributedNotification != nil),
                "\(trigger) must map to exactly one notification"
            )
        }
        XCTAssertEqual(SystemReleaseTrigger.willSleep.workspaceNotification, NSWorkspace.willSleepNotification)
        XCTAssertEqual(SystemReleaseTrigger.sessionDidResignActive.workspaceNotification, NSWorkspace.sessionDidResignActiveNotification)
        XCTAssertEqual(SystemReleaseTrigger.willPowerOff.workspaceNotification, NSWorkspace.willPowerOffNotification)
        XCTAssertEqual(SystemReleaseTrigger.screenIsLocked.distributedNotification?.rawValue, "com.apple.screenIsLocked")
    }

    func testSystemTriggersUnlockAndStopTheTap() {
        for trigger in SystemReleaseTrigger.allCases {
            let model = makeModel()
            model.state = .locked
            model.releaseForSystemEvent(trigger)
            XCTAssertEqual(model.state, .idle, "\(trigger)")
        }
    }

    func testSystemTriggerCancelsArming() {
        let model = makeModel()
        model.state = .arming(secondsRemaining: 3)
        model.releaseForSystemEvent(.willSleep)
        XCTAssertEqual(model.state, .idle)
    }

    func testSystemTriggerWhileIdleIsHarmlessAndShowsNoNotice() {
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
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        XCTAssertEqual(received, [.willSleep, .sessionDidResignActive], "display sleep alone is not a trigger")
    }

    // MARK: - Tap backstop (InputBlocker.handle with an injected session state)

    /// True when the tap would pass a key-down through, false when it would block it.
    /// Compared to nil inside the event's lifetime (the result is an unretained reference).
    private func passesKeyDown(_ blocker: InputBlocker) -> Bool {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true)!
        return withExtendedLifetime(event) { blocker.handle(type: .keyDown, event: event) != nil }
    }

    func testBackstopPassesKeysThroughWhenSessionIsLocked() {
        var snapshot = SessionInputState.unlockedDesktop
        snapshot.screenIsLocked = true
        let state = snapshot
        let blocker = InputBlocker(sessionStateProvider: { state })
        XCTAssertTrue(passesKeyDown(blocker), "lock screen: the key must pass through")
    }

    func testBackstopPassesKeysThroughWhenUserSwitchedOut() {
        var snapshot = SessionInputState.unlockedDesktop
        snapshot.onConsole = false
        let state = snapshot
        let blocker = InputBlocker(sessionStateProvider: { state })
        XCTAssertTrue(passesKeyDown(blocker))
    }

    func testBackstopKeepsBlockingWithStaleLoginWindowSecureInput() {
        var snapshot = SessionInputState.unlockedDesktop
        snapshot.secureInputOwnerIsLoginWindow = true
        let state = snapshot
        let blocker = InputBlocker(sessionStateProvider: { state })
        XCTAssertFalse(passesKeyDown(blocker), "stale loginwindow Secure Input alone must not release")
    }

    func testBackstopKeepsBlockingAnAppPasswordField() {
        // Secure Input owned by an ordinary app; session unlocked (S2 test D).
        let blocker = InputBlocker(sessionStateProvider: { .unlockedDesktop })
        XCTAssertFalse(passesKeyDown(blocker))
    }

    func testLoginWindowPathMatchIsExact() {
        XCTAssertTrue(SessionInputState.isLoginWindowPath("/System/Library/CoreServices/loginwindow.app/Contents/MacOS/loginwindow"))
        XCTAssertFalse(SessionInputState.isLoginWindowPath("/tmp/loginwindow"))
        XCTAssertFalse(SessionInputState.isLoginWindowPath("/Applications/Fake.app/Contents/MacOS/loginwindow"))
        XCTAssertFalse(SessionInputState.isLoginWindowPath("/Applications/Safari.app/Contents/MacOS/Safari"))
    }

    func testCurrentSessionStateOnThisMachineDoesNotRequireRelease() {
        XCTAssertFalse(SessionInputState.current().screenIsLocked)
    }

    // MARK: - Display sleep assertion

    func testAssertionIsTakenOnLockWithoutDoubleCreate() {
        let model = makeModel()
        model.state = .locked
        model.state = .locked
        XCTAssertTrue(assertion.isHeld)
        XCTAssertEqual(assertion.createCount, 1)
    }

    func testAssertionIsNotHeldWhileArmingOrIdle() {
        let model = makeModel()
        model.state = .arming(secondsRemaining: 5)
        XCTAssertFalse(assertion.isHeld)
        model.state = .idle
        XCTAssertFalse(assertion.isHeld)
    }

    func testAssertionIsReleasedOnHotkeyUnlock() {
        let model = makeModel()
        model.state = .locked
        model.toggleInstantLock()
        XCTAssertEqual(model.state, .restored)
        XCTAssertFalse(assertion.isHeld)
        XCTAssertEqual(assertion.releaseCount, 1)
    }

    func testAssertionIsReleasedOnStop() {
        let model = makeModel()
        model.state = .locked
        model.stop()
        XCTAssertFalse(assertion.isHeld)
    }

    func testAssertionIsReleasedOnEverySystemTrigger() {
        for trigger in SystemReleaseTrigger.allCases {
            assertion = FakeDisplaySleepAssertion()
            let model = makeModel()
            model.state = .locked
            model.releaseForSystemEvent(trigger)
            XCTAssertFalse(assertion.isHeld, "\(trigger)")
            XCTAssertEqual(assertion.releaseCount, 1)
        }
    }

    func testAssertionIsReleasedOnTerminationAndTapRelease() {
        let model = makeModel()
        model.state = .locked
        model.prepareForTermination()
        XCTAssertFalse(assertion.isHeld)

        assertion = FakeDisplaySleepAssertion()
        let other = makeModel()
        other.state = .locked
        other.state = .restored // what the tap-thread release path sets
        XCTAssertFalse(assertion.isHeld)
        XCTAssertEqual(assertion.createCount, 1)
        XCTAssertEqual(assertion.releaseCount, 1)
    }

    func testRealAssertionIsIdempotent() {
        let real = IOPMDisplaySleepAssertion()
        real.acquire()
        let held = real.isHeld
        real.acquire()
        XCTAssertEqual(real.isHeld, held)
        real.release()
        real.release()
        XCTAssertFalse(real.isHeld)
    }

    // MARK: - UX release notice

    func testNoticeCopy() {
        let cases: [(SystemRelease, String, String, String)] = [
            (.init(group: .sleep, wasLocked: true), "Input restored", "Your Mac went to sleep, so the lock ended.", "Mac Input Lock: input restored because your Mac went to sleep"),
            (.init(group: .screenLock, wasLocked: true), "Input restored", "Your screen locked, so the lock ended.", "Mac Input Lock: input restored because your screen locked"),
            (.init(group: .userSwitch, wasLocked: true), "Input restored", "You switched users, so the lock ended.", "Mac Input Lock: input restored because you switched users"),
            (.init(group: .sleep, wasLocked: false), "Lock canceled", "Your Mac went to sleep before the countdown finished.", "Mac Input Lock: lock canceled"),
            (.init(group: .screenLock, wasLocked: false), "Lock canceled", "Your screen locked before the countdown finished.", "Mac Input Lock: lock canceled"),
            (.init(group: .userSwitch, wasLocked: false), "Lock canceled", "You switched users before the countdown finished.", "Mac Input Lock: lock canceled"),
        ]
        for (release, title, detail, label) in cases {
            XCTAssertEqual(SystemReleaseNoticeCopy.title(for: release), title)
            XCTAssertEqual(SystemReleaseNoticeCopy.detail(for: release), detail)
            XCTAssertEqual(SystemReleaseNoticeCopy.statusItemLabel(for: release), label)
        }
        XCTAssertEqual(SystemReleaseNoticeCopy.headerIcon(for: .init(group: .sleep, wasLocked: true)), "checkmark")
        XCTAssertEqual(SystemReleaseNoticeCopy.headerIcon(for: .init(group: .sleep, wasLocked: false)), "lock.open")
    }

    func testTriggerGroups() {
        XCTAssertEqual(SystemReleaseTrigger.willSleep.noticeGroup, .sleep)
        XCTAssertEqual(SystemReleaseTrigger.screenIsLocked.noticeGroup, .screenLock)
        XCTAssertEqual(SystemReleaseTrigger.sessionDidResignActive.noticeGroup, .userSwitch)
        XCTAssertNil(SystemReleaseTrigger.willPowerOff.noticeGroup)
    }

    func testNoticeIsQueuedOnSystemUnlockWithLockedOrArmingState() {
        let model = makeModel()
        model.state = .locked
        model.releaseForSystemEvent(.sessionDidResignActive)
        XCTAssertEqual(model.visibleSystemRelease, SystemRelease(group: .userSwitch, wasLocked: true))

        let arming = makeModel()
        arming.state = .arming(secondsRemaining: 2)
        arming.releaseForSystemEvent(.screenIsLocked)
        XCTAssertEqual(arming.visibleSystemRelease, SystemRelease(group: .screenLock, wasLocked: false))
    }

    func testNoNoticeOnHotkeyUnlockOrPowerOff() {
        let model = makeModel()
        model.state = .locked
        model.toggleInstantLock()
        XCTAssertNil(model.lastSystemRelease)

        let powerOff = makeModel()
        powerOff.state = .locked
        powerOff.releaseForSystemEvent(.willPowerOff)
        XCTAssertNil(powerOff.lastSystemRelease)
    }

    func testFirstTriggerWins() {
        let model = makeModel()
        model.state = .locked
        model.releaseForSystemEvent(.willSleep)       // lid close: willSleep first...
        model.releaseForSystemEvent(.screenIsLocked)  // ...then the screen lock
        XCTAssertEqual(model.lastSystemRelease, SystemRelease(group: .sleep, wasLocked: true))
    }

    func testNoticeClearsOnlyAfterItWasShownAndTheSurfaceClosed() {
        let model = makeModel()
        model.state = .locked
        model.releaseForSystemEvent(.willSleep)

        model.systemReleaseNoticeSurfaceClosed()
        XCTAssertNotNil(model.lastSystemRelease, "closing a surface that never showed it must not clear it")

        model.systemReleaseNoticeDisplayed()
        XCTAssertNotNil(model.lastSystemRelease)
        model.systemReleaseNoticeSurfaceClosed()
        XCTAssertNil(model.lastSystemRelease)
    }

    func testNoticeClearsWhenANewCountdownOrLockStarts() {
        let model = makeModel()
        model.state = .locked
        model.releaseForSystemEvent(.willSleep)
        model.start() // countdown (fails the Accessibility check here, but the notice clears first)
        XCTAssertNil(model.lastSystemRelease)

        let other = makeModel()
        other.state = .locked
        other.releaseForSystemEvent(.willSleep)
        other.toggleInstantLock() // instant lock attempt
        XCTAssertNil(other.lastSystemRelease)
    }

    func testNoticeIsOnlyVisibleWhileIdleAndNeverRelocks() {
        let model = makeModel()
        model.state = .locked
        model.releaseForSystemEvent(.willSleep)
        XCTAssertEqual(model.state, .idle)
        XCTAssertNotNil(model.visibleSystemRelease)
        model.state = .error("x")
        XCTAssertNil(model.visibleSystemRelease)
    }

    func testNoNoticeAfterRelaunch() {
        let model = makeModel()
        model.state = .locked
        model.releaseForSystemEvent(.willSleep)
        XCTAssertNotNil(model.lastSystemRelease)
        let relaunched = makeModel()
        XCTAssertNil(relaunched.lastSystemRelease)
    }

    // MARK: - Build identity

    func testCITestBuildVersionIsDistinguishable() {
        XCTAssertEqual(
            BuildInfo.displayVersion(info: ["CFBundleShortVersionString": "0.0.0", "CFBundleVersion": "57", "MILBuildCommit": "abcdef1234567"]),
            "0.0.0 (build 57, abcdef1)"
        )
        XCTAssertEqual(BuildInfo.displayVersion(info: ["CFBundleShortVersionString": "1.3.2", "CFBundleVersion": "23"]), "1.3.2")
    }
}

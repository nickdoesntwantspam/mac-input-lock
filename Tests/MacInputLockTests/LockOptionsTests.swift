import CoreGraphics
import XCTest
@testable import MacInputLock

final class LockOptionsTests: XCTestCase {
    func testAllInputModeBlocksKeyboardAndPointerEvents() {
        let mode = InputBlockMode.allInput
        XCTAssertTrue(mode.shouldBlock(eventType: .keyDown))
        XCTAssertTrue(mode.shouldBlock(eventType: .keyUp))
        XCTAssertTrue(mode.shouldBlock(eventType: .flagsChanged))
        XCTAssertTrue(mode.shouldBlock(eventType: .leftMouseDown))
        XCTAssertTrue(mode.shouldBlock(eventType: .mouseMoved))
        XCTAssertTrue(mode.shouldBlock(eventType: .scrollWheel))
        if let sysDefined = CGEventType(rawValue: InputBlockMode.systemDefinedEventRawValue) {
            XCTAssertTrue(mode.shouldBlock(eventType: sysDefined))
        }
    }

    func testKeyboardOnlyModeBlocksKeyboardAndMediaKeysWhileAllowingPointerEvents() {
        let mode = InputBlockMode.keyboardOnly
        XCTAssertTrue(mode.shouldBlock(eventType: .keyDown))
        XCTAssertTrue(mode.shouldBlock(eventType: .keyUp))
        XCTAssertTrue(mode.shouldBlock(eventType: .flagsChanged))
        if let sysDefined = CGEventType(rawValue: InputBlockMode.systemDefinedEventRawValue) {
            XCTAssertTrue(mode.shouldBlock(eventType: sysDefined))
        }

        XCTAssertFalse(mode.shouldBlock(eventType: .mouseMoved))
        XCTAssertFalse(mode.shouldBlock(eventType: .leftMouseDown))
        XCTAssertFalse(mode.shouldBlock(eventType: .leftMouseUp))
        XCTAssertFalse(mode.shouldBlock(eventType: .leftMouseDragged))
        XCTAssertFalse(mode.shouldBlock(eventType: .rightMouseDown))
        XCTAssertFalse(mode.shouldBlock(eventType: .otherMouseDown))
        XCTAssertFalse(mode.shouldBlock(eventType: .scrollWheel))
    }

    func testAutoUnlockDurationLabelsAndSeconds() {
        XCTAssertEqual(AutoUnlockDuration.off.label, "Off")
        XCTAssertNil(AutoUnlockDuration.off.seconds)
        XCTAssertEqual(AutoUnlockDuration.minutes5.seconds, 300)
        XCTAssertEqual(AutoUnlockDuration.minutes15.seconds, 900)
        XCTAssertEqual(AutoUnlockDuration.minutes30.seconds, 1_800)
        XCTAssertEqual(AutoUnlockDuration.minutes60.seconds, 3_600)
        XCTAssertEqual(AutoUnlockDuration.minutes60.label, "1 hour")
    }

    func testLockReminderIgnoresInputDuringGracePeriod() {
        var tracker = LockReminderTracker(gracePeriod: 3, burstWindow: 4, keyThreshold: 3, clickThreshold: 2, cooldown: 8)
        tracker.reset(lockedAt: 100)

        XCTAssertFalse(tracker.record(.pointerClick, at: 100.5))
        XCTAssertFalse(tracker.record(.pointerClick, at: 101.0))
        XCTAssertFalse(tracker.record(.pointerClick, at: 102.9))
    }

    func testLockReminderTriggersOnRepeatedClicksAndRespectsCooldown() {
        var tracker = LockReminderTracker(gracePeriod: 3, burstWindow: 4, keyThreshold: 5, clickThreshold: 3, cooldown: 8)
        tracker.reset(lockedAt: 100)

        XCTAssertFalse(tracker.record(.pointerClick, at: 104.0))
        XCTAssertFalse(tracker.record(.pointerClick, at: 104.5))
        XCTAssertTrue(tracker.record(.pointerClick, at: 105.0))

        // Inside 8-second cooldown: suppressed even with another burst.
        XCTAssertFalse(tracker.record(.pointerClick, at: 106.0))
        XCTAssertFalse(tracker.record(.pointerClick, at: 107.0))
        XCTAssertFalse(tracker.record(.pointerClick, at: 108.0))

        // After cooldown expires (105 + 8 = 113): triggers again on burst.
        XCTAssertFalse(tracker.record(.pointerClick, at: 113.1))
        XCTAssertFalse(tracker.record(.pointerClick, at: 113.5))
        XCTAssertTrue(tracker.record(.pointerClick, at: 114.0))
    }

    func testLockReminderTriggersOnKeyBurstAndPrunesOldKeystrokes() {
        var tracker = LockReminderTracker(gracePeriod: 3, burstWindow: 4, keyThreshold: 5, clickThreshold: 3, cooldown: 8)
        tracker.reset(lockedAt: 10)

        // Two early presses that expire before the later burst.
        XCTAssertFalse(tracker.record(.keyPress, at: 15.0))
        XCTAssertFalse(tracker.record(.keyPress, at: 15.5))

        // 5 seconds later, previous keys are outside the 4-second window.
        XCTAssertFalse(tracker.record(.keyPress, at: 20.0))
        XCTAssertFalse(tracker.record(.keyPress, at: 20.5))
        XCTAssertFalse(tracker.record(.keyPress, at: 21.0))
        XCTAssertFalse(tracker.record(.keyPress, at: 21.5))
        XCTAssertTrue(tracker.record(.keyPress, at: 22.0))
    }
}

@MainActor
final class LaunchAndLockPreferencesTests: XCTestCase {
    private final class StubLaunchAtLoginManager: LaunchAtLoginManaging {
        var isEnabled: Bool
        var shouldThrow = false
        var calls: [Bool] = []

        init(isEnabled: Bool = false) {
            self.isEnabled = isEnabled
        }

        func setEnabled(_ enabled: Bool) throws {
            calls.append(enabled)
            if shouldThrow {
                throw NSError(domain: "LaunchAtLoginTest", code: 1)
            }
            isEnabled = enabled
        }
    }

    private final class SpyScreenAwake: ScreenAwakeHolding {
        var acquireCount = 0
        var releaseCount = 0

        func acquire() { acquireCount += 1 }
        func release() { releaseCount += 1 }
    }

    func testLaunchAtLoginTogglesAndReflectsManagerState() {
        let defaults = makeDefaults()
        let manager = StubLaunchAtLoginManager(isEnabled: false)
        let preferences = AppPreferences(
            defaults: defaults,
            applyDockVisibility: { _ in },
            launchAtLoginManager: manager
        )

        XCTAssertFalse(preferences.launchAtLogin)
        XCTAssertNil(preferences.launchAtLoginError)

        preferences.setLaunchAtLogin(true)
        XCTAssertTrue(preferences.launchAtLogin)
        XCTAssertNil(preferences.launchAtLoginError)
        XCTAssertEqual(manager.calls, [true])

        preferences.setLaunchAtLogin(false)
        XCTAssertFalse(preferences.launchAtLogin)
        XCTAssertEqual(manager.calls, [true, false])
    }

    func testLaunchAtLoginSurfacesErrorAndRevertsOnFailure() {
        let defaults = makeDefaults()
        let manager = StubLaunchAtLoginManager(isEnabled: false)
        manager.shouldThrow = true
        let preferences = AppPreferences(
            defaults: defaults,
            applyDockVisibility: { _ in },
            launchAtLoginManager: manager
        )

        preferences.setLaunchAtLogin(true)
        XCTAssertFalse(preferences.launchAtLogin)
        XCTAssertNotNil(preferences.launchAtLoginError)
    }

    func testAppModelPersistsBlockModeKeepAwakeAndAutoUnlockDuration() {
        let defaults = makeDefaults()
        let awake = SpyScreenAwake()
        let model = AppModel(defaults: defaults, screenAwake: awake)
        defer { model.stop() }

        XCTAssertEqual(model.blockMode, .allInput)
        XCTAssertFalse(model.keepScreenAwake)
        XCTAssertEqual(model.autoUnlockDuration, .off)

        model.blockMode = .keyboardOnly
        model.keepScreenAwake = true
        model.autoUnlockDuration = .minutes15

        let restored = AppModel(defaults: defaults, screenAwake: awake)
        defer { restored.stop() }

        XCTAssertEqual(restored.blockMode, .keyboardOnly)
        XCTAssertTrue(restored.keepScreenAwake)
        XCTAssertEqual(restored.autoUnlockDuration, .minutes15)
    }

    func testAppModelStopReleasesScreenAwakeAssertion() {
        let defaults = makeDefaults()
        let awake = SpyScreenAwake()
        let model = AppModel(defaults: defaults, screenAwake: awake)

        model.stop()
        XCTAssertEqual(awake.releaseCount, 1)
    }

    private func makeDefaults() -> UserDefaults {
        let suiteName = "LockOptionsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }
}

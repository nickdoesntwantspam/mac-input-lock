import CoreGraphics
import Foundation

final class InputBlocker: @unchecked Sendable {
    /// Called on the event-tap thread right after the tap has been released, with the
    /// release time (`ProcessInfo.systemUptime`). Must not wait on the main thread.
    typealias ReleaseHandler = @Sendable (_ releasedAt: TimeInterval) -> Void

    enum BlockerError: LocalizedError {
        case eventTapUnavailable

        var errorDescription: String? {
            "Input blocking could not start. Grant Accessibility access in System Settings, then try again."
        }
    }

    private struct TapResources {
        let tap: CFMachPort
        let source: CFRunLoopSource
        let runLoop: CFRunLoop
    }

    private let lock = NSLock()
    private let eventQueue = DispatchQueue(label: "com.nicholaswilliams.MacInputLock.event-tap")
    private var matcher: SequenceMatcher?
    private var layout: KeyboardLayout?
    private var resources: TapResources?
    private var onRelease: ReleaseHandler?
    /// Read on the tap thread for each key-down while locked. Injectable for tests.
    private let sessionStateProvider: @Sendable () -> SessionInputState

    init(sessionStateProvider: @escaping @Sendable () -> SessionInputState = { SessionInputState.current() }) {
        self.sessionStateProvider = sessionStateProvider
    }

    var isRunning: Bool {
        lock.withLock { resources != nil }
    }

    /// - Parameter layout: the keyboard layout captured at lock time, used for matching for
    ///   the whole lock. `nil` falls back to the event's own Unicode string.
    func start(
        sequence: UnlockSequence,
        layout: KeyboardLayout?,
        onRelease: @escaping ReleaseHandler
    ) throws {
        stop()

        lock.withLock {
            matcher = SequenceMatcher(sequence: sequence)
            self.layout = layout
            self.onRelease = onRelease
        }

        let ready = DispatchSemaphore(value: 0)
        eventQueue.async { [weak self] in
            guard let self else {
                ready.signal()
                return
            }
            self.installEventTap(ready: ready)
        }
        ready.wait()

        guard isRunning else {
            lock.withLock {
                matcher = nil
                self.layout = nil
                self.onRelease = nil
            }
            throw BlockerError.eventTapUnavailable
        }
    }

    /// Releases the tap from outside the tap thread. Idempotent: a no-op if the tap was
    /// already released (for example from inside the callback).
    func stop() {
        guard let taken = takeResources() else { return }

        let stopped = DispatchSemaphore(value: 0)
        CFRunLoopPerformBlock(taken.runLoop, CFRunLoopMode.commonModes.rawValue) {
            CGEvent.tapEnable(tap: taken.tap, enable: false)
            CFRunLoopRemoveSource(taken.runLoop, taken.source, .commonModes)
            CFRunLoopStop(taken.runLoop)
            stopped.signal()
        }
        CFRunLoopWakeUp(taken.runLoop)
        if stopped.wait(timeout: .now() + 1) == .timedOut {
            // Never leave input blocked because the tap thread is unresponsive.
            CGEvent.tapEnable(tap: taken.tap, enable: false)
        }
    }

    /// Exactly one caller (callback or `stop()`) wins the resources, so teardown happens once
    /// and neither side ever waits for the other.
    private func takeResources() -> TapResources? {
        lock.withLock {
            let taken = resources
            resources = nil
            matcher = nil
            layout = nil
            return taken
        }
    }

    /// Runs on the tap thread inside the callback (spec acceptance A). Disables and tears down
    /// the tap without waiting on main, then notifies main asynchronously for UI only.
    private func releaseFromCallback() {
        let handler = lock.withLock { () -> ReleaseHandler? in
            let handler = onRelease
            onRelease = nil
            return handler
        }
        guard let taken = takeResources() else { return }
        CGEvent.tapEnable(tap: taken.tap, enable: false)
        CFRunLoopRemoveSource(taken.runLoop, taken.source, .commonModes)
        CFRunLoopStop(taken.runLoop)
        handler?(ProcessInfo.processInfo.systemUptime)
    }

    private func installEventTap(ready: DispatchSemaphore) {
        let context = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: CGEventMask.max,
            callback: inputBlockerCallback,
            userInfo: context
        ) else {
            ready.signal()
            return
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)!
        let runLoop = CFRunLoopGetCurrent()!
        lock.withLock {
            resources = TapResources(tap: tap, source: source, runLoop: runLoop)
        }
        CFRunLoopAddSource(runLoop, source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        ready.signal()
        CFRunLoopRun()
    }

    /// Internal (not private) so tests can drive the backstop decision without a real tap.
    func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = lock.withLock({ resources?.tap }) {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        if type == .keyDown {
            // Bug E backstop: never block keys when the session is locked or switched out, even
            // if the sleep or screen-lock notification never reached main (main is busy).
            if sessionStateProvider().requiresRelease {
                releaseFromCallback()
                return Unmanaged.passUnretained(event)
            }

            let keyCode = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))

            // ⌃⌥⌘D is checked before sequence matching, so its Option never reaches the matcher.
            if InstantLockShortcut.matches(keyCode: keyCode, flags: event.flags) {
                let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
                if !isRepeat {
                    releaseFromCallback()
                }
                return nil
            }

            let unlocked = lock.withLock { () -> Bool in
                guard var currentMatcher = matcher else { return false }
                guard let text = Self.matchingText(for: event, keyCode: keyCode, layout: layout) else {
                    // Dead-key press: no character, and the matcher is not reset.
                    return false
                }
                let unlocked = currentMatcher.consume(text)
                matcher = currentMatcher
                return unlocked
            }
            if unlocked {
                releaseFromCallback()
            }
        }

        return nil
    }

    private static func matchingText(for event: CGEvent, keyCode: CGKeyCode, layout: KeyboardLayout?) -> String? {
        if let layout {
            return layout.character(
                keyCode: keyCode,
                shift: event.flags.contains(.maskShift),
                option: event.flags.contains(.maskAlternate)
            )
        }
        var length = 0
        var buffer = [UniChar](repeating: 0, count: 16)
        event.keyboardGetUnicodeString(maxStringLength: buffer.count, actualStringLength: &length, unicodeString: &buffer)
        return CapsLockNormalizer.normalize(
            String(utf16CodeUnits: buffer, count: length),
            capsLock: event.flags.contains(.maskAlphaShift),
            shift: event.flags.contains(.maskShift)
        )
    }

    deinit {
        stop()
    }
}

private let inputBlockerCallback: CGEventTapCallBack = { _, type, event, userInfo in
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let blocker = Unmanaged<InputBlocker>.fromOpaque(userInfo).takeUnretainedValue()
    return blocker.handle(type: type, event: event)
}

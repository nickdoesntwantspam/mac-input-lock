import CoreGraphics
import Foundation

final class InputBlocker: @unchecked Sendable {
    enum BlockerError: LocalizedError {
        case eventTapUnavailable

        var errorDescription: String? {
            "Input blocking could not start. Grant Accessibility access in System Settings, then try again."
        }
    }

    private let lock = NSLock()
    private var matcher: SequenceMatcher?
    private var blockMode: InputBlockMode = .allInput
    private var reminderTracker = LockReminderTracker()
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var eventRunLoop: CFRunLoop?
    private var onUnlock: (@Sendable () -> Void)?
    private var onReminder: (@Sendable () -> Void)?
    private var pendingShortcutKeyUp = false
    private var pendingModifierRelease: CGEventFlags = []

    var isRunning: Bool {
        lock.withLock { eventTap != nil }
    }

    func start(
        sequence: UnlockSequence,
        mode: InputBlockMode = .allInput,
        fromHotKey: Bool = false,
        onReminder: (@Sendable () -> Void)? = nil,
        onUnlock: @escaping @Sendable () -> Void
    ) throws {
        stop()

        let heldModifiers = CGEventSource.flagsState(.hidSystemState)
            .intersection([.maskControl, .maskAlternate, .maskCommand, .maskShift])

        lock.withLock {
            matcher = SequenceMatcher(sequence: sequence)
            blockMode = mode
            reminderTracker.reset(lockedAt: ProcessInfo.processInfo.systemUptime)
            self.onReminder = onReminder
            self.onUnlock = onUnlock
            pendingShortcutKeyUp = fromHotKey
            pendingModifierRelease = heldModifiers
        }

        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [weak self] in
            guard let self else {
                ready.signal()
                return
            }
            self.installEventTap(ready: ready)
        }
        thread.name = "com.nicholaswilliams.MacInputLock.event-tap"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()

        guard isRunning else {
            lock.withLock {
                matcher = nil
                self.onReminder = nil
                self.onUnlock = nil
                pendingShortcutKeyUp = false
                pendingModifierRelease = []
            }
            throw BlockerError.eventTapUnavailable
        }
    }

    func stop() {
        let resources = lock.withLock { () -> (CFMachPort, CFRunLoopSource, CFRunLoop)? in
            matcher = nil
            onReminder = nil
            onUnlock = nil
            pendingShortcutKeyUp = false
            pendingModifierRelease = []
            guard let tap = eventTap, let source = runLoopSource, let runLoop = eventRunLoop else {
                return nil
            }
            eventTap = nil
            runLoopSource = nil
            eventRunLoop = nil
            return (tap, source, runLoop)
        }

        guard let (tap, source, runLoop) = resources else {
            return
        }

        CGEvent.tapEnable(tap: tap, enable: false)
        CFMachPortInvalidate(tap)

        let stopped = DispatchSemaphore(value: 0)
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue) {
            CFRunLoopRemoveSource(runLoop, source, .commonModes)
            CFRunLoopStop(runLoop)
            stopped.signal()
        }
        CFRunLoopWakeUp(runLoop)
        _ = stopped.wait(timeout: .now() + .seconds(1))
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

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        let runLoop = CFRunLoopGetCurrent()
        lock.withLock {
            eventTap = tap
            runLoopSource = source
            eventRunLoop = runLoop
        }
        CFRunLoopAddSource(runLoop, source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue) {
            ready.signal()
        }
        CFRunLoopRun()
    }

    fileprivate func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = lock.withLock({ eventTap }) {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        // Allow keys and modifiers that were already held when locking started
        // (such as releasing ⌃⌥⌘D) to complete their release so they don't stick.
        if type == .keyUp {
            let keyCode = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))
            let shouldPassKeyUp = lock.withLock { () -> Bool in
                guard pendingShortcutKeyUp, keyCode == InstantLockShortcut.keyCode else { return false }
                pendingShortcutKeyUp = false
                return true
            }
            if shouldPassKeyUp {
                return Unmanaged.passUnretained(event)
            }
            return nil
        }

        if type == .flagsChanged {
            let currentModifiers = event.flags.intersection([.maskControl, .maskAlternate, .maskCommand, .maskShift])
            let shouldPassRelease = lock.withLock { () -> Bool in
                guard !pendingModifierRelease.isEmpty else { return false }
                let remaining = pendingModifierRelease.intersection(currentModifiers)
                let releasedSomething = remaining != pendingModifierRelease
                pendingModifierRelease = remaining
                return releasedSomething
            }
            if shouldPassRelease {
                return Unmanaged.passUnretained(event)
            }
            return nil
        }

        let currentMode = lock.withLock { blockMode }
        if !currentMode.shouldBlock(eventType: type) {
            return Unmanaged.passUnretained(event)
        }

        if type == .keyDown {
            let isAutoRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            if !isAutoRepeat, InstantLockShortcut.matches(
                keyCode: CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode)),
                flags: event.flags
            ) {
                let callback = lock.withLock { () -> (@Sendable () -> Void)? in
                    let pending = onUnlock
                    onUnlock = nil
                    return pending
                }
                if let callback {
                    DispatchQueue.main.async(execute: callback)
                }
                return nil
            }

            var length = 0
            var buffer = [UniChar](repeating: 0, count: 16)
            event.keyboardGetUnicodeString(maxStringLength: buffer.count, actualStringLength: &length, unicodeString: &buffer)
            let clampedLength = min(max(length, 0), buffer.count)
            let text = clampedLength > 0 ? String(utf16CodeUnits: buffer, count: clampedLength) : ""
            let now = ProcessInfo.processInfo.systemUptime

            let (unlockCallback, reminderCallback) = lock.withLock { () -> ((@Sendable () -> Void)?, (@Sendable () -> Void)?) in
                if !text.isEmpty, var currentMatcher = matcher {
                    let unlocked = currentMatcher.consume(text)
                    matcher = currentMatcher
                    if unlocked {
                        let pending = onUnlock
                        onUnlock = nil
                        return (pending, nil)
                    }
                }
                if !isAutoRepeat, reminderTracker.record(.keyPress, at: now) {
                    return (nil, onReminder)
                }
                return (nil, nil)
            }

            if let unlockCallback {
                DispatchQueue.main.async(execute: unlockCallback)
            } else if let reminderCallback {
                DispatchQueue.main.async(execute: reminderCallback)
            }
            return nil
        }

        if type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown {
            let now = ProcessInfo.processInfo.systemUptime
            let reminderCallback = lock.withLock { () -> (@Sendable () -> Void)? in
                reminderTracker.record(.pointerClick, at: now) ? onReminder : nil
            }
            if let reminderCallback {
                DispatchQueue.main.async(execute: reminderCallback)
            }
        }

        return nil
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

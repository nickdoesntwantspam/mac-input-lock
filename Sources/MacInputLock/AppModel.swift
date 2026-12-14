import AppKit
import Foundation
import Observation

@MainActor
@Observable
final class AppModel {
    enum State: Equatable {
        case idle
        case arming(secondsRemaining: Int)
        case locked
        case restored
        case error(String)
    }

    private enum DefaultsKey {
        static let unlockSequence = "unlockSequence"
        static let blockMode = "blockMode"
        static let keepScreenAwake = "keepScreenAwake"
        static let autoUnlockMinutes = "autoUnlockMinutes"
    }

    @ObservationIgnored private let blocker: InputBlocker
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let hotKey: GlobalHotKey
    @ObservationIgnored private let screenAwake: any ScreenAwakeHolding
    @ObservationIgnored private var transitionTask: Task<Void, Never>?
    @ObservationIgnored private var autoUnlockTask: Task<Void, Never>?
    @ObservationIgnored var onLockReminder: ((InputBlockMode) -> Void)?

    var state: State = .idle
    var sequenceText: String
    var blockMode: InputBlockMode {
        didSet {
            guard blockMode != oldValue else { return }
            defaults.set(blockMode.rawValue, forKey: DefaultsKey.blockMode)
        }
    }
    var keepScreenAwake: Bool {
        didSet {
            guard keepScreenAwake != oldValue else { return }
            defaults.set(keepScreenAwake, forKey: DefaultsKey.keepScreenAwake)
        }
    }
    var autoUnlockDuration: AutoUnlockDuration {
        didSet {
            guard autoUnlockDuration != oldValue else { return }
            defaults.set(autoUnlockDuration.rawValue, forKey: DefaultsKey.autoUnlockMinutes)
        }
    }

    private(set) var lockedBlockMode: InputBlockMode = .allInput
    private(set) var autoUnlockDeadline: Date?
    private(set) var errorNeedsAccessibility = false

    init(
        blocker: InputBlocker = InputBlocker(),
        defaults: UserDefaults = .standard,
        hotKey: GlobalHotKey = GlobalHotKey(),
        screenAwake: any ScreenAwakeHolding = ScreenAwakeAssertion()
    ) {
        self.blocker = blocker
        self.defaults = defaults
        self.hotKey = hotKey
        self.screenAwake = screenAwake
        sequenceText = defaults.string(forKey: DefaultsKey.unlockSequence) ?? UnlockSequence.defaultValue
        blockMode = defaults.string(forKey: DefaultsKey.blockMode)
            .flatMap(InputBlockMode.init(rawValue:)) ?? .allInput
        keepScreenAwake = defaults.bool(forKey: DefaultsKey.keepScreenAwake)
        autoUnlockDuration = AutoUnlockDuration(rawValue: defaults.integer(forKey: DefaultsKey.autoUnlockMinutes)) ?? .off
        hotKey.onPress = { [weak self] in
            self?.toggleInstantLock()
        }
    }

    var validationMessage: String? {
        do {
            _ = try UnlockSequence(sequenceText)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    var sequenceContainsNonASCII: Bool {
        (try? UnlockSequence(sequenceText))?.containsNonASCII ?? false
    }

    func saveSequence() {
        guard validationMessage == nil else { return }
        defaults.set(sequenceText, forKey: DefaultsKey.unlockSequence)
    }

    func start() {
        transitionTask?.cancel()
        autoUnlockTask?.cancel()
        autoUnlockTask = nil
        autoUnlockDeadline = nil
        errorNeedsAccessibility = false
        do {
            let sequence = try preparedSequence()
            state = .arming(secondsRemaining: 5)
            transitionTask = Task { [weak self] in
                for remaining in stride(from: 4, through: 1, by: -1) {
                    try? await Task.sleep(for: .seconds(1))
                    guard !Task.isCancelled else { return }
                    self?.state = .arming(secondsRemaining: remaining)
                }
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                self?.activate(sequence: sequence, fromHotKey: false)
            }
        } catch {
            setError(error)
        }
    }

    func cancelArming() {
        transitionTask?.cancel()
        transitionTask = nil
        errorNeedsAccessibility = false
        state = .idle
    }

    func unlockFromControls() {
        guard state == .locked else { return }
        unlock()
    }

    func stop() {
        transitionTask?.cancel()
        transitionTask = nil
        autoUnlockTask?.cancel()
        autoUnlockTask = nil
        autoUnlockDeadline = nil
        blocker.stop()
        screenAwake.release()
        hotKey.stop()
        errorNeedsAccessibility = false
        state = .idle
    }

    func toggleInstantLock() {
        switch state {
        case .locked:
            unlock()
        case .idle, .arming, .restored, .error:
            transitionTask?.cancel()
            transitionTask = nil
            autoUnlockTask?.cancel()
            autoUnlockTask = nil
            autoUnlockDeadline = nil
            errorNeedsAccessibility = false
            do {
                activate(sequence: try preparedSequence(), fromHotKey: true)
            } catch {
                setError(error)
            }
        }
    }

    private func preparedSequence() throws -> UnlockSequence {
        let sequence = try UnlockSequence(sequenceText)
        guard AccessibilityPermission.isGranted else {
            AccessibilityPermission.request()
            throw ShortcutError.accessibilityRequired
        }
        saveSequence()
        return sequence
    }

    private func activate(sequence: UnlockSequence, fromHotKey: Bool) {
        let activeMode = blockMode
        do {
            try blocker.start(
                sequence: sequence,
                mode: activeMode,
                fromHotKey: fromHotKey,
                onReminder: { [weak self] in
                    Task { @MainActor in
                        guard let self, self.state == .locked else { return }
                        self.onLockReminder?(activeMode)
                    }
                },
                onUnlock: { [weak self] in
                    Task { @MainActor in self?.unlock() }
                }
            )
            lockedBlockMode = activeMode
            if keepScreenAwake {
                screenAwake.acquire()
            } else {
                screenAwake.release()
            }
            scheduleAutoUnlockIfNeeded()
            errorNeedsAccessibility = false
            state = .locked
        } catch {
            screenAwake.release()
            setError(error)
        }
    }

    private func scheduleAutoUnlockIfNeeded() {
        autoUnlockTask?.cancel()
        autoUnlockTask = nil
        autoUnlockDeadline = nil
        guard let seconds = autoUnlockDuration.seconds else { return }
        autoUnlockDeadline = Date().addingTimeInterval(seconds)
        autoUnlockTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.unlock()
        }
    }

    private func unlock() {
        transitionTask?.cancel()
        transitionTask = nil
        autoUnlockTask?.cancel()
        autoUnlockTask = nil
        autoUnlockDeadline = nil
        blocker.stop()
        screenAwake.release()
        errorNeedsAccessibility = false
        state = .restored
        transitionTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            self?.state = .idle
        }
    }

    private func setError(_ error: Error) {
        errorNeedsAccessibility = (error as? ShortcutError) == .accessibilityRequired
            || (error as? InputBlocker.BlockerError) == .eventTapUnavailable
        state = .error(error.localizedDescription)
    }

    private enum ShortcutError: LocalizedError, Equatable {
        case accessibilityRequired

        var errorDescription: String? {
            "Accessibility access is required. Enable Mac Input Lock in System Settings → Privacy & Security → Accessibility, then try again."
        }
    }
}

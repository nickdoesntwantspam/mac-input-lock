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

    enum DefaultsKey {
        static let unlockSequence = "unlockSequence"
        /// Input-source ID of the layout active when the sequence was last saved (§4.2a).
        static let unlockSequenceLayoutID = "unlockSequenceLayoutID"
    }

    private let blocker: InputBlocker
    private let defaults: UserDefaults
    private let hotKey: GlobalHotKey
    private let layoutProvider: @MainActor () -> KeyboardLayout?
    private var transitionTask: Task<Void, Never>?
    private var lockGeneration = 0
    @ObservationIgnored private var inputSourceObserver: NSObjectProtocol?
    @ObservationIgnored private var systemLockGuard: SystemLockGuard?
    /// The last system event that released the lock, for tests and diagnostics.
    private(set) var lastSystemRelease: SystemReleaseTrigger?

    var state: State = .idle
    var sequenceText: String
    private(set) var keyboardLayout: KeyboardLayout?
    private(set) var storedSequence: String?
    private(set) var storedLayoutID: String?
    /// Increments on every successful save; the reset prompt uses it to show "saved".
    private(set) var sequenceSaveCount = 0
    /// True only for the Accessibility-permission and event-tap errors (AC1.6).
    private(set) var errorOffersAccessibilitySettings = false
    /// D7: set when main handled a tap-thread release more than 2 s late.
    private(set) var restoredFeedbackSuppressed = false

    /// Shows the control window in the `.sequenceNeedsReset` state instead of locking.
    @ObservationIgnored var onSequenceNeedsReset: (@MainActor (SequenceResetPrompt) -> Void)?

    init(
        blocker: InputBlocker = InputBlocker(),
        defaults: UserDefaults = .standard,
        hotKey: GlobalHotKey = GlobalHotKey(),
        layoutProvider: @escaping @MainActor () -> KeyboardLayout? = { KeyboardLayout.current() },
        observesInputSourceChanges: Bool = true,
        observesSystemLockEvents: Bool = true
    ) {
        self.blocker = blocker
        self.defaults = defaults
        self.hotKey = hotKey
        self.layoutProvider = layoutProvider
        // Decision 3: the stored value is shown exactly as saved; it is never trimmed,
        // replaced, or rewritten here.
        let stored = defaults.string(forKey: DefaultsKey.unlockSequence)
        storedSequence = stored
        storedLayoutID = defaults.string(forKey: DefaultsKey.unlockSequenceLayoutID)
        sequenceText = stored ?? UnlockSequence.defaultValue
        keyboardLayout = layoutProvider()
        hotKey.onPress = { [weak self] in
            self?.toggleInstantLock()
        }
        if observesSystemLockEvents {
            systemLockGuard = SystemLockGuard { [weak self] trigger in
                self?.releaseForSystemEvent(trigger)
            }
        }
        if observesInputSourceChanges {
            inputSourceObserver = DistributedNotificationCenter.default().addObserver(
                forName: KeyboardLayout.selectedInputSourceChangedNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.refreshKeyboardLayout()
                }
            }
        }
    }

    // MARK: - Validation

    var typeableCharacters: TypeableCharacters {
        keyboardLayout?.typeableCharacters ?? .asciiFallback
    }

    var sequenceValidation: SequenceValidation {
        SequenceValidator.validate(sequenceText, on: typeableCharacters)
    }

    /// The red error for the message slot (V1–V6), or nil. Start is disabled while non-nil.
    var validationMessage: String? {
        guard let issue = sequenceValidation.issue else { return nil }
        if let storedSequence, sequenceText == storedSequence, resetKind(for: issue) == .unusable {
            return SequenceValidator.savedSequenceUnusablePrefix + issue.message
        }
        return issue.message
    }

    /// The orange short-sequence warning (V7), or nil.
    var validationWarning: String? {
        sequenceValidation == .short ? SequenceValidator.shortWarning : nil
    }

    var helperText: String {
        SequenceValidator.helperText(for: sequenceText)
    }

    func refreshKeyboardLayout() {
        keyboardLayout = layoutProvider()
    }

    func saveSequence() {
        guard sequenceValidation.issue == nil else { return }
        defaults.set(sequenceText, forKey: DefaultsKey.unlockSequence)
        storedSequence = sequenceText
        if let id = keyboardLayout?.id {
            defaults.set(id, forKey: DefaultsKey.unlockSequenceLayoutID)
            storedLayoutID = id
        }
        sequenceSaveCount += 1
    }

    private func resetKind(for issue: SequenceIssue) -> SequenceResetPrompt.Kind {
        SequenceResetPrompt.kind(for: issue, storedLayoutID: storedLayoutID, currentLayoutID: keyboardLayout?.id)
    }

    // MARK: - Locking

    func start() {
        transitionTask?.cancel()
        do {
            let (sequence, layout) = try preparedSequence()
            state = .arming(secondsRemaining: 5)
            transitionTask = Task { [weak self] in
                for remaining in stride(from: 4, through: 1, by: -1) {
                    try? await Task.sleep(for: .seconds(1))
                    guard !Task.isCancelled else { return }
                    self?.state = .arming(secondsRemaining: remaining)
                }
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                self?.activate(sequence: sequence, layout: layout)
            }
        } catch {
            handlePreparationFailure(error)
        }
    }

    func cancelArming() {
        transitionTask?.cancel()
        transitionTask = nil
        state = .idle
    }

    func stop() {
        transitionTask?.cancel()
        transitionTask = nil
        blocker.stop()
        state = .idle
    }

    func toggleInstantLock() {
        switch state {
        case .locked:
            unlock()
        case .idle, .arming, .restored, .error:
            transitionTask?.cancel()
            transitionTask = nil
            do {
                let (sequence, layout) = try preparedSequence()
                activate(sequence: sequence, layout: layout)
            } catch {
                handlePreparationFailure(error)
            }
        }
    }

    /// Bug E: sleep, display sleep, screen saver, screen lock, fast user switch and power-off
    /// all end the lock (or cancel arming) so the lock screen can always be typed into.
    func releaseForSystemEvent(_ trigger: SystemReleaseTrigger) {
        switch state {
        case .locked:
            lastSystemRelease = trigger
            lockGeneration += 1
            blocker.stop()
            transitionTask?.cancel()
            transitionTask = nil
            state = .idle
        case .arming:
            lastSystemRelease = trigger
            cancelArming()
        case .idle, .restored, .error:
            // Belt and braces: the tap must never outlive a lock.
            blocker.stop()
        }
    }

    /// Re-validates against the layout active now (lock-time check, §3 and D6). An invalid
    /// value never locks and never touches defaults (Decision 3).
    private func preparedSequence() throws -> (UnlockSequence, KeyboardLayout?) {
        refreshKeyboardLayout()
        if let issue = sequenceValidation.issue {
            throw PreparationError.sequenceNeedsReset(SequenceResetPrompt(
                kind: resetKind(for: issue),
                character: issue.offendingCharacter,
                layoutName: typeableCharacters.layoutName
            ))
        }
        let sequence = try UnlockSequence(sequenceText, typeable: typeableCharacters)
        guard AccessibilityPermission.isGranted else {
            AccessibilityPermission.request()
            throw PreparationError.accessibilityRequired
        }
        // Bug A: if this launch started untrusted, the global hotkey monitor is dead until it
        // is re-installed. Do it now, without waiting for the 1 s trust poll.
        hotKey.reinstallIfTrustArrived()
        saveSequence()
        return (sequence, keyboardLayout)
    }

    private func handlePreparationFailure(_ error: Error) {
        if let preparationError = error as? PreparationError,
           case let .sequenceNeedsReset(prompt) = preparationError {
            onSequenceNeedsReset?(prompt)
            return
        }
        setError(error.localizedDescription)
    }

    private func setError(_ message: String) {
        errorOffersAccessibilitySettings = true
        state = .error(message)
    }

    private func activate(sequence: UnlockSequence, layout: KeyboardLayout?) {
        lockGeneration += 1
        let generation = lockGeneration
        do {
            try blocker.start(sequence: sequence, layout: layout) { [weak self] releasedAt in
                // Tap thread: input is already restored. Only UI catches up on main.
                Task { @MainActor in
                    self?.didRelease(generation: generation, releasedAt: releasedAt)
                }
            }
            restoredFeedbackSuppressed = false
            state = .locked
            #if DEBUG
            DebugHooks.blockMainAfterLockIfRequested()
            #endif
        } catch {
            setError(error.localizedDescription)
        }
    }

    /// Main-thread unlock (for example a hotkey press handled by the monitor). Idempotent.
    private func unlock() {
        blocker.stop()
        didRelease(generation: lockGeneration, releasedAt: ProcessInfo.processInfo.systemUptime)
    }

    /// Processes a release once. Duplicate or stale notifications are ignored.
    private func didRelease(generation: Int, releasedAt: TimeInterval) {
        guard generation == lockGeneration, state == .locked else { return }
        blocker.stop()
        restoredFeedbackSuppressed = !ReleaseTiming.showsRestoredFeedback(
            releasedAt: releasedAt,
            handledAt: ProcessInfo.processInfo.systemUptime
        )
        state = .restored
        transitionTask?.cancel()
        transitionTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            self?.state = .idle
        }
    }

    enum PreparationError: LocalizedError {
        case accessibilityRequired
        case sequenceNeedsReset(SequenceResetPrompt)

        var errorDescription: String? {
            switch self {
            case .accessibilityRequired:
                "Accessibility access is required. Enable Mac Input Lock in System Settings → Privacy & Security → Accessibility, then try again."
            case let .sequenceNeedsReset(prompt):
                prompt.message
            }
        }
    }
}

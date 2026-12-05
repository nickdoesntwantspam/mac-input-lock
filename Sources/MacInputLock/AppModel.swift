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
    @ObservationIgnored private let keepAwake: KeepAwakeController
    @ObservationIgnored private var debugSimulatedSleepObserver: NSObjectProtocol?
    @ObservationIgnored private let accessibilityGranted: @MainActor () -> Bool
    @ObservationIgnored private let requestAccessibility: @MainActor () -> Void
    /// Why the last lock or countdown ended because of the system (UX notice). In memory only:
    /// never persisted, so a relaunch never shows it. The first trigger wins.
    private(set) var lastSystemRelease: SystemRelease?
    /// Set once a window or menu has displayed the notice; closing that surface clears it.
    @ObservationIgnored private var systemReleaseNoticeShown = false

    var state: State = .idle {
        didSet {
            // Keep the display awake only while input is blocked (new in S2; 1.3.2 held no
            // assertion), capped by KeepAwakePolicy. Every unlock path leaves .locked, so
            // every path releases the assertion; a new lock resets the cap.
            if state == .locked, oldValue != .locked {
                keepAwake.lockBegan()
            } else if state != .locked, oldValue == .locked {
                keepAwake.lockEnded()
            }
        }
    }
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
        observesSystemLockEvents: Bool = true,
        displaySleepAssertion: DisplaySleepAssertion = IOPMDisplaySleepAssertion(),
        powerSource: PowerSourceMonitoring = IOPowerSourceMonitor(),
        keepAwakeScheduler: KeepAwakeScheduling = MainRunLoopKeepAwakeScheduler(),
        keepAwakePolicy: KeepAwakePolicy = .current(),
        accessibilityGranted: @escaping @MainActor () -> Bool = { AccessibilityPermission.isGranted },
        requestAccessibility: @escaping @MainActor () -> Void = { AccessibilityPermission.request() }
    ) {
        self.keepAwake = KeepAwakeController(
            assertion: displaySleepAssertion,
            powerSource: powerSource,
            scheduler: keepAwakeScheduler,
            policy: keepAwakePolicy
        )
        self.accessibilityGranted = accessibilityGranted
        self.requestAccessibility = requestAccessibility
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
        #if DEBUG
        if observesSystemLockEvents, DebugHooks.simulatedSleepEnabled() {
            debugSimulatedSleepObserver = DistributedNotificationCenter.default().addObserver(
                forName: DebugHooks.simulatedSleepNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.releaseForSystemEvent(.willSleep)
                }
            }
        }
        #endif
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
        clearSystemReleaseNotice()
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
            clearSystemReleaseNotice()
            do {
                let (sequence, layout) = try preparedSequence()
                activate(sequence: sequence, layout: layout)
            } catch {
                handlePreparationFailure(error)
            }
        }
    }

    /// Bug E: explicit sleep / lid close, screen lock, user switch and power-off end the lock
    /// (or cancel the countdown) so the lock screen can always be typed into. Idle display
    /// sleep and the screen saver can't happen while locked (display assertion) and are not
    /// triggers. Never re-locks afterwards.
    func releaseForSystemEvent(_ trigger: SystemReleaseTrigger) {
        let wasLocked: Bool
        switch state {
        case .locked:
            wasLocked = true
            lockGeneration += 1
            blocker.stop()
            transitionTask?.cancel()
            transitionTask = nil
            state = .idle
        case .arming:
            wasLocked = false
            cancelArming()
        case .idle, .restored, .error:
            // Belt and braces: the tap must never outlive a lock. Later triggers of the same
            // sequence (lid close: willSleep, then screenIsLocked) never overwrite the first.
            blocker.stop()
            MILLog.lock.notice("system event \(trigger.rawValue, privacy: .public) while not locked: no change")
            return
        }
        MILLog.lock.notice("system event \(trigger.rawValue, privacy: .public) ended the \(wasLocked ? "lock" : "countdown", privacy: .public)")
        if lastSystemRelease == nil, let group = trigger.noticeGroup {
            lastSystemRelease = SystemRelease(group: group, wasLocked: wasLocked)
            systemReleaseNoticeShown = false
        }
    }

    /// A window or menu is showing the status header. Call while it's visible.
    func systemReleaseNoticeDisplayed() {
        guard state == .idle, lastSystemRelease != nil else { return }
        systemReleaseNoticeShown = true
    }

    /// The window or menu closed. Clears the notice only if it was shown.
    func systemReleaseNoticeSurfaceClosed() {
        guard systemReleaseNoticeShown else { return }
        clearSystemReleaseNotice()
    }

    /// The notice is shown only while idle.
    var visibleSystemRelease: SystemRelease? {
        state == .idle ? lastSystemRelease : nil
    }

    private func clearSystemReleaseNotice() {
        lastSystemRelease = nil
        systemReleaseNoticeShown = false
    }

    /// applicationWillTerminate: never leave the tap or the display assertion behind.
    func prepareForTermination() {
        transitionTask?.cancel()
        transitionTask = nil
        blocker.stop()
        keepAwake.lockEnded()
    }

    /// Why the display assertion was handed back during the current lock (tests, diagnostics).
    var keepAwakeReleaseReason: KeepAwakeController.ReleaseReason? {
        keepAwake.releaseReason
    }

    /// Test seam for the cap timer and power-source changes.
    var keepAwakeController: KeepAwakeController {
        keepAwake
    }

    /// Re-validates against the layout active now (lock-time check, §3 and D6). An invalid
    /// value never locks and never touches defaults (Decision 3).
    func preparedSequence() throws -> (UnlockSequence, KeyboardLayout?) {
        refreshKeyboardLayout()
        if let issue = sequenceValidation.issue {
            throw PreparationError.sequenceNeedsReset(SequenceResetPrompt(
                kind: resetKind(for: issue),
                character: issue.offendingCharacter,
                layoutName: typeableCharacters.layoutName
            ))
        }
        let sequence = try UnlockSequence(sequenceText, typeable: typeableCharacters)
        guard accessibilityGranted() else {
            requestAccessibility()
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

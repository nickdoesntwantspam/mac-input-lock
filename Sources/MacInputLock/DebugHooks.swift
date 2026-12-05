#if DEBUG
import Foundation

/// Debug-configuration-only test hooks. This whole file is compiled out of Release builds.
enum DebugHooks {
    static let blockMainAfterLockVariable = "MIL_DEBUG_BLOCK_MAIN_AFTER_LOCK_SECONDS"

    static func blockMainAfterLockSeconds(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> TimeInterval? {
        guard let raw = environment[blockMainAfterLockVariable],
              let seconds = TimeInterval(raw.trimmingCharacters(in: .whitespaces)),
              seconds > 0 else { return nil }
        return seconds
    }

    /// QA hook for acceptance A: freeze the main thread right after entering `.locked`
    /// while the event-tap thread keeps running.
    @MainActor
    static func blockMainAfterLockIfRequested() {
        guard let seconds = blockMainAfterLockSeconds() else { return }
        DispatchQueue.main.async {
            Thread.sleep(forTimeInterval: seconds)
        }
    }
}
#endif

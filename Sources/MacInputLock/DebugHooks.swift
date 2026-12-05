#if DEBUG
import Foundation

/// Debug-configuration-only test hooks. This whole file is compiled out of Release builds.
enum DebugHooks {
    static let blockMainAfterLockVariable = "MIL_DEBUG_BLOCK_MAIN_AFTER_LOCK_SECONDS"
    /// Runner/QA override for the keep-awake cap (seconds) and low-battery threshold (percent).
    static let keepAwakeCapVariable = "MIL_DEBUG_KEEP_AWAKE_CAP_SECONDS"
    static let lowBatteryPercentVariable = "MIL_DEBUG_LOW_BATTERY_PERCENT"
    /// When "1", a distributed notification simulates NSWorkspace.willSleep (runners can't sleep).
    static let simulatedSleepVariable = "MIL_DEBUG_SIMULATED_SLEEP"
    static let simulatedSleepNotification = Notification.Name("com.nicholaswilliams.MacInputLock.debug.simulateWillSleep")

    static func keepAwakePolicy(
        base: KeepAwakePolicy,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> KeepAwakePolicy {
        var policy = base
        if let raw = environment[keepAwakeCapVariable],
           let seconds = TimeInterval(raw.trimmingCharacters(in: .whitespaces)), seconds > 0 {
            policy.maxLockDuration = seconds
        }
        if let raw = environment[lowBatteryPercentVariable],
           let percent = Int(raw.trimmingCharacters(in: .whitespaces)), (0...100).contains(percent) {
            policy.lowBatteryPercent = percent
        }
        return policy
    }

    static func simulatedSleepEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        environment[simulatedSleepVariable] == "1"
    }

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

import Foundation
import IOKit.ps

// MARK: - Keep-awake cap (decisions/2026-12-05-mil-keep-awake-while-locked.md)
//
// While locked, Mac Input Lock holds a PreventUserIdleDisplaySleep assertion so an idle display
// sleep or screen saver can't end a cleaning lock. That's new in S2 (1.3.2 held no assertion).
// The assertion is handed back to macOS after 4 hours of one continuous lock, or as soon as the
// Mac is on battery at 20% or less. Handing it back NEVER unlocks: if the Mac then sleeps, the
// existing willSleep path ends the lock with the sleep notice. Once released, it is not
// re-taken within the same lock (for example when plugged back in); a new lock starts fresh.

struct KeepAwakePolicy: Equatable, Sendable {
    var maxLockDuration: TimeInterval
    var lowBatteryPercent: Int

    static let standard = KeepAwakePolicy(maxLockDuration: 4 * 60 * 60, lowBatteryPercent: 20)

    /// Help line (PM-approved, verbatim).
    static let helpText = "While a lock is on, your Mac stays awake and the screen stays on. After 4 hours, or when the battery gets low, your Mac can sleep again, and sleeping ends the lock."

    /// Release builds always use `.standard`; Debug builds accept runner/QA overrides.
    static func current() -> KeepAwakePolicy {
        #if DEBUG
        return DebugHooks.keepAwakePolicy(base: .standard)
        #else
        return .standard
        #endif
    }

    func shouldRelease(for power: PowerSourceState) -> Bool {
        guard power.onBattery, let percent = power.batteryPercent else { return false }
        return percent <= lowBatteryPercent
    }
}

struct PowerSourceState: Equatable, Sendable {
    var onBattery: Bool
    var batteryPercent: Int?

    static let ac = PowerSourceState(onBattery: false, batteryPercent: nil)
}

@MainActor
protocol PowerSourceMonitoring: AnyObject {
    func current() -> PowerSourceState
    /// Calls `onChange` on main whenever the power source or battery level changes.
    func startObserving(_ onChange: @escaping @MainActor () -> Void)
    func stopObserving()
}

/// IOPowerSources change notifications (no polling). Observed only while a lock holds the
/// assertion.
@MainActor
final class IOPowerSourceMonitor: PowerSourceMonitoring {
    private var source: CFRunLoopSource?
    private var onChange: (@MainActor () -> Void)?

    func current() -> PowerSourceState {
        Self.read()
    }

    func startObserving(_ onChange: @escaping @MainActor () -> Void) {
        stopObserving()
        self.onChange = onChange
        let context = Unmanaged.passUnretained(self).toOpaque()
        guard let created = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else { return }
            let monitor = Unmanaged<IOPowerSourceMonitor>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated {
                monitor.onChange?()
            }
        }, context)?.takeRetainedValue() else {
            MILLog.power.error("power source notifications unavailable")
            return
        }
        source = created
        CFRunLoopAddSource(CFRunLoopGetMain(), created, .commonModes)
    }

    func stopObserving() {
        if let source {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            CFRunLoopSourceInvalidate(source)
        }
        source = nil
        onChange = nil
    }

    /// Rounded to the nearest percent (half away from zero). An unreadable reading
    /// (maximum <= 0) returns nil; KeepAwakePolicy.shouldRelease then leaves the
    /// assertion held (the fail-safe).
    nonisolated static func batteryPercent(current: Int, maximum: Int) -> Int? {
        guard maximum > 0 else { return nil }
        return Int((Double(current) * 100.0 / Double(maximum)).rounded(.toNearestOrAwayFromZero))
    }

    nonisolated static func read() -> PowerSourceState {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return .ac }
        let providing = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?
        var state = PowerSourceState(onBattery: providing == kIOPSBatteryPowerValue, batteryPercent: nil)
        guard let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else {
            return state
        }
        for powerSource in list {
            guard let description = IOPSGetPowerSourceDescription(info, powerSource)?
                .takeUnretainedValue() as? [String: Any],
                (description[kIOPSTypeKey] as? String) == kIOPSInternalBatteryType,
                let current = description[kIOPSCurrentCapacityKey] as? Int,
                let maximum = description[kIOPSMaxCapacityKey] as? Int,
                let percent = batteryPercent(current: current, maximum: maximum) else { continue }
            state.batteryPercent = percent
            break
        }
        return state
    }
}

@MainActor
protocol KeepAwakeCancellable: AnyObject {
    func cancel()
}

@MainActor
protocol KeepAwakeScheduling: AnyObject {
    func schedule(after interval: TimeInterval, _ action: @escaping @MainActor () -> Void) -> KeepAwakeCancellable
}

@MainActor
final class MainRunLoopKeepAwakeScheduler: KeepAwakeScheduling {
    private final class Token: KeepAwakeCancellable {
        var timer: Timer?
        func cancel() {
            timer?.invalidate()
            timer = nil
        }
    }

    func schedule(after interval: TimeInterval, _ action: @escaping @MainActor () -> Void) -> KeepAwakeCancellable {
        let token = Token()
        let timer = Timer(timeInterval: interval, repeats: false) { _ in
            MainActor.assumeIsolated {
                action()
            }
        }
        timer.tolerance = min(60, interval / 10)
        RunLoop.main.add(timer, forMode: .common)
        token.timer = timer
        return token
    }
}

/// Owns the display assertion for one lock at a time.
@MainActor
final class KeepAwakeController {
    enum ReleaseReason: String, Sendable {
        case maxLockDuration = "max lock duration reached"
        case lowBattery = "on battery at or below the low-battery threshold"
    }

    private let assertion: DisplaySleepAssertion
    private let powerSource: PowerSourceMonitoring
    private let scheduler: KeepAwakeScheduling
    let policy: KeepAwakePolicy
    private var timer: KeepAwakeCancellable?
    private(set) var isLockActive = false
    /// Why the assertion was handed back during the current lock (nil while held or idle).
    private(set) var releaseReason: ReleaseReason?

    init(
        assertion: DisplaySleepAssertion,
        powerSource: PowerSourceMonitoring,
        scheduler: KeepAwakeScheduling,
        policy: KeepAwakePolicy
    ) {
        self.assertion = assertion
        self.powerSource = powerSource
        self.scheduler = scheduler
        self.policy = policy
    }

    /// A new lock started: reset and take the assertion (unless the battery is already low).
    func lockBegan() {
        stopWatching()
        isLockActive = true
        releaseReason = nil
        if policy.shouldRelease(for: powerSource.current()) {
            handBack(.lowBattery)
            return
        }
        assertion.acquire()
        MILLog.power.notice("display assertion taken for lock (cap \(Int(self.policy.maxLockDuration), privacy: .public)s, battery threshold \(self.policy.lowBatteryPercent, privacy: .public)%)")
        timer = scheduler.schedule(after: policy.maxLockDuration) { [weak self] in
            self?.capReached()
        }
        powerSource.startObserving { [weak self] in
            self?.powerSourceChanged()
        }
    }

    /// The lock ended by any path.
    func lockEnded() {
        stopWatching()
        isLockActive = false
        releaseReason = nil
        if assertion.isHeld {
            assertion.release()
            MILLog.power.notice("display assertion released: lock ended")
        }
    }

    func capReached() {
        guard isLockActive, releaseReason == nil else { return }
        handBack(.maxLockDuration)
    }

    func powerSourceChanged() {
        guard isLockActive, releaseReason == nil else { return }
        if policy.shouldRelease(for: powerSource.current()) {
            handBack(.lowBattery)
        }
    }

    /// Never unlocks; sleep is simply handed back to macOS for the rest of this lock.
    private func handBack(_ reason: ReleaseReason) {
        releaseReason = reason
        stopWatching()
        assertion.release()
        MILLog.power.notice("display assertion released while still locked: \(reason.rawValue, privacy: .public)")
    }

    private func stopWatching() {
        timer?.cancel()
        timer = nil
        powerSource.stopObserving()
    }
}

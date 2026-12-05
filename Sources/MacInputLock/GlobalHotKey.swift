import AppKit

@MainActor
final class GlobalHotKey {
    var onPress: (() -> Void)?

    private var globalMonitor: Any?
    private var localMonitor: Any?
    /// S2 retest bug A: a global key monitor installed before Accessibility is granted never
    /// receives events, so after a first grant the hotkey only worked while the app was
    /// active (local monitor). Until trusted, poll and re-install the monitors once trust
    /// arrives, so no relaunch is needed.
    private var trustPollTimer: Timer?
    private let isTrusted: @MainActor () -> Bool

    init(
        startsMonitoring: Bool = true,
        isTrusted: @escaping @MainActor () -> Bool = { AccessibilityPermission.isGranted }
    ) {
        self.isTrusted = isTrusted
        if startsMonitoring {
            MILLog.logPermissions("launch")
            start()
        }
    }

    /// True while waiting for Accessibility so the global monitor can be re-installed.
    var isWaitingForTrust: Bool { trustPollTimer != nil }

    /// Re-installs both monitors if they were installed while untrusted and trust has since
    /// arrived. Returns true if it re-installed.
    @discardableResult
    func reinstallIfTrustArrived() -> Bool {
        guard isWaitingForTrust, isTrusted() else { return false }
        stop()
        start()
        MILLog.logPermissions("hotkey monitors re-installed after grant")
        return true
    }

    func start() {
        guard globalMonitor == nil, localMonitor == nil else { return }

        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard InstantLockShortcut.matches(event: event),
                  Self.shouldHandle(event) else { return }
            Task { @MainActor in
                self?.onPress?()
            }
        }

        localMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard InstantLockShortcut.matches(event: event) else { return event }
            if Self.shouldHandle(event) {
                MainActor.assumeIsolated {
                    self?.onPress?()
                }
            }
            return nil
        }

        if !isTrusted() {
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    _ = self?.reinstallIfTrustArrived()
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            trustPollTimer = timer
        }
    }

    /// Holding the shortcut counts as one press, and a press that sat in the queue for more
    /// than a second while main was busy is dropped (acceptance B, D5).
    private nonisolated static func shouldHandle(_ event: NSEvent) -> Bool {
        HotKeyPressFilter.shouldHandle(
            isRepeat: event.isARepeat,
            eventTimestamp: event.timestamp,
            now: ProcessInfo.processInfo.systemUptime
        )
    }

    func stop() {
        trustPollTimer?.invalidate()
        trustPollTimer = nil
        if let globalMonitor {
            NSEvent.removeMonitor(globalMonitor)
            self.globalMonitor = nil
        }
        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
            self.localMonitor = nil
        }
    }
}

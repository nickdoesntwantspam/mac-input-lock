import AppKit

@MainActor
final class GlobalHotKey {
    var onPress: (() -> Void)?

    private var globalMonitor: Any?
    private var localMonitor: Any?

    init(startsMonitoring: Bool = true) {
        if startsMonitoring {
            start()
        }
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

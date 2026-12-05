import AppKit
import Carbon.HIToolbox
import CoreGraphics
import IOKit
import Darwin
import Foundation

/// S2 retest bug E: input stayed blocked at the macOS lock screen after the lid closed,
/// because the HID-level event tap kept consuming keys while loginwindow was frontmost.
/// Input blocking is only for the signed-in, unlocked desktop. Any of these system events
/// releases the lock (input comes back) before the Mac sleeps or locks.
enum SystemReleaseTrigger: String, CaseIterable, Sendable {
    case willSleep
    case screensDidSleep
    case sessionDidResignActive
    case willPowerOff
    case screensaverDidStart
    case screenIsLocked

    static let screensaverDidStartName = Notification.Name("com.apple.screensaver.didstart")
    static let screenIsLockedName = Notification.Name("com.apple.screenIsLocked")

    /// Posted on `NSWorkspace.shared.notificationCenter`.
    var workspaceNotification: Notification.Name? {
        switch self {
        case .willSleep: NSWorkspace.willSleepNotification
        case .screensDidSleep: NSWorkspace.screensDidSleepNotification
        case .sessionDidResignActive: NSWorkspace.sessionDidResignActiveNotification
        case .willPowerOff: NSWorkspace.willPowerOffNotification
        case .screensaverDidStart, .screenIsLocked: nil
        }
    }

    /// Posted on `DistributedNotificationCenter.default()`.
    var distributedNotification: Notification.Name? {
        switch self {
        case .screensaverDidStart: Self.screensaverDidStartName
        case .screenIsLocked: Self.screenIsLockedName
        default: nil
        }
    }
}

/// Snapshot of the login session, read on the event-tap thread before a key is blocked.
struct SessionInputState: Equatable, Sendable {
    var screenIsLocked: Bool
    var onConsole: Bool
    var secureInputEnabled: Bool
    var secureInputOwnerIsLoginWindow: Bool

    static let unlockedDesktop = SessionInputState(
        screenIsLocked: false,
        onConsole: true,
        secureInputEnabled: false,
        secureInputOwnerIsLoginWindow: false
    )

    /// Never block keys at the lock screen / loginwindow, after fast user switching, or while
    /// loginwindow owns Secure Input. A password field in an ordinary app (Secure Input owned
    /// by that app) is still blocked, so a locked Mac can't be typed into (S2 test D).
    var requiresRelease: Bool {
        screenIsLocked || !onConsole || (secureInputEnabled && secureInputOwnerIsLoginWindow)
    }

    static func current() -> SessionInputState {
        var state = SessionInputState.unlockedDesktop
        if let session = CGSessionCopyCurrentDictionary() as? [String: Any] {
            state.screenIsLocked = (session["CGSSessionScreenIsLocked"] as? Bool) ?? false
            if let onConsole = session[kCGSessionOnConsoleKey as String] as? Bool {
                state.onConsole = onConsole
            }
        }
        state.secureInputEnabled = IsSecureEventInputEnabled()
        if state.secureInputEnabled, let pid = secureInputOwnerPID() {
            state.secureInputOwnerIsLoginWindow = isLoginWindow(pid: pid)
        }
        return state
    }

    private static func secureInputOwnerPID() -> pid_t? {
        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        guard root != 0 else { return nil }
        defer { IOObjectRelease(root) }
        guard let users = IORegistryEntryCreateCFProperty(
            root, "IOConsoleUsers" as CFString, kCFAllocatorDefault, 0
        )?.takeRetainedValue() as? [[String: Any]] else { return nil }
        for user in users {
            if let pid = user["kCGSSessionSecureInputPID"] as? Int, pid > 0 {
                return pid_t(pid)
            }
        }
        return nil
    }

    static func isLoginWindow(pid: pid_t) -> Bool {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return false }
        return isLoginWindowPath(String(cString: buffer))
    }

    static func isLoginWindowPath(_ path: String) -> Bool {
        path.hasSuffix("/loginwindow.app/Contents/MacOS/loginwindow") || path.hasSuffix("/loginwindow")
    }
}

/// Observes the system events in `SystemReleaseTrigger` and forwards them on main.
@MainActor
final class SystemLockGuard {
    private var workspaceTokens: [NSObjectProtocol] = []
    private var distributedTokens: [NSObjectProtocol] = []

    init(onTrigger: @escaping @MainActor (SystemReleaseTrigger) -> Void) {
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        let distributedCenter = DistributedNotificationCenter.default()
        for trigger in SystemReleaseTrigger.allCases {
            if let name = trigger.workspaceNotification {
                workspaceTokens.append(workspaceCenter.addObserver(forName: name, object: nil, queue: .main) { _ in
                    MainActor.assumeIsolated { onTrigger(trigger) }
                })
            }
            if let name = trigger.distributedNotification {
                distributedTokens.append(distributedCenter.addObserver(forName: name, object: nil, queue: .main) { _ in
                    MainActor.assumeIsolated { onTrigger(trigger) }
                })
            }
        }
    }

    func invalidate() {
        workspaceTokens.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        distributedTokens.forEach { DistributedNotificationCenter.default().removeObserver($0) }
        workspaceTokens = []
        distributedTokens = []
    }
}

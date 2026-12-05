import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Darwin
import Foundation
import IOKit
import IOKit.hid
import IOKit.pwr_mgt
import os

/// S2 retest bug E: input stayed blocked at the macOS lock screen after the lid closed,
/// because the HID-level event tap kept consuming keys while loginwindow was frontmost.
/// These system events end the lock (input comes back) before the Mac sleeps or locks.
///
/// Display sleep and the screen saver are deliberately NOT triggers: while locked the app holds
/// a PreventUserIdleDisplaySleep assertion, so idle cases can't happen, and a deliberate display
/// sleep (hot corner, `pmset displaysleepnow`) only ends the lock if the screen then locks, which
/// arrives as `screenIsLocked` (or trips the tap backstop on the next key).
enum SystemReleaseTrigger: String, CaseIterable, Sendable {
    case willSleep
    case screenIsLocked
    case sessionDidResignActive
    case willPowerOff

    static let screenIsLockedName = Notification.Name("com.apple.screenIsLocked")

    /// Posted on `NSWorkspace.shared.notificationCenter`.
    var workspaceNotification: Notification.Name? {
        switch self {
        case .willSleep: NSWorkspace.willSleepNotification
        case .sessionDidResignActive: NSWorkspace.sessionDidResignActiveNotification
        case .willPowerOff: NSWorkspace.willPowerOffNotification
        case .screenIsLocked: nil
        }
    }

    /// Posted on `DistributedNotificationCenter.default()`.
    var distributedNotification: Notification.Name? {
        self == .screenIsLocked ? Self.screenIsLockedName : nil
    }

    /// The notice group, or nil when no notice is shown (power-off: the app quits).
    var noticeGroup: SystemReleaseGroup? {
        switch self {
        case .willSleep: .sleep
        case .screenIsLocked: .screenLock
        case .sessionDidResignActive: .userSwitch
        case .willPowerOff: nil
        }
    }
}

enum SystemReleaseGroup: String, Sendable {
    case sleep
    case screenLock
    case userSwitch
}

/// Why the last lock (or countdown) ended because of the system. In memory only, never persisted.
struct SystemRelease: Equatable, Sendable {
    var group: SystemReleaseGroup
    /// true = was locked ("Input restored"); false = was arming ("Lock canceled").
    var wasLocked: Bool
}

// MARK: - UX copy (UX Designer spec for PR #10, 2026-12-05). Change copy only here.

enum SystemReleaseNoticeCopy {
    static func title(for release: SystemRelease) -> String {
        release.wasLocked ? "Input restored" : "Lock canceled"
    }

    static func detail(for release: SystemRelease) -> String {
        switch (release.group, release.wasLocked) {
        case (.sleep, true): "Your Mac went to sleep, so the lock ended."
        case (.screenLock, true): "Your screen locked, so the lock ended."
        case (.userSwitch, true): "You switched users, so the lock ended."
        case (.sleep, false): "Your Mac went to sleep before the countdown finished."
        case (.screenLock, false): "Your screen locked before the countdown finished."
        case (.userSwitch, false): "You switched users before the countdown finished."
        }
    }

    /// VoiceOver label for the menu-bar item while the notice is pending.
    static func statusItemLabel(for release: SystemRelease) -> String {
        guard release.wasLocked else { return "Mac Input Lock: lock canceled" }
        switch release.group {
        case .sleep: return "Mac Input Lock: input restored because your Mac went to sleep"
        case .screenLock: return "Mac Input Lock: input restored because your screen locked"
        case .userSwitch: return "Mac Input Lock: input restored because you switched users"
        }
    }

    /// SF Symbol for the status header: the .restored checkmark, or the plain idle icon.
    static func headerIcon(for release: SystemRelease) -> String {
        release.wasLocked ? "checkmark" : "lock.open"
    }
}

// MARK: - Session state (tap-thread backstop)

/// Snapshot of the login session, read on the event-tap thread before a key is blocked.
struct SessionInputState: Equatable, Sendable {
    var screenIsLocked: Bool
    var onConsole: Bool
    /// Diagnostic signal only. macOS can leave loginwindow holding Secure Input after a
    /// lock/unlock, so it never releases the lock on its own.
    var secureInputOwnerIsLoginWindow: Bool

    static let unlockedDesktop = SessionInputState(
        screenIsLocked: false,
        onConsole: true,
        secureInputOwnerIsLoginWindow: false
    )

    /// Release only when the session is actually locked or switched out
    /// (CGSSessionScreenIsLocked / kCGSessionOnConsoleKey false). A stale loginwindow Secure
    /// Input owner with an unlocked session, and a password field in an ordinary app, stay
    /// blocked (S2 test D).
    var requiresRelease: Bool {
        screenIsLocked || !onConsole
    }

    static func current() -> SessionInputState {
        var state = SessionInputState.unlockedDesktop
        if let session = CGSessionCopyCurrentDictionary() as? [String: Any] {
            state.screenIsLocked = (session["CGSSessionScreenIsLocked"] as? Bool) ?? false
            if let onConsole = session[kCGSessionOnConsoleKey as String] as? Bool {
                state.onConsole = onConsole
            }
        }
        // Diagnostic only, so looked up lazily: only when the session check already says the
        // session is locked or switched out (never on the hot path of an unlocked desktop).
        if state.requiresRelease, IsSecureEventInputEnabled(), let pid = secureInputOwnerPID() {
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

    static let loginWindowExecutablePath = "/System/Library/CoreServices/loginwindow.app/Contents/MacOS/loginwindow"

    static func isLoginWindow(pid: pid_t) -> Bool {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return false }
        return isLoginWindowPath(String(cString: buffer))
    }

    static func isLoginWindowPath(_ path: String) -> Bool {
        path == loginWindowExecutablePath
    }
}

// MARK: - Display sleep assertion (kept awake while locked; new in S2, 1.3.2 held none)

protocol DisplaySleepAssertion: AnyObject {
    var isHeld: Bool { get }
    /// Idempotent: never creates a second assertion while one is held.
    func acquire()
    /// Idempotent.
    func release()
}

final class IOPMDisplaySleepAssertion: DisplaySleepAssertion {
    static let reason = "Mac Input Lock: keyboard locked for cleaning"
    private var assertionID: IOPMAssertionID = 0
    private(set) var isHeld = false

    func acquire() {
        guard !isHeld else { return }
        var id: IOPMAssertionID = 0
        let result = IOPMAssertionCreateWithName(
            kIOPMAssertPreventUserIdleDisplaySleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            Self.reason as CFString,
            &id
        )
        if result == kIOReturnSuccess {
            assertionID = id
            isHeld = true
        } else {
            MILLog.power.error("display sleep assertion failed: \(result, privacy: .public)")
        }
    }

    func release() {
        guard isHeld else { return }
        IOPMAssertionRelease(assertionID)
        assertionID = 0
        isHeld = false
    }

    deinit { release() }
}

// MARK: - Diagnostics (no PII)

enum MILLog {
    static let permissions = Logger(subsystem: "com.nicholaswilliams.MacInputLock", category: "permissions")
    static let lock = Logger(subsystem: "com.nicholaswilliams.MacInputLock", category: "lock")
    static let power = Logger(subsystem: "com.nicholaswilliams.MacInputLock", category: "power")

    static func inputMonitoringState() -> String {
        switch IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) {
        case kIOHIDAccessTypeGranted: "granted"
        case kIOHIDAccessTypeDenied: "denied"
        default: "unknown"
        }
    }

    static func logPermissions(_ context: String) {
        let trusted = AXIsProcessTrusted()
        let inputMonitoring = inputMonitoringState()
        permissions.notice("\(context, privacy: .public): accessibilityTrusted=\(trusted, privacy: .public) inputMonitoring=\(inputMonitoring, privacy: .public)")
    }
}

// MARK: - Observer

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

// MARK: - Build identity

/// Release builds show "1.3.3". CI test builds (Info.plist has MILBuildCommit) show
/// "0.0.0 (build 123, abc1234)" so QA and Nick can tell them apart.
enum BuildInfo {
    static func displayVersion(info: [String: Any]) -> String {
        let version = info["CFBundleShortVersionString"] as? String ?? "Development"
        guard let commit = info["MILBuildCommit"] as? String, !commit.isEmpty else { return version }
        let build = info["CFBundleVersion"] as? String ?? "?"
        return "\(version) (build \(build), \(commit.prefix(7)))"
    }
}

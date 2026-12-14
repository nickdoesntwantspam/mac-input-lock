import CoreGraphics
import Foundation

enum InputBlockMode: String, CaseIterable, Equatable, Sendable {
    case allInput
    case keyboardOnly

    var shortTitle: String {
        switch self {
        case .allInput: "All input"
        case .keyboardOnly: "Keyboard only"
        }
    }

    var idleDetail: String {
        switch self {
        case .allInput:
            "Blocks keyboard, mouse, and trackpad input"
        case .keyboardOnly:
            "Blocks keyboards; mouse and trackpad stay active"
        }
    }

    var lockedTitle: String {
        switch self {
        case .allInput: "Input is locked"
        case .keyboardOnly: "Keyboard is locked"
        }
    }

    var lockedFeedbackTitle: String {
        switch self {
        case .allInput: "Input locked"
        case .keyboardOnly: "Keyboard locked"
        }
    }

    var restoredDetail: String {
        switch self {
        case .allInput:
            "Keyboard, mouse, and trackpad are active"
        case .keyboardOnly:
            "Keyboard is active again"
        }
    }

    /// Raw value for `NX_SYSDEFINED` (media, volume, and brightness keys).
    static let systemDefinedEventRawValue: UInt32 = 14

    func shouldBlock(eventType: CGEventType) -> Bool {
        switch self {
        case .allInput:
            return true
        case .keyboardOnly:
            if eventType.rawValue == Self.systemDefinedEventRawValue {
                return true
            }
            switch eventType {
            case .keyDown, .keyUp, .flagsChanged:
                return true
            default:
                return false
            }
        }
    }
}

enum AutoUnlockDuration: Int, CaseIterable, Equatable, Sendable {
    case off = 0
    case minutes5 = 5
    case minutes15 = 15
    case minutes30 = 30
    case minutes60 = 60

    var label: String {
        switch self {
        case .off: "Off"
        case .minutes5: "5 min"
        case .minutes15: "15 min"
        case .minutes30: "30 min"
        case .minutes60: "1 hour"
        }
    }

    var seconds: TimeInterval? {
        guard rawValue > 0 else { return nil }
        return TimeInterval(rawValue * 60)
    }
}

struct LockReminderTracker: Sendable {
    enum Interaction: Sendable {
        case keyPress
        case pointerClick
    }

    let gracePeriod: TimeInterval
    let burstWindow: TimeInterval
    let keyThreshold: Int
    let clickThreshold: Int
    let cooldown: TimeInterval

    private var lockedAt: TimeInterval = 0
    private var lastReminderAt: TimeInterval?
    private var recentKeys: [TimeInterval] = []
    private var recentClicks: [TimeInterval] = []

    init(
        gracePeriod: TimeInterval = 3.0,
        burstWindow: TimeInterval = 4.0,
        keyThreshold: Int = 5,
        clickThreshold: Int = 3,
        cooldown: TimeInterval = 8.0
    ) {
        self.gracePeriod = gracePeriod
        self.burstWindow = burstWindow
        self.keyThreshold = keyThreshold
        self.clickThreshold = clickThreshold
        self.cooldown = cooldown
    }

    mutating func reset(lockedAt: TimeInterval) {
        self.lockedAt = lockedAt
        lastReminderAt = nil
        recentKeys.removeAll(keepingCapacity: true)
        recentClicks.removeAll(keepingCapacity: true)
    }

    mutating func record(_ interaction: Interaction, at now: TimeInterval) -> Bool {
        guard now - lockedAt >= gracePeriod else { return false }
        if let lastReminderAt, now - lastReminderAt < cooldown {
            return false
        }

        let cutoff = now - burstWindow
        switch interaction {
        case .keyPress:
            recentKeys.removeAll { $0 < cutoff }
            recentKeys.append(now)
            guard recentKeys.count >= keyThreshold else { return false }
        case .pointerClick:
            recentClicks.removeAll { $0 < cutoff }
            recentClicks.append(now)
            guard recentClicks.count >= clickThreshold else { return false }
        }

        recentKeys.removeAll(keepingCapacity: true)
        recentClicks.removeAll(keepingCapacity: true)
        lastReminderAt = now
        return true
    }
}

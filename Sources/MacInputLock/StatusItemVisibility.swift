import AppKit

enum StatusItemVisibility {
    static func isVisible(frame: NSRect, on screen: NSScreen) -> Bool {
        let safeMenuBarAreas = [screen.auxiliaryTopLeftArea, screen.auxiliaryTopRightArea].compactMap { $0 }
        return isVisible(frame: frame, screenFrame: screen.frame, safeMenuBarAreas: safeMenuBarAreas)
    }

    static func isVisible(frame: NSRect, screenFrame: NSRect, safeMenuBarAreas: [NSRect]) -> Bool {
        guard !safeMenuBarAreas.isEmpty else {
            return screenFrame.insetBy(dx: -1, dy: -2).contains(frame)
        }
        // Allow small sub-point tolerance so scaled Retina rounding does not
        // falsely classify a visible menu-bar icon as clipped by the notch.
        return safeMenuBarAreas.contains { $0.insetBy(dx: -1, dy: -2).contains(frame) }
    }
}

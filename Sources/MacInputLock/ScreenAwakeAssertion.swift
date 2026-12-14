import Foundation
import IOKit.pwr_mgt

@MainActor
protocol ScreenAwakeHolding: AnyObject {
    func acquire()
    func release()
}

@MainActor
final class ScreenAwakeAssertion: ScreenAwakeHolding {
    nonisolated(unsafe) private var assertionID: IOPMAssertionID?

    func acquire() {
        guard assertionID == nil else { return }
        var id: IOPMAssertionID = 0
        let reason = "Mac Input Lock is keeping the display awake while input is locked." as CFString
        let status = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason,
            &id
        )
        if status == kIOReturnSuccess {
            assertionID = id
        }
    }

    func release() {
        guard let id = assertionID else { return }
        IOPMAssertionRelease(id)
        assertionID = nil
    }

    deinit {
        if let id = assertionID {
            IOPMAssertionRelease(id)
        }
    }
}

import AppKit
import Carbon.HIToolbox

@MainActor
final class GlobalHotKey {
    var onPress: (() -> Void)?

    private var hotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?

    init() {
        start()
    }

    func start() {
        guard hotKeyRef == nil, eventHandlerRef == nil else { return }

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let userData = Unmanaged.passUnretained(self).toOpaque()
        var handler: EventHandlerRef?
        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            globalHotKeyHandler,
            1,
            &eventType,
            userData,
            &handler
        )
        guard installStatus == OSStatus(noErr), let handler else { return }

        let hotKeyID = EventHotKeyID(signature: OSType(0x4D49_4C4B), id: 1) // "MILK"
        let modifiers = UInt32(controlKey | optionKey | cmdKey)
        var registeredRef: EventHotKeyRef?
        let registerStatus = RegisterEventHotKey(
            UInt32(InstantLockShortcut.keyCode),
            modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &registeredRef
        )
        guard registerStatus == OSStatus(noErr), let registeredRef else {
            RemoveEventHandler(handler)
            return
        }

        eventHandlerRef = handler
        hotKeyRef = registeredRef
    }

    func stop() {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
            self.eventHandlerRef = nil
        }
    }
}

private let globalHotKeyHandler: EventHandlerUPP = { _, _, userData in
    guard let userData else { return OSStatus(noErr) }
    let hotKey = Unmanaged<GlobalHotKey>.fromOpaque(userData).takeUnretainedValue()
    MainActor.assumeIsolated {
        hotKey.onPress?()
    }
    return OSStatus(noErr)
}

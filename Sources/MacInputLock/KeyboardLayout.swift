import Carbon.HIToolbox
import Foundation

/// The single keystroke→character function shared by validation and matching
/// (`ux/s2-flows.md` §1, rev. 2026-11-28): UCKeyTranslate on a keyboard layout from an empty
/// dead-key state, with Shift and Option as pressed (Caps Lock, Control, and Command stripped).
/// A dead-key press produces no character; it is never composed with the next key.
struct KeyboardLayout: Sendable {
    struct KeyStroke: Hashable, Sendable {
        let keyCode: UInt16
        let modifiers: KeyModifiers
    }

    private enum Backing: Sendable {
        case unicodeLayout(data: Data, keyboardType: UInt32)
        case table([KeyStroke: String])
    }

    let id: String
    let localizedName: String
    let typeableCharacters: TypeableCharacters
    private let backing: Backing

    private init(id: String, localizedName: String, backing: Backing) {
        self.id = id
        self.localizedName = localizedName
        self.backing = backing
        typeableCharacters = TypeableCharacters(layoutName: localizedName) { keyCode, modifiers in
            Self.translate(backing, keyCode: keyCode, modifiers: modifiers)
        }
    }

    /// A layout defined by a lookup table. Used by unit tests.
    init(id: String, localizedName: String, table: [KeyStroke: String]) {
        self.init(id: id, localizedName: localizedName, backing: .table(table))
    }

    /// The character used for matching while locked. Only Shift and Option are considered.
    /// Returns nil for a dead-key press (which must not reset the matcher).
    func character(keyCode: UInt16, shift: Bool, option: Bool) -> String? {
        Self.translate(backing, keyCode: keyCode, modifiers: KeyModifiers(shift: shift, option: option))
    }

    func translate(keyCode: UInt16, modifiers: KeyModifiers) -> String? {
        Self.translate(backing, keyCode: keyCode, modifiers: modifiers)
    }

    private static func translate(_ backing: Backing, keyCode: UInt16, modifiers: KeyModifiers) -> String? {
        switch backing {
        case let .table(table):
            return table[KeyStroke(keyCode: keyCode, modifiers: modifiers)]
        case let .unicodeLayout(data, keyboardType):
            return data.withUnsafeBytes { raw -> String? in
                guard let layout = raw.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else {
                    return nil
                }
                var modifierState: UInt32 = 0
                if modifiers.shift { modifierState |= UInt32((shiftKey >> 8) & 0xFF) }
                if modifiers.option { modifierState |= UInt32((optionKey >> 8) & 0xFF) }
                var deadKeyState: UInt32 = 0
                var length = 0
                var characters = [UniChar](repeating: 0, count: 8)
                // Translate with dead-key processing on, from an empty state, so a dead key is
                // recognizable: it leaves a non-zero dead-key state and yields no character.
                let status = UCKeyTranslate(
                    layout,
                    keyCode,
                    UInt16(kUCKeyActionDown),
                    modifierState,
                    keyboardType,
                    OptionBits(0),
                    &deadKeyState,
                    characters.count,
                    &length,
                    &characters
                )
                guard status == noErr, deadKeyState == 0, length > 0 else { return nil }
                return String(utf16CodeUnits: characters, count: length)
            }
        }
    }

    // MARK: - Text Input Sources

    /// The keyboard layout macOS is using now. Falls back to the current ASCII-capable layout
    /// when the active input source (for example an input method) has no Unicode layout data.
    static func current() -> KeyboardLayout? {
        if let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
           let layout = KeyboardLayout(source: source) {
            return layout
        }
        if let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue() {
            return KeyboardLayout(source: source)
        }
        return nil
    }

    /// An installed layout by input-source ID, for example `com.apple.keylayout.US`.
    static func installed(id: String) -> KeyboardLayout? {
        let filter = [kTISPropertyInputSourceID as String: id] as CFDictionary
        guard let list = TISCreateInputSourceList(filter, true)?.takeRetainedValue() as? [TISInputSource],
              let source = list.first else { return nil }
        return KeyboardLayout(source: source)
    }

    init?(source: TISInputSource) {
        guard let dataPointer = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else {
            return nil
        }
        let data = Unmanaged<CFData>.fromOpaque(dataPointer).takeUnretainedValue() as Data
        let id = Self.stringProperty(source, kTISPropertyInputSourceID) ?? "unknown"
        let name = Self.stringProperty(source, kTISPropertyLocalizedName) ?? id
        self.init(
            id: id,
            localizedName: name,
            backing: .unicodeLayout(data: data, keyboardType: UInt32(LMGetKbdType()))
        )
    }

    private static func stringProperty(_ source: TISInputSource, _ key: CFString) -> String? {
        guard let pointer = TISGetInputSourceProperty(source, key) else { return nil }
        return Unmanaged<CFString>.fromOpaque(pointer).takeUnretainedValue() as String
    }

    static let selectedInputSourceChangedNotification = Notification.Name(
        kTISNotifySelectedKeyboardInputSourceChanged as String
    )
}

import Carbon.HIToolbox
import XCTest
@testable import MacInputLock

/// Exercises the shared keystroke→character function on real macOS layouts (AC1.4).
final class KeyboardLayoutTests: XCTestCase {
    private func layout(_ id: String) throws -> KeyboardLayout {
        guard let layout = KeyboardLayout.installed(id: id) else {
            throw XCTSkip("\(id) is not installed on this machine")
        }
        return layout
    }

    private let none = KeyModifiers()
    private let shift = KeyModifiers(shift: true)
    private let option = KeyModifiers(option: true)
    private let shiftOption = KeyModifiers(shift: true, option: true)

    /// Feeds key presses through the same function the event tap uses.
    private func matches(
        _ sequence: String,
        typing strokes: [(Int, KeyModifiers)],
        on layout: KeyboardLayout
    ) throws -> Bool {
        var matcher = SequenceMatcher(sequence: try UnlockSequence(sequence, typeable: layout.typeableCharacters))
        var matched = false
        for (keyCode, modifiers) in strokes {
            guard let text = layout.character(keyCode: UInt16(keyCode), shift: modifiers.shift, option: modifiers.option) else {
                continue
            }
            matched = matcher.consume(text) || matched
        }
        return matched
    }

    func testUSAllFourLayers() throws {
        let us = try layout("com.apple.keylayout.US")
        XCTAssertEqual(us.translate(keyCode: UInt16(kVK_ANSI_U), modifiers: none), "u")
        XCTAssertEqual(us.translate(keyCode: UInt16(kVK_ANSI_U), modifiers: shift), "U")
        XCTAssertEqual(us.translate(keyCode: UInt16(kVK_ANSI_D), modifiers: option), "∂")
        XCTAssertEqual(us.translate(keyCode: UInt16(kVK_ANSI_S), modifiers: option), "ß")
        XCTAssertEqual(us.translate(keyCode: UInt16(kVK_ANSI_G), modifiers: option), "©")
        XCTAssertEqual(us.translate(keyCode: UInt16(kVK_ANSI_D), modifiers: shiftOption), "Î")
    }

    func testUSOptionDeadKeysProduceNothing() throws {
        let us = try layout("com.apple.keylayout.US")
        for keyCode in [kVK_ANSI_E, kVK_ANSI_U, kVK_ANSI_I, kVK_ANSI_N, kVK_ANSI_Grave] {
            XCTAssertNil(us.translate(keyCode: UInt16(keyCode), modifiers: option), "key \(keyCode)")
        }
    }

    func testUSValidation() throws {
        let us = try layout("com.apple.keylayout.US").typeableCharacters
        XCTAssertEqual(SequenceValidator.validate("unlock", on: us), .valid)
        XCTAssertEqual(SequenceValidator.validate("Open 2 doors!", on: us), .valid)
        XCTAssertEqual(SequenceValidator.validate("∂elta", on: us), .valid)
        XCTAssertEqual(SequenceValidator.validate("ßpass", on: us), .valid)
        XCTAssertEqual(SequenceValidator.validate("Î©", on: us), .short)
        XCTAssertEqual(SequenceValidator.validate("café", on: us).issue?.offendingCharacter, "é")
        XCTAssertEqual(SequenceValidator.validate("naïve", on: us).issue?.offendingCharacter, "ï")
    }

    func testUSMatchingIsCaseSensitiveAndOptionAware() throws {
        let us = try layout("com.apple.keylayout.US")
        // Caps Lock is never an input to the function, so it can't affect these results.
        let unlockShifted: [(Int, KeyModifiers)] = [
            (kVK_ANSI_U, shift), (kVK_ANSI_N, none), (kVK_ANSI_L, none),
            (kVK_ANSI_O, none), (kVK_ANSI_C, none), (kVK_ANSI_K, none),
        ]
        XCTAssertTrue(try matches("Unlock", typing: unlockShifted, on: us))
        XCTAssertFalse(try matches("unlock", typing: unlockShifted, on: us))

        let delta: [(Int, KeyModifiers)] = [
            (kVK_ANSI_D, option), (kVK_ANSI_E, option) /* dead key: ignored */,
            (kVK_ANSI_E, none), (kVK_ANSI_L, none), (kVK_ANSI_T, none), (kVK_ANSI_A, none),
        ]
        XCTAssertTrue(try matches("∂elta", typing: delta, on: us))

        let plainD: [(Int, KeyModifiers)] = [
            (kVK_ANSI_D, none), (kVK_ANSI_E, none), (kVK_ANSI_L, none), (kVK_ANSI_T, none), (kVK_ANSI_A, none),
        ]
        XCTAssertFalse(try matches("∂elta", typing: plainD, on: us))
    }

    func testDeadKeyLayout() throws {
        let international = try layout("com.apple.keylayout.USInternational-PC")
        XCTAssertNil(international.translate(keyCode: UInt16(kVK_ANSI_Quote), modifiers: none))
        XCTAssertEqual(international.translate(keyCode: UInt16(kVK_ANSI_A), modifiers: none), "a")
        XCTAssertEqual(SequenceValidator.validate("unlock", on: international.typeableCharacters), .valid)
    }

    func testGermanOptionLayer() throws {
        let german = try layout("com.apple.keylayout.German")
        XCTAssertEqual(german.translate(keyCode: UInt16(kVK_ANSI_Z), modifiers: none), "y")
        XCTAssertEqual(german.translate(keyCode: UInt16(kVK_ANSI_L), modifiers: option), "@")
        XCTAssertEqual(SequenceValidator.validate("Straße@1", on: german.typeableCharacters), .valid)
    }

    func testNonLatinLayout() throws {
        let russian = try layout("com.apple.keylayout.Russian")
        XCTAssertEqual(russian.translate(keyCode: UInt16(kVK_ANSI_U), modifiers: none), "г")
        XCTAssertEqual(SequenceValidator.validate("привет", on: russian.typeableCharacters), .valid)
        XCTAssertEqual(SequenceValidator.validate("日本", on: russian.typeableCharacters).issue?.offendingCharacter, "日")
    }
}

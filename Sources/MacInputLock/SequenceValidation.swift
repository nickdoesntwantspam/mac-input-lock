import Foundation

/// Modifier state passed to the keystroke→character function: Shift and Option as pressed.
/// Caps Lock, Control, and Command are intentionally absent: they are never part of the computation.
struct KeyModifiers: Hashable, Sendable {
    var shift: Bool
    var option: Bool

    init(shift: Bool = false, option: Bool = false) {
        self.shift = shift
        self.option = option
    }

    /// The four layers that make up the typeable set: none, ⇧, ⌥, ⇧⌥.
    static let allLayers: [KeyModifiers] = [
        KeyModifiers(),
        KeyModifiers(shift: true),
        KeyModifiers(option: true),
        KeyModifiers(shift: true, option: true),
    ]
}

/// The characters one keyboard layout can produce with a single key press on any of the four
/// Shift/Option layers. Dead-key presses produce nothing, so composed accents are excluded.
/// Built from the same translation used for matching while locked, so "valid" means
/// "will match on this layout".
struct TypeableCharacters: Equatable, Sendable {
    static let keyCodeRange: Range<UInt16> = 0..<128

    let layoutName: String
    let typeable: Set<Character>

    init(layoutName: String, typeable: Set<Character>) {
        self.layoutName = layoutName
        self.typeable = typeable.union([" "])
    }

    init(layoutName: String, translate: (UInt16, KeyModifiers) -> String?) {
        var typeable: Set<Character> = [" "]
        for keyCode in Self.keyCodeRange {
            for modifiers in KeyModifiers.allLayers {
                if let character = Self.singleVisibleCharacter(translate(keyCode, modifiers)) {
                    typeable.insert(character)
                }
            }
        }
        self.init(layoutName: layoutName, typeable: typeable)
    }

    /// Used only if macOS cannot report the current keyboard layout.
    static let asciiFallback = TypeableCharacters(
        layoutName: "your keyboard",
        typeable: Set((UInt32(0x20)...UInt32(0x7E)).compactMap { value in
            Unicode.Scalar(value).map { Character($0) }
        })
    )

    static func singleVisibleCharacter(_ text: String?) -> Character? {
        guard let text, text.count == 1, let character = text.first else { return nil }
        guard !character.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            return nil
        }
        return character
    }
}

/// Validation errors V1–V6 from `ux/s2-flows.md` §2.2 (rev. 2026-11-28). Copy is exact.
/// V7 is the short-sequence warning (`SequenceValidation.short`).
enum SequenceIssue: Error, Equatable, Sendable, LocalizedError {
    case empty
    case edgeSpace
    case hiddenSpace(Character)
    case controlCharacter(Character)
    case emoji(Character)
    case notTypeable(Character, layoutName: String)

    var offendingCharacter: Character? {
        switch self {
        case .empty: nil
        case .edgeSpace: " "
        case let .hiddenSpace(character),
             let .controlCharacter(character),
             let .emoji(character),
             let .notTypeable(character, _):
            character
        }
    }

    /// V6 depends on the keyboard layout; V1–V5 fail on every layout.
    var dependsOnLayout: Bool {
        if case .notTypeable = self { true } else { false }
    }

    var message: String {
        switch self {
        case .empty:
            "Enter an unlock sequence."
        case .edgeSpace:
            "Remove the space at the start or end. Spaces are allowed only between other characters."
        case .hiddenSpace:
            "Remove the hidden or special space. Use the regular space bar only, between other characters."
        case .controlCharacter:
            "Use visible characters only."
        case .emoji:
            "Emoji can't be typed while input is locked. Use letters, numbers, or symbols from your keyboard."
        case let .notTypeable(character, layoutName):
            "\(SequenceIssue.describe(character)) can't be typed with a single key press on your current keyboard (\(layoutName)). Use characters you can type with one key, with or without Shift or Option."
        }
    }

    var errorDescription: String? { message }

    /// Plain names for invisible characters, shown before the code point.
    static let invisibleCharacterNames: [UInt32: String] = [
        0x0009: "a tab",
        0x000A: "a line break",
        0x000D: "a carriage return",
        0x0020: "a space",
        0x00A0: "a non-breaking space",
        0x00AD: "a soft hyphen",
        0x2002: "an en space",
        0x2003: "an em space",
        0x2007: "a figure space",
        0x2008: "a punctuation space",
        0x2009: "a thin space",
        0x200A: "a hair space",
        0x200B: "a zero-width space",
        0x200C: "a zero-width non-joiner",
        0x200D: "a zero-width joiner",
        0x2028: "a line separator",
        0x2029: "a paragraph separator",
        0x202F: "a narrow non-breaking space",
        0x205F: "a medium mathematical space",
        0x2060: "a word joiner",
        0x3000: "an ideographic space",
        0xFEFF: "a byte order mark",
    ]

    static func codePoints(_ character: Character) -> String {
        character.unicodeScalars
            .map { String(format: "U+%04X", $0.value) }
            .joined(separator: " ")
    }

    static func isInvisible(_ character: Character) -> Bool {
        character == " " || SequenceValidator.isHiddenSpace(character) || SequenceValidator.isControl(character)
    }

    /// How a character is named in copy: visible characters in curly quotes (“é”); invisible
    /// ones by plain name then code point, e.g. "a non-breaking space (U+00A0)", or
    /// "an invisible character (U+2064)" when there is no known name. Private-use
    /// characters such as U+E000 are not invisible under isInvisible, so they are quoted.
    static func describe(_ character: Character) -> String {
        guard isInvisible(character) else { return "“\(character)”" }
        let name = character.unicodeScalars.count == 1
            ? invisibleCharacterNames[character.unicodeScalars.first!.value]
            : nil
        return "\(name ?? "an invisible character") (\(codePoints(character)))"
    }
}

enum SequenceValidation: Equatable, Sendable {
    case valid
    /// Valid, but 1–3 characters: show the orange warning, do not block (V7).
    case short
    case invalid(SequenceIssue)

    var issue: SequenceIssue? {
        if case let .invalid(issue) = self { issue } else { nil }
    }
}

enum SequenceValidator {
    static let recommendedMinimumLength = 4
    static let shortWarning = "Short sequences are easy to hit by accident. A child pressing random keys could unlock this. Use 4 or more characters to be safer."
    static let savedSequenceUnusablePrefix = "Your saved sequence can no longer be used. "

    static func validate(_ text: String, on characters: TypeableCharacters) -> SequenceValidation {
        if let issue = firstIssue(in: text, on: characters) {
            return .invalid(issue)
        }
        return text.count < recommendedMinimumLength ? .short : .valid
    }

    /// V1, then V2, then V3 anywhere (whitespace first because it is invisible), then
    /// V4 → V5 → V6 per character, scanning left to right.
    static func firstIssue(in text: String, on characters: TypeableCharacters) -> SequenceIssue? {
        guard !text.isEmpty else { return .empty }
        if text.first == " " || text.last == " " {
            return .edgeSpace
        }
        if let hidden = text.first(where: isHiddenSpace) {
            return .hiddenSpace(hidden)
        }
        for character in text {
            if isControl(character) { return .controlCharacter(character) }
            if isEmoji(character) { return .emoji(character) }
            if characters.typeable.contains(character) { continue }
            return .notTypeable(character, layoutName: characters.layoutName)
        }
        return nil
    }

    static func isHiddenSpace(_ character: Character) -> Bool {
        guard character != " ", !isEmoji(character) else { return false }
        return character.unicodeScalars.contains { scalar in
            if scalar.value == 0x20 { return false }
            if scalar.properties.isWhitespace { return true }
            switch scalar.properties.generalCategory {
            case .spaceSeparator, .lineSeparator, .paragraphSeparator, .format:
                return true
            default:
                return false
            }
        }
    }

    static func isControl(_ character: Character) -> Bool {
        character.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }

    static func isEmoji(_ character: Character) -> Bool {
        let scalars = character.unicodeScalars
        if scalars.contains(where: { $0.properties.isEmojiPresentation }) { return true }
        if scalars.contains(where: { $0.value == 0xFE0F }) { return true }
        guard let first = scalars.first, first.properties.isEmoji else { return false }
        if scalars.contains(where: { $0.value == 0x200D || $0.value == 0x20E3 }) { return true }
        return first.value >= 0x2600
    }

    /// Helper line under the field (§2.1).
    static func helperText(for text: String) -> String {
        let count = text.count
        var line = "Case-sensitive · Caps Lock is ignored · \(count) \(count == 1 ? "character" : "characters")"
        let spaces = interiorSpaceCount(in: text)
        if spaces > 0 {
            line += " · includes \(spaces) \(spaces == 1 ? "space" : "spaces")"
        }
        return line
    }

    static func interiorSpaceCount(in text: String) -> Int {
        let characters = Array(text)
        guard let first = characters.firstIndex(where: { $0 != " " }),
              let last = characters.lastIndex(where: { $0 != " " }) else { return 0 }
        return characters[first...last].filter { $0 == " " }.count
    }
}

/// What ⌃⌥⌘D (or Start) shows instead of locking when the sequence can't be typed (§4.3, §4.5).
struct SequenceResetPrompt: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        /// F3: saved by an earlier version, or fails on the layout it was saved with.
        case unusable
        /// F4b: valid when saved, but not typeable on the layout active now.
        case layoutChanged
    }

    let kind: Kind
    let character: Character?
    let layoutName: String

    var title: String {
        switch kind {
        case .unusable: "Choose a new unlock sequence"
        case .layoutChanged: "Switch keyboards or choose a new sequence"
        }
    }

    var message: String {
        let described = character.map(SequenceIssue.describe)
        switch kind {
        case .unusable:
            // §4.3: with no offending character (empty field), drop only the "contains {c}" clause.
            let reason = described.map { "Your saved sequence contains \($0), which can't be typed while input is locked. " }
                ?? "Your saved sequence can't be typed while input is locked. "
            return "Input was not locked. \(reason)Type a new sequence below, then press Start or Return to save it. Your old sequence stays saved until you do."
        case .layoutChanged:
            let subject = described.map { $0.prefix(1).uppercased() + $0.dropFirst() } ?? "A character"
            return "Input was not locked. \(subject) in your unlock sequence can't be typed on the keyboard you're using now (\(layoutName)). Switch back to the keyboard you used when you set it, or type a new sequence below and press Start."
        }
    }

    static let systemImage = "exclamationmark.lock"

    /// §4.2a: tell an old invalid value (F3) apart from a layout change (F4b).
    static func kind(for issue: SequenceIssue, storedLayoutID: String?, currentLayoutID: String?) -> Kind {
        guard issue.dependsOnLayout,
              let storedLayoutID,
              let currentLayoutID,
              storedLayoutID != currentLayoutID else { return .unusable }
        return .layoutChanged
    }
}

/// No-layout fallback only: the event's own string may reflect Caps Lock. When Caps Lock is on,
/// the case of an ASCII letter comes from Shift alone (Shift → uppercase, otherwise lowercase),
/// whatever case the event string has, so "Caps Lock is ignored" stays true.
enum CapsLockNormalizer {
    static func normalize(_ text: String, capsLock: Bool, shift: Bool) -> String {
        guard capsLock else { return text }
        return String(String.UnicodeScalarView(text.unicodeScalars.map { scalar -> Unicode.Scalar in
            switch scalar.value {
            case 0x41...0x5A where !shift: Unicode.Scalar(scalar.value + 0x20)!
            case 0x61...0x7A where shift: Unicode.Scalar(scalar.value - 0x20)!
            default: scalar
            }
        }))
    }
}

/// ⌃⌥⌘D press filtering (acceptance B and D5).
enum HotKeyPressFilter {
    static let maximumAge: TimeInterval = 1

    /// Ages outside 0...this are a clock-domain mismatch (for example a global-monitor event
    /// stamped on a clock that kept running during sleep), not a queued press.
    static let maximumPlausibleAge: TimeInterval = 30

    static func shouldHandle(isRepeat: Bool, eventTimestamp: TimeInterval, now: TimeInterval) -> Bool {
        guard !isRepeat else { return false }
        let age = now - eventTimestamp
        // S2 retest bug A: never drop a fresh press because the two clocks disagree.
        guard age >= 0, age <= maximumPlausibleAge else { return true }
        return age <= maximumAge
    }
}

/// D7: only show "Input restored" if main handles the tap-thread release promptly.
enum ReleaseTiming {
    static let restoredFeedbackWindow: TimeInterval = 2

    static func showsRestoredFeedback(releasedAt: TimeInterval, handledAt: TimeInterval) -> Bool {
        handledAt - releasedAt <= restoredFeedbackWindow
    }
}

/// Copy for the control window's "If you can't unlock" section (§7).
enum RecoveryCommands {
    static let processName = "MacInputLock"
    static let pkill = "pkill -x \(processName)"
    static let fallbackSSH = "ssh your-user-name@your-mac-name.local"

    static func ssh(userName: String?, localHostName: String?) -> String {
        guard let userName, !userName.isEmpty, let localHostName, !localHostName.isEmpty else {
            return fallbackSSH
        }
        return "ssh \(userName)@\(localHostName).local"
    }
}

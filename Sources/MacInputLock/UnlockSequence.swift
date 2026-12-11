import Foundation

struct UnlockSequence: Equatable, Sendable {
    static let defaultValue = "unlock"
    static let minimumLength = 1
    static let maximumLength = 64

    let value: String

    var containsNonASCII: Bool {
        value.unicodeScalars.contains(where: { !$0.isASCII })
    }

    init(_ value: String) throws {
        guard value.count >= Self.minimumLength else {
            throw ValidationError.tooShort
        }
        guard value.count <= Self.maximumLength else {
            throw ValidationError.tooLong
        }
        guard !value.unicodeScalars.contains(where: {
            CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format
        }) else {
            throw ValidationError.containsControlCharacter
        }
        guard !value.unicodeScalars.contains(where: { $0.properties.isEmojiPresentation }) else {
            throw ValidationError.containsEmoji
        }
        self.value = value
    }

    enum ValidationError: LocalizedError, Equatable {
        case tooShort
        case tooLong
        case containsControlCharacter
        case containsEmoji

        var errorDescription: String? {
            switch self {
            case .tooShort:
                "An unlock sequence is required."
            case .tooLong:
                "Use \(UnlockSequence.maximumLength) characters or fewer."
            case .containsControlCharacter:
                "Use visible characters only."
            case .containsEmoji:
                "Emoji cannot be typed while input is locked. Use standard keyboard characters instead."
            }
        }
    }
}

struct SequenceMatcher: Sendable {
    private let target: [Character]
    private var recent: [Character] = []

    init(sequence: UnlockSequence) {
        target = Array(sequence.value)
    }

    mutating func consume(_ text: String) -> Bool {
        for character in text {
            recent.append(character)
            if recent.count > target.count {
                recent.removeFirst(recent.count - target.count)
            }
            if recent == target {
                recent.removeAll(keepingCapacity: true)
                return true
            }
        }
        return false
    }

    mutating func reset() {
        recent.removeAll(keepingCapacity: true)
    }
}

import Foundation

struct UnlockSequence: Equatable, Sendable {
    static let defaultValue = "unlock"
    static let minimumLength = 1

    let value: String

    /// Accepts only sequences that can be typed with single keys, with or without Shift,
    /// on the given layout (spec acceptance C). Short sequences are valid.
    init(_ value: String, typeable: TypeableCharacters) throws {
        if let issue = SequenceValidator.firstIssue(in: value, on: typeable) {
            throw issue
        }
        self.value = value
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

import XCTest
@testable import MacInputLock

final class UnlockSequenceTests: XCTestCase {
    func testRejectsEmptySequence() {
        XCTAssertThrowsError(try UnlockSequence(""))
    }

    func testAcceptsSingleCharacterSequence() throws {
        let sequence = try UnlockSequence("x")
        var matcher = SequenceMatcher(sequence: sequence)

        XCTAssertTrue(matcher.consume("x"))
    }

    func testRejectsControlCharacters() {
        XCTAssertThrowsError(try UnlockSequence("abc\n"))
        XCTAssertThrowsError(try UnlockSequence("ab\u{200B}c"))
    }

    func testRejectsEmojiAndOverlyLongSequences() {
        XCTAssertThrowsError(try UnlockSequence("🔓"))
        XCTAssertThrowsError(try UnlockSequence("open🔓"))
        XCTAssertThrowsError(try UnlockSequence(String(repeating: "a", count: UnlockSequence.maximumLength + 1)))
        XCTAssertNoThrow(try UnlockSequence(String(repeating: "a", count: UnlockSequence.maximumLength)))
    }

    func testMatcherUnlocksOnExactSequence() throws {
        var matcher = SequenceMatcher(sequence: try UnlockSequence("unlock"))

        XCTAssertFalse(matcher.consume("unloc"))
        XCTAssertTrue(matcher.consume("k"))
    }

    func testMatcherIgnoresUnrelatedInput() throws {
        var matcher = SequenceMatcher(sequence: try UnlockSequence("unlock"))

        XCTAssertFalse(matcher.consume("noiseun"))
        XCTAssertFalse(matcher.consume("xxunloc"))
        XCTAssertTrue(matcher.consume("k"))
    }

    func testMatcherHandlesOverlappingPrefix() throws {
        var matcher = SequenceMatcher(sequence: try UnlockSequence("aabc"))

        XCTAssertTrue(matcher.consume("aaabc"))
    }

    func testMatcherIsCaseSensitive() throws {
        var matcher = SequenceMatcher(sequence: try UnlockSequence("Open"))

        XCTAssertFalse(matcher.consume("open"))
        XCTAssertTrue(matcher.consume("Open"))
    }

    func testMatcherSupportsUnicodeCharacters() throws {
        let sequence = try UnlockSequence("éñ")
        XCTAssertTrue(sequence.containsNonASCII)
        var matcher = SequenceMatcher(sequence: sequence)

        XCTAssertFalse(matcher.consume("é"))
        XCTAssertTrue(matcher.consume("ñ"))
    }

    func testIncorrectSequenceDoesNotUnlock() throws {
        let sequence = try UnlockSequence("open")
        var firstMatcher = SequenceMatcher(sequence: sequence)
        var secondMatcher = SequenceMatcher(sequence: sequence)

        XCTAssertFalse(firstMatcher.consume("opne"))
        XCTAssertFalse(secondMatcher.consume("nope"))
    }

    func testInstantLockShortcutRequiresExactKeyAndModifiers() {
        let required: CGEventFlags = [.maskControl, .maskAlternate, .maskCommand]

        XCTAssertTrue(InstantLockShortcut.matches(keyCode: InstantLockShortcut.keyCode, flags: required))
        XCTAssertFalse(InstantLockShortcut.matches(keyCode: 0, flags: required))
        XCTAssertFalse(InstantLockShortcut.matches(keyCode: InstantLockShortcut.keyCode, flags: [.maskCommand]))
        XCTAssertFalse(InstantLockShortcut.matches(keyCode: InstantLockShortcut.keyCode, flags: required.union(.maskShift)))
    }

    func testInstantLockShortcutIgnoresUnrelatedEventFlags() {
        let flags: CGEventFlags = [.maskControl, .maskAlternate, .maskCommand, .maskAlphaShift]

        XCTAssertTrue(InstantLockShortcut.matches(keyCode: InstantLockShortcut.keyCode, flags: flags))
    }

    func testStatusItemIsVisibleInsideNotchedScreenSafeArea() {
        let screen = NSRect(x: 0, y: 0, width: 1512, height: 982)
        let safeAreas = [
            NSRect(x: 0, y: 950, width: 663, height: 32),
            NSRect(x: 848, y: 950, width: 664, height: 32),
        ]

        XCTAssertTrue(StatusItemVisibility.isVisible(
            frame: NSRect(x: 900, y: 954, width: 34, height: 24),
            screenFrame: screen,
            safeMenuBarAreas: safeAreas
        ))
    }

    func testStatusItemAllowsSmallRetinaRoundingTolerance() {
        let screen = NSRect(x: 0, y: 0, width: 1512, height: 982)
        let safeAreas = [
            NSRect(x: 0, y: 950, width: 663, height: 32),
            NSRect(x: 848, y: 950, width: 664, height: 32),
        ]

        XCTAssertTrue(StatusItemVisibility.isVisible(
            frame: NSRect(x: 900, y: 949.5, width: 34, height: 33),
            screenFrame: screen,
            safeMenuBarAreas: safeAreas
        ))
    }

    func testStatusItemIsHiddenWhenNotchClipsIt() {
        let screen = NSRect(x: 0, y: 0, width: 1512, height: 982)
        let safeAreas = [
            NSRect(x: 0, y: 950, width: 663, height: 32),
            NSRect(x: 848, y: 950, width: 664, height: 32),
        ]

        XCTAssertFalse(StatusItemVisibility.isVisible(
            frame: NSRect(x: 830, y: 954, width: 34, height: 24),
            screenFrame: screen,
            safeMenuBarAreas: safeAreas
        ))
    }
}

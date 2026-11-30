import XCTest
@testable import MacInputLock

/// A fake U.S.-like layout: letters, digits, and some punctuation on the base/Shift layers,
/// plus ∂ (⌥D), ß (⌥S), © (⌥G), and Î (⇧⌥D) on the Option layers.
enum FakeLayouts {
    static func table(
        base: String,
        shifted: String,
        option: [UInt16: String] = [:],
        shiftOption: [UInt16: String] = [:]
    ) -> [KeyboardLayout.KeyStroke: String] {
        var table: [KeyboardLayout.KeyStroke: String] = [:]
        for (index, character) in base.enumerated() {
            table[.init(keyCode: UInt16(index), modifiers: KeyModifiers())] = String(character)
        }
        for (index, character) in shifted.enumerated() {
            table[.init(keyCode: UInt16(index), modifiers: KeyModifiers(shift: true))] = String(character)
        }
        for (keyCode, text) in option {
            table[.init(keyCode: keyCode, modifiers: KeyModifiers(option: true))] = text
        }
        for (keyCode, text) in shiftOption {
            table[.init(keyCode: keyCode, modifiers: KeyModifiers(shift: true, option: true))] = text
        }
        return table
    }

    static let usBase = "abcdefghijklmnopqrstuvwxyz0123456789-=[];',./ "
    static let usShifted = "ABCDEFGHIJKLMNOPQRSTUVWXYZ)!@#$%^&*(_+{}:\"<>? "

    static var us: KeyboardLayout {
        KeyboardLayout(
            id: "fake.US",
            localizedName: "U.S.",
            table: table(
                base: usBase,
                shifted: usShifted,
                option: [3: "∂", 18: "ß", 6: "©"],
                shiftOption: [3: "Î"]
            )
        )
    }

    static var russian: KeyboardLayout {
        KeyboardLayout(
            id: "fake.Russian",
            localizedName: "Russian",
            table: table(base: "фисвуапршолдьтщзйкыегмцчня", shifted: "ФИСВУАПРШОЛДЬТЩЗЙКЫЕГМЦЧНЯ")
        )
    }
}

final class SequenceValidationTests: XCTestCase {
    private let us = FakeLayouts.us.typeableCharacters

    private func issue(_ text: String) -> SequenceIssue? {
        SequenceValidator.validate(text, on: us).issue
    }

    func testValidationMessagesUseExactCopy() {
        XCTAssertEqual(issue("")?.message, "Enter an unlock sequence.")
        XCTAssertEqual(issue(" unlock")?.message, "Remove the space at the start or end. Spaces are allowed only between other characters.")
        XCTAssertEqual(issue("unlock ")?.message, "Remove the space at the start or end. Spaces are allowed only between other characters.")
        XCTAssertEqual(issue("un\u{00A0}lock")?.message, "Remove the hidden or special space. Use the regular space bar only, between other characters.")
        XCTAssertEqual(issue("un\u{200B}lock")?.message, "Remove the hidden or special space. Use the regular space bar only, between other characters.")
        XCTAssertEqual(issue("un\tlock")?.message, "Remove the hidden or special space. Use the regular space bar only, between other characters.")
        XCTAssertEqual(issue("un\u{0007}lock")?.message, "Use visible characters only.")
        XCTAssertEqual(issue("open🔓")?.message, "Emoji can't be typed while input is locked. Use letters, numbers, or symbols from your keyboard.")
        XCTAssertEqual(issue("café")?.message, "“é” can't be typed with a single key press on your current keyboard (U.S.). Use characters you can type with one key, with or without Shift or Option.")
        XCTAssertEqual(SequenceValidator.shortWarning, "Short sequences are easy to hit by accident. A child pressing random keys could unlock this. Use 4 or more characters to be safer.")
    }

    func testOptionLayerCharactersAreValid() {
        XCTAssertEqual(SequenceValidator.validate("∂elta", on: us), .valid)
        XCTAssertEqual(SequenceValidator.validate("ßpass", on: us), .valid)
        XCTAssertEqual(SequenceValidator.validate("Îcon©", on: us), .valid)
    }

    func testWhitespaceIsReportedBeforeLaterErrors() {
        XCTAssertEqual(issue("é\u{00A0}x"), .hiddenSpace("\u{00A0}"))
        XCTAssertEqual(issue(" é"), .edgeSpace)
        XCTAssertEqual(issue("é🔓"), .notTypeable("é", layoutName: "U.S."))
        XCTAssertEqual(issue("🔓é"), .emoji("🔓"))
    }

    func testDecomposedAccentIsRejected() {
        XCTAssertEqual(issue("cafe\u{0301}"), .notTypeable("e\u{0301}", layoutName: "U.S."))
    }

    func testInteriorSpacesAreAllowed() {
        XCTAssertEqual(SequenceValidator.validate("open sesame", on: us), .valid)
    }

    func testShortSequencesWarnButAreValid() {
        XCTAssertEqual(SequenceValidator.validate("x", on: us), .short)
        XCTAssertEqual(SequenceValidator.validate("abc", on: us), .short)
        XCTAssertEqual(SequenceValidator.validate("abcd", on: us), .valid)
        XCTAssertEqual(SequenceValidator.validate(UnlockSequence.defaultValue, on: us), .valid)
        XCTAssertNoThrow(try UnlockSequence("ab", typeable: us))
    }

    func testHelperLine() {
        XCTAssertEqual(SequenceValidator.helperText(for: "unlock"), "Case-sensitive · Caps Lock is ignored · 6 characters")
        XCTAssertEqual(SequenceValidator.helperText(for: "x"), "Case-sensitive · Caps Lock is ignored · 1 character")
        XCTAssertEqual(SequenceValidator.helperText(for: "open sesa"), "Case-sensitive · Caps Lock is ignored · 9 characters · includes 1 space")
        XCTAssertEqual(SequenceValidator.helperText(for: "a b c"), "Case-sensitive · Caps Lock is ignored · 5 characters · includes 2 spaces")
    }

    func testResetPromptCopy() {
        let unusable = SequenceResetPrompt(kind: .unusable, character: "é", layoutName: "U.S.")
        XCTAssertEqual(unusable.title, "Choose a new unlock sequence")
        XCTAssertEqual(unusable.message, "Input was not locked. Your saved sequence contains “é”, which can't be typed while input is locked. Type a new sequence below, then press Start or Return to save it. Your old sequence stays saved until you do.")

        let emptyField = SequenceResetPrompt(kind: .unusable, character: nil, layoutName: "U.S.")
        XCTAssertEqual(emptyField.message, "Input was not locked. Your saved sequence can't be typed while input is locked. Type a new sequence below, then press Start or Return to save it. Your old sequence stays saved until you do.")
        XCTAssertNil(SequenceIssue.empty.offendingCharacter)

        let layoutChanged = SequenceResetPrompt(kind: .layoutChanged, character: "q", layoutName: "Russian")
        XCTAssertEqual(layoutChanged.title, "Switch keyboards or choose a new sequence")
        XCTAssertEqual(layoutChanged.message, "Input was not locked. “q” in your unlock sequence can't be typed on the keyboard you're using now (Russian). Switch back to the keyboard you used when you set it, or type a new sequence below and press Start.")
    }

    func testResetPromptNamesInvisibleCharacters() {
        let nbsp = SequenceResetPrompt(kind: .unusable, character: "\u{00A0}", layoutName: "U.S.")
        XCTAssertEqual(nbsp.message, "Input was not locked. Your saved sequence contains a non-breaking space (U+00A0), which can't be typed while input is locked. Type a new sequence below, then press Start or Return to save it. Your old sequence stays saved until you do.")
        XCTAssertEqual(SequenceIssue.describe("\u{202F}"), "a narrow non-breaking space (U+202F)")
        XCTAssertEqual(SequenceIssue.describe("\u{200B}"), "a zero-width space (U+200B)")
        XCTAssertEqual(SequenceIssue.describe("\u{200C}"), "a zero-width non-joiner (U+200C)")
        XCTAssertEqual(SequenceIssue.describe("\u{200D}"), "a zero-width joiner (U+200D)")
        XCTAssertEqual(SequenceIssue.describe("\u{FEFF}"), "a byte order mark (U+FEFF)")
        XCTAssertEqual(SequenceIssue.describe("\t"), "a tab (U+0009)")
        XCTAssertEqual(SequenceIssue.describe("\u{2002}"), "an en space (U+2002)")
        XCTAssertEqual(SequenceIssue.describe("\u{2003}"), "an em space (U+2003)")
        XCTAssertEqual(SequenceIssue.describe("\u{2009}"), "a thin space (U+2009)")
        XCTAssertEqual(SequenceIssue.describe("\u{3000}"), "an ideographic space (U+3000)")
        XCTAssertEqual(SequenceIssue.describe(" "), "a space (U+0020)")
        XCTAssertEqual(SequenceIssue.describe("\u{2064}"), "an invisible character (U+2064)")
        XCTAssertEqual(SequenceIssue.describe("é"), "“é”")

        let layoutChanged = SequenceResetPrompt(kind: .layoutChanged, character: "\u{00A0}", layoutName: "Russian")
        XCTAssertTrue(layoutChanged.message.hasPrefix("Input was not locked. A non-breaking space (U+00A0) in your unlock sequence"))
    }

    /// V6 `.notTypeable` would lowercase-name an invisible character, but V3/V4 run first.
    /// U+00A0 and unnamed format characters are `.hiddenSpace`. U+E000 is not invisible,
    /// so it can reach V6, quoted, and capitalization would be a no-op.
    func testPlainNamedInvisiblesAreCaughtBeforeNotTypeable() {
        XCTAssertEqual(issue("un\u{00A0}lock"), .hiddenSpace("\u{00A0}"))
        XCTAssertEqual(issue("un\u{2064}lock"), .hiddenSpace("\u{2064}"))
        XCTAssertEqual(issue("un\u{0007}lock"), .controlCharacter("\u{0007}"))

        XCTAssertEqual(issue("un\u{E000}lock"), .notTypeable("\u{E000}", layoutName: "U.S."))
        XCTAssertEqual(SequenceIssue.describe("\u{E000}"), "“\u{E000}”")
        XCTAssertEqual(
            issue("un\u{E000}lock")?.message,
            "“\u{E000}” can't be typed with a single key press on your current keyboard (U.S.). Use characters you can type with one key, with or without Shift or Option."
        )
    }

    func testFallbackMatchingIgnoresCapsLockForASCIILetters() throws {
        // Caps Lock on: case comes from Shift alone, whatever the event string says.
        XCTAssertEqual(CapsLockNormalizer.normalize("U", capsLock: true, shift: false), "u")
        XCTAssertEqual(CapsLockNormalizer.normalize("u", capsLock: true, shift: false), "u")
        XCTAssertEqual(CapsLockNormalizer.normalize("U", capsLock: true, shift: true), "U")
        XCTAssertEqual(CapsLockNormalizer.normalize("u", capsLock: true, shift: true), "U")
        // Caps Lock off: unchanged.
        XCTAssertEqual(CapsLockNormalizer.normalize("U", capsLock: false, shift: true), "U")
        XCTAssertEqual(CapsLockNormalizer.normalize("u", capsLock: false, shift: false), "u")
        // Non-letters and non-ASCII letters: unchanged.
        XCTAssertEqual(CapsLockNormalizer.normalize("1", capsLock: true, shift: false), "1")
        XCTAssertEqual(CapsLockNormalizer.normalize("É", capsLock: true, shift: false), "É")

        // Typing "Unlock" with Caps Lock on (Shift on the U only), for both possible
        // Caps+Shift event strings ("U" and "u") and Caps-only strings in either case.
        for shiftedU in ["U", "u"] {
            for rest in [["N", "L", "O", "C", "K"], ["n", "l", "o", "c", "k"]] {
                var matcher = SequenceMatcher(sequence: try UnlockSequence("Unlock", typeable: .asciiFallback))
                let events: [(String, Bool)] = [(shiftedU, true)] + rest.map { ($0, false) }
                var matched = false
                for (text, shift) in events {
                    matched = matcher.consume(CapsLockNormalizer.normalize(text, capsLock: true, shift: shift)) || matched
                }
                XCTAssertTrue(matched, "Caps+Shift event \(shiftedU), rest \(rest)")
            }
        }
    }

    func testResetKindDistinguishesLayoutChange() {
        let notTypeable = SequenceIssue.notTypeable("q", layoutName: "Russian")
        XCTAssertEqual(SequenceResetPrompt.kind(for: notTypeable, storedLayoutID: nil, currentLayoutID: "ru"), .unusable)
        XCTAssertEqual(SequenceResetPrompt.kind(for: notTypeable, storedLayoutID: "ru", currentLayoutID: "ru"), .unusable)
        XCTAssertEqual(SequenceResetPrompt.kind(for: notTypeable, storedLayoutID: "us", currentLayoutID: "ru"), .layoutChanged)
        XCTAssertEqual(SequenceResetPrompt.kind(for: .emoji("🔓"), storedLayoutID: "us", currentLayoutID: "ru"), .unusable)
    }

    func testHotKeyFilterIgnoresRepeatsAndStalePresses() {
        XCTAssertTrue(HotKeyPressFilter.shouldHandle(isRepeat: false, eventTimestamp: 100, now: 100.2))
        XCTAssertTrue(HotKeyPressFilter.shouldHandle(isRepeat: false, eventTimestamp: 100, now: 101))
        XCTAssertFalse(HotKeyPressFilter.shouldHandle(isRepeat: true, eventTimestamp: 100, now: 100))
        XCTAssertFalse(HotKeyPressFilter.shouldHandle(isRepeat: false, eventTimestamp: 100, now: 101.01))
    }

    func testRestoredFeedbackOnlyWithinTwoSeconds() {
        XCTAssertTrue(ReleaseTiming.showsRestoredFeedback(releasedAt: 10, handledAt: 10.05))
        XCTAssertTrue(ReleaseTiming.showsRestoredFeedback(releasedAt: 10, handledAt: 12))
        XCTAssertFalse(ReleaseTiming.showsRestoredFeedback(releasedAt: 10, handledAt: 12.5))
        XCTAssertNil(InputFeedbackPolicy.feedback(from: .locked, to: .restored, suppressRestored: true))
        XCTAssertEqual(InputFeedbackPolicy.feedback(from: .locked, to: .restored, suppressRestored: false), .restored)
    }

    func testRecoveryCommands() throws {
        XCTAssertEqual(RecoveryCommands.ssh(userName: "nick", localHostName: "Nicks-MacBook-Pro"), "ssh nick@Nicks-MacBook-Pro.local")
        XCTAssertEqual(RecoveryCommands.ssh(userName: nil, localHostName: "Mac"), "ssh your-user-name@your-mac-name.local")
        XCTAssertEqual(RecoveryCommands.ssh(userName: "nick", localHostName: ""), "ssh your-user-name@your-mac-name.local")
        XCTAssertEqual(RecoveryCommands.pkill, "pkill -x MacInputLock")

        let plistURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/Info.plist")
        let plist = try XCTUnwrap(NSDictionary(contentsOf: plistURL))
        XCTAssertEqual(plist["CFBundleExecutable"] as? String, RecoveryCommands.processName)
    }

    func testSequenceResetWindowReason() {
        let reason = ControlWindowReason.sequenceNeedsReset(
            SequenceResetPrompt(kind: .unusable, character: "é", layoutName: "U.S.")
        )
        XCTAssertEqual(reason.title, "Choose a new unlock sequence")
        XCTAssertEqual(reason.systemImage, "exclamationmark.lock")
        XCTAssertEqual(reason.dismissButtonTitle, "Not Now")
        XCTAssertEqual(ControlWindowReason.sequenceSavedTitle, "Mac Input Lock")
        XCTAssertEqual(ControlWindowReason.sequenceSavedMessage, "New unlock sequence saved.")
    }

    #if DEBUG
    func testDebugHookParsesEnvironment() {
        let key = DebugHooks.blockMainAfterLockVariable
        XCTAssertEqual(key, "MIL_DEBUG_BLOCK_MAIN_AFTER_LOCK_SECONDS")
        XCTAssertEqual(DebugHooks.blockMainAfterLockSeconds(environment: [key: "30"]), 30)
        XCTAssertNil(DebugHooks.blockMainAfterLockSeconds(environment: [key: "0"]))
        XCTAssertNil(DebugHooks.blockMainAfterLockSeconds(environment: [key: "abc"]))
        XCTAssertNil(DebugHooks.blockMainAfterLockSeconds(environment: [:]))
    }
    #endif
}

@MainActor
final class AppModelSequenceTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() async throws {
        suiteName = "MacInputLockTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
    }

    private func makeModel(layout: KeyboardLayout = FakeLayouts.us) -> AppModel {
        AppModel(
            blocker: InputBlocker(),
            defaults: defaults,
            hotKey: GlobalHotKey(startsMonitoring: false),
            layoutProvider: { layout },
            observesInputSourceChanges: false
        )
    }

    func testInvalidStoredSequenceIsKeptAndPromptsInsteadOfLocking() {
        defaults.set("🔓open", forKey: AppModel.DefaultsKey.unlockSequence)
        let model = makeModel()
        var prompts: [SequenceResetPrompt] = []
        model.onSequenceNeedsReset = { prompts.append($0) }

        XCTAssertEqual(model.sequenceText, "🔓open")
        XCTAssertEqual(
            model.validationMessage,
            "Your saved sequence can no longer be used. Emoji can't be typed while input is locked. Use letters, numbers, or symbols from your keyboard."
        )

        model.saveSequence()
        model.toggleInstantLock()
        model.start()

        XCTAssertEqual(defaults.string(forKey: AppModel.DefaultsKey.unlockSequence), "🔓open")
        XCTAssertNil(defaults.string(forKey: AppModel.DefaultsKey.unlockSequenceLayoutID))
        XCTAssertEqual(model.state, .idle)
        XCTAssertEqual(prompts.count, 2)
        XCTAssertEqual(prompts.first?.kind, .unusable)
        XCTAssertEqual(prompts.first?.character, "🔓")
        XCTAssertFalse(model.errorOffersAccessibilitySettings)
    }

    func testOptionLayerSequenceFromOlderVersionIsStillValid() {
        defaults.set("∂elta", forKey: AppModel.DefaultsKey.unlockSequence)
        let model = makeModel()

        XCTAssertNil(model.validationMessage)
        XCTAssertNil(model.validationWarning)
    }

    func testLayoutChangeUsesSwitchKeyboardsPrompt() {
        defaults.set("unlock", forKey: AppModel.DefaultsKey.unlockSequence)
        defaults.set("fake.US", forKey: AppModel.DefaultsKey.unlockSequenceLayoutID)
        let model = makeModel(layout: FakeLayouts.russian)
        var prompts: [SequenceResetPrompt] = []
        model.onSequenceNeedsReset = { prompts.append($0) }

        XCTAssertEqual(
            model.validationMessage,
            "“u” can't be typed with a single key press on your current keyboard (Russian). Use characters you can type with one key, with or without Shift or Option."
        )
        model.toggleInstantLock()

        XCTAssertEqual(prompts.first?.kind, .layoutChanged)
        XCTAssertEqual(prompts.first?.layoutName, "Russian")
        XCTAssertEqual(defaults.string(forKey: AppModel.DefaultsKey.unlockSequence), "unlock")
        XCTAssertEqual(model.state, .idle)
    }

    func testSavingValidSequenceStoresLayoutID() {
        let model = makeModel()
        model.sequenceText = "open sesame"
        model.saveSequence()

        XCTAssertEqual(defaults.string(forKey: AppModel.DefaultsKey.unlockSequence), "open sesame")
        XCTAssertEqual(defaults.string(forKey: AppModel.DefaultsKey.unlockSequenceLayoutID), "fake.US")
        XCTAssertEqual(model.sequenceSaveCount, 1)
    }

    func testShortSequenceWarnsAndSaves() {
        let model = makeModel()
        model.sequenceText = "abc"

        XCTAssertNil(model.validationMessage)
        XCTAssertEqual(model.validationWarning, SequenceValidator.shortWarning)
        model.saveSequence()
        XCTAssertEqual(defaults.string(forKey: AppModel.DefaultsKey.unlockSequence), "abc")
    }
}

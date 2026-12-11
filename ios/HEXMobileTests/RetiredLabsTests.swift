import XCTest
@testable import HEX

/// Settings › Labs, pruned for Jex (`RetiredLabs`): once per App Group, each retired switch's
/// stored value goes, so it reads its default; every kept setting's key and value stay.
@MainActor
final class RetiredLabsTests: XCTestCase {
    private let suiteName = "RetiredLabsTests"
    private var defaults: UserDefaults!

    override func setUp() async throws {
        defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
    }

    func testRetiredSwitchesReadTheirDefaultsAndKeptOnesStay() {
        let keyboard = FullKeyboardSettings(defaults: defaults)
        keyboard.trackpad2D = true
        keyboard.trackpadHaptics = true
        keyboard.deletesSwipedWordsLetterByLetter = true
        keyboard.hideWordSuggestions = true
        keyboard.swipeMoreLanguages = true
        keyboard.germanSpatialAutocorrect = true
        keyboard.koreanKeyboard = true
        keyboard.quickAccents = true
        keyboard.dvorakPunctuation = true
        keyboard.emojiLettersUnderEmojiKey = true
        keyboard.spatialAutocorrect = false
        keyboard.animateSuggestions = false
        HinglishSettings(defaults: defaults).isEnabled = true
        GreeklishSettings(defaults: defaults).isEnabled = true
        TwoLanguageDictationSettings(defaults: defaults).isEnabled = true
        TypingJournalSettings(defaults: defaults).learnsPerLanguage = true
        // Kept: Labs and Settings › Keyboard, stored under their old keys.
        keyboard.commaPeriodKeys = true
        keyboard.emojiShortcodes = true
        keyboard.twoThumbSelection = true
        keyboard.coreHapticsKeyTicks = true
        keyboard.keyboardThemesEnabled = true
        keyboard.joinsKeyboardWhenUnfolded = true
        keyboard.cursorSpeed = .fast
        keyboard.longPressDelay = .ms300
        keyboard.incognito = true
        keyboard.numberRow = true

        RetiredLabs.applyOnce(to: defaults)

        XCTAssertFalse(keyboard.trackpad2D)
        XCTAssertFalse(keyboard.trackpadHaptics)
        XCTAssertFalse(keyboard.deletesSwipedWordsLetterByLetter)
        XCTAssertFalse(keyboard.hideWordSuggestions)
        XCTAssertFalse(keyboard.swipeMoreLanguages)
        XCTAssertFalse(keyboard.germanSpatialAutocorrect)
        XCTAssertFalse(keyboard.koreanKeyboard)
        XCTAssertFalse(keyboard.quickAccents)
        XCTAssertFalse(keyboard.dvorakPunctuation)
        XCTAssertFalse(HinglishSettings(defaults: defaults).isEnabled)
        XCTAssertFalse(GreeklishSettings(defaults: defaults).isEnabled)
        XCTAssertFalse(TwoLanguageDictationSettings(defaults: defaults).isEnabled)
        XCTAssertFalse(TypingJournalSettings(defaults: defaults).learnsPerLanguage)
        XCTAssertFalse(keyboard.emojiLettersUnderEmojiKey, "ABC back at the bar's leading end")
        XCTAssertTrue(keyboard.spatialAutocorrect, "promoted")
        XCTAssertTrue(keyboard.animateSuggestions, "promoted")

        XCTAssertTrue(keyboard.commaPeriodKeys)
        XCTAssertTrue(keyboard.emojiShortcodes)
        XCTAssertTrue(keyboard.twoThumbSelection)
        XCTAssertTrue(keyboard.coreHapticsKeyTicks)
        XCTAssertTrue(keyboard.keyboardThemesEnabled)
        XCTAssertTrue(keyboard.joinsKeyboardWhenUnfolded)
        XCTAssertEqual(keyboard.cursorSpeed, .fast)
        XCTAssertEqual(keyboard.longPressDelay, .ms300)
        XCTAssertTrue(keyboard.incognito)
        XCTAssertTrue(keyboard.numberRow)
    }

    /// Once only: a switch set after the pruning (a simulator scene's launch argument) stays.
    func testRunsOncePerAppGroup() {
        RetiredLabs.applyOnce(to: defaults)
        let keyboard = FullKeyboardSettings(defaults: defaults)
        keyboard.dvorakPunctuation = true
        RetiredLabs.applyOnce(to: defaults)
        XCTAssertTrue(keyboard.dvorakPunctuation)
    }
}

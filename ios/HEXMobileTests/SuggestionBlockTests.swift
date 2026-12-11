import UIKit
import XCTest
@testable import HEX

/// Labs › Don't suggest words: hold a suggested word, tap Don't suggest, and it never shows in
/// the strip or goes in by itself again, while what you type stays yours.
@MainActor
final class SuggestionBlockTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        suiteName = "SuggestionBlockTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
    }

    /// A deterministic dictionary: `UITextChecker`'s answers vary between iOS versions.
    private final class StubChecker: TextChecking {
        var valid: Set<String> = []
        var guessTable: [String: [String]] = [:]
        var completionTable: [String: [String]] = [:]
        func isWordValid(_ word: String) -> Bool { valid.contains(word.lowercased()) }
        func guesses(for word: String) -> [String] { guessTable[word.lowercased()] ?? [] }
        func completions(for prefix: String) -> [String] { completionTable[prefix.lowercased()] ?? [] }
    }

    private func stubbed(_ configure: (StubChecker) -> Void) -> AutocorrectEngine {
        let checker = StubChecker()
        configure(checker)
        return AutocorrectEngine(checker: checker, learnedWords: LearnedWordsStore(defaults: defaults))
    }

    private func fix(_ engine: AutocorrectEngine, _ typed: String) -> String? {
        engine.replacementOnSpace(beforeInput: typed, field: .text, autocorrectionType: .default)?.replacement
    }

    private func strip(_ engine: AutocorrectEngine, _ typed: String) -> [String] {
        engine.suggestions(beforeInput: typed, field: .text, autocorrectionType: .default).map(\.replacement)
    }

    // MARK: - The saved list

    func testTheLabIsOffByDefaultAndOffAppliesNothing() {
        let settings = SuggestionBlockSettings(defaults: defaults)
        XCTAssertFalse(settings.isEnabled)
        settings.block("Ship")
        XCTAssertEqual(settings.words, ["ship"], "kept lowercased")
        XCTAssertTrue(settings.active.isEmpty, "off: saved, but nothing blocked")
        settings.isEnabled = true
        XCTAssertTrue(settings.active.blocks("SHIP"))
    }

    func testBlockingIsReversibleAndTheListStaysTidy() {
        let settings = SuggestionBlockSettings(defaults: defaults)
        settings.block("ducking")
        settings.block(" Ducking ")
        settings.block("")
        settings.block(String(repeating: "a", count: SuggestionBlockSettings.maxWordLength + 1))
        settings.block("shop")
        XCTAssertEqual(settings.words, ["ducking", "shop"])
        settings.unblock("Ducking")
        XCTAssertEqual(settings.words, ["shop"])

        settings.words = (0..<(SuggestionBlockSettings.maxWordCount + 5)).map { "w\($0)" }
        XCTAssertEqual(settings.words.count, SuggestionBlockSettings.maxWordCount)
        XCTAssertEqual(settings.words.last, "w\(SuggestionBlockSettings.maxWordCount + 4)", "the newest are kept")
    }

    func testTheStripLosesBlockedOffersButNeverWhatYouTyped() {
        let list = SuggestionBlockList(["ship", "to"])
        let offered = [
            KeyboardSuggestion(displayText: "“ship”", replacement: "ship", kind: .keepLiteral),
            KeyboardSuggestion(displayText: "Ship", replacement: "Ship", kind: .primary(autoReplace: true)),
            KeyboardSuggestion(displayText: "shop", replacement: "shop", kind: .secondary),
            KeyboardSuggestion(displayText: "up to", replacement: "up to", kind: .nextWord),
            KeyboardSuggestion(displayText: "ship", replacement: "ship", kind: .revert),
        ]
        XCTAssertEqual(list.filtered(offered).map(\.kind), [.keepLiteral, .secondary, .revert])
        XCTAssertEqual(SuggestionBlockList().filtered(offered), offered)
    }

    // MARK: - Autocorrect

    func testABlockedWordIsNeverSuggestedNorPutInBySpace() {
        let autocorrect = stubbed {
            $0.valid = ["ship", "shop", "shipping", "shipment"]
            $0.guessTable = ["shiy": ["ship", "shop"]]
            $0.completionTable = ["shi": ["ship", "shipping", "shipment"]]
        }
        XCTAssertEqual(fix(autocorrect, "shiy"), "ship")
        autocorrect.blockedSuggestions = SuggestionBlockList(["ship", "shipping"])
        XCTAssertNotEqual(fix(autocorrect, "shiy"), "ship")
        XCTAssertFalse(strip(autocorrect, "shiy").dropFirst().contains { $0.lowercased() == "ship" })
        XCTAssertFalse(strip(autocorrect, "shi").contains { ["ship", "shipping"].contains($0.lowercased()) })
        XCTAssertFalse(autocorrect.mayOffer("Ship"))

        autocorrect.blockedSuggestions = SuggestionBlockList()
        XCTAssertEqual(fix(autocorrect, "shiy"), "ship", "taken back, offered again")
    }

    func testABlockedWordTypedInFullStaysAsTyped() {
        let autocorrect = stubbed { $0.guessTable = ["teh": ["the"]] }
        XCTAssertEqual(fix(autocorrect, "teh"), "the")
        autocorrect.blockedSuggestions = SuggestionBlockList(["teh"])
        XCTAssertNil(fix(autocorrect, "teh"), "you typed it: never corrected away")
        XCTAssertEqual(strip(autocorrect, "teh").first, "teh", "the left slot keeps what you typed")
    }

    func testYourOwnTextReplacementsStillApply() {
        let autocorrect = stubbed { _ in }
        autocorrect.loadLexiconEntries([("omw", "on my way")])
        autocorrect.blockedSuggestions = SuggestionBlockList(["on my way"])
        XCTAssertEqual(fix(autocorrect, "omw"), "on my way")
    }

    func testTheWorkersSearchNeverAllowsABlockedWord() {
        let autocorrect = stubbed { _ in }
        autocorrect.blockedSuggestions = SuggestionBlockList(["every"])
        let search = autocorrect.suggestionSearch(token: "ever", before: "ever", predictionModel: nil)
        XCTAssertFalse(search.allows("Every"))
        XCTAssertTrue(search.allows("everything"))
        XCTAssertTrue(autocorrect.neverOffered.contains("every"), "the decoders' never-suggest list")
    }

    /// A strip search already running when a word is blocked publishes without it.
    func testAnInFlightStripSearchPublishesWithoutTheBlockedWord() async throws {
        let model = try XCTUnwrap(TypingDecoderModel.bundled("en"))
        let target = FixtureTextTarget()
        target.autocapitalizationType = UITextAutocapitalizationType.none
        let autocorrect = AutocorrectEngine(checker: SystemTextChecker(), learnedWords: LearnedWordsStore(defaults: defaults))
        autocorrect.decoder = TypingDecoder(model: model)
        let engine = FullKeyboardEngine(suggestionExecution: .background, target: target, autocorrect: autocorrect)
        engine.width = 402
        engine.letterOdds = model
        var now = 100.0
        engine.clock = { now += 0.08; return now }
        engine.configureForField()

        func tap(_ kind: KeyKind) throws {
            let frame = try XCTUnwrap(engine.layout.key(kind)).frame
            let point = CGPoint(x: frame.midX, y: frame.midY)
            engine.touchBegan(id: 1, at: point)
            engine.touchEnded(id: 1, at: point)
        }
        func drain() async {
            engine.suggestionWorker.queue.sync {}
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(25))
        }

        for letter in "thi" { try tap(.character(String(letter))) }
        await drain()
        let offered = engine.suggestions.filter { $0.kind != .keepLiteral }.map(\.replacement)
        XCTAssertFalse(offered.isEmpty, "the strip completes \"thi\"")

        try tap(.delete)
        await drain()
        try tap(.character("i"))
        // The search for "thi" is queued; block everything it will offer, and what was typed.
        engine.autocorrect.blockedSuggestions = SuggestionBlockList(offered + ["thi"])
        await drain()
        let shown = engine.suggestions
        XCTAssertFalse(shown.contains { $0.kind != .keepLiteral && engine.autocorrect.blockedSuggestions.blocks($0.replacement) }, "\(shown)")
        XCTAssertEqual(shown.first?.kind, .keepLiteral, "what you typed stays")
        XCTAssertEqual(shown.first?.replacement, "thi")
    }

    // MARK: - The keyboard

    private func keyboard(_ target: FixtureTextTarget? = nil) -> FullKeyboardView {
        let view = FullKeyboardView(model: KeyboardViewModel(), target: target ?? FixtureTextTarget(text: ""))
        view.suggestionBlockSettings = SuggestionBlockSettings(defaults: defaults)
        view.frame = CGRect(x: 0, y: 0, width: 402, height: 262)
        view.layoutIfNeeded()
        view.syncSettings(FullKeyboardSettings(defaults: defaults))
        return view
    }

    private func held(_ word: String, _ kind: KeyboardSuggestion.Kind = .nextWord) -> KeyboardSuggestion {
        KeyboardSuggestion(displayText: word, replacement: word, kind: kind)
    }

    func testHoldingASuggestionOffersDontSuggestOnlyWithTheLabOn() throws {
        let group = try XCTUnwrap(defaults)
        let off = keyboard()
        off.offerVocabulary(held("the"))
        XCTAssertNil(off.vocabularyNotice, "off: holding a suggestion does nothing, as before")

        group.set(true, forKey: "experiments.suggestionBlocks")
        let view = keyboard()
        view.offerVocabulary(held("the"))
        XCTAssertEqual(view.vocabularyNotice, KeyboardStripNotice(title: "“the”", detail: "Never suggested again", button: "Don't suggest"))
        view.stripView.onOpenNotice?()
        XCTAssertNil(view.vocabularyNotice)
        XCTAssertEqual(group.stringArray(forKey: "suggestionBlocks.words"), ["the"])
        XCTAssertTrue(view.engine.autocorrect.blockedSuggestions.blocks("The"))
        XCTAssertFalse(view.engine.suggestions.contains { $0.kind != .keepLiteral && $0.replacement.lowercased() == "the" })

        // What you typed keeps its hold, Add to vocabulary.
        view.offerVocabulary(held("zorblatix", .keepLiteral))
        XCTAssertEqual(view.vocabularyNotice?.button, "Add to vocabulary")
        XCTAssertNil(view.suggestionBlockOffer)
        // Taken back (as Add to vocabulary and Labs' list do).
        view.unblockSuggestion("the")
        XCTAssertFalse(view.engine.autocorrect.blockedSuggestions.blocks("the"))
        XCTAssertEqual(group.stringArray(forKey: "suggestionBlocks.words"), [])
    }

    func testIncognitoBlocksForNowAndWritesNothing() throws {
        let group = try XCTUnwrap(defaults)
        group.set(true, forKey: "experiments.suggestionBlocks")
        group.set(true, forKey: KeyboardIncognito.key)
        let view = keyboard()
        view.offerVocabulary(held("and", .secondary))
        XCTAssertEqual(view.vocabularyNotice?.detail, "Not saved while Incognito is on")
        view.stripView.onOpenNotice?()
        XCTAssertNil(group.stringArray(forKey: "suggestionBlocks.words"), "nothing written")
        XCTAssertTrue(view.engine.autocorrect.blockedSuggestions.blocks("and"), "still blocked in this keyboard")
        view.syncSettings(FullKeyboardSettings(defaults: defaults))
        XCTAssertTrue(view.engine.autocorrect.blockedSuggestions.blocks("and"), "a settings sync keeps it")
        view.unblockSuggestion("and")
        XCTAssertNil(group.stringArray(forKey: "suggestionBlocks.words"), "taking it back writes nothing either")
    }

    func testChangingToASecureFieldCancelsPendingBlock() {
        let target = FixtureTextTarget()
        SuggestionBlockSettings(defaults: defaults).isEnabled = true
        let view = keyboard(target)
        view.offerVocabulary(held("ship"))
        XCTAssertEqual(view.suggestionBlockOffer, "ship")
        target.isSecureTextEntry = true
        view.stripView.onOpenNotice?()
        XCTAssertNil(view.suggestionBlockOffer)
        XCTAssertTrue(SuggestionBlockSettings(defaults: defaults).words.isEmpty)
    }

    func testNeverOfferedInLiteralFieldsNorForYourOwnSlots() throws {
        let group = try XCTUnwrap(defaults)
        group.set(true, forKey: "experiments.suggestionBlocks")
        let password = FixtureTextTarget(text: "")
        password.isSecureTextEntry = true
        let secure = keyboard(password)
        secure.offerVocabulary(held("the"))
        XCTAssertNil(secure.suggestionBlockOffer)

        let url = FixtureTextTarget(text: "")
        url.keyboardType = .URL
        let address = keyboard(url)
        address.offerVocabulary(held("the"))
        XCTAssertNil(address.suggestionBlockOffer)

        let view = keyboard()
        for kind: KeyboardSuggestion.Kind in [.emoji, .revert] {
            view.offerVocabulary(held("the", kind))
            XCTAssertNil(view.suggestionBlockOffer, "\(kind)")
        }
        XCTAssertNil(group.stringArray(forKey: "suggestionBlocks.words"))
    }
}

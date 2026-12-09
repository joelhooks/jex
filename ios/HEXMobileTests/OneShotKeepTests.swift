import UIKit
import XCTest
@testable import HEX

/// The first explicit keep persists the word, from upstream anomalyco/hex c81acad3 (MIT): its
/// one-shot keep and the learned-words store's persistence contract (the existing JSON
/// format, the 10,000-word cap and the 256 KiB byte budget keeping the newest suffix). The
/// rest of that commit (async suggestions, tap Gaussians, the compact Polish list, the
/// it/pt/nb models) isn't taken.
@MainActor
final class OneShotKeepTests: XCTestCase {
    private final class Checker: TextChecking {
        func isWordValid(_ word: String) -> Bool { ["hello", "the", "world"].contains(word.lowercased()) }
        func guesses(for word: String) -> [String] { [] }
        func completions(for prefix: String) -> [String] { [] }
    }

    private func autocorrect(defaults: UserDefaults? = nil) -> AutocorrectEngine {
        AutocorrectEngine(checker: Checker(), learnedWords: LearnedWordsStore(defaults: defaults))
    }

    func testFirstExplicitKeepSurvivesFreshEngineAndLegacyJSON() throws {
        let name = "OneShotKeep-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        // Existing installations use a bare JSON string array; no migration is required.
        defaults.set(try JSONEncoder().encode(["quorv"]), forKey: LearnedWordsStore.defaultsKey)
        let first = autocorrect(defaults: defaults)
        XCTAssertEqual(first.replacementOnSpace(beforeInput: "teh", field: .text, autocorrectionType: .default)?.replacement, "the")
        first.suppressAndKeep("teh")
        let fresh = autocorrect(defaults: defaults)
        XCTAssertTrue(fresh.learnedWords.contains("quorv"))
        XCTAssertTrue(fresh.learnedWords.contains("teh"))
        XCTAssertNil(fresh.replacementOnSpace(beforeInput: "teh", field: .text, autocorrectionType: .default))
    }

    func testFirstQuotedKeepAndImmediateRevertBothPersist() throws {
        for revert in [false, true] {
            let name = "AsyncKeep-" + UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
            defer { defaults.removePersistentDomain(forName: name) }
            let target = FixtureTextTarget()
            target.autocapitalizationType = UITextAutocapitalizationType.none
            let corrector = autocorrect(defaults: defaults)
            corrector.decoder = TypingDecoder(model: try XCTUnwrap(TypingDecoderModel.bundled("en")))
            let engine = FullKeyboardEngine(target: target, autocorrect: corrector)
            var time = 100.0
            engine.clock = { time }
            engine.configureForField()
            func tap(_ kind: KeyKind) throws {
                let frame = try XCTUnwrap(engine.layout.key(kind)).frame
                let point = CGPoint(x: frame.midX, y: frame.midY)
                engine.touchBegan(id: 1, at: point)
                engine.touchEnded(id: 1, at: point)
                time += 0.1
            }
            for letter in "teh" { try tap(.character(String(letter))) }
            if revert {
                try tap(.space)
                XCTAssertEqual(target.text, "the ")
                try tap(.delete)
                XCTAssertEqual(engine.suggestions.first?.kind, .revert)
            } else {
                XCTAssertEqual(engine.suggestions.first?.kind, .keepLiteral)
            }
            engine.acceptSuggestion(try XCTUnwrap(engine.suggestions.first))
            let fresh = autocorrect(defaults: defaults)
            XCTAssertTrue(fresh.learnedWords.contains("teh"))
            XCTAssertNil(fresh.replacementOnSpace(beforeInput: "teh", field: .text, autocorrectionType: .default))
        }
    }

    func testKeptWordsLoadTenThousandUsingExistingJSONFormat() throws {
        let name = "KeepCap-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let words = (0..<10_001).map { "keptword\($0)" }
        defaults.set(try JSONEncoder().encode(words), forKey: LearnedWordsStore.defaultsKey)
        let store = LearnedWordsStore(defaults: defaults)
        XCTAssertEqual(store.words.count, 10_000)
        XCTAssertFalse(store.contains(words[0]))
        XCTAssertTrue(store.contains(words[10_000]))
        store.recordExplicitKeep("anotherword")
        XCTAssertEqual(LearnedWordsStore(defaults: defaults).words.count, 10_000)
        XCTAssertTrue(LearnedWordsStore(defaults: defaults).contains("anotherword"))
    }

    func testLearnedWordsByteBudgetKeepsNewestSuffixWithJSONEscapes() throws {
        XCTAssertEqual(LearnedWordsStore.maxBytes, 256 * 1024)
        let name = "KeepBytes-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let words = (0..<10_000).map { "keptword\($0)" }
        defaults.set(try JSONEncoder().encode(words), forKey: LearnedWordsStore.defaultsKey)
        let store = LearnedWordsStore(defaults: defaults)
        // A large imported word forces thousands of evictions in one save. UTF-8 and JSON
        // escaping must both count, without encoding the remaining array per eviction.
        let newest = String(repeating: "é\"\\/\u{0001}", count: 12_000)
        store.learn(newest)
        let data = try XCTUnwrap(defaults.data(forKey: LearnedWordsStore.defaultsKey))
        XCTAssertLessThanOrEqual(data.count, 256 * 1024)
        XCTAssertLessThan(store.words.count, 9_000)
        XCTAssertGreaterThan(store.words.count, 1)
        XCTAssertEqual(store.words.last, newest)
        XCTAssertEqual(Array(store.words.dropLast()), Array(words.suffix(store.words.count - 1)))
        XCTAssertFalse(store.contains(words[0]))
        XCTAssertEqual(LearnedWordsStore(defaults: defaults).words, store.words)
        store.learn(String(repeating: "x", count: LearnedWordsStore.maxBytes))
        XCTAssertTrue(store.words.isEmpty)
        XCTAssertEqual(defaults.data(forKey: LearnedWordsStore.defaultsKey), Data("[]".utf8))
    }
}

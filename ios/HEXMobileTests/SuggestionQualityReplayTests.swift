import CryptoKit
import UIKit
import XCTest
@testable import HEX

/// Same reference sentences as the typing gate, clean key-centre taps instead of noisy taps.
/// A clean context at each word keeps an earlier autocorrect from poisoning later measurements.
@MainActor
final class SuggestionQualityReplayTests: XCTestCase {
    private struct Input: Decodable {
        struct Item: Decodable {
            let set: String?
            let language: String
            let want: String
        }
        let width: Double
        let items: [Item]
    }

    private struct Hits {
        var hit = 0
        var total = 0
        private var digest = SHA256()

        mutating func record(_ found: Bool, strip: [KeyboardSuggestion]) {
            total += 1
            if found { hit += 1 }
            // Fingerprint the ordered strip, not just hits, so tied hit rates don't hide a change.
            digest.update(data: Data("\(strip.count)\n".utf8))
            for candidate in strip {
                let text = candidate.displayText
                digest.update(data: Data("\(text.utf8.count):\(text)\(candidate.willAutoReplace ? 1 : 0)\n".utf8))
            }
        }

        struct Report: Encodable {
            let hit: Int
            let total: Int
            let stripSHA256: String
        }

        var report: Report {
            Report(hit: hit, total: total, stripSHA256: digest.finalize().map { String(format: "%02x", $0) }.joined())
        }
    }

    func testTopThreeOnHeldOutTyping() throws {
        let env = ProcessInfo.processInfo.environment
        guard let folder = env["HEX_TYPING_GATE"], env["HEX_TYPING_GATE_LANGUAGE"] == "en" else {
            throw XCTSkip("run the English typing gate to measure suggestions")
        }
        XCTAssertEqual(env["SWIFT_DETERMINISTIC_HASHING"], "1")
        let output = URL(fileURLWithPath: folder, isDirectory: true)
        let input = try JSONDecoder().decode(Input.self, from: Data(contentsOf: output.appendingPathComponent("input.json")))
        let model = try XCTUnwrap(TypingDecoderModel.bundled("en"))
        let checker = SystemTextChecker()
        checker.warmUp()
        let suite = "SuggestionQualityReplayTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let target = FixtureTextTarget()
        let autocorrect = AutocorrectEngine(checker: checker, learnedWords: LearnedWordsStore(defaults: defaults))
        autocorrect.decoder = TypingDecoder(model: model)
        let engine = FullKeyboardEngine(suggestionExecution: .immediate, target: target, autocorrect: autocorrect)
        engine.width = CGFloat(input.width)
        engine.letterOdds = model
        engine.language = .english
        var now: TimeInterval = 1000
        engine.clock = { now }
        engine.configureForField()

        func press(_ key: KeyKind) throws {
            let frame = try XCTUnwrap(engine.layout.key(key), "missing replay key").frame
            let point = CGPoint(x: frame.midX, y: frame.midY)
            now += 0.5
            engine.touchBegan(id: 1, at: point)
            engine.touchEnded(id: 1, at: point)
        }
        func normal(_ word: String) -> String {
            word.lowercased().replacingOccurrences(of: "’", with: "'")
        }
        func record(_ expected: String, in hits: inout Hits) {
            let strip = Array(engine.suggestions.prefix(3))
            hits.record(strip.contains { normal($0.replacement) == normal(expected) }, strip: strip)
        }
        func setContext(_ text: String) {
            while target.hasText { target.deleteBackward() }
            target.insertText(text)
            engine.textDidChange()
        }
        var prefixes = Array(repeating: Hits(), count: 3)
        var next = Hits()
        var seen: Set<String> = []
        for item in input.items where item.language == "en" && item.set == "clean" && seen.insert(item.want).inserted {
            let words = item.want.split(separator: " ").map(String.init)
            var context = ""
            for (i, word) in words.enumerated() {
                setContext(context)
                for (j, letter) in word.lowercased().prefix(3).enumerated() {
                    // English's apostrophe has no letter key. Do not score later prefixes of it.
                    guard letter.isASCII, letter.isLetter else { break }
                    try press(.character(String(letter)))
                    record(word, in: &prefixes[j])
                }
                context += word
                if i + 1 < words.count {
                    setContext(context)
                    try press(.space)
                    record(words[i + 1], in: &next)
                }
                context += " "
            }
        }
        XCTAssertFalse(seen.isEmpty)
        XCTAssertTrue(prefixes.allSatisfy { $0.total > 0 })
        XCTAssertGreaterThan(next.total, 0)
        let report = ["prefix1": prefixes[0].report, "prefix2": prefixes[1].report,
                      "prefix3": prefixes[2].report, "nextWord": next.report]
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        // No reference sentences or candidate strings leave the test process.
        try encoder.encode(report).write(to: output.appendingPathComponent("suggestions-en.json"), options: .atomic)
    }
}

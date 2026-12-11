import QuartzCore
import XCTest
@testable import HEX

/// Stable FNV-1a digest for synthetic benchmark outputs. 0xff and 0xfe cannot
/// occur in UTF-8, so both item and result boundaries affect the digest.
struct KeyboardBenchmarkChecksum {
    private(set) var value: UInt64 = 14695981039346656037

    mutating func record(_ words: [String]) {
        for word in words {
            for b in word.utf8 { value = (value ^ UInt64(b)) &* 1099511628211 }
            value = (value ^ 255) &* 1099511628211
        }
        value = (value ^ 254) &* 1099511628211
    }
}

/// Run with TEST_RUNNER_JEX_PERFORMANCE=1 and SWIFT_OPTIMIZATION_LEVEL=-O.
/// Compare builds with identical settings on the same destination. The checksum covers the output
/// in order, outside the timed region. No real typing or model data is logged.
@MainActor
final class KeyboardPerformanceTests: XCTestCase {
    private let sentence = "we should meet before dinner tonight and then take a walk around the park together"
        .split(separator: " ").map(String.init)

    private func benchmark(_ name: String, samples: Int, _ body: (Int) -> [String]) throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["JEX_PERFORMANCE"] == "1")
        var times = [Double]()
        var checksum = KeyboardBenchmarkChecksum()
        for i in -1..<samples {
            let start = CACurrentMediaTime()
            let words = body(max(i, 0))
            let elapsed = (CACurrentMediaTime() - start) * 1_000
            if i < 0 { continue }
            times.append(elapsed)
            checksum.record(words)
        }
        times.sort()
        print("JEX-PERF \(name) n=\(samples) p50_ms=\(times[samples / 2]) p95_ms=\(times[samples * 95 / 100]) checksum=\(checksum.value)")
    }

    func testSingleWordAndMultiwordFilteringAgree() {
        let filter = OffensiveWords(entries: ["café": .swear, "red flag": .slur])
        for allow in [true, false] {
            XCTAssertEqual(filter.blocks("CAFÉ", allowSwearing: allow), !allow)
            XCTAssertEqual(filter.blocks("a-café", allowSwearing: allow), !allow)
            XCTAssertTrue(filter.blocks("Flag", allowSwearing: allow, after: "RED"))
            XCTAssertTrue(filter.blocks("red-flag", allowSwearing: allow))
            XCTAssertFalse(filter.blocks("flag", allowSwearing: allow, after: "green"))
            XCTAssertFalse(filter.blocks("", allowSwearing: allow, after: "red"))
        }
    }

    func testFilteredPrefixCompletions() throws {
        let model = try XCTUnwrap(TypingDecoderModel.bundled("en"))
        let filter = OffensiveWords.bundled("en")
        let prefixes = sentence.flatMap { word in
            (1...min(word.count, 6)).map { String(word.prefix($0)) }
        }
        try benchmark("completions", samples: 100) { i in
            let previous = sentence[i % sentence.count]
            return prefixes.flatMap { prefix in
                model.completions(of: prefix, after: previous, allowing: {
                    !filter.blocks($0, allowSwearing: false, after: previous)
                })
            }
        }
    }

    func testSentenceContextPreservesPunctuationRules() {
        let before = "Old sentence! «We’re»   ‘going’ to (Café), today"
        XCTAssertEqual(ContextLanguageModel.sentenceWords(before, dropsLast: true),
                       ["We're", "going'", "to", "Café"])
        XCTAssertEqual(ContextLanguageModel.sentenceWords("I'm here ", dropsLast: true), ["I'm", "here"])
        XCTAssertEqual(ContextLanguageModel.sentenceWords("Hi. Word", dropsLast: false), ["Word"])
    }

    func testContextPreparation() throws {
        let inputs = sentence.indices.map { sentence.prefix($0 + 1).joined(separator: " ") }
        try benchmark("context", samples: 200) { _ in
            inputs.flatMap { ContextLanguageModel.sentenceWords($0, dropsLast: true) }
        }
    }

    func testSequentialPredictions() throws {
        guard let model = ContextLanguageModel.bundled else { throw XCTSkip("Optional model absent") }
        let contexts = sentence.indices.map { Array(sentence.prefix($0 + 1)) }
        try benchmark("next-word", samples: 300) { i in
            model.nextWords(after: contexts[i % contexts.count], count: 3, allowing: { _ in true })
        }
    }
}

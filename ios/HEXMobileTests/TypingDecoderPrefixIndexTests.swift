import CoreGraphics
import Foundation
import XCTest
@testable import HEX

/// Exact equivalence, edge-case, Unicode, memory-budget, dynamic-filtering,
/// and concurrency tests for `TypingDecoderModel`'s two-level prefix index and
/// miss-pruned galloping `narrow`.
@MainActor
final class TypingDecoderPrefixIndexTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() async throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TypingDecoderPrefixIndexTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        tempDir = nil
    }

    // MARK: - Reference Helpers

    private struct SplitMix64 {
        private var state: UInt64

        init(seed: UInt64) {
            self.state = seed
        }

        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }

        mutating func int(in range: Range<Int>) -> Int {
            let span = UInt64(range.upperBound - range.lowerBound)
            return range.lowerBound + Int(next() % span)
        }
    }

    private final class FailureCollector: @unchecked Sendable {
        private let lock = NSLock()
        private var messages: [String] = []

        func record(_ message: String) {
            lock.lock()
            messages.append(message)
            lock.unlock()
        }

        func snapshot() -> [String] {
            lock.lock()
            defer { lock.unlock() }
            return messages
        }
    }

    /// Original two-pass binary search `narrow` kept here as an exact oracle.
    private nonisolated static func legacyNarrow<Words: TypingDecoderWords>(
        _ words: Words,
        _ lo: Int,
        _ hi: Int,
        depth: Int,
        byte target: Int
    ) -> (Int, Int) {
        var a = lo
        var b = hi
        while a < b {
            let mid = (a + b) / 2
            if words.byte(mid, depth) < target { a = mid + 1 } else { b = mid }
        }
        var c = a
        var d = hi
        while c < d {
            let mid = (c + d) / 2
            if words.byte(mid, depth) <= target { c = mid + 1 } else { d = mid }
        }
        return (a, c)
    }

    private static func appendUInt32(_ value: UInt32, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private struct SyntheticLetter {
        let scalar: Unicode.Scalar
        let code: UInt8
        let baseCode: UInt8
    }

    private struct SyntheticWord {
        let codes: [UInt8]
        let unigram: UInt8
    }

    /// Builds a valid `HXTM` v3 file in `tempDir` for deterministic synthetic edge-case tests.
    private func makeSyntheticModel(
        name: String,
        language: String = "en",
        alphabet: [SyntheticLetter],
        words: [SyntheticWord]
    ) throws -> TypingDecoderModel {
        let sortedWords = words.sorted { $0.codes.lexicographicallyPrecedes($1.codes) }
        var blob = Data()
        var offsets: [UInt32] = [0]
        offsets.reserveCapacity(sortedWords.count + 1)
        for entry in sortedWords {
            blob.append(contentsOf: entry.codes)
            offsets.append(UInt32(blob.count))
        }

        var data = Data()
        Self.appendUInt32(0x4D54_5848, to: &data) // "HXTM"
        Self.appendUInt32(3, to: &data)
        Self.appendUInt32(UInt32(sortedWords.count), to: &data)
        Self.appendUInt32(0, to: &data) // no bigrams
        Self.appendUInt32(UInt32(blob.count), to: &data)
        Self.appendUInt32(UInt32(alphabet.count), to: &data)
        var langBytes = Array(language.utf8.prefix(4))
        while langBytes.count < 4 { langBytes.append(0) }
        data.append(contentsOf: langBytes)

        for entry in alphabet {
            Self.appendUInt32(entry.scalar.value, to: &data)
            data.append(entry.code)
            data.append(entry.baseCode)
            data.append(0)
            data.append(0)
        }
        for offset in offsets { Self.appendUInt32(offset, to: &data) }
        for entry in sortedWords { data.append(entry.unigram) }
        let pad = (4 - data.count % 4) % 4
        if pad > 0 { data.append(contentsOf: [UInt8](repeating: 0, count: pad)) }
        for _ in 0...sortedWords.count { Self.appendUInt32(0, to: &data) }
        data.append(blob)

        let url = tempDir.appendingPathComponent("\(name).hextm")
        try data.write(to: url)
        return try XCTUnwrap(TypingDecoderModel(url: url), "synthetic HXTM \(name) should load")
    }

    // MARK: - Bundled Model Exhaustive Equivalence

    func testBundledModelsPrefixIndexMatchesLegacyNarrow() throws {
        let languages = ["en", "de", "es", "fr", "it", "nb", "pl", "pt"]
        var checked = 0

        for lang in languages {
            guard let model = TypingDecoderModel.bundled(lang) else { continue }
            checked += 1

            XCTAssertTrue(model.prefixIndex.hasSecondLevel, "\(lang) should build two-level prefix index")
            XCTAssertLessThanOrEqual(
                model.prefixIndex.byteCount,
                32_768,
                "\(lang) prefix index must stay well within keyboard memory budget"
            )

            let maxCode = model.characters.count - 1
            // Exhaustive depth 0 check including out-of-range targets.
            for target in -2...(maxCode + 2) {
                let actual = model.narrow(0, model.wordCount, depth: 0, byte: target)
                let expected = Self.legacyNarrow(model, 0, model.wordCount, depth: 0, byte: target)
                XCTAssertEqual(actual.0, expected.0, "\(lang) depth=0 lo mismatch for target=\(target)")
                XCTAssertEqual(actual.1, expected.1, "\(lang) depth=0 hi mismatch for target=\(target)")
            }

            // Exhaustive depth 1 check across every non-empty first letter and all targets.
            for c1 in 1...maxCode {
                let (lo1, hi1) = model.narrow(0, model.wordCount, depth: 0, byte: c1)
                guard lo1 < hi1 else { continue }
                for target in -2...(maxCode + 2) {
                    let actual = model.narrow(lo1, hi1, depth: 1, byte: target)
                    let expected = Self.legacyNarrow(model, lo1, hi1, depth: 1, byte: target)
                    XCTAssertEqual(actual.0, expected.0, "\(lang) depth=1 c1=\(c1) target=\(target) lo mismatch")
                    XCTAssertEqual(actual.1, expected.1, "\(lang) depth=1 c1=\(c1) target=\(target) hi mismatch")
                }
            }

            // Partial sub-ranges at depth 0 and 1 must fall back to binary search identically.
            var rng = SplitMix64(seed: 0x51A7_0001 ^ UInt64(checked))
            for _ in 0..<80 {
                let c1 = rng.int(in: 1..<(maxCode + 1))
                let (lo1, hi1) = model.narrow(0, model.wordCount, depth: 0, byte: c1)
                guard hi1 - lo1 > 2 else { continue }
                let subLo = rng.int(in: lo1..<(hi1 - 1))
                let subHi = rng.int(in: subLo..<(hi1 + 1))
                for target in [0, 1, rng.int(in: 1..<(maxCode + 1)), maxCode + 1] {
                    let a0 = model.narrow(subLo, subHi, depth: 0, byte: target)
                    let e0 = Self.legacyNarrow(model, subLo, subHi, depth: 0, byte: target)
                    XCTAssertEqual(a0.0, e0.0)
                    XCTAssertEqual(a0.1, e0.1)

                    let a1 = model.narrow(subLo, subHi, depth: 1, byte: target)
                    let e1 = Self.legacyNarrow(model, subLo, subHi, depth: 1, byte: target)
                    XCTAssertEqual(a1.0, e1.0)
                    XCTAssertEqual(a1.1, e1.1)
                }
            }

            // Deep narrowing (depths 2..6), singletons, empty, and inverted ranges.
            for _ in 0..<200 {
                let idx = rng.int(in: 0..<model.wordCount)
                var lo = 0
                var hi = model.wordCount
                for depth in 0..<6 {
                    let exact = model.byte(idx, depth)
                    let probeTargets = [-1, 0, 1, exact, rng.int(in: 1..<(maxCode + 1)), maxCode + 1]
                    for target in probeTargets {
                        let actual = model.narrow(lo, hi, depth: depth, byte: target)
                        let expected = Self.legacyNarrow(model, lo, hi, depth: depth, byte: target)
                        XCTAssertEqual(actual.0, expected.0, "\(lang) idx=\(idx) depth=\(depth) target=\(target)")
                        XCTAssertEqual(actual.1, expected.1, "\(lang) idx=\(idx) depth=\(depth) target=\(target)")
                    }
                    guard exact > 0 else { break }
                    (lo, hi) = model.narrow(lo, hi, depth: depth, byte: exact)
                }
            }

            // Empty and inverted ranges match legacy narrow verbatim.
            for (lo, hi) in [(0, 0), (10, 10), (12, 8)] {
                for target in [-1, 1, 2, maxCode] {
                    let actual = model.narrow(lo, hi, depth: 0, byte: target)
                    let expected = Self.legacyNarrow(model, lo, hi, depth: 0, byte: target)
                    XCTAssertEqual(actual.0, expected.0)
                    XCTAssertEqual(actual.1, expected.1)
                }
            }
        }

        XCTAssertGreaterThan(checked, 0, "expected at least one bundled .hextm model in test host")
    }

    // MARK: - Synthetic Edge Cases, Unicode & Wide-Alphabet Fallback

    func testSyntheticHextmEdgeCasesAndWideAlphabetFallback() throws {
        // 1. Empty model (wordCount == 0).
        let emptyAlphabet: [SyntheticLetter] = [
            SyntheticLetter(scalar: "'", code: 1, baseCode: 1),
            SyntheticLetter(scalar: "a", code: 2, baseCode: 2),
            SyntheticLetter(scalar: "b", code: 3, baseCode: 3),
            SyntheticLetter(scalar: "é", code: 4, baseCode: 2),
        ]
        let emptyModel = try makeSyntheticModel(name: "empty", alphabet: emptyAlphabet, words: [])
        for depth in 0...2 {
            for target in -1...5 {
                let actual = emptyModel.narrow(0, 0, depth: depth, byte: target)
                let expected = Self.legacyNarrow(emptyModel, 0, 0, depth: depth, byte: target)
                XCTAssertEqual(actual.0, expected.0)
                XCTAssertEqual(actual.1, expected.1)
            }
        }
        XCTAssertNil(emptyModel.index(of: "a"))
        XCTAssertEqual(emptyModel.completions(of: "a", after: nil, allowing: { _ in true }), [])

        // 2. Single-word model.
        let singleModel = try makeSyntheticModel(
            name: "single",
            alphabet: emptyAlphabet,
            words: [SyntheticWord(codes: [2, 4], unigram: 20)]
        )
        XCTAssertEqual(singleModel.index(of: "aé"), 0)
        for depth in 0...2 {
            for target in -1...5 {
                let actual = singleModel.narrow(0, 1, depth: depth, byte: target)
                let expected = Self.legacyNarrow(singleModel, 0, 1, depth: depth, byte: target)
                XCTAssertEqual(actual.0, expected.0)
                XCTAssertEqual(actual.1, expected.1)
            }
        }

        // 3. Unicode + apostrophe (code 1) + one-letter word preceding apostrophe + missing codes.
        // Words: "a" ([2]), "a'b" ([2, 1, 3]), "a'é" ([2, 1, 4]), "ab" ([2, 3]), "aé" ([2, 4]),
        //        "ñ" ([6]), "łódź" ([7, 8, 9, 10])
        // Code 5 ("c") is intentionally unused in the word list to verify gap handling.
        let unicodeAlphabet: [SyntheticLetter] = [
            SyntheticLetter(scalar: "'", code: 1, baseCode: 1),
            SyntheticLetter(scalar: "a", code: 2, baseCode: 2),
            SyntheticLetter(scalar: "b", code: 3, baseCode: 3),
            SyntheticLetter(scalar: "é", code: 4, baseCode: 2),
            SyntheticLetter(scalar: "c", code: 5, baseCode: 5),
            SyntheticLetter(scalar: "ñ", code: 6, baseCode: 6),
            SyntheticLetter(scalar: "ł", code: 7, baseCode: 7),
            SyntheticLetter(scalar: "ó", code: 8, baseCode: 8),
            SyntheticLetter(scalar: "d", code: 9, baseCode: 9),
            SyntheticLetter(scalar: "ź", code: 10, baseCode: 10),
        ]
        let unicodeWords: [SyntheticWord] = [
            SyntheticWord(codes: [2], unigram: 10),
            SyntheticWord(codes: [2, 1, 3], unigram: 30),
            SyntheticWord(codes: [2, 1, 4], unigram: 25),
            SyntheticWord(codes: [2, 3], unigram: 15),
            SyntheticWord(codes: [2, 4], unigram: 12),
            SyntheticWord(codes: [6], unigram: 40),
            SyntheticWord(codes: [7, 8, 9, 10], unigram: 20),
        ]
        let unicodeModel = try makeSyntheticModel(
            name: "unicode",
            language: "fr",
            alphabet: unicodeAlphabet,
            words: unicodeWords
        )
        for target in -1...12 {
            let a0 = unicodeModel.narrow(0, unicodeModel.wordCount, depth: 0, byte: target)
            let e0 = Self.legacyNarrow(unicodeModel, 0, unicodeModel.wordCount, depth: 0, byte: target)
            XCTAssertEqual(a0.0, e0.0)
            XCTAssertEqual(a0.1, e0.1)
        }
        let (aLo, aHi) = unicodeModel.narrow(0, unicodeModel.wordCount, depth: 0, byte: 2)
        for target in -1...12 {
            let a1 = unicodeModel.narrow(aLo, aHi, depth: 1, byte: target)
            let e1 = Self.legacyNarrow(unicodeModel, aLo, aHi, depth: 1, byte: target)
            XCTAssertEqual(a1.0, e1.0, "depth=1 target=\(target) lo mismatch")
            XCTAssertEqual(a1.1, e1.1, "depth=1 target=\(target) hi mismatch")
        }
        XCTAssertEqual(unicodeModel.word(try XCTUnwrap(unicodeModel.index(of: "a'é"))), "a'é")
        XCTAssertEqual(unicodeModel.word(try XCTUnwrap(unicodeModel.index(of: "łódź"))), "łódź")
        XCTAssertNil(unicodeModel.index(of: "c"))

        // 4. Wide alphabet (> maxSecondLevelLetters = 64) skips dense second-level table cleanly.
        let wideCount = TypingDecoderModel.PrefixIndex.maxSecondLevelLetters + 1
        let wideAlphabet: [SyntheticLetter] = (0..<wideCount).map { i in
            let scalar = Unicode.Scalar(0x0100 + i)!
            let code = UInt8(i + 1)
            return SyntheticLetter(scalar: scalar, code: code, baseCode: code)
        }
        var wideWords: [SyntheticWord] = []
        for i in stride(from: 1, through: wideCount, by: 3) {
            wideWords.append(SyntheticWord(codes: [UInt8(i)], unigram: 40))
            wideWords.append(SyntheticWord(codes: [UInt8(i), 1], unigram: 30))
            wideWords.append(SyntheticWord(codes: [UInt8(i), UInt8(min(wideCount, i + 1))], unigram: 20))
        }
        let wideModel = try makeSyntheticModel(name: "wide", alphabet: wideAlphabet, words: wideWords)
        XCTAssertFalse(wideModel.prefixIndex.hasSecondLevel, "wide alphabet must skip dense second-level table")
        XCTAssertLessThanOrEqual(wideModel.prefixIndex.byteCount, 1_024)
        for c1 in 1...wideCount {
            let (lo1, hi1) = wideModel.narrow(0, wideModel.wordCount, depth: 0, byte: c1)
            let expected0 = Self.legacyNarrow(wideModel, 0, wideModel.wordCount, depth: 0, byte: c1)
            XCTAssertEqual(lo1, expected0.0)
            XCTAssertEqual(hi1, expected0.1)
            guard lo1 < hi1 else { continue }
            for target in [0, 1, c1, min(wideCount, c1 + 1), wideCount + 1] {
                let a1 = wideModel.narrow(lo1, hi1, depth: 1, byte: target)
                let e1 = Self.legacyNarrow(wideModel, lo1, hi1, depth: 1, byte: target)
                XCTAssertEqual(a1.0, e1.0)
                XCTAssertEqual(a1.1, e1.1)
            }
        }
    }

    func testUserWordsNarrowMatchesLegacyBinarySearch() throws {
        let model = try XCTUnwrap(TypingDecoderModel.bundled("en"))
        let userWords = TypingDecoder.UserWords([
            "Jex", "Jex's", "Anoma", "Anoma's", "Don't", "Dona", "Don", "Doom",
            "Ziri", "Ziricon", "Alpha", "Alphas", "Beta", "Kubectl", "OpenCode",
        ], model: model)

        let maxCode = model.characters.count - 1
        for c1 in -1...(maxCode + 1) {
            let a0 = userWords.narrow(0, userWords.wordCount, depth: 0, byte: c1)
            let e0 = Self.legacyNarrow(userWords, 0, userWords.wordCount, depth: 0, byte: c1)
            XCTAssertEqual(a0.0, e0.0)
            XCTAssertEqual(a0.1, e0.1)
            guard a0.0 < a0.1 else { continue }
            for c2 in -1...(maxCode + 1) {
                let a1 = userWords.narrow(a0.0, a0.1, depth: 1, byte: c2)
                let e1 = Self.legacyNarrow(userWords, a0.0, a0.1, depth: 1, byte: c2)
                XCTAssertEqual(a1.0, e1.0)
                XCTAssertEqual(a1.1, e1.1)
                guard a1.0 < a1.1 else { continue }
                for c3 in [1, 2, c2, maxCode] {
                    let a2 = userWords.narrow(a1.0, a1.1, depth: 2, byte: c3)
                    let e2 = Self.legacyNarrow(userWords, a1.0, a1.1, depth: 2, byte: c3)
                    XCTAssertEqual(a2.0, e2.0)
                    XCTAssertEqual(a2.1, e2.1)
                }
            }
        }
    }

    // MARK: - End-to-End Tap Decoding, Completions & Dynamic Filtering

    func testCompletionsRespectDynamicFiltering() throws {
        let model = try XCTUnwrap(TypingDecoderModel.bundled("en"))
        // Dynamic filtering on completions must not be bypassed or stale across calls.
        let unfiltered = model.completions(of: "th", after: "in", allowing: { _ in true })
        XCTAssertEqual(unfiltered.count, 2)
        let blockedWord = unfiltered[0]
        let filtered = model.completions(of: "th", after: "in", allowing: { $0 != blockedWord })
        XCTAssertFalse(filtered.contains(blockedWord), "dynamic allowing closure must exclude blocked completion")
        XCTAssertEqual(filtered.first, unfiltered[1])
        let restored = model.completions(of: "th", after: "in", allowing: { _ in true })
        XCTAssertEqual(restored, unfiltered)
    }

    // MARK: - Concurrency Safety

    func testConcurrentNarrowCompletionsAndDecode() throws {
        let model = try XCTUnwrap(TypingDecoderModel.bundled("en"))
        let keys = try XCTUnwrap(TypingDecoder.Keys(layout: KeyboardLayout(width: 390, language: .english)))
        let decoder = TypingDecoder(model: model)

        let probes = ["dont", "inthe", "should", "before", "keyboard", "important", "tomorrow", "people"]
        let tapSets: [[CGPoint]] = try probes.map { word in
            try word.map { try XCTUnwrap(keys.centres[$0]) }
        }
        let prefixes = ["s", "t", "th", "co", "st", "pro", "com", "be"]

        let expectedDecisions: [TypingDecoder.Decision?] = zip(probes, tapSets).map { word, taps in
            decoder.decide(taps: taps, typed: word, previous: "the", literalIsValid: false, keys: keys)
        }
        let expectedCompletions: [[String]] = prefixes.map { prefix in
            model.completions(of: prefix, after: "the", allowing: { $0 != "the" })
        }
        let expectedContinuations: [[Double]?] = prefixes.map { prefix in
            guard let codes = model.encode(prefix) else { return nil }
            return model.continuations(after: codes)
        }

        let failures = FailureCollector()
        DispatchQueue.concurrentPerform(iterations: 64) { iter in
            let idx = iter % probes.count
            let gotDecision = decoder.decide(
                taps: tapSets[idx], typed: probes[idx], previous: "the", literalIsValid: false, keys: keys
            )
            if gotDecision != expectedDecisions[idx] {
                failures.record("decide mismatch at iter=\(iter) word=\(probes[idx])")
            }

            let prefix = prefixes[idx]
            let gotComp = model.completions(of: prefix, after: "the", allowing: { $0 != "the" })
            if gotComp != expectedCompletions[idx] {
                failures.record("completions mismatch at iter=\(iter) prefix=\(prefix)")
            }

            if let codes = model.encode(prefix) {
                let gotCont = model.continuations(after: codes)
                if gotCont != expectedContinuations[idx] {
                    failures.record("continuations mismatch at iter=\(iter) prefix=\(prefix)")
                }
            }
        }

        XCTAssertEqual(failures.snapshot(), [])
    }
}

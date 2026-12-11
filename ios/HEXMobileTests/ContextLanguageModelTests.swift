import Foundation
import QuartzCore
import XCTest
@testable import HEX

/// Synthetic equivalence, lazy-caching, dynamic-filtering, concurrency, and opt-in relative
/// microbenchmark tests for `ContextLanguageModel.nextWords` bounded top-400 selection.
final class ContextLanguageModelTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ContextLanguageModelTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        tempDir = nil
        try super.tearDownWithError()
    }

    // MARK: - Deterministic Helpers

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

        mutating func unitFloat() -> Float {
            Float(Double(next() >> 11) * 0x1.0p-53)
        }

        mutating func int8(in range: ClosedRange<Int8>) -> Int8 {
            let span = UInt64(Int(range.upperBound) - Int(range.lowerBound) + 1)
            let offset = Int(next() % span)
            return Int8(Int(range.lowerBound) + offset)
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

    private static func appendUInt32(_ value: UInt32, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func appendFloat32(_ value: Float, to data: inout Data) {
        appendUInt32(value.bitPattern, to: &data)
    }

    private static func appendInt8s(_ values: [Int8], to data: inout Data) {
        values.withUnsafeBytes { data.append(contentsOf: $0) }
    }

    /// Writes a synthetic `JXLM` v1 binary model to `tempDir` and loads it with `ContextLanguageModel`.
    /// Uses `embed` as a multiple of 4 so float32 bias sections stay 4-byte aligned.
    private func makeSyntheticModel(
        name: String,
        words: [String],
        embed: Int = 4,
        cell: Int = 4,
        bos: Int = 0,
        unk: Int = 1,
        pad: Int = 2,
        outputBias: [Float],
        zeroOutputWeights: Bool = false,
        seed: UInt64 = 0x5EED_CAFE
    ) throws -> ContextLanguageModel {
        let v = words.count
        XCTAssertEqual(outputBias.count, v)
        XCTAssertEqual(embed % 4, 0)
        let gates = 3 * cell
        var rng = SplitMix64(seed: seed)

        var embedding = [Int8](repeating: 0, count: v * embed)
        var gateWeights = [Int8](repeating: 0, count: gates * 2 * embed)
        var gateBias = [Float](repeating: 0, count: gates)
        var projection = [Int8](repeating: 0, count: embed * cell)
        var outputWeights = [Int8](repeating: 0, count: v * embed)

        if !zeroOutputWeights {
            for i in 0..<embedding.count { embedding[i] = rng.int8(in: -40...40) }
            for i in 0..<gateWeights.count { gateWeights[i] = rng.int8(in: -30...30) }
            for i in 0..<gateBias.count { gateBias[i] = (rng.unitFloat() - 0.5) * 0.4 }
            for i in 0..<projection.count { projection[i] = rng.int8(in: -30...30) }
            for i in 0..<outputWeights.count { outputWeights[i] = rng.int8(in: -40...40) }
        }

        var data = Data()
        Self.appendUInt32(0x4D4C_584A, to: &data) // "JXLM"
        Self.appendUInt32(1, to: &data)
        Self.appendUInt32(UInt32(v), to: &data)
        Self.appendUInt32(UInt32(embed), to: &data)
        Self.appendUInt32(UInt32(cell), to: &data)
        Self.appendUInt32(UInt32(gates), to: &data)
        Self.appendUInt32(UInt32(bos), to: &data)
        Self.appendUInt32(UInt32(unk), to: &data)
        Self.appendUInt32(UInt32(pad), to: &data)
        Self.appendFloat32(1.0, to: &data)       // forgetBias
        Self.appendFloat32(0.02, to: &data)      // embedScale
        Self.appendFloat32(0.02, to: &data)      // gateScale
        Self.appendFloat32(0.02, to: &data)      // projectionScale
        Self.appendFloat32(zeroOutputWeights ? 1.0 : 0.03, to: &data) // outputScale

        Self.appendInt8s(embedding, to: &data)
        Self.appendInt8s(gateWeights, to: &data)
        for value in gateBias { Self.appendFloat32(value, to: &data) }
        Self.appendInt8s(projection, to: &data)
        Self.appendInt8s(outputWeights, to: &data)
        for value in outputBias { Self.appendFloat32(value, to: &data) }
        for word in words {
            data.append(contentsOf: word.utf8)
            data.append(0)
        }

        let url = tempDir.appendingPathComponent("\(name).bin")
        try data.write(to: url, options: .atomic)
        return try XCTUnwrap(ContextLanguageModel(url: url))
    }

    private static func referenceTopIDs(from scores: [Float], limit: Int) -> [Int32] {
        let k = min(limit, scores.count)
        guard k > 0 else { return [] }
        var order = Array(0..<scores.count)
        order.sort { a, b in
            let sa = scores[a]
            let sb = scores[b]
            if sa > sb { return true }
            if sa < sb { return false }
            if sa == sb { return a < b }
            if sa.isNaN != sb.isNaN { return sb.isNaN }
            return a < b
        }
        return order.prefix(k).map { Int32($0) }
    }

    /// Exact pre-optimization full-vocabulary sort baseline for `nextWords`.
    private static func legacyNextWords(
        model: ContextLanguageModel,
        logProbs: [Float],
        count: Int,
        bos: Int = 0,
        unk: Int = 1,
        pad: Int = 2,
        allowing: (String) -> Bool
    ) -> [String] {
        guard count > 0 else { return [] }
        var order = Array(0..<model.vocabularySize)
        order.sort { logProbs[$0] > logProbs[$1] }
        var reserved: Set<Int> = [bos, unk, pad]
        for (i, word) in model.words.enumerated() where word.hasPrefix("<") && word.hasSuffix(">") {
            reserved.insert(i)
        }
        var out: [String] = []
        var seen = Set<String>()
        for id in order.prefix(ContextLanguageModel.nextWordCandidateLimit) where !reserved.contains(id) {
            let word = model.words[id]
            guard word.count > 1 || word == "I" || word == "a",
                  seen.insert(word.lowercased()).inserted, allowing(word) else { continue }
            out.append(word)
            if out.count == count { break }
        }
        return out
    }

    private static func makeSyntheticVocabulary(count: Int) -> [String] {
        var words: [String] = [
            "<S>", "<UNK>", "<PAD>", "<NUM>",
            "a", "I", "i", "x", "b",
            "Apple", "apple", "APPLE",
            "hello", "Hello", "world", "today", "tomorrow",
            "should", "would", "could", "think", "going",
        ]
        words.reserveCapacity(count)
        while words.count < count {
            let idx = words.count
            if idx % 97 == 0 {
                words.append("<TAG\(idx)>")
            } else if idx % 31 == 0 {
                words.append("Word\(idx)")
            } else {
                words.append("w\(idx)")
            }
        }
        return Array(words.prefix(count))
    }

    private static func percentile(_ sorted: [Double], _ p: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let idx = min(sorted.count - 1, max(0, Int((Double(sorted.count - 1) * p).rounded())))
        return sorted[idx]
    }

    // MARK: - Top-K Selection Equivalence

    func testSelectTopIDsEdgeCasesAndSmallVocabularies() {
        XCTAssertEqual(ContextLanguageModel.selectTopIDs(from: [], limit: 400), [])
        XCTAssertEqual(ContextLanguageModel.selectTopIDs(from: [-1.0, -2.0], limit: 0), [])
        XCTAssertEqual(ContextLanguageModel.selectTopIDs(from: [-1.0, -2.0], limit: -5), [])
        XCTAssertEqual(ContextLanguageModel.selectTopIDs(from: [-3.5], limit: 400), [0])
        XCTAssertEqual(ContextLanguageModel.selectTopIDs(from: [-3.5, -1.2, -2.4], limit: 1), [1])

        // Smaller than limit (n < 400).
        let small: [Float] = [-4.0, -1.0, -2.0, -1.0, -3.0, -2.0, -0.5]
        XCTAssertEqual(
            ContextLanguageModel.selectTopIDs(from: small, limit: 400),
            Self.referenceTopIDs(from: small, limit: 400)
        )

        // Exact boundary sizes: n == 400 and n == 401.
        for n in [400, 401] {
            let ascending = (0..<n).map { Float($0) - Float(n) }
            let descending = (0..<n).map { -Float($0) }
            let equal = [Float](repeating: -2.5, count: n)
            XCTAssertEqual(
                ContextLanguageModel.selectTopIDs(from: ascending, limit: 400),
                Self.referenceTopIDs(from: ascending, limit: 400)
            )
            XCTAssertEqual(
                ContextLanguageModel.selectTopIDs(from: descending, limit: 400),
                Self.referenceTopIDs(from: descending, limit: 400)
            )
            XCTAssertEqual(
                ContextLanguageModel.selectTopIDs(from: equal, limit: 400),
                (0..<400).map { Int32($0) }
            )
        }
    }

    func testSelectTopIDsDeterministicStableTiesAtAndAcrossBoundary() {
        // 350 strict winners (score -0.5), 140 tied elements at the cutoff (score -1.0),
        // and 510 lower elements (score -2.0) interleaved across the vocabulary.
        var scores = [Float](repeating: -2.0, count: 1_000)
        var expectedWinners: [Int32] = []
        var expectedBoundaryTies: [Int32] = []
        for i in 0..<350 {
            let id = i * 2 + 1 // odd ids 1, 3, ..., 699
            scores[id] = -0.5
            expectedWinners.append(Int32(id))
        }
        for i in 0..<140 {
            let id = i * 6 // even ids 0, 6, 12, ..., 834
            scores[id] = -1.0
            expectedBoundaryTies.append(Int32(id))
        }

        let actual = ContextLanguageModel.selectTopIDs(from: scores, limit: 400)
        let expected = expectedWinners + Array(expectedBoundaryTies.prefix(50))
        XCTAssertEqual(actual, expected)
        XCTAssertEqual(actual, Self.referenceTopIDs(from: scores, limit: 400))

        // Signed zeros (-0.0 == +0.0) tie by smaller id; infinities and NaNs follow total order.
        let special: [Float] = [
            .nan,
            -0.0,
            -.infinity,
            0.0,
            .infinity,
            .nan,
            -0.0,
            1.0,
            .infinity,
            -.infinity,
            0.0,
        ]
        for limit in [1, 2, 4, 6, 9, 11, 20] {
            XCTAssertEqual(
                ContextLanguageModel.selectTopIDs(from: special, limit: limit),
                Self.referenceTopIDs(from: special, limit: limit),
                "mismatch for special floats at limit=\(limit)"
            )
        }
    }

    func testSelectTopIDsMatchesFullSortAcrossSyntheticDistributions() {
        var rng = SplitMix64(seed: 0xD00D_F00D)

        // Quantized high-tie distribution (only 16 distinct float levels across 10k items).
        let quantized = (0..<10_000).map { _ in -Float(rng.next() % 16) * 0.25 }
        for limit in [1, 17, 400] {
            XCTAssertEqual(
                ContextLanguageModel.selectTopIDs(from: quantized, limit: limit),
                Self.referenceTopIDs(from: quantized, limit: limit),
                "quantized mismatch at limit=\(limit)"
            )
        }

        // Uniform random scores at realistic vocabulary size.
        let uniform = (0..<30_000).map { _ in -rng.unitFloat() * 20.0 }
        XCTAssertEqual(
            ContextLanguageModel.selectTopIDs(from: uniform, limit: 400),
            Self.referenceTopIDs(from: uniform, limit: 400)
        )

        // Peaked Zipf-like log-probability distribution with ties injected.
        var zipf = (0..<12_000).map { i -> Float in
            let rank = Float((i * 7919) % 12_000 + 1)
            return -logf(rank) - rng.unitFloat() * 0.05
        }
        for i in stride(from: 100, to: 1_500, by: 50) {
            zipf[i] = zipf[100]
        }
        XCTAssertEqual(
            ContextLanguageModel.selectTopIDs(from: zipf, limit: 400),
            Self.referenceTopIDs(from: zipf, limit: 400)
        )
    }

    // MARK: - End-to-End Equivalence, Dynamic Filtering & Lazy Caching

    func testNextWordsMatchesLegacyFullSortEndToEnd() throws {
        let vocabCount = 2_000
        let words = Self.makeSyntheticVocabulary(count: vocabCount)
        var rng = SplitMix64(seed: 0x1234_5678)
        let bias = (0..<vocabCount).map { _ in (rng.unitFloat() - 0.5) * 4.0 }
        let model = try makeSyntheticModel(
            name: "end-to-end",
            words: words,
            embed: 8,
            cell: 6,
            outputBias: bias,
            zeroOutputWeights: false,
            seed: 0xABCD_EF01
        )

        let contexts: [[String]] = [
            [],
            ["hello"],
            ["hello", "world", "today"],
            ["I", "think", "we", "should", "going", "tomorrow"],
            (0..<22).map { "w\($0 + 30)" },
        ]
        let counts = [0, 1, 3, 5, 25, 400]

        for context in contexts {
            let logProbsBefore = model.nextLogProbs(after: context)
            let costBefore = model.cost(of: "apple", after: context)

            for count in counts {
                let actual = model.nextWords(after: context, count: count) { word in
                    !word.hasPrefix("w1")
                }
                let expected = Self.legacyNextWords(
                    model: model,
                    logProbs: logProbsBefore,
                    count: count
                ) { word in
                    !word.hasPrefix("w1")
                }
                XCTAssertEqual(actual, expected, "mismatch for context=\(context.count) count=\(count)")
            }

            // No scoring changes before or after nextWords.
            XCTAssertEqual(model.nextLogProbs(after: context), logProbsBefore)
            XCTAssertEqual(model.cost(of: "apple", after: context), costBefore)
        }
    }

    func testNextWordsExactTiesAndPostRankingDynamicFiltering() throws {
        // Construct a vocabulary of 600 words with Wo = 0 so logits == outputBias.
        // This lets us test exact boundary ties, reserved slots, single-letter rules,
        // case-insensitive deduplication order, and dynamic post-ranking `allowing` changes.
        var words = ["<S>", "<UNK>", "<PAD>", "<CUSTOM>", "i", "I", "x", "a", "Alpha", "alpha"]
        for idx in words.count..<600 {
            words.append("cand\(idx)")
        }
        var bias = [Float](repeating: -10.0, count: words.count)
        // Top 9 fixed slots (ranks 0..8; id 2 <PAD> remains at -10.0):
        bias[0] = 9.0   // <S> (reserved, occupies a top-400 slot)
        bias[1] = 8.9   // <UNK> (reserved, occupies a top-400 slot)
        bias[3] = 8.8   // <CUSTOM> (reserved, occupies a top-400 slot)
        bias[4] = 8.7   // "i" (single-letter rejected before `seen`, must NOT block "I")
        bias[5] = 8.6   // "I" (allowed)
        bias[6] = 8.5   // "x" (single-letter rejected)
        bias[7] = 8.4   // "a" (allowed)
        bias[8] = 8.3   // "Alpha" (case duplicate ahead of "alpha")
        bias[9] = 8.2   // "alpha" (suppressed by "Alpha" in `seen` even if `allowing` rejects "Alpha")

        // Next 385 strict winners: ids 10..<395 with score 5.0 (occupy ranks 9..393 -> 394 items so far).
        for id in 10..<395 {
            bias[id] = 5.0
        }
        // Boundary tie band at score 2.0 across ids 420..<440 (20 tied items; only the first 6 fit in top 400: 420..425).
        for id in 420..<440 {
            bias[id] = 2.0
        }
        // Remaining items stay at -10.0 (strictly outside top 400).

        let model = try makeSyntheticModel(
            name: "ties-and-filtering",
            words: words,
            embed: 4,
            cell: 4,
            outputBias: bias,
            zeroOutputWeights: true
        )

        let context = ["Alpha"]
        let logProbs = model.nextLogProbs(after: context)

        // Pass 1: allow everything.
        let allowAll = model.nextWords(after: context, count: 400) { _ in true }
        let legacyAll = Self.legacyNextWords(model: model, logProbs: logProbs, count: 400) { _ in true }
        XCTAssertEqual(allowAll, legacyAll)
        XCTAssertEqual(Array(allowAll.prefix(3)), ["I", "a", "Alpha"])
        XCTAssertFalse(allowAll.contains("alpha"))
        XCTAssertFalse(allowAll.contains("i"))
        XCTAssertFalse(allowAll.contains("x"))
        // Verify exact tie-broken boundary tail: ids 420..425 in ascending id order, and id 426 excluded.
        XCTAssertEqual(Array(allowAll.suffix(6)), (420..<426).map { "cand\($0)" })
        XCTAssertFalse(allowAll.contains("cand426"))
        XCTAssertTrue(model.cachedState(for: context).hasTopIDs)

        // Pass 2 (same cached context!): dynamically block "Alpha" and "I".
        // "Alpha" still inserts "alpha" into `seen` before `allowing("Alpha")` returns false,
        // so "alpha" must remain excluded (matching original short-circuit behavior).
        let blocked: Set<String> = ["Alpha", "I"]
        let filtered = model.nextWords(after: context, count: 5) { !blocked.contains($0) }
        let legacyFiltered = Self.legacyNextWords(model: model, logProbs: logProbs, count: 5) { !blocked.contains($0) }
        XCTAssertEqual(filtered, legacyFiltered)
        XCTAssertEqual(filtered, ["a", "cand10", "cand11", "cand12", "cand13"])
        XCTAssertFalse(filtered.contains("alpha"))

        // Pass 3 (same cached context!): dynamically reject everything -> empty, never pulls rank #401.
        XCTAssertEqual(model.nextWords(after: context, count: 5) { _ in false }, [])

        // Pass 4 (same cached context!): dynamically allow only the tied boundary winner `cand425`,
        // while `cand426` (tied at score 2.0, rank #401) must never appear.
        XCTAssertEqual(model.nextWords(after: context, count: 5) { $0 == "cand425" || $0 == "cand426" }, ["cand425"])
    }

    func testLazyTopIDsCachingAndFourEntryEviction() throws {
        let vocabCount = 600
        let words = Self.makeSyntheticVocabulary(count: vocabCount)
        let bias = (0..<vocabCount).map { -Float($0) * 0.01 }
        let model = try makeSyntheticModel(
            name: "lazy-cache",
            words: words,
            embed: 4,
            cell: 4,
            outputBias: bias,
            zeroOutputWeights: false
        )

        let ctxA = ["hello"]
        let ctxB = ["world"]
        let ctxC = ["today"]
        let ctxD = ["tomorrow"]
        let ctxE = ["should"]

        // Initially empty.
        XCTAssertEqual(model.cachedState(for: ctxA).hasLogProbs, false)
        XCTAssertEqual(model.cachedState(for: ctxA).hasTopIDs, false)

        // nextLogProbs caches logProbs only; topIDs stays nil (lazy).
        _ = model.nextLogProbs(after: ctxA)
        XCTAssertEqual(model.cachedState(for: ctxA).hasLogProbs, true)
        XCTAssertEqual(model.cachedState(for: ctxA).hasTopIDs, false)

        // cost(of:after:) also caches logProbs only; topIDs stays nil (lazy).
        XCTAssertNotNil(model.cost(of: "apple", after: ctxB))
        XCTAssertEqual(model.cachedState(for: ctxB).hasLogProbs, true)
        XCTAssertEqual(model.cachedState(for: ctxB).hasTopIDs, false)

        // nextWords upgrades ctxA lazily without touching ctxB.
        let wordsA = model.nextWords(after: ctxA, count: 5) { _ in true }
        XCTAssertEqual(wordsA.count, 5)
        XCTAssertEqual(model.cachedState(for: ctxA).hasLogProbs, true)
        XCTAssertEqual(model.cachedState(for: ctxA).hasTopIDs, true)
        XCTAssertEqual(model.cachedState(for: ctxB).hasLogProbs, true)
        XCTAssertEqual(model.cachedState(for: ctxB).hasTopIDs, false)

        // nextWords on a cold context populates both logProbs and topIDs.
        _ = model.nextWords(after: ctxC, count: 5) { _ in true }
        XCTAssertEqual(model.cachedState(for: ctxC).hasLogProbs, true)
        XCTAssertEqual(model.cachedState(for: ctxC).hasTopIDs, true)

        // Context longer than maxContext (16) shares the same cache entry as its 16-word suffix.
        let longContext = (0..<20).map { "w\($0 + 40)" }
        let suffixContext = Array(longContext.suffix(ContextLanguageModel.maxContext))
        _ = model.nextLogProbs(after: longContext)
        XCTAssertEqual(model.cachedState(for: suffixContext).hasLogProbs, true)
        XCTAssertEqual(model.cachedState(for: suffixContext).hasTopIDs, false)
        _ = model.nextWords(after: suffixContext, count: 3) { _ in true }
        XCTAssertEqual(model.cachedState(for: longContext).hasTopIDs, true)

        // Cache holds 4 entries: ctxA, ctxB, ctxC, suffixContext.
        // Adding ctxD evicts the oldest entry (ctxA), and adding ctxE evicts ctxB.
        _ = model.nextWords(after: ctxD, count: 3) { _ in true }
        XCTAssertEqual(model.cachedState(for: ctxA).hasLogProbs, false)
        XCTAssertEqual(model.cachedState(for: ctxA).hasTopIDs, false)
        XCTAssertEqual(model.cachedState(for: ctxD).hasTopIDs, true)

        _ = model.nextLogProbs(after: ctxE)
        XCTAssertEqual(model.cachedState(for: ctxB).hasLogProbs, false)
        XCTAssertEqual(model.cachedState(for: ctxB).hasTopIDs, false)
        XCTAssertEqual(model.cachedState(for: ctxE).hasLogProbs, true)
        XCTAssertEqual(model.cachedState(for: ctxE).hasTopIDs, false)
    }

    func testIncrementalPredictionsMatchFreshInferenceBitForBit() throws {
        let words = Self.makeSyntheticVocabulary(count: 128)
        let model = try makeSyntheticModel(name: "prefix", words: words, embed: 16, cell: 24,
                                           outputBias: Array(repeating: 0, count: words.count))
        let url = tempDir.appendingPathComponent("prefix.bin")
        let sentence = Array(words[40..<60])
        var cases = (0...sentence.count).map { Array(sentence.prefix($0)) }
        let branch = Array(sentence.prefix(12))
        cases += [branch, branch + ["hello"], branch + ["today", "world"],
                  branch + ["<PAD>"], branch + ["<PAD>", "unknown"], ["Hello", "world"]]
        for context in cases {
            let fresh = try XCTUnwrap(ContextLanguageModel(url: url))
            XCTAssertEqual(model.nextLogProbs(after: context).map(\.bitPattern),
                           fresh.nextLogProbs(after: context).map(\.bitPattern))
        }
    }

    func testConcurrentNextWordsAndCostThreadSafety() throws {
        let vocabCount = 1_500
        let words = Self.makeSyntheticVocabulary(count: vocabCount)
        var rng = SplitMix64(seed: 0xFACE_B00C)
        let bias = (0..<vocabCount).map { _ in (rng.unitFloat() - 0.5) * 3.0 }
        let model = try makeSyntheticModel(
            name: "concurrent",
            words: words,
            embed: 4,
            cell: 4,
            outputBias: bias,
            zeroOutputWeights: false,
            seed: 0x4242_1337
        )

        // Overlapping contexts (> 4-entry cache capacity) to exercise hits, lazy upgrades, and evictions concurrently.
        let contexts: [[String]] = [
            ["hello"],
            ["world"],
            ["today"],
            ["tomorrow"],
            ["should", "go"],
            ["would", "think"],
            ["could", "hello"],
            ["Apple", "world"],
            ["hello", "world"],
        ]

        let expectedWords: [[String]] = contexts.map { ctx in
            let lp = model.nextLogProbs(after: ctx)
            return Self.legacyNextWords(model: model, logProbs: lp, count: 5) { $0 != "Apple" }
        }
        let expectedCosts: [Double?] = contexts.map { ctx in
            model.cost(of: "apple", after: ctx)
        }

        let failures = FailureCollector()
        DispatchQueue.concurrentPerform(iterations: 64) { iter in
            let idx = iter % contexts.count
            let ctx = contexts[idx]
            if iter % 3 == 0 {
                let gotCost = model.cost(of: "apple", after: ctx)
                if gotCost != expectedCosts[idx] {
                    failures.record("cost mismatch at iter=\(iter) ctx=\(idx)")
                }
            }
            let gotWords = model.nextWords(after: ctx, count: 5) { $0 != "Apple" }
            if gotWords != expectedWords[idx] {
                failures.record("nextWords mismatch at iter=\(iter) ctx=\(idx): \(gotWords) != \(expectedWords[idx])")
            }
        }

        XCTAssertEqual(failures.snapshot(), [])
    }

    // MARK: - Opt-In Relative Microbenchmark

    func testOptInNextWordsTopKRelativeMicrobenchmark() throws {
        guard ProcessInfo.processInfo.environment["JEX_RUN_LM_BENCHMARK"] == "1" else {
            throw XCTSkip("Set JEX_RUN_LM_BENCHMARK=1 to run the ContextLanguageModel top-400 relative microbenchmark")
        }

        let vocabCount = 30_000
        let words = Self.makeSyntheticVocabulary(count: vocabCount)
        var rng = SplitMix64(seed: 0xB3EC_4000)
        // Zipf-like bias distribution matching a realistic English LM output layer.
        let bias = (0..<vocabCount).map { i -> Float in
            let rank = Float((i * 10_007) % vocabCount + 1)
            return -logf(rank) + (rng.unitFloat() - 0.5) * 0.25
        }
        let model = try makeSyntheticModel(
            name: "benchmark-30k",
            words: words,
            embed: 4,
            cell: 4,
            outputBias: bias,
            zeroOutputWeights: true
        )

        let context = ["hello", "world"]
        let logProbs = model.nextLogProbs(after: context)
        let warmup = 5
        let runs = 25

        // Verify equivalence on the exact benchmark payload first.
        let expectedTopIDs = Self.referenceTopIDs(from: logProbs, limit: ContextLanguageModel.nextWordCandidateLimit)
        let actualTopIDs = ContextLanguageModel.selectTopIDs(from: logProbs, limit: ContextLanguageModel.nextWordCandidateLimit)
        XCTAssertEqual(actualTopIDs, expectedTopIDs)

        let expectedWords = Self.legacyNextWords(model: model, logProbs: logProbs, count: 5) { _ in true }
        let actualWords = model.nextWords(after: context, count: 5) { _ in true }
        XCTAssertEqual(actualWords, expectedWords)

        var legacySamplesMs: [Double] = []
        var boundedSamplesMs: [Double] = []
        var cachedNextWordsSamplesMs: [Double] = []
        legacySamplesMs.reserveCapacity(runs)
        boundedSamplesMs.reserveCapacity(runs)
        cachedNextWordsSamplesMs.reserveCapacity(runs)

        var sink = 0
        for step in 0..<(warmup + runs) {
            let t0 = CACurrentMediaTime()
            var order = Array(0..<vocabCount)
            order.sort { logProbs[$0] > logProbs[$1] }
            let legacyPrefix = order.prefix(ContextLanguageModel.nextWordCandidateLimit)
            let legacyMs = (CACurrentMediaTime() - t0) * 1_000.0
            sink &+= legacyPrefix.first ?? 0

            let t1 = CACurrentMediaTime()
            let bounded = ContextLanguageModel.selectTopIDs(from: logProbs, limit: ContextLanguageModel.nextWordCandidateLimit)
            let boundedMs = (CACurrentMediaTime() - t1) * 1_000.0
            sink &+= Int(bounded.first ?? 0)

            let t2 = CACurrentMediaTime()
            let cached = model.nextWords(after: context, count: 5) { $0 != "never-matches" }
            let cachedMs = (CACurrentMediaTime() - t2) * 1_000.0
            sink &+= cached.count

            if step >= warmup {
                legacySamplesMs.append(legacyMs)
                boundedSamplesMs.append(boundedMs)
                cachedNextWordsSamplesMs.append(cachedMs)
            }
        }

        legacySamplesMs.sort()
        boundedSamplesMs.sort()
        cachedNextWordsSamplesMs.sort()

        let legacyMed = Self.percentile(legacySamplesMs, 0.5)
        let boundedMed = Self.percentile(boundedSamplesMs, 0.5)
        let cachedMed = Self.percentile(cachedNextWordsSamplesMs, 0.5)
        let coldSpeedup = legacyMed / max(boundedMed, 1e-9)
        let warmSpeedup = legacyMed / max(cachedMed, 1e-9)

        print(String(
            format: "ContextLanguageModel top-%d benchmark (V=%d, runs=%d, sink=%d): legacySort=%.3fms (p95=%.3fms) | boundedTopK=%.3fms (p95=%.3fms, %.2fx) | cachedNextWords=%.4fms (p95=%.4fms, %.1fx)",
            ContextLanguageModel.nextWordCandidateLimit,
            vocabCount,
            runs,
            sink,
            legacyMed, Self.percentile(legacySamplesMs, 0.95),
            boundedMed, Self.percentile(boundedSamplesMs, 0.95), coldSpeedup,
            cachedMed, Self.percentile(cachedNextWordsSamplesMs, 0.95), warmSpeedup
        ))

        XCTAssertLessThan(cachedMed, legacyMed, "cached nextWords should be faster than legacy full-vocab sort")
    }
}

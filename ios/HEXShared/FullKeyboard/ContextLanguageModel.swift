import Accelerate
import Darwin
import Foundation

/// Jex: a word-level LSTM language model read from `jex-lm.bin` (scripts/convert-gboard-lm.py),
/// scoring the next word from every word since the sentence began rather than only the word
/// before it. Spatial autocorrect blends it with the typing model's word pairs
/// (`TypingDecoder.NeuralContext`), and the strip's next-word predictions come from it.
///
/// The weights file is optional and never committed to the repository: generate it locally with
/// `ios/scripts/convert-gboard-lm.py` and place it at `ios/NeuralLM/jex-lm.bin` before building.
/// Without it everything runs on the built-in typing model as before.
///
/// The network: an embedding (V x 96), one coupled-input-forget-gate LSTM cell (670 units, its
/// projection back to 96), and an output layer over the V words. Its activations are
/// scale-invariant: sigmoid(x) = max(x, 0) / max(x) and tanh(x) = x / max|x| over the whole
/// gate vector. Weights stay int8 in the mapped file (clean pages iOS can drop) except the
/// cell's two small matrices; one context costs about 3.4M multiply-adds, done once per word.
nonisolated final class ContextLanguageModel: @unchecked Sendable {
    let vocabularySize: Int
    /// Words in model-id order (`<S>`, `<UNK>` and the like included).
    let words: [String]
    private let embed: Int, cell: Int, gates: Int
    private let bos: Int, unk: Int, pad: Int
    private let forgetBias: Float
    private let embedScale: Float, outputScale: Float
    private let base: UnsafeRawPointer, size: Int
    private let embeddingAt: Int, outputAt: Int, outputBiasAt: Int
    /// The cell's matrices, dequantized: gates x (2 * embed) and embed x cell.
    private let gateWeights: [Float], gateBias: [Float], projection: [Float]
    /// Model ids by exact spelling, and every spelling's ids by its lowercase form.
    private let ids: [String: Int32]
    private let idsByLowercase: [String: [Int32]]
    /// Ids never offered or scored as words.
    private let reserved: Set<Int>

    /// The two recurrent vectors after the sentence start and all words in a cache
    /// entry. Swift arrays copy on write, so a reader can resume even after eviction.
    private struct LSTMState {
        let h: [Float]
        let c: [Float]
    }

    private struct CacheEntry {
        let context: [String]
        let state: LSTMState
        let logProbs: [Float]
        var topIDs: [Int32]?
    }

    private struct RankedID {
        var score: Float
        var id: Int32
    }

    private let lock = NSLock()
    private var cache: [CacheEntry] = []

    /// The bundle's `jex-lm.bin`, loaded once; nil when the build has none, or when the
    /// environment's JEX_NEURAL_LM is 0 (the typing gate's comparison run).
    static let bundled: ContextLanguageModel? = {
        if ProcessInfo.processInfo.environment["JEX_NEURAL_LM"] == "0" { return nil }
        let bundles = [Bundle.main] + Bundle.allBundles
        guard let url = bundles.lazy.compactMap({ $0.url(forResource: "jex-lm", withExtension: "bin") }).first else { return nil }
        return ContextLanguageModel(url: url)
    }()

    init?(url: URL) {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_size > 60 else { return nil }
        let size = Int(info.st_size)
        guard let mapped = mmap(nil, size, PROT_READ, MAP_PRIVATE, fd, 0), mapped != MAP_FAILED else { return nil }
        let base = UnsafeRawPointer(mapped)
        func u32(_ at: Int) -> Int { Int(base.loadUnaligned(fromByteOffset: at, as: UInt32.self)) }
        func f32(_ at: Int) -> Float { base.loadUnaligned(fromByteOffset: at, as: Float.self) }
        guard base.loadUnaligned(as: UInt32.self) == 0x4D4C_584A, u32(4) == 1 else {  // "JXLM" v1
            munmap(mapped, size); return nil
        }
        let v = u32(8), embed = u32(12), cell = u32(16), gates = u32(20)
        guard gates == 3 * cell, v > 3, embed > 0 else { munmap(mapped, size); return nil }
        let forgetBias = f32(36), embedScale = f32(40), gateScale = f32(44), projectionScale = f32(48), outputScale = f32(52)
        var at = 56
        let embeddingAt = at; at += v * embed
        let gateWeightsAt = at; at += gates * 2 * embed
        let gateBiasAt = at; at += 4 * gates
        let projectionAt = at; at += embed * cell
        let outputAt = at; at += v * embed
        let outputBiasAt = at; at += 4 * v
        guard at <= size else { munmap(mapped, size); return nil }
        func dequantized(_ from: Int, _ count: Int, _ scale: Float) -> [Float] {
            (0..<count).map { Float(base.load(fromByteOffset: from + $0, as: Int8.self)) * scale }
        }
        func floats(_ from: Int, _ count: Int) -> [Float] {
            (0..<count).map { f32(from + 4 * $0) }
        }
        var words: [String] = []
        words.reserveCapacity(v)
        var start = at
        for i in at..<size where base.load(fromByteOffset: i, as: UInt8.self) == 0 {
            words.append(String(decoding: UnsafeRawBufferPointer(start: base + start, count: i - start), as: UTF8.self))
            start = i + 1
            if words.count == v { break }
        }
        guard words.count == v else { munmap(mapped, size); return nil }

        self.base = base; self.size = size
        vocabularySize = v; self.words = words
        self.embed = embed; self.cell = cell; self.gates = gates
        bos = u32(24); unk = u32(28); pad = u32(32)
        self.forgetBias = forgetBias; self.embedScale = embedScale; self.outputScale = outputScale
        self.embeddingAt = embeddingAt; self.outputAt = outputAt; self.outputBiasAt = outputBiasAt
        gateWeights = dequantized(gateWeightsAt, gates * 2 * embed, gateScale)
        gateBias = floats(gateBiasAt, gates)
        projection = dequantized(projectionAt, embed * cell, projectionScale)
        var ids: [String: Int32] = [:], lower: [String: [Int32]] = [:]
        for (i, word) in words.enumerated() {
            ids[word] = Int32(i)
            lower[word.lowercased(), default: []].append(Int32(i))
        }
        self.ids = ids; idsByLowercase = lower
        var reserved: Set<Int> = [u32(24), u32(28), u32(32)]
        for (i, word) in words.enumerated() where word.hasPrefix("<") && word.hasSuffix(">") { reserved.insert(i) }
        self.reserved = reserved
    }

    deinit { munmap(UnsafeMutableRawPointer(mutating: base), size) }

    /// -ln P(word | context), summing the spellings that differ only in case ("i" and "I"),
    /// or nil when the model lacks the word.
    func cost(of word: String, after context: [String]) -> Double? {
        guard let variants = idsByLowercase[word.lowercased()] else { return nil }
        let logProbs = nextLogProbs(after: context)
        var p = 0.0
        for id in variants where !reserved.contains(Int(id)) { p += exp(Double(logProbs[Int(id)])) }
        return p > 0 ? -log(p) : nil
    }

    /// The likeliest next words after `context`, best first, that `allowing` accepts.
    func nextWords(after context: [String], count: Int, allowing: (String) -> Bool) -> [String] {
        guard count > 0 else { return [] }
        let topIDs = nextTopIDs(after: context)
        var out: [String] = []
        out.reserveCapacity(min(count, topIDs.count))
        var seen = Set<String>()
        for rawID in topIDs {
            let id = Int(rawID)
            guard !reserved.contains(id) else { continue }
            let word = words[id]
            guard word.count > 1 || word == "I" || word == "a",
                  seen.insert(word.lowercased()).inserted, allowing(word) else { continue }
            out.append(word)
            if out.count == count { break }
        }
        return out
    }

    /// Log-probabilities of every word after `context` (the sentence's words so far, oldest
    /// first; the sentence start is implied), cached for the last few contexts.
    func nextLogProbs(after context: [String]) -> [Float] {
        let key = Self.cacheKey(context)
        lock.lock()
        if let hit = cache.first(where: { $0.context == key }) {
            let logProbs = hit.logProbs
            lock.unlock()
            return logProbs
        }
        // Reuse only a complete prefix of the current 16-word window. A shifted
        // window normally needs a fresh sentence start, even if many words overlap.
        var prefix: CacheEntry?
        for entry in cache where entry.context.count > (prefix?.context.count ?? -1) {
            if key.starts(with: entry.context) { prefix = entry }
        }
        lock.unlock()
        let state = advance(key.dropFirst(prefix?.context.count ?? 0), from: prefix?.state)
        let logProbs = output(state.h)
        lock.lock()
        if let existing = cache.firstIndex(where: { $0.context == key }) {
            let existingLogProbs = cache[existing].logProbs
            lock.unlock()
            return existingLogProbs
        }
        cache.insert(CacheEntry(context: key, state: state, logProbs: logProbs, topIDs: nil), at: 0)
        if cache.count > Self.cacheCapacity { cache.removeLast() }
        lock.unlock()
        return logProbs
    }

    /// Exact top `nextWordCandidateLimit` vocabulary ids for `context`, best first with
    /// deterministic stable ties (smaller id wins), lazily computed and cached alongside
    /// the context's log-probabilities.
    private func nextTopIDs(after context: [String]) -> [Int32] {
        let key = Self.cacheKey(context)
        if let hit = lock.withLock({ cache.first { $0.context == key }?.topIDs }) {
            return hit
        }
        // The scoring cache owns insertion and eviction. Ranking and dynamic
        // filtering run outside the lock, even on concurrent misses.
        let topIDs = Self.selectTopIDs(from: nextLogProbs(after: key))
        lock.withLock {
            if let i = cache.firstIndex(where: { $0.context == key }), cache[i].topIDs == nil {
                cache[i].topIDs = topIDs
            }
        }
        return topIDs
    }

    /// Test inspection: reports whether `context` is in the cache and whether its lazy top-IDs
    /// slice has been populated.
    func cachedState(for context: [String]) -> (hasLogProbs: Bool, hasTopIDs: Bool) {
        let key = Self.cacheKey(context)
        lock.lock()
        defer { lock.unlock() }
        guard let entry = cache.first(where: { $0.context == key }) else {
            return (false, false)
        }
        return (true, entry.topIDs != nil)
    }

    private static func cacheKey(_ context: [String]) -> [String] {
        context.count <= maxContext ? context : Array(context.suffix(maxContext))
    }

    static let maxContext = 16
    static let nextWordCandidateLimit = 400
    private static let cacheCapacity = 4

    /// True when `lhs` ranks behind `rhs` (smaller score, or equal score with larger id;
    /// non-NaN always ranks ahead of NaN, and two NaNs tie by smaller id).
    @inline(__always)
    private static func isWorse(_ lhs: RankedID, than rhs: RankedID) -> Bool {
        if lhs.score < rhs.score { return true }
        if lhs.score > rhs.score { return false }
        if lhs.score == rhs.score { return lhs.id > rhs.id }
        if lhs.score.isNaN != rhs.score.isNaN { return lhs.score.isNaN }
        return lhs.id > rhs.id
    }

    @inline(__always)
    private static func siftDown(
        _ heap: UnsafeMutableBufferPointer<RankedID>,
        from start: Int,
        count: Int
    ) {
        var parent = start
        let item = heap[parent]
        while true {
            let left = (parent << 1) + 1
            if left >= count { break }
            var worst = left
            let right = left + 1
            if right < count, isWorse(heap[right], than: heap[left]) {
                worst = right
            }
            if !isWorse(heap[worst], than: item) { break }
            heap[parent] = heap[worst]
            parent = worst
        }
        heap[parent] = item
    }

    /// Selects the exact top `min(limit, logProbs.count)` indices from `logProbs` in descending
    /// score order with deterministic stable ties (smaller index wins on equal scores).
    static func selectTopIDs(from logProbs: [Float], limit: Int = nextWordCandidateLimit) -> [Int32] {
        let count = logProbs.count
        let k = min(limit, count)
        guard k > 0 else { return [] }
        precondition(count <= Int(Int32.max))

        return logProbs.withUnsafeBufferPointer { scores in
            withUnsafeTemporaryAllocation(of: RankedID.self, capacity: k) { heap in
                for i in 0..<k {
                    heap.initializeElement(at: i, to: RankedID(score: scores[i], id: Int32(i)))
                }
                defer { _ = heap.deinitialize() }

                // Floyd's linear-time min-heap build: heap[0] is the worst of the current top k.
                if k > 1 {
                    var parent = (k >> 1) - 1
                    while parent >= 0 {
                        siftDown(heap, from: parent, count: k)
                        parent -= 1
                    }
                }

                // Stream the rest of the vocabulary through the bounded min-heap.
                // Because index > heap[0].id for every remaining element, an equal score can
                // never beat the root under stable (smaller-id-first) tie breaking.
                var threshold = heap[0].score
                var index = k
                while index < count {
                    let score = scores[index]
                    if score <= threshold {
                        index += 1
                        continue
                    }
                    if score.isNaN {
                        index += 1
                        continue
                    }
                    heap[0] = RankedID(score: score, id: Int32(index))
                    siftDown(heap, from: 0, count: k)
                    threshold = heap[0].score
                    index += 1
                }

                // In-place heap-sort: move the worst remaining element to the end each step,
                // leaving heap[0..<k] ordered best-first with exact stable ties.
                var end = k - 1
                while end > 0 {
                    let worst = heap[0]
                    heap[0] = heap[end]
                    heap[end] = worst
                    siftDown(heap, from: 0, count: end)
                    end -= 1
                }

                return [Int32](unsafeUninitializedCapacity: k) { out, initializedCount in
                    for i in 0..<k {
                        out.initializeElement(at: i, to: heap[i].id)
                    }
                    initializedCount = k
                }
            }
        }
    }

    /// How much of a word's probability spatial autocorrect takes from this model, the rest
    /// from the typing model's word pairs (`TypingDecoder.NeuralContext`). JEX_NEURAL_WEIGHT
    /// overrides it for tuning.
    static let mixLogLinear = ProcessInfo.processInfo.environment["JEX_NEURAL_MIX"] == "loglinear"

    static let mixWeight: Double = {
        if let raw = ProcessInfo.processInfo.environment["JEX_NEURAL_WEIGHT"], let value = Double(raw), (0...1).contains(value) {
            return value
        }
        return 0.5
    }()

    private func id(of word: String) -> Int {
        if let id = ids[word] { return Int(id) }
        if let variants = idsByLowercase[word.lowercased()], let first = variants.first { return Int(first) }
        return unk
    }

    private func advance(_ suffix: ArraySlice<String>, from state: LSTMState?) -> LSTMState {
        var h = state?.h ?? [Float](repeating: 0, count: embed)
        var c = state?.c ?? [Float](repeating: 0, count: cell)
        var input = [Float](repeating: 0, count: 2 * embed)
        var g = [Float](repeating: 0, count: gates)
        var hidden = [Float](repeating: 0, count: cell)
        var tokens = suffix.map(id(of:))
        if state == nil { tokens.insert(bos, at: 0) }
        for token in tokens where token != pad {
            for k in 0..<embed {
                input[k] = Float(base.load(fromByteOffset: embeddingAt + token * embed + k, as: Int8.self)) * embedScale
            }
            for k in 0..<embed { input[embed + k] = h[k] }
            vDSP_mmul(gateWeights, 1, input, 1, &g, 1, vDSP_Length(gates), 1, vDSP_Length(2 * embed))
            vDSP_vadd(g, 1, gateBias, 1, &g, 1, vDSP_Length(gates))
            // Gates: [cell input | forget (+ bias) | output], each through its scale-invariant activation.
            let z = Self.scaleInvariantTanh(Array(g[0..<cell]))
            var forget = Array(g[cell..<2 * cell])
            for k in 0..<cell { forget[k] += forgetBias }
            let f = Self.scaleInvariantSigmoid(forget)
            let o = Self.scaleInvariantSigmoid(Array(g[2 * cell..<3 * cell]))
            for k in 0..<cell { c[k] = f[k] * c[k] + (1 - f[k]) * z[k] }
            let tc = Self.scaleInvariantTanh(c)
            for k in 0..<cell { hidden[k] = o[k] * tc[k] }
            vDSP_mmul(projection, 1, hidden, 1, &h, 1, vDSP_Length(embed), 1, vDSP_Length(cell))
        }
        return LSTMState(h: h, c: c)
    }

    private func output(_ h: [Float]) -> [Float] {
        // Output layer in blocks: int8 rows to floats, then one matrix product per block.
        var logits = [Float](repeating: 0, count: vocabularySize)
        let block = 1024
        var rows = [Float](repeating: 0, count: block * embed)
        var row = 0
        while row < vocabularySize {
            let n = min(block, vocabularySize - row)
            let from = (base + outputAt + row * embed).assumingMemoryBound(to: Int8.self)
            vDSP_vflt8(from, 1, &rows, 1, vDSP_Length(n * embed))
            logits.withUnsafeMutableBufferPointer { out in
                vDSP_mmul(rows, 1, h, 1, out.baseAddress! + row, 1, vDSP_Length(n), 1, vDSP_Length(embed))
            }
            row += n
        }
        var scale = outputScale
        vDSP_vsmul(logits, 1, &scale, &logits, 1, vDSP_Length(vocabularySize))
        let bias = (base + outputBiasAt).assumingMemoryBound(to: Float.self)
        vDSP_vadd(logits, 1, bias, 1, &logits, 1, vDSP_Length(vocabularySize))
        // log-softmax
        var maximum: Float = 0
        vDSP_maxv(logits, 1, &maximum, vDSP_Length(vocabularySize))
        var shifted = [Float](repeating: 0, count: vocabularySize)
        var negMax = -maximum
        vDSP_vsadd(logits, 1, &negMax, &shifted, 1, vDSP_Length(vocabularySize))
        var count = Int32(vocabularySize)
        var exps = [Float](repeating: 0, count: vocabularySize)
        vvexpf(&exps, shifted, &count)
        var total: Float = 0
        vDSP_sve(exps, 1, &total, vDSP_Length(vocabularySize))
        var minusLogTotal = -log(total)
        vDSP_vsadd(shifted, 1, &minusLogTotal, &shifted, 1, vDSP_Length(vocabularySize))
        return shifted
    }

    /// max(x, 0) / max(1e-8, max(x)): Gboard's ScaleInvariantSigmoid.
    static func scaleInvariantSigmoid(_ x: [Float]) -> [Float] {
        let m = max(1e-8, x.max() ?? 0)
        return x.map { max($0, 0) / m }
    }

    /// x / max(1e-8, max|x|): Gboard's ScaleInvariantTanh.
    static func scaleInvariantTanh(_ x: [Float]) -> [Float] {
        let m = max(1e-8, x.map(abs).max() ?? 0)
        return x.map { $0 / m }
    }

    // Reused on every keystroke. Apostrophes inside contractions and at either
    // edge of a token carry meaning for the model.
    private static let outerPunctuation = CharacterSet.punctuationCharacters.subtracting(CharacterSet(charactersIn: "'’"))

    /// The words of the sentence `before` ends in, oldest first, without a word still being
    /// typed at its end (`dropsLast`): what follows the last . ! ? or new line, split on
    /// spaces, each word's outer punctuation removed (its apostrophes kept).
    static func sentenceWords(_ before: String, dropsLast: Bool) -> [String] {
        var text = Substring(before)
        if let cut = text.lastIndex(where: { ".!?\n".contains($0) }) { text = text[text.index(after: cut)...] }
        var words = text.split(whereSeparator: { $0 == " " || $0 == "\t" }).map {
            let word = $0.trimmingCharacters(in: outerPunctuation)
            return word.unicodeScalars.contains("’") ? word.replacingOccurrences(of: "’", with: "'") : word
        }.filter { !$0.isEmpty }
        if dropsLast, !words.isEmpty, before.last.map({ $0 != " " }) ?? false { words.removeLast() }
        return words
    }
}

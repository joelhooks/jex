import Foundation
import XCTest
@testable import HEX

/// Exact equivalence tests for `SwipeDecoder`'s bounded-memory
/// prefilter top-K selection (`SwipeDecoder+Prefilter.swift`).
@MainActor
final class SwipeDecoderPrefilterTests: XCTestCase {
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

        mutating func unitDouble() -> Double {
            Double(next() >> 11) * 0x1.0p-53
        }

        mutating func int(inUpperBound bound: Int) -> Int {
            Int(next() % UInt64(bound))
        }
    }

    /// Reference implementation of ascending top-`limit` selection with stable index tie-breaking
    /// (and non-NaN ahead of NaN), matching legacy `pool.sort { rough[$0] < rough[$1] }` on all
    /// non-NaN inputs and defining a total order on NaNs.
    private static func referenceTopIndices(scores: [Double], limit: Int) -> [Int] {
        let k = min(limit, scores.count)
        guard k > 0 else { return [] }
        var indices = Array(scores.indices)
        indices.sort { lhs, rhs in
            let a = scores[lhs]
            let b = scores[rhs]
            if a < b { return true }
            if a > b { return false }
            if a == b { return lhs < rhs }
            if a.isNaN != b.isNaN { return !a.isNaN }
            return lhs < rhs
        }
        if indices.count > k {
            indices.removeLast(indices.count - k)
        }
        return indices
    }

    private static func legacyPoolSort(scores: [Double], limit: Int) -> [Int] {
        let k = min(max(0, limit), scores.count)
        guard k > 0 else { return [] }
        var pool = Array(scores.indices)
        pool.sort { scores[$0] < scores[$1] }
        if pool.count > k {
            pool.removeLast(pool.count - k)
        }
        return pool
    }

    // MARK: - Selection Equivalence

    func testSelectPrefilterIndicesMatchesLegacySortAcrossDistributions() {
        var rng = SplitMix64(seed: 0x511E_D001)

        // Boundary limits around 0, 1, k, 2k, and count.
        let small = (0..<100).map { i in Double((i * 37) % 19) * 0.25 }
        for limit in [-5, 0, 1, 2, 49, 50, 51, 99, 100, 120] {
            let actual = SwipeDecoder.selectPrefilterIndices(count: small.count, limit: limit) { small[$0] }
            let expected = Self.legacyPoolSort(scores: small, limit: limit)
            XCTAssertEqual(actual, expected, "mismatch at count=\(small.count) limit=\(limit)")
        }

        // Exact flush-boundary sizes around default prefilter = 1,500.
        let boundary = (0..<3_001).map { _ in Double(rng.int(inUpperBound: 400)) * 0.125 }
        for limit in [1, 1_499, 1_500, 1_501, 3_000, 3_001] {
            let actual = SwipeDecoder.selectPrefilterIndices(count: boundary.count, limit: limit) { boundary[$0] }
            let expected = Self.legacyPoolSort(scores: boundary, limit: limit)
            XCTAssertEqual(actual, expected, "mismatch at count=\(boundary.count) limit=\(limit)")
        }

        // Adversarial orderings & heavy-tie distributions.
        let allEqual = [Double](repeating: 14.25, count: 5_000)
        let ascending = (0..<6_000).map { Double($0) * 0.01 }
        let descending = (0..<6_000).map { Double(6_000 - $0) * 0.01 }
        let organPipe = (0..<6_000).map { Double($0 < 3_000 ? $0 : 6_000 - $0) * 0.01 }
        let sawtoothTies = (0..<8_000).map { Double($0 % 23) * 0.5 }
        let realisticZipf = (0..<15_000).map { _ -> Double in
            let bucket = Double(rng.int(inUpperBound: 2_000))
            return 8.0 + log(bucket + 1.0) * 4.5 + Double(rng.int(inUpperBound: 8)) * 0.125
        }

        let suites: [(String, [Double], Int)] = [
            ("allEqual", allEqual, 1_500),
            ("ascending", ascending, 1_500),
            ("descending", descending, 1_500),
            ("organPipe", organPipe, 1_500),
            ("sawtoothTies", sawtoothTies, 1_500),
            ("realisticZipf", realisticZipf, 1_500),
            ("empty", [], 1_500),
        ]

        for (name, scores, limit) in suites {
            let actual = SwipeDecoder.selectPrefilterIndices(count: scores.count, limit: limit) { scores[$0] }
            let expected = Self.legacyPoolSort(scores: scores, limit: limit)
            XCTAssertEqual(actual, expected, "distribution \(name) diverged from legacy sort")
        }
    }

    func testSelectPrefilterIndicesHandlesSignedZeroInfinitiesAndNaNs() {
        // Signed zeros tie stably by smaller index; infinities order at the extremes.
        let specials: [Double] = [
            .infinity, 0.0, -0.0, -.infinity, 1.0, -0.0, 0.0, -.infinity, .infinity, .nan, -1.0, .nan,
        ]
        for limit in [1, 2, 4, 6, 9, 10, 11, 12] {
            let actual = SwipeDecoder.selectPrefilterIndices(count: specials.count, limit: limit) { specials[$0] }
            let expected = Self.referenceTopIndices(scores: specials, limit: limit)
            XCTAssertEqual(actual, expected, "special values mismatch at limit=\(limit)")
        }

        // All-NaN across multiple 2k flush boundaries preserves ascending index order.
        let allNaN = [Double](repeating: .nan, count: 4_000)
        XCTAssertEqual(
            SwipeDecoder.selectPrefilterIndices(count: allNaN.count, limit: 1_500) { allNaN[$0] },
            Array(0..<1_500)
        )

        // Late finite values arriving after >2k leading NaNs must displace NaNs.
        var lateFinite = [Double](repeating: .nan, count: 4_000)
        for i in 3_200..<4_000 {
            lateFinite[i] = Double(4_000 - i) * 0.5
        }
        XCTAssertEqual(
            SwipeDecoder.selectPrefilterIndices(count: lateFinite.count, limit: 1_500) { lateFinite[$0] },
            Self.referenceTopIndices(scores: lateFinite, limit: 1_500)
        )

        // Deterministic fuzzing across mixed NaN, ±inf, ±0.0, and tied finite scores.
        var rng = SplitMix64(seed: 0x0A0F_BEEF)
        for trial in 0..<100 {
            let count = 1 + rng.int(inUpperBound: 400)
            let limit = rng.int(inUpperBound: count + 5)
            var scores = [Double]()
            scores.reserveCapacity(count)
            for _ in 0..<count {
                switch rng.int(inUpperBound: 10) {
                case 0: scores.append(.nan)
                case 1: scores.append(.infinity)
                case 2: scores.append(-.infinity)
                case 3: scores.append(-0.0)
                case 4: scores.append(0.0)
                default: scores.append(Double(rng.int(inUpperBound: 7)) * 0.25)
                }
            }
            let actual = SwipeDecoder.selectPrefilterIndices(count: count, limit: limit) { scores[$0] }
            let expected = Self.referenceTopIndices(scores: scores, limit: limit)
            XCTAssertEqual(actual, expected, "fuzz trial \(trial) mismatch (count=\(count), limit=\(limit))")
        }
    }

}

nonisolated extension SwipeDecoder {
    private struct PrefilterEntry: Comparable {
        let score: Double
        let index: Int

        // Index breaks ties just like stable sorting in the original candidate order.
        static func < (a: Self, b: Self) -> Bool {
            if a.score < b.score { return true }
            if a.score > b.score { return false }
            if a.score.isNaN != b.score.isNaN { return !a.score.isNaN }
            return a.index < b.index
        }

        static func == (a: Self, b: Self) -> Bool {
            a.index == b.index && (a.score == b.score || (a.score.isNaN && b.score.isNaN))
        }
    }

    /// Quickselect the best k in place. Limit partitioning work on hostile input by
    /// falling back to a sort of this batch, which has at most 2k entries.
    private static func trim(_ entries: inout [PrefilterEntry], to k: Int) {
        var lo = 0, hi = entries.count - 1
        var budget = 2 * (Int.bitWidth - entries.count.leadingZeroBitCount)
        while lo < hi {
            if budget == 0 {
                entries.sort()
                break
            }
            budget -= 1
            let mid = (lo + hi) / 2
            if entries[mid] < entries[lo] { entries.swapAt(mid, lo) }
            if entries[hi] < entries[lo] { entries.swapAt(hi, lo) }
            if entries[hi] < entries[mid] { entries.swapAt(hi, mid) }
            entries.swapAt(mid, hi)
            let pivot = entries[hi]
            var split = lo
            for i in lo..<hi where entries[i] < pivot {
                entries.swapAt(split, i)
                split += 1
            }
            entries.swapAt(split, hi)
            if split == k - 1 { break }
            if split < k - 1 { lo = split + 1 } else { hi = split - 1 }
        }
        entries.removeLast(entries.count - k)
    }

    /// Stream candidates through a bounded buffer. Once a batch has been trimmed,
    /// later candidates must beat its last survivor to enter the next batch.
    @inline(__always)
    static func selectPrefilterIndices(count: Int, limit: Int, score: (Int) -> Double) -> [Int] {
        let k = min(limit, count)
        guard k > 0 else { return [] }
        let capacity = k + min(k, count - k)
        var entries: [PrefilterEntry] = []
        entries.reserveCapacity(capacity)
        var cutoff: PrefilterEntry?
        for i in 0..<count {
            let entry = PrefilterEntry(score: score(i), index: i)
            if let cutoff, !(entry < cutoff) { continue }
            entries.append(entry)
            if entries.count == capacity && capacity > k {
                trim(&entries, to: k)
                cutoff = entries.last
            }
        }
        if entries.count > k { trim(&entries, to: k) }
        entries.sort()
        return entries.map(\.index)
    }
}

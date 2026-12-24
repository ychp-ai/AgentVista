import Foundation
import os

/// A flat index space over immutable UTC-day buffers. Subranges retain only
/// shared array references. Iteration advances between blocks in constant time.
struct UsageEventSlice: RandomAccessCollection, Sendable {
    struct Block: Sendable {
        var start: Int
        let rows: [StoredUsageQueryRow]
        private let cached = OSAllocatedUnfairLock<UsageTotals?>(initialState: nil)

        init(start: Int = 0, rows: [StoredUsageQueryRow]) {
            self.start = start
            self.rows = rows
        }

        // The aggregate may already have computed the provider breakdown.
        // Reuse it without retaining another copy of the filtered day.
        func selecting(_ provider: UsageProvider, offset: Int) -> Block? {
            let totals = cached.withLock { $0 }
            if let totals, totals.providers[provider] == nil { return nil }
            let isSingleProvider = totals.map { $0.providers.count == 1 }
                ?? rows.allSatisfy { $0.provider == provider }
            if isSingleProvider {
                var result = self
                result.start = offset
                return result
            }
            let selected = rows.filter { $0.provider == provider }
            guard !selected.isEmpty else { return nil }
            let result = Block(start: offset, rows: selected)
            if let totals { result.cached.withLock { $0 = totals.selecting(provider) } }
            return result
        }

        func totals() throws -> UsageTotals {
            if let existing = cached.withLock({ $0 }) { return existing }
            var result = UsageTotals()
            try result.add(rows[...])
            cached.withLock { [result] in $0 = result }
            return result
        }
    }

    let blocks: [Block]
    let startIndex: Int
    let endIndex: Int

    init(_ rows: [StoredUsageQueryRow]) {
        blocks = rows.isEmpty ? [] : [Block(start: 0, rows: rows)]
        startIndex = 0
        endIndex = rows.count
    }

    init(days: [Int64: Block]) {
        var result: [Block] = []
        var offset = 0
        for key in days.keys.sorted() {
            guard var block = days[key], !block.rows.isEmpty else { continue }
            block.start = offset
            result.append(block)
            offset += block.rows.count
        }
        blocks = result
        startIndex = 0
        endIndex = offset
    }

    private init(blocks: [Block], bounds: Range<Int>) {
        self.blocks = blocks
        startIndex = bounds.lowerBound
        endIndex = bounds.upperBound
    }

    private func blockIndex(for index: Int) -> Int {
        var lo = 0
        var hi = blocks.count
        while lo + 1 < hi {
            let mid = lo + (hi - lo) / 2
            if blocks[mid].start <= index { lo = mid } else { hi = mid }
        }
        return lo
    }

    subscript(index: Int) -> StoredUsageQueryRow {
        precondition(indices.contains(index))
        let block = blocks[blockIndex(for: index)]
        return block.rows[index - block.start]
    }

    subscript(bounds: Range<Int>) -> Self {
        precondition(bounds.lowerBound >= startIndex && bounds.upperBound <= endIndex)
        return Self(blocks: blocks, bounds: bounds)
    }

    /// Project an entire prepared history, preserving day boundaries. Days
    /// belonging to just the selected provider share their original storage.
    func selecting(_ provider: UsageProvider) throws -> Self {
        precondition(startIndex == 0 && endIndex == (blocks.last.map { $0.start + $0.rows.count } ?? 0))
        var selected: [Block] = []
        var offset = 0
        for block in blocks {
            try Task.checkCancellation()
            guard let day = block.selecting(provider, offset: offset) else { continue }
            selected.append(day)
            offset += day.rows.count
        }
        return Self(blocks: selected, bounds: 0..<offset)
    }

    /// Whole days reuse raw counts across revisions. Only the two edges
    /// of a local day or subscription period can require partial scans.
    func totals() throws -> UsageTotals {
        var result = UsageTotals()
        guard !isEmpty else { return result }
        for i in blockIndex(for: startIndex)...blockIndex(for: endIndex - 1) {
            let block = blocks[i]
            let lo = Swift.max(0, startIndex - block.start)
            let hi = Swift.min(block.rows.count, endIndex - block.start)
            if lo == 0 && hi == block.rows.count {
                try result.merge(block.totals())
            } else {
                try result.add(block.rows[lo..<hi])
            }
        }
        return result
    }

    struct Iterator: IteratorProtocol {
        let blocks: [Block]
        let end: Int
        var index: Int
        var block: Int

        mutating func next() -> StoredUsageQueryRow? {
            guard index < end else { return nil }
            if block + 1 < blocks.count && index == blocks[block + 1].start { block += 1 }
            defer { index += 1 }
            return blocks[block].rows[index - blocks[block].start]
        }
    }

    func makeIterator() -> Iterator {
        Iterator(blocks: blocks, end: endIndex, index: startIndex, block: blockIndex(for: startIndex))
    }
}

extension UsageEventSlice {
    /// The store orders rows by timestamp and fingerprint. Return the first
    /// index at the cutoff, including all equal timestamps in the next range.
    func lowerBound(at milliseconds: Int64) -> Index {
        lowerBound { $0.observedAtMilliseconds < milliseconds }
    }

    func lowerBound(while precedes: (Element) -> Bool) -> Index {
        var lower = startIndex
        var upper = endIndex
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if precedes(self[middle]) {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        return lower
    }
}

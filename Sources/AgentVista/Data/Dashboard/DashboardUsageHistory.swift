import Foundation
import os

/// One aggregate history per reader. Replacing a day never mutates a prepared
/// query still being analyzed, including the two startup channel projections.
struct DashboardUsageHistory {
    let events: [StoredUsageQueryRow]
    private let revisions: [Int64: Int64]
    let analysis: DashboardHistoryAnalysis

    private init(
        events: [StoredUsageQueryRow], revisions: [Int64: Int64],
        analysis: DashboardHistoryAnalysis = DashboardHistoryAnalysis()
    ) {
        self.events = events
        self.revisions = revisions
        self.analysis = analysis
    }

    static func read(store: UsageReader, previous: Self?) throws -> Self {
        let revisions = try store.usageDayRevisions()
        guard let previous else {
            return try Self(events: store.usageEvents(), revisions: revisions)
        }
        if previous.revisions == revisions { return previous }

        // Revisions survive empty days. A missing revision or a large replay
        // warrants a single ordered scan instead of many disjoint index seeks.
        let changed = revisions.keys.filter { previous.revisions[$0] != revisions[$0] }.sorted()
        guard let first = changed.first, changed.count <= 8,
              previous.revisions.keys.allSatisfy({ revisions[$0] != nil }) else {
            return try Self(events: store.usageEvents(), revisions: revisions)
        }
        let original = previous.events[...]
        var total = original.count
        let patches = try changed.map { start in
            try Task.checkCancellation()
            let end = endOfDay(start)
            let lower = original.lowerBound(at: start)
            let upper = end.map { original.lowerBound(at: $0) } ?? original.endIndex
            let rows = try store.usageEvents(fromMilliseconds: start, toMilliseconds: end)
            total += rows.count - (upper - lower)
            return (range: lower..<upper, rows: rows)
        }
        var events: [StoredUsageQueryRow] = []
        events.reserveCapacity(total)
        var cursor = original.startIndex
        for patch in patches {
            events.append(contentsOf: original[cursor..<patch.range.lowerBound])
            events.append(contentsOf: patch.rows)
            cursor = patch.range.upperBound
        }
        events.append(contentsOf: original[cursor...])
        return Self(
            events: events, revisions: revisions,
            analysis: previous.analysis.reusingPrefix(through: original.lowerBound(at: first))
        )
    }

    private static func endOfDay(_ start: Int64) -> Int64? {
        // All pre-epoch timestamps share a bucket. Avoid overflow at either extreme.
        if start == Int64.min { return 0 }
        let (end, overflow) = start.addingReportingOverflow(86_400_000)
        return overflow ? nil : end
    }
}

/// Each immutable revision owns one result. The reader never waits for analysis;
/// only the load and publication of the value are synchronized.
final class DashboardHistoryAnalysis: Sendable {
    struct Rankings: Sendable {
        let workspace: WorkspaceAnalysisResult
        let models: [ModelUsage]
        let modelUsage: ModelUsageSnapshot
        let providerUsage: [ProviderUsageSummary]
    }

    private struct Window: Equatable, Sendable {
        let calendar: Calendar
        let today: Date
        let sevenDays: Date
        let thirtyDays: Date
        let cycle: Date?
        let historicalCount: Int

        init(_ window: DashboardQueryWindow, rows: DashboardUsageRows) {
            calendar = window.calendar
            today = window.todayStart
            sevenDays = window.sevenDayStart
            thirtyDays = window.thirtyDayStart
            cycle = window.subscriptionCycle?.start
            historicalCount = rows.historical.count
        }
    }

    private struct Entry: Sendable {
        let window: Window
        let workspace: WorkspaceUsageQuery
        let metadata: UsageThreadMetadata
        let counts: [StoredDashboardActivityCount]
        let rankings: Rankings
    }

    private let latest = OSAllocatedUnfairLock<Entry?>(initialState: nil)

    typealias TrendTotals = (UsageAggregate, ModelUsageRanking)
    private let trends = OSAllocatedUnfairLock<[Range<Int>: TrendTotals]>(initialState: [:])

    // Only the first rollup partition can be independent of all current periods.
    // Its input is exactly the first N rows, before the earliest time boundary.
    private typealias WorkspacePrefix = (count: Int, rows: [StoredUsageQueryRow])
    private let prefix = OSAllocatedUnfairLock<WorkspacePrefix?>(initialState: nil)

    func workspacePrefix(count: Int) -> [StoredUsageQueryRow]? {
        prefix.withLock { $0?.count == count ? $0?.rows : nil }
    }

    func saveWorkspacePrefix(count: Int, rows: UsageEventSlice) {
        guard rows.count <= count / 2 else { return }
        let compact = Array(rows)
        prefix.withLock { $0 = (count, compact) }
    }

    // Row indices are valid across revisions only before the first replaced day.
    // A new analysis object prevents late completions overwriting a newer revision.
    func reusingPrefix(through count: Int) -> DashboardHistoryAnalysis {
        let next = DashboardHistoryAnalysis()
        let previous = trends.withLock { $0 }
        let reusable = previous.filter { $0.key.upperBound <= count }
        next.trends.withLock { $0 = reusable }
        if let saved = prefix.withLock({ $0 }), saved.count <= count {
            next.prefix.withLock { $0 = saved }
        }
        return next
    }

    func trendTotals(for range: Range<Int>) -> TrendTotals? {
        trends.withLock { $0[range] }
    }

    func saveTrendTotals(_ totals: TrendTotals, for range: Range<Int>) {
        guard !range.isEmpty else { return }
        trends.withLock {
            // Bound growth when the user repeatedly moves the subscription anchor.
            if $0.count >= 2048 { $0.removeAll(keepingCapacity: true) }
            $0[range] = totals
        }
    }

    static func rankings(
        rows: DashboardUsageRows, window: DashboardQueryWindow, channel: UsageChannel,
        workspace: WorkspaceUsageQuery, metadata: UsageThreadMetadata, activity: ActivityRankingQuery,
        cache: DashboardHistoryAnalysis?
    ) throws -> Rankings {
        let key = Window(window, rows: rows)
        let entry = cache?.latest.withLock { $0 }
        let previous = entry?.window == key ? entry : nil
        if let previous, !workspace.hasActiveTurn, previous.workspace == workspace,
           previous.metadata == metadata, previous.counts == activity.counts {
            return previous.rankings
        }

        let result = try workspace.analyze(
            rows: rows, window: window, channel: channel, metadata: metadata, activityCounts: activity.counts,
            history: cache
        )
        try Task.checkCancellation()
        let rankings = try Rankings(
            workspace: result,
            models: previous?.rankings.models ?? ModelUsageAnalysis.models(from: rows.sevenDays),
            modelUsage: previous?.rankings.modelUsage ?? ModelUsageAnalysis.rankings(for: rows),
            providerUsage: previous?.rankings.providerUsage ?? ModelUsageAnalysis.providerSummaries(for: rows)
        )
        cache?.latest.withLock {
            $0 = Entry(window: key, workspace: workspace, metadata: metadata, counts: activity.counts, rankings: rankings)
        }
        return rankings
    }
}

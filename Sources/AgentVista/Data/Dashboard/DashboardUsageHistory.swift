import Foundation
import os

/// One aggregate history per reader. Replacing a day never mutates a prepared
/// query still being analyzed, including the two startup channel projections.
struct DashboardUsageHistory {
    let events: UsageEventSlice
    private let revisions: [Int64: Int64]
    private let providerRevisions: [UsageProvider: Int64]
    let analysis: DashboardHistoryAnalysis

    /// Must be checked inside the snapshot that reads activity, quotas and sessions.
    func matches(_ store: UsageReader) throws -> Bool {
        try store.usageDayRevisions() == revisions
    }

    private static func dayStart(_ timestamp: Int64) -> Int64 {
        // Mirror the v20 trigger, including timestamps before the Unix epoch.
        timestamp < 0 ? Int64.min : timestamp / 86_400_000 * 86_400_000
    }

    static func read(store: UsageReader, previous: Self?) throws -> Self {
        let revisions = try store.usageDayRevisions()
        if let previous, previous.revisions == revisions { return previous }
        let providers = try store.usageProviderRevisions()
        var unchanged: Set<UsageProvider> = []
        if let previous, previous.revisions.keys.allSatisfy({ revisions[$0] != nil }) {
            if providers != previous.providerRevisions {
                unchanged = Set(UsageProvider.allCases.filter { providers[$0] == previous.providerRevisions[$0] })
            }
            let changed = revisions.keys.filter { previous.revisions[$0] != revisions[$0] }
            if let first = changed.min(), changed.count <= 8 {
                // Copy one reference per retained day, even when an earlier
                // backfill shifts every subsequent row's flat index.
                var days: [Int64: UsageEventSlice.Block] = [:]
                for block in previous.events.blocks {
                    days[dayStart(block.rows[0].observedAtMilliseconds)] = block
                }
                for day in changed {
                    try Task.checkCancellation()
                    let rows = try store.usageEvents(fromMilliseconds: day, toMilliseconds: endOfDay(day))
                    days[day] = UsageEventSlice.Block(rows: rows)
                }
                let prefix = previous.events.lowerBound(at: first)
                return Self(
                    events: UsageEventSlice(days: days), revisions: revisions,
                    providerRevisions: providers,
                    analysis: previous.analysis.reusingPrefix(through: prefix, preserving: unchanged)
                )
            }
        }

        return try Self(
            events: readEvents(store: store, channel: .all),
            revisions: revisions, providerRevisions: providers,
            analysis: previous?.analysis.reusingPrefix(through: 0, preserving: unchanged) ?? DashboardHistoryAnalysis()
        )
    }

    // First load, a large replay or an independent channel query. Stream into
    // the day buffers without retaining a second copy of the complete history.
    static func readEvents(store: UsageReader, channel: UsageChannel) throws -> UsageEventSlice {
        var days: [Int64: [StoredUsageQueryRow]] = [:]
        try store.forEachUsageEvent(channel: channel) { row in
            days[dayStart(row.observedAtMilliseconds), default: []].append(row)
        }
        return UsageEventSlice(days: days.mapValues { UsageEventSlice.Block(rows: $0) })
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

    // Cache independent rankings for the two providers. No filtered event
    // arrays survive the projection. A channel with unchanged events may
    // keep its own index-based ranges, even when aggregate indices shift.
    private let channels = OSAllocatedUnfairLock<[UsageProvider: DashboardHistoryAnalysis]>(initialState: [:])

    func analysis(for provider: UsageProvider) -> DashboardHistoryAnalysis {
        channels.withLock { cache in
            if let existing = cache[provider] { return existing }
            let analysis = DashboardHistoryAnalysis()
            cache[provider] = analysis
            return analysis
        }
    }

    typealias TrendTotals = (UsageAggregate, ModelUsageRanking)
    private let trends = OSAllocatedUnfairLock<[Range<Int>: TrendTotals]>(initialState: [:])

    // Only the first rollup partition can be independent of all current periods.
    // Its input is exactly the first N rows, before the earliest time boundary.
    private typealias WorkspacePrefix = (count: Int, rows: [StoredUsageQueryRow])
    private let prefix = OSAllocatedUnfairLock<WorkspacePrefix?>(initialState: nil)

    func workspacePrefix(count: Int) -> [StoredUsageQueryRow]? {
        prefix.withLock { $0?.count == count ? $0?.rows : nil }
    }

    func saveWorkspacePrefix(count: Int, rows: ArraySlice<StoredUsageQueryRow>) {
        guard rows.count <= count / 2 else { return }
        let compact = Array(rows)
        prefix.withLock { $0 = (count, compact) }
    }

    // Copy the cached values, not the locks. Already running projections can
    // finish with old metadata without displacing a newer ranking.
    private func copyForUnchangedEvents() -> DashboardHistoryAnalysis {
        let copy = DashboardHistoryAnalysis()
        let entry = latest.withLock { $0 }
        let ranges = trends.withLock { $0 }
        let saved = prefix.withLock { $0 }
        copy.latest.withLock { $0 = entry }
        copy.trends.withLock { $0 = ranges }
        copy.prefix.withLock { $0 = saved }
        return copy
    }

    // Row indices are valid across revisions only before the first replaced day.
    // A new analysis object prevents late completions overwriting a newer revision.
    func reusingPrefix(through count: Int, preserving unchanged: Set<UsageProvider>) -> DashboardHistoryAnalysis {
        let next = DashboardHistoryAnalysis()
        let existing = channels.withLock { $0 }
        let preserved = existing.filter { unchanged.contains($0.key) }.mapValues { $0.copyForUnchangedEvents() }
        next.channels.withLock { $0 = preserved }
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
        let workspace = workspace.selecting(channel)
        if let previous, !workspace.hasActiveTurn, previous.workspace == workspace,
           previous.counts == activity.counts,
           workspace.metadataMatches(previous.metadata, metadata, rows: rows, activity: activity) {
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

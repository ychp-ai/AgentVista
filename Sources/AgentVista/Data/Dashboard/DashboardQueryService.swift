import Foundation

final class DashboardQueryService {
    private var history: DashboardUsageHistory?
    private let store: UsageReader

    init(store: UsageReader) {
        self.store = store
    }

    func snapshot(
        now: Date,
        calendar: Calendar,
        usageCalendar: Calendar? = nil,
        firstSubscriptionDate: Date? = nil,
        channel: UsageChannel = .all,
        antigravityQuotas: [QuotaSnapshot] = [],
        antigravityPlanInference: AntigravityPlanInference? = nil,
        metadata: UsageThreadMetadata = UsageThreadMetadata()
    ) throws -> DashboardSnapshot {
        let query = try store.inReadSnapshot {
            try prepare(
                now: now, calendar: calendar, usageCalendar: usageCalendar,
                firstSubscriptionDate: firstSubscriptionDate, channel: channel,
                antigravityQuotas: antigravityQuotas, antigravityPlanInference: antigravityPlanInference,
                metadata: metadata
            )
        }
        return try query.snapshot()
    }

    /// The caller pins revisions, event rows and all other inputs in one read snapshot.
    func prepare(
        now: Date, calendar: Calendar, usageCalendar: Calendar?, firstSubscriptionDate: Date?,
        channel: UsageChannel, antigravityQuotas: [QuotaSnapshot],
        antigravityPlanInference: AntigravityPlanInference?, metadata: UsageThreadMetadata
    ) throws -> PreparedDashboardQuery {
        let window = try DashboardQueryWindow(
            now: now, calendar: calendar, usageCalendar: usageCalendar,
            firstSubscriptionDate: firstSubscriptionDate
        )
        let events: UsageEventSlice
        if channel == .all {
            let current = try DashboardUsageHistory.read(store: store, previous: history)
            history = current
            events = current.events
        } else {
            events = try DashboardUsageHistory.readEvents(store: store, channel: channel)
        }
        let rows = DashboardUsageRows(events, window: window)
        let activity = try ActivityRankingQuery(store: store, window: window, channel: channel)
        let workspace = try WorkspaceUsageQuery(store: store, window: window, channel: channel)
        let quota = try DashboardQuotaQuery(
            store: store, channel: channel, rows: rows, window: window, antigravityQuotas: antigravityQuotas
        )
        return PreparedDashboardQuery(
            window: window, channel: channel, rows: rows, activity: activity, workspace: workspace,
            quotaQuery: quota, antigravityPlanInference: antigravityPlanInference, metadata: metadata,
            historyAnalysis: channel == .all ? history?.analysis : nil
        )
    }
}

/// A single read of the local store. Never capture the connection in a startup
/// task or derive a channel's rankings by subtracting rounded aggregate totals.
struct PreparedDashboardQuery: Sendable {
    let window: DashboardQueryWindow
    let channel: UsageChannel
    let rows: DashboardUsageRows
    let activity: ActivityRankingQuery
    let workspace: WorkspaceUsageQuery
    let quotaQuery: DashboardQuotaQuery
    let antigravityPlanInference: AntigravityPlanInference?
    let metadata: UsageThreadMetadata
    let historyAnalysis: DashboardHistoryAnalysis?

    var quota: DashboardQuotaAnalysis { quotaQuery.analyze() }

    func snapshot() throws -> DashboardSnapshot {
        try Task.checkCancellation()
        return try analyze(rows: rows, activity: activity, quota: quota, channel: channel, analysis: historyAnalysis)
    }

    func channelSnapshot(for provider: UsageProvider, reuseRankings: Bool = false) throws -> DashboardSnapshot {
        precondition(channel == .all)
        try Task.checkCancellation()
        let providerRows = try DashboardUsageRows(rows.all.selecting(provider), window: window)
        let providerActivity = ActivityRankingQuery(counts: activity.counts.filter { $0.provider == provider })
        return try analyze(
            rows: providerRows, activity: providerActivity,
            quota: DashboardQuotaAnalysis(aggregate: quota, provider: provider, now: window.now),
            channel: UsageChannel(providers: [provider]),
            analysis: reuseRankings ? historyAnalysis?.analysis(for: provider) : nil
        )
    }

    private func analyze(
        rows: DashboardUsageRows, activity: ActivityRankingQuery, quota: DashboardQuotaAnalysis,
        channel: UsageChannel, analysis: DashboardHistoryAnalysis?
    ) throws -> DashboardSnapshot {
        try Task.checkCancellation()
        let rankings = try DashboardHistoryAnalysis.rankings(
            rows: rows, window: window, channel: channel, workspace: workspace,
            metadata: metadata, activity: activity, cache: analysis
        )
        let workspaces = rankings.workspace
        try Task.checkCancellation()
        let trends = UsageTrendAnalysis(
            rows: rows, window: window, consumption: quota.consumption, history: analysis
        )
        return DashboardSnapshot(
            planName: quota.planName,
            updatedText: "刚刚刷新",
            periods: try trends.periods(worktimeByPeriodID: workspaces.worktimeByPeriodID),
            subscriptionCycle: window.subscriptionCycle,
            quotas: quota.snapshots,
            quotaHistory: quota.history,
            rollingSevenDayQuotaConsumption: quota.consumption.total(from: quota.history.start),
            outputTokenRate: workspaces.outputTokenRate,
            models: rankings.models,
            dailyUsage: try trends.days(quotaDays: quota.days),
            subscriptionCycleUsage: try trends.subscriptionCycles(),
            activityRankings: try activity.rankings(),
            workspaceUsage: workspaces.rankings,
            modelUsage: rankings.modelUsage,
            issues: quota.issues,
            providerUsage: rankings.providerUsage,
            channel: channel,
            antigravityPlanInference: antigravityPlanInference,
            cacheContext: window.cacheContext
        )
    }
}

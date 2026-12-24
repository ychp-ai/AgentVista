import Foundation

struct DashboardQueryService: Sendable {
    private let store: UsageStore

    init(store: UsageStore) {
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
        try prepare(
            now: now, calendar: calendar, usageCalendar: usageCalendar,
            firstSubscriptionDate: firstSubscriptionDate, channel: channel,
            antigravityQuotas: antigravityQuotas, antigravityPlanInference: antigravityPlanInference,
            metadata: metadata
        ).snapshot()
    }

    func prepare(
        now: Date, calendar: Calendar, usageCalendar: Calendar?, firstSubscriptionDate: Date?,
        channel: UsageChannel, antigravityQuotas: [QuotaSnapshot],
        antigravityPlanInference: AntigravityPlanInference?, metadata: UsageThreadMetadata
    ) throws -> PreparedDashboardQuery {
        let window = try DashboardQueryWindow(
            now: now, calendar: calendar, usageCalendar: usageCalendar,
            firstSubscriptionDate: firstSubscriptionDate
        )
        let rows = try DashboardUsageRows(store.usageEvents(channel: channel), window: window)
        let activity = try ActivityRankingQuery(store: store, window: window, channel: channel)
        let workspace = try WorkspaceUsageQuery(store: store, window: window, channel: channel)
        let quota = try DashboardQuotaQuery(store: store).analyze(
            rows: rows, window: window, channel: channel, antigravityQuotas: antigravityQuotas
        )
        return PreparedDashboardQuery(
            window: window, channel: channel, rows: rows, activity: activity, workspace: workspace,
            quota: quota, antigravityPlanInference: antigravityPlanInference, metadata: metadata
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
    let quota: DashboardQuotaAnalysis
    let antigravityPlanInference: AntigravityPlanInference?
    let metadata: UsageThreadMetadata

    func snapshot() throws -> DashboardSnapshot {
        try analyze(rows: rows, activity: activity, quota: quota, channel: channel)
    }

    func startupSnapshot(for provider: UsageProvider) throws -> DashboardSnapshot {
        precondition(channel == .all)
        try Task.checkCancellation()
        let providerRows = rows.all.contains { $0.provider != provider }
            ? DashboardUsageRows(rows.all.filter { $0.provider == provider }, window: window) : rows
        let providerActivity = ActivityRankingQuery(counts: activity.counts.filter { $0.provider == provider })
        return try analyze(
            rows: providerRows, activity: providerActivity,
            quota: DashboardQuotaAnalysis(aggregate: quota, provider: provider, now: window.now),
            channel: UsageChannel(providers: [provider])
        )
    }

    private func analyze(
        rows: DashboardUsageRows, activity: ActivityRankingQuery, quota: DashboardQuotaAnalysis, channel: UsageChannel
    ) throws -> DashboardSnapshot {
        try Task.checkCancellation()
        let workspaces = try workspace.analyze(
            rows: rows, window: window, channel: channel, metadata: metadata, activityCounts: activity.counts
        )
        try Task.checkCancellation()
        let trends = UsageTrendAnalysis(rows: rows, window: window, consumption: quota.consumption)
        return DashboardSnapshot(
            planName: quota.planName,
            updatedText: "刚刚刷新",
            periods: try trends.periods(worktimeByPeriodID: workspaces.worktimeByPeriodID),
            subscriptionCycle: window.subscriptionCycle,
            quotas: quota.snapshots,
            quotaHistory: quota.history,
            rollingSevenDayQuotaConsumption: quota.consumption.total(from: quota.history.start),
            outputTokenRate: workspaces.outputTokenRate,
            models: try ModelUsageAnalysis.models(from: rows.sevenDays),
            dailyUsage: try trends.days(quotaDays: quota.days),
            subscriptionCycleUsage: try trends.subscriptionCycles(),
            activityRankings: try activity.rankings(),
            workspaceUsage: workspaces.rankings,
            modelUsage: try ModelUsageAnalysis.rankings(for: rows),
            issues: quota.issues,
            providerUsage: try ModelUsageAnalysis.providerSummaries(for: rows),
            channel: channel,
            antigravityPlanInference: antigravityPlanInference
        )
    }
}

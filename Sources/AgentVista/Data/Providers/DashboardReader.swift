import Foundation

/// Owns the read-only connection. No actor hops or file reads inside the SQL transaction.
actor DashboardReader {
    private let store: UsageReader
    private let service: DashboardQueryService

    init(databaseURL: URL) throws {
        store = try UsageReader(readOnlyURL: databaseURL)
        service = DashboardQueryService(store: store)
    }

    func prepare(
        now: Date, calendar: Calendar, usageCalendar: Calendar, firstSubscriptionDate: Date?,
        channel: UsageChannel,
        quota: [QuotaSnapshot], deepSeekBalance: DeepSeekBalance? = nil, antigravityPlanInference: AntigravityPlanInference?,
        metadata: UsageThreadMetadata, status: DashboardSourceStatus, enabledProviders: Set<UsageProvider>
    ) throws -> DashboardReadSnapshot {
        try Task.checkCancellation()
        return try store.inReadSnapshot {
            if channel.providers.contains(.codex), try store.hasPendingForkReconciliation() {
                throw LiveDashboardDataError.pendingForkReconciliation
            }
            var query = try service.prepare(
                now: now, calendar: calendar, usageCalendar: usageCalendar,
                firstSubscriptionDate: firstSubscriptionDate, channel: channel,
                liveQuotas: quota, antigravityPlanInference: antigravityPlanInference,
                metadata: metadata
            )
            query.deepSeekBalance = deepSeekBalance
            try Task.checkCancellation()
            return try DashboardReadSnapshot(
                query: query, facts: store.sourceFacts(), kinds: store.sessionKindsByProvider(),
                status: status, enabledProviders: enabledProviders
            )
        }
    }
}

/// All database inputs come from one committed snapshot. No connection or reader
/// actor is retained while the caller computes rankings, trends and startup data.
struct DashboardReadSnapshot: Sendable {
    typealias Analysis = @Sendable (PreparedDashboardQuery) async throws -> DashboardSnapshot

    let query: PreparedDashboardQuery
    let facts: StoredSourceFacts
    /// Session source kinds for every provider whose health is not persisted per file.
    let kinds: [UsageProvider: Set<UsageSourceKind>]
    let status: DashboardSourceStatus
    /// Providers whose collection preference is on, regardless of whether any data exists yet.
    let enabledProviders: Set<UsageProvider>

    #if compiler(>=6.2)
    @concurrent
    #endif
    func project(_ provider: UsageProvider) async throws -> DashboardDataResult {
        let snapshot = try query.channelSnapshot(for: provider, reuseRankings: true)
        try Task.checkCancellation()
        return try status.result(
            for: snapshot, facts: facts, kindsByProvider: kinds, importResults: [:],
            enabledProviders: enabledProviders
        )
    }

    // Keep cancellation and task priority while leaving both database actors.
    #if compiler(>=6.2)
    @concurrent
    #endif
    func result(
        prewarm: Bool, importResults: [UsageProvider: ImportResult], analyze: Analysis
    ) async throws -> InitialDashboardData {
        try Task.checkCancellation()
        var channels: [UsageChannel: Task<DashboardSnapshot?, Never>] = [:]
        if prewarm {
            // Finish the shared attribution before starting the projections so
            // no startup task blocks on another task's computation.
            _ = query.aggregateQuota
            try Task.checkCancellation()
            for provider in UsageProvider.allCases {
                channels[UsageChannel(providers: [provider])] = Task.detached(priority: .utility) { [query] in
                    try? query.channelSnapshot(for: provider)
                }
            }
        }
        do {
            let snapshot = try await analyze(query)
            try Task.checkCancellation()
            let result = try status.result(
                for: snapshot, facts: facts, kindsByProvider: kinds,
                importResults: importResults, enabledProviders: enabledProviders
            )
            return InitialDashboardData(aggregate: result, channels: channels)
        } catch {
            for task in channels.values { task.cancel() }
            throw error
        }
    }
}

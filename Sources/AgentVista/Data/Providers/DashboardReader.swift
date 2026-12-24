import Foundation

/// Owns the read-only connection. No actor hops or file reads inside the SQL transaction.
actor DashboardReader {
    private let store: UsageReader

    init(databaseURL: URL) throws {
        store = try UsageReader(readOnlyURL: databaseURL)
    }

    func load(
        now: Date, calendar: Calendar, usageCalendar: Calendar, firstSubscriptionDate: Date?,
        channel: UsageChannel, prewarm: Bool,
        quota: (quotas: [QuotaSnapshot], planInference: AntigravityPlanInference?),
        metadata: UsageThreadMetadata, status: DashboardSourceStatus,
        importResults: [UsageProvider: ImportResult], antigravityEnabled: Bool
    ) throws -> InitialDashboardData {
        try Task.checkCancellation()
        let (query, facts, kinds) = try store.inReadSnapshot {
            let query = try DashboardQueryService(store: store).prepare(
                now: now, calendar: calendar, usageCalendar: usageCalendar,
                firstSubscriptionDate: firstSubscriptionDate, channel: channel,
                antigravityQuotas: quota.quotas, antigravityPlanInference: quota.planInference,
                metadata: metadata
            )
            try Task.checkCancellation()
            return try (query, store.sourceFacts(), store.antigravitySessionKinds())
        }

        // Release the WAL snapshot before calculating rankings or spawning startup tasks.
        var channels: [UsageChannel: Task<DashboardSnapshot?, Never>] = [:]
        if prewarm {
            for provider in UsageProvider.allCases {
                channels[UsageChannel(providers: [provider])] = Task.detached(priority: .utility) {
                    try? query.startupSnapshot(for: provider)
                }
            }
        }
        do {
            let result = try status.result(
                for: query.snapshot(), facts: facts, agyKinds: kinds,
                importResults: importResults, antigravityEnabled: antigravityEnabled
            )
            return InitialDashboardData(aggregate: result, channels: channels)
        } catch {
            for task in channels.values { task.cancel() }
            throw error
        }
    }
}

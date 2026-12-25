import Foundation

/// Read under the client's database gate. Analysis can then run on immutable values
/// while the next import owns the connection.
struct WorkspaceUsageQuery: Equatable, Sendable {
    private var scope: UsageChannel
    private let configurations: [String: StoredWorkspaceConfiguration]
    private let aliases: [String: String]
    private let catalog: [String: WorkspaceIdentity]
    private let bindings: [String: String]
    private var sessions: [StoredSession]
    private var lifecycle: [StoredTurnLifecycleQueryRow]
    private var spawns: [StoredSpawnActivity]

    init(store: UsageReader, window: DashboardQueryWindow, channel: UsageChannel) throws {
        scope = channel
        configurations = try store.workspaceConfigurations()
        aliases = try store.workspaceAliases()
        catalog = try store.workspaceCatalog()
        bindings = try store.workspaceConfigurationBindings()
        sessions = try store.sessions(channel: channel)
        lifecycle = try store.turnLifecycleEvents(toMilliseconds: window.end, channel: channel)
        spawns = try store.spawnActivities(toMilliseconds: window.end, channel: channel)
    }

    // Catalog and aliases are shared. A different provider's open turns,
    // session timestamps and activities must not invalidate a closed ranking.
    func selecting(_ channel: UsageChannel) -> Self {
        guard scope != channel else { return self }
        var selected = self
        selected.scope = channel
        selected.sessions = sessions.filter { channel.includes($0.provider) }
        selected.lifecycle = lifecycle.filter { channel.includes($0.provider) }
        selected.spawns = spawns.filter { channel.includes($0.provider) }
        return selected
    }

    private func threadIDs(_ rows: DashboardUsageRows, counts: [StoredDashboardActivityCount]) -> Set<String> {
        Set(rows.all.lazy.map(\.threadID)).union(counts.map(\.threadID)).union(sessions.map(\.threadID))
    }

    func metadataMatches(
        _ old: UsageThreadMetadata, _ new: UsageThreadMetadata, rows: DashboardUsageRows, activity: ActivityRankingQuery
    ) -> Bool {
        if old == new { return true }
        guard scope != .all else { return false }
        return threadIDs(rows, counts: activity.counts).allSatisfy { id in
            old.displayTitlesByThreadID[id] == new.displayTitlesByThreadID[id]
                && old.parentThreadIDsByChildThreadID[id] == new.parentThreadIDsByChildThreadID[id]
                && old.childThreadRelationsByChildThreadID[id] == new.childThreadRelationsByChildThreadID[id]
                && old.workspaceConfigurationIDsByThreadID[id] == new.workspaceConfigurationIDsByThreadID[id]
        }
    }

    // Only active turns can have open intervals in ReplyAnalysis. Closed
    // intervals end at lifecycle rows already limited to the current cutoff.
    var hasActiveTurn: Bool {
        sessions.contains { $0.activity == .running && $0.activeTurnID != nil }
    }

    func analyze(
        rows: DashboardUsageRows, window: DashboardQueryWindow, channel: UsageChannel,
        metadata: UsageThreadMetadata, activityCounts: [StoredDashboardActivityCount],
        history: DashboardHistoryAnalysis? = nil
    ) throws -> WorkspaceAnalysisResult {
        let workspaceAliases = WorkspaceIdentityResolver.makeWorkspaceUsageAliases(
            from: rows.historical, explicitAliases: aliases, catalog: catalog,
            configurations: configurations, configurationBindings: bindings
        )
        precondition(channel == scope)
        let matchingThreadIDs = channel == .all ? nil : threadIDs(rows, counts: activityCounts)
        let replies = ReplyAnalysis(
            sessions: sessions, metadata: metadata,
            lifecycleRows: matchingThreadIDs.map { ids in
                lifecycle.filter { ids.contains($0.threadID) }
            } ?? lifecycle,
            spawnActivities: spawns,
            matchingThreadIDs: matchingThreadIDs
        )
        var sourceKindsByThread = sessions.reduce(into: [String: UsageSourceKind]()) {
            $0[$1.threadID] = $1.sourceKind
        }
        for row in rows.historical where sourceKindsByThread[row.threadID] == nil {
            sourceKindsByThread[row.threadID] = row.sourceKind
        }
        let assignedWorkspaces = WorkspaceIdentityResolver.assignedWorkspaces(
            threadIDs: metadata.workspaceConfigurationIDsByThreadID.isEmpty
                ? [] : Set(rows.historical.lazy.map(\.threadID)),
            configurationIDsByThreadID: metadata.workspaceConfigurationIDsByThreadID,
            configurations: configurations,
            parentThreadIDsByChildThreadID: replies.parents
        )
        let sessionLastMessageTimes = sessions.reduce(into: [String: Int64]()) {
            result, session in
            if let updatedAtMilliseconds = session.updatedAtMilliseconds {
                result[session.threadID] = updatedAtMilliseconds
            }
        }
        let analysis = WorkspaceUsageAnalysis(
            window: window,
            sessionLastMessageTimes: sessionLastMessageTimes,
            sourceKindsByThread: sourceKindsByThread,
            replies: replies,
            workspaceAliases: workspaceAliases,
            workspaceConfigurations: configurations,
            assignedWorkspaces: assignedWorkspaces,
            activityCounts: activityCounts
        )
        return try analysis.analyze(rows.historical, history: history)
    }
}

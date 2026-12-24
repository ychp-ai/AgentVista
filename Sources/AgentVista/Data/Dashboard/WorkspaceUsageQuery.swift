import Foundation

/// Read under the client's database gate. Analysis can then run on immutable values
/// while the next import owns the connection.
struct WorkspaceUsageQuery: Equatable, Sendable {
    private let scope: UsageChannel
    private let configurations: [String: StoredWorkspaceConfiguration]
    private let aliases: [String: String]
    private let catalog: [String: WorkspaceIdentity]
    private let bindings: [String: String]
    private let sessions: [StoredSession]
    private let lifecycle: [StoredTurnLifecycleQueryRow]
    private let spawns: [StoredSpawnActivity]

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
        let alreadyFiltered = channel == scope
        let sessions = alreadyFiltered ? self.sessions : self.sessions.filter { channel.includes($0.provider) }
        let matchingThreadIDs = channel == .all ? nil : Set(rows.all.lazy.map(\.threadID))
            .union(activityCounts.map(\.threadID)).union(sessions.map(\.threadID))
        let replies = ReplyAnalysis(
            sessions: sessions, metadata: metadata,
            lifecycleRows: matchingThreadIDs.map { ids in
                lifecycle.filter { (alreadyFiltered || channel.includes($0.provider)) && ids.contains($0.threadID) }
            } ?? lifecycle,
            spawnActivities: alreadyFiltered ? spawns : spawns.filter { channel.includes($0.provider) },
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

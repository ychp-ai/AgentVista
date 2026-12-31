import Foundation

enum SourceHealth: String, Sendable {
    case connected
    case installed
    case queryFailed
    case missing
    case degraded
    case unsupported
}

struct SourceSummary: Sendable {
    let cli: SourceHealth
    let desktop: SourceHealth
    let index: SourceHealth
    let lastSuccessfulRefresh: Date?
    var codexLastSuccessfulRefresh: Date?
    var antigravityLastSuccessfulRefresh: Date?
    var antigravity: SourceHealth = .missing
    var antigravityIDE: SourceHealth = .missing
    /// Installation and local records are independent of the most recent online response.
    var antigravityCLISessions: SourceHealth = .missing
    var antigravityCLI: SourceHealth = .missing
    var antigravityOrca: SourceHealth = .missing
    var antigravityEnabled: Bool = false
    var modelSources: Set<UsageSourceKind> = []
    var modelLastRefresh: [UsageProvider: Date] = [:]
    var failedModelProviders: Set<UsageProvider> = []
}

enum DashboardDataResult: Sendable {
    case loaded(DashboardSnapshot, SourceSummary)
    case empty(SourceSummary)
    case stale(DashboardSnapshot, SourceSummary, String)
    case unsupported(String)
}

/// A projection belongs only to this publication. The store never caches the
/// captured query with its visible snapshot or uses it for later selections.
typealias DashboardChannelProjection = @Sendable (UsageChannel) async throws -> DashboardDataResult

struct DashboardUpdate: Sendable {
    let aggregate: DashboardDataResult
    var shouldConfirmPartialRead = false
    var project: DashboardChannelProjection?
}

struct InitialDashboardData: Sendable {
    let aggregate: DashboardDataResult
    let channels: [UsageChannel: Task<DashboardSnapshot?, Never>]
}

protocol DashboardDataClient: Sendable {
    var cacheContext: DashboardCacheContext { get }
    var displayDate: Date { get }
    func loadInitial() async throws -> InitialDashboardData
    func loadCached() async throws -> DashboardDataResult
    func loadCached(channel: UsageChannel) async throws -> DashboardDataResult
    func refreshEarlySources(scope: ImportScope) async throws -> DashboardDataResult?
    func updateQuotaObservations(in scope: DashboardRefreshScope) async throws -> Bool
    func refreshUsage() async throws -> DashboardDataResult
    func refreshForDisplay(in scope: DashboardRefreshScope) async throws -> DashboardUpdate
    func backfillHistory() async throws -> DashboardDataResult
    func rebuildFromLocalData(
        progress: @escaping ImportProgressHandler
    ) async throws -> DashboardDataResult
}

extension DashboardDataClient {
    var displayDate: Date { cacheContext.now }
    var cacheContext: DashboardCacheContext { DashboardCacheContext() }

    func refreshForDisplay(in scope: DashboardRefreshScope) async throws -> DashboardUpdate {
        // Clients without source diagnostics retain one confirmation for partial reads.
        DashboardUpdate(aggregate: try await refreshUsage(), shouldConfirmPartialRead: true)
    }

    func loadInitial() async throws -> InitialDashboardData {
        InitialDashboardData(aggregate: try await loadCached(), channels: [:])
    }

    func loadCached(channel: UsageChannel) async throws -> DashboardDataResult {
        guard channel == .all else { throw LiveDashboardDataError.channelSelectionUnavailable }
        return try await loadCached()
    }

    func refreshEarlySources(scope: ImportScope) async throws -> DashboardDataResult? { nil }
    func updateQuotaObservations(in scope: DashboardRefreshScope) async throws -> Bool { false }

    func rebuildFromLocalData() async throws -> DashboardDataResult {
        try await rebuildFromLocalData(progress: { _ in })
    }
}

enum LiveDashboardDataError: Error {
    case pendingForkReconciliation
    case initializationFailed
    case importFailed
    case channelSelectionUnavailable
}

actor UnavailableDashboardDataClient: DashboardDataClient {
    func loadCached() async throws -> DashboardDataResult {
        throw LiveDashboardDataError.initializationFailed
    }

    func refreshUsage() async throws -> DashboardDataResult {
        throw LiveDashboardDataError.initializationFailed
    }

    func backfillHistory() async throws -> DashboardDataResult {
        throw LiveDashboardDataError.initializationFailed
    }

    func rebuildFromLocalData(
        progress: @escaping ImportProgressHandler
    ) async throws -> DashboardDataResult {
        throw LiveDashboardDataError.initializationFailed
    }
}

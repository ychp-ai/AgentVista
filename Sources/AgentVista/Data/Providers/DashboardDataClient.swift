import Foundation

enum SourceHealth: String, Sendable {
    case connected
    case missing
    case degraded
    case unsupported
}

struct SourceSummary: Sendable {
    let cli: SourceHealth
    let desktop: SourceHealth
    let index: SourceHealth
    let lastSuccessfulRefresh: Date?
    var antigravity: SourceHealth = .missing
    var antigravityIDE: SourceHealth = .missing
    var antigravityCLI: SourceHealth = .missing
    var antigravityOrca: SourceHealth = .missing
    var antigravityEnabled: Bool = false
}

enum DashboardDataResult: Sendable {
    case loaded(DashboardSnapshot, SourceSummary)
    case empty(SourceSummary)
    case stale(DashboardSnapshot, SourceSummary, String)
    case unsupported(String)
}

struct InitialDashboardData: Sendable {
    let aggregate: DashboardDataResult
    let channels: [UsageChannel: Task<DashboardSnapshot?, Never>]
}

protocol DashboardDataClient: Sendable {
    func loadInitial() async throws -> InitialDashboardData
    func loadCached() async throws -> DashboardDataResult
    func loadCached(channel: UsageChannel) async throws -> DashboardDataResult
    func refreshEarlySources(scope: ImportScope) async throws -> DashboardDataResult?
    func refreshQuotas() async throws -> DashboardDataResult?
    func refreshUsage() async throws -> DashboardDataResult
    func backfillHistory() async throws -> DashboardDataResult
    func rebuildFromLocalData(
        progress: @escaping ImportProgressHandler
    ) async throws -> DashboardDataResult
}

extension DashboardDataClient {
    func loadInitial() async throws -> InitialDashboardData {
        InitialDashboardData(aggregate: try await loadCached(), channels: [:])
    }

    func loadCached(channel: UsageChannel) async throws -> DashboardDataResult {
        guard channel == .all else { throw LiveDashboardDataError.channelSelectionUnavailable }
        return try await loadCached()
    }

    func refreshEarlySources(scope: ImportScope) async throws -> DashboardDataResult? { nil }
    func refreshQuotas() async throws -> DashboardDataResult? { nil }

    func rebuildFromLocalData() async throws -> DashboardDataResult {
        try await rebuildFromLocalData(progress: { _ in })
    }
}

enum LiveDashboardDataError: Error {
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

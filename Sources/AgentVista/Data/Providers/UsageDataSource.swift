import Foundation

enum UsageImportRequest: Sendable {
    case refresh(ImportScope, beforeReset: (@Sendable () async throws -> Void)? = nil)
    case rebuild(ImportProgressHandler)
}

/// A source owns its file formats, checkpoints and in-memory thread metadata.
/// Collection and dashboard selection are independent. Disabled data stays queryable.
protocol UsageDataSource: Sendable {
    var provider: UsageProvider { get }
    var isEnabled: Bool { get }
    var publishesEarly: Bool { get }

    /// Nil means a successful early pass still covers this request.
    func run(_ request: UsageImportRequest, earlyOnly: Bool) async throws -> ImportResult?
    func threadMetadata(reuseCached: Bool) async -> UsageThreadMetadata
}

/// Importers share one writer and run serially. Metadata reads can overlap a scan.
struct UsageSources: Sendable {
    private let early: [any UsageDataSource]
    private let regular: [any UsageDataSource]

    init(_ sources: [any UsageDataSource]) {
        precondition(Set(sources.map(\.provider)).count == sources.count, "Duplicate usage provider")
        early = sources.filter(\.publishesEarly)
        regular = sources.filter { !$0.publishesEarly }
    }

    func isEnabled(_ provider: UsageProvider) -> Bool {
        (early + regular).contains { $0.provider == provider && $0.isEnabled }
    }

    func run(
        _ request: UsageImportRequest,
        earlyOnly: Bool = false,
        providers: Set<UsageProvider> = Set(UsageProvider.allCases)
    ) async throws -> [UsageProvider: ImportResult] {
        // Refresh lightweight sources first. Rebuild the primary store before replaying those sources.
        let ordered: [any UsageDataSource] = switch request {
        case .refresh: earlyOnly ? early : early + regular
        case .rebuild: regular + early
        }
        var results: [UsageProvider: ImportResult] = [:]
        for source in ordered {
            try Task.checkCancellation()
            guard providers.contains(source.provider), source.isEnabled else { continue }
            results[source.provider] = try await source.run(request, earlyOnly: earlyOnly)
            try Task.checkCancellation()
        }
        return results
    }

    func threadMetadata(reuseCached: Bool) async throws -> UsageThreadMetadata {
        var result = UsageThreadMetadata()
        for source in early + regular where source.isEnabled {
            try Task.checkCancellation()
            result.merge(await source.threadMetadata(reuseCached: reuseCached))
        }
        return result
    }
}

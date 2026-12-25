import Foundation

actor CodexUsageSource: UsageDataSource {
    let provider = UsageProvider.codex
    let isEnabled = true
    let publishesEarly = false
    private let importer: CodexImporter
    private let rootURL: URL
    private let discovery: CodexSourceDiscovery
    private let beforeImport: @Sendable (ImportScope) async -> Void
    private var cachedMetadata: UsageThreadMetadata?

    init(rootURL: URL, store: UsageStore, calendar: Calendar,
         beforeImport: @escaping @Sendable (ImportScope) async -> Void) {
        self.rootURL = rootURL
        self.beforeImport = beforeImport
        importer = CodexImporter(rootURL: rootURL, store: store, calendar: calendar)
        discovery = CodexSourceDiscovery()
    }

    func run(_ request: UsageImportRequest, earlyOnly: Bool) async throws -> ImportResult? {
        switch request {
        case .refresh(let scope, let beforeReset):
            await beforeImport(scope)
            try Task.checkCancellation()
            return await importer.refresh(scope: scope, beforeReset: beforeReset)
        case .rebuild(let progress):
            await beforeImport(.history)
            try Task.checkCancellation()
            return await importer.rebuildFromLocalData(progress: progress)
        }
    }

    func threadMetadata(reuseCached: Bool) -> UsageThreadMetadata {
        // A channel switch describes the last aggregate. Avoid rescanning historical headers.
        if reuseCached, let cachedMetadata { return cachedMetadata }
        let metadata = discovery.threadDashboardMetadata(rootURL: rootURL)
        cachedMetadata = metadata
        return metadata
    }
}

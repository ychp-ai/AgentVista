import Foundation

actor AntigravityUsageSource: UsageDataSource {
    let provider = UsageProvider.antigravity
    let publishesEarly = true
    private let importer: AntigravityImporter
    private let preferences: @Sendable () -> AntigravityPreferences
    private let now: @Sendable () -> Date

    private var metadata = UsageThreadMetadata()

    init(importer: AntigravityImporter, preferences: @escaping @Sendable () -> AntigravityPreferences,
         now: @escaping @Sendable () -> Date) {
        self.importer = importer
        self.preferences = preferences
        self.now = now
    }

    nonisolated var isEnabled: Bool { preferences().isCollectionEnabled }

    func run(_ request: UsageImportRequest, earlyOnly: Bool) async -> ImportResult? {
        var imported: ImportResult
        switch request {
        case .refresh(let scope, _):
            if !earlyOnly, await importer.consumeEarlyScan(for: scope) { return nil }
            imported = await importer.refresh(scope: scope, now: now(), earlyOnly: earlyOnly)
        case .rebuild:
            imported = await importer.rebuildFromLocalData(now: now())
        }
        // Publish a completed scan as one value. Readers must not wait on the
        // importer actor while it is synchronously processing a transcript.
        var result = UsageThreadMetadata()
        for (id, metadata) in await importer.dashboardMetadata() {
            result.displayTitlesByThreadID[id] = metadata.title
            result.parentThreadIDsByChildThreadID[id] = metadata.parentThreadID
        }
        if result != metadata { imported.hasDashboardChanges = true }
        metadata = result
        return imported
    }

    func threadMetadata(reuseCached: Bool) -> UsageThreadMetadata {
        metadata
    }
}

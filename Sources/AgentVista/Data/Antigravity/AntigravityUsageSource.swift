import Foundation

struct AntigravityUsageSource: UsageDataSource {
    let provider = UsageProvider.antigravity
    let publishesEarly = true
    let importer: AntigravityImporter
    let preferences: @Sendable () -> AntigravityPreferences
    let now: @Sendable () -> Date

    var isEnabled: Bool { preferences().isCollectionEnabled }

    func run(_ request: UsageImportRequest) async -> ImportResult {
        switch request {
        case .refresh(let scope): await importer.refresh(scope: scope, now: now())
        case .rebuild: await importer.rebuildFromLocalData(now: now())
        }
    }

    func threadMetadata(reuseCached: Bool) async -> UsageThreadMetadata {
        var result = UsageThreadMetadata()
        for (id, metadata) in await importer.dashboardMetadata() {
            result.displayTitlesByThreadID[id] = metadata.title
            result.parentThreadIDsByChildThreadID[id] = metadata.parentThreadID
        }
        return result
    }
}

import Foundation

/// Combines persisted Codex file health with the last Antigravity scan.
/// The dashboard client serializes mutations with the corresponding import.
struct DashboardSourceStatus: Sendable {
    private var antigravityIssues: [ImportIssue] = []
    private var antigravityLastSuccessfulRefresh: Date?

    func changesEarlyHealth(_ results: [UsageProvider: ImportResult]) -> Bool {
        guard let result = results[.antigravity] else { return false }
        return antigravityIssues != result.issues
    }

    // The persisted source status table describes Codex files only.
    mutating func record(
        _ results: [UsageProvider: ImportResult], refreshedAt: Date?, in store: UsageStore
    ) throws {
        if let result = results[.antigravity] {
            antigravityIssues = result.issues
            if result.isSuccessful, let refreshedAt { antigravityLastSuccessfulRefresh = refreshedAt }
        }
        guard let importResult = results[.codex] else { return }
        try store.persistSourceStatus(
            indexHealth: importResult.indexHealth,
            discoveredFileIDs: importResult.discoveredFileIDs,
            issues: importResult.issues,
            processedFileCount: importResult.processedFileCount,
            successfullyProcessedFileIDs: importResult.successfullyProcessedFileIDs,
            refreshAtMilliseconds: refreshedAt.map { Int64($0.timeIntervalSince1970 * 1_000) }
        )
    }

    func result(
        for snapshot: DashboardSnapshot,
        facts: StoredSourceFacts,
        agyKinds: Set<UsageSourceKind>,
        importResults: [UsageProvider: ImportResult],
        antigravityEnabled: Bool
    ) throws -> DashboardDataResult {
        let agyHealth: SourceHealth = !antigravityEnabled ? .missing
            : !antigravityIssues.isEmpty ? .degraded : agyKinds.isEmpty ? .missing : .connected
        let summary = SourceSummary(
            cli: facts.hasCLIData ? .connected : .missing,
            desktop: facts.hasDesktopData ? .connected : .missing,
            index: sourceHealth(for: facts.indexHealth),
            lastSuccessfulRefresh: [antigravityLastSuccessfulRefresh, facts.lastSuccessfulRefreshMilliseconds.map {
                Date(timeIntervalSince1970: TimeInterval($0) / 1_000)
            }].compactMap { $0 }.max(),
            antigravity: agyHealth,
            antigravityIDE: antigravityEnabled && agyKinds.contains(.antigravityIDE) ? .connected : .missing,
            antigravityCLI: antigravityEnabled && agyKinds.contains(.antigravityCLI) ? .connected : .missing,
            antigravityOrca: antigravityEnabled && agyKinds.contains(.antigravityOrca) ? .connected : .missing,
            antigravityEnabled: antigravityEnabled
        )
        let issues = importResults[.codex]?.issues ?? []
        let hasUsage = snapshot.totalTokens > 0 || !snapshot.quotas.isEmpty || !agyKinds.isEmpty
            || snapshot.periods.contains { $0.quotaConsumption.percentagePoints != nil }
        let hasDegradedIndex: Bool
        if case .degraded = facts.indexHealth {
            hasDegradedIndex = true
        } else {
            hasDegradedIndex = false
        }

        if hasUsage || snapshot.channel != .all {
            if !issues.isEmpty || (antigravityEnabled && !antigravityIssues.isEmpty) || hasDegradedIndex
                || facts.hasDegradedFiles || facts.hasUnsupportedFiles {
                return .stale(
                    snapshot,
                    summary,
                    issues.contains(where: { $0.detail == "replacement-incomplete" })
                        ? "Codex 替换文件尚未写完，暂时保留上次统计。" : "部分数据暂不可用，正在显示已成功读取的数据。"
                )
            }
            return .loaded(snapshot, summary)
        }

        if issues.contains(where: { $0.kind == .unsupportedFormat })
            || facts.hasUnsupportedFiles {
            return .unsupported("Codex 数据格式暂不兼容。")
        }
        if facts.hasDegradedFiles {
            throw LiveDashboardDataError.importFailed
        }
        if issues.contains(where: { issue in
            switch issue.kind {
            case .discovery, .read, .decode, .store: true
            case .index, .unsupportedFormat: false
            }
        }) {
            throw LiveDashboardDataError.importFailed
        }
        if antigravityEnabled && !antigravityIssues.isEmpty {
            throw LiveDashboardDataError.importFailed
        }
        return .empty(summary)
    }

    private func sourceHealth(for health: SourceIndexHealth) -> SourceHealth {
        switch health {
        case .available: .connected
        case .missing: .missing
        case .degraded: .degraded
        }
    }
}

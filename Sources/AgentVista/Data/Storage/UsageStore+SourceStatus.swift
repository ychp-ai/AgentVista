import Foundation

extension UsageReader {
    func hasPendingForkReconciliation() throws -> Bool {
        try !database.query(sql: """
            SELECT 1 FROM source_status WHERE provider = 'codex' AND source_kind GLOB 'fork:*' LIMIT 1
            """).isEmpty
    }

    /// The source summary always covers every channel, even for a filtered dashboard.
    /// Codex health comes from its persisted file status, so only in-memory providers appear here.
    func sessionKindsByProvider() throws -> [UsageProvider: Set<UsageSourceKind>] {
        let rows = try database.query(
            sql: "SELECT DISTINCT provider, source_kind FROM sessions WHERE provider != ?",
            bindings: [.text(UsageProvider.codex.rawValue)]
        )
        var result: [UsageProvider: Set<UsageSourceKind>] = [:]
        for values in rows {
            let row = SQLiteRow(table: "sessions", values: values)
            let provider = try row.requiredEnum("provider", as: UsageProvider.self)
            let kind = try row.requiredEnum("source_kind", as: UsageSourceKind.self)
            result[provider, default: []].insert(kind)
        }
        return result
    }

    func pendingForkFiles() throws -> [String] {
        try database.mapQuery(sql: """
            SELECT source_kind FROM source_status WHERE provider = 'codex' AND source_kind GLOB 'fork:*'
            """) { row in
                let key = try SQLiteRow(table: "source_status", values: row).requiredString("source_kind")
                return String(key.dropFirst("fork:".count))
            }
    }

    func sourceFacts() throws -> StoredSourceFacts {
        let sourceRows = try database.query(sql: """
            SELECT source_kind FROM usage_events WHERE provider = 'codex'
            UNION
            SELECT source_kind FROM sessions WHERE provider = 'codex'
            """)
        let sources = try Set(sourceRows.map {
            try SQLiteRow(table: "stored_sources", values: $0).requiredString("source_kind")
        })
        let statusRows = try database.query(
            sql: "SELECT source_kind, state, detail, last_success_at_ms FROM source_status WHERE provider = 'codex'"
        )
        let statuses = try Dictionary(uniqueKeysWithValues: statusRows.map { values in
            let row = SQLiteRow(table: "source_status", values: values)
            return (try row.requiredString("source_kind"), row)
        })
        let indexHealth: SourceIndexHealth
        if let indexRow = statuses["index"] {
            switch try indexRow.requiredString("state") {
            case "available": indexHealth = .available
            case "missing": indexHealth = .missing
            default: indexHealth = .degraded("index-degraded")
            }
        } else {
            indexHealth = .missing
        }
        let lastSuccessfulRefreshMilliseconds: Int64?
        let hasDegradedFiles: Bool
        let hasUnsupportedFiles: Bool
        if let filesRow = statuses["files"] {
            let state = try filesRow.requiredString("state")
            let detail = try filesRow.optionalString("detail")
            lastSuccessfulRefreshMilliseconds = try filesRow.optionalInt64("last_success_at_ms")
            hasDegradedFiles = state == "degraded"
                || (state == "unsupported" && detail == "also-degraded")
            hasUnsupportedFiles = state == "unsupported"
        } else {
            let fileRows = try database.query(sql: """
                SELECT MAX(last_success_at_ms) AS last_success_at_ms,
                       COALESCE(SUM(CASE WHEN format_status = 'supported' THEN 0 ELSE 1 END), 0)
                         AS degraded_count,
                       COALESCE(SUM(CASE WHEN last_error = 'missing-thread-context' THEN 1 ELSE 0 END), 0)
                         AS unsupported_count
                FROM source_files WHERE provider = 'codex'
                """)
            let fileRow = SQLiteRow(table: "source_files", values: fileRows[0])
            lastSuccessfulRefreshMilliseconds = try fileRow.optionalInt64("last_success_at_ms")
            hasDegradedFiles = try fileRow.requiredInt64("degraded_count") > 0
            hasUnsupportedFiles = try fileRow.requiredInt64("unsupported_count") > 0
        }
        return StoredSourceFacts(
            hasCLIData: sources.contains(UsageSourceKind.cli.rawValue),
            hasDesktopData: sources.contains(UsageSourceKind.desktop.rawValue),
            indexHealth: indexHealth,
            lastSuccessfulRefreshMilliseconds: lastSuccessfulRefreshMilliseconds,
            hasDegradedFiles: hasDegradedFiles,
            hasUnsupportedFiles: hasUnsupportedFiles
        )
    }
}

extension UsageStore {
    func recordIndexHealth(_ health: SourceIndexHealth, processedFileCount: Int) throws {
        try persistSourceStatus(
            indexHealth: health,
            discoveredFileIDs: nil,
            issues: [],
            processedFileCount: processedFileCount
        )
    }

    func degradedCodexFileIDs() throws -> Set<String> {
        let rows = try database.query(sql: """
            SELECT source_kind FROM source_status
            WHERE provider = 'codex' AND source_kind LIKE 'file:%' AND state = 'degraded'
            """)
        return try Set(rows.map { values in
            let sourceKind = try SQLiteRow(table: "source_status", values: values)
                .requiredString("source_kind")
            return String(sourceKind.dropFirst("file:".count))
        })
    }

    func persistSourceStatus(
        indexHealth: SourceIndexHealth,
        discoveredFileIDs: [String]?,
        issues: [ImportIssue],
        processedFileCount: Int,
        successfullyProcessedFileIDs: [String] = [],
        refreshAtMilliseconds: Int64? = nil
    ) throws {
        try database.inTransaction {
            let indexState: String
            let indexDetail: String?
            switch indexHealth {
            case .available:
                indexState = "available"
                indexDetail = nil
            case .missing:
                indexState = "missing"
                indexDetail = nil
            case .degraded:
                indexState = "degraded"
                indexDetail = "index-degraded"
            }
            try upsertSourceStatus(
                sourceKind: "index",
                state: indexState,
                detail: indexDetail,
                lastSuccessAtMilliseconds: nil,
                processedFileCount: processedFileCount
            )

            guard let discoveredFileIDs else { return }
            let currentIDs = Set(discoveredFileIDs)
            let successfulIDs = Set(successfullyProcessedFileIDs)
            let previousAggregateRows = try database.query(
                sql: "SELECT last_success_at_ms FROM source_status WHERE provider = 'codex' AND source_kind = 'files'"
            )
            let previousLastSuccess = try previousAggregateRows.first.map {
                try SQLiteRow(table: "source_status", values: $0)
                    .optionalInt64("last_success_at_ms")
            } ?? nil
            let checkpointRows = try database.query(sql: """
                SELECT file_id, last_success_at_ms, format_status, last_error
                FROM source_files WHERE provider = 'codex'
                """)
            var checkpoints: [String: (formatStatus: String, lastError: String?)] = [:]
            var historicalLastSuccess: Int64?
            for values in checkpointRows {
                let row = SQLiteRow(table: "source_files", values: values)
                let fileID = try row.requiredString("file_id")
                checkpoints[fileID] = (
                    formatStatus: try row.requiredString("format_status"),
                    lastError: try row.optionalString("last_error")
                )
                if let value = try row.optionalInt64("last_success_at_ms") {
                    historicalLastSuccess = max(historicalLastSuccess ?? value, value)
                }
            }

            let existingFileStatusRows = try database.query(sql: """
                SELECT source_kind, state FROM source_status
                WHERE provider = 'codex' AND source_kind LIKE 'file:%'
                """)
            for values in existingFileStatusRows {
                let row = SQLiteRow(table: "source_status", values: values)
                let sourceKind = try row.requiredString("source_kind")
                let fileID = String(sourceKind.dropFirst("file:".count))
                if !currentIDs.contains(fileID) {
                    try deleteSourceStatus(sourceKind: sourceKind)
                }
            }

            var issueStates: [String: (state: String, detail: String)] = [:]
            for issue in issues {
                guard let fileID = issue.fileID, currentIDs.contains(fileID) else { continue }
                switch issue.kind {
                case .unsupportedFormat:
                    issueStates[fileID] = ("unsupported", "file-unsupported")
                case .read, .decode, .store:
                    if issueStates[fileID]?.state != "unsupported" {
                        let detail: String
                        switch issue.kind {
                        case .read: detail = "file-read-failed"
                        case .decode: detail = "file-decode-failed"
                        case .store:
                            switch issue.detail {
                            case "checkpoint-read-failed", "transaction-failed": detail = issue.detail
                            default: detail = "file-store-failed"
                            }
                        default: detail = "file-degraded"
                        }
                        issueStates[fileID] = ("degraded", detail)
                    }
                case .discovery, .index:
                    break
                }
            }

            for fileID in currentIDs.sorted() {
                let sourceKind = "file:\(fileID)"
                if let issueState = issueStates[fileID] {
                    try upsertSourceStatus(
                        sourceKind: sourceKind,
                        state: issueState.state,
                        detail: issueState.detail,
                        lastSuccessAtMilliseconds: nil,
                        processedFileCount: 0
                    )
                    continue
                }
                guard let checkpoint = checkpoints[fileID] else {
                    continue
                }
                if checkpoint.lastError == "missing-thread-context" {
                    try upsertSourceStatus(
                        sourceKind: sourceKind,
                        state: "unsupported",
                        detail: "file-unsupported",
                        lastSuccessAtMilliseconds: nil,
                        processedFileCount: 0
                    )
                } else if checkpoint.formatStatus != "supported" || checkpoint.lastError != nil {
                    try upsertSourceStatus(
                        sourceKind: sourceKind,
                        state: "degraded",
                        detail: "file-degraded",
                        lastSuccessAtMilliseconds: nil,
                        processedFileCount: 0
                    )
                } else if successfulIDs.contains(fileID) {
                    try deleteSourceStatus(sourceKind: sourceKind)
                }
            }

            let currentStatusRows = try database.query(sql: """
                SELECT source_kind, state FROM source_status
                WHERE provider = 'codex' AND source_kind LIKE 'file:%'
                """)
            var hasDegraded = false
            var hasUnsupported = false
            for values in currentStatusRows {
                let row = SQLiteRow(table: "source_status", values: values)
                let sourceKind = try row.requiredString("source_kind")
                let fileID = String(sourceKind.dropFirst("file:".count))
                guard currentIDs.contains(fileID) else { continue }
                switch try row.requiredString("state") {
                case "unsupported": hasUnsupported = true
                case "degraded": hasDegraded = true
                default: break
                }
            }
            let fileState: String
            let fileDetail: String?
            if hasUnsupported {
                fileState = "unsupported"
                fileDetail = hasDegraded ? "also-degraded" : nil
            } else if hasDegraded {
                fileState = "degraded"
                fileDetail = nil
            } else {
                fileState = "clean"
                fileDetail = nil
            }
            let lastSuccessfulRefresh = fileState == "clean"
                ? [historicalLastSuccess, previousLastSuccess, refreshAtMilliseconds]
                    .compactMap { $0 }.max()
                : historicalLastSuccess ?? previousLastSuccess
            try upsertSourceStatus(
                sourceKind: "files",
                state: fileState,
                detail: fileDetail,
                lastSuccessAtMilliseconds: lastSuccessfulRefresh,
                processedFileCount: processedFileCount
            )
        }
    }

    private func upsertSourceStatus(
        sourceKind: String,
        state: String,
        detail: String?,
        lastSuccessAtMilliseconds: Int64?,
        processedFileCount: Int
    ) throws {
        try database.execute(
            sql: """
            INSERT INTO source_status(
              source_kind, state, detail, last_success_at_ms, processed_file_count, provider
            ) VALUES (?, ?, ?, ?, ?, 'codex')
            ON CONFLICT(provider, source_kind) DO UPDATE SET
              state = excluded.state,
              detail = excluded.detail,
              last_success_at_ms = excluded.last_success_at_ms,
              processed_file_count = excluded.processed_file_count
            """,
            bindings: [
                .text(sourceKind), .text(state), detail.sqliteValue,
                lastSuccessAtMilliseconds.sqliteValue,
                .integer(Int64(processedFileCount))
            ]
        )
    }

    private func deleteSourceStatus(sourceKind: String) throws {
        try database.execute(
            sql: "DELETE FROM source_status WHERE provider = 'codex' AND source_kind = ?",
            bindings: [.text(sourceKind)]
        )
    }
}

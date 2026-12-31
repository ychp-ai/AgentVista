import Foundation

extension UsageStore {
    func commit(_ batch: ImportBatch) throws {
        try database.inTransaction {
            try commitInCurrentTransaction(batch)
        }
    }

    /// A cold reader must distinguish committed files from a reconciled scan.
    /// Write the marker in the same transaction as the potentially copied usage.
    func commitPendingFork(_ batch: ImportBatch) throws {
        try database.inTransaction {
            try commitInCurrentTransaction(batch)
            try database.execute(sql: """
                INSERT OR IGNORE INTO source_status(provider, source_kind, state)
                VALUES ('codex', ?, 'pending')
                """, bindings: [.text("fork:" + batch.file.fileID)])
        }
    }

    /// Replacement, including invalidation and new checkpoints, is all-or-nothing.
    func replaceSourceFile(with batch: ImportBatch) throws {
        try database.inTransaction {
            try invalidateSourceFileInCurrentTransaction(provider: batch.provider, fileID: batch.file.fileID)
            try commitInCurrentTransaction(batch)
        }
    }

    private func commitInCurrentTransaction(_ batch: ImportBatch) throws {
        try validateProviderOwnership(batch)
        for event in batch.usageEvents {
            let total = try validatedTotal(for: event.usage)
            let inserted = try insertUsageEvent(event, provider: batch.provider, total: total)
            if inserted == 1 {
                try addToHourlyUsage(event, provider: batch.provider, total: total)
            }
        }

        for event in batch.quotaEvents {
            try insertQuotaEvent(event, provider: batch.provider, sourceFileID: batch.file.fileID)
        }
        for event in batch.stateEvents {
            try insertSessionStateEvent(event, provider: batch.provider)
        }
        for event in batch.activityEvents {
            try insertActivityEvent(event, provider: batch.provider)
        }
        for session in batch.sessions {
            try upsertSession(session, provider: batch.provider)
        }
        for checkpoint in batch.threadCheckpoints {
            try upsertThreadCheckpoint(checkpoint, provider: batch.provider)
        }

        try upsertFileCheckpoint(batch.file, provider: batch.provider)
    }

    private func validateProviderOwnership(_ batch: ImportBatch) throws {
        let sourceKinds = batch.usageEvents.map(\.sourceKind) + batch.quotaEvents.map(\.sourceKind)
            + batch.activityEvents.map(\.sourceKind) + batch.sessions.map(\.sourceKind)
        guard sourceKinds.allSatisfy({ $0.provider == batch.provider }) else {
            throw UsageStoreError.providerSourceMismatch
        }
        if batch.provider != .codex {
            let fileID = batch.file.fileID
            guard batch.usageEvents.allSatisfy({ $0.sourceFileID == fileID }),
                  batch.stateEvents.allSatisfy({ $0.sourceFileID == fileID }),
                  batch.activityEvents.allSatisfy({ $0.sourceFileID == fileID }),
                  batch.sessions.allSatisfy({ $0.sourceFileID == fileID }) else {
                throw UsageStoreError.inconsistentSourceFile
            }
        }
        var threadIDs = batch.usageEvents.map(\.threadID) + batch.quotaEvents.map(\.threadID)
        threadIDs += batch.stateEvents.map(\.threadID) + batch.activityEvents.map(\.threadID)
        threadIDs += batch.sessions.map(\.threadID) + batch.threadCheckpoints.map(\.threadID)
        if let threadID = batch.file.threadID { threadIDs.append(threadID) }
        let checks: [(String, String, [String])] = [
            ("source_files", "file_id", [batch.file.fileID]),
            ("source_files", "thread_id", threadIDs),
            ("sessions", "thread_id", threadIDs),
            ("thread_checkpoints", "thread_id", threadIDs),
            ("usage_events", "fingerprint", batch.usageEvents.map(\.fingerprint)),
            ("quota_snapshots", "fingerprint", batch.quotaEvents.map(\.fingerprint)),
            ("session_state_events", "fingerprint", batch.stateEvents.map(\.fingerprint)),
            ("activity_events", "fingerprint", batch.activityEvents.map(\.fingerprint))
        ]
        for (table, column, identifiers) in checks {
            let unique = Array(Set(identifiers))
            for start in stride(from: 0, to: unique.count, by: 400) {
                let chunk = Array(unique[start..<min(start + 400, unique.count)])
                let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                let rows = try database.query(
                    sql: "SELECT 1 FROM \(table) WHERE provider <> ? AND \(column) IN (\(placeholders)) LIMIT 1",
                    bindings: [.text(batch.provider.rawValue)] + chunk.map(SQLiteValue.text)
                )
                if !rows.isEmpty { throw UsageStoreError.providerIdentityCollision(table: table) }
            }
        }
    }

    /// Repairs existing imports as well as new ones, independent of file import order.
    /// Keep a copy until its original has actually committed. Counters/checkpoints
    /// retain the inherited baseline so subsequent child usage remains an increment.
    func removeCopiedUsageEvents(_ copies: [String: String]) throws {
        if copies.isEmpty, try !hasPendingForkReconciliation() { return }
        try database.inTransaction {
            try reconcileCopies(copies)
            try Task.checkCancellation()
            try database.execute(sql: "DELETE FROM source_status WHERE provider = 'codex' AND source_kind GLOB 'fork:*'")
        }
    }

    private func reconcileCopies(_ copies: [String: String]) throws {
        var removed = false
        for (copy, original) in copies where copy != original {
            try Task.checkCancellation()
            // The original must survive this reconciliation, including nested forks.
            guard copies[original] == nil else { continue }
            let rows = try database.query(sql: """
                SELECT 1 FROM usage_events WHERE provider = 'codex' AND fingerprint = ?
                  AND EXISTS (SELECT 1 FROM usage_events WHERE provider = 'codex' AND fingerprint = ?)
                """, bindings: [.text(copy), .text(original)])
            guard !rows.isEmpty else { continue }
            try database.execute(sql: "DELETE FROM usage_events WHERE provider = 'codex' AND fingerprint = ?", bindings: [.text(copy)])
            removed = true
        }
        guard removed else { return }
        try database.execute(sql: "DELETE FROM hourly_usage WHERE provider = 'codex'")
        try database.execute(sql: """
            INSERT INTO hourly_usage(hour_start_ms, provider, model, plan, uncached_input_tokens,
                cached_input_tokens, visible_output_tokens, reasoning_tokens, total_tokens)
            SELECT observed_at_ms - observed_at_ms % 3600000, provider, model, plan,
                SUM(uncached_input_tokens), SUM(cached_input_tokens), SUM(visible_output_tokens),
                SUM(reasoning_tokens), SUM(total_tokens)
            FROM usage_events WHERE provider = 'codex'
            GROUP BY observed_at_ms - observed_at_ms % 3600000, provider, model, plan
            """)
    }

    /// A local client may rewrite or rotate an entire session. Replace changed sessions
    /// and their derived hourly totals together, keeping the previous snapshot on failure.
    func applyModelUsage(_ batches: [ImportBatch], provider: UsageProvider, rebuilding: Bool) throws {
        guard provider == .glm || provider == .deepSeek,
              batches.allSatisfy({ $0.provider == provider }) else { throw UsageStoreError.providerSourceMismatch }
        try database.inTransaction {
            if rebuilding { try clearImportedData(provider: provider) }
            for batch in batches {
                try Task.checkCancellation()
                if !rebuilding, try fileCheckpoint(fileID: batch.file.fileID) != nil {
                    try invalidateSourceFileInCurrentTransaction(provider: provider, fileID: batch.file.fileID)
                }
                try commitInCurrentTransaction(batch)
            }
            try Task.checkCancellation()
        }
    }

    func resetImportedData(provider: UsageProvider = .codex) throws {
        try database.inTransaction { try clearImportedData(provider: provider) }
    }

    /// The previous committed snapshot remains readable until every replacement
    /// file and its cross-file reconciliation have succeeded. Never suspend here.
    func replayCodex(_ replay: ((ImportBatch) throws -> Void) throws -> [String: String]) throws {
        try database.inTransaction {
            try clearImportedData(provider: .codex)
            let copies = try replay(commitInCurrentTransaction)
            try reconcileCopies(copies)
            try Task.checkCancellation()
        }
    }

    private func clearImportedData(provider: UsageProvider) throws {
        for table in ["source_status", "sessions", "session_state_events", "quota_snapshots",
                      "activity_events", "hourly_usage", "usage_events", "thread_checkpoints", "source_files"] {
            try database.execute(sql: "DELETE FROM \(table) WHERE provider = ?", bindings: [.text(provider.rawValue)])
        }
    }

    /// Removes one file atomically. Shared threads require a provider rebuild because
    /// their checkpoints and derived session state cannot safely be separated by file.
    func invalidateSourceFile(provider: UsageProvider, fileID: String) throws {
        try database.inTransaction {
            try invalidateSourceFileInCurrentTransaction(provider: provider, fileID: fileID)
        }
    }

    private func invalidateSourceFileInCurrentTransaction(provider: UsageProvider, fileID: String) throws {
        let bindings: [SQLiteValue] = [.text(provider.rawValue), .text(fileID)]
        var threads: Set<String> = []
        for (table, fileColumn) in [("source_files", "file_id"), ("usage_events", "source_file_id"),
                                    ("activity_events", "source_file_id"), ("session_state_events", "source_file_id"),
                                    ("quota_snapshots", "source_file_id"), ("sessions", "source_file_id")] {
            let rows = try database.query(
                sql: "SELECT DISTINCT thread_id FROM \(table) WHERE provider = ? AND \(fileColumn) = ? AND thread_id IS NOT NULL",
                bindings: bindings
            )
            for values in rows {
                threads.insert(try SQLiteRow(table: table, values: values).requiredString("thread_id"))
            }
        }
        for threadID in threads {
            for (table, fileColumn) in [("source_files", "file_id"), ("usage_events", "source_file_id"),
                                        ("activity_events", "source_file_id"), ("session_state_events", "source_file_id"),
                                        ("quota_snapshots", "source_file_id"), ("sessions", "source_file_id")] {
                let other = try database.query(
                    sql: "SELECT 1 FROM \(table) WHERE provider = ? AND thread_id = ? AND (\(fileColumn) IS NULL OR \(fileColumn) <> ?) LIMIT 1",
                    bindings: [.text(provider.rawValue), .text(threadID), .text(fileID)]
                )
                if !other.isEmpty { throw UsageStoreError.sharedThreadRequiresRebuild(threadID: threadID) }
            }
        }
        let affectedHours = try database.query(sql: """
            SELECT DISTINCT observed_at_ms - observed_at_ms % 3600000 AS hour_start_ms, model, plan
            FROM usage_events WHERE provider = ? AND source_file_id = ?
            """, bindings: bindings)
        for table in ["usage_events", "activity_events", "session_state_events", "quota_snapshots"] {
            try database.execute(sql: "DELETE FROM \(table) WHERE provider = ? AND source_file_id = ?", bindings: bindings)
        }
        try database.execute(sql: "DELETE FROM sessions WHERE provider = ? AND source_file_id = ?", bindings: bindings)
        for threadID in threads {
            try database.execute(sql: "DELETE FROM thread_checkpoints WHERE provider = ? AND thread_id = ?",
                                 bindings: [.text(provider.rawValue), .text(threadID)])
        }
        try database.execute(sql: "DELETE FROM source_files WHERE provider = ? AND file_id = ?", bindings: bindings)
        try database.execute(sql: "DELETE FROM source_status WHERE provider = ? AND source_kind = ?",
                             bindings: [.text(provider.rawValue), .text("file:\(fileID)")])
        for values in affectedHours {
            let row = SQLiteRow(table: "usage_events", values: values)
            let hour = try row.requiredInt64("hour_start_ms")
            let model = try row.requiredString("model")
            let plan = try row.requiredString("plan")
            let key: [SQLiteValue] = [.integer(hour), .text(provider.rawValue), .text(model), .text(plan)]
            try database.execute(sql: "DELETE FROM hourly_usage WHERE hour_start_ms = ? AND provider = ? AND model = ? AND plan = ?", bindings: key)
            try database.execute(sql: """
                INSERT INTO hourly_usage(hour_start_ms, provider, model, plan, uncached_input_tokens,
                    cached_input_tokens, visible_output_tokens, reasoning_tokens, total_tokens)
                SELECT ?, ?, ?, ?, SUM(uncached_input_tokens), SUM(cached_input_tokens),
                    SUM(visible_output_tokens), SUM(reasoning_tokens), SUM(total_tokens)
                FROM usage_events
                WHERE provider = ? AND observed_at_ms BETWEEN ? - 3599999 AND ? + 3599999
                  AND observed_at_ms - observed_at_ms % 3600000 = ? AND model = ? AND plan = ?
                HAVING COUNT(*) > 0
                """, bindings: key + [
                    .text(provider.rawValue), .integer(hour), .integer(hour), .integer(hour),
                    .text(model), .text(plan)
                ])
        }
    }

    @discardableResult
    private func insertUsageEvent(_ event: StoredUsageEvent, provider: UsageProvider, total: Int64) throws -> Int32 {
        let alreadyExists = !(try database.query(
            sql: "SELECT 1 AS present FROM usage_events WHERE fingerprint = ? LIMIT 1",
            bindings: [.text(event.fingerprint)]
        )).isEmpty
        try database.execute(
            sql: """
            INSERT INTO usage_events(
              fingerprint, observed_at_ms, thread_id, turn_id, source_kind, model, plan, plan_raw,
              plan_is_inferred, uncached_input_tokens, cached_input_tokens,
              visible_output_tokens, reasoning_tokens, total_tokens, source_file_id, source_offset,
              project_id, project_name, repository_id,
              workspace_id, workspace_name, workspace_root_count, workspace_is_inferred, provider
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(fingerprint) DO UPDATE SET
              workspace_id = excluded.workspace_id,
              workspace_name = excluded.workspace_name,
              workspace_root_count = excluded.workspace_root_count,
              workspace_is_inferred = excluded.workspace_is_inferred
            WHERE
              (usage_events.workspace_id = 'unknown' AND excluded.workspace_id <> 'unknown')
              OR (
                usage_events.workspace_is_inferred = 1
                AND excluded.workspace_is_inferred = 0
                AND excluded.workspace_id <> 'unknown'
              )
            """,
            bindings: [
                .text(event.fingerprint), .integer(event.observedAtMilliseconds), .text(event.threadID),
                event.turnID.sqliteValue, .text(event.sourceKind.rawValue),
                .text(event.model), .text(event.plan.kind.rawValue),
                event.plan.rawValue.sqliteValue, .integer(event.plan.isInferred ? 1 : 0),
                .integer(event.usage.uncachedInput), .integer(event.usage.cachedInput),
                .integer(event.usage.visibleOutput), .integer(event.usage.reasoning),
                .integer(total), .text(event.sourceFileID), .integer(event.sourceOffset),
                .text(event.project.id), .text(event.project.name),
                event.project.repositoryID.sqliteValue,
                .text(event.workspace.id), .text(event.workspace.name),
                .integer(Int64(event.workspace.rootCount)),
                .integer(event.workspace.isInferred ? 1 : 0), .text(provider.rawValue)
            ]
        )
        return alreadyExists ? 0 : 1
    }

    private func addToHourlyUsage(_ event: StoredUsageEvent, provider: UsageProvider, total: Int64) throws {
        let hourStart = event.observedAtMilliseconds - event.observedAtMilliseconds % 3_600_000
        let keyBindings: [SQLiteValue] = [
            .integer(hourStart), .text(provider.rawValue), .text(event.model), .text(event.plan.kind.rawValue)
        ]
        let rows = try database.query(
            sql: """
            SELECT uncached_input_tokens, cached_input_tokens, visible_output_tokens,
                   reasoning_tokens, total_tokens
            FROM hourly_usage
            WHERE hour_start_ms = ? AND provider = ? AND model = ? AND plan = ?
            """,
            bindings: keyBindings
        )

        guard let values = rows.first else {
            try database.execute(
                sql: """
                INSERT INTO hourly_usage(
                  hour_start_ms, provider, model, plan, uncached_input_tokens, cached_input_tokens,
                  visible_output_tokens, reasoning_tokens, total_tokens
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                bindings: keyBindings + [
                    .integer(event.usage.uncachedInput), .integer(event.usage.cachedInput),
                    .integer(event.usage.visibleOutput), .integer(event.usage.reasoning), .integer(total)
                ]
            )
            return
        }

        let row = SQLiteRow(table: "hourly_usage", values: values)
        let uncachedInput = try checkedAdd(
            row.requiredInt64("uncached_input_tokens"),
            event.usage.uncachedInput,
            context: "hourly_usage.uncached_input_tokens"
        )
        let cachedInput = try checkedAdd(
            row.requiredInt64("cached_input_tokens"),
            event.usage.cachedInput,
            context: "hourly_usage.cached_input_tokens"
        )
        let visibleOutput = try checkedAdd(
            row.requiredInt64("visible_output_tokens"),
            event.usage.visibleOutput,
            context: "hourly_usage.visible_output_tokens"
        )
        let reasoning = try checkedAdd(
            row.requiredInt64("reasoning_tokens"),
            event.usage.reasoning,
            context: "hourly_usage.reasoning_tokens"
        )
        let updatedTotal = try checkedAdd(
            row.requiredInt64("total_tokens"),
            total,
            context: "hourly_usage.total_tokens"
        )

        try database.execute(
            sql: """
            UPDATE hourly_usage SET
              uncached_input_tokens = ?, cached_input_tokens = ?, visible_output_tokens = ?,
              reasoning_tokens = ?, total_tokens = ?
            WHERE hour_start_ms = ? AND provider = ? AND model = ? AND plan = ?
            """,
            bindings: [
                .integer(uncachedInput), .integer(cachedInput), .integer(visibleOutput),
                .integer(reasoning), .integer(updatedTotal)
            ] + keyBindings
        )
    }

    private func insertQuotaEvent(_ event: StoredQuotaEvent, provider: UsageProvider, sourceFileID: String) throws {
        let observation = event.observation
        guard observation.remaining.isFinite, (0...1).contains(observation.remaining) else {
            throw UsageStoreError.invalidQuotaRemaining
        }
        try database.execute(
            sql: """
            INSERT INTO quota_snapshots(
              fingerprint, observed_at_ms, thread_id, kind, window_minutes, remaining,
              resets_at_ms, plan, plan_raw, plan_is_inferred, source_kind, provider, source_file_id
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(fingerprint) DO NOTHING
            """,
            bindings: [
                .text(event.fingerprint), .integer(observation.observedAtMilliseconds),
                .text(event.threadID), .text(observation.kind.rawValue),
                .integer(Int64(observation.windowMinutes)), .real(observation.remaining),
                observation.resetsAtMilliseconds.sqliteValue, .text(observation.plan.kind.rawValue),
                observation.plan.rawValue.sqliteValue, .integer(observation.plan.isInferred ? 1 : 0),
                .text(event.sourceKind.rawValue), .text(provider.rawValue), .text(sourceFileID)
            ]
        )
    }

    private func insertSessionStateEvent(_ event: StoredSessionStateEvent, provider: UsageProvider) throws {
        try database.execute(
            sql: """
            INSERT INTO session_state_events(
              fingerprint, thread_id, turn_id, observed_at_ms, kind, source_file_id, source_offset, provider
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(fingerprint) DO NOTHING
            """,
            bindings: [
                .text(event.fingerprint), .text(event.threadID), event.turnID.sqliteValue,
                .integer(event.observedAtMilliseconds), .text(event.kind.rawValue),
                .text(event.sourceFileID), .integer(event.sourceOffset), .text(provider.rawValue)
            ]
        )
    }

    private func insertActivityEvent(_ event: StoredActivityEvent, provider: UsageProvider) throws {
        try database.execute(
            sql: """
            INSERT INTO activity_events(
              fingerprint, observed_at_ms, thread_id, turn_id, kind, name,
              source_kind, source_file_id, source_offset, provider
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(fingerprint) DO NOTHING
            """,
            bindings: [
                .text(event.fingerprint), .integer(event.observedAtMilliseconds),
                .text(event.threadID), event.turnID.sqliteValue, .text(event.kind.rawValue),
                .text(event.name), .text(event.sourceKind.rawValue),
                .text(event.sourceFileID), .integer(event.sourceOffset), .text(provider.rawValue)
            ]
        )
    }

    private func upsertSession(_ session: StoredSession, provider: UsageProvider) throws {
        try database.execute(
            sql: """
            INSERT INTO sessions(
              thread_id, source_kind, created_at_ms, updated_at_ms, activity_state, archive_state,
              child_edge_status, active_turn_id, last_activity_at_ms, last_event_key,
              archive_observed_at_ms, last_model, last_plan, source_file_id, provider
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(thread_id) DO UPDATE SET
              source_kind = excluded.source_kind, created_at_ms = excluded.created_at_ms,
              updated_at_ms = excluded.updated_at_ms, activity_state = excluded.activity_state,
              archive_state = excluded.archive_state, child_edge_status = excluded.child_edge_status,
              active_turn_id = excluded.active_turn_id, last_activity_at_ms = excluded.last_activity_at_ms,
              last_event_key = excluded.last_event_key,
              archive_observed_at_ms = excluded.archive_observed_at_ms,
              last_model = excluded.last_model,
              last_plan = excluded.last_plan, source_file_id = excluded.source_file_id
            """,
            bindings: [
                .text(session.threadID), .text(session.sourceKind.rawValue),
                session.createdAtMilliseconds.sqliteValue, session.updatedAtMilliseconds.sqliteValue,
                .text(session.activity.rawValue), .text(session.archive.rawValue),
                session.childEdgeStatus.sqliteValue, session.activeTurnID.sqliteValue,
                session.state.lastActivityAtMilliseconds.sqliteValue,
                session.state.lastActivityEventKey.sqliteValue,
                session.state.archiveObservedAtMilliseconds.sqliteValue,
                session.lastModel.sqliteValue,
                (session.lastPlan?.rawValue).sqliteValue, session.sourceFileID.sqliteValue, .text(provider.rawValue)
            ]
        )
    }

    private func validatedTotal(for usage: TokenUsageDelta) throws -> Int64 {
        let components = [
            ("uncached_input_tokens", usage.uncachedInput),
            ("cached_input_tokens", usage.cachedInput),
            ("visible_output_tokens", usage.visibleOutput),
            ("reasoning_tokens", usage.reasoning)
        ]
        var total: Int64 = 0
        for (name, value) in components {
            guard value >= 0 else {
                throw UsageStoreError.invalidUsageComponent(name: name, value: value)
            }
            total = try checkedAdd(total, value, context: "usage_events.total_tokens")
        }
        return total
    }
}

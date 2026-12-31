import Foundation

extension UsageReader {
    func totalUsage() throws -> Int64 {
        let rows = try database.query(sql: "SELECT total_tokens FROM usage_events ORDER BY fingerprint")
        var total: Int64 = 0
        for values in rows {
            let row = SQLiteRow(table: "usage_events", values: values)
            total = try checkedAdd(
                total,
                row.requiredInt64("total_tokens"),
                context: "usage_events.total_tokens"
            )
        }
        return total
    }

    func usageEventCount() throws -> Int64 {
        try count(table: "usage_events")
    }

    func quotaEventCount() throws -> Int64 {
        try count(table: "quota_snapshots")
    }

    func sessionStateEventCount() throws -> Int64 {
        try count(table: "session_state_events")
    }

    func activityEventCount() throws -> Int64 {
        try count(table: "activity_events")
    }

    func activityCounts(
        kind: ActivityKind,
        fromMilliseconds: Int64? = nil,
        toMilliseconds: Int64? = nil,
        limit: Int? = 20,
        channel: UsageChannel = .all
    ) throws -> [StoredActivityCount] {
        if let limit, limit <= 0 { return [] }
        var predicates = ["kind = ?"]
        var bindings: [SQLiteValue] = [.text(kind.rawValue)]
        appendChannelPredicates(channel, predicates: &predicates, bindings: &bindings)
        if let fromMilliseconds {
            predicates.append("observed_at_ms >= ?")
            bindings.append(.integer(fromMilliseconds))
        }
        if let toMilliseconds {
            predicates.append("observed_at_ms < ?")
            bindings.append(.integer(toMilliseconds))
        }
        let limitClause: String
        if let limit {
            bindings.append(.integer(Int64(limit)))
            limitClause = "LIMIT ?"
        } else {
            limitClause = ""
        }
        let rows = try database.query(
            sql: """
            SELECT name, COUNT(*) AS count
            FROM activity_events
            WHERE \(predicates.joined(separator: " AND "))
            GROUP BY name
            ORDER BY count DESC, name ASC
            \(limitClause)
            """,
            bindings: bindings
        )
        return try rows.map { values in
            let row = SQLiteRow(table: "activity_events", values: values)
            return StoredActivityCount(
                name: try row.requiredString("name"),
                count: try row.requiredInt64("count")
            )
        }
    }

    func dashboardActivityCounts(
        todayStart: Int64,
        sevenDayStart: Int64,
        thirtyDayStart: Int64,
        toMilliseconds: Int64,
        channel: UsageChannel = .all
    ) throws -> [StoredDashboardActivityCount] {
        var predicates = ["observed_at_ms < ?"]
        var bindings: [SQLiteValue] = [
            .integer(todayStart), .integer(sevenDayStart), .integer(thirtyDayStart), .integer(toMilliseconds)
        ]
        appendChannelPredicates(channel, predicates: &predicates, bindings: &bindings)
        return try database.mapQuery(
            sql: """
            SELECT thread_id, turn_id, kind, name, source_kind, provider,
                   SUM(CASE WHEN observed_at_ms >= ? THEN 1 ELSE 0 END) AS today_count,
                   SUM(CASE WHEN observed_at_ms >= ? THEN 1 ELSE 0 END) AS seven_day_count,
                   SUM(CASE WHEN observed_at_ms >= ? THEN 1 ELSE 0 END) AS thirty_day_count,
                   COUNT(*) AS all_time_count
            FROM activity_events
            WHERE \(predicates.joined(separator: " AND "))
            GROUP BY thread_id, turn_id, kind, name, source_kind, provider
            """,
            bindings: bindings
        ) { values in
            let row = SQLiteRow(table: "activity_events", values: values)
            _ = try row.requiredEnum("source_kind", as: UsageSourceKind.self)
            return StoredDashboardActivityCount(
                provider: try row.requiredEnum("provider", as: UsageProvider.self),
                threadID: try row.requiredString("thread_id"),
                turnID: try row.optionalString("turn_id"),
                kind: try row.requiredEnum("kind", as: ActivityKind.self),
                name: try row.requiredString("name"),
                today: Int(clamping: try row.requiredInt64("today_count")),
                sevenDays: Int(clamping: try row.requiredInt64("seven_day_count")),
                thirtyDays: Int(clamping: try row.requiredInt64("thirty_day_count")),
                allTime: Int(clamping: try row.requiredInt64("all_time_count"))
            )
        }
    }

    func spawnActivities(toMilliseconds: Int64, channel: UsageChannel = .all) throws -> [StoredSpawnActivity] {
        var predicates = [
            "kind = 'tool'", "name = 'spawn_agent'", "turn_id IS NOT NULL", "turn_id <> ''", "observed_at_ms < ?"
        ]
        var bindings: [SQLiteValue] = [.integer(toMilliseconds)]
        appendChannelPredicates(channel, predicates: &predicates, bindings: &bindings)
        return try database.mapQuery(sql: """
            SELECT thread_id, turn_id, observed_at_ms, provider FROM activity_events
            WHERE \(predicates.joined(separator: " AND "))
            ORDER BY observed_at_ms, fingerprint
            """, bindings: bindings) { values in
                let row = SQLiteRow(table: "activity_events", values: values)
                return StoredSpawnActivity(
                    provider: try row.requiredEnum("provider", as: UsageProvider.self),
                    threadID: try row.requiredString("thread_id"),
                    turnID: try row.requiredString("turn_id"),
                    observedAtMilliseconds: try row.requiredInt64("observed_at_ms")
                )
            }
    }

    func latestQuotas() throws -> [StoredQuotaEvent] {
        var seenKinds: Set<QuotaKind> = []
        return try quotaHistory().filter { seenKinds.insert($0.observation.kind).inserted }
    }

    func quotaHistory(provider: UsageProvider = .codex) throws -> [StoredQuotaEvent] {
        try database.mapQuery(
            sql: """
            SELECT fingerprint, observed_at_ms, thread_id, kind, window_minutes, remaining,
                   resets_at_ms, plan, plan_raw, plan_is_inferred, source_kind
            FROM quota_snapshots WHERE provider = ?
            ORDER BY kind, observed_at_ms DESC, fingerprint DESC
            """,
            bindings: [.text(provider.rawValue)]
        ) { values in
            let row = SQLiteRow(table: "quota_snapshots", values: values)
            let kind = try row.requiredEnum("kind", as: QuotaKind.self)
            let plan = try SQLitePlanResolution.from(row: row)
            return StoredQuotaEvent(
                fingerprint: try row.requiredString("fingerprint"),
                threadID: try row.requiredString("thread_id"),
                observation: QuotaObservation(
                    kind: kind,
                    observedAtMilliseconds: try row.requiredInt64("observed_at_ms"),
                    windowMinutes: Int(try row.requiredInt64("window_minutes")),
                    remaining: try row.requiredDouble("remaining"),
                    resetsAtMilliseconds: try row.optionalInt64("resets_at_ms"),
                    plan: plan
                ),
                sourceKind: try row.requiredEnum("source_kind", as: UsageSourceKind.self)
            )
        }
    }

    func hourlyUsage() throws -> [StoredHourlyUsage] {
        let rows = try database.query(
            sql: "SELECT * FROM hourly_usage ORDER BY hour_start_ms, model, plan"
        )
        return try rows.map { values in
            let row = SQLiteRow(table: "hourly_usage", values: values)
            return StoredHourlyUsage(
                hourStartMilliseconds: try row.requiredInt64("hour_start_ms"),
                provider: try row.requiredEnum("provider", as: UsageProvider.self),
                model: try row.requiredString("model"),
                plan: try row.requiredEnum("plan", as: PlanKind.self),
                uncachedInputTokens: try row.requiredInt64("uncached_input_tokens"),
                cachedInputTokens: try row.requiredInt64("cached_input_tokens"),
                visibleOutputTokens: try row.requiredInt64("visible_output_tokens"),
                reasoningTokens: try row.requiredInt64("reasoning_tokens"),
                totalTokens: try row.requiredInt64("total_tokens")
            )
        }
    }

    /// Per-file revisions only increase, including deletes. A provider sum
    /// is stable exactly while none of its files have been touched.
    func usageProviderRevisions() throws -> [UsageProvider: Int64] {
        try database.query(sql: """
            SELECT provider, SUM(revision) AS revision FROM usage_source_revisions GROUP BY provider
            """).reduce(into: [:]) { result, values in
                let row = SQLiteRow(table: "usage_source_revisions", values: values)
                result[try row.requiredEnum("provider", as: UsageProvider.self)] = try row.requiredInt64("revision")
            }
    }

    func usageFileRevisions(provider: UsageProvider) throws -> [String: Int64] {
        try database.query(
            sql: "SELECT source_file_id, revision FROM usage_source_revisions WHERE provider = ?",
            bindings: [.text(provider.rawValue)]
        ).reduce(into: [:]) { result, values in
            let row = SQLiteRow(table: "usage_source_revisions", values: values)
            result[try row.requiredString("source_file_id")] = try row.requiredInt64("revision")
        }
    }

    func usageDayRevisions() throws -> [Int64: Int64] {
        let table = "usage_day_revisions"
        return try database.query(sql: "SELECT day_start_ms, revision FROM usage_day_revisions")
            .reduce(into: [:]) { revisions, values in
                let row = SQLiteRow(table: table, values: values)
                revisions[try row.requiredInt64("day_start_ms")] = try row.requiredInt64("revision")
            }
    }

    func usageEvents(
        fromMilliseconds: Int64? = nil,
        toMilliseconds: Int64? = nil,
        channel: UsageChannel = .all
    ) throws -> [StoredUsageQueryRow] {
        var result: [StoredUsageQueryRow] = []
        try forEachUsageEvent(fromMilliseconds: fromMilliseconds, toMilliseconds: toMilliseconds, channel: channel) {
            result.append($0)
        }
        return result
    }

    func forEachUsageEvent(
        fromMilliseconds: Int64? = nil,
        toMilliseconds: Int64? = nil,
        channel: UsageChannel = .all,
        visit: (StoredUsageQueryRow) throws -> Void
    ) throws {
        var predicates: [String] = []
        var bindings: [SQLiteValue] = []
        appendChannelPredicates(channel, predicates: &predicates, bindings: &bindings)
        if let fromMilliseconds {
            predicates.append("observed_at_ms >= ?")
            bindings.append(.integer(fromMilliseconds))
        }
        if let toMilliseconds {
            predicates.append("observed_at_ms < ?")
            bindings.append(.integer(toMilliseconds))
        }
        let whereClause = predicates.isEmpty ? "" : " WHERE \(predicates.joined(separator: " AND "))"
        try database.forEachRow(
            sql: """
            SELECT fingerprint, provider, source_kind, observed_at_ms, thread_id, turn_id, model, plan, plan_raw, plan_is_inferred,
                   uncached_input_tokens, cached_input_tokens, visible_output_tokens,
                   reasoning_tokens, total_tokens, project_id, project_name, repository_id,
                   workspace_id, workspace_name, workspace_root_count, workspace_is_inferred
            FROM usage_events\(whereClause)
            ORDER BY observed_at_ms, fingerprint
            """,
            bindings: bindings
        ) { values in
            let row = SQLiteRow(table: "usage_events", values: values)
            try visit(StoredUsageQueryRow(
                fingerprint: try row.requiredString("fingerprint"),
                provider: try row.requiredEnum("provider", as: UsageProvider.self),
                observedAtMilliseconds: try row.requiredInt64("observed_at_ms"),
                threadID: try row.requiredString("thread_id"),
                turnID: try row.optionalString("turn_id"),
                model: try row.requiredString("model"),
                plan: try SQLitePlanResolution.from(row: row),
                uncachedInputTokens: try row.requiredInt64("uncached_input_tokens"),
                cachedInputTokens: try row.requiredInt64("cached_input_tokens"),
                visibleOutputTokens: try row.requiredInt64("visible_output_tokens"),
                reasoningTokens: try row.requiredInt64("reasoning_tokens"),
                totalTokens: try row.requiredInt64("total_tokens"),
                project: try projectIdentity(from: row) ?? .unknown,
                workspace: try workspaceIdentity(from: row) ?? .unknown,
                sourceKind: try row.requiredEnum("source_kind", as: UsageSourceKind.self)
            ))
            return true
        }
    }

    private func appendChannelPredicates(
        _ channel: UsageChannel,
        predicates: inout [String],
        bindings: inout [SQLiteValue]
    ) {
        if channel == .noneSelected {
            predicates.append("0 = 1")
            return
        }
        guard channel != .all else { return }
        let providers = UsageProvider.allCases.filter(channel.includes)
        let placeholders = Array(repeating: "?", count: providers.count).joined(separator: ", ")
        predicates.append("provider IN (\(placeholders))")
        bindings.append(contentsOf: providers.map { .text($0.rawValue) })
    }

    /// An account change can arrive in rate_limits without any new tokens.
    /// Both reads use provider/time indexes. Usage wins a timestamp tie.
    func latestExplicitCodexPlan(at milliseconds: Int64) throws -> PlanKind? {
        typealias Observation = (time: Int64, kind: PlanKind)
        func explicit(_ values: [String: SQLiteValue], table: String) throws -> Observation? {
            let row = SQLiteRow(table: table, values: values)
            let plan = try SQLitePlanResolution.from(row: row)
            guard !plan.isInferred else { return nil }
            return (try row.requiredInt64("observed_at_ms"), plan.kind)
        }
        let usage = try database.firstMappedQuery(sql: """
            SELECT observed_at_ms, plan, plan_raw, plan_is_inferred FROM usage_events
            WHERE provider = 'codex' AND observed_at_ms <= ? AND (plan_is_inferred = 0 OR plan_raw IS NOT NULL)
            ORDER BY observed_at_ms DESC, fingerprint DESC
            """, bindings: [.integer(milliseconds)]) { try explicit($0, table: "usage_events") }
        let quota = try database.firstMappedQuery(sql: """
            SELECT observed_at_ms, plan, plan_raw, plan_is_inferred FROM quota_snapshots
            WHERE provider = 'codex' AND kind = 'weekly' AND window_minutes = 10080
              AND observed_at_ms > ? AND observed_at_ms <= ? AND (plan_is_inferred = 0 OR plan_raw IS NOT NULL)
            ORDER BY observed_at_ms DESC, fingerprint DESC
            """, bindings: [.integer(usage?.time ?? .min), .integer(milliseconds)]) {
                try explicit($0, table: "quota_snapshots")
            }
        return quota?.kind ?? usage?.kind
    }

    func turnLifecycleEvents(
        toMilliseconds: Int64? = nil,
        channel: UsageChannel = .all
    ) throws -> [StoredTurnLifecycleQueryRow] {
        var predicates = ["turn_id IS NOT NULL", "turn_id <> ''"]
        var bindings: [SQLiteValue] = []
        appendChannelPredicates(channel, predicates: &predicates, bindings: &bindings)
        if let toMilliseconds {
            predicates.append("observed_at_ms < ?")
            bindings.append(.integer(toMilliseconds))
        }
        return try database.mapQuery(sql: """
            SELECT thread_id, turn_id, observed_at_ms, kind, provider
            FROM session_state_events
            WHERE \(predicates.joined(separator: " AND "))
            ORDER BY observed_at_ms, fingerprint
            """, bindings: bindings) { values in
            let row = SQLiteRow(table: "session_state_events", values: values)
            return StoredTurnLifecycleQueryRow(
                threadID: try row.requiredString("thread_id"),
                turnID: try row.requiredString("turn_id"),
                observedAtMilliseconds: try row.requiredInt64("observed_at_ms"),
                kind: try row.requiredEnum("kind", as: SessionLifecycleKind.self),
                provider: try row.requiredEnum("provider", as: UsageProvider.self)
            )
        }
    }

    func session(threadID: String) throws -> StoredSession? {
        try database.mapQuery(
            sql: "SELECT * FROM sessions WHERE thread_id = ?", bindings: [.text(threadID)]
        ) { try storedSession(from: SQLiteRow(table: "sessions", values: $0)) }.first
    }

    func sessions(channel: UsageChannel = .all) throws -> [StoredSession] {
        var predicates: [String] = []
        var bindings: [SQLiteValue] = []
        appendChannelPredicates(channel, predicates: &predicates, bindings: &bindings)
        let whereClause = predicates.isEmpty ? "" : " WHERE \(predicates.joined(separator: " AND "))"
        return try database.mapQuery(
            sql: "SELECT * FROM sessions\(whereClause) ORDER BY thread_id", bindings: bindings
        ) { try storedSession(from: SQLiteRow(table: "sessions", values: $0)) }
    }

    func sessionQueryRows() throws -> [StoredSessionQueryRow] {
        let sessionRows = try database.query(sql: """
            SELECT s.*, sf.last_record_at_ms AS source_last_record_at_ms
            FROM sessions AS s
            LEFT JOIN source_files AS sf ON sf.file_id = s.source_file_id
            ORDER BY s.thread_id
            """)
        let tokenRows = try database.query(
            sql: "SELECT thread_id, total_tokens FROM usage_events ORDER BY thread_id, fingerprint"
        )
        var totals: [String: Int64] = [:]
        for values in tokenRows {
            let row = SQLiteRow(table: "usage_events", values: values)
            let threadID = try row.requiredString("thread_id")
            totals[threadID] = try checkedAdd(
                totals[threadID, default: 0],
                row.requiredInt64("total_tokens"),
                context: "usage_events.thread_total_tokens"
            )
        }
        return try sessionRows.map { values in
            let row = SQLiteRow(table: "sessions", values: values)
            let session = try storedSession(from: row)
            return StoredSessionQueryRow(
                session: session,
                sourceLastRecordAtMilliseconds: try row.optionalInt64("source_last_record_at_ms"),
                totalTokens: totals[session.threadID, default: 0]
            )
        }
    }

    private func count(table: String) throws -> Int64 {
        let rows = try database.query(sql: "SELECT COUNT(*) AS count FROM \(table)")
        guard let values = rows.first else {
            throw UsageStoreError.corruptColumn(
                table: table,
                column: "count",
                expected: "INTEGER",
                actual: nil
            )
        }
        return try SQLiteRow(table: table, values: values).requiredInt64("count")
    }

    func planResolution(from row: SQLiteRow) throws -> PlanResolution? {
        try SQLitePlanResolution.optional(from: row)
    }

    func projectIdentity(from row: SQLiteRow) throws -> ProjectIdentity? {
        guard let id = try row.optionalString("project_id"),
              let name = try row.optionalString("project_name"),
              !id.isEmpty, !name.isEmpty else { return nil }
        return ProjectIdentity(
            id: id,
            name: name,
            repositoryID: try row.optionalString("repository_id")
        )
    }

    func workspaceIdentity(from row: SQLiteRow) throws -> WorkspaceIdentity? {
        guard let id = try row.optionalString("workspace_id"),
              let name = try row.optionalString("workspace_name"),
              let rootCount = try row.optionalInt64("workspace_root_count"),
              !id.isEmpty, !name.isEmpty, rootCount >= 0 else { return nil }
        let inferredValue = try row.optionalInt64("workspace_is_inferred") ?? 0
        guard inferredValue == 0 || inferredValue == 1 else { return nil }
        return WorkspaceIdentity(
            id: id,
            name: name,
            rootCount: Int(clamping: rootCount),
            isInferred: inferredValue == 1
        )
    }

    private func storedSession(from row: SQLiteRow) throws -> StoredSession {
        let threadID = try row.requiredString("thread_id")
        return StoredSession(
            threadID: threadID,
            sourceKind: try row.requiredEnum("source_kind", as: UsageSourceKind.self),
            createdAtMilliseconds: try row.optionalInt64("created_at_ms"),
            updatedAtMilliseconds: try row.optionalInt64("updated_at_ms"),
            state: SessionStateSnapshot(
                threadID: threadID,
                activity: try row.requiredEnum("activity_state", as: SessionActivityState.self),
                archive: try row.requiredEnum("archive_state", as: SessionArchiveState.self),
                childEdgeStatus: try row.optionalString("child_edge_status"),
                activeTurnID: try row.optionalString("active_turn_id"),
                lastActivityAtMilliseconds: try row.optionalInt64("last_activity_at_ms"),
                lastActivityEventKey: try row.optionalString("last_event_key"),
                archiveObservedAtMilliseconds: try row.optionalInt64("archive_observed_at_ms")
            ),
            lastModel: try row.optionalString("last_model"),
            lastPlan: try row.optionalEnum("last_plan", as: PlanKind.self),
            sourceFileID: try row.optionalString("source_file_id"),
            provider: try row.requiredEnum("provider", as: UsageProvider.self)
        )
    }
}

import Foundation

extension UsageStore {
    func schemaVersions() throws -> [Int64] {
        try database.query(sql: "SELECT version FROM schema_migrations ORDER BY version")
            .map { try SQLiteRow(table: "schema_migrations", values: $0).requiredInt64("version") }
    }

    func schemaTables() throws -> [String] {
        try database.query(
            sql: "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name"
        ).map { try SQLiteRow(table: "sqlite_master", values: $0).requiredString("name") }
    }

    func schemaColumns(table: String) throws -> [String] {
        guard table.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) else { return [] }
        return try database.query(sql: "PRAGMA table_info(\(table))")
            .map { try SQLiteRow(table: "pragma_table_info", values: $0).requiredString("name") }
    }

    func migrate() throws {
        try database.inTransaction {
            try database.execute(sql: "CREATE TABLE IF NOT EXISTS schema_migrations(version INTEGER PRIMARY KEY)")
            let versions = try database.query(sql: "SELECT version FROM schema_migrations ORDER BY version")
                .map { try SQLiteRow(table: "schema_migrations", values: $0).requiredInt64("version") }

            guard versions.last ?? 0 <= 21 else {
                throw UsageStoreError.unsupportedSchemaVersion(versions.last ?? 0)
            }
            // A known v19 schema must not replay destructive legacy migrations
            // just because an earlier migration marker is absent.
            if versions.contains(where: { $0 >= 19 }) {
                try migrateFromVersionNineteen(versions)
                return
            }

            if !versions.contains(2) {
                if versions.contains(1) {
                    try dropVersionOneStorage()
                }
                for statement in Self.versionTwoStatements {
                    try database.execute(sql: statement)
                }
                try database.execute(sql: "INSERT OR IGNORE INTO schema_migrations(version) VALUES (1)")
                try database.execute(sql: "INSERT INTO schema_migrations(version) VALUES (2)")
            }
            if !versions.contains(3) {
                for statement in Self.versionThreeStatements {
                    try database.execute(sql: statement)
                }
                try database.execute(sql: "INSERT INTO schema_migrations(version) VALUES (3)")
            }

            if !versions.contains(4) {
                // v4 changes quota semantics: only the default Codex pool contributes
                // to the dashboard. v3 did not persist pool identity, so mixed legacy
                // snapshots cannot be repaired in place.
                try resetImportedDataInCurrentTransaction()
                try database.execute(sql: "INSERT INTO schema_migrations(version) VALUES (4)")
            }

            if !versions.contains(5) {
                for statement in Self.versionFiveStatements {
                    try database.execute(sql: statement)
                }
                // v5 adds project identity to usage events. Rebuild from untouched
                // rollouts so historical events receive the correct project as well.
                try resetImportedDataInCurrentTransaction()
                try database.execute(sql: "INSERT INTO schema_migrations(version) VALUES (5)")
            }

            if !versions.contains(6) {
                // v6 identifies cumulative usage snapshots by thread, counter segment,
                // and counters instead of their rewritten timestamp. Existing derived
                // rows must be rebuilt so copied parent history receives the new stable
                // fingerprints and collapses across rollout files.
                try resetImportedDataInCurrentTransaction()
                try database.execute(sql: "INSERT INTO schema_migrations(version) VALUES (6)")
            }

            if !versions.contains(7) {
                for statement in Self.versionSevenStatements {
                    try database.execute(sql: statement)
                }
                // v7 enriches path-based project identity with a Git repository fingerprint.
                // Rebuild from local rollouts so all available working directories are inspected.
                try resetImportedDataInCurrentTransaction()
                try database.execute(sql: "INSERT INTO schema_migrations(version) VALUES (7)")
            }

            if !versions.contains(8) {
                // v8 reads the repository URL embedded in session metadata. Rebuild so deleted
                // worktrees can recover their repository identity without filesystem access.
                try resetImportedDataInCurrentTransaction()
                try database.execute(sql: "INSERT INTO schema_migrations(version) VALUES (8)")
            }

            if !versions.contains(9) {
                try database.execute(sql: "INSERT INTO schema_migrations(version) VALUES (9)")
            }

            if !versions.contains(10) {
                for statement in Self.versionTenStatements {
                    try database.execute(sql: statement)
                }
                // v10 attributes each cumulative usage delta to its active turn. Rebuild
                // from untouched rollouts so the complete reply history is available.
                try resetImportedDataInCurrentTransaction()
                try database.execute(sql: "INSERT INTO schema_migrations(version) VALUES (10)")
            }
            if !versions.contains(11) {
                for statement in Self.versionElevenStatements {
                    try database.execute(sql: statement)
                }
                // v11 attributes every usage delta to the workspace root set active for its turn.
                // Rebuild from untouched rollouts so historical workspace detail is complete.
                try resetImportedDataInCurrentTransaction()
                try database.execute(sql: "INSERT INTO schema_migrations(version) VALUES (11)")
            }
            if !versions.contains(12) {
                for statement in Self.versionTwelveStatements {
                    try database.execute(sql: statement)
                }
                // v12 distinguishes explicit root sets from safe working-directory inference.
                // Rebuild so old turns without workspace_roots receive an honest inferred identity.
                try resetImportedDataInCurrentTransaction()
                try database.execute(sql: "INSERT INTO schema_migrations(version) VALUES (12)")
            }
            if !versions.contains(13) {
                for statement in Self.versionThirteenStatements {
                    try database.execute(sql: statement)
                }
                try database.execute(sql: "INSERT INTO schema_migrations(version) VALUES (13)")
            }
            if !versions.contains(14) {
                // v14 uses Codex project metadata for display names and Git repository
                // identity for roots. Rebuild so archived labels and linked worktrees
                // use the same semantics as current workspaces.
                try resetImportedDataInCurrentTransaction()
                try database.execute(sql: "INSERT INTO schema_migrations(version) VALUES (14)")
            }
            if !versions.contains(15) {
                for statement in Self.versionFifteenStatements {
                    try database.execute(sql: statement)
                }
                try database.execute(sql: "INSERT INTO schema_migrations(version) VALUES (15)")
            }
            if !versions.contains(16) {
                try database.execute(sql: "DROP TABLE IF EXISTS account_rate_limit_cache")
                try database.execute(sql: "INSERT INTO schema_migrations(version) VALUES (16)")
            }
            if !versions.contains(17) {
                for statement in Self.versionSeventeenStatements {
                    try database.execute(sql: statement)
                }
                try database.execute(sql: "INSERT INTO schema_migrations(version) VALUES (17)")
            }
            if !versions.contains(18) {
                for statement in Self.versionEighteenStatements {
                    try database.execute(sql: statement)
                }
                try database.execute(sql: "INSERT INTO schema_migrations(version) VALUES (18)")
            }
            for statement in Self.versionNineteenStatements {
                try database.execute(sql: statement)
            }
            try database.execute(sql: "INSERT INTO schema_migrations(version) VALUES (19)")
            try migrateFromVersionNineteen(versions)
        }
    }

    private func migrateFromVersionNineteen(_ versions: [Int64]) throws {
        if !versions.contains(20) {
            for statement in Self.versionTwentyStatements {
                try database.execute(sql: statement)
            }
            try database.execute(sql: "INSERT INTO schema_migrations(version) VALUES (20)")
        }
        if !versions.contains(21) {
            for statement in Self.versionTwentyOneStatements {
                try database.execute(sql: statement)
            }
            try database.execute(sql: "INSERT INTO schema_migrations(version) VALUES (21)")
        }
        try validateVersionTwoSchema()
        try validateVersionThreeSchema()
        try validateVersionFiveSchema()
        try validateVersionSevenSchema()
        try validateVersionTenSchema()
        try validateVersionElevenSchema()
        try validateVersionTwelveSchema()
        try validateVersionThirteenSchema()
        try validateVersionFifteenSchema()
        try validateVersionSeventeenSchema()
        try validateVersionEighteenSchema()
        try validateVersionNineteenSchema()
        try validateRevisions(table: "usage_day_revisions", prefix: "usage_day", columns: ["day_start_ms", "revision"])
        try validateRevisions(
            table: "usage_source_revisions", prefix: "usage_source", columns: ["provider", "source_file_id", "revision"]
        )
    }

    private func dropVersionOneStorage() throws {
        for table in [
            "source_status", "sessions", "session_state_events", "quota_snapshots",
            "activity_events", "hourly_usage", "usage_events", "thread_checkpoints", "source_files"
        ] {
            try database.execute(sql: "DROP TABLE IF EXISTS \(table)")
        }
    }

    private func resetImportedDataInCurrentTransaction() throws {
        for table in [
            "source_status", "sessions", "session_state_events", "quota_snapshots",
            "activity_events", "hourly_usage", "usage_events", "thread_checkpoints", "source_files"
        ] {
            try database.execute(sql: "DELETE FROM \(table)")
        }
    }

    private static let versionTwoStatements = [
        """
        CREATE TABLE source_files(
          file_id TEXT PRIMARY KEY, device_id INTEGER NOT NULL, inode INTEGER NOT NULL,
          path TEXT NOT NULL, file_size INTEGER NOT NULL DEFAULT 0,
          committed_offset INTEGER NOT NULL DEFAULT 0,
          generation INTEGER NOT NULL DEFAULT 0, thread_id TEXT, last_record_at_ms INTEGER,
          last_success_at_ms INTEGER, format_status TEXT NOT NULL DEFAULT 'supported', last_error TEXT,
          current_model TEXT, plan TEXT, plan_raw TEXT, plan_is_inferred INTEGER,
          input_tokens INTEGER, cached_input_tokens INTEGER, output_tokens INTEGER,
          reasoning_tokens INTEGER, counter_segment INTEGER NOT NULL DEFAULT 0,
          last_token_at_ms INTEGER
        )
        """,
        """
        CREATE TABLE thread_checkpoints(
          thread_id TEXT PRIMARY KEY, current_model TEXT,
          plan TEXT, plan_raw TEXT, plan_is_inferred INTEGER,
          input_tokens INTEGER, cached_input_tokens INTEGER, output_tokens INTEGER, reasoning_tokens INTEGER,
          counter_segment INTEGER NOT NULL DEFAULT 0, last_token_at_ms INTEGER
        )
        """,
        """
        CREATE TABLE usage_events(
          fingerprint TEXT PRIMARY KEY, observed_at_ms INTEGER NOT NULL, thread_id TEXT NOT NULL,
          source_kind TEXT NOT NULL, model TEXT NOT NULL, plan TEXT NOT NULL, plan_raw TEXT,
          plan_is_inferred INTEGER NOT NULL, uncached_input_tokens INTEGER NOT NULL,
          cached_input_tokens INTEGER NOT NULL, visible_output_tokens INTEGER NOT NULL,
          reasoning_tokens INTEGER NOT NULL, total_tokens INTEGER NOT NULL,
          source_file_id TEXT NOT NULL, source_offset INTEGER NOT NULL
        )
        """,
        "CREATE INDEX usage_events_time_idx ON usage_events(observed_at_ms)",
        "CREATE INDEX usage_events_thread_idx ON usage_events(thread_id)",
        """
        CREATE TABLE hourly_usage(
          hour_start_ms INTEGER NOT NULL, model TEXT NOT NULL, plan TEXT NOT NULL,
          uncached_input_tokens INTEGER NOT NULL, cached_input_tokens INTEGER NOT NULL,
          visible_output_tokens INTEGER NOT NULL, reasoning_tokens INTEGER NOT NULL,
          total_tokens INTEGER NOT NULL, PRIMARY KEY(hour_start_ms, model, plan)
        )
        """,
        """
        CREATE TABLE quota_snapshots(
          fingerprint TEXT PRIMARY KEY, observed_at_ms INTEGER NOT NULL, thread_id TEXT NOT NULL,
          kind TEXT NOT NULL, window_minutes INTEGER NOT NULL, remaining REAL NOT NULL,
          resets_at_ms INTEGER, plan TEXT NOT NULL, plan_raw TEXT, plan_is_inferred INTEGER NOT NULL,
          source_kind TEXT NOT NULL
        )
        """,
        "CREATE INDEX quota_latest_idx ON quota_snapshots(kind, observed_at_ms DESC)",
        """
        CREATE TABLE session_state_events(
          fingerprint TEXT PRIMARY KEY, thread_id TEXT NOT NULL, turn_id TEXT,
          observed_at_ms INTEGER NOT NULL, kind TEXT NOT NULL,
          source_file_id TEXT NOT NULL, source_offset INTEGER NOT NULL
        )
        """,
        """
        CREATE TABLE sessions(
          thread_id TEXT PRIMARY KEY, source_kind TEXT NOT NULL, created_at_ms INTEGER,
          updated_at_ms INTEGER, activity_state TEXT NOT NULL, archive_state TEXT NOT NULL,
          child_edge_status TEXT, active_turn_id TEXT, last_activity_at_ms INTEGER,
          last_event_key TEXT, archive_observed_at_ms INTEGER,
          last_model TEXT, last_plan TEXT, source_file_id TEXT
        )
        """,
        """
        CREATE TABLE source_status(
          source_kind TEXT PRIMARY KEY, state TEXT NOT NULL, detail TEXT,
          last_success_at_ms INTEGER, processed_file_count INTEGER NOT NULL DEFAULT 0
        )
        """
    ]

    private static let versionThreeStatements = [
        "ALTER TABLE source_files ADD COLUMN activity_committed_offset INTEGER NOT NULL DEFAULT 0",
        """
        CREATE TABLE activity_events(
          fingerprint TEXT PRIMARY KEY, observed_at_ms INTEGER NOT NULL,
          thread_id TEXT NOT NULL, turn_id TEXT, kind TEXT NOT NULL, name TEXT NOT NULL,
          source_kind TEXT NOT NULL, source_file_id TEXT NOT NULL, source_offset INTEGER NOT NULL
        )
        """,
        "CREATE INDEX activity_events_time_idx ON activity_events(observed_at_ms)",
        "CREATE INDEX activity_events_ranking_idx ON activity_events(kind, observed_at_ms, name)"
    ]

    private static let versionFiveStatements = [
        "ALTER TABLE source_files ADD COLUMN project_id TEXT",
        "ALTER TABLE source_files ADD COLUMN project_name TEXT",
        "ALTER TABLE usage_events ADD COLUMN project_id TEXT NOT NULL DEFAULT 'unknown'",
        "ALTER TABLE usage_events ADD COLUMN project_name TEXT NOT NULL DEFAULT '未识别项目'",
        "CREATE INDEX usage_events_project_time_idx ON usage_events(project_id, observed_at_ms)"
    ]

    private static let versionSevenStatements = [
        "ALTER TABLE source_files ADD COLUMN repository_id TEXT",
        "ALTER TABLE usage_events ADD COLUMN repository_id TEXT"
    ]

    private static let versionTenStatements = [
        "ALTER TABLE source_files ADD COLUMN current_turn_id TEXT",
        "ALTER TABLE thread_checkpoints ADD COLUMN current_turn_id TEXT",
        "ALTER TABLE usage_events ADD COLUMN turn_id TEXT",
        "CREATE INDEX usage_events_turn_idx ON usage_events(thread_id, turn_id, observed_at_ms)"
    ]

    private static let versionElevenStatements = [
        "ALTER TABLE source_files ADD COLUMN workspace_id TEXT",
        "ALTER TABLE source_files ADD COLUMN workspace_name TEXT",
        "ALTER TABLE source_files ADD COLUMN workspace_root_count INTEGER",
        "ALTER TABLE thread_checkpoints ADD COLUMN workspace_id TEXT",
        "ALTER TABLE thread_checkpoints ADD COLUMN workspace_name TEXT",
        "ALTER TABLE thread_checkpoints ADD COLUMN workspace_root_count INTEGER",
        "ALTER TABLE usage_events ADD COLUMN workspace_id TEXT NOT NULL DEFAULT 'unknown'",
        "ALTER TABLE usage_events ADD COLUMN workspace_name TEXT NOT NULL DEFAULT '未识别项目'",
        "ALTER TABLE usage_events ADD COLUMN workspace_root_count INTEGER NOT NULL DEFAULT 0",
        "CREATE INDEX usage_events_workspace_time_idx ON usage_events(workspace_id, observed_at_ms)"
    ]

    private static let versionTwelveStatements = [
        "ALTER TABLE source_files ADD COLUMN workspace_is_inferred INTEGER",
        "ALTER TABLE thread_checkpoints ADD COLUMN workspace_is_inferred INTEGER",
        "ALTER TABLE usage_events ADD COLUMN workspace_is_inferred INTEGER NOT NULL DEFAULT 0"
    ]

    private static let versionThirteenStatements = [
        """
        CREATE TABLE IF NOT EXISTS workspace_catalog(
          workspace_id TEXT PRIMARY KEY,
          workspace_name TEXT NOT NULL,
          root_count INTEGER NOT NULL
        )
        """
    ]

    private static let versionSeventeenStatements = [
        """
        CREATE TABLE IF NOT EXISTS workspace_configurations(
          configuration_id TEXT PRIMARY KEY,
          name TEXT NOT NULL,
          directories_json TEXT NOT NULL,
          updated_at_ms INTEGER NOT NULL
        )
        """,
        """
        CREATE TABLE IF NOT EXISTS workspace_configuration_bindings(
          workspace_id TEXT NOT NULL,
          configuration_id TEXT NOT NULL,
          PRIMARY KEY(workspace_id, configuration_id)
        )
        """
    ]

    private static let versionEighteenStatements: [String] = [
        "source_files", "thread_checkpoints", "usage_events", "activity_events",
        "session_state_events", "sessions", "quota_snapshots"
    ].map { "ALTER TABLE \($0) ADD COLUMN provider TEXT NOT NULL DEFAULT 'codex'" } + [
        "ALTER TABLE quota_snapshots ADD COLUMN source_file_id TEXT",
        "CREATE INDEX source_files_thread_provider_idx ON source_files(thread_id, provider)",
        "CREATE INDEX sessions_provider_file_idx ON sessions(provider, source_file_id)",
        "CREATE INDEX usage_events_provider_time_idx ON usage_events(provider, observed_at_ms)",
        "CREATE INDEX usage_events_provider_file_idx ON usage_events(provider, source_file_id)",
        "CREATE INDEX activity_events_provider_file_idx ON activity_events(provider, source_file_id)",
        "CREATE INDEX session_state_events_provider_file_idx ON session_state_events(provider, source_file_id)",
        "CREATE INDEX quota_snapshots_provider_file_idx ON quota_snapshots(provider, source_file_id)",
        "CREATE INDEX quota_snapshots_provider_time_idx ON quota_snapshots(provider, kind, observed_at_ms DESC)",
        "ALTER TABLE hourly_usage RENAME TO hourly_usage_v17",
        """
        CREATE TABLE hourly_usage(
          hour_start_ms INTEGER NOT NULL, provider TEXT NOT NULL, model TEXT NOT NULL, plan TEXT NOT NULL,
          uncached_input_tokens INTEGER NOT NULL, cached_input_tokens INTEGER NOT NULL,
          visible_output_tokens INTEGER NOT NULL, reasoning_tokens INTEGER NOT NULL,
          total_tokens INTEGER NOT NULL, PRIMARY KEY(hour_start_ms, provider, model, plan)
        )
        """,
        """
        INSERT INTO hourly_usage(hour_start_ms, provider, model, plan, uncached_input_tokens,
            cached_input_tokens, visible_output_tokens, reasoning_tokens, total_tokens)
        SELECT observed_at_ms - observed_at_ms % 3600000, provider, model, plan,
            SUM(uncached_input_tokens), SUM(cached_input_tokens), SUM(visible_output_tokens),
            SUM(reasoning_tokens), SUM(total_tokens)
        FROM usage_events GROUP BY observed_at_ms - observed_at_ms % 3600000, provider, model, plan
        """,
        "DROP TABLE hourly_usage_v17",
        "ALTER TABLE source_status RENAME TO source_status_v17",
        """
        CREATE TABLE source_status(
          provider TEXT NOT NULL, source_kind TEXT NOT NULL, state TEXT NOT NULL, detail TEXT,
          last_success_at_ms INTEGER, processed_file_count INTEGER NOT NULL DEFAULT 0,
          PRIMARY KEY(provider, source_kind)
        )
        """,
        """
        INSERT INTO source_status(provider, source_kind, state, detail, last_success_at_ms, processed_file_count)
        SELECT 'codex', source_kind, state, detail, last_success_at_ms, processed_file_count FROM source_status_v17
        """,
        "DROP TABLE source_status_v17"
    ]

    private static let versionNineteenStatements = [
        "ALTER TABLE source_files ADD COLUMN source_modified_at_ms INTEGER",
        "ALTER TABLE source_files ADD COLUMN validation_line_offset INTEGER",
        "ALTER TABLE source_files ADD COLUMN validation_fingerprint TEXT"
    ]

    // Revisions are only compared within one reader's lifetime. Pre-migration
    // days start at zero, so the upgrade never has to scan existing events.
    private static let versionTwentyStatements: [String] = {
        func bump(_ row: String) -> String {
            """
            INSERT INTO usage_day_revisions(day_start_ms, revision)
            VALUES (CASE WHEN \(row).observed_at_ms < 0 THEN -9223372036854775808
                         ELSE \(row).observed_at_ms / 86400000 * 86400000 END, 1)
            ON CONFLICT(day_start_ms) DO UPDATE SET revision = revision + 1;
            """
        }
        return [
            "CREATE TABLE usage_day_revisions(day_start_ms INTEGER PRIMARY KEY, revision INTEGER NOT NULL)",
            "CREATE TRIGGER usage_day_insert AFTER INSERT ON usage_events BEGIN \(bump("NEW")) END",
            "CREATE TRIGGER usage_day_delete AFTER DELETE ON usage_events BEGIN \(bump("OLD")) END",
            "CREATE TRIGGER usage_day_update AFTER UPDATE ON usage_events BEGIN \(bump("OLD")) \(bump("NEW")) END"
        ]
    }()

    // Consumers compare snapshots only for the lifetime of this process.
    // Keep tombstones on delete so a replay of the same file cannot reuse
    // an earlier revision. No existing event needs to be read on upgrade.
    private static let versionTwentyOneStatements: [String] = {
        func bump(_ row: String) -> String {
            """
            INSERT INTO usage_source_revisions(provider, source_file_id, revision)
            VALUES (\(row).provider, \(row).source_file_id, 1)
            ON CONFLICT(provider, source_file_id) DO UPDATE SET revision = revision + 1;
            """
        }
        return [
            """
            CREATE TABLE usage_source_revisions(
                provider TEXT NOT NULL, source_file_id TEXT NOT NULL, revision INTEGER NOT NULL,
                PRIMARY KEY(provider, source_file_id)
            ) WITHOUT ROWID
            """,
            "CREATE TRIGGER usage_source_insert AFTER INSERT ON usage_events BEGIN \(bump("NEW")) END",
            "CREATE TRIGGER usage_source_delete AFTER DELETE ON usage_events BEGIN \(bump("OLD")) END",
            "CREATE TRIGGER usage_source_update AFTER UPDATE ON usage_events BEGIN \(bump("OLD")) \(bump("NEW")) END"
        ]
    }()

    private static let versionFifteenStatements = [
        """
        CREATE TABLE IF NOT EXISTS workspace_aliases(
          source_workspace_id TEXT PRIMARY KEY,
          target_workspace_id TEXT NOT NULL,
          CHECK(source_workspace_id <> target_workspace_id)
        )
        """
    ]

    private func validateVersionTwoSchema() throws {
        let requiredColumns: [(table: String, columns: [String])] = [
            (
                "source_files",
                [
                    "thread_id", "current_model", "plan", "plan_raw", "plan_is_inferred",
                    "input_tokens", "cached_input_tokens", "output_tokens", "reasoning_tokens",
                    "counter_segment", "last_token_at_ms"
                ]
            ),
            ("thread_checkpoints", ["plan", "plan_raw", "plan_is_inferred"]),
            ("sessions", ["archive_observed_at_ms"])
        ]
        for requirement in requiredColumns {
            let rows = try database.query(sql: "PRAGMA table_info(\(requirement.table))")
            let existing = try Set(rows.map {
                try SQLiteRow(table: "pragma_table_info", values: $0).requiredString("name")
            })
            let missing = requirement.columns.filter { !existing.contains($0) }
            if !missing.isEmpty {
                throw UsageStoreError.rebuildRequired(
                    table: requirement.table,
                    missingColumns: missing
                )
            }
        }
    }

    private func validateVersionThreeSchema() throws {
        let requiredColumns: [(table: String, columns: [String])] = [
            ("source_files", ["activity_committed_offset"]),
            (
                "activity_events",
                [
                    "fingerprint", "observed_at_ms", "thread_id", "turn_id", "kind", "name",
                    "source_kind", "source_file_id", "source_offset"
                ]
            )
        ]
        for requirement in requiredColumns {
            let rows = try database.query(sql: "PRAGMA table_info(\(requirement.table))")
            let existing = try Set(rows.map {
                try SQLiteRow(table: "pragma_table_info", values: $0).requiredString("name")
            })
            let missing = requirement.columns.filter { !existing.contains($0) }
            if !missing.isEmpty {
                throw UsageStoreError.rebuildRequired(
                    table: requirement.table,
                    missingColumns: missing
                )
            }
        }
    }

    private func validateVersionFiveSchema() throws {
        let requiredColumns: [(table: String, columns: [String])] = [
            ("source_files", ["project_id", "project_name"]),
            ("usage_events", ["project_id", "project_name"])
        ]
        for requirement in requiredColumns {
            let rows = try database.query(sql: "PRAGMA table_info(\(requirement.table))")
            let existing = try Set(rows.map {
                try SQLiteRow(table: "pragma_table_info", values: $0).requiredString("name")
            })
            let missing = requirement.columns.filter { !existing.contains($0) }
            if !missing.isEmpty {
                throw UsageStoreError.rebuildRequired(
                    table: requirement.table,
                    missingColumns: missing
                )
            }
        }
    }

    private func validateVersionSevenSchema() throws {
        let requiredColumns: [(table: String, columns: [String])] = [
            ("source_files", ["repository_id"]),
            ("usage_events", ["repository_id"])
        ]
        for requirement in requiredColumns {
            let rows = try database.query(sql: "PRAGMA table_info(\(requirement.table))")
            let existing = try Set(rows.map {
                try SQLiteRow(table: "pragma_table_info", values: $0).requiredString("name")
            })
            let missing = requirement.columns.filter { !existing.contains($0) }
            if !missing.isEmpty {
                throw UsageStoreError.rebuildRequired(
                    table: requirement.table,
                    missingColumns: missing
                )
            }
        }
    }

    private func validateVersionTenSchema() throws {
        let requiredColumns: [(table: String, columns: [String])] = [
            ("source_files", ["current_turn_id"]),
            ("thread_checkpoints", ["current_turn_id"]),
            ("usage_events", ["turn_id"])
        ]
        for requirement in requiredColumns {
            let rows = try database.query(sql: "PRAGMA table_info(\(requirement.table))")
            let existing = try Set(rows.map {
                try SQLiteRow(table: "pragma_table_info", values: $0).requiredString("name")
            })
            let missing = requirement.columns.filter { !existing.contains($0) }
            if !missing.isEmpty {
                throw UsageStoreError.rebuildRequired(
                    table: requirement.table,
                    missingColumns: missing
                )
            }
        }
    }

    private func validateVersionElevenSchema() throws {
        let requiredColumns: [(table: String, columns: [String])] = [
            ("source_files", ["workspace_id", "workspace_name", "workspace_root_count"]),
            ("thread_checkpoints", ["workspace_id", "workspace_name", "workspace_root_count"]),
            ("usage_events", ["workspace_id", "workspace_name", "workspace_root_count"])
        ]
        for requirement in requiredColumns {
            let rows = try database.query(sql: "PRAGMA table_info(\(requirement.table))")
            let existing = try Set(rows.map {
                try SQLiteRow(table: "pragma_table_info", values: $0).requiredString("name")
            })
            let missing = requirement.columns.filter { !existing.contains($0) }
            if !missing.isEmpty {
                throw UsageStoreError.rebuildRequired(
                    table: requirement.table,
                    missingColumns: missing
                )
            }
        }
    }

    private func validateVersionTwelveSchema() throws {
        let requiredColumns: [(table: String, columns: [String])] = [
            ("source_files", ["workspace_is_inferred"]),
            ("thread_checkpoints", ["workspace_is_inferred"]),
            ("usage_events", ["workspace_is_inferred"])
        ]
        for requirement in requiredColumns {
            let rows = try database.query(sql: "PRAGMA table_info(\(requirement.table))")
            let existing = try Set(rows.map {
                try SQLiteRow(table: "pragma_table_info", values: $0).requiredString("name")
            })
            let missing = requirement.columns.filter { !existing.contains($0) }
            if !missing.isEmpty {
                throw UsageStoreError.rebuildRequired(
                    table: requirement.table,
                    missingColumns: missing
                )
            }
        }
    }

    private func validateVersionThirteenSchema() throws {
        let rows = try database.query(sql: "PRAGMA table_info(workspace_catalog)")
        let existing = try Set(rows.map {
            try SQLiteRow(table: "pragma_table_info", values: $0).requiredString("name")
        })
        let required = Set(["workspace_id", "workspace_name", "root_count"])
        let missing = required.subtracting(existing).sorted()
        if !missing.isEmpty {
            throw UsageStoreError.rebuildRequired(
                table: "workspace_catalog",
                missingColumns: missing
            )
        }
    }

    private func validateVersionSeventeenSchema() throws {
        for (table, columns) in [
            ("workspace_configurations", ["configuration_id", "name", "directories_json", "updated_at_ms"]),
            ("workspace_configuration_bindings", ["workspace_id", "configuration_id"])
        ] {
            let existing = Set(try schemaColumns(table: table))
            let missing = Set(columns).subtracting(existing).sorted()
            if !missing.isEmpty {
                throw UsageStoreError.rebuildRequired(table: table, missingColumns: missing)
            }
        }
    }

    private func validateVersionEighteenSchema() throws {
        for table in ["source_files", "thread_checkpoints", "usage_events", "activity_events",
                      "session_state_events", "sessions", "quota_snapshots", "hourly_usage", "source_status"] {
            let required = table == "quota_snapshots" ? ["provider", "source_file_id"] : ["provider"]
            let missing = Set(required).subtracting(try schemaColumns(table: table)).sorted()
            if !missing.isEmpty {
                throw UsageStoreError.rebuildRequired(table: table, missingColumns: missing)
            }
        }
        for (table, expected) in [
            ("hourly_usage", ["hour_start_ms", "provider", "model", "plan"]),
            ("source_status", ["provider", "source_kind"])
        ] {
            let columns = try database.query(sql: "PRAGMA table_info(\(table))")
            let primaryKey = try columns.compactMap { values -> (Int64, String)? in
                let row = SQLiteRow(table: "pragma_table_info", values: values)
                let position = try row.requiredInt64("pk")
                return position > 0 ? (position, try row.requiredString("name")) : nil
            }.sorted { $0.0 < $1.0 }.map(\.1)
            if primaryKey != expected {
                throw UsageStoreError.rebuildRequired(table: table, missingColumns: ["primary key: \(expected.joined(separator: ", "))"])
            }
        }
    }

    private func validateVersionNineteenSchema() throws {
        let required = Set(["source_modified_at_ms", "validation_line_offset", "validation_fingerprint"])
        let missing = required.subtracting(try schemaColumns(table: "source_files")).sorted()
        if !missing.isEmpty { throw UsageStoreError.rebuildRequired(table: "source_files", missingColumns: missing) }
    }

    private func validateRevisions(table: String, prefix: String, columns: Set<String>) throws {
        let missing = columns.subtracting(try schemaColumns(table: table))
        if !missing.isEmpty {
            throw UsageStoreError.rebuildRequired(table: table, missingColumns: missing.sorted())
        }
        let triggers = try database.query(
            sql: "SELECT name FROM sqlite_master WHERE type = 'trigger' AND tbl_name = 'usage_events'"
        ).compactMap { $0["name"]?.string }
        let required = Set(["insert", "delete", "update"].map { "\(prefix)_\($0)" })
        if !required.isSubset(of: triggers) {
            throw UsageStoreError.rebuildRequired(table: table, missingColumns: required.subtracting(triggers).sorted())
        }
    }

    private func validateVersionFifteenSchema() throws {
        let rows = try database.query(sql: "PRAGMA table_info(workspace_aliases)")
        let existing = try Set(rows.map {
            try SQLiteRow(table: "pragma_table_info", values: $0).requiredString("name")
        })
        let required = Set(["source_workspace_id", "target_workspace_id"])
        let missing = required.subtracting(existing).sorted()
        if !missing.isEmpty {
            throw UsageStoreError.rebuildRequired(
                table: "workspace_aliases",
                missingColumns: missing
            )
        }
    }
}

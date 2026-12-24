import Foundation

extension UsageReader {
    func workspaceCatalog() throws -> [String: WorkspaceIdentity] {
        let rows = try database.query(
            sql: """
                SELECT workspace_id, workspace_name, root_count
                FROM workspace_catalog ORDER BY workspace_id
                """
        )
        return try Dictionary(uniqueKeysWithValues: rows.map { values in
            let row = SQLiteRow(table: "workspace_catalog", values: values)
            let identity = WorkspaceIdentity(
                id: try row.requiredString("workspace_id"),
                name: try row.requiredString("workspace_name"),
                rootCount: Int(clamping: try row.requiredInt64("root_count")),
                isInferred: false
            )
            return (identity.id, identity)
        })
    }

    func workspaceConfigurations() throws -> [String: StoredWorkspaceConfiguration] {
        let rows = try database.query(sql: """
            SELECT configuration_id, name, directories_json, updated_at_ms FROM workspace_configurations
            """)
        return try Dictionary(uniqueKeysWithValues: rows.map { values in
            let row = SQLiteRow(table: "workspace_configurations", values: values)
            let configuration = StoredWorkspaceConfiguration(
                id: try row.requiredString("configuration_id"),
                name: try row.requiredString("name"),
                directories: try JSONDecoder().decode(
                    [WorkspaceDirectory].self,
                    from: Data(try row.requiredString("directories_json").utf8)
                ),
                updatedAtMilliseconds: try row.requiredInt64("updated_at_ms")
            )
            return (configuration.id, configuration)
        })
    }

    func workspaceAliases() throws -> [String: String] {
        let rows = try database.query(
            sql: """
                SELECT source_workspace_id, target_workspace_id
                FROM workspace_aliases ORDER BY source_workspace_id
                """
        )
        return try Dictionary(uniqueKeysWithValues: rows.map { values in
            let row = SQLiteRow(table: "workspace_aliases", values: values)
            return (
                try row.requiredString("source_workspace_id"),
                try row.requiredString("target_workspace_id")
            )
        })
    }

    func workspaceConfigurationBindings() throws -> [String: String] {
        // Rollouts do not include the Codex project ID. Ambiguous root sets stay independent.
        let rows = try database.query(sql: """
            SELECT workspace_id, MIN(configuration_id) AS configuration_id
            FROM workspace_configuration_bindings
            GROUP BY workspace_id HAVING COUNT(*) = 1
            """)
        return try Dictionary(uniqueKeysWithValues: rows.map { values in
            let row = SQLiteRow(table: "workspace_configuration_bindings", values: values)
            return (
                try row.requiredString("workspace_id"),
                try row.requiredString("configuration_id")
            )
        })
    }
}

extension UsageStore {
    func upsertWorkspaceCatalog(_ workspaces: [WorkspaceIdentity]) throws {
        try database.inTransaction {
            for workspace in workspaces where workspace != .unknown && !workspace.isInferred {
                try database.execute(
                    sql: """
                        INSERT INTO workspace_catalog(workspace_id, workspace_name, root_count)
                        VALUES (?, ?, ?)
                        ON CONFLICT(workspace_id) DO UPDATE SET
                          workspace_name = excluded.workspace_name,
                          root_count = excluded.root_count
                        """,
                    bindings: [
                        .text(workspace.id), .text(workspace.name),
                        .integer(Int64(workspace.rootCount))
                    ]
                )
            }
        }
    }

    func upsertWorkspaceConfiguration(
        _ configuration: StoredWorkspaceConfiguration,
        matchingWorkspaceIDs: Set<String>,
        isCurrent: Bool
    ) throws {
        let directoriesJSON = String(decoding: try JSONEncoder().encode(configuration.directories), as: UTF8.self)
        try database.inTransaction {
            try database.execute(
                sql: """
                    INSERT INTO workspace_configurations(configuration_id, name, directories_json, updated_at_ms)
                    VALUES (?, ?, ?, ?)
                    ON CONFLICT(configuration_id) DO UPDATE SET
                      name = excluded.name,
                      directories_json = excluded.directories_json,
                      updated_at_ms = excluded.updated_at_ms
                    WHERE ? = 1 OR excluded.updated_at_ms >= workspace_configurations.updated_at_ms
                    """,
                bindings: [
                    .text(configuration.id), .text(configuration.name), .text(directoriesJSON),
                    .integer(configuration.updatedAtMilliseconds), .integer(isCurrent ? 1 : 0)
                ]
            )
            for workspaceID in matchingWorkspaceIDs.sorted() {
                try database.execute(
                    sql: """
                        INSERT OR IGNORE INTO workspace_configuration_bindings(workspace_id, configuration_id)
                        VALUES (?, ?)
                        """,
                    bindings: [.text(workspaceID), .text(configuration.id)]
                )
            }
        }
    }

    func boundWorkspaceIDs() throws -> Set<String> {
        let rows = try database.query(sql: "SELECT DISTINCT workspace_id FROM workspace_configuration_bindings")
        return try Set(rows.map {
            try SQLiteRow(table: "workspace_configuration_bindings", values: $0).requiredString("workspace_id")
        })
    }

    /// Use the (provider, source_file_id) index and stay below SQLite's parameter limit.
    func unboundCodexWorkspaceUsage(fileIDs: Set<String>) throws -> [StoredWorkspaceBindingUsage] {
        let ids = Array(fileIDs)
        var pending: [StoredWorkspaceBindingUsage] = []
        for start in stride(from: 0, to: ids.count, by: 400) {
            let chunk = ids[start..<min(start + 400, ids.count)]
            let parameters = Array(repeating: "?", count: chunk.count).joined(separator: ",")
            let rows = try database.query(sql: """
                SELECT DISTINCT workspace_id, thread_id, turn_id, source_file_id, source_offset
                FROM usage_events AS usage
                WHERE provider = 'codex' AND source_file_id IN (\(parameters))
                  AND workspace_id <> 'unknown' AND workspace_is_inferred = 0 AND turn_id IS NOT NULL
                  AND NOT EXISTS (
                    SELECT 1 FROM workspace_configuration_bindings AS binding
                    WHERE binding.workspace_id = usage.workspace_id
                  )
                """, bindings: chunk.map(SQLiteValue.text))
            for values in rows {
                let row = SQLiteRow(table: "usage_events", values: values)
                pending.append(StoredWorkspaceBindingUsage(
                    workspaceID: try row.requiredString("workspace_id"),
                    threadID: try row.requiredString("thread_id"),
                    turnID: try row.requiredString("turn_id"),
                    sourceFileID: try row.requiredString("source_file_id"),
                    sourceOffset: try row.requiredInt64("source_offset")
                ))
            }
        }
        return pending
    }

    func addWorkspaceConfigurationBindings(_ workspaceIDs: Set<String>, configurationID: String) throws {
        try database.inTransaction {
            for workspaceID in workspaceIDs.sorted() {
                try database.execute(
                    sql: """
                        INSERT OR IGNORE INTO workspace_configuration_bindings(workspace_id, configuration_id)
                        VALUES (?, ?)
                        """,
                    bindings: [.text(workspaceID), .text(configurationID)]
                )
            }
        }
    }

    func setWorkspaceAlias(sourceWorkspaceID: String, targetWorkspaceID: String) throws {
        guard !sourceWorkspaceID.isEmpty,
              !targetWorkspaceID.isEmpty,
              sourceWorkspaceID != WorkspaceIdentity.unknown.id,
              targetWorkspaceID != WorkspaceIdentity.unknown.id,
              sourceWorkspaceID != targetWorkspaceID else {
            throw UsageStoreError.invalidWorkspaceAlias
        }
        try database.execute(
            sql: """
                INSERT INTO workspace_aliases(source_workspace_id, target_workspace_id)
                VALUES (?, ?)
                ON CONFLICT(source_workspace_id) DO UPDATE SET
                  target_workspace_id = excluded.target_workspace_id
                """,
            bindings: [.text(sourceWorkspaceID), .text(targetWorkspaceID)]
        )
    }
}

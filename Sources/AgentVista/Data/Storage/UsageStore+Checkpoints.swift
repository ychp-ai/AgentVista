import Foundation

extension UsageReader {
    func fileCheckpoint(fileID: String) throws -> FileCheckpoint? {
        try fileCheckpoints(fileIDs: [fileID])[fileID]
    }

    /// One discovery pass shares the same checkpoints for truncation checks,
    /// archive metadata and import. Replays discard this snapshot on reset.
    func fileCheckpoints(fileIDs: [String]) throws -> [String: FileCheckpoint] {
        var result: [String: FileCheckpoint] = [:]
        for start in stride(from: 0, to: fileIDs.count, by: 400) {
            let chunk = fileIDs[start..<min(start + 400, fileIDs.count)]
            let parameters = Array(repeating: "?", count: chunk.count).joined(separator: ",")
            let rows = try database.query(
                sql: "SELECT * FROM source_files WHERE file_id IN (\(parameters))",
                bindings: chunk.map(SQLiteValue.text)
            )
            for values in rows {
                let file = try fileCheckpoint(from: SQLiteRow(table: "source_files", values: values))
                result[file.fileID] = file
            }
        }
        return result
    }

    private func fileCheckpoint(from row: SQLiteRow) throws -> FileCheckpoint {
        let counters: TokenCounters?
        if let input = try row.optionalInt64("input_tokens"),
           let cached = try row.optionalInt64("cached_input_tokens"),
           let output = try row.optionalInt64("output_tokens"),
           let reasoning = try row.optionalInt64("reasoning_tokens") {
            counters = TokenCounters(
                input: input,
                cachedInput: cached,
                output: output,
                reasoning: reasoning
            )
        } else {
            counters = nil
        }
        return FileCheckpoint(
            fileID: try row.requiredString("file_id"),
            deviceID: try row.requiredInt64("device_id"),
            inode: try row.requiredInt64("inode"),
            path: try row.requiredString("path"),
            fileSize: try row.requiredInt64("file_size"),
            committedOffset: try row.requiredInt64("committed_offset"),
            generation: try row.requiredInt64("generation"),
            threadID: try row.optionalString("thread_id"),
            lastRecordAtMilliseconds: try row.optionalInt64("last_record_at_ms"),
            lastSuccessAtMilliseconds: try row.optionalInt64("last_success_at_ms"),
            formatStatus: try row.requiredString("format_status"),
            lastError: try row.optionalString("last_error"),
            currentModel: try row.optionalString("current_model"),
            currentTurnID: try row.optionalString("current_turn_id"),
            currentPlan: try planResolution(from: row),
            counters: counters,
            counterSegment: try row.requiredInt64("counter_segment"),
            lastTokenAtMilliseconds: try row.optionalInt64("last_token_at_ms"),
            activityCommittedOffset: try row.requiredInt64("activity_committed_offset"),
            project: try projectIdentity(from: row),
            workspace: try workspaceIdentity(from: row),
            sourceModifiedAtMilliseconds: try row.optionalInt64("source_modified_at_ms"),
            validationLineOffset: try row.optionalInt64("validation_line_offset"),
            validationFingerprint: try row.optionalString("validation_fingerprint")
        )
    }

    func threadCheckpoint(threadID: String) throws -> ThreadCheckpoint? {
        let rows = try database.query(
            sql: "SELECT * FROM thread_checkpoints WHERE thread_id = ?",
            bindings: [.text(threadID)]
        )
        guard let values = rows.first else { return nil }
        let row = SQLiteRow(table: "thread_checkpoints", values: values)
        let counters: TokenCounters?
        if let input = try row.optionalInt64("input_tokens"),
           let cached = try row.optionalInt64("cached_input_tokens"),
           let output = try row.optionalInt64("output_tokens"),
           let reasoning = try row.optionalInt64("reasoning_tokens") {
            counters = TokenCounters(input: input, cachedInput: cached, output: output, reasoning: reasoning)
        } else {
            counters = nil
        }
        return ThreadCheckpoint(
            threadID: try row.requiredString("thread_id"),
            currentModel: try row.optionalString("current_model"),
            currentTurnID: try row.optionalString("current_turn_id"),
            currentPlan: try planResolution(from: row),
            counters: counters,
            counterSegment: try row.requiredInt64("counter_segment"),
            lastTokenAtMilliseconds: try row.optionalInt64("last_token_at_ms"),
            currentWorkspace: try workspaceIdentity(from: row)
        )
    }
}

extension UsageStore {
    func upsertThreadCheckpoint(_ checkpoint: ThreadCheckpoint, provider: UsageProvider) throws {
        try database.execute(
            sql: """
            INSERT INTO thread_checkpoints(
              thread_id, current_model, current_turn_id, plan, plan_raw, plan_is_inferred,
              input_tokens, cached_input_tokens, output_tokens,
              reasoning_tokens, counter_segment, last_token_at_ms,
              workspace_id, workspace_name, workspace_root_count, workspace_is_inferred, provider
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(thread_id) DO UPDATE SET
              current_model = excluded.current_model, current_turn_id = excluded.current_turn_id,
              plan = excluded.plan,
              plan_raw = excluded.plan_raw, plan_is_inferred = excluded.plan_is_inferred,
              input_tokens = excluded.input_tokens,
              cached_input_tokens = excluded.cached_input_tokens, output_tokens = excluded.output_tokens,
              reasoning_tokens = excluded.reasoning_tokens, counter_segment = excluded.counter_segment,
              last_token_at_ms = excluded.last_token_at_ms,
              workspace_id = excluded.workspace_id, workspace_name = excluded.workspace_name,
              workspace_root_count = excluded.workspace_root_count,
              workspace_is_inferred = excluded.workspace_is_inferred
            """,
            bindings: [
                .text(checkpoint.threadID), checkpoint.currentModel.sqliteValue,
                checkpoint.currentTurnID.sqliteValue,
                (checkpoint.currentPlan?.kind.rawValue).sqliteValue,
                checkpoint.currentPlan.flatMap(\.rawValue).sqliteValue,
                checkpoint.currentPlan.map { $0.isInferred ? Int64(1) : Int64(0) }.sqliteValue,
                (checkpoint.counters?.input).sqliteValue, (checkpoint.counters?.cachedInput).sqliteValue,
                (checkpoint.counters?.output).sqliteValue, (checkpoint.counters?.reasoning).sqliteValue,
                .integer(checkpoint.counterSegment), checkpoint.lastTokenAtMilliseconds.sqliteValue,
                checkpoint.currentWorkspace.map(\.id).sqliteValue,
                checkpoint.currentWorkspace.map(\.name).sqliteValue,
                checkpoint.currentWorkspace.map { Int64($0.rootCount) }.sqliteValue,
                checkpoint.currentWorkspace.map { $0.isInferred ? Int64(1) : Int64(0) }.sqliteValue,
                .text(provider.rawValue)
            ]
        )
    }

    func upsertFileCheckpoint(_ checkpoint: FileCheckpoint, provider: UsageProvider) throws {
        // Compressed files keep their physical size but checkpoints count decoded bytes.
        let compressed = checkpoint.path.hasSuffix(".jsonl.zst")
        guard checkpoint.fileSize >= 0,
              checkpoint.committedOffset >= 0,
              checkpoint.activityCommittedOffset >= 0,
              compressed || (checkpoint.committedOffset <= checkpoint.fileSize
                  && checkpoint.activityCommittedOffset <= checkpoint.fileSize) else {
            throw UsageStoreError.invalidFileCheckpoint(
                fileSize: checkpoint.fileSize,
                committedOffset: checkpoint.committedOffset
            )
        }
        try database.execute(
            sql: """
            INSERT INTO source_files(
              file_id, device_id, inode, path, file_size, committed_offset, generation,
              thread_id, last_record_at_ms, last_success_at_ms, format_status, last_error,
              current_model, current_turn_id, plan, plan_raw, plan_is_inferred,
              input_tokens, cached_input_tokens, output_tokens, reasoning_tokens,
              counter_segment, last_token_at_ms, activity_committed_offset,
              project_id, project_name, repository_id,
              workspace_id, workspace_name, workspace_root_count, workspace_is_inferred, provider,
              source_modified_at_ms, validation_line_offset, validation_fingerprint
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(file_id) DO UPDATE SET
              device_id = excluded.device_id, inode = excluded.inode, path = excluded.path,
              file_size = excluded.file_size, committed_offset = excluded.committed_offset,
              generation = excluded.generation, thread_id = excluded.thread_id,
              last_record_at_ms = excluded.last_record_at_ms,
              last_success_at_ms = excluded.last_success_at_ms, format_status = excluded.format_status,
              last_error = excluded.last_error, current_model = excluded.current_model,
              current_turn_id = excluded.current_turn_id,
              plan = excluded.plan, plan_raw = excluded.plan_raw,
              plan_is_inferred = excluded.plan_is_inferred,
              input_tokens = excluded.input_tokens,
              cached_input_tokens = excluded.cached_input_tokens,
              output_tokens = excluded.output_tokens,
              reasoning_tokens = excluded.reasoning_tokens,
              counter_segment = excluded.counter_segment,
              last_token_at_ms = excluded.last_token_at_ms,
              activity_committed_offset = excluded.activity_committed_offset,
              project_id = excluded.project_id,
              project_name = excluded.project_name,
              repository_id = excluded.repository_id,
              workspace_id = excluded.workspace_id,
              workspace_name = excluded.workspace_name,
              workspace_root_count = excluded.workspace_root_count,
              workspace_is_inferred = excluded.workspace_is_inferred,
              source_modified_at_ms = excluded.source_modified_at_ms,
              validation_line_offset = excluded.validation_line_offset,
              validation_fingerprint = excluded.validation_fingerprint
            """,
            bindings: [
                .text(checkpoint.fileID), .integer(checkpoint.deviceID), .integer(checkpoint.inode),
                .text(checkpoint.path), .integer(checkpoint.fileSize), .integer(checkpoint.committedOffset),
                .integer(checkpoint.generation), checkpoint.threadID.sqliteValue,
                checkpoint.lastRecordAtMilliseconds.sqliteValue,
                checkpoint.lastSuccessAtMilliseconds.sqliteValue, .text(checkpoint.formatStatus),
                checkpoint.lastError.sqliteValue, checkpoint.currentModel.sqliteValue,
                checkpoint.currentTurnID.sqliteValue,
                (checkpoint.currentPlan?.kind.rawValue).sqliteValue,
                checkpoint.currentPlan.flatMap(\.rawValue).sqliteValue,
                checkpoint.currentPlan.map { $0.isInferred ? Int64(1) : Int64(0) }.sqliteValue,
                (checkpoint.counters?.input).sqliteValue,
                (checkpoint.counters?.cachedInput).sqliteValue,
                (checkpoint.counters?.output).sqliteValue,
                (checkpoint.counters?.reasoning).sqliteValue,
                .integer(checkpoint.counterSegment),
                checkpoint.lastTokenAtMilliseconds.sqliteValue,
                .integer(checkpoint.activityCommittedOffset),
                checkpoint.project.map(\.id).sqliteValue,
                checkpoint.project.map(\.name).sqliteValue,
                checkpoint.project.flatMap(\.repositoryID).sqliteValue,
                checkpoint.workspace.map(\.id).sqliteValue,
                checkpoint.workspace.map(\.name).sqliteValue,
                checkpoint.workspace.map { Int64($0.rootCount) }.sqliteValue,
                checkpoint.workspace.map { $0.isInferred ? Int64(1) : Int64(0) }.sqliteValue,
                .text(provider.rawValue), checkpoint.sourceModifiedAtMilliseconds.sqliteValue,
                checkpoint.validationLineOffset.sqliteValue, checkpoint.validationFingerprint.sqliteValue
            ]
        )
    }
}

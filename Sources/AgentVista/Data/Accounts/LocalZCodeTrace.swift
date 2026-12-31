import Foundation

/// Joins usage to the exact assistant message, then joins tools by call ID.
/// SQLite extracts only the whitelisted metadata columns until a node is inspected.
struct LocalZCodeTrace {
    let database: SQLiteDatabase
    private let hasParts: Bool
    private let hasTools: Bool
    private let hasTurns: Bool

    init(database: SQLiteDatabase) throws {
        self.database = database
        func has(_ table: String, _ columns: Set<String>) throws -> Bool {
            let names = try database.query(sql: "PRAGMA table_info(\(table))").compactMap { $0["name"]?.string }
            return columns.isSubset(of: names)
        }
        hasParts = try has("part", ["id", "message_id", "session_id", "sequence", "data"])
        hasTools = try has("tool_usage", ["session_id", "turn_id", "tool_call_id", "status", "started_at", "completed_at", "exit_code"])
        hasTurns = try has("turn_usage", ["session_id", "turn_id", "status", "started_at", "completed_at", "time_to_first_token_ms"])
    }

    func populate(_ call: inout LocalModelCall, row: [String: SQLiteValue], session: String,
                  lookup: LocalTraceLookup?) throws {
        call.firstToken = row["time_to_first_token_ms"]?.int64.flatMap { (0...86_400_000).contains($0) ? $0 : nil }
        if hasTurns, let turn = row["turn_id"]?.string {
            let fact = try database.query(sql: """
                SELECT status, started_at, completed_at, time_to_first_token_ms FROM turn_usage
                WHERE session_id = ? AND turn_id = ? LIMIT 1
                """, bindings: [.text(session), .text(turn)]).first
            call.turnStatus = LocalCallPart.status(fact?["status"]?.string)
            if let start = fact?["started_at"]?.int64, start > 0, start <= call.completed {
                call.turnStart = start
            }
            if let end = fact?["completed_at"]?.int64, end >= call.completed, end <= 9_999_999_999_999 {
                call.turnEnd = end
            }
            call.turnFirstToken = fact?["time_to_first_token_ms"]?.int64.flatMap { (0...86_400_000).contains($0) ? $0 : nil }
        }
        let selected = lookup?.target?.responseID == call.id ? lookup : nil
        if selected?.target?.kind == .usage { selected?.content.found = true }
        guard hasParts else { return }
        if let selected, selected.target?.kind != .tool, let user = row["parent_user_message_id"]?.string {
            try readInput(session: session, message: user, lookup: selected)
        }
        guard let assistant = row["assistant_message_id"]?.string else { return }
        let parts = try database.query(sql: """
            SELECT id, json_extract(data, '$.type') AS kind,
                   json_extract(data, '$.time.start') AS start, json_extract(data, '$.time.end') AS end,
                   json_extract(data, '$.tool') AS tool, json_extract(data, '$.callID') AS tool_id,
                   json_extract(data, '$.state.status') AS status,
                   json_extract(data, '$.state.time.start') AS tool_start, json_extract(data, '$.state.time.end') AS tool_end
            FROM part WHERE session_id = ? AND message_id = ? AND json_valid(data)
                AND json_extract(data, '$.type') IN ('reasoning', 'text', 'tool')
                AND COALESCE(json_extract(data, '$.synthetic'), 0) = 0
            ORDER BY sequence LIMIT 5000
            """, bindings: [.text(session), .text(assistant)])
        for part in parts {
            try Task.checkCancellation()
            guard let id = part["id"]?.string else { continue }
            let key = LocalUsageSession.digest(id)
            let kind: ReplyTraceNodeKind
            let name: String
            var start = part["start"]?.int64
            var end = part["end"]?.int64
            var status = ReplyTraceStatus.completed
            var exitCode: Int?
            switch part["kind"]?.string {
            case "text":
                kind = .message
                name = kind.title
            case "reasoning":
                kind = .reasoning
                name = kind.title
            case "tool":
                kind = .tool
                name = LocalCallPart.tool(part["tool"]?.string)
                let tool = try toolUsage(session: session, turn: row["turn_id"]?.string, id: part["tool_id"]?.string)
                start = tool?["started_at"]?.int64 ?? part["tool_start"]?.int64
                end = tool?["completed_at"]?.int64 ?? part["tool_end"]?.int64
                status = LocalCallPart.status(tool?["status"]?.string ?? part["status"]?.string)
                exitCode = tool?["exit_code"]?.int64.map(Int.init)
            default: continue
            }
            let validStart = start.flatMap { (1_000_000_000_000...9_999_999_999_999).contains($0) ? $0 : nil }
            let validEnd = end.flatMap { value in validStart.flatMap { value >= $0 && value <= 9_999_999_999_999 ? value : nil } }
            call.parts.append(.init(id: key, kind: kind, name: name, start: validStart ?? call.completed,
                                    end: validEnd, status: status, exitCode: exitCode))
            if let selected, let target = selected.target,
               (target.kind == .usage && kind != .tool) || (target.kind == kind && target.sourceItemID == key) {
                try readOutput(session: session, message: assistant, id: id, kind: kind, lookup: selected)
            }
        }
    }

    private func toolUsage(session: String, turn: String?, id: String?) throws -> [String: SQLiteValue]? {
        guard hasTools, let turn, let id else { return nil }
        return try database.query(sql: """
            SELECT status, started_at, completed_at, exit_code FROM tool_usage
            WHERE session_id = ? AND turn_id = ? AND tool_call_id = ? LIMIT 1
            """, bindings: [.text(session), .text(turn), .text(id)]).first
    }

    private func readInput(session: String, message: String, lookup: LocalTraceLookup) throws {
        let rows = try database.query(sql: """
            SELECT substr(json_extract(data, '$.text'), 1, 16385) AS input FROM part
            WHERE session_id = ? AND message_id = ? AND json_valid(data)
                AND json_extract(data, '$.type') = 'text' AND COALESCE(json_extract(data, '$.synthetic'), 0) = 0
            ORDER BY sequence LIMIT 33
            """, bindings: [.text(session), .text(message)])
        for row in rows { lookup.append(row["input"]?.string, title: "用户输入", input: true) }
    }

    private func readOutput(session: String, message: String, id: String, kind: ReplyTraceNodeKind,
                            lookup: LocalTraceLookup) throws {
        let fields = kind == .tool
            ? "substr(json_extract(data, '$.state.input'), 1, 16385) AS input, substr(json_extract(data, '$.state.output'), 1, 16385) AS output"
            : "substr(json_extract(data, '$.text'), 1, 16385) AS output"
        let result = try database.query(sql: """
            SELECT \(fields) FROM part WHERE session_id = ? AND message_id = ? AND id = ? AND json_valid(data) LIMIT 1
            """, bindings: [.text(session), .text(message), .text(id)]).first
        lookup.content.found = true
        lookup.append(result?["input"]?.string, title: "工具输入", input: true)
        lookup.append(result?["output"]?.string, title: kind == .tool ? "工具输出" : kind == .message ? "模型输出" : "推理")
    }
}

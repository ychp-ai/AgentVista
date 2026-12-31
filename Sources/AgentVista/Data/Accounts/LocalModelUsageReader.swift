import CryptoKit
import Foundation

/// Usage and trace metadata only. Text is read separately for a selected node.
struct LocalModelCall: Sendable {
    let service: AccountService
    let model: String
    let id: String
    let turn: String
    let started: Int64?
    let completed: Int64
    let usage: TokenUsageDelta
    var parts: [LocalCallPart] = []
    var firstToken: Int64?
    var turnFirstToken: Int64?
    var turnStart: Int64?
    var turnEnd: Int64?
    var turnStatus: ReplyTraceStatus = .unknown
    var effort: ReplyTraceReasoningEffort?
    var lastActivity: Int64 { parts.reduce(completed) { max($0, $1.end ?? $1.start) } }

    init?(model raw: String, id: String, turn: String? = nil, started: Int64? = nil, completed: Int64,
          input: Int64, output: Int64, read: Int64, write: Int64, reasoning: Int64 = 0, total: Int64?,
          inputIncludesCache: Bool = false) {
        let name = String(raw.split(separator: "/").last ?? "").lowercased()
        guard name.utf8.count <= 96, name.wholeMatch(of: /(?:glm|deepseek)-[a-z0-9][a-z0-9._-]*/) != nil,
              !id.isEmpty, id.utf8.count <= 512, (1_000_000_000_000...9_999_999_999_999).contains(completed),
              [input, output, read, write, reasoning].allSatisfy({ (0...1_000_000_000_000).contains($0) }),
              reasoning <= output else { return nil }
        // ZCode reports inclusive input. PI and DSH normally report cache tokens
        // separately. An explicit provider total takes precedence over the default.
        let inclusive = total.map { $0 == input + output } ?? inputIncludesCache
        let fullInput = inclusive ? input : input + read + write
        guard fullInput >= read + write, fullInput + output > 0,
              total == nil || total == fullInput + output else { return nil }
        self.service = name.hasPrefix("glm-") ? .glm : .deepSeek
        self.model = name
        self.id = LocalUsageSession.digest(id)
        self.turn = turn.flatMap { $0.isEmpty ? nil : LocalUsageSession.digest($0) } ?? self.id
        self.started = started.flatMap { $0 > 0 && $0 <= completed ? $0 : nil }
        self.completed = completed
        // Cache creation is new input, never a cache hit.
        self.usage = .init(uncachedInput: fullInput - read, cachedInput: read,
                           visibleOutput: output - reasoning, reasoning: reasoning)
    }
}

struct LocalUsageSession: Sendable {
    enum Client: String, Sendable { case zcode, dsh, pi }
    let client: Client
    let key: String
    let project: ProjectIdentity
    let workspace: WorkspaceIdentity
    var calls: [LocalModelCall] = []
    var displayTitle: String?

    init(client: Client, id: String, cwd: String? = nil) {
        self.client = client
        key = client.rawValue + ":" + Self.digest(id)
        let directory = cwd.flatMap { $0.hasPrefix("/") && $0.utf8.count <= 4_096 ? $0 : nil }
        project = ProjectIdentity.resolve(cwd: directory) ?? .unknown
        workspace = WorkspaceIdentity.resolve(rootPaths: directory.map { [$0] }) ?? .unknown
    }

    static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

enum LocalModelUsageReader {
    enum ReadError: Error { case invalidSession, invalidSchema, changed, otherSession }

    static func zcode(_ url: URL, lookup: LocalTraceLookup? = nil) throws -> [LocalUsageSession] {
        let database = try SQLiteDatabase(url: url, readOnly: true)
        try database.execute(sql: "PRAGMA trusted_schema = OFF")
        let columns = Set(try database.query(sql: "PRAGMA table_info(model_usage)").compactMap { $0["name"]?.string })
        let required = ["id", "session_id", "model_id", "completed_at", "input_tokens", "output_tokens", "status"]
        guard columns.isSuperset(of: required) else { throw ReadError.invalidSchema }
        let optional = ["turn_id", "started_at", "assistant_message_id", "parent_user_message_id", "time_to_first_token_ms", "cache_read_input_tokens", "cache_creation_input_tokens",
                        "reasoning_tokens", "provider_total_tokens", "computed_total_tokens"]
        let fields = (required + optional.filter(columns.contains)).joined(separator: ", ")
        var sessions: [String: LocalUsageSession] = [:]
        let trace = try LocalZCodeTrace(database: database)
        // Per-request rows only. turn_usage is a summary of the same counters.
        try database.forEachRow(sql: "SELECT \(fields) FROM model_usage WHERE status = 'completed'", bindings: []) { row in
            try Task.checkCancellation()
            guard let session = row["session_id"]?.string, !session.isEmpty,
                  let model = row["model_id"]?.string, let id = row["id"]?.string,
                  let time = row["completed_at"]?.int64, let input = row["input_tokens"]?.int64,
                  let output = row["output_tokens"]?.int64,
                  var call = LocalModelCall(model: model, id: id, turn: row["turn_id"]?.string,
                      started: row["started_at"]?.int64, completed: time, input: input, output: output,
                      read: row["cache_read_input_tokens"]?.int64 ?? 0,
                      write: row["cache_creation_input_tokens"]?.int64 ?? 0,
                      reasoning: row["reasoning_tokens"]?.int64 ?? 0,
                      total: row["provider_total_tokens"]?.int64 ?? row["computed_total_tokens"]?.int64,
                      inputIncludesCache: true), call.service == .glm else { return true }
            if let lookup, !lookup.matches(client: .zcode, sessionID: session, call: call) { return true }
            try trace.populate(&call, row: row, session: session, lookup: lookup)
            sessions[session, default: LocalUsageSession(client: .zcode, id: session)].calls.append(call)
            return true
        }
        if lookup == nil {
            for id in sessions.keys {
                sessions[id]?.displayTitle = LocalTaskTitles.zcode(database, session: id)
            }
        }
        return Array(sessions.values)
    }

    static func session(_ url: URL, client: LocalUsageSession.Client,
                        lookup: LocalTraceLookup? = nil) throws -> LocalUsageSession {
        let decoder = JSONDecoder()
        var result: LocalUsageSession?
        var trace = LocalJSONTrace(client: client, lookup: lookup)
        _ = try IncrementalJSONLReader().scan(file: url, fromOffset: 0, maxLineBytes: 16 * 1_024 * 1_024,
                                              zstd: url.pathExtension == "zstd") { line in
            try Task.checkCancellation()
            guard !line.data.isEmpty else { return }
            let kind = try decoder.decode(Kind.self, from: line.data).type
            if kind == "session" {
                let header = try decoder.decode(Header.self, from: line.data)
                guard result == nil, !header.id.isEmpty else { throw ReadError.invalidSession }
                let session = LocalUsageSession(client: client, id: header.id, cwd: header.cwd)
                if let lookup, lookup.provider.threadID(for: session.key) != lookup.threadID { throw ReadError.otherSession }
                result = session
            } else if result != nil, let kind {
                try trace.consume(kind: kind, data: line.data)
            }
            if lookup == nil, let kind, kind == "session" || kind == "session/title" || kind == "session_info",
               let title = LocalTaskTitles.title(in: line.data, kind: kind, client: client) {
                result?.displayTitle = title
            }
        }
        guard var result else { throw ReadError.invalidSession }
        result.calls = trace.calls
        return result
    }

    private struct Kind: Decodable { let type: String? }
    private struct Header: Decodable { let id: String; let cwd: String? }

    struct DSHEntry: Decodable {
        struct Payload: Decodable {
            struct Message: Decodable {
                struct Source: Decodable { let model: String? }
                let role: String?
                let id: String?
                let source: Source?
            }
            struct Usage: Decodable {
                let inputTokens, outputTokens, cacheReadTokens, cacheWriteTokens, totalTokens: Int64?
            }
            let turn, step: Int64?
            let message: Message?
            let usage: Usage?
        }
        let time: Int64?
        let data: Payload?
        func call(started: Int64?) -> LocalModelCall? {
            guard let message = data?.message, message.role == "assistant", let id = message.id,
                  let model = message.source?.model, let time, let usage = data?.usage,
                  let input = usage.inputTokens, let output = usage.outputTokens else { return nil }
            return LocalModelCall(model: model, id: id, turn: data?.turn.map(String.init),
                                  started: started, completed: time, input: input, output: output,
                                  read: usage.cacheReadTokens ?? 0, write: usage.cacheWriteTokens ?? 0,
                                  total: usage.totalTokens)
        }
    }

    struct PIEntry: Decodable {
        struct Message: Decodable {
            struct Usage: Decodable {
                let input, output, cacheRead, cacheWrite, totalTokens: Int64?
            }
            let role, model, responseId, stopReason: String?
            let timestamp, durationMs: Int64?
            let thinkingLevel: String?
            let usage: Usage?
        }
        let id, parentId: String?
        let timestamp: String?
        let message: Message?
        func call(turn: String?) -> LocalModelCall? {
            guard let message, message.role == "assistant", message.stopReason != "error",
                  message.stopReason != "aborted", let model = message.model, let eventID = message.responseId ?? id,
                  let usage = message.usage, let input = usage.input, let output = usage.output else { return nil }
            guard let time = eventTime else { return nil }
            var call = LocalModelCall(model: model, id: eventID, turn: turn, started: startTime, completed: time, input: input, output: output,
                                      read: usage.cacheRead ?? 0, write: usage.cacheWrite ?? 0, total: usage.totalTokens)
            call?.effort = message.thinkingLevel.flatMap(ReplyTraceReasoningEffort.init(rawValue:))
            return call
        }

        var eventTime: Int64? {
            let date = timestamp.flatMap {
                (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse($0))
                    ?? (try? Date.ISO8601FormatStyle().parse($0))
            }
            return date.map { Int64(($0.timeIntervalSince1970 * 1_000).rounded()) } ?? message?.timestamp
        }

        var startTime: Int64? {
            guard let time = eventTime, let duration = message?.durationMs, (0...86_400_000).contains(duration),
                  time > duration else { return nil }
            return time - duration
        }
    }
}

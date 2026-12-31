import Foundation

/// Titles come exclusively from local session metadata. They are never part
/// of a usage fingerprint, a checkpoint or a request to an account service.
enum LocalTaskTitles {
    private struct TitleEvent: Decodable {
        struct Payload: Decodable { let title: String? }
        let name, title: String?
        let data: Payload?
    }

    static func title(in line: Data, kind: String, client: LocalUsageSession.Client) -> String? {
        guard let event = try? JSONDecoder().decode(TitleEvent.self, from: line) else { return nil }
        switch (client, kind) {
        case (.dsh, "session/title"): return normalized(event.data?.title)
        case (.pi, "session_info"): return normalized(event.name)
        case (_, "session"): return normalized(event.name) ?? normalized(event.title)
        default: return nil
        }
    }

    static func zcode(_ database: SQLiteDatabase, session: String) -> String? {
        // Older databases can have counters without a session catalog.
        let row = try? database.query(sql: "SELECT substr(title, 1, 512) AS title FROM session WHERE id = ? LIMIT 1",
                                      bindings: [.text(session)]).first
        return normalized(row?["title"]?.string)
    }

    /// Only match native handles to regular PI files the importer already found.
    /// Never follow a path supplied by Orca or search the chat journal.
    static func orcaPI(_ url: URL, paths: Set<String>) throws -> [String: String] {
        guard !paths.isEmpty else { return [:] }
        let database = try SQLiteDatabase(url: url, readOnly: true)
        try database.execute(sql: "PRAGMA trusted_schema = OFF")
        let list = String(decoding: try JSONEncoder().encode(paths), as: UTF8.self)
        var titles: [String: String] = [:]
        var ambiguous: Set<String> = []
        try database.forEachRow(sql: """
            SELECT json_extract(h.value, '$.handle.nativeId') AS path,
                   substr(json_extract(r.record_json, '$.conversationName'), 1, 512) AS name,
                   substr(json_extract(r.record_json, '$.providerConversationTitle'), 1, 512) AS title
            FROM agent_session_records r, json_each(r.record_json, '$.providerHandleChain') h
            WHERE json_valid(r.record_json) AND json_extract(r.record_json, '$.provider') = 'pi'
                AND h.type = 'object'
                AND json_extract(h.value, '$.handle.nativeId') IN (SELECT value FROM json_each(?))
            """, bindings: [.text(list)]) { row in
            try Task.checkCancellation()
            guard let path = row["path"]?.string,
                  let title = normalized(row["name"]?.string) ?? normalized(row["title"]?.string) else { return true }
            if let existing = titles[path], existing != title { ambiguous.insert(path) }
            titles[path] = title
            return true
        }
        return titles.filter { !ambiguous.contains($0.key) }
    }

    private static func normalized(_ raw: String?) -> String? {
        guard let raw, raw.utf8.count <= 4096 else { return nil }
        let singleLine = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !singleLine.isEmpty,
              !singleLine.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !singleLine.hasPrefix("/Users/"), !singleLine.hasPrefix("file://"),
              singleLine.firstMatch(of: /(?i)\b(?:sk-[a-z0-9_-]{16,}|bearer\s+\S+|[a-z0-9]{32}\.[a-z0-9]{12,})/) == nil
        else { return nil }
        return String(singleLine.prefix(120))
    }
}

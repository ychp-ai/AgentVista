import Foundation
import SQLite3

struct AntigravityConversationMetadata: Sendable {
    let title: String?
    let project: ProjectIdentity?
    let workspace: WorkspaceIdentity?
    let parentThreadID: String?
    let isIdle: Bool?
    let lastModifiedMilliseconds: Int64?
}

/// Keeps only display metadata and derived identities in memory. The index is never written.
struct AntigravityIndexReader {
    private struct Stamp: Equatable {
        let size: UInt64?
        let modified: Date?
    }
    private struct CacheEntry {
        let stamps: [Stamp]
        let records: [String: AntigravityConversationMetadata]
    }
    private let home: URL
    private var cache: [String: CacheEntry] = [:]

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser) { self.home = home }

    mutating func metadata(for source: AntigravitySource) -> AntigravityConversationMetadata? {
        let databaseURL = source.dataRoot.appendingPathComponent("conversation_summaries.db")
        let key = databaseURL.path + "|" + (source.appDataDirectory ?? "")
        let stamps = [databaseURL.path, databaseURL.path + "-wal"].map { path -> Stamp in
            let attrs = try? FileManager.default.attributesOfItem(atPath: path)
            return Stamp(size: (attrs?[.size] as? NSNumber)?.uint64Value, modified: attrs?[.modificationDate] as? Date)
        }
        guard stamps[0].size != nil else { cache.removeValue(forKey: key); return nil }
        // SQLite may create a missing shared-memory sidecar when opening a WAL database.
        // Do not create files in another application's data directory.
        if stamps[1].size != nil && !FileManager.default.fileExists(atPath: databaseURL.path + "-shm") {
            cache.removeValue(forKey: key)
            return nil
        }
        if let existing = cache[key], existing.stamps == stamps {
            return existing.records[source.conversationID]
        }
        guard let records = try? read(databaseURL: databaseURL, appDataDirectory: source.appDataDirectory,
                                      hasWAL: stamps[1].size != nil) else {
            cache.removeValue(forKey: key)
            return nil
        }
        cache[key] = CacheEntry(stamps: stamps, records: records)
        return records[source.conversationID]
    }

    private func read(databaseURL: URL, appDataDirectory: String?, hasWAL: Bool) throws -> [String: AntigravityConversationMetadata] {
        var handle: OpaquePointer?
        // Without a WAL, immutable mode avoids creating sidecars even when the database header
        // still advertises WAL mode. A newly appearing WAL invalidates the cache on next access.
        let path = hasWAL ? databaseURL.path : databaseURL.absoluteString + "?immutable=1"
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX | (hasWAL ? 0 : SQLITE_OPEN_URI)
        guard sqlite3_open_v2(path, &handle, flags, nil) == SQLITE_OK,
              let database = handle else {
            if let handle { sqlite3_close_v2(handle) }
            throw AntigravityIndexError.unavailable
        }
        defer { sqlite3_close_v2(database) }
        guard sqlite3_busy_timeout(database, 100) == SQLITE_OK else { throw AntigravityIndexError.unavailable }
        var columnStatement: OpaquePointer?
        guard sqlite3_prepare_v2(database, "PRAGMA table_info(conversation_summaries)", -1, &columnStatement, nil) == SQLITE_OK,
              let columnStatement else { throw AntigravityIndexError.unavailable }
        var columns: Set<String> = []
        while sqlite3_step(columnStatement) == SQLITE_ROW {
            if let text = sqlite3_column_text(columnStatement, 1) { columns.insert(String(cString: text)) }
        }
        sqlite3_finalize(columnStatement)
        guard columns.contains("conversation_id"), appDataDirectory == nil || columns.contains("app_data_dir") else {
            throw AntigravityIndexError.unavailable
        }
        func expression(_ name: String) -> String { columns.contains(name) ? name : "NULL" }
        let sql = "SELECT conversation_id, \(expression("title")), \(expression("workspace_uris")), " +
            "\(expression("parent_conversation_id")), \(expression("status")), \(expression("last_modified_time")) FROM conversation_summaries" +
            (appDataDirectory == nil ? "" : " WHERE app_data_dir = ?")
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw AntigravityIndexError.unavailable
        }
        defer { sqlite3_finalize(statement) }
        if let appDataDirectory {
            let result = appDataDirectory.withCString { sqlite3_bind_text(statement, 1, $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
            guard result == SQLITE_OK else { throw AntigravityIndexError.unavailable }
        }
        func text(_ index: Int32) -> String? {
            guard sqlite3_column_type(statement, index) == SQLITE_TEXT,
                  let value = sqlite3_column_text(statement, index) else { return nil }
            return String(cString: value)
        }
        var records: [String: AntigravityConversationMetadata] = [:]
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW else { throw AntigravityIndexError.unavailable }
            guard let id = text(0).flatMap(UUID.init(uuidString:))?.uuidString.lowercased() else { continue }
            let roots = text(2).flatMap { $0.data(using: .utf8) }
                .flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
            let safeRoots = AntigravityWorkspaceResolver.indexRoots(roots, home: home)
            let displayName = AntigravityWorkspaceResolver.orcaDisplayName(for: safeRoots, home: home)
            let derived = safeRoots.count == 1 ? ProjectIdentity.resolve(cwd: safeRoots[0]) : nil
            let project = derived.map { ProjectIdentity(id: $0.id, name: displayName ?? $0.name, repositoryID: $0.repositoryID) }
            let workspace = WorkspaceIdentity.resolve(rootPaths: safeRoots, displayName: displayName)
            let parent = text(3).flatMap(UUID.init(uuidString:))?.uuidString.lowercased()
            let status = text(4)
            let idle: Bool? = switch status {
            case "CASCADE_RUN_STATUS_IDLE": true
            case "CASCADE_RUN_STATUS_RUNNING": false
            default: nil
            }
            let title = text(1)?.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            records[id] = AntigravityConversationMetadata(
                title: title.flatMap { $0.isEmpty ? nil : String($0.prefix(120)) },
                project: project, workspace: workspace,
                parentThreadID: parent.map { UsageProvider.antigravity.threadID(for: $0) }, isIdle: idle,
                lastModifiedMilliseconds: text(5).flatMap(Self.milliseconds)
            )
        }
        return records
    }

    private static func milliseconds(_ value: String) -> Int64? {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var date = iso.date(from: value)
        if date == nil {
            iso.formatOptions = [.withInternetDateTime]
            date = iso.date(from: value)
        }
        if date == nil {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSSSSSXXXXX"
            date = formatter.date(from: value)
        }
        guard let date else { return nil }
        let value = date.timeIntervalSince1970 * 1_000
        guard value.isFinite, value >= Double(Int64.min), value < Double(Int64.max) else { return nil }
        return Int64(value.rounded())
    }
}

private enum AntigravityIndexError: Error { case unavailable }

enum AntigravityWorkspaceResolver {
    static func indexRoots(_ uris: [String], home: URL) -> [String] {
        let scratch = home.appendingPathComponent("Library/Application Support/orca/chat-scratch").standardizedFileURL.path
        return Array(Set(uris.compactMap { raw -> String? in
            guard raw.utf8.count <= 4_096, let url = URL(string: raw), url.isFileURL,
                  url.host == nil || url.host == "" || url.host == "localhost" else { return nil }
            let path = url.standardizedFileURL.path
            guard path != scratch, !path.hasPrefix(scratch + "/") else { return nil }
            return path
        })).sorted()
    }

    static func orcaDisplayName(for roots: [String], home: URL) -> String? {
        guard roots.count == 1 else { return nil }
        let base = home.appendingPathComponent("orca/workspaces").standardizedFileURL.path + "/"
        guard roots[0].hasPrefix(base) else { return nil }
        let parts = roots[0].dropFirst(base.count).split(separator: "/")
        return parts.count == 2 ? String(parts[0]) : nil
    }

    /// Only infer a project when the path is inside a recognized local workspace layout.
    /// No filesystem or Git inspection is performed.
    static func fallback(paths: [AntigravityToolPath], home: URL) -> (ProjectIdentity, WorkspaceIdentity)? {
        let homePath = home.standardizedFileURL.path
        let knownBases = ["orca/workspaces", "Documents", "Developer", "Projects", "workspace", "workspaces"]
        for candidate in paths where candidate.value.hasPrefix("/") {
            let path = URL(fileURLWithPath: candidate.value).standardizedFileURL.path
            for base in knownBases {
                let prefix = homePath + "/" + base + "/"
                guard path.hasPrefix(prefix) else { continue }
                let parts = path.dropFirst(prefix.count).split(separator: "/")
                let required = base == "orca/workspaces" ? 2 : 1
                guard parts.count > required || (candidate.isDirectory && parts.count == required) else { continue }
                let root = prefix + parts.prefix(required).joined(separator: "/")
                guard let derived = ProjectIdentity.resolve(cwd: root) else { continue }
                let displayName = orcaDisplayName(for: [root], home: home) ?? derived.name
                let project = ProjectIdentity(id: derived.id, name: displayName, repositoryID: derived.repositoryID)
                guard let workspace = WorkspaceIdentity.inferFromProject(project) else { continue }
                return (project, workspace)
            }
        }
        return nil
    }
}

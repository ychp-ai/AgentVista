import Foundation
import os

struct LocalModelUsageSource: UsageDataSource {
    let service: AccountService
    let importer: LocalModelUsageImporter
    let enabled: @Sendable (AccountService) -> Bool
    var provider: UsageProvider { service.usageProvider }
    var isEnabled: Bool { enabled(service) }
    let publishesEarly = false

    func run(_ request: UsageImportRequest, earlyOnly: Bool) async throws -> ImportResult? {
        switch request {
        case .refresh(let scope, _): try await importer.refresh(service, scope: scope)
        case .rebuild: try await importer.refresh(service, scope: .history, rebuilding: true)
        }
    }

    func threadMetadata(reuseCached: Bool) async -> UsageThreadMetadata {
        importer.threadMetadata(for: service)
    }
}

/// PI and DeepSeek CLI can each contain both providers. Share decoding, but
/// commit only calls belonging to the requested provider.
actor LocalModelUsageImporter {
    private typealias Client = LocalUsageSession.Client
    private let home: URL
    private let store: UsageStore
    private let now: @Sendable () -> Date
    private var cache: [URL: (signature: Signature, sessions: [LocalUsageSession])] = [:]
    private var committed: [AccountService: [URL: Signature]] = [:]
    private var orcaCache: (signature: Signature, paths: Set<String>, titles: [String: String])?
    private nonisolated let metadata = OSAllocatedUnfairLock(initialState: [AccountService: UsageThreadMetadata]())

    nonisolated func threadMetadata(for service: AccountService) -> UsageThreadMetadata {
        metadata.withLock { $0[service] ?? UsageThreadMetadata() }
    }

    init(home: URL, store: UsageStore, now: @escaping @Sendable () -> Date = Date.init) {
        self.home = home
        self.store = store
        self.now = now
    }

    func refresh(_ service: AccountService, scope: ImportScope, rebuilding: Bool = false) throws -> ImportResult {
        var issues: [ImportIssue] = []
        var inventory: [URL: Signature] = [:]
        var sessions: [LocalUsageSession] = []
        var piFiles: [String: String] = [:]
        var titles: [String: String] = [:]
        let provider = service.usageProvider
        let clients: [Client] = service == .glm ? [.zcode, .dsh, .pi] : [.dsh, .pi]
        for client in clients {
            do {
                for url in try LocalModelFiles(home: home).files(for: client) {
                    try Task.checkCancellation()
                    do {
                        let stamp = try Signature(url, database: client == .zcode)
                        if rebuilding || cache[url]?.signature != stamp {
                            let parsed = try client == .zcode ? LocalModelUsageReader.zcode(url)
                                : [LocalModelUsageReader.session(url, client: client)]
                            guard try Signature(url, database: client == .zcode) == stamp else {
                                throw LocalModelUsageReader.ReadError.changed
                            }
                            cache[url] = (stamp, parsed)
                        }
                        inventory[url] = stamp
                    } catch {
                        try Task.checkCancellation()
                        issues.append(.init(kind: .read, fileID: LocalUsageSession.digest(url.path), detail: client.rawValue))
                    }
                    // A file being rewritten can be one of several versions of a session.
                    // Retain its last good counters until a complete version is available.
                    if let cached = cache[url] {
                        sessions.append(contentsOf: cached.sessions)
                        for session in cached.sessions where session.calls.contains(where: { $0.service == service }) {
                            let thread = provider.threadID(for: session.key)
                            if let title = session.displayTitle {
                                titles[thread] = title
                            } else if client == .pi {
                                piFiles[url.path] = thread
                                // Keep both spellings of the discovered file (/private/var and /var).
                                // Never follow or normalize an untrusted handle from the index.
                                piFiles[url.standardizedFileURL.path] = thread
                            }
                        }
                    }
                }
            } catch {
                try Task.checkCancellation()
                issues.append(.init(kind: .discovery, fileID: nil, detail: client.rawValue))
            }
        }
        var written: [String] = []
        var didRebuild = false
        let groups = Dictionary(grouping: sessions, by: \.key)
        if (rebuilding && issues.isEmpty) || (!rebuilding && (committed[service] != inventory || !issues.isEmpty)) {
            do {
                let ids = groups.keys.map { "usage:" + provider.threadID(for: $0) }
                let previous = rebuilding ? [:] : try store.fileCheckpoints(fileIDs: ids)
                var batches: [ImportBatch] = []
                for (key, parts) in groups {
                    try Task.checkCancellation()
                    let threadID = provider.threadID(for: key)
                    let fileID = "usage:" + threadID
                    let old = previous[fileID]
                    var unique: [String: LocalModelCall] = [:]
                    for part in parts {
                        for call in part.calls where call.service == service { unique[call.id] = call }
                    }
                    guard let session = parts.first, !unique.isEmpty || old != nil else { continue }
                    // An incomplete scan must not replace a more complete persisted session.
                    if !issues.isEmpty, let old, old.fileSize > unique.count { continue }
                    let calls = unique.values.sorted { ($0.completed, $0.id) < ($1.completed, $1.id) }
                    let fingerprint = session.fingerprint(calls)
                    guard old?.validationFingerprint != fingerprint else { continue }
                    batches.append(session.batch(calls, service: service, fileID: fileID, threadID: threadID,
                                                 fingerprint: fingerprint, now: now()))
                }
                if rebuilding || !batches.isEmpty {
                    try store.applyModelUsage(batches, provider: provider, rebuilding: rebuilding)
                    written = batches.map(\.file.fileID)
                    didRebuild = rebuilding
                }
                if issues.isEmpty {
                    committed[service] = inventory
                    cache = cache.filter { url, _ in committed.values.contains { $0[url] != nil } }
                }
            } catch {
                try Task.checkCancellation()
                issues.append(.init(kind: .store, fileID: nil, detail: provider.rawValue))
            }
        }
        if !issues.isEmpty { committed[service] = nil }
        // Names can change without usage changes, including in the separate Orca index.
        for (path, title) in try piTitles(for: Set(piFiles.keys)) {
            if let thread = piFiles[path], titles[thread] == nil { titles[thread] = title }
        }
        let updated = UsageThreadMetadata(displayTitlesByThreadID: titles)
        let renamed = metadata.withLock { values in
            guard values[service] != updated else { return false }
            let previous = values.updateValue(updated, forKey: service)
            return previous != nil || !updated.displayTitlesByThreadID.isEmpty
        }
        return ImportResult(scope: scope, processedFileCount: written.count, skippedFileCount: groups.count - written.count,
                            issues: issues, indexHealth: !issues.isEmpty ? .degraded(provider.rawValue)
                                : inventory.isEmpty ? .missing : .available,
                            discoveredFileIDs: nil, successfullyProcessedFileIDs: written,
                            hasDashboardChanges: renamed || didRebuild || !written.isEmpty)
    }

    private func piTitles(for paths: Set<String>) throws -> [String: String] {
        do {
            guard !paths.isEmpty else { return [:] }
            guard let url = try LocalModelFiles(home: home).orcaIndex() else {
                orcaCache = nil
                return [:]
            }
            let stamp = try Signature(url, database: true)
            if let cached = orcaCache, cached.signature == stamp, cached.paths == paths { return cached.titles }
            let titles = try LocalTaskTitles.orcaPI(url, paths: paths)
            orcaCache = (stamp, paths, titles)
            return titles
        } catch {
            try Task.checkCancellation()
            // The optional index must not block local usage or affect source health.
            return [:]
        }
    }

    private struct Stamp: Equatable {
        let inode: UInt64
        let size: UInt64
        let modified: Date

        init(_ url: URL) throws {
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attrs[.type] as? FileAttributeType == .typeRegular,
                  let inode = attrs[.systemFileNumber] as? UInt64, let size = attrs[.size] as? UInt64,
                  let modified = attrs[.modificationDate] as? Date else { throw LocalModelUsageReader.ReadError.changed }
            self.inode = inode
            self.size = size
            self.modified = modified
        }
    }

    private struct Signature: Equatable {
        let file: Stamp
        let wal: Stamp?

        init(_ url: URL, database: Bool) throws {
            file = try Stamp(url)
            let log = URL(fileURLWithPath: url.path + "-wal")
            wal = database && FileManager.default.fileExists(atPath: log.path) ? try Stamp(log) : nil
        }
    }

}

struct LocalModelFiles {
    let home: URL

    func orcaIndex() throws -> URL? {
        guard let root = try directory(["Library", "Application Support", "orca"]) else { return nil }
        return try database(root.appendingPathComponent("agent-session-domain.db"))
    }

    private func directory(_ components: [String]) throws -> URL? {
        let manager = FileManager.default
        var root = home
        for component in components {
            root.appendPathComponent(component, isDirectory: true)
            guard manager.fileExists(atPath: root.path),
                  try manager.attributesOfItem(atPath: root.path)[.type] as? FileAttributeType == .typeDirectory else { return nil }
        }
        return root
    }

    private func database(_ db: URL) throws -> URL? {
        let manager = FileManager.default
        guard manager.fileExists(atPath: db.path) else { return nil }
        for suffix in ["", "-wal", "-shm"] {
            let path = db.path + suffix
            if manager.fileExists(atPath: path),
               try manager.attributesOfItem(atPath: path)[.type] as? FileAttributeType != .typeRegular {
                throw LocalModelUsageReader.ReadError.invalidSchema
            }
        }
        return db
    }

    func files(for client: LocalUsageSession.Client) throws -> [URL] {
        let components: [String] = switch client {
        case .zcode: [".zcode", "cli", "db"]
        case .dsh: [".dsh", "sessions"]
        case .pi: [".pi", "agent", "sessions"]
        }
        guard let root = try directory(components) else { return [] }
        if client == .zcode {
            return try database(root.appendingPathComponent("db.sqlite")).map { [$0] } ?? []
        }
        let manager = FileManager.default
        var result: [URL] = []
        func visit(_ directory: URL, depth: Int) throws {
            let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
            for url in try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys),
                                                       options: .skipsHiddenFiles) {
                try Task.checkCancellation()
                let attrs = try url.resourceValues(forKeys: keys)
                if attrs.isSymbolicLink == true { continue }
                if attrs.isDirectory == true, depth > 0 {
                    try visit(url, depth: depth - 1)
                } else if attrs.isRegularFile == true {
                    let matches = client == .pi ? url.pathExtension == "jsonl"
                        : url.lastPathComponent.wholeMatch(of: /session(?:\.v[0-9]+)?\.jsonl(?:\.zstd?)?/) != nil
                    if matches { result.append(url) }
                }
            }
        }
        try visit(root, depth: client == .dsh ? 2 : 1)
        return result.sorted { $0.path < $1.path }
    }
}

private extension LocalUsageSession {
    func fingerprint(_ calls: [LocalModelCall]) -> String {
        let rows = calls.map { call in
            let tools = call.parts.filter { $0.kind == .tool }.map {
                "\($0.id):\($0.name):\($0.start):\($0.end ?? 0)"
            }.joined(separator: ",")
            let u = call.usage
            return "\(call.id):\(call.turn):\(call.model):\(call.started ?? 0):\(call.completed):"
                + "\(call.turnStart ?? 0):\(call.turnEnd ?? 0):\(call.turnStatus.rawValue):"
                + "\(u.uncachedInput):\(u.cachedInput):\(u.visibleOutput):\(u.reasoning):\(tools)"
        }
        return Self.digest(project.id + ":" + workspace.id + ":" + rows.joined(separator: "\n"))
    }

    func batch(_ calls: [LocalModelCall], service: AccountService, fileID: String, threadID: String,
               fingerprint: String, now: Date) -> ImportBatch {
        let provider = service.usageProvider
        let source: UsageSourceKind = switch client {
        case .zcode: .glmZCode
        case .dsh: service == .glm ? .glmDSH : .deepSeekCLI
        case .pi: service == .glm ? .glmPI : .deepSeekPI
        }
        let plan = PlanResolution(kind: service == .glm ? .glm : .deepSeek, rawValue: nil, isInferred: true)
        let events = calls.enumerated().map { index, call in
            StoredUsageEvent(fingerprint: Self.digest(threadID + ":" + call.id), observedAtMilliseconds: call.completed,
                             threadID: threadID, turnID: call.turn, sourceKind: source, model: call.model,
                             plan: plan, usage: call.usage, sourceFileID: fileID, sourceOffset: Int64(index + 1),
                             project: project, workspace: workspace)
        }
        var activity: [StoredActivityEvent] = []
        for call in calls {
            for tool in call.parts where tool.kind == .tool {
                activity.append(.init(fingerprint: Self.digest(threadID + ":" + call.id + ":" + tool.id),
                                      observedAtMilliseconds: tool.start, threadID: threadID, turnID: call.turn,
                                      kind: .tool, name: tool.name, sourceKind: source, sourceFileID: fileID,
                                      sourceOffset: Int64(activity.count + 1)))
            }
        }
        // A reply can contain many model steps. Never use the next reply as its end.
        var states: [StoredSessionStateEvent] = []
        for (turn, records) in Dictionary(grouping: calls, by: \.turn) {
            guard let start = records.compactMap({ $0.turnStart ?? $0.started }).min(),
                  let end = records.map({ $0.turnEnd ?? $0.lastActivity }).max() else { continue }
            var times: [(SessionLifecycleKind, Int64)] = [(.started, start)]
            switch records.last?.turnStatus {
            case .completed: times.append((.completed, end))
            case .failed, .interrupted: times.append((.interrupted, end))
            default: break // A last model call does not prove the reply finished.
            }
            for (kind, time) in times {
                states.append(.init(fingerprint: Self.digest(threadID + ":" + turn + ":" + kind.rawValue),
                                    threadID: threadID, turnID: turn, observedAtMilliseconds: time, kind: kind,
                                    sourceFileID: fileID, sourceOffset: Int64(states.count + 1)))
            }
        }
        let session = StoredSession(threadID: threadID, sourceKind: source,
            createdAtMilliseconds: calls.map { $0.started ?? $0.completed }.min(),
            updatedAtMilliseconds: calls.last?.completed, state: .empty(threadID: threadID),
            lastModel: calls.last?.model, lastPlan: plan.kind, sourceFileID: fileID, provider: provider)
        // A checkpoint covers one logical session across versions. Offsets count requests.
        let size = Int64(calls.count)
        let checkpoint = FileCheckpoint(fileID: fileID, deviceID: 0, inode: 0, path: fileID, fileSize: size,
            committedOffset: size, generation: 0, threadID: threadID, lastRecordAtMilliseconds: calls.last?.completed,
            lastSuccessAtMilliseconds: Int64(now.timeIntervalSince1970 * 1_000), formatStatus: "supported", lastError: nil,
            currentModel: calls.last?.model, currentPlan: plan, lastTokenAtMilliseconds: calls.last?.completed,
            project: project, workspace: workspace, validationFingerprint: fingerprint)
        return ImportBatch(provider: provider, file: checkpoint, usageEvents: events, quotaEvents: [], stateEvents: states,
                           activityEvents: activity, sessions: calls.isEmpty ? [] : [session], threadCheckpoints: [])
    }
}

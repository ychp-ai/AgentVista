import CryptoKit
import Foundation

actor AntigravityImporter {
    private let roots: AntigravitySourceRoots
    private let home: URL
    private let store: UsageStore
    private let discovery: AntigravitySourceDiscovery
    private let reader = IncrementalJSONLReader()
    private let decoder = AntigravityEventDecoder()
    private var indexReader: AntigravityIndexReader
    private var metadataCache: [String: AntigravityConversationMetadata] = [:]

    init(roots: AntigravitySourceRoots = AntigravitySourceRoots(), store: UsageStore, home: URL? = nil) {
        self.roots = roots
        self.home = home ?? roots.ide.deletingLastPathComponent().deletingLastPathComponent()
        self.store = store
        discovery = AntigravitySourceDiscovery(roots: roots)
        indexReader = AntigravityIndexReader(home: home ?? roots.ide.deletingLastPathComponent().deletingLastPathComponent())
    }

    private var earlyScan: (evidence: AntigravityScanEvidence, next: ImportScope)?

    // A completed history scan covers the foreground subset as well. Recheck
    // before backfill because the Codex foreground pass may take a long time.
    func consumeEarlyScan(for scope: ImportScope) -> Bool {
        let pending = earlyScan
        earlyScan = nil
        guard let pending, scope == pending.next, pending.evidence.isCurrent else { return false }
        if scope == .foreground { earlyScan = (pending.evidence, .history) }
        return true
    }

    func refresh(scope: ImportScope, now: Date = Date(), earlyOnly: Bool = false) -> ImportResult {
        earlyScan = nil
        let inventory = discovery.scan(scope: scope, now: now, trackChanges: earlyOnly && scope == .history)
        let sources = inventory.sources
        var processed = 0
        var skipped = 0
        var issues = inventory.issues
        var foundIndex = false
        var hasDashboardChanges = false
        for source in sources {
            guard !Task.isCancelled else { break }
            let metadata = indexReader.metadata(for: source)
            metadataCache[source.threadID] = metadata
            foundIndex = foundIndex || metadata != nil
            do {
                let previous = try store.fileCheckpoint(fileID: source.fileID)
                let workspaceChanged = metadata?.workspace != nil && metadata?.workspace != previous?.workspace
                var replaced = previous.map {
                    $0.deviceID != source.deviceID || $0.inode != source.inode || $0.path != source.url.path ||
                    $0.committedOffset > source.fileSize || $0.fileSize > source.fileSize
                } ?? false
                if let previous, !replaced, previous.committedOffset > 0 {
                    if previous.sourceModifiedAtMilliseconds == nil ||
                        (previous.fileSize == source.fileSize && previous.sourceModifiedAtMilliseconds != source.modifiedAtMilliseconds) {
                        replaced = true
                    } else if previous.fileSize < source.fileSize {
                        replaced = !anchorMatches(previous: previous, source: source)
                    }
                }
                let rebuilding = previous != nil && (replaced || workspaceChanged)
                var session = rebuilding ? nil : try store.session(threadID: source.threadID)
                let shouldCloseIdleTurn: Bool
                if session?.activity == .running, metadata?.isIdle == true,
                   let modified = metadata?.lastModifiedMilliseconds, let last = previous?.lastRecordAtMilliseconds {
                    shouldCloseIdleTurn = modified >= last
                } else {
                    shouldCloseIdleTurn = false
                }
                if let previous, !rebuilding, previous.fileSize == source.fileSize,
                   previous.committedOffset == source.fileSize, !shouldCloseIdleTurn {
                    skipped += 1
                    continue
                }
                var checkpoint = rebuilding ? nil : previous
                var replacing = rebuilding
                repeat {
                    let oldOffset = checkpoint?.committedOffset ?? 0
                    let outcome = try importFile(source, previous: checkpoint, session: session,
                                                 metadata: metadata, replacing: replacing, now: now)
                    if outcome.hasDashboardChanges { hasDashboardChanges = true }
                    checkpoint = outcome.file
                    session = outcome.session
                    replacing = false
                    if let issue = outcome.issue { issues.append(issue); break }
                    guard scope == .history, outcome.file.committedOffset > oldOffset,
                          outcome.file.committedOffset < source.fileSize else { break }
                } while true
                processed += 1
            } catch let error as AntigravityImportError {
                issues.append(.init(kind: error.kind, fileID: source.fileID, detail: error.detail))
            } catch {
                issues.append(.init(kind: .store, fileID: source.fileID, detail: "import-failed"))
            }
        }
        if issues.isEmpty, !Task.isCancelled, let evidence = inventory.evidence {
            earlyScan = (evidence, .foreground)
        }
        return ImportResult(scope: scope, processedFileCount: processed, skippedFileCount: skipped,
                            issues: issues, indexHealth: foundIndex ? .available : .missing,
                            discoveredFileIDs: sources.map(\.fileID), hasDashboardChanges: hasDashboardChanges)
    }

    /// Titles and parent edges are retained in memory only and refreshed with discovered sources.
    func dashboardMetadata() -> [String: AntigravityConversationMetadata] {
        metadataCache
    }

    func rebuildFromLocalData(now: Date = Date()) -> ImportResult {
        earlyScan = nil
        let inventory = discovery.scan(scope: .history, now: now)
        guard inventory.issues.isEmpty else {
            return ImportResult(scope: .history, processedFileCount: 0, skippedFileCount: 0,
                                issues: inventory.issues, indexHealth: .missing, discoveredFileIDs: nil)
        }
        do {
            try store.resetImportedData(provider: .antigravity)
            metadataCache.removeAll()
        } catch {
            return ImportResult(scope: .history, processedFileCount: 0, skippedFileCount: 0,
                                issues: [.init(kind: .store, fileID: nil, detail: "data-reset-failed")],
                                indexHealth: .missing, discoveredFileIDs: nil)
        }
        return refresh(scope: .history, now: now)
    }

    private func importFile(_ source: AntigravitySource, previous: FileCheckpoint?, session: StoredSession?,
                            metadata: AntigravityConversationMetadata?, replacing: Bool, now: Date) throws -> AntigravityFileImportResult {
        let read: JSONLReadBatch
        do {
            read = try reader.read(file: source.url, fromOffset: previous?.committedOffset ?? 0,
                                   maxBatchBytes: replacing ? nil : 4 * 1_024 * 1_024,
                                   maxLineBytes: 8 * 1_024 * 1_024)
        } catch {
            throw AntigravityImportError(kind: .read, detail: "read-failed")
        }
        guard !read.wasTruncated else { throw AntigravityImportError(kind: .read, detail: "file-changed-during-read") }
        if replacing && read.lines.isEmpty { throw AntigravityImportError(kind: .read, detail: "replacement-incomplete") }

        var context = AntigravityImportContext(
            state: session?.state ?? .empty(threadID: source.threadID),
            createdAt: session?.createdAtMilliseconds, updatedAt: session?.updatedAtMilliseconds,
            lastRecordAt: previous?.lastRecordAtMilliseconds, lastTokenAt: previous?.lastTokenAtMilliseconds,
            model: previous?.currentModel ?? session?.lastModel,
            project: metadata?.project ?? previous?.project,
            workspace: metadata?.workspace ?? previous?.workspace
        )
        let plan = PlanResolution(kind: .antigravityLocalBudget, rawValue: nil, isInferred: true)
        var usageEvents: [StoredUsageEvent] = []
        var activities: [StoredActivityEvent] = []
        var states: [StoredSessionStateEvent] = []
        var committed = previous?.committedOffset ?? 0
        var validationLineOffset = previous?.validationLineOffset
        var validationFingerprint = previous?.validationFingerprint
        var issue: ImportIssue?
        var lastStep: Int64 = -1

        func addState(_ kind: SessionLifecycleKind, turnID: String, time: Int64, step: Int64, offset: Int64, ordinal: Int) {
            let key = String(format: "%020lld:%d", offset, ordinal)
            let fingerprint = Self.fingerprint("agy-state-v1|\(source.threadID)|\(turnID)|\(step)|\(kind.rawValue)|\(time)")
            states.append(StoredSessionStateEvent(fingerprint: fingerprint, threadID: source.threadID,
                turnID: turnID, observedAtMilliseconds: time, kind: kind, sourceFileID: source.fileID, sourceOffset: offset))
            context.state = SessionStateReducer.reduce(current: context.state,
                event: SessionLifecycleEvent(kind: kind, observedAtMilliseconds: time, turnID: turnID), eventKey: key)
        }

        for line in read.lines {
            let lineStart = committed
            let event: AntigravityEvent?
            do { event = try decoder.decode(line: line.data) }
            catch {
                issue = .init(kind: .decode, fileID: source.fileID, detail: "malformed-event")
                break
            }
            guard let event else { committed = line.endOffset; continue }
            validationLineOffset = lineStart
            validationFingerprint = Self.validationFingerprint(event)
            context.createdAt = min(context.createdAt ?? event.observedAtMilliseconds, event.observedAtMilliseconds)
            lastStep = event.stepIndex
            context.updatedAt = max(context.updatedAt ?? event.observedAtMilliseconds, event.observedAtMilliseconds)
            let previousRecord = context.lastRecordAt
            context.lastRecordAt = max(context.lastRecordAt ?? event.observedAtMilliseconds, event.observedAtMilliseconds)
            switch event.type {
            case "USER_INPUT":
                if let active = context.state.activeTurnID, context.state.activity == .running {
                    addState(.interrupted, turnID: active, time: previousRecord ?? event.observedAtMilliseconds,
                             step: event.stepIndex, offset: line.endOffset, ordinal: 0)
                }
                addState(.started, turnID: "step-\(event.stepIndex)", time: event.observedAtMilliseconds,
                         step: event.stepIndex, offset: line.endOffset, ordinal: 1)
            case "PLANNER_RESPONSE":
                if let model = event.model { context.model = model }
                if context.workspace == nil,
                   let inferred = AntigravityWorkspaceResolver.fallback(paths: event.toolCalls.flatMap(\.paths), home: home) {
                    context.project = inferred.0
                    context.workspace = inferred.1
                }
                if let usage = event.usage, usage.total > 0 {
                    let model = context.model ?? "unknown"
                    let fingerprint = Self.fingerprint("agy-usage-v1|\(source.threadID)|\(event.stepIndex)|\(event.observedAtMilliseconds)|\(model)")
                    usageEvents.append(StoredUsageEvent(fingerprint: fingerprint, observedAtMilliseconds: event.observedAtMilliseconds,
                        threadID: source.threadID, turnID: context.state.activeTurnID, sourceKind: source.kind,
                        model: model, plan: plan, usage: usage, sourceFileID: source.fileID, sourceOffset: line.endOffset,
                        project: context.project ?? .unknown, workspace: context.workspace ?? .unknown))
                    context.lastTokenAt = event.observedAtMilliseconds
                }
                for (index, call) in event.toolCalls.enumerated() {
                    let labels: [(ActivityKind, String)] = [(.tool, call.name)] + (call.skillName.map { [(.skill, $0)] } ?? [])
                    for (kind, name) in labels {
                        let fingerprint = Self.fingerprint("agy-activity-v1|\(source.threadID)|\(event.stepIndex)|\(event.observedAtMilliseconds)|\(index)|\(kind.rawValue)|\(name)")
                        activities.append(StoredActivityEvent(fingerprint: fingerprint, observedAtMilliseconds: event.observedAtMilliseconds,
                            threadID: source.threadID, turnID: context.state.activeTurnID, kind: kind, name: name,
                            sourceKind: source.kind, sourceFileID: source.fileID, sourceOffset: line.endOffset))
                    }
                }
                if !event.hasToolCalls, event.status == nil || event.status == "DONE",
                   let active = context.state.activeTurnID {
                    addState(.completed, turnID: active, time: event.observedAtMilliseconds,
                             step: event.stepIndex, offset: line.endOffset, ordinal: 0)
                }
            case "GENERIC": break
            default: break
            }
            committed = line.endOffset
        }

        if replacing && issue != nil { throw AntigravityImportError(kind: .decode, detail: "replacement-malformed") }
        if issue == nil, previous != nil, previous?.workspace == nil, metadata?.workspace == nil,
           let inferredWorkspace = context.workspace, let inferredProject = context.project {
            let inferred = AntigravityConversationMetadata(title: metadata?.title, project: inferredProject,
                workspace: inferredWorkspace, parentThreadID: metadata?.parentThreadID,
                isIdle: metadata?.isIdle, lastModifiedMilliseconds: metadata?.lastModifiedMilliseconds)
            return try importFile(source, previous: nil, session: nil, metadata: inferred, replacing: true, now: now)
        }
        if let workspace = context.workspace, let project = context.project {
            usageEvents = usageEvents.map { event in
                guard event.workspace == .unknown else { return event }
                return StoredUsageEvent(fingerprint: event.fingerprint, observedAtMilliseconds: event.observedAtMilliseconds,
                    threadID: event.threadID, turnID: event.turnID, sourceKind: event.sourceKind, model: event.model,
                    plan: event.plan, usage: event.usage, sourceFileID: event.sourceFileID,
                    sourceOffset: event.sourceOffset, project: project, workspace: workspace)
            }
        }
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: source.url.path),
              let device = attributes[.systemNumber] as? NSNumber, let inode = attributes[.systemFileNumber] as? NSNumber,
              let size = attributes[.size] as? NSNumber, let modified = attributes[.modificationDate] as? Date,
              Int64(bitPattern: device.uint64Value) == source.deviceID,
              Int64(bitPattern: inode.uint64Value) == source.inode, size.int64Value == source.fileSize,
              Int64((modified.timeIntervalSince1970 * 1_000).rounded()) == source.modifiedAtMilliseconds,
              size.int64Value >= committed else {
            throw AntigravityImportError(kind: .read, detail: "file-changed-during-read")
        }
        if issue == nil, committed == size.int64Value, metadata?.isIdle == true,
           let lastRecord = context.lastRecordAt, let modified = metadata?.lastModifiedMilliseconds,
           modified >= lastRecord, let active = context.state.activeTurnID {
            addState(.interrupted, turnID: active, time: lastRecord,
                     step: lastStep, offset: committed, ordinal: 2)
        }
        let file = FileCheckpoint(fileID: source.fileID, deviceID: source.deviceID, inode: source.inode,
            path: source.url.path, fileSize: size.int64Value, committedOffset: committed,
            generation: 0, threadID: source.threadID, lastRecordAtMilliseconds: context.lastRecordAt,
            lastSuccessAtMilliseconds: Int64((now.timeIntervalSince1970 * 1_000).rounded()),
            formatStatus: "supported", lastError: issue?.detail, currentModel: context.model,
            currentTurnID: context.state.activeTurnID, currentPlan: plan, lastTokenAtMilliseconds: context.lastTokenAt,
            activityCommittedOffset: committed, project: context.project, workspace: context.workspace,
            sourceModifiedAtMilliseconds: source.modifiedAtMilliseconds,
            validationLineOffset: validationLineOffset, validationFingerprint: validationFingerprint)
        let storedSession = StoredSession(threadID: source.threadID, sourceKind: source.kind,
            createdAtMilliseconds: context.createdAt, updatedAtMilliseconds: context.updatedAt, state: context.state,
            lastModel: context.model, lastPlan: .antigravityLocalBudget, sourceFileID: source.fileID, provider: .antigravity)
        let thread = ThreadCheckpoint(threadID: source.threadID, currentModel: context.model,
            currentTurnID: context.state.activeTurnID, currentPlan: plan, counters: nil, counterSegment: 0,
            lastTokenAtMilliseconds: context.lastTokenAt, currentWorkspace: context.workspace)
        let batch = ImportBatch(provider: .antigravity, file: file, usageEvents: usageEvents, quotaEvents: [],
                                stateEvents: states, activityEvents: activities, sessions: [storedSession], threadCheckpoints: [thread])
        do {
            if replacing { try store.replaceSourceFile(with: batch) } else { try store.commit(batch) }
        } catch {
            throw AntigravityImportError(kind: .store, detail: "transaction-failed")
        }
        return AntigravityFileImportResult(
            issue: issue, file: file, session: storedSession,
            hasDashboardChanges: replacing || storedSession != session || !states.isEmpty
                || !usageEvents.isEmpty || !activities.isEmpty
        )
    }

    private static func fingerprint(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func validationFingerprint(_ event: AntigravityEvent) -> String {
        let counts = event.usage.map { "\($0.uncachedInput),\($0.cachedInput),\($0.visibleOutput),\($0.reasoning)" } ?? "none"
        let calls = event.toolCalls.map(\.name).joined(separator: ",")
        return fingerprint("agy-anchor-v1|\(event.type)|\(event.stepIndex)|\(event.observedAtMilliseconds)|\(event.status ?? "")|\(event.model ?? "")|\(counts)|\(event.hasToolCalls)|\(calls)")
    }

    /// Re-read only the last recognized line's permitted metadata before accepting an append.
    private func anchorMatches(previous: FileCheckpoint, source: AntigravitySource) -> Bool {
        guard let offset = previous.validationLineOffset, let fingerprint = previous.validationFingerprint,
              offset >= 0, offset < previous.committedOffset,
              let handle = try? FileHandle(forReadingFrom: source.url) else { return false }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: UInt64(offset))
            var data = Data()
            let maximum = 8 * 1_024 * 1_024
            while data.count < maximum, let chunk = try handle.read(upToCount: min(64 * 1_024, maximum - data.count)), !chunk.isEmpty {
                if let newline = chunk.firstIndex(of: 0x0A) {
                    data.append(contentsOf: chunk[..<newline])
                    guard offset + Int64(data.count) + 1 <= previous.committedOffset,
                          let event = try decoder.decode(line: data) else { return false }
                    return Self.validationFingerprint(event) == fingerprint
                }
                data.append(chunk)
            }
        } catch { return false }
        return false
    }
}

private struct AntigravityImportContext {
    var state: SessionStateSnapshot
    var createdAt: Int64?
    var updatedAt: Int64?
    var lastRecordAt: Int64?
    var lastTokenAt: Int64?
    var model: String?
    var project: ProjectIdentity?
    var workspace: WorkspaceIdentity?
}

private struct AntigravityFileImportResult {
    let issue: ImportIssue?
    let file: FileCheckpoint
    let session: StoredSession
    let hasDashboardChanges: Bool
}

private struct AntigravityImportError: Error {
    let kind: ImportIssueKind
    let detail: String
}

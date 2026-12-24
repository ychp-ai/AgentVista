import CryptoKit
import Foundation

/// Synchronous single-rollout pipeline. The enclosing importer owns scheduling,
/// replay decisions and the shared writer. Checkpoint and events commit together.
struct CodexRolloutImporter {
    let store: UsageStore
    let reader: IncrementalJSONLReader
    let decoder: CodexEventDecoder
    let workspaces: CodexWorkspaceResolver

    func seedArchiveFacts(
        inventory: CodexSourceInventory,
        issues: inout [ImportIssue]
    ) -> [String: ThreadArchiveFact] {
        var facts: [String: ThreadArchiveFact] = [:]
        for record in inventory.threadIndex {
            facts[record.threadID] = ThreadArchiveFact(
                archived: record.archived,
                observedAtMilliseconds: record.updatedAtMilliseconds,
                hasFilesystemArchive: false
            )
        }
        for rollout in inventory.rollouts {
            let threadID: String?
            do {
                threadID = try store.fileCheckpoint(fileID: rollout.fileID)?.threadID
                    ?? rollout.thread?.threadID
            } catch {
                issues.append(.init(
                    kind: .store,
                    fileID: rollout.fileID,
                    detail: "checkpoint-read-failed"
                ))
                continue
            }
            guard let threadID else { continue }
            mergeArchiveFact(
                threadID: threadID,
                rollout: rollout,
                index: indexRecord(for: threadID, rollout: rollout, inventory: inventory),
                into: &facts
            )
        }
        return facts
    }

    private func mergeArchiveFact(
        threadID: String,
        rollout: RolloutFile,
        index: ThreadIndexRecord?,
        into facts: inout [String: ThreadArchiveFact]
    ) {
        let archived = rollout.isArchived || index?.archived == true
        let observedAt = max(
            rollout.modificationTimeMilliseconds,
            index?.updatedAtMilliseconds ?? rollout.modificationTimeMilliseconds
        )
        if let existing = facts[threadID] {
            facts[threadID] = ThreadArchiveFact(
                archived: existing.archived || archived,
                observedAtMilliseconds: max(existing.observedAtMilliseconds, observedAt),
                hasFilesystemArchive: existing.hasFilesystemArchive || rollout.isArchived
            )
        } else {
            facts[threadID] = ThreadArchiveFact(
                archived: archived,
                observedAtMilliseconds: observedAt,
                hasFilesystemArchive: rollout.isArchived
            )
        }
    }

    private func indexRecord(
        for threadID: String,
        rollout: RolloutFile,
        inventory: CodexSourceInventory
    ) -> ThreadIndexRecord? {
        if rollout.thread?.threadID == threadID { return rollout.thread }
        return inventory.threadIndex.first { $0.threadID == threadID }
    }

    func importRollout(
        _ rollout: RolloutFile,
        inventory: CodexSourceInventory,
        archiveFacts: inout [String: ThreadArchiveFact],
        forceRetry: Bool
    ) -> FileImportOutcome {
        let previousFile: FileCheckpoint?
        let storedSessions: [StoredSession]
        do {
            previousFile = try store.fileCheckpoint(fileID: rollout.fileID)
            storedSessions = try store.sessions()
        } catch {
            return .failed(.init(kind: .store, fileID: rollout.fileID, detail: "checkpoint-read-failed"))
        }

        let storedByThread = Dictionary(uniqueKeysWithValues: storedSessions.map { ($0.threadID, $0) })
        let recoveredThreadID = previousFile?.threadID ?? rollout.thread?.threadID
        let storedForThread = recoveredThreadID.flatMap { storedByThread[$0] }
        let archiveFact = recoveredThreadID.flatMap { archiveFacts[$0] }
        if !forceRetry && canSkip(
            rollout,
            previousFile: previousFile,
            storedSession: storedForThread,
            inventory: inventory,
            archiveFact: archiveFact
        ) {
            return .skipped
        }

        // Discovery snapshots the physical file size. Limit plain JSONL reads to that
        // boundary so concurrent appends cannot advance a checkpoint past its size.
        // Compressed offsets are decoded bytes and cannot use a physical boundary.
        let snapshotEndOffset = RolloutByteStream.isCompressed(rollout.url) ? nil : rollout.fileSize
        let readBatch: JSONLReadBatch
        do {
            readBatch = try reader.read(
                file: rollout.url,
                fromOffset: previousFile?.committedOffset ?? 0,
                throughOffset: snapshotEndOffset
            )
        } catch {
            return .failed(.init(kind: .read, fileID: rollout.fileID, detail: "read-failed"))
        }

        let now = currentMilliseconds()
        if readBatch.wasTruncated {
            let threadID = recoveredThreadID
            var checkpoints: [ThreadCheckpoint] = []
            if let threadID {
                do {
                    let previousThread = try store.threadCheckpoint(threadID: threadID)
                    checkpoints = [ThreadCheckpoint(
                        threadID: threadID,
                        currentModel: previousThread?.currentModel,
                        currentTurnID: previousThread?.currentTurnID,
                        currentPlan: previousThread?.currentPlan,
                        counters: nil,
                        counterSegment: (previousThread?.counterSegment ?? 0) + 1,
                        lastTokenAtMilliseconds: previousThread?.lastTokenAtMilliseconds,
                        currentWorkspace: previousThread?.currentWorkspace
                    )]
                } catch {
                    return .failed(.init(
                        kind: .store,
                        fileID: rollout.fileID,
                        detail: "checkpoint-read-failed"
                    ))
                }
            }
            let file = makeFileCheckpoint(
                rollout: rollout,
                threadID: threadID,
                committedOffset: 0,
                generation: (previousFile?.generation ?? 0) + 1,
                lastRecordAtMilliseconds: previousFile?.lastRecordAtMilliseconds,
                lastSuccessAtMilliseconds: now,
                formatStatus: "supported",
                lastError: nil,
                activityCommittedOffset: 0
            )
            do {
                try store.commit(ImportBatch(
                    file: file,
                    usageEvents: [],
                    quotaEvents: [],
                    stateEvents: [],
                    sessions: [],
                    threadCheckpoints: checkpoints
                ))
                return .processed(issue: nil)
            } catch {
                return .failed(.init(kind: .store, fileID: rollout.fileID, detail: "transaction-failed"))
            }
        }

        var context: ImportContext
        do {
            context = try makeContext(
                rollout: rollout,
                previousFile: previousFile,
                recoveredThreadID: recoveredThreadID,
                storedSession: storedForThread,
                storedByThread: storedByThread
            )
        } catch {
            return .failed(.init(
                kind: .store,
                fileID: rollout.fileID,
                detail: "checkpoint-read-failed"
            ))
        }
        var usageEvents: [StoredUsageEvent] = []
        var quotaEvents: [StoredQuotaEvent] = []
        var stateEvents: [StoredSessionStateEvent] = []
        var activityEvents: [StoredActivityEvent] = []
        var committedOffset = previousFile?.committedOffset ?? 0
        var activityCommittedOffset = previousFile?.activityCommittedOffset ?? 0
        var lineIssue: ImportIssue?

        let activityReadBatch: JSONLReadBatch?
        do {
            let initial = activityCommittedOffset == (previousFile?.committedOffset ?? 0)
                ? readBatch
                : try reader.read(file: rollout.url, fromOffset: activityCommittedOffset,
                                  throughOffset: snapshotEndOffset)
            activityReadBatch = initial.wasTruncated
                ? try reader.read(file: rollout.url, fromOffset: 0, throughOffset: snapshotEndOffset)
                : initial
        } catch {
            activityReadBatch = nil
        }

        if let activityReadBatch {
            var activityContext = ActivityImportContext(
                threadID: recoveredThreadID,
                source: storedForThread?.sourceKind ?? sourceKind(from: rollout.thread?.sourceRaw),
                turnID: storedForThread?.activeTurnID
            )
            for line in activityReadBatch.lines {
                if let event = try? decoder.decode(line: line.data) {
                    consumeActivity(
                        event,
                        lineOffset: line.endOffset,
                        rollout: rollout,
                        context: &activityContext,
                        activityEvents: &activityEvents
                    )
                }
            }
            activityCommittedOffset = activityReadBatch.committedOffset
        }

        for line in readBatch.lines {
            // Activity records have their own best-effort scanner and checkpoint. Keeping them
            // out of the usage decoder path ensures a future or malformed activity payload can
            // never prevent token, quota, or session history from advancing.
            let event: CodexDecodedEvent?
            do {
                event = try decoder.decodeForStatistics(line: line.data)
            } catch {
                lineIssue = .init(kind: .decode, fileID: rollout.fileID, detail: "malformed-event")
                break
            }

            guard let event else {
                committedOffset = line.endOffset
                continue
            }

            do {
                try consume(
                    event,
                    lineOffset: line.endOffset,
                    rollout: rollout,
                    storedByThread: storedByThread,
                    context: &context,
                    usageEvents: &usageEvents,
                    quotaEvents: &quotaEvents,
                    stateEvents: &stateEvents
                )
                committedOffset = line.endOffset
            } catch let issue as ImportContextIssue {
                lineIssue = .init(
                    kind: .unsupportedFormat,
                    fileID: rollout.fileID,
                    detail: issue.detail
                )
                break
            } catch {
                lineIssue = .init(kind: .store, fileID: rollout.fileID, detail: "checkpoint-read-failed")
                break
            }
        }

        if let threadID = context.threadID {
            mergeArchiveFact(
                threadID: threadID,
                rollout: rollout,
                index: indexRecord(for: threadID, rollout: rollout, inventory: inventory),
                into: &archiveFacts
            )
        }
        applyInventoryFacts(
            rollout: rollout,
            inventory: inventory,
            storedSession: context.threadID.flatMap { storedByThread[$0] },
            archiveFact: context.threadID.flatMap { archiveFacts[$0] },
            context: &context
        )

        var sessions: [StoredSession] = []
        var threadCheckpoints: [ThreadCheckpoint] = []
        if let threadID = context.threadID {
            sessions = [StoredSession(
                threadID: threadID,
                sourceKind: context.source,
                createdAtMilliseconds: context.createdAtMilliseconds,
                updatedAtMilliseconds: context.updatedAtMilliseconds,
                state: context.state ?? .empty(threadID: threadID),
                lastModel: context.model,
                lastPlan: context.lastPlan,
                sourceFileID: rollout.fileID
            )]
            threadCheckpoints = [ThreadCheckpoint(
                threadID: threadID,
                currentModel: context.model,
                currentTurnID: context.currentTurnID,
                currentPlan: context.currentPlan,
                counters: context.counters,
                counterSegment: context.counterSegment,
                lastTokenAtMilliseconds: context.lastTokenAtMilliseconds,
                currentWorkspace: context.workspace
            )]
        }

        let hadCompleteLine = !readBatch.lines.isEmpty
        let file = makeFileCheckpoint(
            rollout: rollout,
            threadID: context.threadID ?? recoveredThreadID,
            committedOffset: committedOffset,
            generation: previousFile?.generation ?? 0,
            lastRecordAtMilliseconds: hadCompleteLine || (lineIssue == nil && RolloutByteStream.isCompressed(rollout.url))
                ? rollout.modificationTimeMilliseconds
                : previousFile?.lastRecordAtMilliseconds,
            lastSuccessAtMilliseconds: lineIssue == nil ? now : previousFile?.lastSuccessAtMilliseconds,
            formatStatus: lineIssue == nil ? "supported" : "error",
            lastError: lineIssue?.detail,
            activityCommittedOffset: activityCommittedOffset,
            context: context
        )

        do {
            try store.commit(ImportBatch(
                file: file,
                usageEvents: usageEvents,
                quotaEvents: quotaEvents,
                stateEvents: stateEvents,
                activityEvents: activityEvents,
                sessions: sessions,
                threadCheckpoints: threadCheckpoints
            ))
            return .processed(issue: lineIssue)
        } catch {
            return .failed(.init(kind: .store, fileID: rollout.fileID, detail: "transaction-failed"))
        }
    }

    private func consume(
        _ event: CodexDecodedEvent,
        lineOffset: Int64,
        rollout: RolloutFile,
        storedByThread: [String: StoredSession],
        context: inout ImportContext,
        usageEvents: inout [StoredUsageEvent],
        quotaEvents: inout [StoredQuotaEvent],
        stateEvents: inout [StoredSessionStateEvent]
    ) throws {
        switch event {
        case .session(let metadata):
            if context.threadID != metadata.threadID {
                context = contextForSession(
                    metadata,
                    rollout: rollout,
                    storedSession: storedByThread[metadata.threadID]
                )
            }
            context.threadID = metadata.threadID
            context.source = metadata.source
            if let project = workspaces.resolvedProject(from: metadata) { context.project = project }

        case .turn(let turn):
            guard context.threadID != nil else { throw ImportContextIssue.missingThread }
            context.currentTurnID = turn.turnID
            context.model = turn.model
            context.workspace = workspaces.resolvedWorkspace(
                rootPaths: turn.workspaceRootPaths,
                project: context.project
            ) ?? turn.workspace.map(workspaces.catalogIdentity)
                ?? WorkspaceIdentity.inferFromProject(context.project)
                ?? .unknown

        case .token(let snapshot):
            guard let threadID = context.threadID else { throw ImportContextIssue.missingThread }
            let counters = snapshot.counters
            let effectivePlan: PlanResolution
            if let raw = snapshot.planRaw {
                let resolved = PlanResolver.resolve(rawValue: raw)
                if !resolved.isInferred { context.currentPlan = resolved }
                effectivePlan = resolved.isInferred ? (context.currentPlan ?? resolved) : resolved
            } else {
                effectivePlan = context.currentPlan ?? PlanResolver.resolve(rawValue: nil)
            }
            context.lastPlan = effectivePlan.kind

            if let counters {
                let previous = context.counters ?? TokenCounters(
                    input: 0,
                    cachedInput: 0,
                    output: 0,
                    reasoning: 0
                )
                if context.counters != nil, countersRolledBack(from: previous, to: counters) {
                    context.counterSegment += 1
                }
                if let delta = UsageAccumulator.delta(previous: previous, current: counters) {
                    usageEvents.append(StoredUsageEvent(
                        fingerprint: UsageEventIdentity.fingerprint(
                            threadID: threadID,
                            segment: context.counterSegment,
                            counters: counters
                        ),
                        observedAtMilliseconds: snapshot.observedAtMilliseconds,
                        threadID: threadID,
                        turnID: context.currentTurnID,
                        sourceKind: context.source,
                        model: context.model ?? rollout.thread?.model ?? "Unknown Model",
                        plan: effectivePlan,
                        usage: delta,
                        sourceFileID: rollout.fileID,
                        sourceOffset: lineOffset,
                        project: context.project ?? .unknown,
                        workspace: context.workspace
                            ?? WorkspaceIdentity.inferFromProject(context.project)
                            ?? .unknown
                    ))
                }
                context.counters = counters
                context.lastTokenAtMilliseconds = snapshot.observedAtMilliseconds
            }

            for raw in snapshot.quotas {
                guard let observation = QuotaNormalizer.normalize(
                    [raw],
                    plan: effectivePlan,
                    observedAtMilliseconds: snapshot.observedAtMilliseconds
                ).first else { continue }
                quotaEvents.append(StoredQuotaEvent(
                    fingerprint: fingerprint(canonicalQuota(
                        threadID: threadID,
                        observedAtMilliseconds: snapshot.observedAtMilliseconds,
                        window: raw
                    )),
                    threadID: threadID,
                    observation: observation,
                    sourceKind: context.source
                ))
            }

        case .lifecycle(let lifecycle):
            guard let threadID = context.threadID else { throw ImportContextIssue.missingThread }
            if let turnID = lifecycle.turnID {
                context.currentTurnID = turnID
            }
            let canonical = canonicalState(threadID: threadID, event: lifecycle)
            let eventKey = fingerprint(canonical)
            context.state = SessionStateReducer.reduce(
                current: context.state ?? .empty(threadID: threadID),
                event: lifecycle,
                eventKey: eventKey
            )
            stateEvents.append(StoredSessionStateEvent(
                fingerprint: eventKey,
                threadID: threadID,
                turnID: lifecycle.turnID,
                observedAtMilliseconds: lifecycle.observedAtMilliseconds,
                kind: lifecycle.kind,
                sourceFileID: rollout.fileID,
                sourceOffset: lineOffset
            ))

        case .activity:
            break
        }
    }

    private func consumeActivity(
        _ event: CodexDecodedEvent,
        lineOffset: Int64,
        rollout: RolloutFile,
        context: inout ActivityImportContext,
        activityEvents: inout [StoredActivityEvent]
    ) {
        switch event {
        case .session(let metadata):
            context.threadID = metadata.threadID
            context.source = metadata.source

        case .turn(let turn):
            context.turnID = turn.turnID

        case .lifecycle(let lifecycle):
            switch lifecycle.kind {
            case .started:
                context.turnID = lifecycle.turnID ?? context.turnID
            case .completed, .interrupted:
                if lifecycle.turnID == nil || lifecycle.turnID == context.turnID {
                    context.turnID = nil
                }
            case .rolledBack:
                break
            }

        case .activity(let snapshot):
            guard let threadID = context.threadID else { return }
            let callKey = snapshot.callID ?? "offset-\(lineOffset)"
            for (index, name) in snapshot.toolNames.enumerated() where !name.isEmpty {
                let canonical = "activity|tool|\(threadID)|\(snapshot.observedAtMilliseconds)|\(callKey)|\(name)|\(index)"
                activityEvents.append(StoredActivityEvent(
                    fingerprint: fingerprint(canonical),
                    observedAtMilliseconds: snapshot.observedAtMilliseconds,
                    threadID: threadID,
                    turnID: context.turnID,
                    kind: .tool,
                    name: name,
                    sourceKind: context.source,
                    sourceFileID: rollout.fileID,
                    sourceOffset: lineOffset
                ))
            }

            let turnKey = context.turnID ?? "offset-\(lineOffset)"
            for name in snapshot.skillNames where !name.isEmpty {
                let canonical = "activity|skill|\(threadID)|\(turnKey)|\(name)"
                activityEvents.append(StoredActivityEvent(
                    fingerprint: fingerprint(canonical),
                    observedAtMilliseconds: snapshot.observedAtMilliseconds,
                    threadID: threadID,
                    turnID: context.turnID,
                    kind: .skill,
                    name: name,
                    sourceKind: context.source,
                    sourceFileID: rollout.fileID,
                    sourceOffset: lineOffset
                ))
            }

        case .token:
            break
        }
    }

    private func contextForSession(
        _ metadata: SessionMetadata,
        rollout: RolloutFile,
        storedSession: StoredSession?
    ) -> ImportContext {
        let matchingIndex = rollout.thread?.threadID == metadata.threadID ? rollout.thread : nil
        return ImportContext(
            threadID: metadata.threadID,
            source: metadata.source,
            model: matchingIndex?.model ?? storedSession?.lastModel,
            currentTurnID: storedSession?.activeTurnID,
            currentPlan: nil,
            lastPlan: storedSession?.lastPlan,
            counters: nil,
            counterSegment: 0,
            lastTokenAtMilliseconds: nil,
            project: metadata.project,
            workspace: nil,
            state: storedSession?.state ?? .empty(threadID: metadata.threadID),
            createdAtMilliseconds: matchingIndex?.createdAtMilliseconds ?? storedSession?.createdAtMilliseconds,
            updatedAtMilliseconds: matchingIndex?.updatedAtMilliseconds ?? storedSession?.updatedAtMilliseconds
        )
    }

    private func makeContext(
        rollout: RolloutFile,
        previousFile: FileCheckpoint?,
        recoveredThreadID: String?,
        storedSession: StoredSession?,
        storedByThread: [String: StoredSession]
    ) throws -> ImportContext {
        let threadID = recoveredThreadID ?? rollout.thread?.threadID
        let session = threadID.flatMap { storedByThread[$0] } ?? storedSession
        return ImportContext(
            threadID: threadID,
            source: session?.sourceKind ?? sourceKind(from: rollout.thread?.sourceRaw),
            model: previousFile?.currentModel ?? session?.lastModel ?? rollout.thread?.model,
            currentTurnID: previousFile?.currentTurnID ?? session?.activeTurnID,
            currentPlan: previousFile?.currentPlan,
            lastPlan: previousFile?.currentPlan?.kind ?? session?.lastPlan,
            counters: previousFile?.counters,
            counterSegment: previousFile?.counterSegment ?? 0,
            lastTokenAtMilliseconds: previousFile?.lastTokenAtMilliseconds,
            project: previousFile?.project,
            workspace: previousFile?.workspace,
            state: session?.state ?? threadID.map(SessionStateSnapshot.empty(threadID:)),
            createdAtMilliseconds: rollout.thread?.createdAtMilliseconds ?? session?.createdAtMilliseconds,
            updatedAtMilliseconds: rollout.thread?.updatedAtMilliseconds ?? session?.updatedAtMilliseconds
        )
    }

    private func applyInventoryFacts(
        rollout: RolloutFile,
        inventory: CodexSourceInventory,
        storedSession: StoredSession?,
        archiveFact: ThreadArchiveFact?,
        context: inout ImportContext
    ) {
        guard let threadID = context.threadID else { return }
        let index = indexRecord(for: threadID, rollout: rollout, inventory: inventory)
        var state = context.state ?? storedSession?.state ?? .empty(threadID: threadID)
        if let archiveFact {
            let observedAt = archiveFact.hasFilesystemArchive
                ? max(
                    archiveFact.observedAtMilliseconds,
                    state.archiveObservedAtMilliseconds ?? archiveFact.observedAtMilliseconds
                )
                : archiveFact.observedAtMilliseconds
            state = SessionStateReducer.setArchived(
                current: state,
                archived: archiveFact.archived,
                observedAtMilliseconds: observedAt
            )
        }
        if let childEdgeStatus = index?.childEdgeStatus {
            state = SessionStateReducer.setChildEdgeStatus(current: state, status: childEdgeStatus)
        }
        context.state = state
        context.createdAtMilliseconds = index?.createdAtMilliseconds ?? context.createdAtMilliseconds
        context.updatedAtMilliseconds = index?.updatedAtMilliseconds ?? context.updatedAtMilliseconds
        if context.model == nil { context.model = index?.model }
    }

    private func canSkip(
        _ rollout: RolloutFile,
        previousFile: FileCheckpoint?,
        storedSession: StoredSession?,
        inventory: CodexSourceInventory,
        archiveFact: ThreadArchiveFact?
    ) -> Bool {
        guard let previousFile,
              previousFile.fileSize == rollout.fileSize,
              previousFile.path == rollout.url.path,
              previousFile.formatStatus == "supported",
              let storedSession else {
            return false
        }
        if RolloutByteStream.isCompressed(rollout.url) {
            // Physical compressed size cannot be compared with decoded byte offsets.
            // Successful scanners have consumed the validated stream through its last newline.
            guard previousFile.lastRecordAtMilliseconds == rollout.modificationTimeMilliseconds,
                  previousFile.committedOffset == previousFile.activityCommittedOffset else { return false }
        } else {
            guard previousFile.committedOffset == rollout.fileSize,
                  previousFile.activityCommittedOffset == rollout.fileSize else { return false }
        }
        let index = indexRecord(for: storedSession.threadID, rollout: rollout, inventory: inventory)
        if let archiveFact {
            let desiredArchive: SessionArchiveState = archiveFact.archived ? .archived : .active
            guard storedSession.archive == desiredArchive,
                  let observed = storedSession.state.archiveObservedAtMilliseconds,
                  observed >= archiveFact.observedAtMilliseconds else {
                return false
            }
        }
        if let explicitStatus = index?.childEdgeStatus {
            return storedSession.childEdgeStatus == explicitStatus
        }
        return true
    }

    private func makeFileCheckpoint(
        rollout: RolloutFile,
        threadID: String?,
        committedOffset: Int64,
        generation: Int64,
        lastRecordAtMilliseconds: Int64?,
        lastSuccessAtMilliseconds: Int64?,
        formatStatus: String,
        lastError: String?,
        activityCommittedOffset: Int64 = 0,
        context: ImportContext? = nil
    ) -> FileCheckpoint {
        FileCheckpoint(
            fileID: rollout.fileID,
            deviceID: Int64(bitPattern: rollout.deviceID),
            inode: Int64(bitPattern: rollout.inode),
            path: rollout.url.path,
            fileSize: rollout.fileSize,
            committedOffset: committedOffset,
            generation: generation,
            threadID: threadID,
            lastRecordAtMilliseconds: lastRecordAtMilliseconds,
            lastSuccessAtMilliseconds: lastSuccessAtMilliseconds,
            formatStatus: formatStatus,
            lastError: lastError,
            currentModel: context?.model,
            currentTurnID: context?.currentTurnID,
            currentPlan: context?.currentPlan,
            counters: context?.counters,
            counterSegment: context?.counterSegment ?? 0,
            lastTokenAtMilliseconds: context?.lastTokenAtMilliseconds,
            activityCommittedOffset: activityCommittedOffset,
            project: context?.project,
            workspace: context?.workspace
        )
    }

    private func sourceKind(from raw: String?) -> UsageSourceKind {
        raw == "cli" ? .cli : .unknown
    }

    // Only Codex's dated, per-task visualization output roots are auxiliary.
    // UUID-named business directories and real multi-root projects remain intact.
    private func countersRolledBack(from previous: TokenCounters, to current: TokenCounters) -> Bool {
        current.input < previous.input
            || current.cachedInput < previous.cachedInput
            || current.output < previous.output
            || current.reasoning < previous.reasoning
    }

    private func canonicalQuota(
        threadID: String,
        observedAtMilliseconds: Int64,
        window: RawQuotaWindow
    ) -> String {
        "quota|\(threadID)|\(observedAtMilliseconds)|\(window.windowMinutes)|\(window.usedPercent)|\(window.resetsAtSeconds.map(String.init) ?? "nil")"
    }

    private func canonicalState(threadID: String, event: SessionLifecycleEvent) -> String {
        "state|\(threadID)|\(event.observedAtMilliseconds)|\(event.kind.rawValue)|\(event.turnID ?? "")"
    }

    private func fingerprint(_ canonical: String) -> String {
        SHA256.hash(data: Data(canonical.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func currentMilliseconds() -> Int64 {
        Int64((Date().timeIntervalSince1970 * 1_000).rounded())
    }
}

private struct ImportContext {
    var threadID: String?
    var source: UsageSourceKind
    var model: String?
    var currentTurnID: String?
    var currentPlan: PlanResolution?
    var lastPlan: PlanKind?
    var counters: TokenCounters?
    var counterSegment: Int64
    var lastTokenAtMilliseconds: Int64?
    var project: ProjectIdentity?
    var workspace: WorkspaceIdentity?
    var state: SessionStateSnapshot?
    var createdAtMilliseconds: Int64?
    var updatedAtMilliseconds: Int64?
}

private struct ActivityImportContext {
    var threadID: String?
    var source: UsageSourceKind
    var turnID: String?
}

struct ThreadArchiveFact {
    let archived: Bool
    let observedAtMilliseconds: Int64
    let hasFilesystemArchive: Bool
}

enum FileImportOutcome {
    case processed(issue: ImportIssue?)
    case skipped
    case failed(ImportIssue)
}

private enum ImportContextIssue: Error {
    case missingThread

    var detail: String { "missing-thread-context" }
}

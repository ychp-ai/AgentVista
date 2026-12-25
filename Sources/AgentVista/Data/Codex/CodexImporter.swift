import Foundation

actor CodexImporter {
    private let rootURL: URL
    private let store: UsageStore
    private let discovery: CodexSourceDiscovery
    private let calendar: Calendar
    private let workspaces: CodexWorkspaceResolver
    private let bindingRepair: CodexWorkspaceBindingRepair
    private let rolloutImporter: CodexRolloutImporter
    private var forkUsageDeduplicator = ForkUsageDeduplicator()
    private var historicalRetryCursor = 0
    private static let historicalRetriesPerRefresh = 8

    init(
        rootURL: URL,
        store: UsageStore,
        discovery: CodexSourceDiscovery = CodexSourceDiscovery(),
        reader: IncrementalJSONLReader = IncrementalJSONLReader(),
        decoder: CodexEventDecoder = CodexEventDecoder(),
        repositoryResolver: any RepositoryIdentityResolving = CodexMetadataRepositoryIdentityResolver(),
        calendar: Calendar = .current
    ) {
        self.rootURL = rootURL
        self.store = store
        self.discovery = discovery
        let workspaces = CodexWorkspaceResolver(rootURL: rootURL, repositoryResolver: repositoryResolver)
        self.workspaces = workspaces
        bindingRepair = CodexWorkspaceBindingRepair(store: store, reader: reader, workspaces: workspaces)
        rolloutImporter = CodexRolloutImporter(store: store, reader: reader, decoder: decoder, workspaces: workspaces)
        self.calendar = calendar
    }

    func rebuildFromLocalData(
        progress: ImportProgressHandler? = nil
    ) async -> ImportResult {
        await progress?(.resetting)
        guard !Task.isCancelled else { return .cancelled(scope: .history) }
        forkUsageDeduplicator = ForkUsageDeduplicator()
        workspaces.reset()
        bindingRepair.reset()
        do {
            try store.resetImportedData(provider: .codex)
        } catch {
            return ImportResult(
                scope: .history,
                processedFileCount: 0,
                skippedFileCount: 0,
                issues: [.init(kind: .store, fileID: nil, detail: "data-reset-failed")],
                indexHealth: .degraded("data reset failed"),
                discoveredFileIDs: nil
            )
        }
        return await refresh(scope: .history, progress: progress)
    }

    func refresh(
        scope: ImportScope,
        progress: ImportProgressHandler? = nil,
        beforeReset: (@Sendable () async throws -> Void)? = nil
    ) async -> ImportResult {
        await progress?(.discovering)
        guard !Task.isCancelled else { return .cancelled(scope: scope) }
        let inventory: CodexSourceInventory
        do {
            inventory = try discovery.discover(rootURL: rootURL)
        } catch {
            return ImportResult(
                scope: scope,
                processedFileCount: 0,
                skippedFileCount: 0,
                issues: [.init(kind: .discovery, fileID: nil, detail: "discovery-failed")],
                indexHealth: .degraded("discovery failed"),
                discoveredFileIDs: nil
            )
        }

        do {
            let configurations = try workspaces.synchronize(inventory, in: store)
            try bindingRepair.repair(inventory.rollouts, configurations: configurations)
        } catch {
            return ImportResult(
                scope: scope,
                processedFileCount: 0,
                skippedFileCount: 0,
                issues: [.init(kind: .store, fileID: nil, detail: "workspace-catalog-failed")],
                indexHealth: inventory.indexHealth,
                discoveredFileIDs: inventory.rollouts.map(\.fileID)
            )
        }

        var issues: [ImportIssue] = []
        if case .degraded = inventory.indexHealth {
            issues.append(.init(kind: .index, fileID: nil, detail: "index-degraded"))
        }

        let selected: [RolloutFile]
        let checkpoints: [String: FileCheckpoint]
        let retryFileIDs: Set<String>
        do {
            retryFileIDs = try store.degradedCodexFileIDs()
            checkpoints = try store.fileCheckpoints(fileIDs: inventory.rollouts.map(\.fileID))
            let replacements = try inventory.rollouts.filter { file in
                guard let previous = checkpoints[file.fileID] else { return false }
                return try rolloutImporter.requiresReplay(file, after: previous)
            }
            if !replacements.isEmpty {
                try await beforeReset?()
                try Task.checkCancellation()
                return replay(inventory, replacing: Set(replacements.map(\.fileID)), checkpoints: checkpoints,
                              scope: scope, issues: issues)
            }
            selected = selectedRollouts(from: inventory.rollouts, scope: scope, retryFileIDs: retryFileIDs)
        } catch {
            return ImportResult(
                scope: scope,
                processedFileCount: 0,
                skippedFileCount: 0,
                issues: [.init(kind: .store, fileID: nil, detail: "checkpoint-reset-failed")],
                indexHealth: inventory.indexHealth,
                discoveredFileIDs: inventory.rollouts.map(\.fileID)
            )
        }
        var processed = 0
        var skipped = inventory.rollouts.count - selected.count
        var successfullyProcessedFileIDs: [String] = []
        var completed = 0
        await progress?(.importing(completed: completed, total: selected.count))
        guard !Task.isCancelled else { return .cancelled(scope: scope) }
        var archiveFacts = rolloutImporter.seedArchiveFacts(inventory: inventory, checkpoints: checkpoints)
        var forkFiles: Set<String>?
        for rollout in selected {
            if Task.isCancelled { break }
            switch rolloutImporter.importRollout(
                rollout,
                inventory: inventory,
                previousFile: checkpoints[rollout.fileID],
                archiveFacts: &archiveFacts,
                forceRetry: retryFileIDs.contains(rollout.fileID),
                commit: { batch in
                    if forkFiles == nil, !batch.usageEvents.isEmpty {
                        forkFiles = try forkUsageDeduplicator.filesNeedingReconciliation(
                            in: inventory.rollouts, checkpoints: checkpoints
                        )
                    }
                    if forkFiles?.contains(batch.file.fileID) == true, !batch.usageEvents.isEmpty {
                        try store.commitPendingFork(batch)
                    } else {
                        try store.commit(batch)
                    }
                }
            ) {
            case .processed(let issue):
                processed += 1
                if let issue {
                    issues.append(issue)
                } else {
                    successfullyProcessedFileIDs.append(rollout.fileID)
                }
            case .cancelled:
                return .cancelled(scope: scope, processed: processed, skipped: skipped)
            case .skipped:
                skipped += 1
            case .failed(let issue):
                issues.append(issue)
            }
            completed += 1
            await progress?(.importing(completed: completed, total: selected.count))
        }

        do {
            try forkUsageDeduplicator.reconcile(in: inventory.rollouts, store: store)
        } catch is CancellationError {
            return .cancelled(scope: scope, processed: processed, skipped: skipped)
        } catch {
            issues.append(error as? ImportIssue ?? .init(kind: .store, fileID: nil, detail: "fork-usage-reconciliation-failed"))
        }

        return ImportResult(
            scope: scope,
            processedFileCount: processed,
            skippedFileCount: skipped,
            issues: issues,
            indexHealth: inventory.indexHealth,
            discoveredFileIDs: inventory.rollouts.map(\.fileID),
            successfullyProcessedFileIDs: successfullyProcessedFileIDs
        )
    }

    private func selectedRollouts(
        from rollouts: [RolloutFile], scope: ImportScope, retryFileIDs: Set<String>
    ) -> [RolloutFile] {
        let sorted = rollouts.sorted {
            if $0.modificationTimeMilliseconds != $1.modificationTimeMilliseconds {
                return $0.modificationTimeMilliseconds > $1.modificationTimeMilliseconds
            }
            return $0.fileID < $1.fileID
        }
        guard scope == .foreground, !sorted.isEmpty else { return sorted }

        let startOfDay = calendar.startOfDay(for: Date())
        let startMilliseconds = Int64((startOfDay.timeIntervalSince1970 * 1_000).rounded())
        let newestFileID = sorted[0].fileID
        let regularIDs = Set(sorted.lazy.filter {
            $0.modificationTimeMilliseconds >= startMilliseconds || $0.fileID == newestFileID
        }.map(\.fileID))
        let historicalRetries = sorted.filter {
            retryFileIDs.contains($0.fileID) && !regularIDs.contains($0.fileID)
        }
        var selectedRetries: Set<String> = []
        if !historicalRetries.isEmpty {
            let start = historicalRetryCursor % historicalRetries.count
            let count = min(Self.historicalRetriesPerRefresh, historicalRetries.count)
            for offset in 0..<count {
                selectedRetries.insert(historicalRetries[(start + offset) % historicalRetries.count].fileID)
            }
            historicalRetryCursor = (start + count) % historicalRetries.count
        }
        return sorted.filter {
            regularIDs.contains($0.fileID) || selectedRetries.contains($0.fileID)
        }
    }

    private func replay(
        _ inventory: CodexSourceInventory, replacing fileIDs: Set<String>,
        checkpoints: [String: FileCheckpoint], scope: ImportScope, issues: [ImportIssue]
    ) -> ImportResult {
        let selected = selectedRollouts(from: inventory.rollouts, scope: .history, retryFileIDs: [])
        var processed: [String] = []
        var issues = issues
        var forks = ForkUsageDeduplicator()
        do {
            // Pending sources and their old thread IDs must still be visible
            // when validating an archive move, before resetting checkpoints.
            let copies = try forks.checkedCopies(in: inventory.rollouts, store: store)
            try store.replayCodex { commit in
                var facts = rolloutImporter.seedArchiveFacts(inventory: inventory, checkpoints: [:])
                for file in selected {
                    try Task.checkCancellation()
                    let outcome = rolloutImporter.importRollout(
                        file, inventory: inventory, previousFile: nil, archiveFacts: &facts,
                        forceRetry: true, commit: commit
                    )
                    switch outcome {
                    case .cancelled: throw CancellationError()
                    case .failed(let issue), .processed(.some(let issue)): throw issue
                    case .skipped: throw ImportIssue(kind: .store, fileID: file.fileID, detail: "replay-skipped")
                    case .processed(nil): break
                    }
                    if fileIDs.contains(file.fileID) {
                        guard let next = try store.fileCheckpoint(fileID: file.fileID),
                              next.committedOffset > 0, next.threadID != nil,
                              RolloutByteStream.isCompressed(file.url) || next.committedOffset == file.fileSize,
                              checkpoints[file.fileID]?.counters == nil || next.counters != nil else {
                            throw ImportIssue(kind: .decode, fileID: file.fileID, detail: "replacement-incomplete")
                        }
                    }
                    processed.append(file.fileID)
                }
                for file in selected where fileIDs.contains(file.fileID) {
                    try discovery.revalidate(file)
                }
                return copies
            }
            bindingRepair.reset()
            forkUsageDeduplicator = forks
        } catch is CancellationError {
            return .cancelled(scope: scope)
        } catch {
            processed.removeAll()
            issues.append(error as? ImportIssue ?? .init(kind: .store, fileID: nil, detail: "replay-failed"))
        }
        return ImportResult(
            scope: scope, processedFileCount: processed.count, skippedFileCount: 0, issues: issues,
            indexHealth: inventory.indexHealth, discoveredFileIDs: inventory.rollouts.map(\.fileID),
            successfullyProcessedFileIDs: processed
        )
    }
}

private extension ImportResult {
    // Committed files survive interruption. The next scan must still reconcile
    // forks even when every checkpoint can be skipped.
    static func cancelled(scope: ImportScope, processed: Int = 0, skipped: Int = 0) -> Self {
        ImportResult(
            scope: scope, processedFileCount: processed, skippedFileCount: skipped,
            issues: [.init(kind: .read, fileID: nil, detail: "import-cancelled")],
            indexHealth: .missing, discoveredFileIDs: nil
        )
    }
}

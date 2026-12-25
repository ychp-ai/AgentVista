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
        var checkpoints: [String: FileCheckpoint]
        let retryFileIDs: Set<String>
        do {
            retryFileIDs = try store.degradedCodexFileIDs()
            checkpoints = try store.fileCheckpoints(fileIDs: inventory.rollouts.map(\.fileID))
            if importedDataRequiresRebuild(for: inventory.rollouts, checkpoints: checkpoints) {
                try await beforeReset?()
                try Task.checkCancellation()
                try store.resetImportedData(provider: .codex)
                checkpoints.removeAll()
                bindingRepair.reset()
                forkUsageDeduplicator = ForkUsageDeduplicator()
                selected = selectedRollouts(from: inventory.rollouts, scope: .history, retryFileIDs: retryFileIDs)
            } else {
                selected = selectedRollouts(from: inventory.rollouts, scope: scope, retryFileIDs: retryFileIDs)
            }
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
        for rollout in selected {
            if Task.isCancelled { break }
            switch rolloutImporter.importRollout(
                rollout,
                inventory: inventory,
                previousFile: checkpoints[rollout.fileID],
                archiveFacts: &archiveFacts,
                forceRetry: retryFileIDs.contains(rollout.fileID)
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
            try Task.checkCancellation()
            let copies = try forkUsageDeduplicator.copiedFingerprints(in: inventory.rollouts) { fileID in
                issues.append(.init(kind: .read, fileID: fileID, detail: "fork-header-read-failed"))
            }
            try Task.checkCancellation()
            try store.removeCopiedUsageEvents(copies)
        } catch is CancellationError {
            return .cancelled(scope: scope, processed: processed, skipped: skipped)
        } catch {
            issues.append(.init(kind: .store, fileID: nil, detail: "fork-usage-reconciliation-failed"))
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

    private func importedDataRequiresRebuild(
        for rollouts: [RolloutFile], checkpoints: [String: FileCheckpoint]
    ) -> Bool {
        for rollout in rollouts {
            guard let checkpoint = checkpoints[rollout.fileID] else { continue }
            if checkpoint.path != rollout.url.path
                || UInt64(bitPattern: checkpoint.deviceID) != rollout.deviceID
                || UInt64(bitPattern: checkpoint.inode) != rollout.inode
                || (RolloutByteStream.isCompressed(rollout.url)
                    ? checkpoint.fileSize != rollout.fileSize
                        || checkpoint.lastRecordAtMilliseconds != rollout.modificationTimeMilliseconds
                    : checkpoint.committedOffset > rollout.fileSize) {
                return true
            }
        }
        return false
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

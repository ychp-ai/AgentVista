import Foundation

actor LiveDashboardDataClient: DashboardDataClient {
    private var sourceStatus = DashboardSourceStatus()
    private let writer: UsageStore
    private let sources: UsageSources
    private let codex: CodexUsageSource
    /// Antigravity stays concrete: its plan inference is an Antigravity-only result type.
    private let quotaSource: AntigravityQuotaSource
    /// Every in-memory quota source, including Antigravity, refreshed on the shared cadence.
    private let quotaSources: [SubscriptionService: any QuotaObservingSource]
    private let glm: AccountObservationSource<[QuotaSnapshot]>?
    private let deepSeek: AccountObservationSource<DeepSeekBalance>?
    private let reader: DashboardReader
    private let now: @Sendable () -> Date
    private let fixedCalendar: Calendar?
    private nonisolated var calendar: Calendar { fixedCalendar ?? .current }
    nonisolated var displayDate: Date { now() }
    private let usageCalendar: Calendar
    private let firstSubscriptionDate: @Sendable () -> Date?
    private let beforeQuery: @Sendable () async -> Void
    private let analyze: DashboardReadSnapshot.Analysis
    // Take a slot before materializing rows. A queued aggregate waits for its
    // predecessor's analysis, leaving the next read available to a channel.
    // Acquisition order: writer (imports only), aggregate and/or channel, reader.
    private enum Resource { case writer, aggregate, channel, reader }
    // A projection can wait behind a channel query. A later import, new
    // metadata read or quota refresh invalidates its captured inputs.
    private var projectionVersion: UInt64 = 0
    private var lastAggregateEnabledProviders: Set<UsageProvider>?
    private var writerHasExclusiveAccess = false
    private var waiters: [Resource: [OperationWaiter]] = [:]

    init(
        codexRootURL: URL,
        databaseURL: URL,
        now: @escaping @Sendable () -> Date = Date.init,
        calendar: Calendar? = nil,
        usageCalendar: Calendar = UsageCalendar.utc,
        firstSubscriptionDate: @escaping @Sendable () -> Date? = { nil },
        antigravityRoots: AntigravitySourceRoots? = nil,
        antigravityPreferences: @escaping @Sendable () -> AntigravityPreferences = {
            AntigravityPreferences(isCollectionEnabled: false)
        },
        antigravityCLIInstalled: (@Sendable () -> Bool)? = nil,
        antigravityQuotaFetcher: (@Sendable (Date, Calendar) async -> AntigravityCLIQuotaObservation?)? = nil,
        antigravityModelFetcher: (@Sendable (Date) async -> AntigravityCLIModelObservation?)? = nil,
        modelUsageHome: URL? = nil,
        modelUsageEnabled: @escaping @Sendable (AccountService) -> Bool = { $0.collectsUsage() },
        glm: AccountObservationSource<[QuotaSnapshot]>? = nil,
        deepSeek: AccountObservationSource<DeepSeekBalance>? = nil,
        beforeImport: @escaping @Sendable (ImportScope) async -> Void = { _ in },
        beforeQuery: @escaping @Sendable () async -> Void = {},
        analyze: @escaping DashboardReadSnapshot.Analysis = { try $0.snapshot() }
    ) throws {
        try FileManager.default.createDirectory(
            at: databaseURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let store = try UsageStore(databaseURL: databaseURL)
        writer = store
        reader = try DashboardReader(databaseURL: databaseURL)
        var registered: [any UsageDataSource] = []
        if let antigravityRoots {
            registered.append(AntigravityUsageSource(
                importer: AntigravityImporter(roots: antigravityRoots, store: store),
                preferences: antigravityPreferences, now: now
            ))
        }
        codex = CodexUsageSource(
            rootURL: codexRootURL, store: store, calendar: calendar ?? .autoupdatingCurrent,
            beforeImport: beforeImport
        )
        registered.append(codex)
        if let modelUsageHome {
            let importer = LocalModelUsageImporter(home: modelUsageHome, store: store, now: now)
            for service in [AccountService.glm, .deepSeek] {
                registered.append(LocalModelUsageSource(service: service, importer: importer, enabled: modelUsageEnabled))
            }
        }
        sources = UsageSources(registered)
        quotaSource = AntigravityQuotaSource(
            roots: antigravityRoots, calendar: calendar ?? .autoupdatingCurrent, now: now,
            preferences: antigravityPreferences, cliInstalled: antigravityCLIInstalled, quotaFetcher: antigravityQuotaFetcher,
            modelFetcher: antigravityModelFetcher
        )
        var observing: [SubscriptionService: any QuotaObservingSource] = [.antigravity: quotaSource]
        self.glm = glm
        self.deepSeek = deepSeek
        observing[.glm] = glm
        observing[.deepSeek] = deepSeek
        quotaSources = observing
        self.now = now
        fixedCalendar = calendar
        self.usageCalendar = usageCalendar
        self.firstSubscriptionDate = firstSubscriptionDate
        self.beforeQuery = beforeQuery
        self.analyze = analyze
    }

    nonisolated var cacheContext: DashboardCacheContext {
        DashboardCacheContext(
            now: now(), calendar: calendar, usageCalendar: usageCalendar, firstSubscriptionDate: firstSubscriptionDate()
        )
    }

    func loadInitial() async throws -> InitialDashboardData {
        try await load(channel: .all, prewarm: true)
    }

    func loadCached() async throws -> DashboardDataResult {
        try await loadCached(channel: .all)
    }

    func loadCached(channel: UsageChannel) async throws -> DashboardDataResult {
        try await load(channel: channel).aggregate
    }

    private func load(
        channel: UsageChannel, prewarm: Bool = false
    ) async throws -> InitialDashboardData {
        do {
            return try await readCommitted(channel: channel, prewarm: prewarm)
        } catch LiveDashboardDataError.pendingForkReconciliation {
            // Drop the read slot before waiting for the current writer. Only
            // startup may resume an interrupted import. Cached reads stay read-only.
            try await awaitReconciliation(resume: prewarm)
            return try await readCommitted(channel: channel, prewarm: prewarm)
        }
    }

    private func awaitReconciliation(resume: Bool) async throws {
        try await acquire(.writer)
        defer { finishWrite() }
        guard try writer.hasPendingForkReconciliation() else { return }
        guard resume else { throw LiveDashboardDataError.pendingForkReconciliation }
        projectionVersion &+= 1
        if let result = try await codex.run(.refresh(.history, beforeReset: {
            try await self.reserveForReset()
        }), earlyOnly: false) {
            try Task.checkCancellation()
            try sourceStatus.record([.codex: result], refreshedAt: nil, in: writer)
        }
    }

    private func readCommitted(channel: UsageChannel, prewarm: Bool) async throws -> InitialDashboardData {
        let slot: Resource = channel == .all ? .aggregate : .channel
        try await acquire(slot)
        defer { release(slot) }
        if channel == .all { projectionVersion &+= 1 }
        let input = try await prepare(channel: channel)
        let result = try await input.result(prewarm: prewarm, importResults: [:], analyze: analyze)
        if channel == .all { lastAggregateEnabledProviders = input.enabledProviders }
        return result
    }

    private var enabledProviders: Set<UsageProvider> {
        Set(UsageProvider.allCases.filter(sources.isEnabled))
    }

    func refreshEarlySources(scope: ImportScope) async throws -> DashboardDataResult? {
        try await beginWrite()
        defer { finishWrite() }
        let results = try await sources.run(.refresh(scope), earlyOnly: true)
        guard !results.isEmpty else { return nil }
        let changed = results.values.contains(where: \.hasDashboardChanges)
            || sourceStatus.changesEarlyHealth(results)
            || lastAggregateEnabledProviders != enabledProviders
        // Keep the scan evidence and health timestamps even if the initial
        // aggregate already includes every visible value from this pass.
        try sourceStatus.record(results, refreshedAt: scope == .foreground ? now() : nil, in: writer)
        guard changed else { return nil }
        return try await loadCachedAfterImport(results).aggregate
    }

    func updateQuotaObservations(in scope: DashboardRefreshScope = .all) async throws -> Bool {
        let changed = try await withThrowingTaskGroup(of: Bool.self) { group in
            for (service, source) in quotaSources where scope.quotaServices.contains(service) {
                group.addTask { try await source.refresh() }
            }
            var changed = false
            for try await update in group { changed = changed || update }
            return changed
        }
        if changed { projectionVersion &+= 1 }
        return changed
    }

    func refreshUsage() async throws -> DashboardDataResult {
        try await refreshForDisplay().aggregate
    }

    func refreshForDisplay(in scope: DashboardRefreshScope = .all) async throws -> DashboardUpdate {
        try await refresh(scope: .foreground, providers: scope.usageProviders)
    }

    func backfillHistory() async throws -> DashboardDataResult {
        try await refresh(scope: .history).aggregate
    }

    private func refresh(
        scope: ImportScope, providers: Set<UsageProvider> = Set(UsageProvider.allCases)
    ) async throws -> DashboardUpdate {
        try await beginWrite()
        defer { finishWrite() }
        try Task.checkCancellation()
        let results = try await sources.run(.refresh(scope, beforeReset: {
            try await self.reserveForReset()
        }), providers: providers)
        try sourceStatus.record(results, refreshedAt: scope == .foreground ? now() : nil, in: writer)
        return try await loadCachedAfterImport(results)
    }

    func rebuildFromLocalData(
        progress: @escaping ImportProgressHandler
    ) async throws -> DashboardDataResult {
        try await beginWrite()
        defer { finishWrite() }
        try Task.checkCancellation()
        // A reset and replay spans many transactions. Hide the intermediate
        // committed batches until the replacement snapshot is ready.
        try await reserveForReset()
        await progress(.resetting)
        let results = try await sources.run(.rebuild(progress))
        if let result = results[.codex] {
            let total = result.discoveredFileIDs?.count ?? result.processedFileCount + result.skippedFileCount
            await progress(.finalizing(total: total))
        }
        try sourceStatus.record(results, refreshedAt: nil, in: writer)
        return try await loadCachedAfterImport(results).aggregate
    }

    private func loadCachedAfterImport(
        _ results: [UsageProvider: ImportResult]
    ) async throws -> DashboardUpdate {
        // A replay already owns both slots and must never reacquire one.
        let exclusive = writerHasExclusiveAccess
        if !exclusive { try await acquire(.aggregate) }
        defer { if !exclusive { release(.aggregate) } }
        let version = projectionVersion
        let input = try await prepare(channel: .all, refreshed: Set(results.keys))
        let result = try await input.result(prewarm: false, importResults: results, analyze: analyze).aggregate
        lastAggregateEnabledProviders = input.enabledProviders
        guard !exclusive, case .loaded = result else {
            return DashboardUpdate(
                aggregate: result, shouldConfirmPartialRead: results.values.contains(where: \.hasTransientFailure)
            )
        }
        return DashboardUpdate(aggregate: result) { channel in
            try await self.project(channel, from: input, version: version)
        }
    }

    private func project(
        _ channel: UsageChannel, from input: DashboardReadSnapshot, version: UInt64
    ) async throws -> DashboardDataResult {
        try await acquire(.channel)
        defer { release(.channel) }
        try Task.checkCancellation()
        let currentContext = cacheContext
        let original = input.query.window.cacheContext
        if version == projectionVersion, channel.providers.count == 1, let provider = channel.providers.first,
           enabledProviders == input.enabledProviders,
           currentContext.isFresh(since: original),
           currentContext.canDisplay(
               original, quotas: input.query.aggregateQuota.snapshots, inference: input.query.antigravityPlanInference
           ) {
            return try await input.project(provider)
        }
        let current = try await prepare(channel: channel)
        return try await current.result(prewarm: false, importResults: [:], analyze: analyze).aggregate
    }

    private func beginWrite() async throws {
        try await acquire(.writer)
        projectionVersion &+= 1
    }

    // Only a writer can reserve both slots. Drain old analyses before deleting
    // rows and keep both slots through the final post-replay analysis.
    private func reserveForReset() async throws {
        if !writerHasExclusiveAccess {
            try await acquire(.aggregate)
            do {
                try await acquire(.channel)
            } catch {
                release(.aggregate)
                throw error
            }
            writerHasExclusiveAccess = true
        }
        try Task.checkCancellation()
    }

    private func finishWrite() {
        if writerHasExclusiveAccess {
            writerHasExclusiveAccess = false
            release(.channel)
            release(.aggregate)
        }
        release(.writer)
    }

    // A non-nil queue marks a held resource. With one slot per query type the
    // reader can have at most one waiter, so all four queues can be FIFO.
    private func acquire(_ resource: Resource) async throws {
        try Task.checkCancellation()
        guard waiters[resource] != nil else {
            waiters[resource] = []
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Void, any Error>) in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                waiters[resource]?.append(OperationWaiter(id: id, continuation: continuation))
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: id, on: resource) }
        }
    }

    private func release(_ resource: Resource) {
        if waiters[resource]?.isEmpty == false {
            waiters[resource]?.removeFirst().continuation.resume()
        } else {
            waiters[resource] = nil
        }
    }

    private func cancelWaiter(id: UUID, on resource: Resource) {
        guard let index = waiters[resource]?.firstIndex(where: { $0.id == id }) else { return }
        waiters[resource]?.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    private func prepare(channel: UsageChannel, refreshed: Set<UsageProvider> = []) async throws -> DashboardReadSnapshot {
        try await acquire(.reader)
        defer { release(.reader) }
        try Task.checkCancellation()
        await beforeQuery()
        try Task.checkCancellation()
        let currentDate = now()
        // Explicit aggregate reads must see project assignment edits even without new rollout events.
        let reuseMetadata = channel != .all || (!refreshed.isEmpty && !refreshed.contains(.codex))
        let metadata = try await sources.threadMetadata(reuseCached: reuseMetadata)
        let antigravity = await quotaSource.snapshot(
            at: currentDate, channel: channel, refreshLocal: refreshed.contains(.antigravity)
        )
        let glmQuotas = await glm?.value(at: currentDate) ?? []
        let balance = await deepSeek?.value(at: currentDate)
        var status = sourceStatus
        status.antigravityCLI = antigravity.cliHealth
        try Task.checkCancellation()
        return try await reader.prepare(
            now: currentDate, calendar: calendar, usageCalendar: usageCalendar,
            firstSubscriptionDate: firstSubscriptionDate(), channel: channel,
            quota: antigravity.quotas + glmQuotas, deepSeekBalance: balance,
            antigravityPlanInference: antigravity.planInference,
            metadata: metadata, status: status, enabledProviders: enabledProviders
        )
    }
}

private struct OperationWaiter {
    let id: UUID
    let continuation: CheckedContinuation<Void, any Error>
}

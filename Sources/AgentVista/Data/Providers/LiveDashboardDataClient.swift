import Foundation

actor LiveDashboardDataClient: DashboardDataClient {
    private var sourceStatus = DashboardSourceStatus()
    private let writer: UsageStore
    private let sources: UsageSources
    private let quotaSource: AntigravityQuotaSource
    private let reader: DashboardReader
    private let now: @Sendable () -> Date
    private let calendar: Calendar
    private let usageCalendar: Calendar
    private let firstSubscriptionDate: @Sendable () -> Date?
    private let beforeQuery: @Sendable () async -> Void
    private let analyze: DashboardReadSnapshot.Analysis
    // Take a slot before materializing rows. A queued aggregate waits for its
    // predecessor's analysis, leaving the next read available to a channel.
    // Acquisition order: writer (imports only), aggregate and/or channel, reader.
    private enum Resource { case writer, aggregate, channel, reader }
    private var writerHasExclusiveAccess = false
    private var waiters: [Resource: [OperationWaiter]] = [:]

    init(
        codexRootURL: URL,
        databaseURL: URL,
        now: @escaping @Sendable () -> Date = Date.init,
        calendar: Calendar = .current,
        usageCalendar: Calendar = UsageCalendar.utc,
        firstSubscriptionDate: @escaping @Sendable () -> Date? = { nil },
        antigravityRoots: AntigravitySourceRoots? = nil,
        antigravityPreferences: @escaping @Sendable () -> AntigravityPreferences = {
            AntigravityPreferences(isCollectionEnabled: false)
        },
        antigravityQuotaFetcher: (@Sendable (Date, Calendar) async -> AntigravityCLIQuotaObservation?)? = nil,
        antigravityModelFetcher: (@Sendable (Date) async -> AntigravityCLIModelObservation?)? = nil,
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
        registered.append(CodexUsageSource(
            rootURL: codexRootURL, store: store, calendar: calendar,
            beforeImport: beforeImport
        ))
        sources = UsageSources(registered)
        quotaSource = AntigravityQuotaSource(
            roots: antigravityRoots, calendar: calendar, now: now,
            preferences: antigravityPreferences, quotaFetcher: antigravityQuotaFetcher,
            modelFetcher: antigravityModelFetcher
        )
        self.now = now
        self.calendar = calendar
        self.usageCalendar = usageCalendar
        self.firstSubscriptionDate = firstSubscriptionDate
        self.beforeQuery = beforeQuery
        self.analyze = analyze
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
        channel: UsageChannel, prewarm: Bool = false, importResults: [UsageProvider: ImportResult] = [:]
    ) async throws -> InitialDashboardData {
        let slot: Resource = channel == .all ? .aggregate : .channel
        try await acquire(slot)
        defer { release(slot) }
        let input = try await prepare(channel: channel)
        return try await input.result(prewarm: prewarm, importResults: importResults, analyze: analyze)
    }

    func refreshEarlySources(scope: ImportScope) async throws -> DashboardDataResult? {
        try await acquire(.writer)
        defer { finishWrite() }
        let results = try await sources.run(.refresh(scope), earlyOnly: true)
        guard !results.isEmpty else { return nil }
        try sourceStatus.record(results, refreshedAt: scope == .foreground ? now() : nil, in: writer)
        return try await loadCachedAfterImport(results)
    }

    func refreshQuotas() async throws -> DashboardDataResult? {
        guard try await quotaSource.refresh() else { return nil }
        return try await loadCached()
    }

    func refreshUsage() async throws -> DashboardDataResult {
        try await refresh(scope: .foreground)
    }

    func backfillHistory() async throws -> DashboardDataResult {
        try await refresh(scope: .history)
    }

    private func refresh(scope: ImportScope) async throws -> DashboardDataResult {
        try await acquire(.writer)
        defer { finishWrite() }
        try Task.checkCancellation()
        let results = try await sources.run(.refresh(scope, beforeReset: {
            try await self.reserveForReset()
        }))
        try sourceStatus.record(results, refreshedAt: scope == .foreground ? now() : nil, in: writer)
        return try await loadCachedAfterImport(results)
    }

    func rebuildFromLocalData(
        progress: @escaping ImportProgressHandler
    ) async throws -> DashboardDataResult {
        try await acquire(.writer)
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
        return try await loadCachedAfterImport(results)
    }

    private func loadCachedAfterImport(
        _ results: [UsageProvider: ImportResult]
    ) async throws -> DashboardDataResult {
        guard writerHasExclusiveAccess else {
            return try await load(channel: .all, importResults: results).aggregate
        }
        // The reset already holds both slots. Reacquiring either would deadlock.
        let input = try await prepare(channel: .all)
        return try await input.result(prewarm: false, importResults: results, analyze: analyze).aggregate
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

    private func prepare(channel: UsageChannel) async throws -> DashboardReadSnapshot {
        try await acquire(.reader)
        defer { release(.reader) }
        try Task.checkCancellation()
        await beforeQuery()
        try Task.checkCancellation()
        let currentDate = now()
        let metadata = try await sources.threadMetadata(reuseCached: channel != .all)
        let quota = await quotaSource.snapshot(at: currentDate, channel: channel)
        try Task.checkCancellation()
        return try await reader.prepare(
            now: currentDate, calendar: calendar, usageCalendar: usageCalendar,
            firstSubscriptionDate: firstSubscriptionDate(), channel: channel,
            quota: quota, metadata: metadata, status: sourceStatus,
            antigravityEnabled: sources.isEnabled(.antigravity)
        )
    }
}

private struct OperationWaiter {
    let id: UUID
    let continuation: CheckedContinuation<Void, any Error>
}

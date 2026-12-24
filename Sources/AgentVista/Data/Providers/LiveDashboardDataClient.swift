import Foundation

actor LiveDashboardDataClient: DashboardDataClient {
    private var sourceStatus: DashboardSourceStatus
    private let sources: UsageSources
    private let quotaSource: AntigravityQuotaSource
    private let queryService: DashboardQueryService
    private let now: @Sendable () -> Date
    private let calendar: Calendar
    private let usageCalendar: Calendar
    private let firstSubscriptionDate: @Sendable () -> Date?
    private let beforeQuery: @Sendable () async -> Void
    private var operationIsRunning = false
    private var operationWaiters: [OperationWaiter] = []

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
        beforeQuery: @escaping @Sendable () async -> Void = {}
    ) throws {
        try FileManager.default.createDirectory(
            at: databaseURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let store = try UsageStore(databaseURL: databaseURL)
        sourceStatus = DashboardSourceStatus(store: store)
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
        queryService = DashboardQueryService(store: store)
        self.now = now
        self.calendar = calendar
        self.usageCalendar = usageCalendar
        self.firstSubscriptionDate = firstSubscriptionDate
        self.beforeQuery = beforeQuery
    }

    func loadInitial() async throws -> InitialDashboardData {
        try await acquireOperation()
        defer { releaseOperation() }
        let query = try await prepareQuery(channel: .all)
        // Only immutable query inputs cross the gate. Do not delay publication
        // of the aggregate or queue another database operation behind import.
        var channels: [UsageChannel: Task<DashboardSnapshot?, Never>] = [:]
        for provider in UsageProvider.allCases {
            channels[UsageChannel(providers: [provider])] = Task.detached(priority: .utility) {
                try? query.startupSnapshot(for: provider)
            }
        }
        do {
            let aggregate = try result(for: query, importResults: [:])
            return InitialDashboardData(aggregate: aggregate, channels: channels)
        } catch {
            for task in channels.values { task.cancel() }
            throw error
        }
    }

    func loadCached() async throws -> DashboardDataResult {
        try await loadCached(channel: .all)
    }

    func loadCached(channel: UsageChannel) async throws -> DashboardDataResult {
        try await acquireOperation(interactive: channel != .all)
        defer { releaseOperation() }
        try Task.checkCancellation()
        return try await makeResult(channel: channel)
    }

    func refreshEarlySources(scope: ImportScope) async throws -> DashboardDataResult? {
        try await acquireOperation()
        defer { releaseOperation() }
        let results = try await sources.run(.refresh(scope), earlyOnly: true)
        guard !results.isEmpty else { return nil }
        try sourceStatus.record(results, refreshedAt: scope == .foreground ? now() : nil)
        return try await makeResult(importResults: results)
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
        try await acquireOperation()
        defer { releaseOperation() }
        try Task.checkCancellation()
        let results = try await sources.run(.refresh(scope))
        try sourceStatus.record(results, refreshedAt: scope == .foreground ? now() : nil)
        return try await makeResult(importResults: results)
    }

    func rebuildFromLocalData(
        progress: @escaping ImportProgressHandler
    ) async throws -> DashboardDataResult {
        try await acquireOperation()
        defer { releaseOperation() }
        try Task.checkCancellation()
        await progress(.resetting)
        let results = try await sources.run(.rebuild(progress))
        if let result = results[.codex] {
            let total = result.discoveredFileIDs?.count ?? result.processedFileCount + result.skippedFileCount
            await progress(.finalizing(total: total))
        }
        try sourceStatus.record(results, refreshedAt: nil)
        return try await makeResult(importResults: results)
    }

    private func acquireOperation(interactive: Bool = false) async throws {
        try Task.checkCancellation()
        guard operationIsRunning else {
            operationIsRunning = true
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
                let waiter = OperationWaiter(id: id, continuation: continuation, interactive: interactive)
                if interactive, let index = operationWaiters.firstIndex(where: { !$0.interactive }) {
                    operationWaiters.insert(waiter, at: index)
                } else {
                    operationWaiters.append(waiter)
                }
            }
        } onCancel: {
            Task { await self.cancelOperationWaiter(id: id) }
        }
    }

    private func releaseOperation() {
        guard !operationWaiters.isEmpty else {
            operationIsRunning = false
            return
        }
        operationWaiters.removeFirst().continuation.resume()
    }

    private func cancelOperationWaiter(id: UUID) {
        guard let index = operationWaiters.firstIndex(where: { $0.id == id }) else { return }
        operationWaiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    private func makeResult(
        importResults: [UsageProvider: ImportResult] = [:],
        channel: UsageChannel = .all
    ) async throws -> DashboardDataResult {
        let query = try await prepareQuery(channel: channel)
        return try result(for: query, importResults: importResults)
    }

    private func prepareQuery(channel: UsageChannel) async throws -> PreparedDashboardQuery {
        await beforeQuery()
        try Task.checkCancellation()
        let currentDate = now()
        let threadMetadata = try await sources.threadMetadata(reuseCached: channel != .all)
        let quota = await quotaSource.snapshot(at: currentDate, channel: channel)
        try Task.checkCancellation()
        return try queryService.prepare(
            now: currentDate,
            calendar: calendar,
            usageCalendar: usageCalendar,
            firstSubscriptionDate: firstSubscriptionDate(),
            channel: channel,
            antigravityQuotas: quota.quotas,
            antigravityPlanInference: quota.planInference,
            metadata: threadMetadata
        )
    }

    private func result(
        for query: PreparedDashboardQuery, importResults: [UsageProvider: ImportResult]
    ) throws -> DashboardDataResult {
        let snapshot = try query.snapshot()
        return try sourceStatus.result(
            for: snapshot, importResults: importResults, antigravityEnabled: sources.isEnabled(.antigravity)
        )
    }
}

private struct OperationWaiter {
    let id: UUID
    let continuation: CheckedContinuation<Void, any Error>
    let interactive: Bool
}

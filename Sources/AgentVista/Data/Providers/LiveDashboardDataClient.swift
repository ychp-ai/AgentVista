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
    // An occupied connection has a queue, possibly empty. Always acquire
    // writer before reader when both are needed, including during rebuild.
    private enum Connection { case reader, writer }
    private var writerHasReader = false
    private var waiters: [Connection: [OperationWaiter]] = [:]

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
    }

    func loadInitial() async throws -> InitialDashboardData {
        try await acquire(.reader)
        defer { release(.reader) }
        return try await read(channel: .all, prewarm: true)
    }

    func loadCached() async throws -> DashboardDataResult {
        try await loadCached(channel: .all)
    }

    func loadCached(channel: UsageChannel) async throws -> DashboardDataResult {
        try await acquire(.reader, interactive: channel != .all)
        defer { release(.reader) }
        return try await read(channel: channel).aggregate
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
            try await self.reserveReaderForWrite()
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
        try await reserveReaderForWrite()
        await progress(.resetting)
        let results = try await sources.run(.rebuild(progress))
        if let result = results[.codex] {
            let total = result.discoveredFileIDs?.count ?? result.processedFileCount + result.skippedFileCount
            await progress(.finalizing(total: total))
        }
        try sourceStatus.record(results, refreshedAt: nil, in: writer)
        return try await read(channel: .all, importResults: results).aggregate
    }

    private func loadCachedAfterImport(
        _ results: [UsageProvider: ImportResult]
    ) async throws -> DashboardDataResult {
        try await reserveReaderForWrite()
        return try await read(channel: .all, importResults: results).aggregate
    }

    // Normal imports use the reader only to produce their final result.
    // A manual rebuild or a detected truncation reserves it before deleting rows.
    private func reserveReaderForWrite() async throws {
        if !writerHasReader {
            try await acquire(.reader)
            writerHasReader = true
        }
        try Task.checkCancellation()
    }

    private func finishWrite() {
        if writerHasReader {
            writerHasReader = false
            release(.reader)
        }
        release(.writer)
    }

    private func acquire(_ connection: Connection, interactive: Bool = false) async throws {
        try Task.checkCancellation()
        guard waiters[connection] != nil else {
            waiters[connection] = []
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
                if interactive, let index = waiters[connection]?.firstIndex(where: { !$0.interactive }) {
                    waiters[connection]?.insert(waiter, at: index)
                } else {
                    waiters[connection]?.append(waiter)
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: id, on: connection) }
        }
    }

    private func release(_ connection: Connection) {
        if waiters[connection]?.isEmpty == false {
            waiters[connection]?.removeFirst().continuation.resume()
        } else {
            waiters[connection] = nil
        }
    }

    private func cancelWaiter(id: UUID, on connection: Connection) {
        guard let index = waiters[connection]?.firstIndex(where: { $0.id == id }) else { return }
        waiters[connection]?.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    private func read(
        channel: UsageChannel,
        prewarm: Bool = false,
        importResults: [UsageProvider: ImportResult] = [:]
    ) async throws -> InitialDashboardData {
        try Task.checkCancellation()
        await beforeQuery()
        try Task.checkCancellation()
        let currentDate = now()
        let metadata = try await sources.threadMetadata(reuseCached: channel != .all)
        let quota = await quotaSource.snapshot(at: currentDate, channel: channel)
        try Task.checkCancellation()
        return try await reader.load(
            now: currentDate, calendar: calendar, usageCalendar: usageCalendar,
            firstSubscriptionDate: firstSubscriptionDate(), channel: channel, prewarm: prewarm,
            quota: quota, metadata: metadata, status: sourceStatus, importResults: importResults,
            antigravityEnabled: sources.isEnabled(.antigravity)
        )
    }
}

private struct OperationWaiter {
    let id: UUID
    let continuation: CheckedContinuation<Void, any Error>
    let interactive: Bool
}

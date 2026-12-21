import Foundation
import Observation

enum DashboardLoadState: Sendable {
    case loading
    case loaded(DashboardSnapshot, SourceSummary)
    case empty(SourceSummary)
    case stale(DashboardSnapshot, SourceSummary, String)
    case failed(String)
    case unsupported(String)
}

enum SourceHealth: String, Sendable {
    case connected
    case missing
    case degraded
    case unsupported
}

struct SourceSummary: Sendable {
    let cli: SourceHealth
    let desktop: SourceHealth
    let index: SourceHealth
    let lastSuccessfulRefresh: Date?
    var antigravity: SourceHealth = .missing
    var antigravityIDE: SourceHealth = .missing
    var antigravityCLI: SourceHealth = .missing
    var antigravityOrca: SourceHealth = .missing
    var antigravityEnabled: Bool = false
}

enum DashboardDataResult: Sendable {
    case loaded(DashboardSnapshot, SourceSummary)
    case empty(SourceSummary)
    case stale(DashboardSnapshot, SourceSummary, String)
    case unsupported(String)
}

protocol DashboardDataClient: Sendable {
    func loadCached() async throws -> DashboardDataResult
    func loadCached(channel: UsageChannel) async throws -> DashboardDataResult
    func refreshAntigravity(scope: ImportScope) async throws -> DashboardDataResult?
    func refreshAntigravityQuota() async throws -> DashboardDataResult?
    func refreshUsage() async throws -> DashboardDataResult
    func backfillHistory() async throws -> DashboardDataResult
    func rebuildFromLocalData(
        progress: @escaping CodexImportProgressHandler
    ) async throws -> DashboardDataResult
}

extension DashboardDataClient {
    func loadCached(channel: UsageChannel) async throws -> DashboardDataResult {
        guard channel == .all else { throw LiveDashboardDataError.channelSelectionUnavailable }
        return try await loadCached()
    }
    func refreshAntigravity(scope: ImportScope) async throws -> DashboardDataResult? { nil }
    func refreshAntigravityQuota() async throws -> DashboardDataResult? { nil }

    func rebuildFromLocalData() async throws -> DashboardDataResult {
        try await rebuildFromLocalData(progress: { _ in })
    }
}

actor LiveDashboardDataClient: DashboardDataClient {
    private let codexRootURL: URL
    private let store: UsageStore
    private let importer: CodexImporter
    private let antigravityImporter: AntigravityImporter?
    private let orcaQuotaURL: URL?
    private let antigravityQuotaFetcher: (@Sendable (Date, Calendar) async -> AntigravityCLIQuotaObservation?)?
    private let antigravityModelFetcher: (@Sendable (Date) async -> AntigravityCLIModelObservation?)?
    private let sourceDiscovery: CodexSourceDiscovery
    private let queryService: DashboardQueryService
    private let now: @Sendable () -> Date
    private let calendar: Calendar
    private let usageCalendar: Calendar
    private let firstSubscriptionDate: @Sendable () -> Date?
    private let antigravityPreferences: @Sendable () -> AntigravityPreferences
    private let beforeImport: @Sendable (ImportScope) async -> Void
    private let beforeQuery: @Sendable () async -> Void
    private var operationIsRunning = false
    private var operationWaiters: [OperationWaiter] = []
    private var antigravityIssues: [ImportIssue] = []
    private var antigravityLastSuccessfulRefresh: Date?
    private var cachedThreadMetadata: CodexThreadDashboardMetadata?
    private var cliQuotaObservation: AntigravityCLIQuotaObservation?
    private var cliModelObservation: AntigravityCLIModelObservation?
    private var lastQuotaAttemptUptime: TimeInterval?
    private var lastModelAttemptUptime: TimeInterval?

    init(
        codexRootURL: URL,
        databaseURL: URL,
        now: @escaping @Sendable () -> Date = Date.init,
        calendar: Calendar = .current,
        usageCalendar: Calendar = CodexUsageCalendar.utc,
        fileManager: FileManager = .default,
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
        try fileManager.createDirectory(
            at: databaseURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let store = try UsageStore(databaseURL: databaseURL)
        self.codexRootURL = codexRootURL
        self.store = store
        importer = CodexImporter(
            rootURL: codexRootURL,
            store: store,
            calendar: calendar
        )
        antigravityImporter = antigravityRoots.map { AntigravityImporter(roots: $0, store: store) }
        orcaQuotaURL = antigravityRoots?.orca.deletingLastPathComponent()
            .appendingPathComponent("orca-usage-readings.json")
        sourceDiscovery = CodexSourceDiscovery(fileManager: fileManager)
        queryService = DashboardQueryService(store: store)
        self.now = now
        self.calendar = calendar
        self.usageCalendar = usageCalendar
        self.firstSubscriptionDate = firstSubscriptionDate
        self.antigravityPreferences = antigravityPreferences
        self.antigravityQuotaFetcher = antigravityQuotaFetcher
        self.antigravityModelFetcher = antigravityModelFetcher
        self.beforeImport = beforeImport
        self.beforeQuery = beforeQuery
    }

    func loadCached() async throws -> DashboardDataResult {
        try await loadCached(channel: .all)
    }

    func loadCached(channel: UsageChannel) async throws -> DashboardDataResult {
        try await acquireOperation(interactive: channel != .all)
        defer { releaseOperation() }
        try Task.checkCancellation()
        return try await makeResult(importResult: nil, channel: channel)
    }

    func refreshAntigravity(scope: ImportScope) async throws -> DashboardDataResult? {
        try await acquireOperation()
        defer { releaseOperation() }
        guard try await importAntigravity(scope: scope) else { return nil }
        return try await makeResult(importResult: nil)
    }

    func refreshAntigravityQuota() async throws -> DashboardDataResult? {
        guard antigravityPreferences().isCollectionEnabled, let antigravityQuotaFetcher else {
            cliQuotaObservation = nil
            cliModelObservation = nil
            lastQuotaAttemptUptime = nil
            lastModelAttemptUptime = nil
            return nil
        }
        let uptime = ProcessInfo.processInfo.systemUptime
        if let previous = lastQuotaAttemptUptime, uptime - previous < 60 { return nil }
        lastQuotaAttemptUptime = uptime
        let observedAt = now()
        let modelTask: Task<AntigravityCLIModelObservation?, Never>?
        if let antigravityModelFetcher,
           lastModelAttemptUptime.map({ uptime - $0 >= 10 * 60 }) ?? true {
            lastModelAttemptUptime = uptime
            modelTask = Task { await antigravityModelFetcher(observedAt) }
        } else {
            modelTask = nil
        }
        defer { modelTask?.cancel() }
        let result = await antigravityQuotaFetcher(observedAt, calendar)
        let models = await modelTask?.value
        try Task.checkCancellation()
        guard antigravityPreferences().isCollectionEnabled else {
            cliQuotaObservation = nil
            cliModelObservation = nil
            lastQuotaAttemptUptime = nil
            lastModelAttemptUptime = nil
            return nil
        }
        cliQuotaObservation = result
        if modelTask != nil { cliModelObservation = models }
        return try await loadCached()
    }

    func refreshUsage() async throws -> DashboardDataResult {
        try await acquireOperation()
        defer { releaseOperation() }
        try Task.checkCancellation()
        _ = try await importAntigravity(scope: .foreground)
        await beforeImport(.foreground)
        try Task.checkCancellation()
        let importResult = await importer.refresh(scope: .foreground)
        try Task.checkCancellation()
        try store.persistSourceStatus(
            indexHealth: importResult.indexHealth,
            discoveredFileIDs: importResult.discoveredFileIDs,
            issues: importResult.issues,
            processedFileCount: importResult.processedFileCount,
            successfullyProcessedFileIDs: importResult.successfullyProcessedFileIDs,
            refreshAtMilliseconds: Int64(now().timeIntervalSince1970 * 1_000)
        )
        return try await makeResult(importResult: importResult)
    }

    func backfillHistory() async throws -> DashboardDataResult {
        try await acquireOperation()
        defer { releaseOperation() }
        try Task.checkCancellation()
        _ = try await importAntigravity(scope: .history)
        await beforeImport(.history)
        try Task.checkCancellation()
        let importResult = await importer.refresh(scope: .history)
        try Task.checkCancellation()
        try store.persistSourceStatus(
            indexHealth: importResult.indexHealth,
            discoveredFileIDs: importResult.discoveredFileIDs,
            issues: importResult.issues,
            processedFileCount: importResult.processedFileCount,
            successfullyProcessedFileIDs: importResult.successfullyProcessedFileIDs
        )
        return try await makeResult(importResult: importResult)
    }

    @discardableResult
    private func importAntigravity(scope: ImportScope) async throws -> Bool {
        try Task.checkCancellation()
        guard antigravityPreferences().isCollectionEnabled, let antigravityImporter else { return false }
        antigravityIssues = await antigravityImporter.refresh(scope: scope, now: now()).issues
        if scope == .foreground && antigravityIssues.isEmpty {
            antigravityLastSuccessfulRefresh = now()
        }
        try Task.checkCancellation()
        return true
    }

    func rebuildFromLocalData(
        progress: @escaping CodexImportProgressHandler
    ) async throws -> DashboardDataResult {
        try await acquireOperation()
        defer { releaseOperation() }
        try Task.checkCancellation()
        await progress(.resetting)
        await beforeImport(.history)
        try Task.checkCancellation()
        let importResult = await importer.rebuildFromLocalData(progress: progress)
        try Task.checkCancellation()
        if antigravityPreferences().isCollectionEnabled, let antigravityImporter {
            antigravityIssues = await antigravityImporter.rebuildFromLocalData(now: now()).issues
            try Task.checkCancellation()
        }
        let totalFileCount = importResult.discoveredFileIDs?.count
            ?? importResult.processedFileCount + importResult.skippedFileCount
        await progress(.finalizing(total: totalFileCount))
        try store.persistSourceStatus(
            indexHealth: importResult.indexHealth,
            discoveredFileIDs: importResult.discoveredFileIDs,
            issues: importResult.issues,
            processedFileCount: importResult.processedFileCount,
            successfullyProcessedFileIDs: importResult.successfullyProcessedFileIDs
        )
        return try await makeResult(importResult: importResult)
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

    private func makeResult(importResult: ImportResult?, channel: UsageChannel = .all) async throws -> DashboardDataResult {
        await beforeQuery()
        try Task.checkCancellation()
        let currentDate = now()
        let threadMetadata: CodexThreadDashboardMetadata
        if channel != .all, let cachedThreadMetadata {
            // Channel views describe the same imported data as the latest aggregate.
            // Avoid rereading historical rollout headers just to switch views.
            threadMetadata = cachedThreadMetadata
        } else {
            threadMetadata = sourceDiscovery.threadDashboardMetadata(rootURL: codexRootURL)
            cachedThreadMetadata = threadMetadata
        }
        let preferences = antigravityPreferences()
        let agyQuotas: [QuotaSnapshot]
        if preferences.isCollectionEnabled && channel.includes(.antigravity) {
            agyQuotas = cliQuotaObservation.map { observation in
                observation.quotas.filter { $0.resetsAt.map { $0 > currentDate } ?? true }
            } ?? (orcaQuotaURL.map { OrcaQuotaReader.read(at: $0, now: currentDate, calendar: calendar) } ?? [])
        } else {
            agyQuotas = []
        }
        let agyMetadata = preferences.isCollectionEnabled
            ? await antigravityImporter?.dashboardMetadata() ?? [:] : [:]
        var titles = threadMetadata.displayTitlesByThreadID
        var parents = threadMetadata.parentThreadIDsByChildThreadID
        for (threadID, metadata) in agyMetadata {
            if let title = metadata.title { titles[threadID] = title }
            if let parent = metadata.parentThreadID { parents[threadID] = parent }
        }
        let inferredPlan: AntigravityPlanInference?
        if preferences.isCollectionEnabled,
           let inference = cliQuotaObservation?.planInference,
           inference.isCurrent(at: currentDate) {
            if inference.kind == .weeklyOnly, let models = cliModelObservation,
               models.isCurrent(at: currentDate), models.hasAdvancedGeminiModel {
                inferredPlan = AntigravityPlanInference(
                    kind: .advancedModel,
                    observedAt: max(inference.observedAt, models.observedAt),
                    expiresAt: min(inference.expiresAt, models.expiresAt)
                )
            } else {
                inferredPlan = inference
            }
        } else {
            inferredPlan = nil
        }
        let storedSnapshot = try queryService.snapshot(
            now: currentDate,
            calendar: calendar,
            usageCalendar: usageCalendar,
            firstSubscriptionDate: firstSubscriptionDate(),
            channel: channel,
            antigravityQuotas: agyQuotas,
            antigravityPlanInference: inferredPlan,
            threadTitlesByThreadID: titles,
            parentThreadIDsByChildThreadID: parents,
            childThreadRelationsByChildThreadID: threadMetadata.childThreadRelationsByChildThreadID,
            workspaceConfigurationIDsByThreadID: threadMetadata.workspaceConfigurationIDsByThreadID
        )
        let snapshot = storedSnapshot
        let facts = try store.sourceFacts()
        let sessions = try store.sessions()
        let agyKinds = Set(sessions.map(\.sourceKind).filter { $0.provider == .antigravity })
        let agyHealth: SourceHealth = !preferences.isCollectionEnabled ? .missing
            : !antigravityIssues.isEmpty ? .degraded : agyKinds.isEmpty ? .missing : .connected
        let summary = SourceSummary(
            cli: facts.hasCLIData ? .connected : .missing,
            desktop: facts.hasDesktopData ? .connected : .missing,
            index: sourceHealth(for: facts.indexHealth),
            lastSuccessfulRefresh: [antigravityLastSuccessfulRefresh, facts.lastSuccessfulRefreshMilliseconds.map {
                Date(timeIntervalSince1970: TimeInterval($0) / 1_000)
            }].compactMap { $0 }.max(),
            antigravity: agyHealth,
            antigravityIDE: preferences.isCollectionEnabled && agyKinds.contains(.antigravityIDE) ? .connected : .missing,
            antigravityCLI: preferences.isCollectionEnabled && agyKinds.contains(.antigravityCLI) ? .connected : .missing,
            antigravityOrca: preferences.isCollectionEnabled && agyKinds.contains(.antigravityOrca) ? .connected : .missing,
            antigravityEnabled: preferences.isCollectionEnabled && antigravityImporter != nil
        )
        let issues = importResult?.issues ?? []
        let hasUsage = snapshot.totalTokens > 0 || !snapshot.quotas.isEmpty || !agyKinds.isEmpty
            || snapshot.periods.contains { $0.quotaConsumption.percentagePoints != nil }
        let hasDegradedIndex: Bool
        if case .degraded = facts.indexHealth {
            hasDegradedIndex = true
        } else {
            hasDegradedIndex = false
        }

        if hasUsage || channel != .all {
            if !issues.isEmpty || (preferences.isCollectionEnabled && !antigravityIssues.isEmpty) || hasDegradedIndex
                || facts.hasDegradedFiles || facts.hasUnsupportedFiles {
                return .stale(
                    snapshot,
                    summary,
                    "部分数据暂不可用，正在显示已成功读取的数据。"
                )
            }
            return .loaded(snapshot, summary)
        }

        if issues.contains(where: { $0.kind == .unsupportedFormat })
            || facts.hasUnsupportedFiles {
            return .unsupported("Codex 数据格式暂不兼容。")
        }
        if facts.hasDegradedFiles {
            throw LiveDashboardDataError.importFailed
        }
        if issues.contains(where: { issue in
            switch issue.kind {
            case .discovery, .read, .decode, .store: true
            case .index, .unsupportedFormat: false
            }
        }) {
            throw LiveDashboardDataError.importFailed
        }
        if preferences.isCollectionEnabled && !antigravityIssues.isEmpty {
            throw LiveDashboardDataError.importFailed
        }
        return .empty(summary)
    }

    private func sourceHealth(for health: CodexIndexHealth) -> SourceHealth {
        switch health {
        case .available: .connected
        case .missing: .missing
        case .degraded: .degraded
        }
    }
}

private struct OperationWaiter {
    let id: UUID
    let continuation: CheckedContinuation<Void, any Error>
    let interactive: Bool
}

private enum LiveDashboardDataError: Error {
    case initializationFailed
    case importFailed
    case channelSelectionUnavailable
}

private actor UnavailableDashboardDataClient: DashboardDataClient {
    func loadCached() async throws -> DashboardDataResult {
        throw LiveDashboardDataError.initializationFailed
    }

    func refreshUsage() async throws -> DashboardDataResult {
        throw LiveDashboardDataError.initializationFailed
    }

    func backfillHistory() async throws -> DashboardDataResult {
        throw LiveDashboardDataError.initializationFailed
    }

    func rebuildFromLocalData(
        progress: @escaping CodexImportProgressHandler
    ) async throws -> DashboardDataResult {
        throw LiveDashboardDataError.initializationFailed
    }
}

@MainActor
@Observable
final class DashboardStore {
    typealias Sleeper = @Sendable (Duration) async throws -> Void

    private(set) var state: DashboardLoadState = .loading
    private(set) var isRefreshing = false
    private(set) var isRebuildingData = false
    private(set) var rebuildProgress: CodexImportProgress?
    private(set) var isAutomaticRefreshEnabled: Bool
    private(set) var sourceSummary: SourceSummary?
    private(set) var selectedChannel: UsageChannel = .all
    private(set) var isChannelLoading = false
    private(set) var aggregateSnapshot: DashboardSnapshot?

    private let client: any DashboardDataClient
    private let usageRefreshInterval: Duration
    private let sleeper: Sleeper
    private var hasLoadedCached = false
    private var hasStarted = false
    private var publicationRevision: UInt64 = 0
    private var foregroundRevision: UInt64 = 0
    private var startTask: Task<Void, Never>?
    private var inFlightManualRefresh: Task<Void, Never>?
    private var inFlightRefresh: Task<Void, Never>?
    private var inFlightRebuild: Task<Void, Never>?
    private var backfillTask: Task<Void, Never>?
    private var automaticUsageRefreshTask: Task<Void, Never>?
    private var channelTask: Task<Void, Never>?
    private var quotaRefreshTask: Task<Void, Never>?
    private var channelRefreshPending = false
    private var allChannelResult: DashboardDataResult?
    private var channelResults: [UsageChannel: CachedChannelResult] = [:]

    private struct CachedChannelResult {
        let result: DashboardDataResult
        let publicationRevision: UInt64
        let cachedAt: Date

        func hasExpiredQuota(at now: Date) -> Bool {
            let snapshot: DashboardSnapshot
            switch result {
            case .loaded(let value, _), .stale(let value, _, _): snapshot = value
            case .empty, .unsupported: return false
            }
            return snapshot.quotas.contains { $0.resetsAt.map { $0 <= now } ?? false }
        }
    }

    init(
        client: any DashboardDataClient,
        usageRefreshInterval: Duration = .seconds(60),
        automaticRefreshEnabled: Bool = true,
        sleeper: @escaping Sleeper = { duration in
            try await ContinuousClock().sleep(for: duration)
        }
    ) {
        self.client = client
        self.usageRefreshInterval = usageRefreshInterval
        isAutomaticRefreshEnabled = automaticRefreshEnabled
        self.sleeper = sleeper
    }

    static func live() -> DashboardStore {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let codexRoot = home.appendingPathComponent(".codex", isDirectory: true)
        let client: any DashboardDataClient
        do {
            let databaseURL = try AppIdentityMigration.prepareDatabase(
                applicationSupportURL: home.appendingPathComponent("Library/Application Support", isDirectory: true)
            )
            client = try LiveDashboardDataClient(
                codexRootURL: codexRoot,
                databaseURL: databaseURL,
                firstSubscriptionDate: { SubscriptionCyclePreference.load() },
                antigravityRoots: AntigravitySourceRoots(home: home),
                antigravityPreferences: { AntigravityPreferences.load() },
                antigravityQuotaFetcher: { observedAt, calendar in
                    await AntigravityCLIQuotaReader.fetch(home: home, observedAt: observedAt, calendar: calendar)
                },
                antigravityModelFetcher: { observedAt in
                    await AntigravityCLIQuotaReader.fetchModels(home: home, observedAt: observedAt)
                }
            )
        } catch {
            client = UnavailableDashboardDataClient()
        }
        let automaticRefreshEnabled = UserDefaults.standard.object(
            forKey: AppPreferenceKeys.automaticRefreshEnabled
        ) as? Bool ?? true
        let store = DashboardStore(
            client: client,
            automaticRefreshEnabled: automaticRefreshEnabled
        )
        Task { @MainActor [weak store] in
            await store?.start()
        }
        return store
    }

    static func testHost() -> DashboardStore {
        DashboardStore(
            client: UnavailableDashboardDataClient(),
            automaticRefreshEnabled: false
        )
    }

    var snapshot: DashboardSnapshot? {
        switch state {
        case .loaded(let snapshot, _), .stale(let snapshot, _, _): snapshot
        case .loading, .empty, .failed, .unsupported: nil
        }
    }

    func selectChannel(_ channel: UsageChannel) {
        guard selectedChannel != channel else { return }
        selectedChannel = channel
        channelTask?.cancel()
        channelTask = nil
        channelRefreshPending = false
        if channel == .noneSelected {
            isChannelLoading = false
            state = .empty(sourceSummary ?? SourceSummary(
                cli: .missing, desktop: .missing, index: .missing, lastSuccessfulRefresh: nil
            ))
        } else if channel == .all, let allChannelResult {
            isChannelLoading = false
            apply(allChannelResult)
        } else if let cached = channelResults[channel], !cached.hasExpiredQuota(at: Date()) {
            apply(cached.result)
            let age = Date().timeIntervalSince(cached.cachedAt)
            if cached.publicationRevision == publicationRevision && age >= 0 && age < 60 {
                isChannelLoading = false
            } else {
                refreshSelectedChannel(clearCurrent: false)
            }
        } else {
            refreshSelectedChannel(clearCurrent: true)
        }
    }

    func toggleChannel(_ provider: UsageProvider) {
        selectChannel(selectedChannel.toggling(provider))
    }

    private func refreshSelectedChannel(clearCurrent: Bool) {
        let channel = selectedChannel
        if channelTask != nil {
            // A refresh may finish while a channel query is waiting for the importer.
            // Let that query finish before scheduling one follow-up with newer data.
            channelRefreshPending = true
            return
        }
        if clearCurrent { state = .loading }
        isChannelLoading = true
        let client = self.client
        let queryRevision = publicationRevision
        channelTask = Task { @MainActor [weak self, client] in
            do {
                let result = try await client.loadCached(channel: channel)
                guard !Task.isCancelled, let self, self.selectedChannel == channel else { return }
                self.channelTask = nil
                self.isChannelLoading = false
                if channel == .all {
                    self.publish(result)
                } else {
                    if case .unsupported = result {
                        self.channelResults[channel] = nil
                    } else {
                        self.channelResults[channel] = CachedChannelResult(
                            result: result, publicationRevision: queryRevision, cachedAt: Date()
                        )
                    }
                    self.apply(result)
                }
                self.runPendingChannelRefresh()
            } catch {
                guard !Task.isCancelled, let self, self.selectedChannel == channel else { return }
                self.channelTask = nil
                self.isChannelLoading = false
                self.publishRefreshFailure()
                self.runPendingChannelRefresh()
            }
        }
    }

    private func runPendingChannelRefresh() {
        guard channelRefreshPending else { return }
        channelRefreshPending = false
        refreshSelectedChannel(clearCurrent: false)
    }

    func menuBarLabel(configuration: MenuBarLabelConfiguration) -> String {
        snapshot?.menuBarLabel(configuration: configuration) ?? "AgentVista"
    }

    func start() async {
        if let startTask {
            await startTask.value
            return
        }
        guard !hasStarted else { return }
        hasStarted = true

        let task = Task { @MainActor [weak self] in
            await self?.loadCached()
            self?.refreshAntigravityQuotaInBackground()
            await self?.publishAntigravityBeforeCodex(scope: .foreground)
            await self?.publishAntigravityBeforeCodex(scope: .history)
            await self?.refresh()
            self?.launchBackfill()
            self?.launchAutomaticRefresh()
        }
        startTask = task
        await task.value
        startTask = nil
    }

    func loadCached() async {
        guard !hasLoadedCached else { return }
        hasLoadedCached = true
        do {
            publish(try await client.loadCached())
        } catch {
            state = .failed("无法读取已保存的 AgentVista 数据。")
        }
    }

    // The popover's SwiftUI task owns this loop and cancels it when it closes.
    func refreshWhileMenuBarIsPresented() async {
        while isAutomaticRefreshEnabled && !Task.isCancelled {
            do {
                try await sleeper(.seconds(5))
            } catch {
                return
            }
            guard isAutomaticRefreshEnabled, !Task.isCancelled else { return }
            await refreshUsage()
        }
    }

    func refresh() async {
        if let inFlightManualRefresh {
            await inFlightManualRefresh.value
            return
        }

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.refreshUsage()
        }
        inFlightManualRefresh = task
        await task.value
        inFlightManualRefresh = nil
    }

    func refreshUsage() async {
        if let inFlightRebuild {
            await inFlightRebuild.value
            return
        }
        if let inFlightRefresh {
            await inFlightRefresh.value
            return
        }

        refreshAntigravityQuotaInBackground()
        foregroundRevision &+= 1
        isRefreshing = true
        let client = self.client
        let task = Task { @MainActor [weak self, client] in
            do {
                let firstResult = try await client.refreshUsage()
                let result: DashboardDataResult
                if case .stale = firstResult {
                    // A local index or active rollout can be briefly unavailable while Codex
                    // writes it. Confirm once before exposing a partial result to the UI.
                    result = try await client.refreshUsage()
                } else {
                    result = firstResult
                }
                guard !Task.isCancelled else { return }
                self?.publish(result)
            } catch {
                guard !Task.isCancelled else { return }
                self?.publishRefreshFailure()
            }
        }
        inFlightRefresh = task
        await task.value
        inFlightRefresh = nil
        isRefreshing = false
    }

    private func refreshAntigravityQuotaInBackground() {
        guard quotaRefreshTask == nil else { return }
        let client = self.client
        quotaRefreshTask = Task { @MainActor [weak self, client] in
            defer { self?.quotaRefreshTask = nil }
            do {
                if let result = try await client.refreshAntigravityQuota(), !Task.isCancelled {
                    self?.publish(result)
                }
            } catch {
                // The local quota fallback and usage import remain available.
            }
        }
    }

    func rebuildFromLocalData() async {
        if let inFlightRebuild {
            await inFlightRebuild.value
            return
        }
        if let inFlightRefresh {
            await inFlightRefresh.value
            if let inFlightRebuild {
                await inFlightRebuild.value
                return
            }
        }

        backfillTask?.cancel()
        backfillTask = nil
        foregroundRevision &+= 1
        publicationRevision &+= 1
        isRebuildingData = true
        rebuildProgress = .resetting
        channelTask?.cancel()
        quotaRefreshTask?.cancel()
        channelTask = nil
        channelRefreshPending = false
        isChannelLoading = false
        aggregateSnapshot = nil
        allChannelResult = nil
        channelResults.removeAll()
        sourceSummary = nil
        state = .loading

        let client = self.client
        let task = Task { @MainActor [weak self, client] in
            let progressHandler: CodexImportProgressHandler = { [weak self] progress in
                await self?.updateRebuildProgress(progress)
            }
            do {
                let result = try await client.rebuildFromLocalData(progress: progressHandler)
                guard !Task.isCancelled else { return }
                self?.publish(result)
            } catch {
                guard !Task.isCancelled else { return }
                self?.publicationRevision &+= 1
                self?.state = .failed("无法重新抓取本地数据，请稍后重试。")
            }
        }
        inFlightRebuild = task
        await task.value
        inFlightRebuild = nil
        isRebuildingData = false
        rebuildProgress = nil
    }

    private func updateRebuildProgress(_ progress: CodexImportProgress) {
        guard isRebuildingData else { return }
        rebuildProgress = progress
    }

    func setAutomaticRefreshEnabled(_ isEnabled: Bool) {
        guard isAutomaticRefreshEnabled != isEnabled else { return }
        isAutomaticRefreshEnabled = isEnabled

        if isEnabled {
            guard hasStarted else { return }
            launchAutomaticRefresh()
        } else {
            automaticUsageRefreshTask?.cancel()
            automaticUsageRefreshTask = nil
        }
    }

    func subscriptionPreferenceDidChange() async {
        channelResults.removeAll()
        do {
            publish(try await client.loadCached())
        } catch {
            publishRefreshFailure()
        }
    }

    func antigravityCollectionPreferenceDidChange(isEnabled: Bool) async {
        channelResults.removeAll()
        backfillTask?.cancel()
        backfillTask = nil
        foregroundRevision &+= 1
        if isEnabled {
            await publishAntigravityBeforeCodex(scope: .foreground)
            await publishAntigravityBeforeCodex(scope: .history)
        }
        await refresh()
        if isEnabled { launchBackfill() }
    }

    private func publishAntigravityBeforeCodex(scope: ImportScope) async {
        guard inFlightRefresh == nil, inFlightRebuild == nil else { return }
        let capturedPublicationRevision = publicationRevision
        let capturedForegroundRevision = foregroundRevision
        do {
            guard let result = try await client.refreshAntigravity(scope: scope), !Task.isCancelled,
                  publicationRevision == capturedPublicationRevision,
                  foregroundRevision == capturedForegroundRevision else { return }
            publish(result)
        } catch {
            // The normal refresh reports source failures and still tries Codex.
        }
    }

    private func launchBackfill() {
        guard backfillTask == nil else { return }
        let client = self.client
        let capturedPublicationRevision = publicationRevision
        let capturedForegroundRevision = foregroundRevision
        backfillTask = Task { @MainActor [weak self, client] in
            do {
                let result = try await client.backfillHistory()
                guard !Task.isCancelled,
                      let self,
                      self.publicationRevision == capturedPublicationRevision,
                      self.foregroundRevision == capturedForegroundRevision else {
                    return
                }
                self.publish(result)
            } catch {
                // Foreground state remains authoritative when optional history work fails.
            }
        }
    }

    private func launchAutomaticRefresh() {
        guard isAutomaticRefreshEnabled else { return }
        let sleeper = self.sleeper
        if automaticUsageRefreshTask == nil {
            let interval = usageRefreshInterval
            automaticUsageRefreshTask = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    do {
                        try await sleeper(interval)
                    } catch {
                        return
                    }
                    guard !Task.isCancelled else { return }
                    await self?.refreshUsage()
                }
            }
        }
    }

    private func publish(_ result: DashboardDataResult) {
        publicationRevision &+= 1
        let resolvedResult: DashboardDataResult
        if case .unsupported = result, let aggregateSnapshot, let sourceSummary {
            resolvedResult = .stale(aggregateSnapshot, sourceSummary, "数据格式发生变化，正在显示上次可用数据。")
        } else {
            resolvedResult = result
        }
        allChannelResult = resolvedResult
        switch result {
        case .loaded(let snapshot, _), .stale(let snapshot, _, _): aggregateSnapshot = snapshot
        case .empty: aggregateSnapshot = nil
        case .unsupported: break
        }
        if selectedChannel == .noneSelected {
            switch resolvedResult {
            case .loaded(_, let summary), .stale(_, let summary, _), .empty(let summary):
                sourceSummary = summary
                state = .empty(summary)
            case .unsupported:
                break
            }
            return
        }
        if selectedChannel != .all {
            refreshSelectedChannel(clearCurrent: false)
            return
        }
        apply(resolvedResult)
    }

    private func apply(_ result: DashboardDataResult) {
        switch result {
        case .loaded(let snapshot, let summary):
            sourceSummary = summary
            state = .loaded(snapshot, summary)
        case .empty(let summary):
            sourceSummary = summary
            state = .empty(summary)
        case .stale(let snapshot, let summary, let message):
            sourceSummary = summary
            state = .stale(snapshot, summary, message)
        case .unsupported(let message):
            if let snapshot, let summary = sourceSummary {
                state = .stale(snapshot, summary, "数据格式发生变化，正在显示上次可用数据。")
            } else {
                state = .unsupported(message)
            }
        }
    }

    private func publishRefreshFailure() {
        publicationRevision &+= 1
        if let snapshot, let summary = sourceSummary {
            state = .stale(snapshot, summary, "暂时无法刷新，正在显示上次可用数据。")
        } else {
            state = .failed("暂时无法读取本机数据，请稍后重试。")
        }
    }

    isolated deinit {
        startTask?.cancel()
        inFlightManualRefresh?.cancel()
        inFlightRefresh?.cancel()
        inFlightRebuild?.cancel()
        backfillTask?.cancel()
        automaticUsageRefreshTask?.cancel()
        channelTask?.cancel()
        quotaRefreshTask?.cancel()
    }
}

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

@MainActor
@Observable
final class DashboardStore {
    typealias Sleeper = @Sendable (Duration) async throws -> Void

    private(set) var state: DashboardLoadState = .loading
    private(set) var isRefreshing = false
    private(set) var isRebuildingData = false
    private(set) var rebuildProgress: ImportProgress?
    private(set) var isAutomaticRefreshEnabled: Bool
    private(set) var sourceSummary: SourceSummary?
    private(set) var selectedChannel: UsageChannel = .all
    private(set) var isChannelLoading = false
    private(set) var aggregateSnapshot: DashboardSnapshot?

    private let client: any DashboardDataClient
    private let usageRefreshInterval: Duration
    private let sleeper: Sleeper
    private var hasLoadedCached = false
    private var loadingInitial = false
    private var startupChannelTasks: [UsageChannel: Task<Void, Never>] = [:]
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
        showSelectedChannel()
    }

    private func showSelectedChannel() {
        let channel = selectedChannel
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
        if channel.providers.count == 1, loadingInitial || startupChannelTasks[channel] != nil {
            // The startup read can satisfy the first switch without waiting for the importer.
            if clearCurrent { state = .loading }
            isChannelLoading = true
            return
        }
        if channelTask != nil {
            // A refresh may finish while a channel query is reading an older snapshot.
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
            self?.refreshQuotasInBackground()
            await self?.publishEarlySources(scope: .foreground)
            await self?.publishEarlySources(scope: .history)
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
        loadingInitial = true
        let startedAt = Date()
        do {
            let initial = try await client.loadInitial()
            guard loadingInitial else {
                for task in initial.channels.values { task.cancel() }
                return
            }
            loadingInitial = false
            for (channel, calculation) in initial.channels {
                receiveStartupChannel(channel, calculation: calculation, aggregate: initial.aggregate, cachedAt: startedAt)
            }
            publish(initial.aggregate)
        } catch {
            guard loadingInitial else { return }
            loadingInitial = false
            if selectedChannel.providers.count == 1 {
                refreshSelectedChannel(clearCurrent: true)
            } else {
                state = .failed("无法读取已保存的 AgentVista 数据。")
            }
        }
    }

    private func receiveStartupChannel(
        _ channel: UsageChannel, calculation: Task<DashboardSnapshot?, Never>,
        aggregate: DashboardDataResult, cachedAt: Date
    ) {
        // Bind to the initial aggregate published in this same MainActor turn.
        // A later refresh can reuse the snapshot for display, then update it.
        let revision = publicationRevision &+ 1
        startupChannelTasks[channel] = Task { @MainActor [weak self] in
            let snapshot = await withTaskCancellationHandler {
                await calculation.value
            } onCancel: {
                calculation.cancel()
            }
            guard !Task.isCancelled, let self else { return }
            self.startupChannelTasks[channel] = nil
            if let snapshot, snapshot.channel == channel, self.channelResults[channel] == nil {
                let result: DashboardDataResult?
                switch aggregate {
                case .loaded(_, let summary):
                    result = .loaded(snapshot, summary)
                case .stale(_, let summary, let message):
                    result = .stale(snapshot, summary, message)
                case .empty, .unsupported:
                    result = nil
                }
                if let result {
                    self.channelResults[channel] = CachedChannelResult(
                        result: result, publicationRevision: revision, cachedAt: cachedAt
                    )
                }
            }
            if self.selectedChannel == channel, self.channelTask == nil {
                self.showSelectedChannel()
            }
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

        refreshQuotasInBackground()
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

    private func refreshQuotasInBackground() {
        guard quotaRefreshTask == nil else { return }
        let client = self.client
        quotaRefreshTask = Task { @MainActor [weak self, client] in
            defer { self?.quotaRefreshTask = nil }
            do {
                if let result = try await client.refreshQuotas(), !Task.isCancelled {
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
        invalidateChannelCache()
        sourceSummary = nil
        state = .loading

        let client = self.client
        let task = Task { @MainActor [weak self, client] in
            let progressHandler: ImportProgressHandler = { [weak self] progress in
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

    private func updateRebuildProgress(_ progress: ImportProgress) {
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

    private func invalidateChannelCache() {
        loadingInitial = false
        for task in startupChannelTasks.values { task.cancel() }
        startupChannelTasks.removeAll()
        channelResults.removeAll()
    }

    func subscriptionPreferenceDidChange() async {
        invalidateChannelCache()
        do {
            publish(try await client.loadCached())
        } catch {
            publishRefreshFailure()
        }
    }

    func antigravityCollectionPreferenceDidChange(isEnabled: Bool) async {
        invalidateChannelCache()
        backfillTask?.cancel()
        backfillTask = nil
        foregroundRevision &+= 1
        if isEnabled {
            await publishEarlySources(scope: .foreground)
            await publishEarlySources(scope: .history)
        }
        await refresh()
        if isEnabled { launchBackfill() }
    }

    private func publishEarlySources(scope: ImportScope) async {
        guard inFlightRefresh == nil, inFlightRebuild == nil else { return }
        let capturedPublicationRevision = publicationRevision
        let capturedForegroundRevision = foregroundRevision
        do {
            guard let result = try await client.refreshEarlySources(scope: scope) else { return }
            try await publishBackgroundImport(
                result, publication: capturedPublicationRevision, foreground: capturedForegroundRevision
            )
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
                try await self?.publishBackgroundImport(
                    result, publication: capturedPublicationRevision, foreground: capturedForegroundRevision
                )
            } catch {
                // Foreground state remains authoritative when optional history work fails.
            }
        }
    }

    private func publishBackgroundImport(
        _ result: DashboardDataResult, publication: UInt64, foreground: UInt64
    ) async throws {
        guard !Task.isCancelled, foregroundRevision == foreground else { return }
        guard publicationRevision != publication else {
            publish(result)
            return
        }
        // A quota or preference read can now finish during import. Keep its
        // settings and pick up the commits that arrived after its snapshot.
        let revision = publicationRevision
        let latest = try await client.loadCached()
        guard !Task.isCancelled, foregroundRevision == foreground, publicationRevision == revision else { return }
        publish(latest)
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
        if channelTask == nil && startupChannelTasks[selectedChannel] == nil && !loadingInitial {
            isChannelLoading = false
        }
        if let snapshot, let summary = sourceSummary {
            state = .stale(snapshot, summary, "暂时无法刷新，正在显示上次可用数据。")
        } else {
            state = .failed("暂时无法读取本机数据，请稍后重试。")
        }
    }

    isolated deinit {
        startTask?.cancel()
        for task in startupChannelTasks.values { task.cancel() }
        inFlightManualRefresh?.cancel()
        inFlightRefresh?.cancel()
        inFlightRebuild?.cancel()
        backfillTask?.cancel()
        automaticUsageRefreshTask?.cancel()
        channelTask?.cancel()
        quotaRefreshTask?.cancel()
    }
}

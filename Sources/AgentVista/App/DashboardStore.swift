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
    private let refreshCoordinator: DashboardRefreshCoordinator
    private let channelCache = DashboardChannelCache()
    private var publicationRevision: UInt64 = 0
    private var foregroundRevision: UInt64 = 0
    private var backfillTask: Task<Void, Never>?
    private var channelTask: Task<Void, Never>?
    private var quotaRefreshTask: Task<Void, Never>?
    private var channelRefreshPending = false
    private var allChannelResult: DashboardDataResult?

    init(
        client: any DashboardDataClient,
        usageRefreshInterval: Duration = .seconds(60),
        automaticRefreshEnabled: Bool = true,
        sleeper: @escaping DashboardRefreshCoordinator.Sleeper = { duration in
            try await ContinuousClock().sleep(for: duration)
        }
    ) {
        self.client = client
        refreshCoordinator = DashboardRefreshCoordinator(interval: usageRefreshInterval, sleeper: sleeper)
        isAutomaticRefreshEnabled = automaticRefreshEnabled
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
        cancelChannelQuery()
        showSelectedChannel()
    }

    private func cancelChannelQuery() {
        channelTask?.cancel()
        channelTask = nil
        channelRefreshPending = false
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
        } else {
            switch channelCache.lookup(channel, revision: publicationRevision) {
            case .current(let result):
                isChannelLoading = false
                apply(result)
            case .needsRefresh(let result):
                apply(result)
                refreshSelectedChannel(clearCurrent: false)
            case .miss:
                refreshSelectedChannel(clearCurrent: true)
            }
        }
    }

    func toggleChannel(_ provider: UsageProvider) {
        selectChannel(selectedChannel.toggling(provider))
    }

    private func refreshSelectedChannel(clearCurrent: Bool) {
        let channel = selectedChannel
        if channelCache.isPrewarming(channel) {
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
                    self.channelCache.store(result, for: channel, revision: queryRevision)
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
        await refreshCoordinator.start { [weak self] in
            await self?.loadCached()
            self?.refreshQuotasInBackground()
            await self?.publishEarlySources(scope: .foreground)
            await self?.publishEarlySources(scope: .history)
            await self?.refresh()
            self?.launchBackfill()
        }
        updateAutomaticRefresh()
    }

    func loadCached() async {
        guard channelCache.beginInitialLoad() else { return }
        do {
            let initial = try await client.loadInitial()
            // Bind warmups to the aggregate published in this same MainActor turn.
            let accepted = channelCache.acceptInitial(initial, revision: publicationRevision &+ 1) { [weak self] channel in
                guard let self, self.selectedChannel == channel, self.channelTask == nil else { return }
                self.showSelectedChannel()
            }
            if accepted { publish(initial.aggregate) }
        } catch {
            guard channelCache.failInitialLoad() else { return }
            if selectedChannel.providers.count == 1 {
                refreshSelectedChannel(clearCurrent: true)
            } else {
                state = .failed("无法读取已保存的 AgentVista 数据。")
            }
        }
    }

    func refreshWhileMenuBarIsPresented() async {
        await refreshCoordinator.refreshWhileMenuBarIsPresented(
            whileEnabled: { isAutomaticRefreshEnabled },
            refresh: { await self.refreshUsage() }
        )
    }

    func refresh() async {
        await refreshUsage()
    }

    func refreshUsage() async {
        await refreshCoordinator.refresh { [weak self] in
            await self?.performRefresh()
        }
    }

    private func performRefresh() async {
        refreshQuotasInBackground()
        foregroundRevision &+= 1
        isRefreshing = true
        defer { isRefreshing = false }
        do {
            var result = try await client.refreshUsage()
            // Confirm a transient partial read before publishing it to the UI.
            if case .stale = result {
                try Task.checkCancellation()
                result = try await client.refreshUsage()
            }
            guard !Task.isCancelled else { return }
            publish(result)
        } catch {
            guard !Task.isCancelled else { return }
            publishRefreshFailure()
        }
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
        await refreshCoordinator.rebuild { [weak self] in
            await self?.performRebuild()
        }
    }

    private func performRebuild() async {
        backfillTask?.cancel()
        backfillTask = nil
        foregroundRevision &+= 1
        publicationRevision &+= 1
        isRebuildingData = true
        rebuildProgress = .resetting
        quotaRefreshTask?.cancel()
        isChannelLoading = false
        aggregateSnapshot = nil
        allChannelResult = nil
        invalidateChannelCache()
        sourceSummary = nil
        state = .loading

        defer {
            isRebuildingData = false
            rebuildProgress = nil
        }
        do {
            let result = try await client.rebuildFromLocalData { [weak self] progress in
                await self?.updateRebuildProgress(progress)
            }
            guard !Task.isCancelled else { return }
            publish(result)
        } catch {
            guard !Task.isCancelled else { return }
            publicationRevision &+= 1
            state = .failed("无法重新抓取本地数据，请稍后重试。")
        }
    }

    private func updateRebuildProgress(_ progress: ImportProgress) {
        guard isRebuildingData else { return }
        rebuildProgress = progress
    }

    func setAutomaticRefreshEnabled(_ isEnabled: Bool) {
        guard isAutomaticRefreshEnabled != isEnabled else { return }
        isAutomaticRefreshEnabled = isEnabled

        updateAutomaticRefresh()
    }

    private func updateAutomaticRefresh() {
        refreshCoordinator.updateAutomaticRefresh(enabled: isAutomaticRefreshEnabled) { [weak self] in
            await self?.refreshUsage()
        }
    }

    private func invalidateChannelCache() {
        cancelChannelQuery()
        channelCache.invalidate()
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
        guard !refreshCoordinator.hasPendingWork else { return }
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
        if channelTask == nil && !channelCache.isPrewarming(selectedChannel) {
            isChannelLoading = false
        }
        if let snapshot, let summary = sourceSummary {
            state = .stale(snapshot, summary, "暂时无法刷新，正在显示上次可用数据。")
        } else {
            state = .failed("暂时无法读取本机数据，请稍后重试。")
        }
    }

    isolated deinit {
        backfillTask?.cancel()
        channelTask?.cancel()
        quotaRefreshTask?.cancel()
    }
}

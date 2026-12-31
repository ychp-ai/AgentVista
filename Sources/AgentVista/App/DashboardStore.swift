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
    private let displayClock: DashboardDisplayClock
    private var publishedState: DashboardLoadState = .loading {
        didSet { scheduleBoundary() }
    }
    private var publishedAggregate: DashboardSnapshot? {
        didSet { scheduleBoundary() }
    }
    @ObservationIgnored private var periodReload: Task<Void, Never>?

    var state: DashboardLoadState {
        switch publishedState {
        case .loaded(let snapshot, let summary):
            return .loaded(snapshot.displayed(at: displayClock.now), summary)
        case .stale(let snapshot, let summary, let message):
            return .stale(snapshot.displayed(at: displayClock.now), summary, message)
        case .failed, .loading, .empty, .unsupported: return publishedState
        }
    }

    private(set) var isRefreshing = false
    private(set) var isRebuildingData = false
    private(set) var rebuildProgress: ImportProgress?
    private(set) var isAutomaticRefreshEnabled: Bool
    private var quotaAutomaticRefreshEnabled: Bool?
    private var pollsQuotas: Bool { quotaAutomaticRefreshEnabled ?? isAutomaticRefreshEnabled }
    private(set) var sourceSummary: SourceSummary?
    private(set) var selectedChannel: UsageChannel = .all
    private let preferences: UserDefaults?
    private(set) var isChannelLoading = false
    var aggregateSnapshot: DashboardSnapshot? {
        publishedAggregate?.displayed(at: displayClock.now)
    }

    private let client: any DashboardDataClient
    private let refreshCoordinator: DashboardRefreshCoordinator
    private let channelCache: DashboardChannelCache
    private let publication: DashboardPublicationPolicy
    private var backfillTask: Task<Void, Never>?
    private var channelTask: Task<Void, Never>?
    private var quotaRefreshTask: Task<Void, Never>?
    private var activeQuotaServices: Set<SubscriptionService> = []
    private var pendingQuotaServices: Set<SubscriptionService> = []
    private var pendingChannelUpdate: DashboardUpdate?
    private var refreshFailed = false

    init(
        client: any DashboardDataClient,
        usageRefreshInterval: Duration = .seconds(60),
        automaticRefreshEnabled: Bool = true,
        sleeper: @escaping DashboardRefreshCoordinator.Sleeper = { duration in
            try await ContinuousClock().sleep(for: duration)
        },
        preferences: UserDefaults? = nil
    ) {
        self.client = client
        displayClock = DashboardDisplayClock(client: client)
        channelCache = DashboardChannelCache { client.cacheContext }
        publication = DashboardPublicationPolicy { try await client.loadCached() }
        refreshCoordinator = DashboardRefreshCoordinator(interval: usageRefreshInterval, sleeper: sleeper)
        isAutomaticRefreshEnabled = automaticRefreshEnabled
        self.preferences = preferences
        quotaAutomaticRefreshEnabled = preferences?.object(forKey: AppPreferenceKeys.quotaAutomaticRefreshEnabled) as? Bool
        selectedChannel = preferences.map { UsageChannel.persisted(from: $0) } ?? .all
    }

    static func live() -> DashboardStore {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let codexRoot = home.appendingPathComponent(".codex", isDirectory: true)
        AppIdentityMigration.migrateQuotaScopeDefaults()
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
                antigravityCLIInstalled: { AntigravityCLIQuotaReader.executable(home: home) != nil },
                antigravityQuotaFetcher: { observedAt, calendar in
                    await AntigravityCLIQuotaReader.fetch(home: home, observedAt: observedAt, calendar: calendar)
                },
                antigravityModelFetcher: { observedAt in
                    await AntigravityCLIQuotaReader.fetchModels(home: home, observedAt: observedAt)
                },
                modelUsageHome: home,
                glm: .glm(home: home),
                deepSeek: .deepSeek(home: home)
            )
        } catch {
            client = UnavailableDashboardDataClient()
        }
        let automaticRefreshEnabled = UserDefaults.standard.object(
            forKey: AppPreferenceKeys.automaticRefreshEnabled
        ) as? Bool ?? true
        let store = DashboardStore(
            client: client,
            automaticRefreshEnabled: automaticRefreshEnabled,
            preferences: .standard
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

    private var publishedSnapshot: DashboardSnapshot? {
        switch publishedState {
        case .loaded(let snapshot, _), .stale(let snapshot, _, _): snapshot
        case .loading, .empty, .failed, .unsupported: nil
        }
    }

    var snapshot: DashboardSnapshot? {
        publishedSnapshot?.displayed(at: displayClock.now)
    }

    private func scheduleBoundary() {
        displayClock.schedule(aggregate: publishedAggregate, selected: publishedSnapshot) { [weak self] in
            self?.timeDidChange()
        }
    }

    func timeDidChange() {
        displayClock.invalidate()
        scheduleBoundary()
        reloadChangedPeriods()
    }

    private func reloadChangedPeriods() {
        guard !isRebuildingData, let origin = (publishedAggregate ?? publishedSnapshot)?.cacheContext,
              !client.cacheContext.hasSamePeriods(as: origin) else { return }
        periodReload?.cancel()
        periodReload = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            do {
                try await self.publication.reloadForPreferences(publish: self.publish)
            } catch {
                self.publishRefreshFailure(remember: false)
            }
        }
    }

    func selectChannel(_ channel: UsageChannel) {
        guard selectedChannel != channel else {
            timeDidChange()
            return
        }
        selectedChannel = channel
        if let preferences { channel.save(to: preferences) }
        cancelChannelQuery()
        // The final rebuilt aggregate will resolve whichever selection is current.
        guard !isRebuildingData else { return }
        showSelectedChannel()
    }

    private func cancelChannelQuery() {
        channelTask?.cancel()
        channelTask = nil
        pendingChannelUpdate = nil
    }

    private func showSelectedChannel() {
        let channel = selectedChannel
        if channel == .noneSelected {
            isChannelLoading = false
            publishedState = .empty(sourceSummary ?? SourceSummary(
                cli: .missing, desktop: .missing, index: .missing, lastSuccessfulRefresh: nil
            ))
        } else {
            switch channelCache.lookup(channel, revision: publication.revision) {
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

    private func refreshSelectedChannel(clearCurrent: Bool, update: DashboardUpdate? = nil) {
        let channel = selectedChannel
        if channelCache.isPrewarming(channel) {
            // The startup read can satisfy the first switch without waiting for the importer.
            if clearCurrent { publishedState = .loading }
            isChannelLoading = true
            return
        }
        if channelTask != nil {
            // A refresh may finish while a channel query is reading an older snapshot.
            // Let that query finish before scheduling one follow-up with newer data.
            pendingChannelUpdate = update
            return
        }
        if clearCurrent { publishedState = .loading }
        isChannelLoading = true
        let client = self.client
        let queryRevision = publication.revision
        channelTask = Task { @MainActor [weak self, client] in
            do {
                let result: DashboardDataResult
                if let project = update?.project {
                    result = try await project(channel)
                } else {
                    result = try await client.loadCached(channel: channel)
                }
                guard !Task.isCancelled, let self, self.selectedChannel == channel else { return }
                self.channelTask = nil
                self.isChannelLoading = false
                if channel == .all {
                    self.publish(DashboardUpdate(aggregate: result))
                } else {
                    self.channelCache.store(result, for: channel, revision: queryRevision)
                    self.apply(result)
                }
                self.runPendingChannelRefresh()
            } catch {
                guard !Task.isCancelled, let self, self.selectedChannel == channel else { return }
                self.channelTask = nil
                self.isChannelLoading = false
                self.publishRefreshFailure(remember: false)
                self.runPendingChannelRefresh()
            }
        }
    }

    private func runPendingChannelRefresh() {
        guard let update = pendingChannelUpdate else { return }
        pendingChannelUpdate = nil
        refreshSelectedChannel(clearCurrent: false, update: update)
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
        guard !isRebuildingData, channelCache.beginInitialLoad() else { return }
        let started = publication.version
        do {
            let initial = try await client.loadInitial()
            guard publication.acceptsRead(started) else {
                for task in initial.channels.values { task.cancel() }
                finishObsoleteInitialRead()
                return
            }
            // Bind warmups to the aggregate published in this same MainActor turn.
            let accepted = channelCache.acceptInitial(initial, revision: publication.nextRevision) { [weak self] channel in
                guard let self, self.selectedChannel == channel, self.channelTask == nil else { return }
                self.showSelectedChannel()
            }
            if accepted { publish(DashboardUpdate(aggregate: initial.aggregate)) }
        } catch {
            guard publication.acceptsRead(started) else {
                finishObsoleteInitialRead()
                return
            }
            guard channelCache.failInitialLoad() else { return }
            if selectedChannel.providers.count == 1 {
                refreshSelectedChannel(clearCurrent: true)
            } else {
                publishedState = .failed(error as? LiveDashboardDataError == .pendingForkReconciliation
                    ? "Codex 分叉用量尚未核对完成，请稍后刷新。" : "无法读取已保存的 AgentVista 数据。")
            }
        }
    }

    private func finishObsoleteInitialRead() {
        // A selected channel may still be waiting for the discarded warmup.
        guard channelCache.failInitialLoad(), selectedChannel.providers.count == 1 else { return }
        showSelectedChannel()
    }

    func refreshWhileMenuBarIsPresented() async {
        await refreshCoordinator.refreshWhileMenuBarIsPresented(
            whileEnabled: { isAutomaticRefreshEnabled },
            refresh: { await self.refreshAutomatically(localOnly: true) }
        )
    }

    func refresh() async {
        await refreshUsage()
    }

    func refreshQuotas() {
        refreshQuotasInBackground(in: .quotas)
    }

    private func refreshAutomatically(localOnly: Bool = false) async {
        let scope = DashboardRefreshScope.automatic(
            in: preferences, usage: isAutomaticRefreshEnabled, quotas: pollsQuotas && !localOnly
        )
        guard !scope.isEmpty else { return }
        await refreshUsage(in: scope)
    }

    func refreshUsage(in scope: DashboardRefreshScope = .all) async {
        await refreshCoordinator.refresh(in: scope) { [weak self] in
            await self?.performRefresh(in: scope)
        }
    }

    private func performRefresh(in scope: DashboardRefreshScope) async {
        refreshQuotasInBackground(in: scope)
        guard !scope.usageProviders.isEmpty else { return }
        publication.beginForeground()
        let started = publication.version
        isRefreshing = true
        defer { isRefreshing = false }
        var result: DashboardUpdate
        do {
            result = try await client.refreshForDisplay(in: scope)
            // Confirm a transient partial read before publishing it to the UI.
            if case .stale = result.aggregate, result.shouldConfirmPartialRead {
                try Task.checkCancellation()
                result = try await client.refreshForDisplay(in: scope)
            }
        } catch {
            guard publication.acceptsForeground(started) else { return }
            publishRefreshFailure()
            return
        }
        do {
            try await publication.receive(result, from: .refresh, since: started, publish: publishRefresh)
        } catch {
            // Only a still-current revalidation can throw here, even if the import is obsolete.
            publishRefreshFailure()
        }
    }

    var isRefreshingQuotas: Bool { quotaRefreshTask != nil }

    private func refreshQuotasInBackground(in scope: DashboardRefreshScope = .all) {
        guard !isRebuildingData else { return }
        // Codex quota is part of its local import. A manual pass may request
        // additional account observations while a narrower poll is running.
        let requested = scope.quotaServices
        guard !requested.isEmpty else { return }
        guard quotaRefreshTask == nil else {
            pendingQuotaServices.formUnion(requested.subtracting(activeQuotaServices))
            return
        }
        activeQuotaServices = requested
        let client = self.client
        quotaRefreshTask = Task { @MainActor [weak self, client] in
            defer { self?.finishQuotaRefresh() }
            do {
                guard try await client.updateQuotaObservations(in: scope), !Task.isCancelled, let self else { return }
                try await self.publication.reloadForQuota(publish: self.publish)
            } catch {
                // The local quota fallback and usage import remain available.
            }
        }
    }

    private func finishQuotaRefresh() {
        quotaRefreshTask = nil
        activeQuotaServices.removeAll()
        let pending = pendingQuotaServices
        pendingQuotaServices.removeAll()
        if !Task.isCancelled, !pending.isEmpty {
            refreshQuotasInBackground(in: .init(quotaServices: pending))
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
        invalidateReads(.rebuild)
        isRebuildingData = true
        rebuildProgress = .resetting
        quotaRefreshTask?.cancel()
        isChannelLoading = false
        publishedAggregate = nil
        refreshFailed = false
        sourceSummary = nil
        publishedState = .loading

        defer {
            isRebuildingData = false
            rebuildProgress = nil
        }
        let started = publication.version
        do {
            let result = try await client.rebuildFromLocalData { [weak self] progress in
                await self?.updateRebuildProgress(progress)
            }
            try await publication.receive(
                DashboardUpdate(aggregate: result), from: .rebuild, since: started, publish: publishRefresh
            )
        } catch {
            guard !Task.isCancelled else { return }
            publication.advanceRevision()
            publishedState = .failed("无法重新抓取本地数据，请稍后重试。")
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

    func setQuotaAutomaticRefreshEnabled(_ isEnabled: Bool) {
        quotaAutomaticRefreshEnabled = isEnabled
        updateAutomaticRefresh()
    }

    private func updateAutomaticRefresh() {
        refreshCoordinator.updateAutomaticRefresh(enabled: isAutomaticRefreshEnabled || pollsQuotas) { [weak self] in
            await self?.refreshAutomatically()
        }
    }

    private func invalidateReads(_ reason: DashboardPublicationPolicy.Invalidation) {
        periodReload?.cancel()
        publication.invalidate(reason)
        cancelChannelQuery()
        channelCache.invalidate()
    }

    func subscriptionPreferenceDidChange() async {
        invalidateReads(.subscription)
        guard !isRebuildingData else { return }
        do {
            try await publication.reloadForPreferences(publish: publish)
        } catch {
            publishRefreshFailure()
        }
    }

    func antigravityCollectionPreferenceDidChange(isEnabled: Bool) async {
        invalidateReads(.collection)
        backfillTask?.cancel()
        backfillTask = nil
        if isEnabled {
            await publishEarlySources(scope: .foreground)
            await publishEarlySources(scope: .history)
        }
        await refreshUsage(in: .init(usageProviders: [.antigravity]))
        if isEnabled { launchBackfill() }
    }

    func modelUsagePreferenceDidChange(_ service: AccountService) async {
        invalidateReads(.collection)
        await refreshUsage(in: .init(usageProviders: [service.usageProvider]))
    }

    func quotaSettingsDidChange(_ target: SubscriptionService) async {
        invalidateReads(.collection)
        guard !isRebuildingData else { return }
        if activeQuotaServices.contains(target) {
            // The in-flight response may belong to the old key. Recheck after it finishes.
            pendingQuotaServices.insert(target)
        } else {
            refreshQuotasInBackground(in: .init(quotaServices: [target]))
        }
        // Immediately drop a disabled or replaced account, even while its request is pending.
        do {
            try await publication.reloadForQuota(publish: publish)
        } catch {
            publishRefreshFailure()
        }
    }

    private func publishEarlySources(scope: ImportScope) async {
        guard !refreshCoordinator.hasPendingWork else { return }
        let started = publication.version
        do {
            guard let result = try await client.refreshEarlySources(scope: scope) else { return }
            try await publication.receive(
                DashboardUpdate(aggregate: result), from: .backgroundImport, since: started, publish: publish
            )
        } catch {
            // The normal refresh reports source failures and still tries Codex.
        }
    }

    private func launchBackfill() {
        guard !isRebuildingData, backfillTask == nil else { return }
        let client = self.client
        let started = publication.version
        backfillTask = Task { @MainActor [weak self, client] in
            do {
                let result = try await client.backfillHistory()
                guard let self else { return }
                try await self.publication.receive(
                    DashboardUpdate(aggregate: result), from: .backgroundImport, since: started, publish: self.publish
                )
            } catch {
                // Foreground state remains authoritative when optional history work fails.
            }
        }
    }

    private func publishRefresh(_ update: DashboardUpdate) {
        refreshFailed = false
        publish(update)
    }

    private func publish(_ update: DashboardUpdate) {
        // A result can arrive after midnight or a clock notification that
        // preceded the first publication. Re-read only the committed data.
        defer { reloadChangedPeriods() }
        let result = update.aggregate
        publication.advanceRevision()
        let resolvedResult: DashboardDataResult
        if case .unsupported = result, let aggregateSnapshot = publishedAggregate, let sourceSummary,
           channelCache.canDisplay(aggregateSnapshot) {
            resolvedResult = .stale(aggregateSnapshot, sourceSummary, "数据格式发生变化，正在显示上次可用数据。")
        } else {
            resolvedResult = result
        }
        channelCache.store(resolvedResult, for: .all, revision: publication.revision)
        switch resolvedResult {
        case .loaded(let snapshot, _), .stale(let snapshot, _, _): publishedAggregate = snapshot
        case .empty, .unsupported: publishedAggregate = nil
        }
        if selectedChannel == .noneSelected {
            switch resolvedResult {
            case .loaded(_, let summary), .stale(_, let summary, _), .empty(let summary):
                sourceSummary = summary
                publishedState = .empty(summary)
            case .unsupported:
                break
            }
            return
        }
        if selectedChannel != .all {
            refreshSelectedChannel(clearCurrent: false, update: update)
            return
        }
        cancelChannelQuery()
        isChannelLoading = false
        apply(resolvedResult)
    }

    private func apply(_ result: DashboardDataResult) {
        switch result {
        case .loaded(let snapshot, let summary):
            sourceSummary = summary
            publishedState = refreshFailed ? .stale(snapshot, summary, Self.refreshWarning) : .loaded(snapshot, summary)
        case .empty(let summary):
            sourceSummary = summary
            publishedState = refreshFailed ? .failed(Self.readError) : .empty(summary)
        case .stale(let snapshot, let summary, let message):
            sourceSummary = summary
            publishedState = .stale(snapshot, summary, message)
        case .unsupported(let message):
            if let snapshot = publishedSnapshot, let summary = sourceSummary, channelCache.canDisplay(snapshot) {
                publishedState = .stale(snapshot, summary, "数据格式发生变化，正在显示上次可用数据。")
            } else {
                publishedState = .unsupported(message)
            }
        }
    }

    private static let refreshWarning = "暂时无法刷新，正在显示上次可用数据。"

    private static let readError = "暂时无法读取本机数据，请稍后重试。"

    private func publishRefreshFailure(remember: Bool = true) {
        if remember { refreshFailed = true }
        if let aggregateSnapshot = publishedAggregate, !channelCache.canDisplay(aggregateSnapshot) {
            self.publishedAggregate = nil
        }
        publication.advanceRevision()
        if channelTask == nil && !channelCache.isPrewarming(selectedChannel) {
            isChannelLoading = false
        }
        if let snapshot = publishedSnapshot, let summary = sourceSummary, channelCache.canDisplay(snapshot) {
            publishedState = .stale(snapshot, summary, Self.refreshWarning)
        } else {
            publishedState = .failed(Self.readError)
        }
    }

    isolated deinit {
        periodReload?.cancel()
        backfillTask?.cancel()
        channelTask?.cancel()
        quotaRefreshTask?.cancel()
    }
}

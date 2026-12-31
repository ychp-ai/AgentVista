import AppKit
import SwiftUI
import Foundation
import XCTest
import os
@testable import AgentVista

@MainActor
final class DashboardChannelCacheTests: XCTestCase {
    func testCrossingUsageDayInvalidatesBothChannelAndAggregate() {
        let cache = DashboardChannelCache()
        for channel in [UsageChannel.codex, .all] {
            cache.store(.empty(.fixture), for: channel, revision: 1, at: Date(timeIntervalSince1970: 86_399))
            guard case .miss = cache.lookup(channel, revision: 1, at: Date(timeIntervalSince1970: 86_401)) else {
                return XCTFail("The previous day's totals must not be reused")
            }
        }
    }

    func testOlderSnapshotCanBeDisplayedUntilItsQuotaResets() {
        let cache = DashboardChannelCache()
        let start = Date(timeIntervalSince1970: 10_000)
        let quota = QuotaSnapshot(
            id: "7d", title: "7d", remaining: 0.5, resetText: "", resetsAt: start.addingTimeInterval(90)
        )
        let snapshot = DashboardSnapshot.fixture(todayTokens: 370, quotas: [quota], channel: .codex)
        cache.store(.stale(snapshot, .fixture, "Partial"), for: .codex, revision: 5, at: start)

        guard case .current(.stale(let current, _, _)) = cache.lookup(
            .codex, revision: 5, at: start.addingTimeInterval(59)
        ) else { return XCTFail("Keep the source warning on a current cache hit") }
        XCTAssertEqual(current.todayTokens, 370)
        for seconds in [-1.0, 60, 89] {
            guard case .needsRefresh(.stale(let previous, _, _)) = cache.lookup(
                .codex, revision: 5, at: start.addingTimeInterval(seconds)
            ) else { return XCTFail("Expected a visible snapshot and revalidation at \(seconds)s") }
            XCTAssertEqual(previous.todayTokens, 370)
        }
        guard case .miss = cache.lookup(.codex, revision: 5, at: start.addingTimeInterval(90)) else {
            return XCTFail("A reset quota must not be shown even while refreshing")
        }
    }

    func testInvalidatingDuringInitialReadRejectsLateAggregateAndCancelsItsWarmup() {
        let cache = DashboardChannelCache()
        let (waiting, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let task = Task<DashboardSnapshot?, Never> {
            for await _ in waiting { break }
            return .fixture(todayTokens: 123, channel: .codex)
        }
        let initial = InitialDashboardData(
            aggregate: .loaded(.fixture(todayTokens: 500), .fixture), channels: [.codex: task]
        )
        XCTAssertTrue(cache.beginInitialLoad())
        XCTAssertTrue(cache.isPrewarming(.codex))
        cache.invalidate()
        XCTAssertFalse(cache.acceptInitial(initial, revision: 1) { _ in XCTFail("Invalidated warmup published") })
        XCTAssertTrue(task.isCancelled)
        XCTAssertFalse(cache.isPrewarming(.codex))
    }
}

@MainActor
final class DashboardStoreTests: XCTestCase {
    func testReleasingStoreCancelsPendingStartupCalculation() async {
        let (waiting, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let task = Task<DashboardSnapshot?, Never> {
            for await _ in waiting { break }
            return .fixture(todayTokens: 123, channel: .antigravity)
        }
        let client = CachingChannelDashboardDataClient(initialChannels: [.antigravity: task])
        var store: DashboardStore? = DashboardStore(client: client, automaticRefreshEnabled: false)
        weak let owner = store
        await store?.loadCached()
        store = nil
        await eventually { owner == nil && task.isCancelled }
    }

    func testWarmChannelsFinishIndependentlyAndRespectRapidSwitches() async {
        let (codexWait, codexReady) = AsyncStream<Void>.makeStream()
        let (agyWait, agyReady) = AsyncStream<Void>.makeStream()
        let client = CachingChannelDashboardDataClient(initialChannels: [
            .codex: Task {
                for await _ in codexWait { break }
                return .fixture(todayTokens: 700, channel: .codex)
            },
            .antigravity: Task {
                for await _ in agyWait { break }
                return .fixture(todayTokens: 300, channel: .antigravity)
            }
        ])
        let store = DashboardStore(client: client, automaticRefreshEnabled: false)
        await store.loadCached()
        store.selectChannel(.codex)
        store.selectChannel(.antigravity)
        agyReady.finish()
        await eventually { store.snapshot?.todayTokens == 300 && !store.isChannelLoading }
        XCTAssertEqual(store.snapshot?.channel, .antigravity)
        XCTAssertEqual(store.aggregateSnapshot?.todayTokens, 1_000)
        codexReady.finish()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(store.snapshot?.channel, .antigravity)
        store.selectChannel(.codex)
        await eventually { store.snapshot?.todayTokens == 700 }
        store.selectChannel(.antigravity)
        XCTAssertEqual(store.snapshot?.todayTokens, 300)
        let queries = await client.channelQueryCount
        XCTAssertEqual(queries, 0)
    }

    func testStartupCodexShowsMatchingSnapshotAndRefreshesIfAggregateAdvanced() async {
        let (blocked, release) = AsyncStream<Void>.makeStream()
        let client = CachingChannelDashboardDataClient(initialChannels: [.codex: Task {
            for await _ in blocked { break }
            return .fixture(todayTokens: 400, channel: .codex)
        }])
        let store = DashboardStore(client: client, automaticRefreshEnabled: false)
        await store.loadCached()
        store.selectChannel(.codex)
        XCTAssertNil(store.snapshot)
        await store.refreshUsage()
        XCTAssertEqual(store.aggregateSnapshot?.todayTokens, 1_100)
        let initialQueries = await client.channelQueryCount
        XCTAssertEqual(initialQueries, 0)
        await client.pauseNextChannelQuery()
        release.finish()
        await eventually { await client.channelQueryIsPaused }
        XCTAssertEqual(store.snapshot?.todayTokens, 400)
        XCTAssertTrue(store.isChannelLoading)
        await client.resumeChannelQuery()
        await eventually { store.snapshot?.todayTokens == 450 && !store.isChannelLoading }
        let finalQueries = await client.channelQueryCount
        XCTAssertEqual(finalQueries, 1)
    }

    func testChangingPreferencesCancelsBothStartupChannelsAndRejectsLateResults() async {
        let (blocked, release) = AsyncStream<Void>.makeStream()
        let calculation = Task<DashboardSnapshot?, Never> {
            for await _ in blocked { break }
            return .fixture(todayTokens: 50, channel: .codex)
        }
        let (agyWait, agyRelease) = AsyncStream<Void>.makeStream()
        let agyCalculation = Task<DashboardSnapshot?, Never> {
            for await _ in agyWait { break }
            return .fixture(todayTokens: 30, channel: .antigravity)
        }
        let client = CachingChannelDashboardDataClient(initialChannels: [
            .codex: calculation, .antigravity: agyCalculation
        ])
        let store = DashboardStore(client: client, automaticRefreshEnabled: false)
        await store.loadCached()
        store.selectChannel(.codex)
        await store.subscriptionPreferenceDidChange()
        release.finish()
        agyRelease.finish()
        await eventually { store.snapshot?.todayTokens == 400 && !store.isChannelLoading }
        XCTAssertTrue(calculation.isCancelled)
        XCTAssertTrue(agyCalculation.isCancelled)
        XCTAssertEqual(store.snapshot?.channel, .codex)
        store.selectChannel(.antigravity)
        await eventually { store.snapshot?.channel == .antigravity && !store.isChannelLoading }
        XCTAssertEqual(store.snapshot?.todayTokens, 400)
    }

    func testExpiredStartupQuotaIsNeverDisplayedWhileFreshQueryIsPending() async {
        let client = CachingChannelDashboardDataClient(initialChannels: [.codex: Task {
            let quota = QuotaSnapshot(
                id: "7d", title: "7d", remaining: 0.5, resetText: "", resetsAt: .distantPast
            )
            return .fixture(todayTokens: 50, quotas: [quota], channel: .codex)
        }])
        let store = DashboardStore(client: client, automaticRefreshEnabled: false)
        await store.loadCached()
        await client.pauseNextChannelQuery()
        store.selectChannel(.codex)
        await eventually { await client.channelQueryIsPaused }
        XCTAssertNil(store.snapshot)
        await client.resumeChannelQuery()
        await eventually { store.snapshot?.todayTokens == 400 && !store.isChannelLoading }
    }

    func testMissingStartupCodexFallsBackOnlyIfStillSelected() async {
        let (blocked, release) = AsyncStream<Void>.makeStream()
        let client = CachingChannelDashboardDataClient(initialChannels: [.codex: Task {
            for await _ in blocked { break }
            return nil
        }])
        let store = DashboardStore(client: client, automaticRefreshEnabled: false)
        await store.loadCached()
        store.selectChannel(.codex)
        store.selectChannel(.all)
        release.finish()
        XCTAssertEqual(store.snapshot?.todayTokens, 1_000)
        store.selectChannel(.codex)
        await eventually { store.snapshot?.todayTokens == 400 && !store.isChannelLoading }
        let count = await client.channelQueryCount
        XCTAssertEqual(count, 1)
    }

    func testChannelSwitchIgnoresOlderQueriesAndRefreshKeepsAggregateCurrent() async {
        let client = ChannelDashboardDataClient()
        let store = DashboardStore(client: client, automaticRefreshEnabled: false)
        await store.loadCached()
        XCTAssertEqual(store.selectedChannel, .all)
        XCTAssertEqual(store.snapshot?.todayTokens, 1_000)

        store.selectChannel(.codex)
        await eventually { await client.isFirstChannelWaiting }
        XCTAssertNil(store.snapshot)
        store.selectChannel(.antigravity)
        await eventually { store.snapshot?.channel == .antigravity }
        XCTAssertEqual(store.snapshot?.todayTokens, 400)
        XCTAssertEqual(store.aggregateSnapshot?.todayTokens, 1_000)

        await client.resumeFirstChannel()
        await Task.yield()
        XCTAssertEqual(store.snapshot?.channel, .antigravity)

        await store.refresh()
        await eventually { store.snapshot?.todayTokens == 450 }
        XCTAssertEqual(store.aggregateSnapshot?.todayTokens, 1_100)
        await client.makeNextRefreshUnsupported()
        await store.refresh()
        await eventually { !store.isChannelLoading }
        store.selectChannel(.all)
        XCTAssertEqual(store.snapshot?.todayTokens, 1_100)
        if case .stale = store.state {} else { XCTFail("The aggregate snapshot must retain the unsupported warning") }
        XCTAssertFalse(store.isChannelLoading)
    }

    func testChannelButtonsToggleIndependentlyAndPreserveAggregateSnapshot() async {
        let client = ChannelDashboardDataClient()
        let store = DashboardStore(client: client, automaticRefreshEnabled: false)
        await store.loadCached()
        XCTAssertTrue(store.selectedChannel.includes(.codex))
        XCTAssertTrue(store.selectedChannel.includes(.antigravity))
        XCTAssertTrue(store.selectedChannel.includes(.glm))
        XCTAssertTrue(store.selectedChannel.includes(.deepSeek))
        store.toggleChannel(.deepSeek)
        store.toggleChannel(.codex)
        await eventually { store.snapshot?.channel == UsageChannel(providers: [.antigravity, .glm]) }
        XCTAssertEqual(store.selectedChannel, UsageChannel(providers: [.antigravity, .glm]))
        store.toggleChannel(.antigravity)
        await eventually { store.snapshot?.channel == .glm }
        XCTAssertEqual(store.selectedChannel, .glm)
        store.toggleChannel(.glm)
        XCTAssertEqual(store.selectedChannel, .noneSelected)
        XCTAssertNil(store.snapshot)
        XCTAssertEqual(store.aggregateSnapshot?.todayTokens, 1_000)
        await store.refresh()
        XCTAssertEqual(store.selectedChannel, .noneSelected)
        XCTAssertNil(store.snapshot)
        XCTAssertEqual(store.aggregateSnapshot?.todayTokens, 1_100)

        store.toggleChannel(.glm)
        await eventually { store.snapshot?.channel == .glm }
        store.toggleChannel(.antigravity)
        store.toggleChannel(.codex)
        store.toggleChannel(.deepSeek)
        XCTAssertEqual(store.selectedChannel, .all)
        XCTAssertEqual(store.snapshot?.todayTokens, 1_100)
        XCTAssertEqual(UsageChannel.noneSelected.toggling(.codex), .codex)
    }

    @MainActor
    func testChannelSelectionPersistsAcrossStoreRecreations() async {
        let suite = "ChannelPersistence-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        // Without stored preferences the store starts with every channel selected.
        let first = DashboardStore(client: ChannelDashboardDataClient(), automaticRefreshEnabled: false)
        XCTAssertEqual(first.selectedChannel, .all)

        let persisted = DashboardStore(
            client: ChannelDashboardDataClient(), automaticRefreshEnabled: false, preferences: defaults
        )
        XCTAssertEqual(persisted.selectedChannel, .all)
        persisted.toggleChannel(.codex)
        persisted.toggleChannel(.glm)
        persisted.toggleChannel(.deepSeek)
        XCTAssertEqual(persisted.selectedChannel, .antigravity)
        XCTAssertEqual(defaults.object(forKey: AppPreferenceKeys.usageChannelCodex) as? Bool, false)
        XCTAssertEqual(defaults.object(forKey: AppPreferenceKeys.usageChannel(.glm)) as? Bool, false)
        XCTAssertEqual(defaults.object(forKey: AppPreferenceKeys.usageChannelAntigravity) as? Bool, true)

        let reopened = DashboardStore(
            client: ChannelDashboardDataClient(), automaticRefreshEnabled: false, preferences: defaults
        )
        XCTAssertEqual(reopened.selectedChannel, .antigravity)
        reopened.toggleChannel(.codex)
        XCTAssertEqual(reopened.selectedChannel, UsageChannel(providers: [.antigravity, .codex]))
    }

    func testSubscriptionChangeReplacesObsoleteChannelReadWithoutWaitingForItsResult() async {
        let client = ContendedChannelDashboardDataClient()
        let store = DashboardStore(client: client, automaticRefreshEnabled: false)
        await store.loadCached()
        store.selectChannel(.codex)
        await eventually { await client.isFirstChannelWaiting }
        await store.refresh()

        // The previous query captured 400 tokens with the old settings and ignores cancellation.
        await store.subscriptionPreferenceDidChange()
        await eventually { store.snapshot?.todayTokens == 410 && !store.isChannelLoading }
        await client.resumeFirstChannel()
        await Task.yield()
        store.selectChannel(.all)
        store.selectChannel(.codex)
        XCTAssertEqual(store.snapshot?.todayTokens, 410)
        XCTAssertFalse(store.isChannelLoading)
    }

    func testRepeatedRefreshDoesNotStarveChannelSelection() async {
        let client = ContendedChannelDashboardDataClient()
        let store = DashboardStore(client: client, automaticRefreshEnabled: false)
        await store.loadCached()
        store.selectChannel(.antigravity)
        await eventually { await client.isFirstChannelWaiting }

        for _ in 0..<3 { await store.refresh() }
        let queriesWhileWaiting = await client.channelQueryCount
        XCTAssertEqual(queriesWhileWaiting, 1)
        XCTAssertTrue(store.isChannelLoading)

        await client.resumeFirstChannel()
        await eventually { store.snapshot?.todayTokens == 430 && !store.isChannelLoading }
        let finalQueryCount = await client.channelQueryCount
        XCTAssertEqual(finalQueryCount, 2)
        XCTAssertEqual(store.aggregateSnapshot?.todayTokens, 1_030)
    }

    func testChannelCacheShowsMatchingDataImmediatelyAndRefreshesAfterAggregateChanges() async {
        let client = CachingChannelDashboardDataClient()
        let store = DashboardStore(client: client, automaticRefreshEnabled: false)
        await store.loadCached()
        store.selectChannel(.antigravity)
        await eventually { store.snapshot?.todayTokens == 400 }

        store.selectChannel(.all)
        store.selectChannel(.antigravity)
        XCTAssertEqual(store.snapshot?.channel, .antigravity)
        XCTAssertEqual(store.snapshot?.todayTokens, 400)
        XCTAssertFalse(store.isChannelLoading)
        let cachedQueryCount = await client.channelQueryCount
        XCTAssertEqual(cachedQueryCount, 1)

        store.selectChannel(.all)
        await store.refresh()
        await client.pauseNextChannelQuery()
        store.selectChannel(.antigravity)
        XCTAssertEqual(store.snapshot?.todayTokens, 400)
        XCTAssertTrue(store.isChannelLoading)
        await eventually { await client.channelQueryIsPaused }
        await client.resumeChannelQuery()
        await eventually { store.snapshot?.todayTokens == 450 && !store.isChannelLoading }
        let refreshedQueryCount = await client.channelQueryCount
        XCTAssertEqual(refreshedQueryCount, 2)
    }

    func testQuotaExpiresWhileIdleOrWhileAnalysisIsInFlightWithoutImport() async throws {
        for slow in [false, true] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let db = root.appendingPathComponent("usage.sqlite")
            try seedLocalUsageWithWeeklyQuota(at: db)
            let clock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_999))
            let gate = LiveSerializationProbe()
            let client = try LiveDashboardDataClient(
                codexRootURL: root, databaseURL: db, now: { clock.withLock { $0 } }, calendar: UsageCalendar.utc,
                beforeImport: { _ in XCTFail("Time changes must not start an import") },
                analyze: { input in
                    if slow { await gate.pause() }
                    return try input.snapshot()
                }
            )
            let store = DashboardStore(client: client, automaticRefreshEnabled: false)
            let load = Task { await store.loadCached() }
            if slow {
                await eventually { await gate.foregroundImportIsPaused }
            } else {
                await load.value
                XCTAssertEqual(store.snapshot?.visibleQuotas.count, 1)
            }
            let prior = store.snapshot
            let reset = Date(timeIntervalSince1970: 2_000)
            clock.withLock { $0 = reset }
            await gate.resumeForegroundImport()
            await load.value
            XCTAssertEqual(store.snapshot?.visibleQuotas.count, 0)
            XCTAssertEqual(store.aggregateSnapshot?.quotas.count, 0)
            let status = StatusItemPresentation(snapshot: prior ?? store.snapshot, configuration: .standard, now: reset)
            XCTAssertTrue(status.metrics.isEmpty)
            store.selectChannel(.all)
            XCTAssertEqual(store.snapshot?.visibleQuotas.count, 0)
            guard case .loaded(let snapshot, _) = store.state else { return XCTFail() }
            XCTAssertTrue(snapshot.quotas.isEmpty)
        }
    }

    func testClockCrossingMidnightDuringFirstReadRevalidatesOnce() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let database = root.appendingPathComponent("usage.sqlite")
        try seedLocalUsageWithWeeklyQuota(at: database)
        let clock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 86_399))
        let gate = LiveSerializationProbe()
        let client = try LiveDashboardDataClient(
            codexRootURL: root, databaseURL: database, now: { clock.withLock { $0 } }, calendar: UsageCalendar.utc,
            beforeImport: { _ in XCTFail() }, beforeQuery: { await gate.recordQueryEntry() },
            analyze: { input in
                if input.window.now.timeIntervalSince1970 < 86_400 { await gate.pause() }
                return try input.snapshot()
            }
        )
        let store = DashboardStore(client: client, automaticRefreshEnabled: false)
        let read = Task { await store.loadCached() }
        await eventually { await gate.foregroundImportIsPaused }
        clock.withLock { $0 = Date(timeIntervalSince1970: 86_401) }
        store.timeDidChange()
        await gate.resumeForegroundImport()
        await read.value
        await eventually { store.snapshot?.todayTokens == 0 }
        XCTAssertEqual(store.snapshot?.totalTokens, 10)
        let reads = await gate.queryEntryCount
        XCTAssertEqual(reads, 2)
    }

    func testClockChangeRefreshesLocalPeriodsWithoutStartingSources() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let database = root.appendingPathComponent("usage.sqlite")
        try seedLocalUsageWithWeeklyQuota(at: database)
        let clock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_999))
        let client = try LiveDashboardDataClient(
            codexRootURL: root, databaseURL: database, now: { clock.withLock { $0 } }, calendar: UsageCalendar.utc,
            beforeImport: { _ in XCTFail("A day change must not rescan files") }
        )
        let store = DashboardStore(client: client, automaticRefreshEnabled: false)
        await store.loadCached()
        let total = try XCTUnwrap(store.snapshot?.totalTokens)
        XCTAssertGreaterThan(total, 0)
        XCTAssertEqual(store.snapshot?.todayTokens, total)
        clock.withLock { $0 = Date(timeIntervalSince1970: 86_401) }
        store.timeDidChange()
        await eventually { store.snapshot?.todayTokens == 0 }
        XCTAssertEqual(store.snapshot?.totalTokens, total)
        XCTAssertTrue(store.snapshot?.visibleQuotas.isEmpty == true)
    }

    func testReturningToAllAfterQuotaResetReadsCommittedData() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = root.appendingPathComponent("usage.sqlite")
        try seedLocalUsageWithWeeklyQuota(at: db)
        let clock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_999))
        let client = try LiveDashboardDataClient(
            codexRootURL: root, databaseURL: db, now: { clock.withLock { $0 } }, calendar: UsageCalendar.utc
        )
        let store = DashboardStore(client: client, automaticRefreshEnabled: false)
        await store.loadCached()
        XCTAssertEqual(store.snapshot?.visibleQuotas.count, 1)
        clock.withLock { $0 = Date(timeIntervalSince1970: 2_001) }
        store.selectChannel(.codex)
        await eventually { !store.isChannelLoading }
        XCTAssertEqual(store.snapshot?.visibleQuotas.count, 0)
        store.selectChannel(.all)
        XCTAssertTrue(store.snapshot?.visibleQuotas.isEmpty ?? true)
        await eventually { !store.isChannelLoading }
        XCTAssertEqual(store.snapshot?.visibleQuotas.count, 0)
        XCTAssertEqual(store.aggregateSnapshot?.visibleQuotas.count, 0)
    }

    func testChannelSelectionCannotClearRefreshFailure() async {
        let client = FakeDashboardDataClient(
            loadResult: .loaded(.fixture(todayTokens: 17), .fixture),
            refreshResults: [.loaded(.fixture(todayTokens: 19), .fixture)], refreshFailure: .fixture
        )
        let store = DashboardStore(client: client, automaticRefreshEnabled: false)
        await store.loadCached()
        await store.refreshUsage()
        guard case .stale = store.state else { return XCTFail() }
        store.selectChannel(.noneSelected)
        store.selectChannel(.all)
        await eventually { !store.isChannelLoading }
        guard case .stale = store.state else { return XCTFail("Still waiting for a successful refresh") }
        XCTAssertEqual(store.snapshot?.todayTokens, 17)
        await client.clearRefreshFailure()
        await store.refreshUsage()
        guard case .loaded = store.state else { return XCTFail("A successful refresh must clear the warning") }
        XCTAssertEqual(store.snapshot?.todayTokens, 19)
    }

    func testExpiredSnapshotIsNotRestoredByErrorFallbacks() async {
        let quota = QuotaSnapshot(
            id: "7d", title: "7d", remaining: 0.5, resetText: "", resetsAt: Date(timeIntervalSince1970: 2_000)
        )
        for unsupported in [false, true] {
            let client = FakeDashboardDataClient(
                loadResult: .loaded(.fixture(todayTokens: 17, quotas: [quota]), .fixture),
                refreshResults: [.unsupported("fixture")], refreshFailure: unsupported ? nil : .fixture
            )
            client.clock.withLock { $0 = Date(timeIntervalSince1970: 1_999) }
            let store = DashboardStore(client: client, automaticRefreshEnabled: false)
            await store.loadCached()
            XCTAssertEqual(store.snapshot?.quotas.count, 1)
            client.clock.withLock { $0 = Date(timeIntervalSince1970: 2_000) }
            await store.refreshUsage()
            switch (unsupported, store.state) {
            case (false, .failed), (true, .unsupported): break
            default: XCTFail("An error cannot restore a snapshot with expired quotas")
            }
            XCTAssertNil(store.aggregateSnapshot)
        }
    }

    func testExpiredQuotaIsNotReusedFromChannelCache() async {
        let expiredQuota = QuotaSnapshot(
            id: "agy-7d", title: "7d", remaining: 0.5, resetText: "",
            resetsAt: Date(timeIntervalSince1970: 1), provider: .antigravity
        )
        let client = CachingChannelDashboardDataClient(quota: expiredQuota)
        let store = DashboardStore(client: client, automaticRefreshEnabled: false)
        await store.loadCached()
        store.selectChannel(.antigravity)
        await eventually { store.snapshot?.channel == .antigravity }
        store.selectChannel(.all)
        await client.pauseNextChannelQuery()
        store.selectChannel(.antigravity)
        XCTAssertNil(store.snapshot)
        XCTAssertTrue(store.isChannelLoading)
        await eventually { await client.channelQueryIsPaused }
        await client.resumeChannelQuery()
        await eventually { !store.isChannelLoading }
    }

    func testPreferenceChangesDiscardCachedChannelSnapshots() async {
        let client = CachingChannelDashboardDataClient()
        let store = DashboardStore(client: client, automaticRefreshEnabled: false)
        await store.loadCached()
        store.selectChannel(.antigravity)
        await eventually { store.snapshot?.channel == .antigravity }
        store.selectChannel(.all)

        await store.subscriptionPreferenceDidChange()
        await client.pauseNextChannelQuery()
        store.selectChannel(.antigravity)
        XCTAssertNil(store.snapshot)
        await eventually { await client.channelQueryIsPaused }
        await client.resumeChannelQuery()
        await eventually { !store.isChannelLoading }
        store.selectChannel(.all)

        await store.antigravityCollectionPreferenceDidChange(isEnabled: false)
        await client.pauseNextChannelQuery()
        store.selectChannel(.antigravity)
        XCTAssertNil(store.snapshot)
        await eventually { await client.channelQueryIsPaused }
        await client.resumeChannelQuery()
        await eventually { !store.isChannelLoading }
    }

    func testMenuBarOutputTokenRateKeepsLastCompletedReplyEvenWhenRefreshIsStale() {
        let rate = OutputTokenRate(outputTokens: 600, durationMilliseconds: 30_000,
                                        measuredAt: Date(timeIntervalSince1970: 0))
        let snapshot = DashboardSnapshot(
            planName: "Plus", updatedText: "刚刚刷新", periods: [], quotas: [],
            outputTokenRate: rate, models: [], dailyUsage: []
        )
        XCTAssertEqual(MenuBarOutputTokenRate.latest(for: .loaded(snapshot, .fixture)), rate)
        XCTAssertEqual(MenuBarOutputTokenRate.latest(for: .stale(snapshot, .fixture, "失败")), rate)
        XCTAssertNil(MenuBarOutputTokenRate.latest(for: .loaded(.fixture(todayTokens: 42), .fixture)))
        XCTAssertNil(MenuBarOutputTokenRate.latest(for: .loading))
        XCTAssertNil(MenuBarOutputTokenRate.latest(for: .failed("失败")))
    }

    func testMenuBarRefreshUpdatesEveryFiveSecondsAndStopsWhenCancelled() async {
        let sleeper = SuspendedSleeper()
        let client = FakeDashboardDataClient(
            loadResult: .empty(.fixture), refreshResults: [.loaded(.fixture(todayTokens: 42), .fixture)]
        )
        let store = DashboardStore(client: client, sleeper: { try await sleeper.sleep(for: $0) })
        let task = Task { await store.refreshWhileMenuBarIsPresented() }
        await eventually { await sleeper.callCount == 1 }
        await sleeper.resumeNext()
        await eventually { await sleeper.callCount == 2 }
        XCTAssertEqual(store.snapshot?.todayTokens, 42)
        let durations = await sleeper.requestedDurations
        XCTAssertEqual(durations, [.seconds(5), .seconds(5)])
        task.cancel()
        await task.value
        let refreshCount = await client.refreshCount
        XCTAssertEqual(refreshCount, 1)
    }

    func testChannelRefreshChoicesAreIndependentOfCollectionAndDashboardFilters() throws {
        let suite = "ChannelRefresh-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func selected(usage: Bool = true, quotas: Bool = true) -> DashboardRefreshScope {
            .automatic(in: defaults, usage: usage, quotas: quotas)
        }
        XCTAssertEqual(selected().usageProviders, [.codex, .antigravity, .glm, .deepSeek])
        XCTAssertEqual(selected().quotaServices, [.antigravity])
        defaults.set(true, forKey: AppPreferenceKeys.glmCollectionEnabled)
        defaults.set(true, forKey: AppPreferenceKeys.deepSeekCollectionEnabled)
        UsageChannel.noneSelected.save(to: defaults)
        XCTAssertEqual(selected(), .all)
        XCTAssertEqual(selected(usage: false), .quotas)
        XCTAssertEqual(selected(quotas: false), .local)
        XCTAssertTrue(selected(usage: false, quotas: false).isEmpty)
        defaults.set(false, forKey: AppPreferenceKeys.antigravityCollectionEnabled)
        defaults.set(false, forKey: AppPreferenceKeys.automaticRefresh(.codex))
        XCTAssertEqual(selected().usageProviders, [.glm, .deepSeek])
        defaults.set(false, forKey: AppPreferenceKeys.glmUsageEnabled)
        defaults.set(false, forKey: AppPreferenceKeys.deepSeekUsageEnabled)
        XCTAssertEqual(selected(), .quotas)
        defaults.set(true, forKey: AppPreferenceKeys.antigravityCollectionEnabled)
        defaults.set(false, forKey: AppPreferenceKeys.antigravityQuotaEnabled)
        defaults.set(false, forKey: AppPreferenceKeys.deepSeekCollectionEnabled)
        XCTAssertEqual(selected().usageProviders, [.antigravity])
        XCTAssertEqual(selected().quotaServices, [.glm])
        XCTAssertEqual(UsageChannel.persisted(from: defaults), .noneSelected)
    }

    func testOptOutsArePreservedOnceWhenQuotaSettingsSplitFromUsage() throws {
        let suite = "SplitQuota-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: AppPreferenceKeys.antigravityCollectionEnabled)
        defaults.set(false, forKey: AppPreferenceKeys.automaticRefreshEnabled)
        AppIdentityMigration.migrateQuotaScopeDefaults(defaults: defaults)
        defaults.set(true, forKey: AppPreferenceKeys.antigravityCollectionEnabled)
        defaults.set(true, forKey: AppPreferenceKeys.automaticRefreshEnabled)
        AppIdentityMigration.migrateQuotaScopeDefaults(defaults: defaults)
        let prefs = AntigravityPreferences.load(from: defaults)
        XCTAssertTrue(prefs.isCollectionEnabled)
        XCTAssertFalse(prefs.isQuotaEnabled)
        XCTAssertEqual(defaults.object(forKey: AppPreferenceKeys.quotaAutomaticRefreshEnabled) as? Bool, false)
    }

    func testMenuBarPollReadsCurrentChoicesAndManualRefreshStillCoversAllServices() async throws {
        let suite = "MenuBarPolling-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: AppPreferenceKeys.automaticRefresh(.codex))
        defaults.set(false, forKey: AppPreferenceKeys.automaticRefresh(.antigravity))
        defaults.set(false, forKey: AppPreferenceKeys.automaticRefresh(.glm))
        defaults.set(false, forKey: AppPreferenceKeys.automaticRefresh(.deepSeek))
        defaults.set(true, forKey: AppPreferenceKeys.glmCollectionEnabled)
        let sleeper = SuspendedSleeper()
        let client = FakeDashboardDataClient(
            loadResult: .empty(.fixture), refreshResults: [.empty(.fixture), .empty(.fixture)]
        )
        let store = DashboardStore(client: client, sleeper: { try await sleeper.sleep(for: $0) }, preferences: defaults)
        let task = Task { await store.refreshWhileMenuBarIsPresented() }
        defer { task.cancel() }
        await eventually { await sleeper.callCount == 1 }
        await sleeper.resumeNext()
        await eventually { await sleeper.callCount == 2 }
        await eventually { !store.isRefreshingQuotas }
        let quotas = await client.quotaScopes
        let local = await client.refreshCount
        XCTAssertTrue(quotas.isEmpty, "The five-second usage poll must never query accounts")
        XCTAssertEqual(local, 0)

        await sleeper.resumeNext()
        await eventually { await sleeper.callCount == 3 }
        defaults.set(true, forKey: AppPreferenceKeys.automaticRefresh(.codex))
        await sleeper.resumeNext()
        await eventually { await sleeper.callCount == 4 }
        task.cancel()
        await task.value
        await store.refresh()
        await eventually { !store.isRefreshingQuotas }
        let passes = await client.localScopes
        let requests = await client.quotaScopes
        XCTAssertEqual(passes, [.init(usageProviders: [.codex]), .all])
        XCTAssertEqual(requests, [.all])
    }

    func testUsageAndQuotaSettingsDispatchIndependentManualRefreshes() async {
        let client = FakeDashboardDataClient(loadResult: .empty(.fixture), refreshResults: [.empty(.fixture)])
        let store = DashboardStore(client: client, automaticRefreshEnabled: false)
        await store.refreshUsage(in: .local)
        let before = await client.quotaScopes
        XCTAssertTrue(before.isEmpty)
        store.refreshQuotas()
        await eventually { !store.isRefreshingQuotas }
        await store.quotaSettingsDidChange(.deepSeek)
        await eventually { !store.isRefreshingQuotas }
        let local = await client.localScopes
        let requests = await client.quotaScopes
        XCTAssertEqual(local, [.local])
        XCTAssertEqual(requests, [.quotas, .init(quotaServices: [.deepSeek])])
    }

    func testUsageTimerCanPauseWhileAutomaticQuotaPollingContinues() async throws {
        let suite = "IndependentPolling-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: AppPreferenceKeys.quotaAutomaticRefreshEnabled)
        defaults.set(true, forKey: AppPreferenceKeys.deepSeekCollectionEnabled)
        defaults.set(false, forKey: AppPreferenceKeys.antigravityQuotaEnabled)
        let sleeper = SuspendedSleeper()
        let client = FakeDashboardDataClient(loadResult: .empty(.fixture), refreshResults: [.empty(.fixture)])
        let store = DashboardStore(client: client, automaticRefreshEnabled: false,
                                   sleeper: { try await sleeper.sleep(for: $0) }, preferences: defaults)
        await store.start()
        await eventually { await sleeper.callCount == 1 }
        await eventually { !store.isRefreshingQuotas }
        await sleeper.resumeNext()
        await eventually { await sleeper.callCount == 2 }
        await eventually { !store.isRefreshingQuotas }
        let local = await client.localScopes
        let requests = await client.quotaScopes
        XCTAssertEqual(local, [.all])
        XCTAssertEqual(requests.last, .init(quotaServices: [.deepSeek]))
        store.setQuotaAutomaticRefreshEnabled(false)
        await eventually { await sleeper.cancellationCount == 1 }
    }

    func testManualRefreshIncludesSourcesOmittedByPendingAutomaticPass() async {
        let client = FakeDashboardDataClient(
            loadResult: .empty(.fixture), refreshResults: [.empty(.fixture), .empty(.fixture)], pauseRefresh: true
        )
        let store = DashboardStore(client: client)
        await client.pauseQuotaRead()
        let poll = Task { await store.refreshUsage(in: .init(usageProviders: [.codex], quotaServices: [.glm])) }
        await eventually { await client.readIsPaused }
        await eventually { await client.refreshCount == 1 }
        let manual = Task { await store.refresh() }
        await Task.yield()
        await client.resumeRefresh()
        await poll.value
        await eventually { await client.refreshCount == 2 }
        await client.resumeRefresh()
        await manual.value
        await client.finishRead(.success(.empty(.fixture)))
        await eventually { !store.isRefreshingQuotas }
        let passes = await client.localScopes
        let requests = await client.quotaScopes
        XCTAssertEqual(passes, [.init(usageProviders: [.codex], quotaServices: [.glm]), .all])
        XCTAssertEqual(requests.last?.quotaServices, [.antigravity, .deepSeek])
    }

    func testMenuBarRefreshHonorsDisabledAutomaticRefresh() async {
        let sleeper = SuspendedSleeper()
        let client = FakeDashboardDataClient(loadResult: .empty(.fixture), refreshResults: [])
        let store = DashboardStore(client: client, automaticRefreshEnabled: false,
            sleeper: { try await sleeper.sleep(for: $0) })
        await store.refreshWhileMenuBarIsPresented()
        let sleepCount = await sleeper.callCount
        let refreshCount = await client.refreshCount
        XCTAssertEqual(sleepCount, 0)
        XCTAssertEqual(refreshCount, 0)
    }

    func testDailyDetailPopoverKeepsSizeAcrossDataAndExpandedModels() {
        let empty = DailyUsage(id: "2026-09-18", day: "9/18", total: 0)
        let host = NSHostingView(rootView: DailyUsageHoverCard(
            usage: empty, dateText: empty.id, showsModelDetails: .constant(false)
        ))
        let initialSize = host.fittingSize
        XCTAssertGreaterThan(initialSize.width, 0)
        XCTAssertGreaterThan(initialSize.height, 0)

        var populated = DailyUsage(
            id: empty.id, day: empty.day, total: 1_000,
            estimatedCostUSD: 0.01,
            modelEntries: [ModelUsageEntry(
                model: "test-model", totalTokens: 1_000, uncachedInputTokens: 800,
                cachedInputTokens: 100, visibleOutputTokens: 80, reasoningTokens: 20,
                share: 1, estimatedCostUSD: 0.01
            )]
        )
        populated.quotaStatistics = DailyQuotaStatistics(
            changes: [DailyQuotaChange(id: "sample", observedAt: Date(timeIntervalSince1970: 0),
                remaining: 0.8, reason: "额度消耗")],
            consumedPercentagePoints: 2, matchedTokens: 1_000
        )
        for expanded in [false, true, false] {
            host.rootView = DailyUsageHoverCard(
                usage: populated, dateText: populated.id, showsModelDetails: .constant(expanded)
            )
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(host.fittingSize.width, initialSize.width, accuracy: 0.5)
            XCTAssertEqual(host.fittingSize.height, initialSize.height, accuracy: 0.5,
                "Changing daily detail content must not resize the native popover")
        }
    }

    func testNativeTooltipConfigurationAppliesDelayWithinOneSecond() throws {
        let key = "NSInitialToolTipDelay"
        let suiteName = "AppTooltipConfigurationTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        AppTooltipConfiguration.apply(to: defaults)

        let delay = try XCTUnwrap(defaults.object(forKey: key) as? Int)
        XCTAssertGreaterThan(delay, 0)
        XCTAssertLessThanOrEqual(delay, 1_000)
    }

    func testSubscriptionPreferenceChangeReloadsCachedDataWithoutRefreshingSources() async {
        let client = FakeDashboardDataClient(
            loadResult: .loaded(.fixture(todayTokens: 23), .fixture),
            refreshResults: []
        )
        let store = DashboardStore(client: client, usageRefreshInterval: .seconds(60))

        await store.subscriptionPreferenceDidChange()

        guard case let .loaded(snapshot, _) = store.state else {
            return XCTFail("Expected cached data to be republished")
        }
        XCTAssertEqual(snapshot.todayTokens, 23)
        let loadCachedCount = await client.loadCachedCount
        let refreshCount = await client.refreshCount
        XCTAssertEqual(loadCachedCount, 1)
        XCTAssertEqual(refreshCount, 0)
    }

    func testOnlyLatestSubscriptionReadCanPublish() async {
        let client = FakeDashboardDataClient(
            loadResult: .loaded(.fixture(todayTokens: 23), .fixture), refreshResults: []
        )
        let store = DashboardStore(client: client, automaticRefreshEnabled: false)
        await client.pauseNextRead()
        let older = Task { await store.subscriptionPreferenceDidChange() }
        await eventually { await client.readIsPaused }
        await store.subscriptionPreferenceDidChange()
        XCTAssertEqual(store.snapshot?.todayTokens, 23)

        await client.finishRead(.success(.loaded(.fixture(todayTokens: 10), .fixture)))
        await older.value
        XCTAssertEqual(store.snapshot?.todayTokens, 23)
        XCTAssertEqual(store.aggregateSnapshot?.todayTokens, 23)
    }

    func testLateSubscriptionFailureDoesNotMarkRebuiltDataStale() async {
        let client = FakeDashboardDataClient(
            loadResult: .empty(.fixture), refreshResults: [],
            rebuildResult: .loaded(.fixture(todayTokens: 84), .fixture)
        )
        let store = DashboardStore(client: client, automaticRefreshEnabled: false)
        await client.pauseNextRead()
        let older = Task { await store.subscriptionPreferenceDidChange() }
        await eventually { await client.readIsPaused }
        await store.rebuildFromLocalData()
        await client.finishRead(.failure(.fixture))
        await older.value

        guard case let .loaded(snapshot, _) = store.state else { return XCTFail("Expected rebuilt data") }
        XCTAssertEqual(snapshot.todayTokens, 84)
    }

    func testSubscriptionChangesDuringRebuildReadLatestSettingsOnceAfterReplay() async {
        let client = FakeDashboardDataClient(
            loadResult: .loaded(.fixture(todayTokens: 92), .fixture), refreshResults: [],
            rebuildResult: .loaded(.fixture(todayTokens: 84), .fixture), pauseRebuild: true
        )
        let store = DashboardStore(client: client, automaticRefreshEnabled: false)
        let rebuild = Task { await store.rebuildFromLocalData() }
        await eventually { await client.rebuildCount == 1 }

        await store.subscriptionPreferenceDidChange()
        await store.subscriptionPreferenceDidChange()
        XCTAssertNil(store.snapshot)
        XCTAssertNil(store.aggregateSnapshot)
        let readsDuringReplay = await client.loadCachedCount
        XCTAssertEqual(readsDuringReplay, 0)

        await client.resumeRebuild()
        await rebuild.value
        let reads = await client.loadCachedCount
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(store.snapshot?.todayTokens, 92)
        XCTAssertEqual(store.aggregateSnapshot?.todayTokens, 92)
    }

    func testRefreshFinishingAfterSubscriptionChangeRereadsImportedData() async {
        let client = FakeDashboardDataClient(
            loadResult: .loaded(.fixture(todayTokens: 23), .fixture),
            refreshResults: [.loaded(.fixture(todayTokens: 10), .fixture)], pauseRefresh: true
        )
        let store = DashboardStore(client: client, automaticRefreshEnabled: false)
        let refresh = Task { await store.refresh() }
        await eventually { await client.refreshCount == 1 }
        await store.subscriptionPreferenceDidChange()
        XCTAssertEqual(store.snapshot?.todayTokens, 23)
        await client.setCachedResult(.loaded(.fixture(todayTokens: 31), .fixture))
        await client.resumeRefresh()
        await refresh.value

        let reads = await client.loadCachedCount
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(store.snapshot?.todayTokens, 31)
        XCTAssertEqual(store.aggregateSnapshot?.todayTokens, 31)
    }

    func testLateRefreshFailureDoesNotMarkNewSubscriptionResultStale() async {
        let client = FakeDashboardDataClient(
            loadResult: .loaded(.fixture(todayTokens: 23), .fixture),
            refreshResults: [], refreshFailure: .fixture, pauseRefresh: true
        )
        let store = DashboardStore(client: client, automaticRefreshEnabled: false)
        let refresh = Task { await store.refresh() }
        await eventually { await client.refreshCount == 1 }
        await store.subscriptionPreferenceDidChange()
        await client.resumeRefresh()
        await refresh.value
        guard case let .loaded(snapshot, _) = store.state else { return XCTFail("Expected updated settings") }
        XCTAssertEqual(snapshot.todayTokens, 23)
    }

    func testCurrentRefreshRevalidationFailureMarksSubscriptionResultStale() async {
        let client = FakeDashboardDataClient(
            loadResult: .loaded(.fixture(todayTokens: 23), .fixture),
            refreshResults: [.loaded(.fixture(todayTokens: 10), .fixture)], pauseRefresh: true
        )
        let store = DashboardStore(client: client, automaticRefreshEnabled: false)
        let refresh = Task { await store.refresh() }
        await eventually { await client.refreshCount == 1 }
        await store.subscriptionPreferenceDidChange()
        await client.pauseNextRead()
        await client.resumeRefresh()
        await eventually { await client.readIsPaused }
        await client.finishRead(.failure(.fixture))
        await refresh.value

        guard case let .stale(snapshot, _, _) = store.state else { return XCTFail("Expected stale fallback") }
        XCTAssertEqual(snapshot.todayTokens, 23)
        XCTAssertEqual(store.aggregateSnapshot?.todayTokens, 23)
    }

    func testSubscriptionEditDuringRebuildRevalidationSupersedesObsoleteFailure() async {
        let client = FakeDashboardDataClient(
            loadResult: .loaded(.fixture(todayTokens: 92), .fixture), refreshResults: [],
            rebuildResult: .loaded(.fixture(todayTokens: 84), .fixture), pauseRebuild: true
        )
        let store = DashboardStore(client: client, automaticRefreshEnabled: false)
        let rebuild = Task { await store.rebuildFromLocalData() }
        await eventually { await client.rebuildCount == 1 }
        await store.subscriptionPreferenceDidChange()
        await client.pauseNextRead()
        await client.resumeRebuild()
        await eventually { await client.readIsPaused }

        await store.subscriptionPreferenceDidChange()
        await client.finishRead(.failure(.fixture))
        await rebuild.value
        guard case let .loaded(snapshot, _) = store.state else { return XCTFail("Expected latest settings") }
        XCTAssertEqual(snapshot.todayTokens, 92)
        XCTAssertFalse(store.isRebuildingData)
    }

    func testOlderSubscriptionReadCannotReplaceCompletedRefresh() async {
        let client = FakeDashboardDataClient(
            loadResult: .empty(.fixture), refreshResults: [.loaded(.fixture(todayTokens: 84), .fixture)]
        )
        let store = DashboardStore(client: client, automaticRefreshEnabled: false)
        await client.pauseNextRead()
        let older = Task { await store.subscriptionPreferenceDidChange() }
        await eventually { await client.readIsPaused }
        await store.refresh()
        await client.finishRead(.success(.loaded(.fixture(todayTokens: 10), .fixture)))
        await older.value

        XCTAssertEqual(store.snapshot?.todayTokens, 84)
        XCTAssertEqual(store.aggregateSnapshot?.todayTokens, 84)
    }

    func testLateStartupReadCannotReplaceCompletedRefresh() async {
        let client = FakeDashboardDataClient(
            loadResult: .empty(.fixture), refreshResults: [.loaded(.fixture(todayTokens: 84), .fixture)]
        )
        let store = DashboardStore(client: client, automaticRefreshEnabled: false)
        await client.pauseNextRead()
        let startup = Task { await store.loadCached() }
        await eventually { await client.readIsPaused }
        await store.refresh()
        await client.finishRead(.success(.loaded(.fixture(todayTokens: 10), .fixture)))
        await startup.value
        XCTAssertEqual(store.snapshot?.todayTokens, 84)
        XCTAssertEqual(store.aggregateSnapshot?.todayTokens, 84)
    }

    func testChannelChangeDuringRebuildDefersReadUntilReplayFinishes() async {
        let client = FakeDashboardDataClient(
            loadResult: .loaded(.fixture(todayTokens: 10), .fixture), refreshResults: [],
            rebuildResult: .loaded(.fixture(todayTokens: 84), .fixture), pauseRebuild: true
        )
        let store = DashboardStore(client: client, automaticRefreshEnabled: false)
        let rebuild = Task { await store.rebuildFromLocalData() }
        await eventually { await client.rebuildCount == 1 }
        store.selectChannel(.noneSelected)
        store.selectChannel(.all)
        XCTAssertFalse(store.isChannelLoading)
        XCTAssertNil(store.snapshot)

        await client.resumeRebuild()
        await rebuild.value
        let reads = await client.loadCachedCount
        XCTAssertEqual(reads, 0)
        XCTAssertEqual(store.snapshot?.todayTokens, 84)
    }

    func testNewerRefreshSupersedesPendingAllChannelRead() async {
        let client = FakeDashboardDataClient(
            loadResult: .empty(.fixture), refreshResults: [.loaded(.fixture(todayTokens: 84), .fixture)]
        )
        let store = DashboardStore(client: client, automaticRefreshEnabled: false)
        store.selectChannel(.noneSelected)
        await client.pauseNextRead()
        store.selectChannel(.all)
        await eventually { await client.readIsPaused }
        await store.refresh()
        XCTAssertFalse(store.isChannelLoading)
        await client.finishRead(.success(.loaded(.fixture(todayTokens: 10), .fixture)))
        await eventually { !store.isChannelLoading }
        XCTAssertEqual(store.snapshot?.todayTokens, 84)
        XCTAssertEqual(store.aggregateSnapshot?.todayTokens, 84)
    }

    func testSubscriptionCyclePreferenceLoadsOnlyValidStoredTimestamp() throws {
        let suiteName = "SubscriptionCyclePreferenceTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let date = Date(timeIntervalSince1970: 1_784_400_600)

        XCTAssertNil(SubscriptionCyclePreference.load(from: defaults))
        defaults.set(date.timeIntervalSince1970, forKey: AppPreferenceKeys.firstSubscriptionDate)
        XCTAssertEqual(SubscriptionCyclePreference.load(from: defaults), date)
        defaults.set(0, forKey: AppPreferenceKeys.firstSubscriptionDate)
        XCTAssertNil(SubscriptionCyclePreference.load(from: defaults))
    }

    func testCodexPlanCatalogIncludesOfficialTiersAndMarksOnlyTheMatchingTierCurrent() {
        let names = [
            "Free", "Go", "Plus", "Pro 100", "Pro 200", "Pro 500",
            "Business Standard", "Business Premium", "Business 按量计费", "Enterprise",
            "Enterprise 自动化", "Enterprise 按量计费", "Edu", "Edu Plus", "Edu Pro",
            "Academic Researchers", "Academic Researchers Plus"
        ]
        XCTAssertEqual(
            CodexPlanCatalog.plans.map(\.name),
            names
        )
        let prices = Dictionary(uniqueKeysWithValues: CodexPlanCatalog.plans.map { ($0.kind, $0.price) })
        XCTAssertEqual(prices[.free], "$0/月")
        XCTAssertEqual(prices[.proLite], "$100/月")
        XCTAssertEqual(prices[.pro20x], "$200/月")
        XCTAssertEqual(prices[.proMax], "$500/月")
        XCTAssertEqual(prices[.businessStandard], "年付 $20 · 月付 $25")
        XCTAssertEqual(prices[.businessPremium], "年付 $100 · 月付 $125")

        for name in names {
            let currentPlans = CodexPlanCatalog.plans.filter {
                CodexPlanCatalog.isCurrent($0, currentPlanName: name)
            }
            XCTAssertEqual(currentPlans.map(\.name), [name])
            XCTAssertEqual(currentPlans.first?.section, CodexPlanCatalog.section(for: name))
        }
    }

    func testCodexPlanCatalogOnlyMarksFreeWhenTheAccountReportsIt() {
        for name in [nil, DashboardSnapshot.unknownCodexPlan, "unrecognized"] {
            XCTAssertFalse(CodexPlanCatalog.plans.contains { CodexPlanCatalog.isCurrent($0, currentPlanName: name) })
        }
        XCTAssertEqual(CodexPlanCatalog.section(for: nil), .personal)
        XCTAssertEqual(CodexPlanCatalog.section(for: "Business Premium"), .work)
        XCTAssertEqual(CodexPlanCatalog.section(for: "Edu Plus"), .academic)
    }

    func testMenuStaleAvailabilityDescribesDataRefreshWithoutImplyingPlanExpiry() {
        let state = DashboardLoadState.stale(
            .fixture(todayTokens: 17),
            .fixture,
            "暂时无法刷新，正在显示上次可用数据。"
        )

        let text = MenuBarAvailabilityText.text(for: state)

        XCTAssertEqual(text, "数据待更新")
        XCTAssertFalse(text.contains("过期"))
    }

    func testDashboardRefreshStatusPrioritizesStaleWarningOverRefreshTimestamp() {
        let message = "部分数据暂不可用，正在显示已成功读取的数据。"
        let state = DashboardLoadState.stale(
            .fixture(todayTokens: 17, updatedText: "刚刚刷新"),
            .fixture,
            message
        )

        XCTAssertEqual(
            DashboardRefreshStatus.resolve(from: state),
            .warning(message)
        )
        XCTAssertEqual(DashboardRefreshStatus.resolve(from: state)?.badge, .warning)
        XCTAssertEqual(
            DashboardRefreshStatus.resolve(from: state)?.buttonHelp,
            "\(message) 点击重试刷新"
        )
    }

    func testDashboardRefreshStatusUsesSuccessBadgeWithoutVisibleResultText() {
        let state = DashboardLoadState.loaded(
            .fixture(todayTokens: 17, updatedText: "刚刚刷新"),
            .fixture
        )

        let status = DashboardRefreshStatus.resolve(from: state)

        XCTAssertEqual(status?.badge, .success)
        XCTAssertEqual(status?.badge.symbolName, "checkmark.circle.fill")
        XCTAssertEqual(status?.buttonHelp, "刚刚刷新，点击再次刷新")
    }

    func testDashboardRefreshBadgesUseDistinctShapesInsteadOfColorAlone() {
        XCTAssertEqual(DashboardRefreshBadge.success.symbolName, "checkmark.circle.fill")
        XCTAssertEqual(DashboardRefreshBadge.warning.symbolName, "exclamationmark.triangle.fill")
        XCTAssertEqual(DashboardRefreshBadge.failure.symbolName, "xmark.circle.fill")
    }

    func testMenuUpdateTextCombinesStaleStateWithLastRefresh() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        let state = DashboardLoadState.stale(
            .fixture(todayTokens: 17),
            .fixture,
            "部分数据暂不可用，正在显示已成功读取的数据。"
        )

        XCTAssertEqual(
            MenuBarUpdateText.text(for: state, calendar: calendar),
            "部分数据待更新 · 已刷新 · 00:00"
        )
    }

    func testMenuUpdateTextUsesUpdateCopyAndTwentyFourHourRefreshTime() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 60 * 60) ?? .gmt
        let state = DashboardLoadState.loaded(
            .fixture(todayTokens: 17, updatedText: "刚刚刷新"),
            SourceSummary(
                cli: .connected,
                desktop: .connected,
                index: .connected,
                lastSuccessfulRefresh: Date(timeIntervalSince1970: 3_661)
            )
        )

        XCTAssertEqual(
            MenuBarUpdateText.text(for: state, calendar: calendar),
            "刚刚更新 · 09:01"
        )
    }

    func testUsagePlaceholdersIncludeEverySupportedChannel() throws {
        let empty = try XCTUnwrap(MenuBarUnavailableContent.content(for: .empty(.fixture)))
        XCTAssertEqual(empty.description, UsagePlaceholderText.empty)
        XCTAssertTrue(empty.showsRefresh)
        for provider in UsageProvider.allCases {
            XCTAssertTrue(empty.description.contains(provider.displayName))
            XCTAssertTrue(UsagePlaceholderText.noSelection.contains(provider.displayName))
        }
    }

    func testMenuUnavailableContentReplacesMetricsForNonUsableStates() throws {
        let failed = try XCTUnwrap(MenuBarUnavailableContent.content(for: .failed("读取失败")))

        XCTAssertEqual(failed.title, "暂时无法读取数据")
        XCTAssertEqual(failed.description, "读取失败")
        XCTAssertTrue(failed.showsRefresh)
        XCTAssertNil(MenuBarUnavailableContent.content(for: .loaded(.fixture(todayTokens: 1), .fixture)))
        XCTAssertNil(MenuBarUnavailableContent.content(for: .stale(
            .fixture(todayTokens: 1),
            .fixture,
            "部分数据待更新"
        )))
    }

    func testRefreshPublishesRealSnapshotAndCoalescesConcurrentCalls() async {
        let client = FakeDashboardDataClient(
            loadResult: .empty(.fixture),
            refreshResults: [.loaded(.fixture(todayTokens: 42), .fixture)],
            pauseRefresh: true
        )
        let store = DashboardStore(client: client, usageRefreshInterval: .seconds(60))

        async let first: Void = store.refresh()
        async let second: Void = store.refresh()
        await eventually { await client.refreshCount == 1 }
        await client.resumeRefresh()
        _ = await (first, second)

        guard case let .loaded(snapshot, _) = store.state else {
            return XCTFail("Expected loaded state")
        }
        XCTAssertEqual(snapshot.todayTokens, 42)
        let refreshCount = await client.refreshCount
        XCTAssertEqual(refreshCount, 1)
        XCTAssertFalse(store.isRefreshing)
    }

    func testManualRefreshConfirmsTransientPartialResultBeforePublishing() async {
        let client = FakeDashboardDataClient(
            loadResult: .loaded(.fixture(todayTokens: 1), .fixture),
            refreshResults: [
                .stale(
                    .fixture(todayTokens: 2),
                    .fixture,
                    "部分数据暂不可用，正在显示已成功读取的数据。"
                ),
                .loaded(.fixture(todayTokens: 3), .fixture)
            ],
            pauseRefresh: true
        )
        let store = DashboardStore(client: client, usageRefreshInterval: .seconds(60))
        await store.loadCached()

        async let refresh: Void = store.refresh()
        await eventually { await client.refreshCount == 1 }
        await client.resumeRefresh()
        await eventually { await client.refreshCount == 2 }

        guard case let .loaded(snapshotDuringConfirmation, _) = store.state else {
            await client.resumeRefresh()
            _ = await refresh
            return XCTFail("A transient partial result must not be published before confirmation")
        }
        XCTAssertEqual(snapshotDuringConfirmation.todayTokens, 1)
        XCTAssertTrue(store.isRefreshing)

        await client.resumeRefresh()
        _ = await refresh

        guard case let .loaded(snapshot, _) = store.state else {
            return XCTFail("Expected the confirmed refresh result")
        }
        XCTAssertEqual(snapshot.todayTokens, 3)
        XCTAssertFalse(store.isRefreshing)
    }

    func testRefreshRequestedAfterQueuedRebuildWaitsForRebuiltData() async {
        let client = FakeDashboardDataClient(
            loadResult: .empty(.fixture),
            refreshResults: [.loaded(.fixture(todayTokens: 17), .fixture)],
            rebuildResult: .loaded(.fixture(todayTokens: 84), .fixture),
            pauseRefresh: true, pauseRebuild: true
        )
        let store = DashboardStore(client: client, automaticRefreshEnabled: false)
        let first = Task { await store.refreshUsage() }
        await eventually { await client.refreshCount == 1 }

        // Hand off on the main actor after each request has reached its first suspension.
        var requestedRebuild = false
        let rebuild = Task {
            requestedRebuild = true
            await store.rebuildFromLocalData()
        }
        await eventually { requestedRebuild }
        var requestedRefresh = false
        let later = Task {
            requestedRefresh = true
            await store.refreshUsage()
            return store.snapshot?.todayTokens
        }
        await eventually { requestedRefresh }
        XCTAssertTrue(store.isRefreshing)
        XCTAssertFalse(store.isRebuildingData)
        await client.resumeRefresh()
        await first.value
        await eventually { await client.rebuildCount == 1 }
        XCTAssertFalse(store.isRefreshing)
        XCTAssertTrue(store.isRebuildingData)
        await client.resumeRebuild()
        await rebuild.value
        let tokensAtReturn = await later.value
        XCTAssertEqual(tokensAtReturn, 84)
        let count = await client.refreshCount
        XCTAssertEqual(count, 1)
        XCTAssertFalse(store.isRebuildingData)
    }

    func testRebuildCoalescesRequestsAndReplacesVisibleData() async {
        let client = FakeDashboardDataClient(
            loadResult: .loaded(.fixture(todayTokens: 17), .fixture),
            refreshResults: [],
            rebuildResult: .loaded(.fixture(todayTokens: 84), .fixture),
            pauseRebuild: true,
            rebuildProgressUpdates: [
                .discovering,
                .importing(completed: 2, total: 4)
            ]
        )
        let store = DashboardStore(client: client, usageRefreshInterval: .seconds(60))
        await store.loadCached()

        async let first: Void = store.rebuildFromLocalData()
        async let second: Void = store.rebuildFromLocalData()
        await eventually { await client.rebuildCount == 1 }

        XCTAssertTrue(store.isRebuildingData)
        XCTAssertEqual(store.rebuildProgress, .importing(completed: 2, total: 4))
        XCTAssertEqual(store.rebuildProgress?.fractionCompleted, 0.5)
        XCTAssertNil(store.snapshot)
        guard case .loading = store.state else { return XCTFail("Expected loading state") }

        await client.resumeRebuild()
        _ = await (first, second)

        guard case let .loaded(snapshot, _) = store.state else {
            return XCTFail("Expected rebuilt state")
        }
        XCTAssertEqual(snapshot.todayTokens, 84)
        let rebuildCount = await client.rebuildCount
        XCTAssertEqual(rebuildCount, 1)
        XCTAssertFalse(store.isRebuildingData)
        XCTAssertNil(store.rebuildProgress)
    }

    func testNoCodexDataPublishesEmptyInsteadOfPreview() async {
        let client = FakeDashboardDataClient(
            loadResult: .empty(.fixture),
            refreshResults: [.empty(.fixture)]
        )
        let store = DashboardStore(client: client, usageRefreshInterval: .seconds(60))

        await store.refresh()

        guard case .empty = store.state else { return XCTFail("Expected empty state") }
    }

    func testRefreshFailureKeepsLastUsableSnapshotWithSafeMessage() async {
        let cached = DashboardSnapshot.fixture(todayTokens: 17)
        let client = FakeDashboardDataClient(
            loadResult: .loaded(cached, .fixture),
            refreshResults: [],
            refreshFailure: .fixture
        )
        let store = DashboardStore(client: client, usageRefreshInterval: .seconds(60))

        await store.loadCached()
        await store.refresh()

        guard case let .stale(snapshot, _, message) = store.state else {
            return XCTFail("Expected stale state")
        }
        XCTAssertEqual(snapshot.todayTokens, 17)
        XCTAssertEqual(message, "暂时无法刷新，正在显示上次可用数据。")
        XCTAssertFalse(message.contains("fixture-secret"))
    }

    func testStartIsIdempotentAndOwnsSingleBackfillAndAutomaticLoop() async {
        let sleeper = SuspendedSleeper()
        let client = FakeDashboardDataClient(
            loadResult: .loaded(.fixture(todayTokens: 1), .fixture),
            refreshResults: [.loaded(.fixture(todayTokens: 2), .fixture)],
            backfillResult: .loaded(.fixture(todayTokens: 3), .fixture)
        )
        let store = DashboardStore(
            client: client,
            usageRefreshInterval: .seconds(60),
            sleeper: { duration in try await sleeper.sleep(for: duration) }
        )

        async let first: Void = store.start()
        async let second: Void = store.start()
        _ = await (first, second)
        await eventually {
            let backfillCount = await client.backfillCount
            let sleepCount = await sleeper.callCount
            return backfillCount == 1 && sleepCount == 1
        }

        let loadCachedCount = await client.loadCachedCount
        let refreshCount = await client.refreshCount
        let backfillCount = await client.backfillCount
        let sleepCount = await sleeper.callCount
        let requestedDurations = await sleeper.requestedDurations
        XCTAssertEqual(loadCachedCount, 1)
        XCTAssertEqual(refreshCount, 1)
        XCTAssertEqual(backfillCount, 1)
        XCTAssertEqual(sleepCount, 1)
        XCTAssertTrue(requestedDurations.contains(.seconds(60)))
    }

    func testStartWithAutomaticRefreshDisabledStillLoadsWithoutLaunchingLoop() async {
        let sleeper = SuspendedSleeper()
        let client = FakeDashboardDataClient(
            loadResult: .loaded(.fixture(todayTokens: 1), .fixture),
            refreshResults: [.loaded(.fixture(todayTokens: 2), .fixture)],
            backfillResult: .loaded(.fixture(todayTokens: 3), .fixture)
        )
        let store = DashboardStore(
            client: client,
            usageRefreshInterval: .seconds(60),
            automaticRefreshEnabled: false,
            sleeper: { duration in try await sleeper.sleep(for: duration) }
        )

        await store.start()
        await eventually { await client.backfillCount == 1 }

        let loadCachedCount = await client.loadCachedCount
        let refreshCount = await client.refreshCount
        let sleepCount = await sleeper.callCount
        XCTAssertFalse(store.isAutomaticRefreshEnabled)
        XCTAssertEqual(loadCachedCount, 1)
        XCTAssertEqual(refreshCount, 1)
        XCTAssertEqual(sleepCount, 0)
    }

    func testEnablingAutomaticRefreshDuringStartupWaitsForTheFirstRefreshToFinish() async {
        let sleeper = SuspendedSleeper()
        let client = FakeDashboardDataClient(
            loadResult: .empty(.fixture),
            refreshResults: [.loaded(.fixture(todayTokens: 42), .fixture)],
            backfillResult: .loaded(.fixture(todayTokens: 42), .fixture),
            pauseRefresh: true
        )
        let store = DashboardStore(
            client: client, usageRefreshInterval: .seconds(42), automaticRefreshEnabled: false,
            sleeper: { try await sleeper.sleep(for: $0) }
        )
        let startup = Task { await store.start() }
        await eventually { await client.refreshCount == 1 }
        store.setAutomaticRefreshEnabled(true)
        for _ in 0..<20 { await Task.yield() }
        let intervalsDuringStartup = await sleeper.requestedDurations
        XCTAssertTrue(intervalsDuringStartup.isEmpty)

        await client.resumeRefresh()
        await startup.value
        await eventually { await sleeper.callCount == 1 }
        let intervals = await sleeper.requestedDurations
        XCTAssertEqual(intervals, [.seconds(42)])
        XCTAssertEqual(store.snapshot?.todayTokens, 42)
        store.setAutomaticRefreshEnabled(false)
    }

    func testAutomaticRefreshCanBeStoppedAndRestarted() async {
        let sleeper = SuspendedSleeper()
        let client = FakeDashboardDataClient(
            loadResult: .empty(.fixture),
            refreshResults: [.empty(.fixture)],
            backfillResult: .empty(.fixture)
        )
        let store = DashboardStore(
            client: client,
            usageRefreshInterval: .seconds(60),
            sleeper: { duration in try await sleeper.sleep(for: duration) }
        )

        await store.start()
        await eventually { await sleeper.callCount == 1 }

        store.setAutomaticRefreshEnabled(false)
        await eventually { await sleeper.cancellationCount == 1 }
        XCTAssertFalse(store.isAutomaticRefreshEnabled)

        store.setAutomaticRefreshEnabled(true)
        await eventually { await sleeper.callCount == 2 }
        XCTAssertTrue(store.isAutomaticRefreshEnabled)
    }

    func testStoppingAutomaticRefreshPreservesWorkSharedWithManualRefresh() async {
        let sleeper = SuspendedSleeper()
        let initial = DashboardDataResult.loaded(.fixture(todayTokens: 11), .fixture)
        let client = FakeDashboardDataClient(
            loadResult: .empty(.fixture),
            refreshResults: [initial, .loaded(.fixture(todayTokens: 42), .fixture)],
            backfillResult: initial,
            pauseRefresh: true
        )
        let store = DashboardStore(client: client, sleeper: { try await sleeper.sleep(for: $0) })
        let startup = Task { await store.start() }
        await eventually { await client.refreshCount == 1 }
        await client.resumeRefresh()
        await startup.value
        await eventually { await sleeper.callCount == 1 }

        await sleeper.resumeNext()
        await eventually { await client.refreshCount == 2 }
        var requestedManualRefresh = false
        let manual = Task {
            requestedManualRefresh = true
            await store.refresh()
        }
        await eventually { requestedManualRefresh }
        store.setAutomaticRefreshEnabled(false)
        XCTAssertTrue(store.isRefreshing)
        await client.resumeRefresh()
        await manual.value

        XCTAssertEqual(store.snapshot?.todayTokens, 42)
        XCTAssertFalse(store.isRefreshing)
        let count = await client.refreshCount
        XCTAssertEqual(count, 2)
    }

    func testAutomaticRefreshPublishesNewUsageWhenQuotaIsUnchanged() async {
        let sleeper = SuspendedSleeper()
        let quota = QuotaSnapshot(
            id: "7d", title: "7 天", remaining: 0.75, resetText: "稍后重置"
        )
        let initial = DashboardSnapshot.fixture(todayTokens: 10, quotas: [quota])
        let latest = DashboardSnapshot.fixture(todayTokens: 25, quotas: [quota])
        let client = FakeDashboardDataClient(
            loadResult: .loaded(initial, .fixture),
            refreshResults: [.loaded(initial, .fixture), .loaded(latest, .fixture)],
            backfillResult: .loaded(initial, .fixture)
        )
        let store = DashboardStore(
            client: client,
            usageRefreshInterval: .seconds(60),
            sleeper: { duration in try await sleeper.sleep(for: duration) }
        )

        await store.start()
        await eventually { await sleeper.callCount == 1 }
        await sleeper.resumeNext()
        await eventually { await client.refreshCount == 2 && store.snapshot?.todayTokens == 25 }

        XCTAssertEqual(store.snapshot?.weeklyQuota?.remaining, 0.75)
        XCTAssertEqual(store.snapshot?.todayTokens, 25)
    }

    func testLateQuotaOnlyReadsAgainForChangedObservations() async throws {
        for changed in [false, true] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let db = root.appendingPathComponent("usage.sqlite")
            try seedLocalUsageWithWeeklyQuota(at: db)
            let probe = LiveSerializationProbe()
            let roots = AntigravitySourceRoots(home: root)
            let client = try LiveDashboardDataClient(
                codexRootURL: root.appendingPathComponent("codex"), databaseURL: db,
                now: { Date(timeIntervalSince1970: 1_000) }, calendar: UsageCalendar.utc,
                antigravityRoots: roots, antigravityPreferences: { .init(isCollectionEnabled: true) },
                antigravityQuotaFetcher: { _, _ in
                    await probe.pause()
                    guard changed else { return nil }
                    let quota = QuotaSnapshot(id: "agy-7d", title: "7d", remaining: 0.65, resetText: "",
                                              provider: .antigravity, window: .weekly)
                    return .init(quotas: [quota], planInference: nil)
                },
                beforeQuery: { await probe.recordQueryEntry() }
            )
            let store = DashboardStore(client: client, automaticRefreshEnabled: false)
            await store.refreshUsage()
            await eventually { await probe.foregroundImportIsPaused }
            let first = await probe.queryEntryCount
            XCTAssertEqual(first, 1)
            await probe.resumeForegroundImport()
            await eventually { !store.isRefreshingQuotas }
            let last = await probe.queryEntryCount
            XCTAssertEqual(last, changed ? 2 : 1)
            XCTAssertEqual(store.snapshot?.visibleQuotas.count, changed ? 2 : 1)
            XCTAssertEqual(store.snapshot?.totalTokens, 10)
        }
    }

    func testQuotaReadRetriesOnceWhenNewerUsagePublishesDuringRead() async {
        let quota = QuotaSnapshot(id: "7d", title: "7d", remaining: 0.75, resetText: "later")
        let older = DashboardDataResult.loaded(.fixture(todayTokens: 10), .fixture)
        let client = FakeDashboardDataClient(
            loadResult: .loaded(.fixture(todayTokens: 23, quotas: [quota]), .fixture),
            refreshResults: [older, .loaded(.fixture(todayTokens: 23), .fixture)]
        )
        let store = DashboardStore(client: client, automaticRefreshEnabled: false)
        await client.pauseQuotaRead()
        await client.pauseNextRead()
        await store.refreshUsage()
        await eventually { await client.readIsPaused }
        await client.finishRead(.success(older))
        await eventually { await client.readIsPaused }
        await store.refreshUsage()
        XCTAssertEqual(store.snapshot?.todayTokens, 23)
        await client.finishRead(.success(older))
        await eventually { !store.isRefreshingQuotas }
        XCTAssertEqual(store.snapshot?.weeklyQuota?.remaining, 0.75)
        XCTAssertEqual(store.snapshot?.todayTokens, 23)
        let reads = await client.loadCachedCount
        XCTAssertEqual(reads, 2)
    }

    func testLateQuotaReadUsesLatestUsageAndPreferences() async {
        let quota = QuotaSnapshot(id: "7d", title: "7 天", remaining: 0.75, resetText: "稍后重置")
        let client = FakeDashboardDataClient(
            loadResult: .loaded(.fixture(todayTokens: 23), .fixture),
            refreshResults: [.loaded(.fixture(todayTokens: 10), .fixture)]
        )
        let store = DashboardStore(client: client, automaticRefreshEnabled: false)
        await client.pauseQuotaRead()
        await store.refresh()
        await eventually { await client.readIsPaused }
        await store.subscriptionPreferenceDidChange()
        XCTAssertEqual(store.snapshot?.todayTokens, 23)

        // The quota request started under the old preferences. Read only after it completes.
        await client.setCachedResult(.loaded(.fixture(todayTokens: 23, quotas: [quota]), .fixture))
        await client.finishRead(.success(.loaded(.fixture(todayTokens: 10, quotas: [quota]), .fixture)))
        await eventually { store.snapshot?.weeklyQuota?.remaining == 0.75 }
        XCTAssertEqual(store.snapshot?.todayTokens, 23)
        XCTAssertEqual(store.aggregateSnapshot?.todayTokens, 23)
    }

    func testOlderBackfillResultDoesNotOverwriteNewerForegroundRefresh() async {
        let sleeper = SuspendedSleeper()
        let client = FakeDashboardDataClient(
            loadResult: .loaded(.fixture(todayTokens: 1), .fixture),
            refreshResults: [
                .loaded(.fixture(todayTokens: 2), .fixture),
                .loaded(.fixture(todayTokens: 9), .fixture)
            ],
            backfillResult: .loaded(.fixture(todayTokens: 3), .fixture),
            pauseBackfill: true
        )
        let store = DashboardStore(
            client: client,
            usageRefreshInterval: .seconds(60),
            sleeper: { duration in try await sleeper.sleep(for: duration) }
        )

        await store.start()
        await eventually { await client.backfillCount == 1 }
        await store.refresh()
        await client.resumeBackfill()
        await eventually { await client.completedBackfillCount == 1 }

        guard case let .loaded(snapshot, _) = store.state else {
            return XCTFail("Expected loaded state")
        }
        XCTAssertEqual(snapshot.todayTokens, 9)
    }

    func testAutomaticLoopDoesNotKeepStoreAliveAndIsCancelledOnTeardown() async {
        let sleeper = SuspendedSleeper()
        let client = FakeDashboardDataClient(
            loadResult: .empty(.fixture),
            refreshResults: [.empty(.fixture)],
            backfillResult: .empty(.fixture)
        )
        var store: DashboardStore? = DashboardStore(
            client: client,
            usageRefreshInterval: .seconds(60),
            sleeper: { duration in try await sleeper.sleep(for: duration) }
        )
        weak let weakStore = store

        await store?.start()
        await eventually { await sleeper.callCount == 1 }
        store = nil
        await eventually {
            let cancellationCount = await sleeper.cancellationCount
            return weakStore == nil && cancellationCount == 1
        }

        XCTAssertNil(weakStore)
        let cancellationCount = await sleeper.cancellationCount
        XCTAssertEqual(cancellationCount, 1)
    }

    func testLiveClientUsesInjectedTemporaryLocationsAndCachedLoadDoesNotImport() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DashboardStoreTests-\(UUID().uuidString)", isDirectory: true)
        let codexRoot = directory.appendingPathComponent("synthetic-codex", isDirectory: true)
        let databaseURL = directory.appendingPathComponent("synthetic-app-support/AgentVista.sqlite")
        try FileManager.default.createDirectory(at: codexRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let client = try LiveDashboardDataClient(
            codexRootURL: codexRoot,
            databaseURL: databaseURL,
            now: { Date(timeIntervalSince1970: 1_000) },
            calendar: .fixture
        )

        let cached = try await client.loadCached()

        guard case let .empty(summary) = cached else { return XCTFail("Expected empty cache") }
        XCTAssertEqual(summary.cli, .missing)
        XCTAssertEqual(summary.desktop, .missing)
        XCTAssertEqual(summary.index, .missing)
        XCTAssertNil(summary.lastSuccessfulRefresh)
        XCTAssertTrue(FileManager.default.fileExists(atPath: databaseURL.path))

        guard case let .empty(refreshedSummary) = try await client.refreshUsage() else {
            return XCTFail("Expected successful refresh with no new records")
        }
        XCTAssertEqual(refreshedSummary.lastSuccessfulRefresh, Date(timeIntervalSince1970: 1_000))
        XCTAssertEqual(refreshedSummary.codexLastSuccessfulRefresh, refreshedSummary.lastSuccessfulRefresh)
        XCTAssertNil(refreshedSummary.antigravityLastSuccessfulRefresh)
    }

    func testOrcaQuotaAloneLoadsAndRespectsSelectedChannel() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("orca-quota-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let roots = AntigravitySourceRoots(home: home)
        let orcaDirectory = roots.orca.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: orcaDirectory, withIntermediateDirectories: true)
        let fixture = """
        {"version":1,"series":{
          "local|antigravity|default|gemini-weekly":{"windowMinutes":10080,"points":[[1699990000,43,1700050000]]},
          "local|antigravity|named-account|gemini-weekly":{"windowMinutes":10080,"points":[[1699999000,99,1700050000]]},
          "local|codex|default|gemini-weekly":{"windowMinutes":10080,"points":[[1699999000,90,1700050000]]}
        }}
        """
        try fixture.write(to: orcaDirectory.appendingPathComponent("orca-usage-readings.json"), atomically: true, encoding: .utf8)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let client = try LiveDashboardDataClient(
            codexRootURL: home.appendingPathComponent("empty-codex"),
            databaseURL: home.appendingPathComponent("store/usage.sqlite"), now: { now },
            antigravityRoots: roots,
            antigravityPreferences: { .init(isCollectionEnabled: true) }
        )

        guard case let .loaded(snapshot, _) = try await client.loadCached() else {
            return XCTFail("A valid local quota should be visible even when there are no usage events")
        }
        XCTAssertEqual(snapshot.visibleQuotas.count, 1)
        XCTAssertEqual(snapshot.visibleQuotas.first?.provider, .antigravity)
        XCTAssertEqual(snapshot.visibleQuotas.first?.remaining ?? -1, 0.57, accuracy: 0.000_001)
        XCTAssertEqual(snapshot.visibleQuotas.first?.observedAt, Date(timeIntervalSince1970: 1_699_990_000))
        guard case let .loaded(codex, _) = try await client.loadCached(channel: .codex) else {
            return XCTFail("Expected a channel snapshot")
        }
        XCTAssertTrue(codex.visibleQuotas.isEmpty)

        let store = DashboardStore(client: client, automaticRefreshEnabled: false)
        await store.loadCached()
        for channel: UsageChannel in [.codex, .glm, .deepSeek, .noneSelected, .all] {
            store.selectChannel(channel)
            await eventually { !store.isChannelLoading }
            if channel == .noneSelected { XCTAssertNil(store.snapshot) }
            let aggregate = try XCTUnwrap(store.aggregateSnapshot)
            let display = DashboardQuotaPresentation(
                snapshot: aggregate, quotaScope: .init([.antigravityWeekly]), antigravityPlan: .free
            )
            XCTAssertEqual(display.visibleQuotas.map(\.id), snapshot.visibleQuotas.map(\.id))
            XCTAssertEqual(display.groups.map(\.provider), [.antigravity])
        }
    }

    func testAgyCLIHealthTracksExecutableAndQueryEvenWithoutImportedSessions() async throws {
        for success in [true, false] {
            let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: home) }
            let installed = Locked(false)
            let client = try LiveDashboardDataClient(
                codexRootURL: home.appendingPathComponent("codex"),
                databaseURL: home.appendingPathComponent("store/db.sqlite"),
                antigravityRoots: AntigravitySourceRoots(home: home),
                antigravityPreferences: { .init(isCollectionEnabled: true) },
                antigravityCLIInstalled: { installed.value },
                antigravityQuotaFetcher: { _, _ in
                    success ? .init(quotas: [], planInference: nil) : nil
                }
            )
            func health() async throws -> SourceHealth? {
                guard case .empty(let summary) = try await client.loadCached() else { return nil }
                return summary.antigravityCLI
            }
            let absent = try await health()
            XCTAssertEqual(absent, .missing)
            installed.value = true
            let ready = try await health()
            XCTAssertEqual(ready, .installed)
            let changed = try await client.updateQuotaObservations()
            XCTAssertTrue(changed, "CLI status should publish even with no quota cards")
            let queried = try await health()
            XCTAssertEqual(queried, success ? .connected : .queryFailed)
            guard case .empty(let summary) = try await client.loadCached() else { return XCTFail("Expected no sessions") }
            XCTAssertEqual(summary.antigravityCLISessions, .installed, "An online reply cannot prove local session import")
            installed.value = false
            let removed = try await health()
            XCTAssertEqual(removed, .missing)
        }
    }

    func testAgyQueryCanRunWithoutLocalUsageAndLocalRefreshNeverQueriesQuota() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let calls = Locked(0)
        let prefs = Locked(AntigravityPreferences(isCollectionEnabled: true, isQuotaEnabled: false))
        let client = try LiveDashboardDataClient(
            codexRootURL: home.appendingPathComponent("codex"),
            databaseURL: home.appendingPathComponent("store/db.sqlite"),
            antigravityRoots: AntigravitySourceRoots(home: home),
            antigravityPreferences: { prefs.value }, antigravityCLIInstalled: { true },
            antigravityQuotaFetcher: { _, _ in
                calls.value += 1
                return .init(quotas: [], planInference: nil)
            }
        )
        _ = try await client.updateQuotaObservations(in: .all)
        XCTAssertEqual(calls.value, 0)
        prefs.value = .init(isCollectionEnabled: false, isQuotaEnabled: true)
        _ = try await client.updateQuotaObservations(in: .local)
        XCTAssertEqual(calls.value, 0)
        _ = try await client.updateQuotaObservations(in: .quotas)
        XCTAssertEqual(calls.value, 1)
        guard case .empty(let summary) = try await client.loadCached() else { return XCTFail("Expected no usage") }
        XCTAssertEqual(summary.antigravityCLI, .connected)
        XCTAssertFalse(summary.antigravityEnabled)
    }

    func testAgyResolutionUsesExecutableInLocalBin() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let executable = home.appendingPathComponent(".local/bin/agy")
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("fixture".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: executable.path)
        XCTAssertNotEqual(AntigravityCLIQuotaReader.executable(home: home), executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        XCTAssertEqual(AntigravityCLIQuotaReader.executable(home: home), executable)
    }

    func testCLIQuotaTakesPrecedenceAndIsRateLimited() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("quota-refresh-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let roots = AntigravitySourceRoots(home: home)
        let orcaDirectory = roots.orca.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: orcaDirectory, withIntermediateDirectories: true)
        let fixture = "{\"version\":1,\"series\":{\"local|antigravity|default|gemini-weekly\":{\"windowMinutes\":10080,\"points\":[[1699999000,43,1700050000]]}}}"
        try fixture.write(to: orcaDirectory.appendingPathComponent("orca-usage-readings.json"), atomically: true, encoding: .utf8)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let cliQuota = QuotaSnapshot(id: "agy-gemini-7d", title: "7 天", remaining: 0.65,
            resetText: "—", resetsAt: now.addingTimeInterval(3_600), observedAt: now,
            provider: .antigravity, window: .weekly, group: "Gemini", observationSource: "AGY CLI 最近观测")
        let client = try LiveDashboardDataClient(
            codexRootURL: home.appendingPathComponent("empty-codex"),
            databaseURL: home.appendingPathComponent("store/usage.sqlite"), now: { now },
            antigravityRoots: roots, antigravityPreferences: { .init(isCollectionEnabled: true) },
            antigravityQuotaFetcher: { _, _ in
                .init(quotas: [cliQuota], planInference: .init(
                    kind: .weeklyOnly, observedAt: now, expiresAt: now.addingTimeInterval(600)
                ))
            },
            antigravityModelFetcher: { _ in
                .init(hasAdvancedGeminiModel: true, observedAt: now, expiresAt: now.addingTimeInterval(600))
            }
        )
        guard case let .loaded(cached, _) = try await client.loadCached() else { return XCTFail("Expected local fallback") }
        XCTAssertEqual(cached.visibleQuotas.first?.remainingPercent, 57)
        XCTAssertNil(cached.antigravityPlanInference, "Orca's default-account fallback must not infer a plan")
        guard try await client.updateQuotaObservations(),
              case let .loaded(fresh, _) = try await client.loadCached() else { return XCTFail("Expected CLI quota") }
        XCTAssertEqual(fresh.visibleQuotas.first?.remainingPercent, 65)
        XCTAssertEqual(fresh.visibleQuotas.first?.observationSource, "AGY CLI 最近观测")
        XCTAssertEqual(fresh.antigravityPlanInference?.kind, .advancedModel)
        let filtered = try await client.loadCached(channel: .antigravity)
        guard case let .loaded(agyOnly, _) = filtered else { return XCTFail("Expected Antigravity channel") }
        XCTAssertEqual(agyOnly.antigravityPlanInference?.kind, .advancedModel)
        XCTAssertTrue(agyOnly.visibleQuotas(in: .none).isEmpty)
        XCTAssertEqual(agyOnly.antigravityPlanInference?.kind, .advancedModel, "Quota display preferences must not affect inference")
        let changed = try await client.updateQuotaObservations()
        XCTAssertFalse(changed)

        let emptyCLI = try LiveDashboardDataClient(
            codexRootURL: home.appendingPathComponent("empty-codex"),
            databaseURL: home.appendingPathComponent("other-store/usage.sqlite"), now: { now },
            antigravityRoots: roots, antigravityPreferences: { .init(isCollectionEnabled: true) },
            antigravityQuotaFetcher: { _, _ in .init(quotas: [], planInference: nil) },
            antigravityModelFetcher: { _ in
                .init(hasAdvancedGeminiModel: true, observedAt: now, expiresAt: now.addingTimeInterval(600))
            }
        )
        guard try await emptyCLI.updateQuotaObservations(), case .empty = try await emptyCLI.loadCached() else {
            return XCTFail("A successful empty CLI response must not be mixed with Orca's possibly different account")
        }

        let failedCLI = try LiveDashboardDataClient(
            codexRootURL: home.appendingPathComponent("empty-codex"),
            databaseURL: home.appendingPathComponent("failed-store/usage.sqlite"), now: { now },
            antigravityRoots: roots, antigravityPreferences: { .init(isCollectionEnabled: true) },
            antigravityQuotaFetcher: { _, _ in nil },
            antigravityModelFetcher: { _ in
                .init(hasAdvancedGeminiModel: true, observedAt: now, expiresAt: now.addingTimeInterval(600))
            }
        )
        guard try await failedCLI.updateQuotaObservations(),
              case let .loaded(fallback, _) = try await failedCLI.loadCached() else {
            return XCTFail("A failed CLI read should fall back to the local quota")
        }
        XCTAssertEqual(fallback.visibleQuotas.first?.remainingPercent, 57)
        XCTAssertNil(fallback.antigravityPlanInference, "A model list must not be combined with Orca's unconfirmed account")
    }

    func testLiveClientLoadsAntigravityWithoutCodexData() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("AGY-dashboard-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let roots = AntigravitySourceRoots(home: home)
        let logDirectory = roots.orca.appendingPathComponent("synthetic/brain/11111111-1111-4111-8111-111111111111/.system_generated/logs")
        try FileManager.default.createDirectory(at: logDirectory, withIntermediateDirectories: true)
        let now = Date()
        let timestamp = ISO8601DateFormatter().string(from: now.addingTimeInterval(-3))
        let user = "{\"type\":\"USER_INPUT\",\"step_index\":0,\"created_at\":\"\(timestamp)\"}\n"
        let response = "{\"type\":\"PLANNER_RESPONSE\",\"step_index\":1,\"created_at\":\"\(timestamp)\",\"model\":\"gemini-4-hydrogen\",\"input_tokens\":10,\"cache_read_tokens\":5,\"output_tokens\":4}\n"
        try (user + response).write(to: logDirectory.appendingPathComponent("transcript.jsonl"), atomically: true, encoding: .utf8)
        let codexImports = Locked(0)
        let client = try LiveDashboardDataClient(
            codexRootURL: home.appendingPathComponent("empty-codex"),
            databaseURL: home.appendingPathComponent("store/usage.sqlite"), now: { now },
            antigravityRoots: roots,
            antigravityPreferences: { .init(isCollectionEnabled: true) },
            beforeImport: { _ in codexImports.value += 1 }
        )
        let codexOnly = try await client.refreshForDisplay(in: .init(usageProviders: [.codex]))
        guard case let .empty(initial) = codexOnly.aggregate else {
            return XCTFail("The Antigravity session must not be imported by a Codex-only pass")
        }
        XCTAssertNil(initial.antigravityLastSuccessfulRefresh)
        XCTAssertEqual(codexImports.value, 1)
        let agyOnly = try await client.refreshForDisplay(in: .init(usageProviders: [.antigravity]))
        XCTAssertEqual(codexImports.value, 1)
        guard case let .loaded(snapshot, summary) = agyOnly.aggregate else {
            return XCTFail("An Antigravity-only source must load without Codex")
        }
        XCTAssertEqual(snapshot.totalTokens, 19)
        XCTAssertNil(snapshot.fiveHourQuota)
        XCTAssertNil(snapshot.weeklyQuota)
        XCTAssertEqual(summary.antigravityOrca, .connected)
        XCTAssertEqual(summary.antigravityLastSuccessfulRefresh, now)
        XCTAssertEqual(summary.codexLastSuccessfulRefresh, initial.codexLastSuccessfulRefresh)
        XCTAssertEqual(summary.cli, .missing)
        XCTAssertEqual(summary.lastSuccessfulRefresh, now)
        XCTAssertEqual(snapshot.workspaceUsage.allTime.entries.first?.conversations.first?.sourceLabel, "Orca · AGY")
        let disabled = try LiveDashboardDataClient(
            codexRootURL: home.appendingPathComponent("empty-codex"),
            databaseURL: home.appendingPathComponent("store/usage.sqlite"), now: { now },
            antigravityRoots: roots,
            antigravityPreferences: { .init(isCollectionEnabled: false) }
        )
        guard case let .loaded(retained, disabledSummary) = try await disabled.loadCached() else {
            return XCTFail("Disabling collection must retain previously imported statistics")
        }
        XCTAssertEqual(retained.totalTokens, 19)
        XCTAssertNil(retained.fiveHourQuota)
        XCTAssertFalse(disabledSummary.antigravityEnabled)
    }

    func testUnchangedAntigravitySkipsEarlyQueriesButMetadataAndHealthChangesPublish() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = root.appendingPathComponent("test.sqlite")
        let roots = AntigravitySourceRoots(home: root)
        let codex = root.appendingPathComponent("codex")
        for dir in [roots.ide, roots.cli, roots.orca, codex] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try seedLocalUsageWithWeeklyQuota(at: db)
        let writer = try UsageStore(databaseURL: db)
        let id = "11111111-1111-4111-8111-111111111111"
        let dir = roots.ide.appendingPathComponent("brain/\(id)/.system_generated/logs")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let line = #"{"type":"PLANNER_RESPONSE","step_index":1,"created_at":"2026-01-01T00:00:01Z","model":"gemini-test","input_tokens":42}"#
        let file = dir.appendingPathComponent("transcript.jsonl")
        try Data((line + "\n").utf8).write(to: file)
        let initial = await AntigravityImporter(roots: roots, store: writer).refresh(scope: .history)
        XCTAssertTrue(initial.isSuccessful)
        let counter = LiveSerializationProbe()
        let client = try LiveDashboardDataClient(
            codexRootURL: codex, databaseURL: db, antigravityRoots: roots,
            antigravityPreferences: { .init(isCollectionEnabled: true) },
            beforeQuery: { await counter.recordQueryEntry() }
        )
        guard case .loaded(let cached, _) = try await client.loadInitial().aggregate else { return XCTFail() }
        XCTAssertEqual(cached.totalTokens, 52)
        for scope in [ImportScope.foreground, .history] {
            let unchanged = try await client.refreshEarlySources(scope: scope)
            XCTAssertTrue(unchanged == nil)
        }
        _ = try await client.refreshForDisplay()
        _ = try await client.backfillHistory()
        let reads = await counter.queryEntryCount
        XCTAssertEqual(reads, 3)
        let index = try SQLiteDatabase(url: roots.ide.appendingPathComponent("conversation_summaries.db"))
        try index.execute(sql: "CREATE TABLE conversation_summaries(conversation_id TEXT, title TEXT)")
        try index.execute(sql: "INSERT INTO conversation_summaries VALUES (?, 'Synthetic')", bindings: [.text(id)])
        guard case .loaded(let renamed, _) = try await client.refreshEarlySources(scope: .history) else {
            return XCTFail("A newly discovered title should be published before the Codex scan")
        }
        XCTAssertEqual(renamed.totalTokens, 52)
        XCTAssertTrue(renamed.workspaceUsage.allTime.entries.flatMap(\.conversations).contains { $0.displayTitle == "Synthetic" })
        let unchanged = try await client.refreshEarlySources(scope: .history)
        XCTAssertTrue(unchanged == nil)
        try Data((line + "\n{\n").utf8).write(to: file)
        guard case .stale = try await client.refreshEarlySources(scope: .history) else { return XCTFail() }
        try Data((line + "\n").utf8).write(to: file)
        guard case .loaded(let repaired, _) = try await client.refreshEarlySources(scope: .history) else {
            return XCTFail("Recovery must clear the warning even when totals do not change")
        }
        XCTAssertEqual(repaired.totalTokens, 52)
    }

    func testStartPublishesAntigravityBeforeSlowCodexImportFinishes() async throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("AGY-startup-\(UUID().uuidString)")
        let roots = AntigravitySourceRoots(home: home)
        let logDirectory = roots.orca.appendingPathComponent(
            "synthetic/brain/11111111-1111-4111-8111-111111111111/.system_generated/logs"
        )
        try FileManager.default.createDirectory(at: logDirectory, withIntermediateDirectories: true)
        let now = Date()
        let timestamp = ISO8601DateFormatter().string(from: now.addingTimeInterval(-3))
        let response = "{\"type\":\"PLANNER_RESPONSE\",\"step_index\":1,\"created_at\":\"\(timestamp)\",\"model\":\"gemini-4-hydrogen\",\"input_tokens\":10,\"output_tokens\":4}\n"
        try response.write(to: logDirectory.appendingPathComponent("transcript.jsonl"), atomically: true, encoding: .utf8)
        let oldDate = now.addingTimeInterval(-3 * 86_400)
        let oldTimestamp = ISO8601DateFormatter().string(from: oldDate)
        let oldLogDirectory = roots.orca.appendingPathComponent(
            "older/brain/22222222-2222-4222-8222-222222222222/.system_generated/logs"
        )
        try FileManager.default.createDirectory(at: oldLogDirectory, withIntermediateDirectories: true)
        let oldLog = oldLogDirectory.appendingPathComponent("transcript.jsonl")
        let oldResponse = "{\"type\":\"PLANNER_RESPONSE\",\"step_index\":1,\"created_at\":\"\(oldTimestamp)\",\"model\":\"gemini-4-hydrogen\",\"input_tokens\":2}\n"
        try oldResponse.write(to: oldLog, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: oldLog.path)
        let probe = LiveSerializationProbe()
        let client = try LiveDashboardDataClient(
            codexRootURL: home.appendingPathComponent("empty-codex"),
            databaseURL: home.appendingPathComponent("store/usage.sqlite"), now: { now },
            antigravityRoots: roots,
            antigravityPreferences: { .init(isCollectionEnabled: true) },
            beforeImport: { scope in await probe.pauseForegroundImport(scope) }
        )
        // start() schedules history work that can briefly outlive the UI.
        addTeardownBlock { [weak client] in
            for _ in 0..<200 where client != nil {
                try await Task.sleep(for: .milliseconds(5))
            }
            guard client == nil else { return XCTFail("Backfill still owns the database") }
            try FileManager.default.removeItem(at: home)
        }
        let store = DashboardStore(client: client, automaticRefreshEnabled: false)
        let start = Task { await store.start() }
        for _ in 0..<200 {
            if await probe.foregroundImportIsPaused { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let codexIsPaused = await probe.foregroundImportIsPaused
        XCTAssertTrue(codexIsPaused)
        XCTAssertEqual(store.snapshot?.totalTokens, 16)
        XCTAssertNil(store.snapshot?.fiveHourQuota)
        XCTAssertEqual(store.sourceSummary?.antigravityOrca, .connected)
        await probe.resumeForegroundImport()
        await start.value
    }

    func testSameWindowAcrossProvidersRemainsVisibleAndHonorsWindowSwitches() {
        let codex = QuotaSnapshot(id: "7d", title: "7 天", remaining: 0.75, resetText: "—")
        let agyWeekly = QuotaSnapshot(id: "agy-gemini-7d", title: "7 天", remaining: 0.57,
            resetText: "—", observedAt: Date(timeIntervalSince1970: 1_699_999_000), provider: .antigravity,
            window: .weekly, group: "Gemini", observationSource: "Orca 默认记录（账户未确认）")
        let agyFiveHour = QuotaSnapshot(id: "agy-gemini-5h", title: "5 小时", remaining: 0.65,
            resetText: "—", provider: .antigravity, window: .fiveHour, group: "Gemini")
        let snapshot = DashboardSnapshot(planName: "Free", updatedText: "", periods: [],
            quotas: [agyWeekly, codex, agyFiveHour], models: [], dailyUsage: [])
        XCTAssertEqual(snapshot.visibleQuotas.map(\.id), ["agy-gemini-5h", "7d", "agy-gemini-7d"])
        XCTAssertEqual(snapshot.visibleQuotas(in: QuotaDisplayScope([.codexWeekly, .antigravityWeekly])).map(\.id), ["7d", "agy-gemini-7d"])
        XCTAssertEqual(snapshot.visibleQuotas(in: QuotaDisplayScope([.antigravityFiveHour])).map(\.id), ["agy-gemini-5h"])
        let status = StatusItemPresentation(snapshot: snapshot, configuration: .standard,
            now: Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertEqual(status.metrics.map(\.label), ["AGY 5H", "Codex 7d", "AGY 7d"])
        XCTAssertEqual(status.metrics.map(\.value), ["65%", "75%", "57%"])
        XCTAssertTrue(status.tooltip.contains("账户未确认"))
        XCTAssertTrue(status.tooltip.contains("分钟前观测"))
    }

    func testAntigravityStatusPresentationUsesPercentAndRespectsVisibility() {
        let quota = QuotaSnapshot(id: "5h", title: "5 小时", remaining: 0.5,
                                  resetText: "—", provider: .antigravity)
        let snapshot = DashboardSnapshot(planName: "Free", updatedText: "", periods: [], quotas: [quota], models: [], dailyUsage: [])
        let shown = StatusItemPresentation(snapshot: snapshot, configuration: .standard)
        XCTAssertEqual(shown.metrics.first?.label, "AGY 5H")
        XCTAssertTrue(shown.tooltip.contains("Antigravity 5H 额度"))
        XCTAssertEqual(NotchSummaryLayout.label(for: shown, quotaDisplay: .remaining), "5H 额度剩余")
        if let appearance = NSAppearance(named: .aqua) {
            for skin in AppSkinPreference.allCases {
                let theme = StatusItemTheme.resolve(skin: skin, preference: .system, appearance: appearance)
                let image = StatusItemRenderer(theme: theme).render(shown, appearance: appearance)
                XCTAssertEqual(image.size, shown.imageSize)
            }
        }
        let hidden = StatusItemPresentation(snapshot: snapshot, configuration: .init(
            showsLivePreview: true, quotaDisplay: .remaining, quotaScope: .none,
            showsResetCountdown: false
        ))
        XCTAssertTrue(hidden.metrics.isEmpty)
    }

    func testBothProvidersRenderAcrossSkinsAndCanBeHiddenIndependently() throws {
        let antigravity = QuotaSnapshot(id: "5h", title: "5 小时", remaining: 0.5,
                                        resetText: "—", provider: .antigravity)
        let codex = QuotaSnapshot(id: "7d", title: "7 天", remaining: 0.75, resetText: "—")
        let snapshot = DashboardSnapshot(planName: "Free", updatedText: "", periods: [],
                                         quotas: [codex, antigravity], models: [], dailyUsage: [])
        let presentation = StatusItemPresentation(snapshot: snapshot, configuration: .standard)
        XCTAssertEqual(presentation.metrics.map(\.label), ["AGY 5H", "Codex 7d"])
        XCTAssertEqual(presentation.metrics.map(\.value), ["50%", "75%"])
        XCTAssertEqual(antigravity.remainingDescription, "剩余额度")
        XCTAssertEqual(codex.remainingDescription, "剩余额度")
        XCTAssertTrue(presentation.tooltip.contains("Antigravity 5H 额度"))
        XCTAssertTrue(presentation.tooltip.contains("Codex 7 天额度"))
        for appearanceName in [NSAppearance.Name.aqua, .darkAqua] {
            let appearance = try XCTUnwrap(NSAppearance(named: appearanceName))
            for style in [StatusItemRenderer.Style.menuBar, .notch] {
                for skin in AppSkinPreference.allCases {
                    let theme = StatusItemTheme.resolve(skin: skin, preference: .system, appearance: appearance)
                    let image = StatusItemRenderer(style: style, theme: theme).render(presentation, appearance: appearance)
                    XCTAssertEqual(image.size, presentation.imageSize)
                    XCTAssertNotNil(image.tiffRepresentation)
                }
            }
        }
        for (option, expected) in [(QuotaDisplayOption.antigravityFiveHour, ["AGY 5H"]), (.codexWeekly, ["Codex 7d"])] {
            let configuration = MenuBarLabelConfiguration(
                showsLivePreview: true, quotaDisplay: .remaining,
                quotaScope: QuotaDisplayScope([option]), showsResetCountdown: false
            )
            XCTAssertEqual(StatusItemPresentation(snapshot: snapshot, configuration: configuration).metrics.map(\.label), expected)
        }
    }

    private func seedLocalUsageWithWeeklyQuota(at databaseURL: URL) throws {
        try FileManager.default.createDirectory(
            at: databaseURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let storage = try UsageStore(databaseURL: databaseURL)
        try storage.commit(ImportBatch(
            file: FileCheckpoint(
                fileID: "local-quota-source", deviceID: 1, inode: 1,
                path: "/synthetic/local-quota.jsonl", fileSize: 10, committedOffset: 10,
                generation: 0, threadID: "thread-1", lastRecordAtMilliseconds: 999_000,
                lastSuccessAtMilliseconds: 999_000, formatStatus: "supported", lastError: nil
            ),
            usageEvents: [StoredUsageEvent(
                fingerprint: "usage", observedAtMilliseconds: 999_000,
                threadID: "thread-1", sourceKind: .cli, model: "test-model",
                plan: PlanResolver.resolve(rawValue: "plus"),
                usage: TokenUsageDelta(
                    uncachedInput: 10, cachedInput: 0, visibleOutput: 0, reasoning: 0
                ),
                sourceFileID: "local-quota-source", sourceOffset: 10
            )],
            quotaEvents: [StoredQuotaEvent(
                fingerprint: "local-weekly", threadID: "thread-1",
                observation: QuotaObservation(
                    kind: .weekly, observedAtMilliseconds: 999_000,
                    windowMinutes: 10_080, remaining: 0.75,
                    resetsAtMilliseconds: 2_000_000,
                    plan: PlanResolver.resolve(rawValue: "plus")
                ),
                sourceKind: .cli
            )],
            stateEvents: [], sessions: [], threadCheckpoints: []
        ))
    }

    func testSubscriptionReadCannotRestoreSnapshotsDuringRebuild() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let codexRoot = directory.appendingPathComponent("synthetic-codex", isDirectory: true)
        let databaseURL = directory.appendingPathComponent("usage.sqlite")
        try FileManager.default.createDirectory(at: codexRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try seedLocalUsageWithWeeklyQuota(at: databaseURL)

        let read = ChannelPriorityProbe()
        let rebuildGate = LiveSerializationProbe()
        let client = try LiveDashboardDataClient(
            codexRootURL: codexRoot, databaseURL: databaseURL,
            now: { Date(timeIntervalSince1970: 1_000) }, calendar: .fixture,
            beforeImport: { _ in await rebuildGate.pause() },
            beforeQuery: { await read.enterQuery(DashboardQueryTaskContext.label) }
        )
        let store = DashboardStore(client: client, automaticRefreshEnabled: false)
        await store.loadCached()
        XCTAssertEqual(store.snapshot?.totalTokens, 10)

        // Hold a pre-reset read, then let it return while replay is still blocked.
        let earlier = Task {
            await DashboardQueryTaskContext.$label.withValue("holder") {
                await store.subscriptionPreferenceDidChange()
            }
        }
        await eventually { await read.holderIsPaused }
        let rebuild = Task { await store.rebuildFromLocalData() }
        await eventually { store.isRebuildingData }
        XCTAssertNil(store.snapshot)
        await read.resumeHolder()
        await earlier.value
        XCTAssertTrue(store.isRebuildingData)
        XCTAssertNil(store.snapshot)
        XCTAssertNil(store.aggregateSnapshot)
        if case .loading = store.state {} else { XCTFail("Expected to keep the rebuild loading state") }

        await rebuildGate.resumeForegroundImport()
        await rebuild.value
        guard case .empty = store.state else { return XCTFail("No local files to replay") }
    }

    func testLiveClientLoadsLocalWeeklyQuota() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DashboardStoreLocalQuotaTests-\(UUID().uuidString)", isDirectory: true)
        let codexRoot = directory.appendingPathComponent("synthetic-codex", isDirectory: true)
        let databaseURL = directory.appendingPathComponent("synthetic-app-support/AgentVista.sqlite")
        try FileManager.default.createDirectory(at: codexRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try seedLocalUsageWithWeeklyQuota(at: databaseURL)
        let client = try LiveDashboardDataClient(
            codexRootURL: codexRoot,
            databaseURL: databaseURL,
            now: { Date(timeIntervalSince1970: 1_000) },
            calendar: .fixture
        )

        guard case let .loaded(snapshot, _) = try await client.loadCached() else {
            return XCTFail("Expected loaded local dashboard")
        }
        XCTAssertEqual(snapshot.planName, "Plus")
        XCTAssertEqual(snapshot.visibleQuotas.map(\.id), ["7d"])
        XCTAssertEqual(snapshot.weeklyQuota?.remaining ?? -1, 0.75, accuracy: 0.000_001)
    }

    func testRefreshProjectionReadsFreshInputsAcrossQuotaResetAndMidnight() async throws {
        for boundary in [2_000.0, 86_400.0] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let url = root.appendingPathComponent("usage.sqlite")
            defer { try? FileManager.default.removeItem(at: root) }
            try seedLocalUsageWithWeeklyQuota(at: url)
            let clock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: boundary - 1))
            let probe = LiveSerializationProbe()
            let client = try LiveDashboardDataClient(
                codexRootURL: root, databaseURL: url, now: { clock.withLock { $0 } },
                calendar: UsageCalendar.utc, beforeQuery: { await probe.recordQueryEntry() }
            )
            let update = try await client.refreshForDisplay()
            let project = try XCTUnwrap(update.project)
            clock.withLock { $0 = Date(timeIntervalSince1970: boundary + 1) }
            guard case .loaded(let snapshot, _) = try await project(.codex) else {
                return XCTFail("Expected a current Codex snapshot")
            }
            XCTAssertTrue(snapshot.quotas.isEmpty)
            XCTAssertTrue(snapshot.issues.contains(.expiredQuota(id: "7d")))
            let reads = await probe.queryEntryCount
            XCTAssertEqual(reads, 2)
        }
    }

    func testLaterImportInvalidatesPendingChannelProjection() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = root.appendingPathComponent("usage.sqlite")
        defer { try? FileManager.default.removeItem(at: root) }
        try seedLocalUsageWithWeeklyQuota(at: url)
        let probe = LiveSerializationProbe()
        let client = try LiveDashboardDataClient(
            codexRootURL: root, databaseURL: url, now: { Date(timeIntervalSince1970: 1_000) },
            calendar: .fixture, beforeQuery: { await probe.recordQueryEntry() }
        )
        let update = try await client.refreshForDisplay()
        let project = try XCTUnwrap(update.project)
        try SQLiteDatabase(url: url).execute(sql: "DELETE FROM quota_snapshots")
        _ = try await client.backfillHistory()
        guard case .loaded(let snapshot, _) = try await project(.codex) else {
            return XCTFail("Expected the Codex snapshot after backfill")
        }
        XCTAssertTrue(snapshot.quotas.isEmpty)
        let reads = await probe.queryEntryCount
        XCTAssertEqual(reads, 3)
    }

    func testSelectedChannelUsesOneDatabaseReadPerForegroundRefresh() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = root.appendingPathComponent("usage.sqlite")
        defer { try? FileManager.default.removeItem(at: root) }
        try seedLocalUsageWithWeeklyQuota(at: url)
        let probe = LiveSerializationProbe()
        let client = try LiveDashboardDataClient(
            codexRootURL: root, databaseURL: url,
            now: { Date(timeIntervalSince1970: 1_000) }, calendar: .fixture,
            beforeQuery: { await probe.recordQueryEntry() }
        )
        let store = DashboardStore(client: client, automaticRefreshEnabled: false)
        func settle(_ channel: UsageChannel) async throws {
            for _ in 0..<500 where store.isChannelLoading {
                try await Task.sleep(for: .milliseconds(2))
            }
            XCTAssertFalse(store.isChannelLoading)
            XCTAssertEqual(store.snapshot?.channel, channel)
        }
        for channel in [UsageChannel.codex, .antigravity] {
            store.selectChannel(channel)
            try await settle(channel)
            let before = await probe.queryEntryCount
            await store.refreshUsage()
            try await settle(channel)
            let after = await probe.queryEntryCount
            XCTAssertEqual(after - before, 1)
            XCTAssertEqual(store.aggregateSnapshot?.totalTokens, 10)
            XCTAssertEqual(store.snapshot?.totalTokens, channel == .codex ? 10 : 0)
            XCTAssertEqual(store.snapshot?.quotas.count, channel == .codex ? 1 : 0)
        }
    }

    func testCachedAndChannelQueriesFinishWhileImportIsPaused() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DashboardStoreGateTests-\(UUID().uuidString)", isDirectory: true)
        let codexRoot = directory.appendingPathComponent("synthetic-codex", isDirectory: true)
        let databaseURL = directory.appendingPathComponent("synthetic-app-support/AgentVista.sqlite")
        try FileManager.default.createDirectory(at: codexRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let probe = LiveSerializationProbe()
        let client = try LiveDashboardDataClient(
            codexRootURL: codexRoot,
            databaseURL: databaseURL,
            now: { Date(timeIntervalSince1970: 1_000) },
            calendar: .fixture,
            beforeImport: { scope in await probe.pauseForegroundImport(scope) },
            beforeQuery: { await probe.recordQueryEntry() }
        )

        async let refreshResult = client.refreshUsage()
        await eventually { await probe.foregroundImportIsPaused }
        let completed = expectation(description: "both reads finish before the import resumes")
        let reads = Task {
            defer { completed.fulfill() }
            _ = try await client.loadCached()
            return try await client.loadCached(channel: .codex)
        }
        await fulfillment(of: [completed], timeout: 1)
        await probe.resumeForegroundImport()
        _ = try await refreshResult
        guard case .loaded(let snapshot, _) = try await reads.value else {
            return XCTFail("Expected a Codex snapshot")
        }
        XCTAssertEqual(snapshot.channel, .codex)
        let finalQueryCount = await probe.queryEntryCount
        XCTAssertEqual(finalQueryCount, 3)
    }

    func testChannelCanFinishWhileAggregateIsAnalyzingCommittedUsage() async throws {
        try await verifyInteractiveReadDuringAnalysis(afterImport: false)
    }

    func testChannelCanFinishWhileRefreshAnalyzesItsFinalSnapshot() async throws {
        try await verifyInteractiveReadDuringAnalysis(afterImport: true)
    }

    private func verifyInteractiveReadDuringAnalysis(afterImport: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try seedLocalUsageWithWeeklyQuota(at: directory.appendingPathComponent("usage.sqlite"))
        let pause = AnalysisPause(channel: .all)
        defer { pause.resume() }
        let client = try pause.client(in: directory)
        let aggregate = Task {
            if afterImport { return try await client.refreshUsage() }
            return try await client.loadCached()
        }
        await fulfillment(of: [pause.entered], timeout: 2)
        let completed = expectation(description: "channel finishes before aggregate analysis resumes")
        let interactive = Task {
            defer { completed.fulfill() }
            return try await client.loadCached(channel: .codex)
        }
        await fulfillment(of: [completed], timeout: 1)
        pause.resume()
        guard case .loaded(let all, _) = try await aggregate.value,
              case .loaded(let codex, _) = try await interactive.value else {
            return XCTFail("Expected both committed snapshots")
        }
        XCTAssertEqual(all.totalTokens, 10)
        XCTAssertEqual(codex.channel, .codex)
        XCTAssertEqual(codex.totalTokens, 10)
        XCTAssertEqual(codex.weeklyQuota?.remaining, 0.75)
    }

    func testOverlappingAnalysisUsesUsageAndSourceFactsFromTheSameCommit() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pause = AnalysisPause(channel: .codex)
        defer { pause.resume() }
        let client = try pause.client(in: directory)
        let channel = Task { try await client.loadCached(channel: .codex) }
        await fulfillment(of: [pause.entered], timeout: 2)

        // Commit after the channel collected its inputs but before it computed its result.
        try seedLocalUsageWithWeeklyQuota(at: directory.appendingPathComponent("usage.sqlite"))
        let completed = expectation(description: "new aggregate sees the later commit")
        let aggregate = Task {
            defer { completed.fulfill() }
            return try await client.loadCached()
        }
        await fulfillment(of: [completed], timeout: 1)
        pause.resume()
        guard case .loaded(let old, let before) = try await channel.value,
              case .loaded(let new, let after) = try await aggregate.value else {
            return XCTFail("Expected snapshots on either side of the commit")
        }
        XCTAssertEqual(old.totalTokens, 0)
        XCTAssertNil(old.weeklyQuota)
        XCTAssertEqual(before.cli, .missing)
        XCTAssertEqual(new.totalTokens, 10)
        XCTAssertEqual(new.weeklyQuota?.remaining, 0.75)
        XCTAssertEqual(after.cli, .connected)
    }

    func testCancelledAnalysisDiscardsLateResultAndAdmitsTheNextChannel() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let ready = expectation(description: "Codex result is waiting to return")
        let (waiting, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let client = try LiveDashboardDataClient(
            codexRootURL: directory, databaseURL: directory.appendingPathComponent("usage.sqlite"),
            analyze: { query in
                let result = try query.snapshot()
                if query.channel == .codex {
                    ready.fulfill()
                    for await _ in waiting {}
                }
                return result
            }
        )
        let codex = Task { try await client.loadCached(channel: .codex) }
        await fulfillment(of: [ready], timeout: 2)
        let second = expectation(description: "only one channel analysis can hold input rows")
        second.isInverted = true
        let antigravity = Task {
            let result = try await client.loadCached(channel: .antigravity)
            second.fulfill()
            return result
        }
        await fulfillment(of: [second], timeout: 0.1)
        codex.cancel()
        release.finish()
        let resumed = try await antigravity.value
        guard case .failure(let error) = await codex.result, error is CancellationError else {
            return XCTFail("A cancelled query must discard even a fully computed snapshot")
        }
        guard case .loaded(let next, _) = resumed else {
            return XCTFail("Expected the next channel to acquire the slot")
        }
        XCTAssertEqual(next.channel, .antigravity)
    }

    func testCancelledRebuildLeavesAggregateAvailableWhileChannelAnalysisIsPaused() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try seedLocalUsageWithWeeklyQuota(at: directory.appendingPathComponent("usage.sqlite"))
        let pause = AnalysisPause(channel: .codex)
        defer { pause.resume() }
        let client = try pause.client(in: directory)
        let channel = Task { try await client.loadCached(channel: .codex) }
        await fulfillment(of: [pause.entered], timeout: 2)

        let reset = expectation(description: "reset must wait for the old analysis")
        reset.isInverted = true
        let rebuild = Task {
            try await client.rebuildFromLocalData { progress in
                if progress.stage == .resetting { reset.fulfill() }
            }
        }
        await fulfillment(of: [reset], timeout: 0.1)
        rebuild.cancel()
        let cancelled = expectation(description: "rebuild can leave the queue")
        Task {
            if case .failure(let error) = await rebuild.result, error is CancellationError { cancelled.fulfill() }
        }
        await fulfillment(of: [cancelled], timeout: 1)

        let completed = expectation(description: "no leaked aggregate reservation")
        let aggregate = Task {
            defer { completed.fulfill() }
            return try await client.loadCached()
        }
        await fulfillment(of: [completed], timeout: 1)
        pause.resume()
        _ = try await channel.value
        guard case .loaded(let snapshot, _) = try await aggregate.value else {
            return XCTFail("Cancelling a queued reset must leave committed usage intact")
        }
        XCTAssertEqual(snapshot.totalTokens, 10)
    }

    func testRebuildDoesNotExposePartiallyReplayedHistory() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let probe = LiveSerializationProbe()
        let client = try LiveDashboardDataClient(
            codexRootURL: directory, databaseURL: directory.appendingPathComponent("usage.sqlite"),
            beforeQuery: { await probe.recordQueryEntry() }
        )
        let rebuild = Task {
            try await client.rebuildFromLocalData { progress in
                if progress.stage == .discovering { await probe.pause() }
            }
        }
        for _ in 0..<200 {
            if await probe.foregroundImportIsPaused { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let paused = await probe.foregroundImportIsPaused
        XCTAssertTrue(paused)
        let read = Task { try await client.loadCached(channel: .codex) }
        for _ in 0..<100 { await Task.yield() }
        let entries = await probe.queryEntryCount
        XCTAssertEqual(entries, 0)
        await probe.resumeForegroundImport()
        _ = try await (rebuild.value, read.value)
    }

    func testCancellingQueuedCachedLoadFinishesBeforeActiveReaderIsReleased() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DashboardStoreGateCancellation-\(UUID().uuidString)", isDirectory: true)
        let codexRoot = directory.appendingPathComponent("synthetic-codex", isDirectory: true)
        let databaseURL = directory.appendingPathComponent("synthetic-app-support/AgentVista.sqlite")
        try FileManager.default.createDirectory(at: codexRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let probe = LiveSerializationProbe()
        let client = try LiveDashboardDataClient(
            codexRootURL: codexRoot,
            databaseURL: databaseURL,
            now: { Date(timeIntervalSince1970: 1_000) },
            calendar: .fixture,
            beforeQuery: {
                await probe.recordQueryEntry()
                await probe.pause()
            }
        )
        let holder = Task { try await client.loadCached() }
        await eventually { await probe.foregroundImportIsPaused }
        let queued = Task { () -> Error? in
            do {
                _ = try await client.loadCached()
                return nil
            } catch {
                return error
            }
        }
        for _ in 0..<100 { await Task.yield() }
        let queuedFinished = expectation(description: "cancelled gate waiter finishes")
        Task {
            _ = await queued.value
            queuedFinished.fulfill()
        }

        queued.cancel()
        await fulfillment(of: [queuedFinished], timeout: 0.2)

        let cancellationError = await queued.value
        XCTAssertTrue(cancellationError is CancellationError)
        let queryEntryCount = await probe.queryEntryCount
        XCTAssertEqual(queryEntryCount, 1)
        await probe.resumeForegroundImport()
        _ = try await holder.value
    }

    func testChannelQueryIsPrioritizedOverQueuedBackgroundQuery() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DashboardChannelPriority-\(UUID().uuidString)", isDirectory: true)
        let codexRoot = directory.appendingPathComponent("synthetic-codex", isDirectory: true)
        let databaseURL = directory.appendingPathComponent("synthetic-app-support/AgentVista.sqlite")
        try FileManager.default.createDirectory(at: codexRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let probe = ChannelPriorityProbe()
        let client = try LiveDashboardDataClient(
            codexRootURL: codexRoot,
            databaseURL: databaseURL,
            beforeQuery: { await probe.enterQuery(DashboardQueryTaskContext.label) }
        )

        let holder = Task {
            try await DashboardQueryTaskContext.$label.withValue("holder") { try await client.loadCached() }
        }
        await eventually { await probe.holderIsPaused }
        let background = Task {
            await probe.markStarted("background")
            return try await DashboardQueryTaskContext.$label.withValue("background") { try await client.loadCached() }
        }
        await eventually { await probe.hasStarted("background") }
        for _ in 0..<200 { await Task.yield() }
        let interactive = Task {
            await probe.markStarted("interactive")
            return try await DashboardQueryTaskContext.$label.withValue("interactive") {
                try await client.loadCached(channel: .antigravity)
            }
        }
        await eventually { await probe.hasStarted("interactive") }
        for _ in 0..<200 { await Task.yield() }
        await probe.resumeHolder()

        _ = try await (holder.value, background.value, interactive.value)
        let queryOrder = await probe.queryOrder
        XCTAssertEqual(queryOrder, ["holder", "interactive", "background"])
    }

    func testCachedZeroUsageWithPersistedCurrentMalformedFileFailsInsteadOfEmpty() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DashboardStoreCachedHealth-\(UUID().uuidString)", isDirectory: true)
        let codexRoot = directory.appendingPathComponent("synthetic-codex", isDirectory: true)
        let databaseURL = directory.appendingPathComponent("synthetic-app-support/AgentVista.sqlite")
        try FileManager.default.createDirectory(
            at: databaseURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(at: codexRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try UsageStore(databaseURL: databaseURL)
        try store.commit(ImportBatch(
            file: FileCheckpoint(
                fileID: "current-bad", deviceID: 1, inode: 1,
                path: "/synthetic/current-bad.jsonl", fileSize: 10, committedOffset: 0,
                generation: 0, threadID: nil, lastRecordAtMilliseconds: 1_000,
                lastSuccessAtMilliseconds: nil, formatStatus: "error",
                lastError: "malformed-event"
            ),
            usageEvents: [], quotaEvents: [], stateEvents: [], sessions: [], threadCheckpoints: []
        ))
        try store.persistSourceStatus(
            indexHealth: .missing,
            discoveredFileIDs: ["current-bad"],
            issues: [],
            processedFileCount: 1
        )
        let client = try LiveDashboardDataClient(
            codexRootURL: codexRoot,
            databaseURL: databaseURL,
            now: { Date(timeIntervalSince1970: 1_000) },
            calendar: .fixture
        )

        do {
            _ = try await client.loadCached()
            XCTFail("Expected persisted malformed current file to block empty state")
        } catch {
            XCTAssertFalse(error is CancellationError)
        }
    }

    func testCachedUsageWithPersistedDegradedIndexIsStaleButMissingIndexIsLoaded() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DashboardStoreCachedIndexHealth-\(UUID().uuidString)", isDirectory: true)
        let codexRoot = directory.appendingPathComponent("synthetic-codex", isDirectory: true)
        let databaseURL = directory.appendingPathComponent("synthetic-app-support/AgentVista.sqlite")
        try FileManager.default.createDirectory(
            at: databaseURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(at: codexRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try UsageStore(databaseURL: databaseURL)
        try store.commit(ImportBatch(
            file: FileCheckpoint(
                fileID: "cached-usage", deviceID: 1, inode: 1,
                path: "/synthetic/cached-usage.jsonl", fileSize: 10, committedOffset: 10,
                generation: 0, threadID: "cached-thread", lastRecordAtMilliseconds: 1_000,
                lastSuccessAtMilliseconds: 1_000, formatStatus: "supported", lastError: nil
            ),
            usageEvents: [StoredUsageEvent(
                fingerprint: "cached-index-usage", observedAtMilliseconds: 1_000,
                threadID: "cached-thread", sourceKind: .cli, model: "test-model",
                plan: PlanResolver.resolve(rawValue: "plus"),
                usage: TokenUsageDelta(
                    uncachedInput: 42, cachedInput: 0, visibleOutput: 0, reasoning: 0
                ),
                sourceFileID: "cached-usage", sourceOffset: 10
            )],
            quotaEvents: [], stateEvents: [], sessions: [], threadCheckpoints: []
        ))
        try store.persistSourceStatus(
            indexHealth: .degraded("sensitive"),
            discoveredFileIDs: ["cached-usage"],
            issues: [],
            processedFileCount: 1
        )

        let degradedClient = try LiveDashboardDataClient(
            codexRootURL: codexRoot,
            databaseURL: databaseURL,
            now: { Date(timeIntervalSince1970: 1_000) },
            calendar: .fixture
        )
        guard case .stale = try await degradedClient.loadCached() else {
            return XCTFail("Expected persisted degraded index to make cached usage stale")
        }

        try store.persistSourceStatus(
            indexHealth: .missing,
            discoveredFileIDs: ["cached-usage"],
            issues: [],
            processedFileCount: 0
        )
        let missingClient = try LiveDashboardDataClient(
            codexRootURL: codexRoot,
            databaseURL: databaseURL,
            now: { Date(timeIntervalSince1970: 1_000) },
            calendar: .fixture
        )
        guard case .loaded = try await missingClient.loadCached() else {
            return XCTFail("A missing index alone must not make cached usage stale")
        }
    }

    func testCachedCurrentReadFailureWithoutCheckpointSurvivesRestartAndFailsSafely() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DashboardStoreCachedReadHealth-\(UUID().uuidString)", isDirectory: true)
        let codexRoot = directory.appendingPathComponent("synthetic-codex", isDirectory: true)
        let databaseURL = directory.appendingPathComponent("synthetic-app-support/AgentVista.sqlite")
        try FileManager.default.createDirectory(
            at: databaseURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(at: codexRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try UsageStore(databaseURL: databaseURL)
        try store.persistSourceStatus(
            indexHealth: .missing,
            discoveredFileIDs: ["unread-current"],
            issues: [.init(kind: .read, fileID: "unread-current", detail: "raw-sensitive")],
            processedFileCount: 0
        )
        XCTAssertTrue(try UsageStore(databaseURL: databaseURL).sourceFacts().hasDegradedFiles)

        let client = try LiveDashboardDataClient(
            codexRootURL: codexRoot,
            databaseURL: databaseURL,
            now: { Date(timeIntervalSince1970: 1_000) },
            calendar: .fixture
        )
        do {
            _ = try await client.loadCached()
            XCTFail("Expected persisted current read failure to block an empty dashboard")
        } catch {
            XCTAssertFalse(error is CancellationError)
        }
    }

    private func eventually(
        _ condition: @escaping @MainActor () async -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        // A fixed number of yields can expire before the SQLite reader
        // gets scheduled, especially when an expired warmup needs a new read.
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        repeat {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(1))
        } while !Task.isCancelled && ContinuousClock.now < deadline
        XCTFail("Condition was not met within two seconds", file: file, line: line)
    }
}

private enum FakeClientError: Error, Sendable {
    case fixture

    var sensitiveText: String { "fixture-secret" }
}

private actor CachingChannelDashboardDataClient: DashboardDataClient {
    private let quota: QuotaSnapshot?
    private var refreshed = false
    private var shouldPauseChannelQuery = false
    private var channelContinuation: CheckedContinuation<Void, Never>?
    private(set) var channelQueryCount = 0
    var channelQueryIsPaused: Bool { channelContinuation != nil }

    private let initialChannels: [UsageChannel: Task<DashboardSnapshot?, Never>]

    init(quota: QuotaSnapshot? = nil, initialChannels: [UsageChannel: Task<DashboardSnapshot?, Never>] = [:]) {
        self.quota = quota
        self.initialChannels = initialChannels
    }

    func loadInitial() async throws -> InitialDashboardData {
        InitialDashboardData(aggregate: try await loadCached(), channels: initialChannels)
    }

    func loadCached() async throws -> DashboardDataResult {
        .loaded(.fixture(todayTokens: refreshed ? 1_100 : 1_000), .fixture)
    }

    func loadCached(channel: UsageChannel) async throws -> DashboardDataResult {
        channelQueryCount += 1
        if shouldPauseChannelQuery {
            shouldPauseChannelQuery = false
            await withCheckedContinuation { channelContinuation = $0 }
        }
        return .loaded(.fixture(todayTokens: refreshed ? 450 : 400,
                                quotas: quota.map { [$0] } ?? [], channel: channel), .fixture)
    }

    func refreshUsage() async throws -> DashboardDataResult {
        refreshed = true
        return try await loadCached()
    }

    func backfillHistory() async throws -> DashboardDataResult { try await loadCached() }
    func rebuildFromLocalData(progress: @escaping ImportProgressHandler) async throws -> DashboardDataResult {
        try await loadCached()
    }

    func pauseNextChannelQuery() { shouldPauseChannelQuery = true }
    func resumeChannelQuery() {
        channelContinuation?.resume()
        channelContinuation = nil
    }
}

private actor ContendedChannelDashboardDataClient: DashboardDataClient {
    private var firstChannelContinuation: CheckedContinuation<Void, Never>?
    private var refreshCount = 0
    private(set) var channelQueryCount = 0
    var isFirstChannelWaiting: Bool { firstChannelContinuation != nil }

    func loadCached() async throws -> DashboardDataResult {
        .loaded(.fixture(todayTokens: 1_000 + refreshCount * 10), .fixture)
    }

    func loadCached(channel: UsageChannel) async throws -> DashboardDataResult {
        channelQueryCount += 1
        let tokens = 400 + refreshCount * 10
        if channelQueryCount == 1 {
            await withCheckedContinuation { firstChannelContinuation = $0 }
        }
        return .loaded(.fixture(todayTokens: tokens, channel: channel), .fixture)
    }

    func refreshUsage() async throws -> DashboardDataResult {
        refreshCount += 1
        return try await loadCached()
    }

    func backfillHistory() async throws -> DashboardDataResult { try await loadCached() }
    func rebuildFromLocalData(progress: @escaping ImportProgressHandler) async throws -> DashboardDataResult {
        try await loadCached()
    }

    func resumeFirstChannel() {
        firstChannelContinuation?.resume()
        firstChannelContinuation = nil
    }
}

private actor ChannelDashboardDataClient: DashboardDataClient {
    private var firstChannelContinuation: CheckedContinuation<Void, Never>?
    private var refreshed = false
    private var nextRefreshUnsupported = false
    var isFirstChannelWaiting: Bool { firstChannelContinuation != nil }

    func loadCached() async throws -> DashboardDataResult {
        .loaded(.fixture(todayTokens: refreshed ? 1_100 : 1_000), .fixture)
    }

    func loadCached(channel: UsageChannel) async throws -> DashboardDataResult {
        if channel == .codex {
            await withCheckedContinuation { firstChannelContinuation = $0 }
        }
        let tokens = channel == .antigravity ? (refreshed ? 450 : 400) : 100
        return .loaded(.fixture(todayTokens: tokens, channel: channel), .fixture)
    }

    func refreshUsage() async throws -> DashboardDataResult {
        if nextRefreshUnsupported {
            nextRefreshUnsupported = false
            return .unsupported("fixture")
        }
        refreshed = true
        return try await loadCached()
    }

    func backfillHistory() async throws -> DashboardDataResult { try await loadCached() }
    func rebuildFromLocalData(progress: @escaping ImportProgressHandler) async throws -> DashboardDataResult {
        try await loadCached()
    }

    func resumeFirstChannel() {
        firstChannelContinuation?.resume()
        firstChannelContinuation = nil
    }

    func makeNextRefreshUnsupported() { nextRefreshUnsupported = true }
}

private actor FakeDashboardDataClient: DashboardDataClient {
    nonisolated let clock = OSAllocatedUnfairLock<Date?>(initialState: nil)
    nonisolated var cacheContext: DashboardCacheContext {
        DashboardCacheContext(now: clock.withLock { $0 } ?? Date())
    }

    private var loadResult: DashboardDataResult
    private var currentResult: DashboardDataResult
    private var refreshResults: [DashboardDataResult]
    private let backfillResult: DashboardDataResult
    private let rebuildResult: DashboardDataResult
    private var refreshFailure: FakeClientError?
    private let pauseRefresh: Bool
    private let pauseBackfill: Bool
    private let pauseRebuild: Bool
    private let rebuildProgressUpdates: [ImportProgress]
    private var shouldPauseRead = false
    private var shouldPauseQuota = false
    private var pausedRead: CheckedContinuation<DashboardDataResult, any Error>?
    var readIsPaused: Bool { pausedRead != nil }
    private var refreshContinuations: [CheckedContinuation<Void, Never>] = []
    private var backfillContinuations: [CheckedContinuation<Void, Never>] = []
    private var rebuildContinuations: [CheckedContinuation<Void, Never>] = []

    private(set) var loadCachedCount = 0
    private(set) var refreshCount = 0
    private(set) var backfillCount = 0
    private(set) var completedBackfillCount = 0
    private(set) var rebuildCount = 0

    init(
        loadResult: DashboardDataResult,
        refreshResults: [DashboardDataResult],
        backfillResult: DashboardDataResult = .empty(.fixture),
        rebuildResult: DashboardDataResult = .empty(.fixture),
        refreshFailure: FakeClientError? = nil,
        pauseRefresh: Bool = false,
        pauseBackfill: Bool = false,
        pauseRebuild: Bool = false,
        rebuildProgressUpdates: [ImportProgress] = []
    ) {
        self.loadResult = loadResult
        currentResult = loadResult
        self.refreshResults = refreshResults
        self.backfillResult = backfillResult
        self.rebuildResult = rebuildResult
        self.refreshFailure = refreshFailure
        self.pauseRefresh = pauseRefresh
        self.pauseBackfill = pauseBackfill
        self.pauseRebuild = pauseRebuild
        self.rebuildProgressUpdates = rebuildProgressUpdates
    }

    func pauseNextRead() { shouldPauseRead = true }
    func clearRefreshFailure() { refreshFailure = nil }
    func pauseQuotaRead() { shouldPauseQuota = true }
    func setCachedResult(_ result: DashboardDataResult) { loadResult = result }

    private(set) var localScopes: [DashboardRefreshScope] = []
    private(set) var quotaScopes: [DashboardRefreshScope] = []

    func refreshForDisplay(in scope: DashboardRefreshScope) async throws -> DashboardUpdate {
        localScopes.append(scope)
        return DashboardUpdate(aggregate: try await refreshUsage(), shouldConfirmPartialRead: true)
    }

    func updateQuotaObservations(in scope: DashboardRefreshScope) async throws -> Bool {
        quotaScopes.append(scope)
        guard shouldPauseQuota else { return false }
        shouldPauseQuota = false
        _ = try await withCheckedThrowingContinuation { pausedRead = $0 }
        return true
    }

    func finishRead(_ result: Result<DashboardDataResult, FakeClientError>) {
        pausedRead?.resume(with: result)
        pausedRead = nil
    }

    func loadCached() async throws -> DashboardDataResult {
        loadCachedCount += 1
        if shouldPauseRead {
            shouldPauseRead = false
            return try await withCheckedThrowingContinuation { pausedRead = $0 }
        }
        currentResult = loadResult
        return loadResult
    }

    func refreshUsage() async throws -> DashboardDataResult {
        refreshCount += 1
        if pauseRefresh {
            await withCheckedContinuation { refreshContinuations.append($0) }
        }
        if let refreshFailure { throw refreshFailure }
        let result = refreshResults.removeFirst()
        currentResult = result
        return result
    }

    func backfillHistory() async throws -> DashboardDataResult {
        backfillCount += 1
        if pauseBackfill {
            await withCheckedContinuation { backfillContinuations.append($0) }
        }
        completedBackfillCount += 1
        currentResult = backfillResult
        return backfillResult
    }

    func rebuildFromLocalData(
        progress: @escaping ImportProgressHandler
    ) async throws -> DashboardDataResult {
        for update in rebuildProgressUpdates {
            await progress(update)
        }
        rebuildCount += 1
        if pauseRebuild {
            await withCheckedContinuation { rebuildContinuations.append($0) }
        }
        currentResult = rebuildResult
        return rebuildResult
    }

    func resumeRefresh() {
        refreshContinuations.forEach { $0.resume() }
        refreshContinuations.removeAll()
    }

    func resumeBackfill() {
        backfillContinuations.forEach { $0.resume() }
        backfillContinuations.removeAll()
    }

    func resumeRebuild() {
        rebuildContinuations.forEach { $0.resume() }
        rebuildContinuations.removeAll()
    }
}

private actor SuspendedSleeper {
    private var continuations: [UUID: CheckedContinuation<Void, any Error>] = [:]
    private(set) var callCount = 0
    private(set) var cancellationCount = 0
    private(set) var requestedDurations: [Duration] = []

    func sleep(for duration: Duration) async throws {
        let id = UUID()
        callCount += 1
        requestedDurations.append(duration)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                continuations[id] = continuation
            }
        } onCancel: {
            Task { await self.cancel(id: id) }
        }
    }

    func resumeNext() {
        guard let id = continuations.keys.first,
              let continuation = continuations.removeValue(forKey: id) else { return }
        continuation.resume()
    }

    private func cancel(id: UUID) {
        guard let continuation = continuations.removeValue(forKey: id) else { return }
        cancellationCount += 1
        continuation.resume(throwing: CancellationError())
    }
}

/// Holds the real calculation after all SQLite inputs have been collected.
private final class AnalysisPause: Sendable {
    let entered = XCTestExpectation(description: "analysis received prepared data")
    private let channel: UsageChannel
    private let (waiting, release) = AsyncStream<Void>.makeStream()

    init(channel: UsageChannel) { self.channel = channel }

    func client(in directory: URL) throws -> LiveDashboardDataClient {
        try LiveDashboardDataClient(
            codexRootURL: directory, databaseURL: directory.appendingPathComponent("usage.sqlite"),
            now: { Date(timeIntervalSince1970: 1_000) }, calendar: .fixture,
            analyze: { [self] query in
                if query.channel == channel {
                    entered.fulfill()
                    for await _ in waiting {}
                }
                return try query.snapshot()
            }
        )
    }

    func resume() { release.finish() }
}

private enum DashboardQueryTaskContext {
    @TaskLocal static var label = ""
}

private actor ChannelPriorityProbe {
    private var holderContinuation: CheckedContinuation<Void, Never>?
    private var started: Set<String> = []
    private(set) var holderIsPaused = false
    private(set) var queryOrder: [String] = []

    func enterQuery(_ label: String) async {
        queryOrder.append(label)
        guard label == "holder" else { return }
        holderIsPaused = true
        await withCheckedContinuation { holderContinuation = $0 }
    }

    func markStarted(_ label: String) { started.insert(label) }
    func hasStarted(_ label: String) -> Bool { started.contains(label) }
    func resumeHolder() {
        holderContinuation?.resume()
        holderContinuation = nil
    }
}

private actor LiveSerializationProbe {
    private var foregroundContinuation: CheckedContinuation<Void, Never>?
    private var foregroundReleased = false
    private(set) var foregroundImportIsPaused = false
    private(set) var queryEntryCount = 0

    func pauseForegroundImport(_ scope: ImportScope) async {
        guard scope == .foreground else { return }
        await pause()
    }

    func pause() async {
        guard !foregroundReleased else { return }
        foregroundImportIsPaused = true
        await withCheckedContinuation { foregroundContinuation = $0 }
    }

    func recordQueryEntry() {
        queryEntryCount += 1
    }

    func resumeForegroundImport() {
        foregroundReleased = true
        foregroundContinuation?.resume()
        foregroundContinuation = nil
    }
}

private extension SourceSummary {
    static let fixture = SourceSummary(
        cli: .connected,
        desktop: .connected,
        index: .connected,
        lastSuccessfulRefresh: Date(timeIntervalSince1970: 1)
    )
}

private extension DashboardSnapshot {
    static func fixture(
        todayTokens: Int,
        updatedText: String = "已刷新",
        quotas: [QuotaSnapshot] = [],
        channel: UsageChannel = .all
    ) -> DashboardSnapshot {
        DashboardSnapshot(
            planName: "Plus",
            updatedText: updatedText,
            periods: [
                .init(
                    id: "today", title: "今日", total: todayTokens,
                    uncachedInput: todayTokens, cachedInput: 0, output: 0, reasoning: 0
                ),
                .init(
                    id: "sevenDays", title: "7 日", total: todayTokens,
                    uncachedInput: todayTokens, cachedInput: 0, output: 0, reasoning: 0
                ),
                .init(
                    id: "thirtyDays", title: "30 日", total: todayTokens,
                    uncachedInput: todayTokens, cachedInput: 0, output: 0, reasoning: 0
                ),
                .init(
                    id: "allTime", title: "累计", total: todayTokens,
                    uncachedInput: todayTokens, cachedInput: 0, output: 0, reasoning: 0
                )
            ],
            quotas: quotas, models: [], dailyUsage: [], channel: channel
        )
    }
}

private extension Calendar {
    static var fixture: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        return calendar
    }
}

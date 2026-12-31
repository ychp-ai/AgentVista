import Foundation
import XCTest
@testable import AgentVista

final class UsageStoreTests: XCTestCase {
    func testVersionTwentyUpgradeTracksOnlyCommittedChangesToTheAffectedFiles() throws {
        let url = temporaryDatabaseURL()
        let original = try UsageStore(databaseURL: url)
        try original.commit(providerBatch(.codex, id: "before", total: 100))
        try downgradeToVersionTwenty(original.database)
        let store = try UsageStore(databaseURL: url)
        let reader = try UsageReader(readOnlyURL: url)
        XCTAssertTrue(try reader.usageFileRevisions(provider: .codex).isEmpty)
        XCTAssertEqual(try reader.totalUsage(), 100)
        try store.commit(providerBatch(.antigravity, id: "agy", total: 200))
        XCTAssertTrue(try reader.usageFileRevisions(provider: .codex).isEmpty)
        try store.commit(providerBatch(.codex, id: "next", total: 50))
        let revisions = try reader.usageFileRevisions(provider: .codex)
        XCTAssertEqual(revisions, ["next": 1])
        XCTAssertThrowsError(try store.database.inTransaction {
            try store.database.execute(sql: "DELETE FROM usage_events")
            throw CancellationError()
        })
        XCTAssertEqual(try reader.usageFileRevisions(provider: .codex), revisions)
        try store.database.execute(sql: "UPDATE usage_events SET source_file_id = 'moved' WHERE source_file_id = 'before'")
        XCTAssertEqual(try reader.usageFileRevisions(provider: .codex), ["next": 1, "before": 1, "moved": 1])
        try store.database.execute(sql: "DELETE FROM usage_events WHERE source_file_id = 'moved'")
        XCTAssertEqual(try reader.usageFileRevisions(provider: .codex)["moved"], 2)
        try store.database.execute(sql: "DROP TRIGGER usage_source_delete")
        XCTAssertThrowsError(try UsageStore(databaseURL: url))
    }

    func testUsageDayRevisionsFollowCommittedInsertsTimeMovesAndDeletes() throws {
        let url = temporaryDatabaseURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try UsageStore(databaseURL: url)
        let reader = try UsageReader(readOnlyURL: url)
        func revisions() throws -> [Int64: Int64] {
            var revisions: [Int64: Int64] = [:]
            for row in try reader.database.query(sql: "SELECT day_start_ms, revision FROM usage_day_revisions") {
                revisions[try XCTUnwrap(row["day_start_ms"]?.int64)] = try XCTUnwrap(row["revision"]?.int64)
            }
            return revisions
        }
        try writer.commit(providerBatch(.codex, id: "first", total: 100))
        let original = try revisions()
        XCTAssertEqual(original.count, 1)
        XCTAssertThrowsError(try writer.database.inTransaction {
            try writer.database.execute(sql: "DELETE FROM usage_events")
            throw CancellationError()
        })
        XCTAssertEqual(try revisions(), original)
        try writer.database.execute(sql: "UPDATE usage_events SET observed_at_ms = observed_at_ms + 86400000")
        let moved = try revisions()
        let day = try XCTUnwrap(original.keys.first)
        XCTAssertNotEqual(moved[day], original[day])
        XCTAssertNotNil(moved[day + 86_400_000])
        try writer.database.execute(sql: "DELETE FROM usage_events")
        XCTAssertNotEqual(try revisions()[day + 86_400_000], moved[day + 86_400_000])
    }

    func testWriterCanCommitWithoutInvalidatingAnActiveReadSnapshot() throws {
        let url = temporaryDatabaseURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try UsageStore(databaseURL: url)
        try writer.commit(providerBatch(.codex, id: "first", total: 100))
        let reader = try UsageReader(readOnlyURL: url)
        try reader.inReadSnapshot {
            XCTAssertEqual(try reader.totalUsage(), 100)
            try writer.commit(providerBatch(.antigravity, id: "second", total: 200))
            XCTAssertEqual(try reader.totalUsage(), 100)
            XCTAssertEqual(try reader.sessions().count, 1)
            XCTAssertNil(try reader.fileCheckpoint(fileID: "second"))
        }
        XCTAssertEqual(try reader.totalUsage(), 300)
        XCTAssertEqual(try reader.sessions().count, 2)
        XCTAssertEqual(try reader.fileCheckpoint(fileID: "second")?.committedOffset, 80)
    }

    func testReadOnlyConnectionCannotCreateOrMutateAndRecoversAfterFailure() throws {
        let url = temporaryDatabaseURL()
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertThrowsError(try UsageReader(readOnlyURL: url))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        let writer = try UsageStore(databaseURL: url)
        let reader = try UsageReader(readOnlyURL: url)
        try writer.commit(providerBatch(.codex, id: "first", total: 100))
        XCTAssertThrowsError(try reader.inReadSnapshot {
            _ = try reader.totalUsage()
            try reader.database.execute(sql: "DELETE FROM usage_events")
        })
        try writer.commit(providerBatch(.antigravity, id: "second", total: 200))
        XCTAssertEqual(try reader.inReadSnapshot { try reader.totalUsage() }, 300)
    }

    func testReaderSkipsUncommittedRowsAndSeesOnlyTheNextCommit() throws {
        let url = temporaryDatabaseURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try UsageStore(databaseURL: url)
        try writer.commit(providerBatch(.codex, id: "first", total: 100))
        let reader = try UsageReader(readOnlyURL: url)
        try writer.database.inTransaction {
            try writer.database.execute(sql: "DELETE FROM usage_events")
            XCTAssertEqual(try reader.inReadSnapshot { try reader.totalUsage() }, 100)
        }
        XCTAssertEqual(try reader.inReadSnapshot { try reader.totalUsage() }, 0)
    }

    func testRetainedRowsKeepValuesWhenColumnTypesChange() throws {
        let database = try SQLiteDatabase(url: temporaryDatabaseURL())
        let sql = """
            SELECT 1 AS id, 'first' AS value, NULL AS detail
            UNION ALL SELECT 2, NULL, 3.5
            UNION ALL SELECT 3, 42, 'last'
            """
        let rows = try database.query(sql: sql)
        XCTAssertEqual(rows, [
            ["id": .integer(1), "value": .text("first"), "detail": .null],
            ["id": .integer(2), "value": .null, "detail": .real(3.5)],
            ["id": .integer(3), "value": .integer(42), "detail": .text("last")]
        ])
        XCTAssertEqual(try database.mapQuery(sql: sql) { $0["value"] }, rows.map { $0["value"] })
    }

    func testDashboardActivityAggregationIsolatesChannelsAndPreservesSpawnBoundaries() throws {
        let url = temporaryDatabaseURL()
        let store = try UsageStore(databaseURL: url)
        try store.commit(providerBatch(.codex, id: "codex", total: 100, activityName: "spawn_agent"))
        try store.commit(providerBatch(.antigravity, id: "agy", total: 200, activityName: "spawn_agent"))

        func counts(_ channel: UsageChannel, end: Int64) throws -> [StoredDashboardActivityCount] {
            try store.dashboardActivityCounts(todayStart: 2_000, sevenDayStart: 1_000, thirtyDayStart: 0,
                                              toMilliseconds: end, channel: channel)
        }
        XCTAssertTrue(try counts(.codex, end: 2_000).isEmpty)
        let codex = try XCTUnwrap(counts(.codex, end: 2_001).first)
        XCTAssertEqual(codex.threadID, "thread-codex")
        XCTAssertEqual([codex.today, codex.sevenDays, codex.thirtyDays, codex.allTime], [1, 1, 1, 1])
        XCTAssertEqual(try counts(.antigravity, end: 2_001).map(\.threadID), ["thread-agy"])
        XCTAssertEqual(try counts(.all, end: 2_001).count, 2)
        XCTAssertTrue(try counts(.noneSelected, end: 2_001).isEmpty)
        XCTAssertTrue(try store.spawnActivities(toMilliseconds: 2_000, channel: .codex).isEmpty)
        XCTAssertEqual(try store.spawnActivities(toMilliseconds: 2_001, channel: .codex).map(\.threadID),
                       ["thread-codex"])

        let database = try SQLiteDatabase(url: url)
        try database.execute(sql: "UPDATE activity_events SET source_kind = 'future-source' WHERE provider = 'codex'")
        XCTAssertEqual(try counts(.antigravity, end: 2_001).count, 1)
        XCTAssertThrowsError(try counts(.codex, end: 2_001))
    }

    @MainActor
    func testFirstCodexSelectionCanDisplayWhileStartupImportHoldsDatabase() async throws {
        try await checkSelectionDuringImport(.codex, tokens: 100, tool: "read")
    }

    @MainActor
    func testFirstAntigravitySelectionCanDisplayWhileStartupImportHoldsDatabase() async throws {
        try await checkSelectionDuringImport(.antigravity, tokens: 200, tool: "write")
    }

    @MainActor
    private func checkSelectionDuringImport(_ channel: UsageChannel, tokens: Int, tool: String) async throws {
        let url = temporaryDatabaseURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let database = try UsageStore(databaseURL: url)
        try database.commit(providerBatch(.codex, id: "codex", total: 100, activityName: "read"))
        try database.commit(providerBatch(.antigravity, id: "agy", total: 200, activityName: "write"))
        let (entered, signal) = AsyncStream<Void>.makeStream()
        let (blocked, release) = AsyncStream<Void>.makeStream()
        let client = try LiveDashboardDataClient(
            codexRootURL: url.appendingPathExtension("synthetic"), databaseURL: url,
            beforeImport: { scope in
                guard scope == .foreground else { return }
                signal.yield()
                signal.finish()
                for await _ in blocked { break }
            }
        )
        let store = DashboardStore(client: client, automaticRefreshEnabled: false)
        await store.loadCached()
        XCTAssertEqual(store.snapshot?.totalTokens, 300)
        let refresh = Task { try await client.refreshUsage() }
        for await _ in entered { break }
        store.selectChannel(channel)
        // Keep the importer blocked through the assertions, even on a busy test host.
        let deadline = ContinuousClock.now + .seconds(5)
        while store.isChannelLoading && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(store.snapshot?.channel, channel)
        XCTAssertEqual(store.snapshot?.totalTokens, tokens)
        XCTAssertEqual(store.snapshot?.activityRankings.allTime.tools.map(\.name), [tool])
        XCTAssertFalse(store.isChannelLoading)
        XCTAssertEqual(store.aggregateSnapshot?.totalTokens, 300)
        store.selectChannel(.all)
        XCTAssertEqual(store.snapshot?.totalTokens, 300)
        refresh.cancel()
        release.finish()
        _ = await refresh.result
    }

    func testInterruptedCodexReplayNeverExposesOrCommitsReplacementBatches() throws {
        let url = temporaryDatabaseURL()
        let store = try UsageStore(databaseURL: url)
        try store.commit(providerBatch(.codex, id: "previous", total: 120))
        try store.commit(providerBatch(.antigravity, id: "other", total: 10))
        let reader = try UsageReader(readOnlyURL: url)
        let revisions = try reader.usageDayRevisions()
        XCTAssertThrowsError(try store.replayCodex { commit in
            try commit(providerBatch(.codex, id: "new", total: 370))
            XCTAssertEqual(try store.totalUsage(), 380)
            XCTAssertEqual(try reader.totalUsage(), 130)
            XCTAssertEqual(try reader.usageDayRevisions(), revisions)
            throw CancellationError()
        }) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(try store.totalUsage(), 130)
        XCTAssertEqual(try reader.hourlyUsage().reduce(0) { $0 + $1.totalTokens }, 130)
        XCTAssertEqual(try reader.usageDayRevisions(), revisions)
        XCTAssertNotNil(try reader.fileCheckpoint(fileID: "previous"))
        XCTAssertNil(try reader.fileCheckpoint(fileID: "new"))
    }

    func testChannelReusesOnlyMatchingCommittedAggregateHistoryAndStillReadsMetadata() throws {
        let store = try makeStore()
        try store.commit(providerBatch(.codex, id: "cli", total: 100, activityName: "read"))
        try store.commit(providerBatch(.antigravity, id: "agy", total: 200, activityName: "agent"))
        let service = DashboardQueryService(store: store)
        let now = Date(timeIntervalSince1970: 3_601)
        func read(_ channel: UsageChannel) throws -> PreparedDashboardQuery {
            try store.inReadSnapshot {
                try service.prepare(
                    now: now, calendar: UsageCalendar.utc, usageCalendar: nil, firstSubscriptionDate: nil,
                    channel: channel, liveQuotas: [], antigravityPlanInference: nil,
                    metadata: .init(displayTitlesByThreadID: ["thread-cli": "Updated"])
                )
            }
        }
        XCTAssertNil(try read(.codex).historyAnalysis)
        let all = try read(.all)
        _ = try all.snapshot()
        try store.database.execute(sql: "UPDATE quota_snapshots SET resets_at_ms = 100000000, remaining = 0.4")
        for channel in [UsageChannel.codex, .antigravity] {
            let next = try read(channel)
            let provider = try XCTUnwrap(channel.providers.first)
            XCTAssertNotNil(next.historyAnalysis)
            XCTAssertTrue(next.historyAnalysis === all.historyAnalysis?.analysis(for: provider))
            let result = try next.snapshot()
            let expected = try DashboardQueryService(store: store).snapshot(
                now: now, calendar: UsageCalendar.utc, channel: channel,
                metadata: .init(displayTitlesByThreadID: ["thread-cli": "Updated"])
            )
            XCTAssertEqual(result.totalTokens, channel == .codex ? 100 : 200)
            XCTAssertEqual(result.workspaceUsage, expected.workspaceUsage)
            XCTAssertEqual(result.modelUsage, expected.modelUsage)
            XCTAssertEqual(result.activityRankings, expected.activityRankings)
            XCTAssertEqual(result.quotas, expected.quotas)
            XCTAssertEqual(result.weeklyQuota?.remaining, channel == .codex ? 0.4 : nil)
        }
        let pending = try read(.codex)
        try store.commit(providerBatch(.codex, id: "other", total: 40))
        XCTAssertEqual(try pending.snapshot().totalTokens, 100)
        let changed = try read(.codex)
        XCTAssertNil(changed.historyAnalysis)
        XCTAssertEqual(try changed.snapshot().totalTokens, 140)
        _ = try read(.all)
        XCTAssertEqual(try read(.codex).snapshot().totalTokens, 140)
        try store.resetImportedData(provider: .codex)
        XCTAssertEqual(try read(.codex).snapshot().totalTokens, 0)
        XCTAssertEqual(try read(.noneSelected).snapshot().totalTokens, 0)
    }

    func testPreparedCodexMatchesFreshSQLAndIgnoresLaterCommits() throws {
        let url = temporaryDatabaseURL()
        let store = try UsageStore(databaseURL: url)
        try store.commit(providerBatch(.codex, id: "cli", total: 100, activityName: "read"))
        try store.commit(providerBatch(.antigravity, id: "agy", total: 200, activityName: "spawn_agent"))
        try SQLiteDatabase(url: url).execute(sql: "UPDATE quota_snapshots SET resets_at_ms = 100000000")
        let now = Date(timeIntervalSince1970: 3_601)
        let service = DashboardQueryService(store: store)
        let metadata = UsageThreadMetadata(parentThreadIDsByChildThreadID: ["thread-cli": "thread-agy"])
        let prepared = try service.prepare(
            now: now, calendar: UsageCalendar.utc, usageCalendar: nil,
            firstSubscriptionDate: .init(timeIntervalSince1970: 1), channel: .all,
            liveQuotas: [.init(id: "5h", title: "5h", remaining: 0.9, resetText: "", provider: .antigravity)],
            antigravityPlanInference: nil, metadata: metadata
        )
        let expected = try service.snapshot(
            now: now, calendar: UsageCalendar.utc, firstSubscriptionDate: .init(timeIntervalSince1970: 1),
            channel: .codex, metadata: metadata
        )
        try store.commit(providerBatch(.codex, id: "new", total: 400))
        XCTAssertFalse(prepared.quotaQuery.isResolved)
        try store.database.execute(sql: "DELETE FROM quota_snapshots")
        let preparedCodex = try prepared.channelSnapshot(for: .codex)
        XCTAssertTrue(prepared.quotaQuery.isResolved)
        XCTAssertEqual(preparedCodex.channel, .codex)
        XCTAssertEqual(preparedCodex.totalTokens, 100)
        XCTAssertEqual(preparedCodex.workspaceUsage, expected.workspaceUsage)
        XCTAssertEqual(preparedCodex.modelUsage, expected.modelUsage)
        XCTAssertEqual(preparedCodex.activityRankings, expected.activityRankings)
        XCTAssertEqual(preparedCodex.periods.map(\.total), expected.periods.map(\.total))
        XCTAssertEqual(preparedCodex.dailyUsage.map(\.total), expected.dailyUsage.map(\.total))
        XCTAssertEqual(preparedCodex.subscriptionCycleUsage.map(\.total), expected.subscriptionCycleUsage.map(\.total))
        XCTAssertEqual(preparedCodex.quotas.map(\.provider), [.codex])
        XCTAssertEqual(preparedCodex.weeklyQuota?.remaining, expected.weeklyQuota?.remaining)
        XCTAssertEqual(try prepared.snapshot().totalTokens, 300)
    }

    func testChannelRankingsSurviveOnlyUnrelatedUsageAndSessionChanges() throws {
        let store = try makeStore()
        let service = DashboardQueryService(store: store)
        let now = Date(timeIntervalSince1970: 3_601)
        func prepare(_ metadata: UsageThreadMetadata = .init()) throws -> PreparedDashboardQuery {
            try store.inReadSnapshot {
                try service.prepare(
                    now: now, calendar: UsageCalendar.utc, usageCalendar: nil, firstSubscriptionDate: nil,
                    channel: .all, liveQuotas: [], antigravityPlanInference: nil, metadata: metadata
                )
            }
        }
        try store.commit(providerBatch(.antigravity, id: "agy", total: 200))
        try store.database.execute(sql: "UPDATE sessions SET active_turn_id = NULL")
        let first = try prepare()
        let original = try first.channelSnapshot(for: .antigravity, reuseRankings: true)
        XCTAssertFalse(original.workspaceUsage.allTime.entries.isEmpty)

        try store.commit(providerBatch(.codex, id: "new", total: 40))
        let next = try prepare(.init(displayTitlesByThreadID: ["thread-new": "Other"]))
        let reused = try next.channelSnapshot(for: .antigravity, reuseRankings: true)
        original.workspaceUsage.allTime.entries.withUnsafeBufferPointer { before in
            reused.workspaceUsage.allTime.entries.withUnsafeBufferPointer { after in
                XCTAssertEqual(before.baseAddress, after.baseAddress)
            }
        }
        let renamed = try prepare(.init(displayTitlesByThreadID: ["thread-agy": "Updated"]))
        let updated = try renamed.channelSnapshot(for: .antigravity, reuseRankings: true)
        XCTAssertEqual(updated.workspaceUsage.allTime.entries.first?.conversations.first?.displayTitle, "Updated")

        try store.commit(providerBatch(.antigravity, id: "second", total: 75))
        let changed = try prepare().channelSnapshot(for: .antigravity, reuseRankings: true)
        XCTAssertEqual(changed.totalTokens, 275)
        XCTAssertEqual(changed.modelUsage.allTime.totalTokens, 275)
        XCTAssertEqual(changed.workspaceUsage.allTime.totalTokens, 275)
        XCTAssertEqual(try first.channelSnapshot(for: .antigravity, reuseRankings: true).totalTokens, 200)
        try store.resetImportedData(provider: .antigravity)
        let empty = try prepare().channelSnapshot(for: .antigravity, reuseRankings: true)
        XCTAssertEqual(empty.modelUsage.allTime.totalTokens, 0)
        XCTAssertEqual(empty.workspaceUsage.allTime.totalTokens, 0)
    }

    func testPreparedAntigravityMatchesSQLWithoutCodexQuotaHistoryOrIssues() throws {
        let url = temporaryDatabaseURL()
        let store = try UsageStore(databaseURL: url)
        try store.commit(providerBatch(.codex, id: "cli", total: 100, activityName: "codex"))
        try store.commit(providerBatch(.codex, id: "desktop", total: 200, source: .desktop))
        try store.commit(providerBatch(.antigravity, id: "agy", total: 400, activityName: "agy"))
        let database = try SQLiteDatabase(url: url)
        try database.execute(sql: "UPDATE quota_snapshots SET resets_at_ms = 100000000 WHERE provider = 'codex'")
        try database.execute(sql: "UPDATE quota_snapshots SET observed_at_ms = 3000000, remaining = 0.5 WHERE fingerprint = 'quota-desktop'")
        let service = DashboardQueryService(store: store)
        let now = Date(timeIntervalSince1970: 3_601)
        let quotas = [
            QuotaSnapshot(id: "5h", title: "5h", remaining: 0.9, resetText: "", provider: .antigravity),
            QuotaSnapshot(id: "7d", title: "7d", remaining: 0.6, resetText: "", provider: .antigravity)
        ]
        let plan = AntigravityPlanInference(kind: .fiveHour, observedAt: now, expiresAt: now.addingTimeInterval(60))
        let metadata = UsageThreadMetadata(parentThreadIDsByChildThreadID: ["thread-agy": "thread-cli"])
        func prepare() throws -> PreparedDashboardQuery {
            try service.prepare(
                now: now, calendar: UsageCalendar.utc, usageCalendar: nil, firstSubscriptionDate: .init(timeIntervalSince1970: 1),
                channel: .all, liveQuotas: quotas, antigravityPlanInference: plan, metadata: metadata
            )
        }
        let query = try prepare()
        let aggregate = try query.snapshot()
        XCTAssertEqual(aggregate.todayQuotaConsumption.percentagePoints, 25)
        XCTAssertFalse(aggregate.quotaHistory.points.isEmpty)
        let expected = try service.snapshot(
            now: now, calendar: UsageCalendar.utc, firstSubscriptionDate: .init(timeIntervalSince1970: 1),
            channel: .antigravity, liveQuotas: quotas, antigravityPlanInference: plan, metadata: metadata
        )
        let actual = try query.channelSnapshot(for: .antigravity)
        XCTAssertEqual(actual.channel, .antigravity)
        XCTAssertEqual(actual.planName, expected.planName)
        XCTAssertEqual(actual.antigravityPlanInference, plan)
        XCTAssertEqual(actual.quotas.map(\.remaining), [0.9, 0.6])
        XCTAssertEqual(actual.quotas.map(\.provider), [.antigravity, .antigravity])
        XCTAssertTrue(actual.quotaHistory.points.isEmpty)
        XCTAssertEqual(actual.quotaHistory.start, expected.quotaHistory.start)
        XCTAssertNil(actual.rollingSevenDayQuotaConsumption.percentagePoints)
        XCTAssertTrue(actual.periods.allSatisfy { $0.quotaConsumption.percentagePoints == nil })
        XCTAssertTrue(actual.dailyUsage.allSatisfy { $0.quotaStatistics?.changes.isEmpty == true })
        XCTAssertTrue(actual.subscriptionCycleUsage.allSatisfy { $0.quotaConsumption.percentagePoints == nil })
        XCTAssertEqual(actual.dailyUsage.map(\.total), expected.dailyUsage.map(\.total))
        XCTAssertEqual(actual.workspaceUsage, expected.workspaceUsage)
        XCTAssertEqual(actual.activityRankings, expected.activityRankings)
        XCTAssertEqual(actual.modelUsage, expected.modelUsage)
        try database.execute(sql: "UPDATE quota_snapshots SET resets_at_ms = 3500000 WHERE provider = 'codex'")
        let expired = try prepare()
        XCTAssertEqual(try expired.snapshot().issues, [.expiredQuota(id: "7d")])
        XCTAssertTrue(try expired.channelSnapshot(for: .antigravity).issues.isEmpty)
    }

    func testBindingCandidatesRequireDiscoveredCodexFilesAndExcludeBoundWorkspaces() throws {
        let url = temporaryDatabaseURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = try UsageStore(databaseURL: url)
        try store.commit(providerBatch(.codex, id: "wanted", total: 10))
        try store.commit(providerBatch(.codex, id: "absent", total: 20))
        try store.commit(providerBatch(.antigravity, id: "other", total: 30))
        try store.database.execute(sql: """
            UPDATE usage_events SET workspace_id = 'project', workspace_is_inferred = 0, turn_id = 'turn'
            """)
        XCTAssertTrue(try store.unboundCodexWorkspaceUsage(fileIDs: []).isEmpty)
        var files = Set((0..<801).map { "empty-\($0)" })
        files.formUnion(["wanted", "other"])
        let candidates = try store.unboundCodexWorkspaceUsage(fileIDs: files)
        XCTAssertEqual(candidates.map(\.sourceFileID), ["wanted"])
        try store.upsertWorkspaceConfiguration(
            .init(id: "config", name: "Project", directories: [], updatedAtMilliseconds: 1),
            matchingWorkspaceIDs: ["project"], isCurrent: true
        )
        XCTAssertTrue(try store.unboundCodexWorkspaceUsage(fileIDs: files).isEmpty)
    }

    func testChannelFilteringKeepsUsageAndSharedQuotasInTheirCorrectScopes() throws {
        let url = temporaryDatabaseURL()
        let store = try UsageStore(databaseURL: url)
        try store.commit(providerBatch(.codex, id: "cli", total: 100, source: .cli, activityName: "codex-cli"))
        try store.commit(providerBatch(.codex, id: "desktop", total: 200, source: .desktop, activityName: "codex-desktop"))
        try store.commit(providerBatch(.antigravity, id: "ide", total: 300, source: .antigravityIDE, activityName: "agy-ide"))
        try store.commit(providerBatch(.antigravity, id: "orca", total: 400, source: .antigravityOrca, activityName: "agy-orca"))
        try store.commit(providerBatch(.antigravity, id: "agy-cli", total: 500, source: .antigravityCLI, activityName: "agy-cli"))
        let database = try SQLiteDatabase(url: url)
        try database.execute(sql: "UPDATE quota_snapshots SET resets_at_ms = 100000000 WHERE provider = 'codex'")
        try database.execute(sql: "UPDATE quota_snapshots SET observed_at_ms = 3000000, remaining = 0.5 WHERE fingerprint = 'quota-desktop'")

        let query = DashboardQueryService(store: store)
        let now = Date(timeIntervalSince1970: 3_601)
        func snapshot(_ channel: UsageChannel) throws -> DashboardSnapshot {
            try query.snapshot(now: now, calendar: UsageCalendar.utc, channel: channel)
        }
        let all = try snapshot(.all)
        let codex = try snapshot(.codex)
        let agy = try snapshot(.antigravity)
        let empty = try snapshot(.noneSelected)

        XCTAssertEqual(all.todayTokens, 1_500)
        XCTAssertEqual(all.quotas.map(\.provider), [.codex])
        XCTAssertEqual(codex.todayTokens, 300)
        XCTAssertEqual(agy.todayTokens, 1_200)
        XCTAssertEqual(empty.todayTokens, 0)
        XCTAssertEqual(agy.planName, all.planName)
        XCTAssertEqual(empty.planName, all.planName)
        XCTAssertTrue(empty.quotas.isEmpty)
        XCTAssertTrue(empty.activityRankings.today.tools.isEmpty)
        XCTAssertEqual(codex.workspaceUsage.allTime.totalTokens, 300)
        XCTAssertEqual(agy.workspaceUsage.allTime.totalTokens, 1_200)
        XCTAssertEqual(Set(codex.activityRankings.today.tools.map(\.name)), ["codex-cli", "codex-desktop"])
        XCTAssertEqual(Set(agy.activityRankings.today.tools.map(\.name)), ["agy-cli", "agy-ide", "agy-orca"])
        XCTAssertEqual(agy.dailyUsage.last?.total, 1_200)
        XCTAssertEqual(agy.modelUsage.allTime.totalTokens, 1_200)
        XCTAssertNil(codex.fiveHourQuota)
        XCTAssertNil(agy.weeklyQuota)
        XCTAssertNil(all.fiveHourQuota)
        XCTAssertNil(agy.fiveHourQuota)
        XCTAssertEqual(all.weeklyQuota?.remaining, codex.weeklyQuota?.remaining)
        XCTAssertEqual(codex.todayQuotaConsumption.percentagePoints, 25)
        XCTAssertEqual(all.todayQuotaConsumption.percentagePoints, 25)
        XCTAssertNil(agy.todayQuotaConsumption.percentagePoints)

        let isolatedChild = try query.snapshot(
            now: now, calendar: UsageCalendar.utc, channel: .antigravity,
            metadata: .init(
                parentThreadIDsByChildThreadID: ["thread-orca": "thread-cli"]
            )
        )
        let threadIDs = isolatedChild.workspaceUsage.allTime.entries.flatMap { $0.conversations.map(\.shortThreadID) }
        XCTAssertTrue(threadIDs.contains(ThreadDisplayIdentifier.make(from: "thread-orca")))
    }

    func testSingleChannelIgnoresOtherProvidersMalformedUsageAndKeepsCodexPlan() throws {
        let url = temporaryDatabaseURL()
        let store = try UsageStore(databaseURL: url)
        try store.commit(providerBatch(.codex, id: "codex", total: 100))
        try store.commit(providerBatch(.antigravity, id: "agy", total: 200))
        let database = try SQLiteDatabase(url: url)
        try database.execute(sql: "UPDATE usage_events SET total_tokens = 'invalid' WHERE provider = 'codex'")

        let query = DashboardQueryService(store: store)
        let now = Date(timeIntervalSince1970: 3_601)
        let agy = try query.snapshot(now: now, calendar: UsageCalendar.utc, channel: .antigravity)
        XCTAssertEqual(agy.todayTokens, 200)
        XCTAssertEqual(agy.planName, "Plus")
        XCTAssertThrowsError(try query.snapshot(now: now, calendar: UsageCalendar.utc, channel: .all))
    }

    func testChannelSessionAndLifecycleQueriesRespectProviderAndTimeBoundaries() throws {
        let store = try UsageStore(databaseURL: temporaryDatabaseURL())
        try store.commit(providerBatch(.codex, id: "codex", total: 100))
        try store.commit(providerBatch(.antigravity, id: "agy", total: 200))

        XCTAssertEqual(try store.sessions(channel: .antigravity).map(\.threadID), ["thread-agy"])
        XCTAssertTrue(try store.sessions(channel: .noneSelected).isEmpty)
        XCTAssertTrue(try store.turnLifecycleEvents(toMilliseconds: 2_000, channel: .antigravity).isEmpty)
        XCTAssertEqual(
            try store.turnLifecycleEvents(toMilliseconds: 2_001, channel: .antigravity).map(\.threadID),
            ["thread-agy"]
        )
        XCTAssertEqual(try store.turnLifecycleEvents(channel: .codex).map(\.threadID), ["thread-codex"])
    }

    func testSingleChannelUsesLatestExplicitCodexPlanWithTimestampTies() throws {
        let url = temporaryDatabaseURL()
        let store = try UsageStore(databaseURL: url)
        try store.commit(providerBatch(.codex, id: "a", total: 100))
        try store.commit(providerBatch(.codex, id: "z", total: 100))
        try store.commit(providerBatch(.antigravity, id: "agy", total: 200))
        let database = try SQLiteDatabase(url: url)
        try database.execute(sql: """
            UPDATE usage_events SET plan = 'free', plan_raw = 'prolite', plan_is_inferred = 1
            WHERE fingerprint = 'usage-z'
            """)

        let query = DashboardQueryService(store: store)
        let now = Date(timeIntervalSince1970: 3_601)
        XCTAssertEqual(try query.snapshot(now: now, calendar: .current, channel: .all).planName, "Pro 100")
        XCTAssertEqual(try query.snapshot(now: now, calendar: .current, channel: .antigravity).planName, "Pro 100")
        try database.execute(sql: "UPDATE usage_events SET plan_raw = 'unknown' WHERE fingerprint = 'usage-z'")
        XCTAssertEqual(try query.snapshot(now: now, calendar: .current, channel: .antigravity).planName, "Plus")
    }

    func testVersionNineteenUpgradePreservesUsageAndTracksFirstEditWithoutBackfill() throws {
        let url = temporaryDatabaseURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let original = try UsageStore(databaseURL: url)
        try original.commit(providerBatch(.codex, id: "first", total: 100))
        try downgradeToVersionNineteen(original.database)
        let migrated = try UsageStore(databaseURL: url)
        XCTAssertEqual(try migrated.schemaVersions().last, 21)
        XCTAssertEqual(try migrated.totalUsage(), 100)
        XCTAssertNotNil(try migrated.fileCheckpoint(fileID: "first"))
        XCTAssertTrue(try migrated.database.query(sql: "SELECT * FROM usage_day_revisions").isEmpty)
        try migrated.database.execute(sql: "DELETE FROM usage_events")
        XCTAssertEqual(try migrated.database.query(sql: "SELECT * FROM usage_day_revisions").count, 1)
        try migrated.database.execute(sql: "DROP TRIGGER usage_day_update")
        XCTAssertThrowsError(try UsageStore(databaseURL: url))
    }

    func testVersionNineteenUpgradeDoesNotReplayOldResetsForSparseMigrationHistory() throws {
        let url = temporaryDatabaseURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = try UsageStore(databaseURL: url)
        try store.commit(providerBatch(.codex, id: "first", total: 100))
        try downgradeToVersionNineteen(store.database)
        try store.database.execute(sql: "DELETE FROM schema_migrations WHERE version = 4")
        let migrated = try UsageStore(databaseURL: url)
        XCTAssertEqual(try migrated.totalUsage(), 100)
        XCTAssertNotNil(try migrated.fileCheckpoint(fileID: "first"))
        XCTAssertEqual(try migrated.schemaVersions().last, 21)
    }

    func testVersionEighteenMigrationPreservesEventsAndCheckpoints() throws {
        let url = temporaryDatabaseURL()
        let store = try UsageStore(databaseURL: url)
        try store.commit(providerBatch(.codex, id: "codex", total: 100))
        try store.commit(providerBatch(.antigravity, id: "agy", total: 200))
        let database = try SQLiteDatabase(url: url)
        try downgradeToVersionNineteen(database)
        for column in ["source_modified_at_ms", "validation_line_offset", "validation_fingerprint"] {
            try database.execute(sql: "ALTER TABLE source_files DROP COLUMN \(column)")
        }
        try database.execute(sql: "DELETE FROM schema_migrations WHERE version = 19")

        let migrated = try UsageStore(databaseURL: url)
        XCTAssertEqual(try migrated.schemaVersions().last, 21)
        XCTAssertEqual(try migrated.totalUsage(), 300)
        XCTAssertEqual(try migrated.hourlyUsage().map(\.totalTokens).sorted(), [100, 200])
        XCTAssertNotNil(try migrated.fileCheckpoint(fileID: "codex"))
        XCTAssertNotNil(try migrated.fileCheckpoint(fileID: "agy"))
        XCTAssertNil(try migrated.fileCheckpoint(fileID: "agy")?.validationFingerprint)
    }

    func testVersionSeventeenMigrationPreservesImportedDataAndConfigurations() throws {
        let url = temporaryDatabaseURL()
        let store = try UsageStore(databaseURL: url)
        let workspace = WorkspaceIdentity(id: "workspace", name: "Project", rootCount: 1)
        let configuration = StoredWorkspaceConfiguration(
            id: "project", name: "Project", directories: [], updatedAtMilliseconds: 1_000
        )
        try store.commit(ImportBatch(
            file: .fixture(committedOffset: 80),
            usageEvents: [.fixture(fingerprint: "usage", total: 120, workspace: workspace)],
            quotaEvents: [.fixture()], stateEvents: [.fixture()],
            activityEvents: [.fixture(fingerprint: "tool", observedAtMilliseconds: 2_000, kind: .tool, name: "read")],
            sessions: [.fixture(activity: .running, archive: .active, childEdgeStatus: nil)],
            threadCheckpoints: [.fixture()]
        ))
        try store.upsertWorkspaceConfiguration(configuration, matchingWorkspaceIDs: [workspace.id], isCurrent: true)
        let database = try SQLiteDatabase(url: url)
        try downgradeToVersionSeventeen(database)

        let migrated = try UsageStore(databaseURL: url)

        XCTAssertEqual(try migrated.schemaVersions().last, 21)
        for table in ["source_files", "thread_checkpoints", "usage_events", "activity_events",
                      "session_state_events", "sessions", "quota_snapshots", "hourly_usage"] {
            XCTAssertTrue(try migrated.schemaColumns(table: table).contains("provider"), table)
        }
        XCTAssertEqual(try migrated.totalUsage(), 120)
        XCTAssertEqual(try migrated.hourlyUsage().map(\.totalTokens), [120])
        XCTAssertEqual(try migrated.quotaEventCount(), 1)
        XCTAssertEqual(try migrated.sessionStateEventCount(), 1)
        XCTAssertEqual(try migrated.activityEventCount(), 1)
        XCTAssertEqual(try migrated.fileCheckpoint(fileID: "file-1")?.committedOffset, 80)
        XCTAssertEqual(try migrated.threadCheckpoint(threadID: "thread-1")?.counterSegment, 1)
        XCTAssertEqual(try migrated.workspaceConfigurations()["project"], configuration)
        XCTAssertEqual(try migrated.workspaceConfigurationBindings(), [workspace.id: configuration.id])
        XCTAssertThrowsError(try migrated.invalidateSourceFile(provider: .codex, fileID: "file-1"))
        XCTAssertEqual(try migrated.totalUsage(), 120)
        XCTAssertEqual(try migrated.quotaEventCount(), 1)
    }

    func testCodexQuotaAnalysisExcludesOtherProvidersButDailyTotalIncludesThem() throws {
        let url = temporaryDatabaseURL()
        let store = try UsageStore(databaseURL: url)
        try store.commit(ImportBatch(
            file: .fixture(committedOffset: 80),
            usageEvents: [
                .fixture(fingerprint: "codex", observedAtMilliseconds: 2_000, total: 200),
                .fixture(fingerprint: "agy", observedAtMilliseconds: 2_000, total: 800)
            ],
            quotaEvents: [
                .fixture(fingerprint: "start", kind: .weekly, observedAtMilliseconds: 1_000, remaining: 0.8),
                .fixture(fingerprint: "end", kind: .weekly, observedAtMilliseconds: 2_000, remaining: 0.78)
            ],
            stateEvents: [], sessions: [], threadCheckpoints: []
        ))
        let database = try SQLiteDatabase(url: url)
        try database.execute(sql: "UPDATE usage_events SET provider = 'antigravity' WHERE fingerprint = 'agy'")

        let snapshot = try DashboardQueryService(store: store).snapshot(
            now: Date(timeIntervalSince1970: 2), calendar: UsageCalendar.utc
        )
        let day = try XCTUnwrap(snapshot.dailyUsage.first { $0.id == "1970-01-01" })
        XCTAssertEqual(day.total, 1_000)
        XCTAssertEqual(try XCTUnwrap(day.quotaStatistics?.tokensPerPercent), 100, accuracy: 0.00001)
        XCTAssertEqual(snapshot.quotaHistory.points.map(\.tokens), [0, 200])
        XCTAssertNil(snapshot.fiveHourQuota)
        XCTAssertEqual(snapshot.providerUsage.first { $0.provider == .codex }?.allTimeTokens, 200)
        XCTAssertEqual(snapshot.providerUsage.first { $0.provider == .antigravity }?.allTimeTokens, 800)
    }

    func testCodexOnlyQueryDoesNotInventAnAntigravityQuota() throws {
        let store = try makeStore()
        try store.commit(providerBatch(.codex, id: "codex", total: 100))
        let snapshot = try DashboardQueryService(store: store).snapshot(
            now: Date(timeIntervalSince1970: 2), calendar: UsageCalendar.utc
        )
        XCTAssertNil(snapshot.fiveHourQuota)
        XCTAssertFalse(snapshot.providerUsage.contains { $0.provider == .antigravity })
    }

    func testProviderResetKeepsOtherProviderEventsAndHourlyTotals() throws {
        let store = try makeStore()
        try store.commit(providerBatch(.codex, id: "codex", total: 100))
        try store.commit(providerBatch(.antigravity, id: "agy", total: 200))

        XCTAssertEqual(try store.hourlyUsage().map(\.totalTokens).sorted(), [100, 200])
        try store.resetImportedData()

        XCTAssertEqual(try store.totalUsage(), 200)
        XCTAssertEqual(try store.hourlyUsage().map(\.totalTokens), [200])
        XCTAssertEqual(try store.usageEvents().map(\.provider), [.antigravity])
        XCTAssertNil(try store.fileCheckpoint(fileID: "codex"))
        XCTAssertNotNil(try store.fileCheckpoint(fileID: "agy"))
        XCTAssertNil(try store.threadCheckpoint(threadID: "thread-codex"))
        XCTAssertNotNil(try store.threadCheckpoint(threadID: "thread-agy"))
        XCTAssertEqual(try store.quotaEventCount(), 1)
        XCTAssertEqual(try store.sessionStateEventCount(), 1)
        XCTAssertEqual(try store.activityEventCount(), 1)
        XCTAssertEqual(try store.sessions().map(\.threadID), ["thread-agy"])
        XCTAssertEqual(try store.quotaHistory(provider: .antigravity).count, 1)
        try store.resetImportedData(provider: .antigravity)
        XCTAssertEqual(try store.totalUsage(), 0)
    }

    func testInvalidatingOneFileRebuildsOnlyAffectedHourlyTotals() throws {
        let store = try makeStore()
        try store.commit(providerBatch(.codex, id: "codex", total: 100))
        try store.commit(providerBatch(.antigravity, id: "agy-a", total: 200))
        try store.commit(providerBatch(.antigravity, id: "agy-b", total: 300))

        try store.invalidateSourceFile(provider: .antigravity, fileID: "agy-a")

        XCTAssertEqual(try store.totalUsage(), 400)
        XCTAssertEqual(try store.hourlyUsage().map(\.totalTokens).sorted(), [100, 300])
        XCTAssertNil(try store.fileCheckpoint(fileID: "agy-a"))
        XCTAssertNotNil(try store.fileCheckpoint(fileID: "agy-b"))
        XCTAssertNil(try store.threadCheckpoint(threadID: "thread-agy-a"))
        XCTAssertNotNil(try store.threadCheckpoint(threadID: "thread-agy-b"))
        XCTAssertEqual(try store.quotaEventCount(), 2)
        XCTAssertEqual(try store.sessionStateEventCount(), 2)
        XCTAssertEqual(try store.activityEventCount(), 2)
        XCTAssertEqual(Set(try store.sessions().map(\.threadID)), ["thread-codex", "thread-agy-b"])
        try store.commit(providerBatch(.antigravity, id: "agy-a", total: 250))
        XCTAssertEqual(try store.totalUsage(), 650)
        XCTAssertEqual(try store.hourlyUsage().map(\.totalTokens).sorted(), [100, 550])
    }

    func testReplacingSourceFileRollsBackInvalidationIfNewBatchFails() throws {
        let store = try makeStore()
        let original = providerBatch(.antigravity, id: "agy", total: 200)
        try store.commit(original)
        let invalidEvent = StoredUsageEvent(
            fingerprint: "invalid", observedAtMilliseconds: 1_000, threadID: "thread-agy",
            sourceKind: .antigravityIDE, model: "test-model",
            plan: PlanResolution(kind: .antigravityLocalBudget, rawValue: nil, isInferred: true),
            usage: TokenUsageDelta(uncachedInput: -1, cachedInput: 0, visibleOutput: 0, reasoning: 0),
            sourceFileID: "agy", sourceOffset: 10
        )
        let replacement = ImportBatch(provider: .antigravity, file: original.file, usageEvents: [invalidEvent],
                                      quotaEvents: [], stateEvents: [], sessions: [], threadCheckpoints: [])
        XCTAssertThrowsError(try store.replaceSourceFile(with: replacement))
        XCTAssertEqual(try store.totalUsage(), 200)
        XCTAssertEqual(try store.usageEventCount(), 1)
        XCTAssertNotNil(try store.fileCheckpoint(fileID: "agy"))
    }

    func testCodexForkReconciliationDoesNotDeleteAnotherProvidersUsage() throws {
        let store = try makeStore()
        try store.commit(providerBatch(.codex, id: "codex", total: 100))
        try store.commit(providerBatch(.antigravity, id: "agy", total: 200))

        try store.removeCopiedUsageEvents(["usage-agy": "usage-codex"])

        XCTAssertEqual(try store.totalUsage(), 300)
        XCTAssertEqual(try store.hourlyUsage().map(\.totalTokens).sorted(), [100, 200])
    }

    func testProviderIdentityCollisionRollsBackBatch() throws {
        let store = try makeStore()
        try store.commit(providerBatch(.codex, id: "same-id", total: 100))

        XCTAssertThrowsError(try store.commit(providerBatch(.antigravity, id: "same-id", total: 200)))
        XCTAssertEqual(try store.totalUsage(), 100)
        XCTAssertEqual(try store.usageEvents().map(\.provider), [.codex])
        XCTAssertEqual(try store.fileCheckpoint(fileID: "same-id")?.committedOffset, 80)
    }

    func testAntigravityBatchRejectsUsageAttributedToAnotherFile() throws {
        let store = try makeStore()
        let batch = providerBatch(.antigravity, id: "agy", total: 200)
        let wrongFile = StoredUsageEvent(
            fingerprint: "wrong-file", observedAtMilliseconds: 1_000, threadID: "thread-agy",
            sourceKind: .antigravityOrca, model: "synthetic", plan: PlanResolver.resolve(rawValue: "plus"),
            usage: TokenUsageDelta(uncachedInput: 20, cachedInput: 0, visibleOutput: 0, reasoning: 0),
            sourceFileID: "different-file", sourceOffset: 1
        )

        XCTAssertThrowsError(try store.commit(ImportBatch(
            provider: .antigravity, file: batch.file, usageEvents: [wrongFile],
            quotaEvents: [], stateEvents: [], sessions: [], threadCheckpoints: []
        )))
        XCTAssertEqual(try store.totalUsage(), 0)
        XCTAssertNil(try store.fileCheckpoint(fileID: "agy"))
    }

    func testInvalidatingSharedThreadLeavesAllDataIntact() throws {
        let url = temporaryDatabaseURL()
        let store = try UsageStore(databaseURL: url)
        try store.commit(providerBatch(.antigravity, id: "a", total: 200))
        try store.commit(providerBatch(.antigravity, id: "b", total: 300))
        let database = try SQLiteDatabase(url: url)
        try database.execute(sql: "UPDATE source_files SET thread_id = 'thread-a' WHERE file_id = 'b'")

        XCTAssertThrowsError(try store.invalidateSourceFile(provider: .antigravity, fileID: "a"))
        XCTAssertEqual(try store.totalUsage(), 500)
        XCTAssertNotNil(try store.fileCheckpoint(fileID: "a"))
        XCTAssertEqual(try store.hourlyUsage().map(\.totalTokens), [500])
    }

    func testRejectsHourlyTableWhosePrimaryKeyCannotSeparateProviders() throws {
        let url = temporaryDatabaseURL()
        _ = try UsageStore(databaseURL: url)
        let database = try SQLiteDatabase(url: url)
        try database.execute(sql: "DROP TABLE hourly_usage")
        try database.execute(sql: """
            CREATE TABLE hourly_usage(
              hour_start_ms INTEGER NOT NULL, provider TEXT NOT NULL, model TEXT NOT NULL, plan TEXT NOT NULL,
              uncached_input_tokens INTEGER NOT NULL, cached_input_tokens INTEGER NOT NULL,
              visible_output_tokens INTEGER NOT NULL, reasoning_tokens INTEGER NOT NULL,
              total_tokens INTEGER NOT NULL, PRIMARY KEY(hour_start_ms, model, plan)
            )
            """)
        XCTAssertThrowsError(try UsageStore(databaseURL: url))
    }

    func testBatchIsIdempotentAndCheckpointAdvancesAtomically() throws {
        let store = try makeStore()
        let event = StoredUsageEvent.fixture(fingerprint: "usage-1", total: 100)
        let batch = ImportBatch(
            file: .fixture(committedOffset: 80),
            usageEvents: [event],
            quotaEvents: [],
            stateEvents: [],
            sessions: [],
            threadCheckpoints: []
        )

        try store.commit(batch)
        try store.commit(batch)

        XCTAssertEqual(try store.totalUsage(), 100)
        XCTAssertEqual(try store.usageEventCount(), 1)
        XCTAssertEqual(try store.hourlyUsage().map(\.totalTokens), [100])
        XCTAssertEqual(try store.fileCheckpoint(fileID: batch.file.fileID)?.committedOffset, 80)
    }

    func testExplicitWorkspaceEvidenceOverridesInferredDuplicateWithoutDoubleCounting() throws {
        let store = try makeStore()
        let project = ProjectIdentity(
            id: "hashed-project-id",
            name: "AgentVista",
            repositoryID: "hashed-repository-id"
        )
        let inferredWorkspace = try XCTUnwrap(WorkspaceIdentity.inferFromProject(project))
        let explicitWorkspace = WorkspaceIdentity(
            id: "hashed-explicit-workspace-id",
            name: "guide-performance + retail-sales",
            rootCount: 2
        )
        let fingerprint = "same-usage-from-copied-history"

        for workspace in [inferredWorkspace, explicitWorkspace, .unknown] {
            try store.commit(ImportBatch(
                file: .fixture(committedOffset: 80),
                usageEvents: [.fixture(
                    fingerprint: fingerprint,
                    total: 100,
                    project: project,
                    workspace: workspace
                )],
                quotaEvents: [], stateEvents: [], sessions: [], threadCheckpoints: []
            ))
        }

        XCTAssertEqual(try store.usageEventCount(), 1)
        XCTAssertEqual(try store.totalUsage(), 100)
        XCTAssertEqual(try store.hourlyUsage().map(\.totalTokens), [100])
        XCTAssertEqual(try store.usageEvents().first?.workspace, explicitWorkspace)
    }

    func testWorkspaceCatalogPersistsConfirmedNamesAcrossImportedDataReset() throws {
        let store = try makeStore()
        let archivedWorkspace = WorkspaceIdentity(
            id: "archived-open-api",
            name: "open-api",
            rootCount: 2
        )
        try store.upsertWorkspaceCatalog([archivedWorkspace, .unknown])
        try store.resetImportedData()

        XCTAssertEqual(try store.workspaceCatalog(), [archivedWorkspace.id: archivedWorkspace])

        let renamedWorkspace = WorkspaceIdentity(
            id: archivedWorkspace.id,
            name: "open-api-renamed",
            rootCount: 2
        )
        try store.upsertWorkspaceCatalog([renamedWorkspace])
        XCTAssertEqual(try store.workspaceCatalog(), [renamedWorkspace.id: renamedWorkspace])
    }

    func testWorkspaceAliasesPersistAcrossImportedDataResetAndCanBeUpdated() throws {
        let store = try makeStore()

        try store.setWorkspaceAlias(
            sourceWorkspaceID: "temporary-workspace",
            targetWorkspaceID: "confirmed-workspace"
        )
        try store.resetImportedData()

        XCTAssertEqual(
            try store.workspaceAliases(),
            ["temporary-workspace": "confirmed-workspace"]
        )

        try store.setWorkspaceAlias(
            sourceWorkspaceID: "temporary-workspace",
            targetWorkspaceID: "replacement-workspace"
        )
        XCTAssertEqual(
            try store.workspaceAliases(),
            ["temporary-workspace": "replacement-workspace"]
        )
        XCTAssertThrowsError(
            try store.setWorkspaceAlias(
                sourceWorkspaceID: "same-workspace",
                targetWorkspaceID: "same-workspace"
            )
        ) { error in
            XCTAssertEqual(error as? UsageStoreError, .invalidWorkspaceAlias)
        }
    }

    func testUsageEventsPersistOnlyHashedProjectAndWorkspaceIdentityWithDisplayNames() throws {
        let store = try makeStore()
        let project = ProjectIdentity(
            id: "hashed-project-id",
            name: "AgentVista",
            repositoryID: "hashed-repository-id"
        )
        let workspace = WorkspaceIdentity(
            id: "hashed-workspace-id",
            name: "guide-performance + retail-sales",
            rootCount: 2,
            isInferred: true
        )
        try store.commit(ImportBatch(
            file: .fixture(committedOffset: 80),
            usageEvents: [.fixture(
                fingerprint: "project-usage", total: 100,
                project: project, workspace: workspace
            )],
            quotaEvents: [], stateEvents: [], sessions: [], threadCheckpoints: []
        ))

        XCTAssertEqual(try store.usageEvents().first?.project, project)
        XCTAssertEqual(try store.usageEvents().first?.workspace, workspace)
        let columns = try store.schemaColumns(table: "usage_events")
        XCTAssertFalse(columns.contains("cwd"))
        XCTAssertFalse(columns.contains("project_path"))
    }

    func testStoresOrthogonalSessionFactsWithoutMessageColumns() throws {
        let store = try makeStore()
        try store.commit(.fixture(session: .fixture(
            activity: .completed,
            archive: .archived,
            childEdgeStatus: "open"
        )))

        let session = try XCTUnwrap(store.sessions().first)
        XCTAssertEqual(session.activity, .completed)
        XCTAssertEqual(session.archive, .archived)
        XCTAssertEqual(session.childEdgeStatus, "open")

        let columns = try store.schemaColumns(table: "sessions")
        XCTAssertFalse(columns.contains("title"))
        XCTAssertFalse(columns.contains("message"))
        XCTAssertFalse(columns.contains("prompt"))
        XCTAssertFalse(columns.contains("response"))
    }

    func testMigrationCreatesExactVersionTwentyOneLocalOnlyStorageSurface() throws {
        let url = temporaryDatabaseURL()
        _ = try UsageStore(databaseURL: url)
        let store = try UsageStore(databaseURL: url)

        XCTAssertEqual(
            try store.schemaVersions(),
            Array(1...21)
        )
        XCTAssertEqual(
            Set(try store.schemaColumns(table: "source_files")),
            Set([
                "file_id", "device_id", "inode", "path", "file_size", "committed_offset",
                "generation", "thread_id", "last_record_at_ms", "last_success_at_ms",
                "format_status", "last_error", "current_model", "current_turn_id", "plan", "plan_raw",
                "plan_is_inferred", "input_tokens", "cached_input_tokens", "output_tokens",
                "reasoning_tokens", "counter_segment", "last_token_at_ms",
                "activity_committed_offset", "project_id", "project_name", "repository_id",
                "workspace_id", "workspace_name", "workspace_root_count", "workspace_is_inferred", "provider",
                "source_modified_at_ms", "validation_line_offset", "validation_fingerprint"
            ])
        )
        XCTAssertEqual(
            Set(try store.schemaColumns(table: "thread_checkpoints")),
            Set([
                "thread_id", "current_model", "current_turn_id", "plan", "plan_raw", "plan_is_inferred",
                "input_tokens", "cached_input_tokens", "output_tokens", "reasoning_tokens",
                "counter_segment", "last_token_at_ms",
                "workspace_id", "workspace_name", "workspace_root_count", "workspace_is_inferred", "provider"
            ])
        )
        XCTAssertEqual(
            Set(try store.schemaColumns(table: "sessions")),
            Set([
                "thread_id", "source_kind", "created_at_ms", "updated_at_ms",
                "activity_state", "archive_state", "child_edge_status", "active_turn_id",
                "last_activity_at_ms", "last_event_key", "archive_observed_at_ms",
                "last_model", "last_plan", "source_file_id", "provider"
            ])
        )
        XCTAssertEqual(
            Set(try store.schemaColumns(table: "activity_events")),
            Set([
                "fingerprint", "observed_at_ms", "thread_id", "turn_id", "kind", "name",
                "source_kind", "source_file_id", "source_offset", "provider"
            ])
        )
        XCTAssertTrue(try store.schemaColumns(table: "usage_events").contains("project_id"))
        XCTAssertTrue(try store.schemaColumns(table: "usage_events").contains("project_name"))
        XCTAssertTrue(try store.schemaColumns(table: "usage_events").contains("repository_id"))
        XCTAssertTrue(try store.schemaColumns(table: "usage_events").contains("turn_id"))
        XCTAssertTrue(try store.schemaColumns(table: "usage_events").contains("workspace_id"))
        XCTAssertTrue(try store.schemaColumns(table: "usage_events").contains("workspace_name"))
        XCTAssertTrue(try store.schemaColumns(table: "usage_events").contains("workspace_root_count"))
        XCTAssertTrue(try store.schemaColumns(table: "usage_events").contains("workspace_is_inferred"))
        XCTAssertFalse(try store.schemaColumns(table: "usage_events").contains("cwd"))
        XCTAssertFalse(try store.schemaColumns(table: "usage_events").contains("project_path"))
        XCTAssertEqual(
            Set(try store.schemaTables()),
            Set([
                "schema_migrations", "source_files", "thread_checkpoints", "usage_events",
                "hourly_usage", "quota_snapshots", "session_state_events", "sessions",
                "source_status", "activity_events", "workspace_catalog", "workspace_aliases",
                "workspace_configurations", "workspace_configuration_bindings", "usage_day_revisions",
                "usage_source_revisions"
            ])
        )
        XCTAssertEqual(
            Set(try store.schemaColumns(table: "workspace_catalog")),
            Set(["workspace_id", "workspace_name", "root_count"])
        )
        XCTAssertEqual(
            Set(try store.schemaColumns(table: "workspace_aliases")),
            Set(["source_workspace_id", "target_workspace_id"])
        )
    }

    func testVersionSixteenMigrationPreservesUsageAndWorkspaceCatalog() throws {
        let url = temporaryDatabaseURL()
        let store = try UsageStore(databaseURL: url)
        let workspace = WorkspaceIdentity(id: "historical-workspace", name: "Project", rootCount: 2)
        try store.commit(ImportBatch(
            file: .fixture(committedOffset: 80),
            usageEvents: [.fixture(fingerprint: "before-directory-sync", total: 120, workspace: workspace)],
            quotaEvents: [], stateEvents: [], sessions: [], threadCheckpoints: []
        ))
        try store.upsertWorkspaceCatalog([workspace])
        try store.setWorkspaceAlias(sourceWorkspaceID: "old", targetWorkspaceID: workspace.id)
        let database = try SQLiteDatabase(url: url)
        try downgradeToVersionSeventeen(database)
        try database.execute(sql: "DROP TABLE workspace_configurations")
        try database.execute(sql: "DROP TABLE workspace_configuration_bindings")
        try database.execute(sql: "DELETE FROM schema_migrations WHERE version = 17")

        let migrated = try UsageStore(databaseURL: url)

        XCTAssertEqual(try migrated.schemaVersions().last, 21)
        XCTAssertEqual(try migrated.workspaceCatalog()[workspace.id], workspace)
        XCTAssertEqual(try migrated.totalUsage(), 120)
        XCTAssertEqual(try migrated.usageEventCount(), 1)
        XCTAssertEqual(try migrated.fileCheckpoint(fileID: "file-1")?.committedOffset, 80)
        XCTAssertEqual(try migrated.workspaceAliases(), ["old": workspace.id])
        XCTAssertTrue(try migrated.workspaceConfigurations().isEmpty)
        XCTAssertTrue(try migrated.workspaceConfigurationBindings().isEmpty)
    }

    func testWorkspaceConfigurationRejectsStaleBackupAndAmbiguousRootBindings() throws {
        let store = try UsageStore(databaseURL: temporaryDatabaseURL())
        let current = StoredWorkspaceConfiguration(
            id: "project-a", name: "Current",
            directories: [WorkspaceDirectory(id: "hashed-directory", name: "new-root")],
            updatedAtMilliseconds: 2000
        )
        try store.upsertWorkspaceConfiguration(current, matchingWorkspaceIDs: ["shared-roots"], isCurrent: true)
        try store.upsertWorkspaceConfiguration(
            StoredWorkspaceConfiguration(id: "project-a", name: "Stale", directories: [], updatedAtMilliseconds: 1000),
            matchingWorkspaceIDs: ["old-roots"], isCurrent: false
        )
        XCTAssertEqual(try store.workspaceConfigurations()["project-a"], current)
        try store.upsertWorkspaceConfiguration(
            StoredWorkspaceConfiguration(id: "project-b", name: "Current", directories: [], updatedAtMilliseconds: 3000),
            matchingWorkspaceIDs: ["shared-roots"], isCurrent: true
        )
        try store.resetImportedData()
        XCTAssertEqual(try store.workspaceConfigurations()["project-a"], current)
        XCTAssertEqual(try store.workspaceConfigurationBindings(), ["old-roots": "project-a"])
    }

    func testVersionFifteenToSixteenMigrationDropsOfficialQuotaCache() throws {
        let url = temporaryDatabaseURL()
        _ = try UsageStore(databaseURL: url)
        let database = try SQLiteDatabase(url: url)
        try downgradeToVersionSeventeen(database)
        try database.execute(sql: "DELETE FROM schema_migrations WHERE version IN (16, 17)")
        try database.execute(sql: """
            CREATE TABLE account_rate_limit_cache(
                window_minutes INTEGER PRIMARY KEY,
                used_percent REAL NOT NULL,
                resets_at_seconds INTEGER,
                plan_raw TEXT,
                observed_at_ms INTEGER NOT NULL
            )
            """)
        try database.execute(sql: """
            INSERT INTO account_rate_limit_cache(
                window_minutes, used_percent, resets_at_seconds, plan_raw, observed_at_ms
            ) VALUES (10080, 3, 2_000, 'pro', 1_000_000)
            """)

        let migratedStore = try UsageStore(databaseURL: url)

        XCTAssertEqual(try migratedStore.schemaVersions().last, 21)
        XCTAssertFalse(try migratedStore.schemaTables().contains("account_rate_limit_cache"))
    }

    func testPersistsQuotaSessionStateAndThreadCheckpointInOneBatch() throws {
        let store = try makeStore()
        let batch = ImportBatch(
            file: .fixture(committedOffset: 160),
            usageEvents: [.fixture(fingerprint: "usage-all", total: 40)],
            quotaEvents: [.fixture()],
            stateEvents: [.fixture()],
            sessions: [.fixture(activity: .running, archive: .active, childEdgeStatus: nil)],
            threadCheckpoints: [.fixture()]
        )

        try store.commit(batch)

        XCTAssertEqual(try store.quotaEventCount(), 1)
        XCTAssertEqual(try store.sessionStateEventCount(), 1)
        XCTAssertEqual(try store.turnLifecycleEvents().first?.turnID, "turn-1")
        XCTAssertEqual(try store.sessions().first?.activeTurnID, "turn-1")
        XCTAssertEqual(try store.threadCheckpoint(threadID: "thread-1")?.counters?.input, 100)
        XCTAssertEqual(try store.threadCheckpoint(threadID: "thread-1")?.currentTurnID, "turn-1")
        XCTAssertEqual(try store.threadCheckpoint(threadID: "thread-1")?.currentPlan?.kind, .plus)
        XCTAssertEqual(try store.threadCheckpoint(threadID: "thread-1")?.currentPlan?.rawValue, "plus")
        XCTAssertFalse(try XCTUnwrap(store.threadCheckpoint(threadID: "thread-1")?.currentPlan).isInferred)
        XCTAssertEqual(try store.fileCheckpoint(fileID: batch.file.fileID)?.threadID, "thread-1")
        XCTAssertEqual(try store.sessions().first?.state.archiveObservedAtMilliseconds, 2_000)
        XCTAssertEqual(try store.fileCheckpoint(fileID: batch.file.fileID)?.committedOffset, 160)
    }

    func testLatestQuotasUsesNewestTimeThenFingerprintTieBreakPerKind() throws {
        let store = try makeStore()
        let batch = ImportBatch(
            file: .fixture(committedOffset: 160),
            usageEvents: [],
            quotaEvents: [
                .fixture(fingerprint: "older", observedAtMilliseconds: 1_000, remaining: 0.9),
                .fixture(fingerprint: "tie-a", observedAtMilliseconds: 2_000, remaining: 0.7),
                .fixture(fingerprint: "tie-z", observedAtMilliseconds: 2_000, remaining: 0.6),
                .fixture(
                    fingerprint: "weekly",
                    kind: .weekly,
                    observedAtMilliseconds: 1_500,
                    remaining: 0.5
                )
            ],
            stateEvents: [],
            sessions: [],
            threadCheckpoints: []
        )

        try store.commit(batch)

        let quotas = try store.latestQuotas()
        XCTAssertEqual(quotas.map(\.fingerprint), ["tie-z", "weekly"])
        XCTAssertEqual(quotas.map(\.observation.kind), [.fiveHour, .weekly])
        XCTAssertEqual(quotas.map(\.observation.remaining), [0.6, 0.5])
    }

    func testUsageQueryUsesInclusiveStartExclusiveEndAndStableOrdering() throws {
        let store = try makeStore()
        try store.commit(ImportBatch(
            file: .fixture(committedOffset: 160),
            usageEvents: [
                .fixture(fingerprint: "before", observedAtMilliseconds: 999, total: 1),
                .fixture(fingerprint: "tie-z", observedAtMilliseconds: 1_000, total: 2),
                .fixture(fingerprint: "tie-a", observedAtMilliseconds: 1_000, total: 3),
                .fixture(fingerprint: "end", observedAtMilliseconds: 2_000, total: 4)
            ],
            quotaEvents: [], stateEvents: [], sessions: [], threadCheckpoints: []
        ))

        let rows = try store.usageEvents(fromMilliseconds: 1_000, toMilliseconds: 2_000)

        XCTAssertEqual(rows.map(\.fingerprint), ["tie-a", "tie-z"])
        XCTAssertEqual(rows.map(\.totalTokens), [3, 2])
    }

    func testSessionQueryUsesTheSessionsExactSourceFileCheckpoint() throws {
        let store = try makeStore()
        try store.commit(ImportBatch(
            file: .fixture(
                fileID: "session-file", committedOffset: 10,
                threadID: "precise-thread", lastRecordAtMilliseconds: 600_000
            ),
            usageEvents: [.fixture(
                fingerprint: "precise-usage", threadID: "precise-thread", total: 42
            )],
            quotaEvents: [], stateEvents: [],
            sessions: [.fixture(
                threadID: "precise-thread", sourceFileID: "session-file",
                activity: .running, archive: .active, childEdgeStatus: nil
            )],
            threadCheckpoints: []
        ))
        try store.commit(ImportBatch(
            file: .fixture(
                fileID: "unrelated-file", committedOffset: 10,
                threadID: "precise-thread", lastRecordAtMilliseconds: 999_000
            ),
            usageEvents: [], quotaEvents: [], stateEvents: [], sessions: [], threadCheckpoints: []
        ))

        let row = try XCTUnwrap(store.sessionQueryRows().first)

        XCTAssertEqual(row.sourceLastRecordAtMilliseconds, 600_000)
        XCTAssertEqual(row.totalTokens, 42)
    }

    func testSourceFactsUseOnlyStoredSafeHealthAndCheckpointData() throws {
        let store = try makeStore()
        let desktopSession = StoredSession(
            threadID: "desktop-thread",
            sourceKind: .desktop,
            createdAtMilliseconds: 1_000,
            updatedAtMilliseconds: 2_000,
            state: .empty(threadID: "desktop-thread"),
            lastModel: nil,
            lastPlan: nil,
            sourceFileID: "file-1"
        )
        try store.commit(ImportBatch(
            file: .fixture(committedOffset: 10),
            usageEvents: [.fixture(fingerprint: "cli-usage", total: 42)],
            quotaEvents: [], stateEvents: [], sessions: [desktopSession], threadCheckpoints: []
        ))
        try store.recordIndexHealth(.degraded("sensitive internal detail"), processedFileCount: 1)

        let facts = try store.sourceFacts()

        XCTAssertTrue(facts.hasCLIData)
        XCTAssertTrue(facts.hasDesktopData)
        XCTAssertEqual(facts.indexHealth, .degraded("index-degraded"))
        XCTAssertEqual(facts.lastSuccessfulRefreshMilliseconds, 3_000)
    }

    func testCurrentFileHealthClearsRemovedHistoricalErrorAfterSuccessfulDiscovery() throws {
        let store = try makeStore()
        try store.persistSourceStatus(
            indexHealth: .missing,
            discoveredFileIDs: ["removed-bad"],
            issues: [.init(kind: .read, fileID: "removed-bad", detail: "read-failed")],
            processedFileCount: 1
        )
        XCTAssertTrue(try store.sourceFacts().hasDegradedFiles)

        try store.persistSourceStatus(
            indexHealth: .missing,
            discoveredFileIDs: [],
            issues: [],
            processedFileCount: 0
        )
        let recovered = try store.sourceFacts()
        XCTAssertFalse(recovered.hasDegradedFiles)
        XCTAssertFalse(recovered.hasUnsupportedFiles)
    }

    func testCurrentUnsupportedFileHealthIsPersistedWithoutRawDetail() throws {
        let store = try makeStore()
        try store.commit(ImportBatch(
            file: .fixture(
                fileID: "current-unsupported", committedOffset: 0,
                formatStatus: "error", lastError: "missing-thread-context"
            ),
            usageEvents: [], quotaEvents: [], stateEvents: [], sessions: [], threadCheckpoints: []
        ))

        try store.persistSourceStatus(
            indexHealth: .available,
            discoveredFileIDs: ["current-unsupported"],
            issues: [],
            processedFileCount: 1
        )
        let facts = try store.sourceFacts()

        XCTAssertTrue(facts.hasUnsupportedFiles)
        XCTAssertFalse(facts.hasDegradedFiles)
    }

    func testCurrentReadFailureWithoutCheckpointSurvivesUnrelatedForegroundPass() throws {
        let store = try makeStore()
        try store.persistSourceStatus(
            indexHealth: .missing,
            discoveredFileIDs: ["old-unread", "newest"],
            issues: [.init(kind: .read, fileID: "old-unread", detail: "raw-sensitive")],
            processedFileCount: 1
        )

        try store.persistSourceStatus(
            indexHealth: .missing,
            discoveredFileIDs: ["old-unread", "newest"],
            issues: [],
            processedFileCount: 1
        )

        XCTAssertTrue(try store.sourceFacts().hasDegradedFiles)
    }

    func testSuccessfulCheckpointRetryClearsPersistedCurrentReadFailure() throws {
        let store = try makeStore()
        try store.persistSourceStatus(
            indexHealth: .missing,
            discoveredFileIDs: ["retry-file"],
            issues: [.init(kind: .read, fileID: "retry-file", detail: "read-failed")],
            processedFileCount: 0
        )
        try store.commit(ImportBatch(
            file: .fixture(fileID: "retry-file", committedOffset: 10),
            usageEvents: [], quotaEvents: [], stateEvents: [], sessions: [], threadCheckpoints: []
        ))

        try store.persistSourceStatus(
            indexHealth: .missing,
            discoveredFileIDs: ["retry-file"],
            issues: [],
            processedFileCount: 1,
            successfullyProcessedFileIDs: ["retry-file"]
        )

        XCTAssertFalse(try store.sourceFacts().hasDegradedFiles)
    }

    func testReadFailureWithOlderHealthyCheckpointSurvivesUnrelatedRefresh() throws {
        let store = try makeStore()
        try store.commit(ImportBatch(
            file: .fixture(fileID: "retry-file", committedOffset: 10),
            usageEvents: [], quotaEvents: [], stateEvents: [], sessions: [], threadCheckpoints: []
        ))
        try store.persistSourceStatus(
            indexHealth: .missing,
            discoveredFileIDs: ["retry-file", "unrelated-file"],
            issues: [.init(kind: .read, fileID: "retry-file", detail: "read-failed")],
            processedFileCount: 0
        )

        try store.persistSourceStatus(
            indexHealth: .missing,
            discoveredFileIDs: ["retry-file", "unrelated-file"],
            issues: [],
            processedFileCount: 1
        )

        XCTAssertTrue(try store.sourceFacts().hasDegradedFiles,
                      "An earlier successful checkpoint must not clear a later failed read")
    }

    func testFileFailurePersistsOnlySafeDiagnosticCategory() throws {
        let url = temporaryDatabaseURL()
        let store = try UsageStore(databaseURL: url)
        try store.persistSourceStatus(
            indexHealth: .missing,
            discoveredFileIDs: ["file-1"],
            issues: [.init(kind: .store, fileID: "file-1", detail: "SENSITIVE-SENTINEL")],
            processedFileCount: 0
        )
        let database = try SQLiteDatabase(url: url)
        let rows = try database.query(sql: """
            SELECT detail FROM source_status WHERE provider = 'codex' AND source_kind = 'file:file-1'
            """)
        XCTAssertEqual(rows.first?["detail"]?.string, "file-store-failed")
    }

    func testEmptyCurrentInventoryPreservesHistoricalLastSuccessfulRefresh() throws {
        let store = try makeStore()
        try store.commit(ImportBatch(
            file: .fixture(fileID: "historical-success", committedOffset: 10),
            usageEvents: [], quotaEvents: [], stateEvents: [], sessions: [], threadCheckpoints: []
        ))

        try store.persistSourceStatus(
            indexHealth: .missing,
            discoveredFileIDs: [],
            issues: [],
            processedFileCount: 0
        )

        XCTAssertEqual(try store.sourceFacts().lastSuccessfulRefreshMilliseconds, 3_000)
    }

    func testExistingVersionOneIsRebuiltIntoCurrentStorage() throws {
        let url = temporaryDatabaseURL()
        let database = try SQLiteDatabase(url: url)
        try database.execute(sql: "CREATE TABLE schema_migrations(version INTEGER PRIMARY KEY)")
        try database.execute(sql: "INSERT INTO schema_migrations(version) VALUES (1)")
        try database.execute(sql: """
            CREATE TABLE source_files(
              file_id TEXT PRIMARY KEY, device_id INTEGER NOT NULL, inode INTEGER NOT NULL,
              path TEXT NOT NULL, file_size INTEGER NOT NULL, committed_offset INTEGER NOT NULL,
              generation INTEGER NOT NULL, last_record_at_ms INTEGER, last_success_at_ms INTEGER,
              format_status TEXT NOT NULL, last_error TEXT
            )
            """)
        try database.execute(sql: """
            INSERT INTO source_files(
              file_id, device_id, inode, path, file_size, committed_offset, generation,
              format_status
            ) VALUES ('legacy', 1, 1, '/legacy.jsonl', 10, 10, 0, 'supported')
            """)

        let store = try UsageStore(databaseURL: url)

        XCTAssertEqual(try store.schemaVersions(), Array(1...21))
        XCTAssertNil(try store.fileCheckpoint(fileID: "legacy"))
        XCTAssertTrue(try store.schemaColumns(table: "source_files").contains("input_tokens"))
        XCTAssertTrue(try store.schemaColumns(table: "source_files").contains("activity_committed_offset"))
    }

    func testVersionTwoToEightMigrationClearsDerivedDataForSemanticRebuild() throws {
        let url = temporaryDatabaseURL()
        do {
            let store = try UsageStore(databaseURL: url)
            try store.commit(ImportBatch(
                file: .fixture(committedOffset: 10, activityCommittedOffset: 10),
                usageEvents: [.fixture(fingerprint: "preserved-v2-usage", total: 321)],
                quotaEvents: [], stateEvents: [], sessions: [], threadCheckpoints: []
            ))
        }
        let database = try SQLiteDatabase(url: url)
        try downgradeToVersionSeventeen(database)
        try removeVersionElevenColumns(database)
        try database.execute(sql: "DROP INDEX usage_events_project_time_idx")
        try database.execute(sql: "ALTER TABLE usage_events DROP COLUMN repository_id")
        try database.execute(sql: "ALTER TABLE usage_events DROP COLUMN project_id")
        try database.execute(sql: "ALTER TABLE usage_events DROP COLUMN project_name")
        try database.execute(sql: "ALTER TABLE source_files DROP COLUMN repository_id")
        try database.execute(sql: "ALTER TABLE source_files DROP COLUMN project_id")
        try database.execute(sql: "ALTER TABLE source_files DROP COLUMN project_name")
        try database.execute(sql: "DROP TABLE activity_events")
        try database.execute(sql: "ALTER TABLE source_files DROP COLUMN activity_committed_offset")
        try removeVersionTenColumns(database)
        try database.execute(sql: "DELETE FROM schema_migrations WHERE version IN (3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17)")

        let migrated = try UsageStore(databaseURL: url)

        XCTAssertEqual(try migrated.schemaVersions(), Array(1...21))
        XCTAssertEqual(try migrated.totalUsage(), 0)
        XCTAssertEqual(try migrated.usageEventCount(), 0)
        XCTAssertNil(try migrated.fileCheckpoint(fileID: "file-1"))
    }

    func testVersionThreeToEightMigrationClearsDerivedSnapshots() throws {
        let url = temporaryDatabaseURL()
        do {
            let store = try UsageStore(databaseURL: url)
            try store.commit(ImportBatch(
                file: .fixture(committedOffset: 10, activityCommittedOffset: 10),
                usageEvents: [.fixture(fingerprint: "v3-usage", total: 321)],
                quotaEvents: [.fixture(fingerprint: "v3-mixed-quota")],
                stateEvents: [], sessions: [], threadCheckpoints: []
            ))
        }
        let database = try SQLiteDatabase(url: url)
        try downgradeToVersionSeventeen(database)
        try removeVersionElevenColumns(database)
        try database.execute(sql: "DROP INDEX usage_events_project_time_idx")
        try database.execute(sql: "ALTER TABLE usage_events DROP COLUMN repository_id")
        try database.execute(sql: "ALTER TABLE usage_events DROP COLUMN project_id")
        try database.execute(sql: "ALTER TABLE usage_events DROP COLUMN project_name")
        try database.execute(sql: "ALTER TABLE source_files DROP COLUMN repository_id")
        try database.execute(sql: "ALTER TABLE source_files DROP COLUMN project_id")
        try database.execute(sql: "ALTER TABLE source_files DROP COLUMN project_name")
        try removeVersionTenColumns(database)
        try database.execute(sql: "DELETE FROM schema_migrations WHERE version IN (4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17)")

        let migrated = try UsageStore(databaseURL: url)

        XCTAssertEqual(try migrated.schemaVersions(), Array(1...21))
        XCTAssertEqual(try migrated.totalUsage(), 0)
        XCTAssertEqual(try migrated.usageEventCount(), 0)
        XCTAssertEqual(try migrated.quotaEventCount(), 0)
        XCTAssertNil(try migrated.fileCheckpoint(fileID: "file-1"))
    }

    func testVersionFiveToEightMigrationClearsTimestampBasedFingerprints() throws {
        let url = temporaryDatabaseURL()
        do {
            let store = try UsageStore(databaseURL: url)
            try store.commit(ImportBatch(
                file: .fixture(committedOffset: 10, activityCommittedOffset: 10),
                usageEvents: [.fixture(fingerprint: "legacy-timestamp-fingerprint", total: 321)],
                quotaEvents: [], stateEvents: [], sessions: [], threadCheckpoints: []
            ))
        }
        let database = try SQLiteDatabase(url: url)
        try downgradeToVersionSeventeen(database)
        try removeVersionElevenColumns(database)
        try database.execute(sql: "ALTER TABLE usage_events DROP COLUMN repository_id")
        try database.execute(sql: "ALTER TABLE source_files DROP COLUMN repository_id")
        try removeVersionTenColumns(database)
        try database.execute(sql: "DELETE FROM schema_migrations WHERE version IN (6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17)")

        let migrated = try UsageStore(databaseURL: url)

        XCTAssertEqual(try migrated.schemaVersions(), Array(1...21))
        XCTAssertEqual(try migrated.totalUsage(), 0)
        XCTAssertEqual(try migrated.usageEventCount(), 0)
        XCTAssertNil(try migrated.fileCheckpoint(fileID: "file-1"))
    }

    func testVersionSevenToEightMigrationRebuildsEmbeddedRepositoryIdentity() throws {
        let url = temporaryDatabaseURL()
        do {
            let store = try UsageStore(databaseURL: url)
            try store.commit(ImportBatch(
                file: .fixture(committedOffset: 10, activityCommittedOffset: 10),
                usageEvents: [.fixture(fingerprint: "missing-embedded-repository", total: 321)],
                quotaEvents: [], stateEvents: [], sessions: [], threadCheckpoints: []
            ))
        }
        let database = try SQLiteDatabase(url: url)
        try downgradeToVersionSeventeen(database)
        try removeVersionElevenColumns(database)
        try removeVersionTenColumns(database)
        try database.execute(sql: "DELETE FROM schema_migrations WHERE version IN (8, 9, 10, 11, 12, 13, 14, 15, 16, 17)")

        let migrated = try UsageStore(databaseURL: url)

        XCTAssertEqual(try migrated.schemaVersions(), Array(1...21))
        XCTAssertEqual(try migrated.totalUsage(), 0)
        XCTAssertNil(try migrated.fileCheckpoint(fileID: "file-1"))
    }

    func testVersionNineToTenMigrationAddsTurnAttributionAndRebuildsDerivedData() throws {
        let url = temporaryDatabaseURL()
        do {
            let store = try UsageStore(databaseURL: url)
            try store.commit(ImportBatch(
                file: .fixture(committedOffset: 10),
                usageEvents: [.fixture(fingerprint: "pre-turn-attribution", total: 321)],
                quotaEvents: [],
                stateEvents: [],
                sessions: [],
                threadCheckpoints: []
            ))
        }
        let database = try SQLiteDatabase(url: url)
        try downgradeToVersionSeventeen(database)
        try removeVersionElevenColumns(database)
        try removeVersionTenColumns(database)
        try database.execute(sql: "DELETE FROM schema_migrations WHERE version IN (10, 11, 12, 13, 14, 15, 16, 17)")

        let migrated = try UsageStore(databaseURL: url)

        XCTAssertEqual(try migrated.schemaVersions(), Array(1...21))
        XCTAssertEqual(try migrated.totalUsage(), 0)
        XCTAssertNil(try migrated.fileCheckpoint(fileID: "file-1"))
        XCTAssertTrue(try migrated.schemaColumns(table: "usage_events").contains("turn_id"))
    }

    func testVersionTenToElevenMigrationAddsWorkspaceAttributionAndRebuildsDerivedData() throws {
        let url = temporaryDatabaseURL()
        do {
            let store = try UsageStore(databaseURL: url)
            try store.commit(ImportBatch(
                file: .fixture(committedOffset: 10),
                usageEvents: [.fixture(
                    fingerprint: "pre-workspace-attribution",
                    total: 321,
                    workspace: WorkspaceIdentity(
                        id: "workspace-1", name: "retail-sales", rootCount: 1
                    )
                )],
                quotaEvents: [], stateEvents: [], sessions: [], threadCheckpoints: []
            ))
        }
        let database = try SQLiteDatabase(url: url)
        try downgradeToVersionSeventeen(database)
        try removeVersionElevenColumns(database)
        try database.execute(sql: "DELETE FROM schema_migrations WHERE version IN (11, 12, 13, 14, 15, 16, 17)")

        let migrated = try UsageStore(databaseURL: url)

        XCTAssertEqual(try migrated.schemaVersions(), Array(1...21))
        XCTAssertEqual(try migrated.totalUsage(), 0)
        XCTAssertNil(try migrated.fileCheckpoint(fileID: "file-1"))
        XCTAssertTrue(try migrated.schemaColumns(table: "usage_events").contains("workspace_id"))
        XCTAssertTrue(try migrated.schemaColumns(table: "thread_checkpoints").contains("workspace_id"))
        XCTAssertTrue(try migrated.schemaColumns(table: "source_files").contains("workspace_id"))
    }

    func testVersionElevenToTwelveMigrationAddsWorkspaceInferenceAndRebuildsDerivedData() throws {
        let url = temporaryDatabaseURL()
        do {
            let store = try UsageStore(databaseURL: url)
            try store.commit(ImportBatch(
                file: .fixture(committedOffset: 10),
                usageEvents: [.fixture(
                    fingerprint: "pre-workspace-inference",
                    total: 321,
                    workspace: WorkspaceIdentity(
                        id: "inferred-workspace",
                        name: "expectant-father",
                        rootCount: 1,
                        isInferred: true
                    )
                )],
                quotaEvents: [], stateEvents: [], sessions: [], threadCheckpoints: []
            ))
        }
        let database = try SQLiteDatabase(url: url)
        try downgradeToVersionSeventeen(database)
        try removeVersionTwelveColumns(database)
        try database.execute(sql: "DELETE FROM schema_migrations WHERE version IN (12, 13, 14, 15, 16, 17)")

        let migrated = try UsageStore(databaseURL: url)

        XCTAssertEqual(
            try migrated.schemaVersions(),
            Array(1...21)
        )
        XCTAssertEqual(try migrated.totalUsage(), 0)
        XCTAssertNil(try migrated.fileCheckpoint(fileID: "file-1"))
        XCTAssertTrue(
            try migrated.schemaColumns(table: "usage_events").contains("workspace_is_inferred")
        )
    }

    func testVersionTwelveToFourteenMigrationAddsWorkspaceCatalogAndRebuildsIdentity() throws {
        let url = temporaryDatabaseURL()
        do {
            let store = try UsageStore(databaseURL: url)
            try store.commit(ImportBatch(
                file: .fixture(committedOffset: 10),
                usageEvents: [.fixture(
                    fingerprint: "pre-workspace-catalog",
                    total: 321,
                    workspace: WorkspaceIdentity(
                        id: "path-workspace",
                        name: "AgentVista",
                        rootCount: 1
                    )
                )],
                quotaEvents: [], stateEvents: [], sessions: [], threadCheckpoints: []
            ))
        }
        let database = try SQLiteDatabase(url: url)
        try downgradeToVersionSeventeen(database)
        try database.execute(sql: "DROP TABLE workspace_catalog")
        try database.execute(sql: "DELETE FROM schema_migrations WHERE version IN (13, 14, 15, 16, 17)")

        let migrated = try UsageStore(databaseURL: url)

        XCTAssertEqual(
            try migrated.schemaVersions(),
            Array(1...21)
        )
        XCTAssertEqual(try migrated.totalUsage(), 0)
        XCTAssertNil(try migrated.fileCheckpoint(fileID: "file-1"))
        XCTAssertEqual(
            Set(try migrated.schemaColumns(table: "workspace_catalog")),
            Set(["workspace_id", "workspace_name", "root_count"])
        )
    }

    func testVersionThirteenToFourteenMigrationRebuildsCanonicalWorkspaceIdentity() throws {
        let url = temporaryDatabaseURL()
        do {
            let store = try UsageStore(databaseURL: url)
            let catalogWorkspace = WorkspaceIdentity(
                id: "canonical-workspace",
                name: "AgentVista",
                rootCount: 1
            )
            try store.upsertWorkspaceCatalog([catalogWorkspace])
            try store.commit(ImportBatch(
                file: .fixture(committedOffset: 10),
                usageEvents: [.fixture(
                    fingerprint: "pre-canonical-workspace",
                    total: 321,
                    workspace: WorkspaceIdentity(
                        id: "legacy-path-workspace",
                        name: "AgentVista",
                        rootCount: 1
                    )
                )],
                quotaEvents: [], stateEvents: [], sessions: [], threadCheckpoints: []
            ))
        }
        let database = try SQLiteDatabase(url: url)
        try downgradeToVersionSeventeen(database)
        try database.execute(sql: "DELETE FROM schema_migrations WHERE version IN (14, 15, 16, 17)")

        let migrated = try UsageStore(databaseURL: url)

        XCTAssertEqual(try migrated.totalUsage(), 0)
        XCTAssertNil(try migrated.fileCheckpoint(fileID: "file-1"))
        XCTAssertEqual(try migrated.workspaceCatalog()["canonical-workspace"]?.name, "AgentVista")
    }

    func testVersionFourteenToFifteenMigrationAddsAliasesWithoutRebuildingUsage() throws {
        let url = temporaryDatabaseURL()
        do {
            let store = try UsageStore(databaseURL: url)
            try store.commit(ImportBatch(
                file: .fixture(committedOffset: 10),
                usageEvents: [.fixture(fingerprint: "preserved-usage", total: 321)],
                quotaEvents: [], stateEvents: [], sessions: [], threadCheckpoints: []
            ))
        }
        let database = try SQLiteDatabase(url: url)
        try downgradeToVersionSeventeen(database)
        try database.execute(sql: "DROP TABLE workspace_aliases")
        try database.execute(sql: "DELETE FROM schema_migrations WHERE version IN (15, 16, 17)")

        let migrated = try UsageStore(databaseURL: url)

        XCTAssertEqual(try migrated.totalUsage(), 321)
        XCTAssertEqual(
            Set(try migrated.schemaColumns(table: "workspace_aliases")),
            Set(["source_workspace_id", "target_workspace_id"])
        )
    }

    func testActivityEventsAreIdempotentPrivateAndRankedWithStableBoundaries() throws {
        let store = try makeStore()
        let events = [
            StoredActivityEvent.fixture(
                fingerprint: "skill-a-1", observedAtMilliseconds: 1_000,
                kind: .skill, name: "alpha"
            ),
            StoredActivityEvent.fixture(
                fingerprint: "skill-a-2", observedAtMilliseconds: 2_000,
                kind: .skill, name: "alpha"
            ),
            StoredActivityEvent.fixture(
                fingerprint: "skill-b", observedAtMilliseconds: 2_000,
                kind: .skill, name: "beta"
            ),
            StoredActivityEvent.fixture(
                fingerprint: "tool-z", observedAtMilliseconds: 3_000,
                kind: .tool, name: "zeta"
            )
        ]
        let batch = ImportBatch(
            file: .fixture(committedOffset: 10, activityCommittedOffset: 10),
            usageEvents: [], quotaEvents: [], stateEvents: [],
            activityEvents: events, sessions: [], threadCheckpoints: []
        )

        try store.commit(batch)
        try store.commit(batch)

        XCTAssertEqual(try store.activityEventCount(), 4)
        XCTAssertEqual(
            try store.activityCounts(
                kind: .skill, fromMilliseconds: 1_000, toMilliseconds: 3_000
            ),
            [StoredActivityCount(name: "alpha", count: 2), StoredActivityCount(name: "beta", count: 1)]
        )
        XCTAssertTrue(try store.activityCounts(
            kind: .tool, fromMilliseconds: nil, toMilliseconds: 3_000
        ).isEmpty, "Upper time boundary must stay exclusive")
        XCTAssertEqual(try store.fileCheckpoint(fileID: batch.file.fileID)?.activityCommittedOffset, 10)

        let columns = try store.schemaColumns(table: "activity_events")
        XCTAssertFalse(columns.contains("arguments"))
        XCTAssertFalse(columns.contains("input"))
        XCTAssertFalse(columns.contains("output"))
        XCTAssertFalse(columns.contains("prompt"))
        XCTAssertFalse(columns.contains("path"))
    }

    func testFailureRollsBackEventsAggregateSessionsAndCheckpoints() throws {
        let store = try makeStore()
        try store.commit(ImportBatch(
            file: .fixture(committedOffset: 10),
            usageEvents: [.fixture(fingerprint: "usage-initial", total: 100)],
            quotaEvents: [],
            stateEvents: [],
            sessions: [],
            threadCheckpoints: []
        ))

        let failingBatch = ImportBatch(
            file: .fixture(committedOffset: 201),
            usageEvents: [.fixture(fingerprint: "usage-rollback", total: 1)],
            quotaEvents: [.fixture(fingerprint: "quota-rollback")],
            stateEvents: [.fixture(fingerprint: "state-rollback")],
            sessions: [.fixture(activity: .completed, archive: .archived, childEdgeStatus: "closed")],
            threadCheckpoints: [.fixture(counterSegment: 2)]
        )

        XCTAssertThrowsError(try store.commit(failingBatch))
        XCTAssertEqual(try store.totalUsage(), 100)
        XCTAssertEqual(try store.hourlyUsage().map(\.totalTokens), [100])
        XCTAssertEqual(try store.usageEventCount(), 1)
        XCTAssertEqual(try store.quotaEventCount(), 0)
        XCTAssertEqual(try store.sessionStateEventCount(), 0)
        XCTAssertTrue(try store.sessions().isEmpty)
        XCTAssertNil(try store.threadCheckpoint(threadID: "thread-1"))
        XCTAssertEqual(try store.fileCheckpoint(fileID: failingBatch.file.fileID)?.committedOffset, 10)
    }

    func testHourlyAggregationOverflowRollsBackEventAndCheckpoint() throws {
        let store = try makeStore()
        try store.commit(ImportBatch(
            file: .fixture(committedOffset: 10),
            usageEvents: [.fixture(fingerprint: "usage-max", total: Int64.max)],
            quotaEvents: [],
            stateEvents: [],
            sessions: [],
            threadCheckpoints: []
        ))

        let overflowingBatch = ImportBatch(
            file: .fixture(committedOffset: 20),
            usageEvents: [.fixture(fingerprint: "usage-plus-one", total: 1)],
            quotaEvents: [],
            stateEvents: [],
            sessions: [],
            threadCheckpoints: []
        )

        XCTAssertThrowsError(try store.commit(overflowingBatch))
        XCTAssertEqual(try store.totalUsage(), Int64.max)
        XCTAssertEqual(try store.usageEventCount(), 1)
        XCTAssertEqual(try store.hourlyUsage().map(\.totalTokens), [Int64.max])
        XCTAssertEqual(try store.fileCheckpoint(fileID: overflowingBatch.file.fileID)?.committedOffset, 10)
    }

    func testUsageComponentSumOverflowIsRejectedBeforeWriting() throws {
        let store = try makeStore()
        let overflowingUsage = TokenUsageDelta(
            uncachedInput: Int64.max,
            cachedInput: 1,
            visibleOutput: 0,
            reasoning: 0
        )
        let batch = ImportBatch(
            file: .fixture(committedOffset: 10),
            usageEvents: [.fixture(fingerprint: "usage-component-overflow", usage: overflowingUsage)],
            quotaEvents: [],
            stateEvents: [],
            sessions: [],
            threadCheckpoints: []
        )

        XCTAssertThrowsError(try store.commit(batch))
        XCTAssertEqual(try store.usageEventCount(), 0)
        XCTAssertTrue(try store.hourlyUsage().isEmpty)
        XCTAssertNil(try store.fileCheckpoint(fileID: batch.file.fileID))
    }

    func testInvalidQuotaRemainingRollsBackEarlierUsageAndCheckpoint() throws {
        for invalidRemaining in [Double.nan, .infinity, -0.01, 1.01] {
            let store = try makeStore()
            let batch = ImportBatch(
                file: .fixture(committedOffset: 10),
                usageEvents: [.fixture(fingerprint: "usage-before-invalid-quota", total: 10)],
                quotaEvents: [.fixture(fingerprint: "quota-invalid", remaining: invalidRemaining)],
                stateEvents: [],
                sessions: [],
                threadCheckpoints: []
            )

            XCTAssertThrowsError(try store.commit(batch))
            XCTAssertEqual(try store.usageEventCount(), 0)
            XCTAssertEqual(try store.quotaEventCount(), 0)
            XCTAssertTrue(try store.hourlyUsage().isEmpty)
            XCTAssertNil(try store.fileCheckpoint(fileID: batch.file.fileID))
        }
    }

    func testSQLiteBindingCountMustExactlyMatchParameters() throws {
        let database = try SQLiteDatabase(url: temporaryDatabaseURL())

        XCTAssertThrowsError(try database.query(sql: "SELECT ? AS value"))
        XCTAssertThrowsError(try database.query(
            sql: "SELECT 1 AS value",
            bindings: [.integer(1)]
        ))
    }

    func testImportLookupsReadOnlyRequestedFilesAndThreads() throws {
        let store = try makeStore()
        try store.commit(providerBatch(.codex, id: "first", total: 20))
        try store.commit(providerBatch(.codex, id: "last", total: 80))
        try store.commit(providerBatch(.antigravity, id: "other", total: 10))
        try store.database.execute(sql: "UPDATE sessions SET activity_state = 'future' WHERE provider = 'antigravity'")
        try store.database.execute(sql: "UPDATE source_files SET committed_offset = 'invalid' WHERE file_id = 'other'")
        XCTAssertNil(try store.session(threadID: "missing"))
        XCTAssertEqual(try store.session(threadID: "thread-first")?.threadID, "thread-first")
        let ids = ["first"] + (1...850).map { "absent-\($0)" } + ["last", "first"]
        let files = try store.fileCheckpoints(fileIDs: ids)
        XCTAssertEqual(Set(files.keys), ["first", "last"])
        XCTAssertEqual(files["last"]?.threadID, "thread-last")
        XCTAssertThrowsError(try store.session(threadID: "thread-other"))
        XCTAssertThrowsError(try store.fileCheckpoint(fileID: "other"))
    }

    func testCorruptRequiredColumnTypeAndEnumAreReported() throws {
        let url = temporaryDatabaseURL()
        let store = try UsageStore(databaseURL: url)
        try store.commit(.fixture(session: .fixture(
            activity: .running,
            archive: .active,
            childEdgeStatus: nil
        )))
        let database = try SQLiteDatabase(url: url)

        try database.execute(
            sql: "UPDATE source_files SET committed_offset = 'not-an-integer' WHERE file_id = ?",
            bindings: [.text("file-1")]
        )
        XCTAssertThrowsError(try store.fileCheckpoint(fileID: "file-1"))

        try database.execute(
            sql: "UPDATE sessions SET activity_state = 'future-state' WHERE thread_id = ?",
            bindings: [.text("thread-1")]
        )
        XCTAssertThrowsError(try store.sessions())
    }

    private func makeStore() throws -> UsageStore {
        try UsageStore(databaseURL: temporaryDatabaseURL())
    }

    private func providerBatch(_ provider: UsageProvider, id: String, total: Int64,
                               source: UsageSourceKind? = nil, activityName: String = "read") -> ImportBatch {
        let threadID = "thread-\(id)"
        let source = source ?? (provider == .codex ? .cli : .antigravityOrca)
        let plan = PlanResolver.resolve(rawValue: "plus")
        return ImportBatch(
            provider: provider,
            file: .fixture(fileID: id, committedOffset: 80, threadID: threadID),
            usageEvents: [StoredUsageEvent(
                fingerprint: "usage-\(id)", observedAtMilliseconds: 3_600_001,
                threadID: threadID, sourceKind: source, model: "shared-model", plan: plan,
                usage: TokenUsageDelta(uncachedInput: total, cachedInput: 0, visibleOutput: 0, reasoning: 0),
                sourceFileID: id, sourceOffset: 64
            )],
            quotaEvents: [StoredQuotaEvent(
                fingerprint: "quota-\(id)", threadID: threadID,
                observation: QuotaObservation(
                    kind: .weekly, observedAtMilliseconds: 2_000, windowMinutes: 10_080,
                    remaining: 0.75, resetsAtMilliseconds: 10_000, plan: plan
                ), sourceKind: source
            )],
            stateEvents: [StoredSessionStateEvent(
                fingerprint: "state-\(id)", threadID: threadID, turnID: "turn",
                observedAtMilliseconds: 2_000, kind: .started, sourceFileID: id, sourceOffset: 64
            )],
            activityEvents: [StoredActivityEvent(
                fingerprint: "activity-\(id)", observedAtMilliseconds: 2_000, threadID: threadID,
                turnID: "turn", kind: .tool, name: activityName, sourceKind: source,
                sourceFileID: id, sourceOffset: 64
            )],
            sessions: [StoredSession(
                threadID: threadID, sourceKind: source, createdAtMilliseconds: 1_000,
                updatedAtMilliseconds: 2_000,
                state: SessionStateSnapshot(
                    threadID: threadID, activity: .running, archive: .active, childEdgeStatus: nil,
                    activeTurnID: "turn", lastActivityAtMilliseconds: 2_000,
                    lastActivityEventKey: "key", archiveObservedAtMilliseconds: 2_000
                ), lastModel: "shared-model", lastPlan: .plus, sourceFileID: id
            )],
            threadCheckpoints: [ThreadCheckpoint(
                threadID: threadID, currentModel: "shared-model", currentPlan: plan,
                counters: nil, counterSegment: 0, lastTokenAtMilliseconds: 2_000
            )]
        )
    }

    private func downgradeToVersionTwenty(_ database: SQLiteDatabase) throws {
        for operation in ["insert", "update", "delete"] {
            try database.execute(sql: "DROP TRIGGER usage_source_\(operation)")
        }
        try database.execute(sql: "DROP TABLE usage_source_revisions")
        try database.execute(sql: "DELETE FROM schema_migrations WHERE version = 21")
    }

    private func downgradeToVersionNineteen(_ database: SQLiteDatabase) throws {
        try downgradeToVersionTwenty(database)
        for operation in ["insert", "update", "delete"] {
            try database.execute(sql: "DROP TRIGGER usage_day_\(operation)")
        }
        try database.execute(sql: "DROP TABLE usage_day_revisions")
        try database.execute(sql: "DELETE FROM schema_migrations WHERE version = 20")
    }

    private func downgradeToVersionSeventeen(_ database: SQLiteDatabase) throws {
        try downgradeToVersionNineteen(database)
        for column in ["source_modified_at_ms", "validation_line_offset", "validation_fingerprint"] {
            try database.execute(sql: "ALTER TABLE source_files DROP COLUMN \(column)")
        }
        try database.execute(sql: "DELETE FROM schema_migrations WHERE version = 19")
        for index in ["source_files_thread_provider_idx", "sessions_provider_file_idx",
                      "usage_events_provider_time_idx", "usage_events_provider_file_idx",
                      "activity_events_provider_file_idx", "session_state_events_provider_file_idx",
                      "quota_snapshots_provider_file_idx", "quota_snapshots_provider_time_idx"] {
            try database.execute(sql: "DROP INDEX IF EXISTS \(index)")
        }
        for table in ["source_files", "thread_checkpoints", "usage_events", "activity_events",
                      "session_state_events", "sessions", "quota_snapshots"] {
            try database.execute(sql: "ALTER TABLE \(table) DROP COLUMN provider")
        }
        try database.execute(sql: "ALTER TABLE quota_snapshots DROP COLUMN source_file_id")
        try database.execute(sql: "ALTER TABLE hourly_usage RENAME TO hourly_usage_v18")
        try database.execute(sql: """
            CREATE TABLE hourly_usage(
              hour_start_ms INTEGER NOT NULL, model TEXT NOT NULL, plan TEXT NOT NULL,
              uncached_input_tokens INTEGER NOT NULL, cached_input_tokens INTEGER NOT NULL,
              visible_output_tokens INTEGER NOT NULL, reasoning_tokens INTEGER NOT NULL,
              total_tokens INTEGER NOT NULL, PRIMARY KEY(hour_start_ms, model, plan)
            )
            """)
        try database.execute(sql: """
            INSERT INTO hourly_usage SELECT hour_start_ms, model, plan, uncached_input_tokens,
              cached_input_tokens, visible_output_tokens, reasoning_tokens, total_tokens FROM hourly_usage_v18
            """)
        try database.execute(sql: "DROP TABLE hourly_usage_v18")
        try database.execute(sql: "ALTER TABLE source_status RENAME TO source_status_v18")
        try database.execute(sql: """
            CREATE TABLE source_status(
              source_kind TEXT PRIMARY KEY, state TEXT NOT NULL, detail TEXT,
              last_success_at_ms INTEGER, processed_file_count INTEGER NOT NULL DEFAULT 0
            )
            """)
        try database.execute(sql: """
            INSERT INTO source_status SELECT source_kind, state, detail, last_success_at_ms, processed_file_count
            FROM source_status_v18
            """)
        try database.execute(sql: "DROP TABLE source_status_v18")
        try database.execute(sql: "DELETE FROM schema_migrations WHERE version = 18")
    }

    private func removeVersionTenColumns(_ database: SQLiteDatabase) throws {
        try database.execute(sql: "DROP INDEX usage_events_turn_idx")
        try database.execute(sql: "ALTER TABLE usage_events DROP COLUMN turn_id")
        try database.execute(sql: "ALTER TABLE thread_checkpoints DROP COLUMN current_turn_id")
        try database.execute(sql: "ALTER TABLE source_files DROP COLUMN current_turn_id")
    }

    private func removeVersionElevenColumns(_ database: SQLiteDatabase) throws {
        try removeVersionTwelveColumns(database)
        try database.execute(sql: "DROP INDEX usage_events_workspace_time_idx")
        try database.execute(sql: "ALTER TABLE usage_events DROP COLUMN workspace_root_count")
        try database.execute(sql: "ALTER TABLE usage_events DROP COLUMN workspace_name")
        try database.execute(sql: "ALTER TABLE usage_events DROP COLUMN workspace_id")
        try database.execute(sql: "ALTER TABLE thread_checkpoints DROP COLUMN workspace_root_count")
        try database.execute(sql: "ALTER TABLE thread_checkpoints DROP COLUMN workspace_name")
        try database.execute(sql: "ALTER TABLE thread_checkpoints DROP COLUMN workspace_id")
        try database.execute(sql: "ALTER TABLE source_files DROP COLUMN workspace_root_count")
        try database.execute(sql: "ALTER TABLE source_files DROP COLUMN workspace_name")
        try database.execute(sql: "ALTER TABLE source_files DROP COLUMN workspace_id")
    }

    private func removeVersionTwelveColumns(_ database: SQLiteDatabase) throws {
        try database.execute(sql: "ALTER TABLE usage_events DROP COLUMN workspace_is_inferred")
        try database.execute(sql: "ALTER TABLE thread_checkpoints DROP COLUMN workspace_is_inferred")
        try database.execute(sql: "ALTER TABLE source_files DROP COLUMN workspace_is_inferred")
    }

    private func temporaryDatabaseURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentVista-UsageStoreTests-\(UUID().uuidString).sqlite3")
    }
}

private extension StoredUsageEvent {
    static func fixture(
        fingerprint: String,
        observedAtMilliseconds: Int64 = 3_600_001,
        threadID: String = "thread-1",
        total: Int64,
        project: ProjectIdentity = .unknown,
        workspace: WorkspaceIdentity = .unknown
    ) -> StoredUsageEvent {
        fixture(
            fingerprint: fingerprint,
            observedAtMilliseconds: observedAtMilliseconds,
            threadID: threadID,
            usage: TokenUsageDelta(
                uncachedInput: total,
                cachedInput: 0,
                visibleOutput: 0,
                reasoning: 0
            ),
            project: project,
            workspace: workspace
        )
    }

    static func fixture(
        fingerprint: String,
        observedAtMilliseconds: Int64 = 3_600_001,
        threadID: String = "thread-1",
        usage: TokenUsageDelta,
        project: ProjectIdentity = .unknown,
        workspace: WorkspaceIdentity = .unknown
    ) -> StoredUsageEvent {
        StoredUsageEvent(
            fingerprint: fingerprint,
            observedAtMilliseconds: observedAtMilliseconds,
            threadID: threadID,
            sourceKind: .cli,
            model: "test-model",
            plan: PlanResolver.resolve(rawValue: "plus"),
            usage: usage,
            sourceFileID: "file-1",
            sourceOffset: 64,
            project: project,
            workspace: workspace
        )
    }
}

private extension StoredQuotaEvent {
    static func fixture(
        fingerprint: String = "quota-1",
        kind: QuotaKind = .fiveHour,
        observedAtMilliseconds: Int64 = 2_000,
        remaining: Double = 0.75
    ) -> StoredQuotaEvent {
        StoredQuotaEvent(
            fingerprint: fingerprint,
            threadID: "thread-1",
            observation: QuotaObservation(
                kind: kind,
                observedAtMilliseconds: observedAtMilliseconds,
                windowMinutes: kind == .fiveHour ? 300 : 10_080,
                remaining: remaining,
                resetsAtMilliseconds: 3_000,
                plan: PlanResolver.resolve(rawValue: "plus")
            ),
            sourceKind: .cli
        )
    }
}

private extension StoredSessionStateEvent {
    static func fixture(fingerprint: String = "state-1") -> StoredSessionStateEvent {
        StoredSessionStateEvent(
            fingerprint: fingerprint,
            threadID: "thread-1",
            turnID: "turn-1",
            observedAtMilliseconds: 2_000,
            kind: .started,
            sourceFileID: "file-1",
            sourceOffset: 96
        )
    }
}

private extension StoredActivityEvent {
    static func fixture(
        fingerprint: String,
        observedAtMilliseconds: Int64,
        kind: ActivityKind,
        name: String
    ) -> StoredActivityEvent {
        StoredActivityEvent(
            fingerprint: fingerprint,
            observedAtMilliseconds: observedAtMilliseconds,
            threadID: "thread-1",
            turnID: "turn-1",
            kind: kind,
            name: name,
            sourceKind: .cli,
            sourceFileID: "file-1",
            sourceOffset: 120
        )
    }
}

private extension StoredSession {
    static func fixture(
        threadID: String = "thread-1",
        sourceFileID: String = "file-1",
        activity: SessionActivityState,
        archive: SessionArchiveState,
        childEdgeStatus: String?
    ) -> StoredSession {
        StoredSession(
            threadID: threadID,
            sourceKind: .cli,
            createdAtMilliseconds: 1_000,
            updatedAtMilliseconds: 2_000,
            state: SessionStateSnapshot(
                threadID: threadID,
                activity: activity,
                archive: archive,
                childEdgeStatus: childEdgeStatus,
                activeTurnID: activity == .running ? "turn-1" : nil,
                lastActivityAtMilliseconds: 2_000,
                lastActivityEventKey: "file-1:96",
                archiveObservedAtMilliseconds: 2_000
            ),
            lastModel: "test-model",
            lastPlan: .plus,
            sourceFileID: sourceFileID
        )
    }
}

private extension FileCheckpoint {
    static func fixture(
        fileID: String = "file-1",
        committedOffset: Int64,
        threadID: String? = "thread-1",
        lastRecordAtMilliseconds: Int64? = 2_000,
        formatStatus: String = "supported",
        lastError: String? = nil,
        activityCommittedOffset: Int64 = 0
    ) -> FileCheckpoint {
        FileCheckpoint(
            fileID: fileID,
            deviceID: 11,
            inode: 22,
            path: "/synthetic/\(fileID).jsonl",
            fileSize: 200,
            committedOffset: committedOffset,
            generation: 0,
            threadID: threadID,
            lastRecordAtMilliseconds: lastRecordAtMilliseconds,
            lastSuccessAtMilliseconds: 3_000,
            formatStatus: formatStatus,
            lastError: lastError,
            activityCommittedOffset: activityCommittedOffset
        )
    }
}

private extension ThreadCheckpoint {
    static func fixture(counterSegment: Int64 = 1) -> ThreadCheckpoint {
        ThreadCheckpoint(
            threadID: "thread-1",
            currentModel: "test-model",
            currentTurnID: "turn-1",
            currentPlan: PlanResolver.resolve(rawValue: "plus"),
            counters: TokenCounters(input: 100, cachedInput: 40, output: 20, reasoning: 5),
            counterSegment: counterSegment,
            lastTokenAtMilliseconds: 2_000
        )
    }
}

private extension ImportBatch {
    static func fixture(session: StoredSession) -> ImportBatch {
        ImportBatch(
            file: .fixture(committedOffset: 80),
            usageEvents: [],
            quotaEvents: [],
            stateEvents: [],
            sessions: [session],
            threadCheckpoints: []
        )
    }
}

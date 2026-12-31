import Foundation
import XCTest
@testable import AgentVista

final class DashboardQueryServiceTests: XCTestCase {
    func testUnchangedHistorySharesRowsAcrossRefreshesButRefreshesCutoffAndMetadata() throws {
        let store = try makeStore()
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        try store.commit(batch(events: [
            usage("first", at: now, total: 2), usage("future", at: now.addingTimeInterval(2), total: 3)
        ], quotas: []))
        let service = DashboardQueryService(store: store)
        func prepare(_ date: Date) throws -> PreparedDashboardQuery {
            try store.inReadSnapshot {
                try service.prepare(
                    now: date, calendar: UsageCalendar.utc, usageCalendar: nil, firstSubscriptionDate: nil,
                    channel: .all, liveQuotas: [], antigravityPlanInference: nil, metadata: .init()
                )
            }
        }
        let first = try prepare(now)
        XCTAssertEqual(try first.snapshot().workspaceUsage.allTime.totalTokens, 2)
        try store.commit(batch(events: [], quotas: [], activityEvents: [
            activity("action", kind: .tool, name: "updated", at: now)
        ]))
        let next = try prepare(now.addingTimeInterval(3))
        first.rows.all.blocks[0].rows.withUnsafeBufferPointer { original in
            next.rows.all.blocks[0].rows.withUnsafeBufferPointer { refreshed in
                XCTAssertEqual(original.baseAddress, refreshed.baseAddress)
            }
        }
        let snapshot = try next.snapshot()
        XCTAssertEqual(snapshot.activityRankings.today.tools.first?.name, "updated")
        XCTAssertEqual(snapshot.workspaceUsage.allTime.totalTokens, 5)
        XCTAssertEqual(snapshot.modelUsage.allTime.totalTokens, 5)
        XCTAssertEqual(try first.snapshot().modelUsage.allTime.totalTokens, 2)
    }

    func testHistoryReusesRankingsOnlyForUnchangedInputs() throws {
        let store = try makeStore()
        let service = DashboardQueryService(store: store)
        let calendar = UsageCalendar.utc
        let midnight = calendar.startOfDay(for: Date(timeIntervalSince1970: 2_000_000_000))
        let now = midnight.addingTimeInterval(-60)
        try store.commit(batch(events: [usage("same", at: now, total: 7, turnID: "turn")], quotas: []))
        let first = try service.snapshot(now: now, calendar: calendar)
        let second = try service.snapshot(now: now.addingTimeInterval(30), calendar: calendar)
        func assertShared<T>(_ lhs: [T], _ rhs: [T]) {
            XCTAssertFalse(lhs.isEmpty)
            lhs.withUnsafeBufferPointer { original in
                rhs.withUnsafeBufferPointer { refreshed in
                    XCTAssertEqual(original.baseAddress, refreshed.baseAddress)
                }
            }
        }
        assertShared(first.workspaceUsage.allTime.entries, second.workspaceUsage.allTime.entries)
        assertShared(first.modelUsage.allTime.entries, second.modelUsage.allTime.entries)
        let renamed = try service.snapshot(
            now: now, calendar: calendar,
            metadata: .init(displayTitlesByThreadID: ["thread-1": "New title"])
        )
        XCTAssertEqual(renamed.workspaceUsage.allTime.entries.first?.conversations.first?.displayTitle, "New title")
        let tomorrow = try service.snapshot(now: midnight, calendar: calendar)
        XCTAssertEqual(tomorrow.workspaceUsage.today.totalTokens, 0)
        XCTAssertEqual(tomorrow.modelUsage.today.totalTokens, 0)
        XCTAssertEqual(tomorrow.modelUsage.allTime.totalTokens, 7)
    }

    func testAppendingTodayReusesClosedDayAndCycleButBackfillInvalidatesBoth() throws {
        let store = try makeStore()
        let service = DashboardQueryService(store: store)
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let old = now.addingTimeInterval(-100 * 86_400)
        let anchor = old.addingTimeInterval(-60)
        func query() throws -> DashboardSnapshot {
            try service.snapshot(now: now, calendar: UsageCalendar.utc, firstSubscriptionDate: anchor)
        }
        try store.commit(batch(events: [usage("old", at: old, total: 2)], quotas: []))
        let initial = try query()
        try store.commit(batch(events: [usage("today", at: now, total: 4)], quotas: []))
        let appended = try query()
        for (before, after) in [(initial.dailyUsage, appended.dailyUsage),
                                (initial.subscriptionCycleUsage, appended.subscriptionCycleUsage)] {
            let closed = try XCTUnwrap(before.first?.modelEntries)
            let reused = try XCTUnwrap(after.first?.modelEntries)
            XCTAssertFalse(closed.isEmpty)
            closed.withUnsafeBufferPointer { original in
                reused.withUnsafeBufferPointer { current in
                    XCTAssertEqual(original.baseAddress, current.baseAddress)
                }
            }
            XCTAssertEqual(after.last?.total, 4)
        }
        try store.commit(batch(events: [usage("backfill", at: old, total: 8)], quotas: []))
        let corrected = try query()
        XCTAssertEqual(corrected.dailyUsage.first?.total, 10)
        XCTAssertEqual(corrected.subscriptionCycleUsage.first?.total, 10)
        XCTAssertEqual(corrected.workspaceUsage.allTime.totalTokens, 14)
    }

    func testOldReplyRollupsMatchFreshReadsAfterAppendRepairAndReset() throws {
        let store = try makeStore()
        let service = DashboardQueryService(store: store)
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let old = now.addingTimeInterval(-100 * 86_400)
        let first = batch(events: [
            usage("a", at: old, total: 2, turnID: "one"),
            usage("b", at: old, total: 4, turnID: "one"),
            usage("c", at: old.addingTimeInterval(1), total: 8, turnID: "one")
        ], quotas: [])
        func check(_ total: Int) throws {
            let snapshot = try service.snapshot(now: now, calendar: UsageCalendar.utc)
            let reference = try DashboardQueryService(store: store).snapshot(now: now, calendar: UsageCalendar.utc)
            XCTAssertEqual(snapshot.workspaceUsage.allTime.totalTokens, total)
            XCTAssertEqual(snapshot.workspaceUsage, reference.workspaceUsage)
            XCTAssertEqual(snapshot.modelUsage, reference.modelUsage)
            XCTAssertEqual(snapshot.dailyUsage.map(\.total), reference.dailyUsage.map(\.total))
        }
        try store.commit(first)
        try check(14)
        try store.commit(batch(events: [usage("today", at: now, total: 16, turnID: "one")], quotas: []))
        try check(30)
        try store.database.execute(sql: "UPDATE usage_events SET workspace_id = 'fixed' WHERE fingerprint = 'b'")
        try check(30)
        try store.replaceSourceFile(with: first)
        try check(14)
        try store.resetImportedData()
        try check(0)
    }

    func testDayBlockRangesMatchFlatRowsAcrossPartialDaysAndLargeReplays() throws {
        let store = try makeStore()
        let days = (0..<10).map { Date(timeIntervalSince1970: Double($0) * 86_400) }
        let first = days.enumerated().map { i, day in
            usage("early-\(i)", at: day, total: Int64(i + 1))
        }
        try store.commit(batch(events: first, quotas: []))
        let original = try DashboardUsageHistory.read(store: store, previous: nil)
        let later = days.enumerated().map { i, day in
            usage("late-\(i)", at: day.addingTimeInterval(36_000), total: Int64(i + 11), model: "other")
        }
        try store.commit(batch(events: later, quotas: []))
        let rows = try DashboardUsageHistory.read(store: store, previous: original).events
        let flat = try store.usageEvents()
        XCTAssertEqual(rows.blocks.count, days.count)
        XCTAssertEqual(rows.count, 20)
        XCTAssertEqual(try original.events.totals().aggregate().total, 55)
        for lo in 0...flat.count {
            for hi in lo...flat.count {
                let slice = rows[lo..<hi]
                let expected = flat[lo..<hi]
                XCTAssertEqual(slice.map(\.totalTokens), expected.map(\.totalTokens))
                XCTAssertEqual(try slice.totals().aggregate(for: .codex).total, expected.reduce(0) { $0 + $1.totalTokens })
            }
        }
    }

    func testHistoryRepairsSparseDaysAndPreservesTiesAndOlderSnapshots() throws {
        let store = try makeStore()
        let service = DashboardQueryService(store: store)
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let old = now.addingTimeInterval(-100 * 86400)
        try store.commit(batch(events: [
            usage("old", at: old, total: 2), usage("middle", at: now.addingTimeInterval(-86400), total: 4),
            usage("last", at: now, total: 8)
        ], quotas: []))
        func read() throws -> PreparedDashboardQuery {
            try store.inReadSnapshot {
                try service.prepare(
                    now: now, calendar: UsageCalendar.utc, usageCalendar: nil, firstSubscriptionDate: nil,
                    channel: .all, liveQuotas: [], antigravityPlanInference: nil, metadata: .init()
                )
            }
        }
        let first = try read()
        _ = try first.snapshot()
        try store.commit(batch(events: [
            usage("backfill", at: old, total: 16), usage("append", at: now, total: 32)
        ], quotas: []))
        let next = try read()
        XCTAssertEqual(next.rows.all.map(\.fingerprint), ["backfill", "old", "middle", "append", "last"])
        // The changed first day shifts the middle day's indices but must not
        // copy its data. The last block contains another simultaneous edit.
        XCTAssertEqual(next.rows.all.blocks.count, 3)
        first.rows.all.blocks[1].rows.withUnsafeBufferPointer { original in
            next.rows.all.blocks[1].rows.withUnsafeBufferPointer { current in
                XCTAssertEqual(original.baseAddress, current.baseAddress)
            }
        }
        XCTAssertEqual(next.rows.all[1..<4].map(\.fingerprint), ["old", "middle", "append"])
        XCTAssertEqual(try next.snapshot().workspaceUsage.allTime.totalTokens, 62)
        try store.database.execute(sql: "UPDATE usage_events SET model = 'repaired' WHERE fingerprint = 'old'")
        let repaired = try read()
        XCTAssertEqual(try repaired.snapshot().modelUsage.allTime.entries.count, 2)
        try store.database.execute(sql: "DELETE FROM usage_events WHERE fingerprint IN ('old', 'backfill')")
        XCTAssertEqual(try read().snapshot().workspaceUsage.allTime.totalTokens, 44)
        XCTAssertEqual(try first.snapshot().workspaceUsage.allTime.totalTokens, 14)
        XCTAssertEqual(try next.snapshot().modelUsage.allTime.entries.count, 1)
        XCTAssertEqual(try next.channelSnapshot(for: .antigravity).modelUsage.allTime.totalTokens, 0)
        XCTAssertEqual(try read().snapshot().modelUsage.allTime.totalTokens, 44)
    }

    func testMonthlyTrendKeepsTiedEventsAtLeapDayAndAtQueryCutoff() throws {
        let calendar = UsageCalendar.utc
        let formatter = ISO8601DateFormatter()
        let start = try XCTUnwrap(formatter.date(from: "2024-01-31T12:00:00Z"))
        let leapDay = try XCTUnwrap(formatter.date(from: "2024-02-29T12:00:00Z"))
        let now = try XCTUnwrap(formatter.date(from: "2024-03-31T12:00:00Z"))
        let store = try makeStore()
        try store.commit(batch(events: [
            usage("before", at: start.addingTimeInterval(-1), total: 1),
            usage("first", at: start, total: 2),
            usage("previous", at: leapDay.addingTimeInterval(-0.001), total: 4),
            usage("leap-b", at: leapDay, total: 8),
            usage("leap-a", at: leapDay, total: 16),
            usage("now-b", at: now, total: 32),
            usage("now-a", at: now, total: 64),
            usage("future", at: now.addingTimeInterval(0.001), total: 128)
        ], quotas: []))
        let window = try DashboardQueryWindow(
            now: now, calendar: calendar, usageCalendar: nil, firstSubscriptionDate: start
        )
        let rows = try DashboardUsageRows(store.usageEvents(), window: window)
        XCTAssertEqual(rows.subscription?.map(\.fingerprint), ["now-a", "now-b"])
        let trends = UsageTrendAnalysis(rows: rows, window: window, consumption: QuotaConsumptionHistory())
        XCTAssertEqual(try trends.subscriptionCycles().map(\.total), [6, 24, 96])
        let days = try trends.days(quotaDays: [:])
        XCTAssertEqual(days.filter { $0.total > 0 }.map(\.total), [3, 28, 96])
        XCTAssertEqual(days.count, 61)
    }

    func testToolRankingsMatchSQLAcrossThreadsTurnsAndBinaryNameTies() throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let window = try DashboardQueryWindow(
            now: now, calendar: UsageCalendar.utc, usageCalendar: nil, firstSubscriptionDate: nil
        )
        let store = try makeStore()
        try store.commit(batch(events: [], quotas: [], activityEvents: [
            activity("composed", kind: .tool, name: "\u{e9}", at: now),
            activity("decomposed", kind: .tool, name: "e\u{301}", at: now, threadID: "other"),
            activity("one", kind: .tool, name: "repeat", at: window.todayStart, turnID: nil),
            activity("two", kind: .tool, name: "repeat", at: window.sevenDayStart, turnID: "turn-2"),
            activity("three", kind: .tool, name: "repeat", at: window.thirtyDayStart, threadID: "other"),
            activity("old", kind: .tool, name: "z", at: window.thirtyDayStart.addingTimeInterval(-1)),
            activity("future", kind: .tool, name: "repeat", at: now.addingTimeInterval(1))
        ]))
        let rankings = try ActivityRankingQuery(store: store, window: window, channel: .all).rankings()
        let cases: [(Int64?, ActivityRanking)] = [
            (window.todayStartMilliseconds, rankings.today),
            (window.sevenDayStartMilliseconds, rankings.sevenDays),
            (window.thirtyDayStartMilliseconds, rankings.thirtyDays),
            (nil, rankings.allTime)
        ]
        for (start, ranking) in cases {
            let expected = try store.activityCounts(kind: .tool, fromMilliseconds: start, toMilliseconds: window.end)
            XCTAssertEqual(ranking.tools.map { Data($0.name.utf8) }, expected.map { Data($0.name.utf8) })
            XCTAssertEqual(ranking.tools.map { Int64($0.count) }, expected.map(\.count))
        }
    }

    func testAnalysisWindowsShareCutoffButKeepLocalAndUTCPeriodsDistinct() throws {
        var local = UsageCalendar.utc
        local.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 8 * 3_600))
        let midnight = local.startOfDay(for: Date(timeIntervalSince1970: 2_000_000_000))
        let now = midnight.addingTimeInterval(120)
        let cycle = midnight.addingTimeInterval(60)
        let store = try makeStore()
        try store.commit(batch(events: [
            usage("yesterday", at: midnight.addingTimeInterval(-1), total: 1),
            usage("midnight", at: midnight, total: 2),
            usage("cycle", at: cycle, total: 4),
            usage("now", at: now, total: 8),
            usage("future", at: now.addingTimeInterval(0.125), total: 16)
        ], quotas: []))

        let window = try DashboardQueryWindow(
            now: now, calendar: local, usageCalendar: UsageCalendar.utc, firstSubscriptionDate: cycle
        )
        let rows = try DashboardUsageRows(store.usageEvents(), window: window)
        let rankings = try ModelUsageAnalysis.rankings(for: rows)
        let summaries = try ModelUsageAnalysis.providerSummaries(for: rows)
        let trends = UsageTrendAnalysis(rows: rows, window: window, consumption: QuotaConsumptionHistory())
        let periods = try trends.periods(worktimeByPeriodID: [:])

        XCTAssertEqual(rankings.today.totalTokens, 14)
        XCTAssertEqual(rankings.subscriptionCycle.totalTokens, 12)
        XCTAssertEqual(rankings.allTime.totalTokens, 15)
        XCTAssertEqual(try trends.days(quotaDays: [:]).last?.total, 15)
        XCTAssertEqual(try trends.subscriptionCycles().last?.total, 12)
        XCTAssertEqual(periods.first { $0.id == "today" }?.total, rankings.today.totalTokens)
        XCTAssertEqual(periods.first { $0.id == "allTime" }?.total, 31)
        XCTAssertEqual(summaries.first?.allTimeTokens, 31)
    }

    func testCyclicSubagentRelationshipsKeepEachOriginalReply() throws {
        let store = try makeStore()
        let now = Date(timeIntervalSince1970: 200)
        try store.commit(batch(
            events: [
                usage("a-usage", at: now.addingTimeInterval(-10), total: 10, threadID: "a", turnID: "a-turn"),
                usage("b-usage", at: now.addingTimeInterval(-9), total: 20, threadID: "b", turnID: "b-turn"),
                usage("c-usage", at: now.addingTimeInterval(-8), total: 30, threadID: "c", turnID: "c-turn")
            ],
            quotas: [],
            activityEvents: [
                activity("a-spawns-b", kind: .tool, name: "spawn_agent", at: Date(timeIntervalSince1970: 102),
                         threadID: "a", turnID: "a-turn"),
                activity("b-spawns-a", kind: .tool, name: "spawn_agent", at: Date(timeIntervalSince1970: 100),
                         threadID: "b", turnID: "b-turn"),
                activity("a-spawns-c", kind: .tool, name: "spawn_agent", at: Date(timeIntervalSince1970: 104),
                         threadID: "a", turnID: "a-turn")
            ],
            sessions: [
                session(threadID: "a", createdAtMilliseconds: 100_000, updatedAtMilliseconds: 190_000),
                session(threadID: "b", createdAtMilliseconds: 102_000, updatedAtMilliseconds: 191_000),
                session(threadID: "c", createdAtMilliseconds: 104_000, updatedAtMilliseconds: 192_000)
            ]
        ))
        let snapshot = try DashboardQueryService(store: store).snapshot(
            now: now, calendar: UsageCalendar.utc,
            metadata: .init(
                parentThreadIDsByChildThreadID: ["a": "b", "b": "a", "c": "a"]
            )
        )
        let conversations = try XCTUnwrap(snapshot.workspaceUsage.allTime.entries.first?.visibleConversations)
        XCTAssertEqual(conversations.count, 3)
        XCTAssertEqual(conversations.map(\.tokens).sorted(), [10, 20, 30])
        XCTAssertEqual(conversations.flatMap(\.replies).map(\.id).sorted(), ["a-turn", "b-turn", "c-turn"])
        XCTAssertTrue(conversations.allSatisfy { $0.subagents.isEmpty })
    }

    func testReplyRollupsRespectPeriodBoundariesAndActivityCounts() throws {
        let calendar = UsageCalendar.utc
        let day = calendar.startOfDay(for: Date(timeIntervalSince1970: 2_000_000_000))
        let now = day.addingTimeInterval(3_600)
        let cycleStart = day.addingTimeInterval(30)
        let store = try makeStore()
        let timestamps: [(TimeInterval, Int64)] = [
            (10, 2), (60, 1), (-1, 10), (-7 * 86_400, 100), (-30 * 86_400, 1_000)
        ]
        let events = timestamps.enumerated().map { index, item in
            usage("usage-\(index)", at: day.addingTimeInterval(item.0), total: item.1, turnID: "turn-1")
        }
        let activityOffsets: [TimeInterval] = [60, -1, -7 * 86_400, -30 * 86_400, 3_601]
        var activities = activityOffsets.enumerated().map { index, offset in
            activity("activity-\(index)", kind: .tool, name: "read_file", at: day.addingTimeInterval(offset))
        }
        activities.append(activity("no-turn", kind: .tool, name: "read_file", at: day, turnID: nil))
        try store.commit(batch(
            events: events, quotas: [],
            stateEvents: [
                lifecycle("start", threadID: "thread-1", turnID: "turn-1", kind: .started, at: day),
                lifecycle("end", threadID: "thread-1", turnID: "turn-1", kind: .completed,
                          at: day.addingTimeInterval(120))
            ],
            activityEvents: activities
        ))
        let snapshot = try DashboardQueryService(store: store).snapshot(
            now: now, calendar: calendar, firstSubscriptionDate: cycleStart
        )
        let rankings = [snapshot.workspaceUsage.today, snapshot.workspaceUsage.sevenDays,
                        snapshot.workspaceUsage.thirtyDays, snapshot.workspaceUsage.allTime]
        for (index, ranking) in rankings.enumerated() {
            let reply = try XCTUnwrap(ranking.entries.first?.conversations.first?.replies.first)
            XCTAssertEqual(reply.totalTokens, [3, 13, 113, 1_113][index])
            XCTAssertEqual(reply.toolCalls.first?.count, index + 1)
            XCTAssertEqual(reply.lastUsageAtMilliseconds, Int64(day.addingTimeInterval(60).timeIntervalSince1970 * 1_000))
        }
        XCTAssertEqual(snapshot.activityRankings.allTime.tools.first?.count, 5)
        XCTAssertEqual(snapshot.periods.first { $0.id == "subscriptionCycle" }?.total, 1)
        XCTAssertEqual(snapshot.periods.first { $0.id == "subscriptionCycle" }?.aiWorktimeMilliseconds, 90_000)
        let trend = try XCTUnwrap(snapshot.workspaceUsage.today.entries.first?.dailyUsage)
        XCTAssertEqual(trend.suffix(2).map(\.tokens), [10, 3])
    }

    func testLatestOutputRateExcludesInputPersistsAndIgnoresRunningAndFutureReplies() throws {
        let store = try makeStore()
        let now = Date(timeIntervalSince1970: 86_430)
        let endedAt = now.addingTimeInterval(-120)
        let events = [
            usage("older", at: now.addingTimeInterval(-600), total: 9_000, turnID: "older"),
            usage("latest-1", at: now.addingTimeInterval(-300), total: 400, turnID: "latest"),
            usage("latest-2", at: endedAt, total: 0, usage: .init(
                uncachedInput: 120, cachedInput: 180, visibleOutput: 60, reasoning: 240
            ), turnID: "latest"),
            usage("running", at: now, total: 9_000, turnID: "running"),
            usage("future", at: now.addingTimeInterval(172_800), total: 9_000, turnID: "future")
        ]
        let states = [
            lifecycle("old-start", threadID: "thread-1", turnID: "older", kind: .started, at: now.addingTimeInterval(-900)),
            lifecycle("old-end", threadID: "thread-1", turnID: "older", kind: .completed, at: now.addingTimeInterval(-600)),
            lifecycle("start", threadID: "thread-1", turnID: "latest", kind: .started, at: endedAt.addingTimeInterval(-200)),
            lifecycle("end", threadID: "thread-1", turnID: "latest", kind: .completed, at: endedAt),
            lifecycle("running-start", threadID: "thread-1", turnID: "running", kind: .started, at: now.addingTimeInterval(-10)),
            lifecycle("future-start", threadID: "thread-1", turnID: "future", kind: .started, at: now.addingTimeInterval(172_790)),
            lifecycle("future-end", threadID: "thread-1", turnID: "future", kind: .completed, at: now.addingTimeInterval(172_800))
        ]
        let imported = batch(events: events, quotas: [], stateEvents: states)
        try store.commit(imported)
        try store.commit(imported)
        let query = DashboardQueryService(store: store)
        let rate = try XCTUnwrap(query.snapshot(now: now, calendar: UsageCalendar.utc).outputTokenRate)
        XCTAssertEqual(rate.outputTokens, 300)
        XCTAssertEqual(rate.durationMilliseconds, 200_000)
        XCTAssertEqual(rate.tokensPerSecond, 1.5)
        XCTAssertEqual(rate.measuredAt, endedAt)
        XCTAssertEqual(try query.snapshot(now: now.addingTimeInterval(86_400), calendar: UsageCalendar.utc).outputTokenRate, rate)
    }

    func testOutputRateUpdatesOnCompletionUsesWeightedTaskAverageAndSkipsMissingDuration() throws {
        let store = try makeStore()
        let date = { Date(timeIntervalSince1970: $0) }
        try store.commit(batch(events: [
            usage("first", at: date(10), total: 0, usage: .init(
                uncachedInput: 800, cachedInput: 100, visibleOutput: 80, reasoning: 20
            ), turnID: "first"),
            usage("second", at: date(30), total: 0, usage: .init(
                uncachedInput: 5_000, cachedInput: 4_000, visibleOutput: 600, reasoning: 300
            ), turnID: "second"),
            usage("no-duration", at: date(40), total: 1_000, turnID: "no-duration"),
            usage("zero-duration", at: date(50), total: 1_000, turnID: "zero-duration")
        ], quotas: [], stateEvents: [
            lifecycle("first-start", threadID: "thread-1", turnID: "first", kind: .started, at: date(0)),
            lifecycle("first-end", threadID: "thread-1", turnID: "first", kind: .completed, at: date(10)),
            lifecycle("second-start", threadID: "thread-1", turnID: "second", kind: .started, at: date(10)),
            lifecycle("second-end", threadID: "thread-1", turnID: "second", kind: .completed, at: date(30)),
            lifecycle("missing-start", threadID: "thread-1", turnID: "no-duration", kind: .completed, at: date(40)),
            lifecycle("zero-start", threadID: "thread-1", turnID: "zero-duration", kind: .started, at: date(50)),
            lifecycle("zero-end", threadID: "thread-1", turnID: "zero-duration", kind: .completed, at: date(50))
        ]))
        let query = DashboardQueryService(store: store)
        XCTAssertEqual(try query.snapshot(now: date(20), calendar: .current).outputTokenRate?.tokensPerSecond, 10)
        let snapshot = try query.snapshot(now: date(30), calendar: .current)
        XCTAssertEqual(snapshot.outputTokenRate?.tokensPerSecond, 45)
        XCTAssertEqual(try query.snapshot(now: date(100), calendar: .current).outputTokenRate, snapshot.outputTokenRate)
        let task = try XCTUnwrap(snapshot.workspaceUsage.allTime.entries.first?.conversations.first)
        XCTAssertEqual(task.tokens, 10_900)
        XCTAssertEqual(try XCTUnwrap(task.averageOutputTokensPerSecond), 1_000.0 / 30, accuracy: 0.0001)
        XCTAssertEqual(task.replies.map(\.averageOutputTokensPerSecond), [45, 10])
        let incompleteTask = try XCTUnwrap(query.snapshot(now: date(100), calendar: .current).workspaceUsage.allTime.entries.first?.conversations.first)
        XCTAssertNil(incompleteTask.averageOutputTokensPerSecond)
        XCTAssertNil(try query.snapshot(now: date(-1), calendar: .current).outputTokenRate)
    }

    func testLatestOutputRateIncludesSubagentsAndMultipleWorkspacesOnce() throws {
        let store = try makeStore()
        let date = { Date(timeIntervalSince1970: $0) }
        try store.commit(batch(events: [
            usage("parent-a", at: date(20), total: 100, threadID: "parent", turnID: "turn"),
            usage("parent-b", at: date(30), total: 0, usage: .init(
                uncachedInput: 1_000, cachedInput: 2_000, visibleOutput: 80, reasoning: 120
            ), project: .init(id: "other", name: "Other"), threadID: "parent", turnID: "turn"),
            usage("child", at: date(25), total: 0, usage: .init(
                uncachedInput: 2_000, cachedInput: 3_000, visibleOutput: 100, reasoning: 300
            ), threadID: "child", turnID: "child-turn")
        ], quotas: [], stateEvents: [
            lifecycle("parent-start", threadID: "parent", turnID: "turn", kind: .started, at: date(0)),
            lifecycle("child-start", threadID: "child", turnID: "child-turn", kind: .started, at: date(10)),
            lifecycle("child-end", threadID: "child", turnID: "child-turn", kind: .completed, at: date(25)),
            lifecycle("parent-end", threadID: "parent", turnID: "turn", kind: .completed, at: date(30))
        ], sessions: [
            session(threadID: "parent", updatedAtMilliseconds: 30_000),
            session(threadID: "child", createdAtMilliseconds: 10_000, updatedAtMilliseconds: 25_000)
        ]))
        let rate = try XCTUnwrap(DashboardQueryService(store: store).snapshot(
            now: date(100), calendar: .current,
            metadata: .init(
                parentThreadIDsByChildThreadID: ["child": "parent"]
            )
        ).outputTokenRate)
        XCTAssertEqual(rate.outputTokens, 600)
        XCTAssertEqual(rate.durationMilliseconds, 30_000)
        XCTAssertEqual(rate.tokensPerSecond, 20)
    }

    func testOutputRateHandlesInputOnlyAndReasoningOnlyReplies() throws {
        let store = try makeStore()
        let date = { Date(timeIntervalSince1970: $0) }
        try store.commit(batch(events: [
            usage("input", at: date(10), total: 10_000, turnID: "input"),
            usage("reasoning", at: date(20), total: 0, usage: .init(
                uncachedInput: 1_000, cachedInput: 2_000, visibleOutput: 0, reasoning: 50
            ), turnID: "reasoning"),
            usage("unattributed", at: date(30), total: 1_000)
        ], quotas: [], stateEvents: [
            lifecycle("input-start", threadID: "thread-1", turnID: "input", kind: .started, at: date(0)),
            lifecycle("input-end", threadID: "thread-1", turnID: "input", kind: .completed, at: date(10)),
            lifecycle("reasoning-start", threadID: "thread-1", turnID: "reasoning", kind: .started, at: date(10)),
            lifecycle("reasoning-end", threadID: "thread-1", turnID: "reasoning", kind: .completed, at: date(20))
        ]))
        let query = DashboardQueryService(store: store)
        let inputOnly = try query.snapshot(now: date(10), calendar: UsageCalendar.utc)
        XCTAssertEqual(inputOnly.outputTokenRate?.tokensPerSecond, 0)
        XCTAssertEqual(inputOnly.workspaceUsage.allTime.entries.first?.conversations.first?.averageOutputTokensPerSecond, 0)

        let snapshot = try query.snapshot(now: date(20), calendar: UsageCalendar.utc)
        XCTAssertEqual(snapshot.outputTokenRate?.outputTokens, 50)
        XCTAssertEqual(snapshot.outputTokenRate?.tokensPerSecond, 5)
        let task = try XCTUnwrap(snapshot.workspaceUsage.allTime.entries.first?.conversations.first)
        XCTAssertEqual(task.replies.map(\.averageOutputTokensPerSecond), [5, 0])
        XCTAssertEqual(task.averageOutputTokensPerSecond, 2.5)

        let incomplete = try query.snapshot(now: date(30), calendar: UsageCalendar.utc)
        let incompleteTask = try XCTUnwrap(incomplete.workspaceUsage.allTime.entries.first?.conversations.first)
        XCTAssertNil(incompleteTask.averageOutputTokensPerSecond)
    }

    func testQuotaEstimateMatchesIntervalsAndDeduplicatesObservations() throws {
        let events = [quotaSample(1, 0.8), quotaSample(2, 0.8), quotaSample(3, 0.78),
                      quotaSample(3, 0.78, id: "duplicate"), quotaSample(4, 0.77)]
        let stats = try XCTUnwrap(DailyQuotaCalculator.calculate(
            events: events.reversed(),
            tokens: [(1_000, 999), (2_000, 100), (3_000, 300), (4_000, 200), (5_000, 999)],
            calendar: UsageCalendar.utc
        ).days.values.first)
        XCTAssertEqual(stats.changes.count, 2)
        XCTAssertEqual(stats.consumedPercentagePoints, 3, accuracy: 0.00001)
        XCTAssertEqual(stats.matchedTokens, 600)
        XCTAssertEqual(try XCTUnwrap(stats.tokensPerPercent), 200, accuracy: 0.00001)
    }

    func testQuotaEstimateDoesNotBridgeResetRecoveryDayOrConflicts() {
        let scenarios = [
            [quotaSample(1, 0.8), quotaSample(2, 0.7, reset: 300_000)],
            [quotaSample(1, 0.8), quotaSample(2, 0.9)],
            [quotaSample(1, 0.8), quotaSample(86_401, 0.7)],
            [quotaSample(1, 0.8), quotaSample(2, 0.7), quotaSample(2, 0.6, id: "conflict"), quotaSample(3, 0.5)],
            [quotaSample(1, 0.8), quotaSample(2, 0.7, reset: 2)],
            [quotaSample(1, 0.8), quotaSample(2, 0.8)]
        ]
        for events in scenarios {
            let stats = DailyQuotaCalculator.calculate(
                events: events, tokens: [(2_000, 100), (3_000, 100), (86_401_000, 100)],
                calendar: UsageCalendar.utc
            )
            XCTAssertTrue(stats.days.values.allSatisfy { $0.tokensPerPercent == nil })
        }
    }

    func testQuotaResetJitterPreservesConsumptionAndFlatIntervalTokens() throws {
        let events = [quotaSample(1, 0.8), quotaSample(2, 0.8, reset: 200_001),
                      quotaSample(3, 0.78, reset: 199_999), quotaSample(4, 0.77, reset: 200_009)]
        let stats = try XCTUnwrap(DailyQuotaCalculator.calculate(
            events: events, tokens: [(2_000, 100), (3_000, 300), (4_000, 200)],
            calendar: UsageCalendar.utc
        ).days.values.first)
        XCTAssertEqual(stats.changes.map(\.reason), ["额度消耗", "额度消耗"])
        XCTAssertEqual(stats.consumedPercentagePoints, 3, accuracy: 0.00001)
        XCTAssertEqual(try XCTUnwrap(stats.tokensPerPercent), 200, accuracy: 0.00001)
    }

    func testQuotaResetToleranceDoesNotDriftOrBridgeAnExpiredWindow() throws {
        let events = [quotaSample(1, 0.8), quotaSample(2, 0.79, reset: 200_060),
                      quotaSample(3, 0.78, reset: 200_061)]
        let stats = try XCTUnwrap(DailyQuotaCalculator.calculate(
            events: events, tokens: [(2_000, 100), (3_000, 900)], calendar: UsageCalendar.utc
        ).days.values.first)
        XCTAssertEqual(stats.changes.map(\.reason), ["额度消耗", "重置时间变化"])
        XCTAssertEqual(stats.matchedTokens, 100)
        let expired = DailyQuotaCalculator.calculate(
            events: [quotaSample(1, 0.8, reset: 2), quotaSample(3, 0.7, reset: 4)],
            tokens: [(3_000, 100)], calendar: UsageCalendar.utc
        )
        XCTAssertNil(expired.days.values.first?.tokensPerPercent)
    }

    func testQuotaChangesSkipFlatObservationsAcrossResetUntilNextValueChange() throws {
        let events = [quotaSample(1, 0.8), quotaSample(2, 0.8),
                      quotaSample(3, 0.8, reset: 300_000),
                      quotaSample(4, 0.8, reset: 300_000),
                      quotaSample(5, 0.7, reset: 300_000)]
        let stats = try XCTUnwrap(DailyQuotaCalculator.calculate(
            events: events, tokens: [(5_000, 100)], calendar: UsageCalendar.utc
        ).days.values.first)
        XCTAssertEqual(stats.changes.map(\.observedAt), [Date(timeIntervalSince1970: 5)])
        XCTAssertEqual(stats.changes.map(\.reason), ["额度消耗"])
    }

    func testStoredQuotaHistoryKeepsAllObservationsWhileLatestStaysLatest() throws {
        let store = try makeStore()
        let events = [quotaSample(1, 0.8), quotaSample(2, 0.7)]
        try store.commit(batch(events: [], quotas: events))
        try store.commit(batch(events: [], quotas: events))
        XCTAssertEqual(try store.quotaHistory().count, 2)
        XCTAssertEqual(try store.latestQuotas().first?.observation.remaining, 0.7)
    }

    func testDailySnapshotIncludesQuotaOnlyDaysAndExcludesFutureObservations() throws {
        let store = try makeStore()
        try store.commit(batch(events: [
            usage("matched", at: Date(timeIntervalSince1970: 2), total: 200)
        ], quotas: [quotaSample(1, 0.8), quotaSample(2, 0.78), quotaSample(86_401, 0.7), quotaSample(86_403, 0.6)]))
        let snapshot = try DashboardQueryService(store: store).snapshot(
            now: Date(timeIntervalSince1970: 86_402), calendar: UsageCalendar.utc
        )
        let first = try XCTUnwrap(snapshot.dailyUsage.first { $0.id == "1970-01-01" })
        XCTAssertEqual(try XCTUnwrap(first.quotaStatistics?.tokensPerPercent), 100, accuracy: 0.00001)
        let second = try XCTUnwrap(snapshot.dailyUsage.first { $0.id == "1970-01-02" })
        XCTAssertEqual(second.total, 0)
        XCTAssertEqual(second.quotaStatistics?.changes.count, 1)
        XCTAssertNil(second.quotaStatistics?.tokensPerPercent)
    }

    func testObservedQuotaConsumptionUsesEachDashboardRangeWithoutTokenSamples() throws {
        let utc = UsageCalendar.utc
        var local = utc
        local.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let midnight = try XCTUnwrap(utc.date(from: DateComponents(year: 2026, month: 11, day: 25)))
        let t = Int64(midnight.timeIntervalSince1970)
        let day: Int64 = 86_400
        let localMidnight = t - 8 * 3_600
        let subscriptionStart = try XCTUnwrap(local.date(byAdding: .month, value: -1,
            to: Date(timeIntervalSince1970: Double(localMidnight))))
        let store = try makeStore()
        try store.commit(batch(events: [], quotas: [
            quotaSample(t - 31 * day, 0.9, reset: t - 30 * day),
            quotaSample(t - 31 * day + 1, 0.6, reset: t - 30 * day),
            quotaSample(t - 8 * day, 1, reset: t - 7 * day),
            quotaSample(t - 8 * day + 1, 0.8, reset: t - 7 * day),
            quotaSample(t - 2 * day, 0.9, reset: t + day),
            quotaSample(t - 2 * day + 1, 0.1, reset: t + day),
            quotaSample(localMidnight - 1, 0.9, reset: t + day),
            quotaSample(localMidnight, 0.8, reset: t + day),
            quotaSample(t, 0.75, reset: t + day),
            quotaSample(t, 0.75, reset: t + day, id: "duplicate"),
            quotaSample(t + 1, 0, reset: t + day)
        ]))
        let snapshot = try DashboardQueryService(store: store).snapshot(
            now: midnight, calendar: local, usageCalendar: utc, firstSubscriptionDate: subscriptionStart
        )
        let periods = Dictionary(uniqueKeysWithValues: snapshot.periods.map { ($0.id, $0.quotaConsumption.formatted) })
        XCTAssertEqual(periods, ["today": "15%", "sevenDays": "95%", "thirtyDays": "115%",
                                 "subscriptionCycle": "15%", "allTime": "145%"])
        XCTAssertEqual(snapshot.dailyUsage.last?.quotaConsumption.formatted, "5%")
        XCTAssertNil(snapshot.dailyUsage.last?.quotaStatistics?.tokensPerPercent)
        XCTAssertEqual(snapshot.subscriptionCycleUsage.map(\.quotaConsumption.formatted), ["130%", "15%"])
        XCTAssertEqual(QuotaConsumption.total(in: TrendRange.sevenDays.select(from: snapshot.dailyUsage)).formatted, "95%")
        XCTAssertEqual(QuotaConsumption.total(in: TrendRange.thirtyDays.select(from: snapshot.dailyUsage)).formatted, "115%")
        let weeks = UsageCalendarModel(usage: snapshot.dailyUsage, calendar: utc, today: midnight).weeks(for: midnight)
        XCTAssertEqual(weeks.first(where: \.isCurrentWeek)?.usage.quotaConsumption.formatted, "95%")
    }

    func testQuotaConsumptionDistinguishesMissingAndFlatIntervalsAndBreaksAtGaps() {
        let history = DailyQuotaCalculator.calculate(events: [
            quotaSample(1, 0.9), quotaSample(2, 0.9), quotaSample(3, 0.75),
            quotaSample(4, 0.5), quotaSample(4, 0.4, id: "conflict"),
            quotaSample(5, 0.2), quotaSample(6, 0.1, reset: 6),
            quotaSample(7, 0.05), quotaSample(8, 0.01, reset: 300_000),
            quotaSample(9, 0.005, reset: 300_000),
            quotaSample(10, 0.002, reset: 300_000, plan: "pro"),
            quotaSample(300_001, 0.9, reset: 300_024),
            quotaSample(300_002, 0.8, reset: 300_024, id: "a-live"),
            quotaSample(300_002, 0.8, reset: 300_002, id: "b-expired")
        ], tokens: [], calendar: UsageCalendar.utc).consumption
        let date = { Date(timeIntervalSince1970: $0) }
        XCTAssertNil(history.total(before: date(2)).percentagePoints)
        XCTAssertEqual(history.total(from: date(2), before: date(3)).formatted, "0%")
        XCTAssertNil(history.total(from: date(4), before: date(9)).percentagePoints)
        XCTAssertEqual(history.total().formatted, "15.5%")
        XCTAssertEqual(history.total(from: date(10)).formatted, "—")
    }

    func testMenuBarQuotaConsumptionMatchesLocalTodayAndRolling168HourChart() throws {
        let day: Int64 = 86_400
        let start: Int64 = 10 * 3_600
        let end = start + 7 * day
        let store = try makeStore()
        try store.commit(batch(events: [], quotas: [
            quotaSample(start - 2, 1, reset: start + 4 * day),
            quotaSample(start - 1, 0.85, reset: start + 4 * day),
            quotaSample(start, 0.65, reset: start + 4 * day),
            quotaSample(start + 2 * day, 0.55, reset: start + 4 * day),
            quotaSample(end - 2, 0.8, reset: end + day),
            quotaSample(end, 0.65, reset: end + day),
            quotaSample(end + 1, 0, reset: end + day)
        ]))
        let snapshot = try DashboardQueryService(store: store).snapshot(
            now: Date(timeIntervalSince1970: Double(end)), calendar: UsageCalendar.utc
        )
        XCTAssertEqual(snapshot.quotaHistory.start, Date(timeIntervalSince1970: Double(start)))
        XCTAssertEqual(MenuBarQuotaRange.today.consumption(in: snapshot).formatted, "15%")
        XCTAssertEqual(MenuBarQuotaRange.sevenDays.consumption(in: snapshot).formatted, "45%")
        XCTAssertEqual(snapshot.periods.first { $0.id == "sevenDays" }?.quotaConsumption.formatted, "25%")
        XCTAssertEqual(MenuBarQuotaRange.sevenDays.consumption(in: .empty(updatedText: "")).formatted, "—")
    }

    func testQuotaHistoryRetainsSevenDaysAcrossExpiredCycles() {
        let history = QuotaHistorySnapshot.make(events: [
            quotaSample(99, 0.9), quotaSample(100, 0.8, reset: 200),
            quotaSample(150, 0.2, reset: 200), quotaSample(201, 0.95, reset: 700_000),
            quotaSample(604_900, 0.6, reset: 700_000), quotaSample(604_901, 0.5, reset: 700_000)
        ], now: Date(timeIntervalSince1970: 604_900))
        XCTAssertEqual(history.start, Date(timeIntervalSince1970: 100))
        XCTAssertEqual(history.points.map(\.remaining), [0.8, 0.2, 0.95, 0.6])
        XCTAssertEqual(history.points.map(\.segment), [0, 0, 1, 1])
        XCTAssertEqual(history.bridges.map { [$0.start.remaining, $0.end.remaining] }, [[0.2, 0.95]])
    }

    func testQuotaHistorySkipsFlatObservationsAndKeepsRecovery() {
        let history = QuotaHistorySnapshot.make(events: [
            quotaSample(1, 0.8), quotaSample(2, 0.8), quotaSample(3, 0.8),
            quotaSample(3, 0.8, reset: 200_001, id: "duplicate"),
            quotaSample(4, 0.7), quotaSample(5, 0.9), quotaSample(6, 0.6)
        ], now: Date(timeIntervalSince1970: 10))
        XCTAssertEqual(history.points.map(\.remaining), [0.8, 0.7, 0.9, 0.6])
        XCTAssertEqual(history.points.map { $0.observedAt.timeIntervalSince1970 }, [1, 4, 5, 6])
    }

    func testQuotaHistoryBreaksAtConflictsAndInvalidObservations() {
        let history = QuotaHistorySnapshot.make(events: [
            quotaSample(1, 0.8), quotaSample(2, 0.7), quotaSample(2, 0.6, id: "conflict"),
            quotaSample(3, 0.5), quotaSample(4, 0.4, reset: 4), quotaSample(5, 0.3)
        ], now: Date(timeIntervalSince1970: 10))
        XCTAssertEqual(history.points.map(\.remaining), [0.8, 0.5, 0.3])
        XCTAssertEqual(history.points.map(\.segment), [0, 1, 2])
        XCTAssertEqual(history.bridges.map { [$0.start.remaining, $0.end.remaining] }, [[0.8, 0.5], [0.5, 0.3]])
        XCTAssertTrue(QuotaHistorySnapshot.make(events: [], now: .now).points.isEmpty)
    }

    func testQuotaHistoryTodayUsesClientCalendarAndExcludesCrossDayBridge() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 9, day: 29, hour: 12)))
        let dayStart = calendar.startOfDay(for: now)
        let history = QuotaHistorySnapshot(
            start: dayStart.addingTimeInterval(-86_400), end: now.addingTimeInterval(-60),
            points: [
                .init(id: "yesterday", observedAt: dayStart.addingTimeInterval(-60), remaining: 0.9, segment: 0),
                .init(id: "today-start", observedAt: dayStart.addingTimeInterval(60), remaining: 0.8, segment: 1),
                .init(id: "today-later", observedAt: dayStart.addingTimeInterval(120), remaining: 0.7, segment: 2),
                .init(id: "future", observedAt: now.addingTimeInterval(60), remaining: 0.6, segment: 3)
            ]
        )

        let today = history.today(in: calendar, now: now)
        XCTAssertEqual(today.start, dayStart)
        XCTAssertEqual(today.end, now)
        XCTAssertEqual(today.points.map(\.id), ["today-start", "today-later"])
        XCTAssertEqual(today.chartDomain.lowerBound, dayStart.addingTimeInterval(60))
        XCTAssertEqual(history.chartDomain.lowerBound, dayStart.addingTimeInterval(-60))
        XCTAssertEqual(today.bridges.map(\.id), ["today-start-today-later"])
        XCTAssertTrue(history.today(in: calendar, now: dayStart.addingTimeInterval(30)).points.isEmpty)
    }

    func testQuotaHistoryMatchesTokenDeltasAtObservationsAndRestartsAtReset() throws {
        let store = try makeStore()
        try store.commit(batch(events: [
            usage("before", at: Date(timeIntervalSince1970: 9), total: 100),
            usage("first-cycle-a", at: Date(timeIntervalSince1970: 11), total: 10),
            usage("first-cycle-b", at: Date(timeIntervalSince1970: 12), total: 20),
            usage("first-cycle-jitter", at: Date(timeIntervalSince1970: 13), total: 5),
            usage("between", at: Date(timeIntervalSince1970: 15), total: 30),
            usage("second-cycle-a", at: Date(timeIntervalSince1970: 22), total: 40),
            usage("second-cycle-b", at: Date(timeIntervalSince1970: 23), total: 50)
        ], quotas: [
            quotaSample(10, 0.9, reset: 20), quotaSample(12, 0.8, reset: 20),
            quotaSample(13, 0.75, reset: 40),
            quotaSample(21, 0.95, reset: 50), quotaSample(23, 0.9, reset: 50)
        ]))
        let history = QuotaHistorySnapshot.make(
            events: try store.quotaHistory(), usageRows: try store.usageEvents(),
            now: Date(timeIntervalSince1970: 30)
        )
        XCTAssertEqual(history.points.map(\.tokens), [0, 30, 35, 0, 90])
        XCTAssertEqual(history.points.map(\.cycle), [0, 0, 0, 1, 1])
        XCTAssertEqual(history.points.map(\.segment), [0, 0, 0, 1, 1])
    }

    func testQuotaHistorySkipsFlatTokenGrowthUntilNextQuotaChange() throws {
        let store = try makeStore()
        try store.commit(batch(events: [
            usage("flat-a", at: Date(timeIntervalSince1970: 11), total: 10),
            usage("flat-b", at: Date(timeIntervalSince1970: 13), total: 20)
        ], quotas: [
            quotaSample(10, 0.9), quotaSample(12, 0.9), quotaSample(13, 0.9),
            quotaSample(14, 0.9), quotaSample(15, 0.9), quotaSample(16, 0.8)
        ]))
        let history = QuotaHistorySnapshot.make(
            events: try store.quotaHistory(), usageRows: try store.usageEvents(),
            now: Date(timeIntervalSince1970: 20)
        )
        XCTAssertEqual(history.points.map(\.observedAt), [10, 16].map { Date(timeIntervalSince1970: Double($0)) })
        XCTAssertEqual(history.points.map(\.tokens), [0, 30])
        XCTAssertEqual(history.changeFromPrevious(at: 1)?.tokenIncrease, 30)
    }

    func testQuotaHistoryIgnoresInferredPlanJitterWithinOneResetWindow() throws {
        func sample(_ seconds: Int64, _ remaining: Double, planRaw: String?, id: String) -> StoredQuotaEvent {
            StoredQuotaEvent(
                fingerprint: id, threadID: "test-thread",
                observation: QuotaObservation(
                    kind: .weekly, observedAtMilliseconds: seconds * 1_000,
                    windowMinutes: 10_080, remaining: remaining,
                    resetsAtMilliseconds: 200_000_000,
                    plan: PlanResolver.resolve(rawValue: planRaw)
                ), sourceKind: .cli
            )
        }
        let store = try makeStore()
        try store.commit(batch(events: [
            usage("first", at: Date(timeIntervalSince1970: 11), total: 10),
            usage("second", at: Date(timeIntervalSince1970: 13), total: 20),
            usage("third", at: Date(timeIntervalSince1970: 15), total: 30)
        ], quotas: [
            sample(10, 0.20, planRaw: "prolite", id: "start"),
            sample(12, 0.19, planRaw: "prolite", id: "lower"),
            sample(13, 0.18, planRaw: nil, id: "inferred-duplicate"),
            sample(13, 0.18, planRaw: "prolite", id: "explicit-duplicate"),
            sample(14, 0.18, planRaw: nil, id: "inferred-alone"),
            sample(15, 0.18, planRaw: "prolite", id: "explicit-again"),
            sample(16, 0.17, planRaw: "prolite", id: "last")
        ]))
        let history = QuotaHistorySnapshot.make(
            events: try store.quotaHistory(), usageRows: try store.usageEvents(),
            now: Date(timeIntervalSince1970: 20)
        )
        XCTAssertEqual(history.points.map(\.remaining), [0.20, 0.19, 0.18, 0.17])
        XCTAssertEqual(history.points.map(\.tokens), [0, 10, 30, 60])
        XCTAssertEqual(history.points.map(\.cycle), [0, 0, 0, 0])
    }

    func testQuotaHistoryNodeChangeUsesPreviousVisiblePointWithinCycle() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 9, day: 29, hour: 12)))
        let dayStart = calendar.startOfDay(for: now)
        let history = QuotaHistorySnapshot(start: dayStart.addingTimeInterval(-86_400), end: now, points: [
            .init(id: "yesterday", observedAt: dayStart.addingTimeInterval(-60), remaining: 0.9, segment: 0, cycle: 0, tokens: 0),
            .init(id: "drop", observedAt: dayStart.addingTimeInterval(60), remaining: 0.8, segment: 0, cycle: 0, tokens: 100),
            .init(id: "rebound", observedAt: dayStart.addingTimeInterval(120), remaining: 0.85, segment: 0, cycle: 0, tokens: 120),
            .init(id: "reset", observedAt: dayStart.addingTimeInterval(180), remaining: 0.95, segment: 1, cycle: 1, tokens: 0),
            .init(id: "next", observedAt: dayStart.addingTimeInterval(240), remaining: 0.9, segment: 1, cycle: 1, tokens: 10)
        ])

        XCTAssertNil(history.changeFromPrevious(at: 0))
        XCTAssertEqual(history.changeFromPrevious(at: 1)?.quotaDecreasePercentagePoints ?? 0, 10, accuracy: 0.001)
        XCTAssertEqual(history.changeFromPrevious(at: 1)?.tokenIncrease, 100)
        XCTAssertEqual(history.changeFromPrevious(at: 2)?.quotaDecreasePercentagePoints ?? 0, -5, accuracy: 0.001)
        XCTAssertNil(history.changeFromPrevious(at: 3))
        XCTAssertEqual(history.changeFromPrevious(at: 4)?.tokenIncrease, 10)
        XCTAssertNil(history.today(in: calendar, now: now).changeFromPrevious(at: 0))
    }

    private func quotaSample(_ seconds: Int64, _ remaining: Double, reset: Int64 = 200_000,
                             id: String? = nil, plan: String = "plus") -> StoredQuotaEvent {
        StoredQuotaEvent(
            fingerprint: id ?? "quota-\(seconds)", threadID: "test-thread",
            observation: QuotaObservation(kind: .weekly, observedAtMilliseconds: seconds * 1_000,
                windowMinutes: 10_080, remaining: remaining, resetsAtMilliseconds: reset * 1_000,
                plan: PlanResolver.resolve(rawValue: plan)), sourceKind: .cli
        )
    }

    func testSubscriptionCycleClampsMonthEndAnchorsWithoutDrifting() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let cases: [(first: DateComponents, expectedNext: DateComponents)] = [
            (
                DateComponents(year: 2025, month: 1, day: 31, hour: 9, minute: 30),
                DateComponents(year: 2025, month: 2, day: 28, hour: 9, minute: 30)
            ),
            (
                DateComponents(year: 2024, month: 1, day: 31, hour: 9, minute: 30),
                DateComponents(year: 2024, month: 2, day: 29, hour: 9, minute: 30)
            ),
            (
                DateComponents(year: 2026, month: 3, day: 31, hour: 9, minute: 30),
                DateComponents(year: 2026, month: 4, day: 30, hour: 9, minute: 30)
            )
        ]

        for testCase in cases {
            let firstSubscribedAt = try XCTUnwrap(calendar.date(from: testCase.first))
            let nextBoundary = try XCTUnwrap(calendar.date(from: testCase.expectedNext))
            let cycle = try XCTUnwrap(SubscriptionCycleCalculator.cycle(
                containing: nextBoundary.addingTimeInterval(-0.001),
                firstSubscribedAt: firstSubscribedAt,
                calendar: calendar
            ))

            XCTAssertEqual(cycle.start, firstSubscribedAt)
            XCTAssertEqual(cycle.end, nextBoundary)
        }
    }

    func testSubscriptionCycleUsesFirstSubscriptionTimeAsMonthlyAnchor() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let firstSubscribedAt = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 1, day: 31, hour: 9, minute: 30
        )))
        let marchStart = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 3, day: 31, hour: 9, minute: 30
        )))
        let beforeMarchStart = marchStart.addingTimeInterval(-0.001)

        let februaryCycle = try XCTUnwrap(SubscriptionCycleCalculator.cycle(
            containing: beforeMarchStart,
            firstSubscribedAt: firstSubscribedAt,
            calendar: calendar
        ))
        XCTAssertEqual(
            calendar.dateComponents([.year, .month, .day, .hour, .minute], from: februaryCycle.start),
            DateComponents(year: 2026, month: 2, day: 28, hour: 9, minute: 30)
        )
        XCTAssertEqual(februaryCycle.end, marchStart)

        let marchCycle = try XCTUnwrap(SubscriptionCycleCalculator.cycle(
            containing: marchStart,
            firstSubscribedAt: firstSubscribedAt,
            calendar: calendar
        ))
        XCTAssertEqual(marchCycle.start, marchStart)
        XCTAssertEqual(
            calendar.dateComponents([.year, .month, .day, .hour, .minute], from: marchCycle.end),
            DateComponents(year: 2026, month: 4, day: 30, hour: 9, minute: 30)
        )
        XCTAssertNil(SubscriptionCycleCalculator.cycle(
            containing: firstSubscribedAt.addingTimeInterval(-1),
            firstSubscribedAt: firstSubscribedAt,
            calendar: calendar
        ))
    }

    func testSnapshotAddsCurrentSubscriptionCycleUsageWithoutReplacingStandardPeriods() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let firstSubscribedAt = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 5, day: 10, hour: 8, minute: 30
        )))
        let cycleStart = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 8, day: 10, hour: 8, minute: 30
        )))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 8, day: 19, hour: 12
        )))
        let store = try makeStore()
        try store.commit(batch(
            events: [
                usage(
                    "before-cycle",
                    at: cycleStart.addingTimeInterval(-0.001),
                    total: 90,
                    model: "before-cycle-model"
                ),
                usage(
                    "cycle-start",
                    at: cycleStart,
                    total: 100,
                    model: "gpt-5.6-sol"
                ),
                usage(
                    "cycle-latest",
                    at: now,
                    total: 20,
                    model: "codex-auto-review"
                )
            ],
            quotas: []
        ))

        let snapshot = try DashboardQueryService(store: store).snapshot(
            now: now,
            calendar: calendar,
            firstSubscriptionDate: firstSubscribedAt
        )

        XCTAssertEqual(
            snapshot.periods.map(\.id),
            ["today", "sevenDays", "thirtyDays", "subscriptionCycle", "allTime"]
        )
        XCTAssertEqual(snapshot.periods.first { $0.id == "subscriptionCycle" }?.title, "当前订阅周期")
        XCTAssertEqual(snapshot.periods.first { $0.id == "subscriptionCycle" }?.total, 120)
        XCTAssertEqual(snapshot.subscriptionCycle?.start, cycleStart)
        XCTAssertEqual(
            snapshot.subscriptionCycle?.end,
            calendar.date(byAdding: .month, value: 4, to: firstSubscribedAt)
        )
        XCTAssertEqual(
            snapshot.modelUsage.subscriptionCycle.entries.map(\.model),
            ["gpt-5.6-sol", "codex-auto-review"]
        )
        XCTAssertEqual(snapshot.modelUsage.subscriptionCycle.totalTokens, 120)
    }

    func testPeriodWorktimeClipsEveryRangeAndDeduplicatesReplies() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        func date(_ month: Int, _ day: Int, _ hour: Int = 0) throws -> Date {
            try XCTUnwrap(calendar.date(from: DateComponents(
                year: 2026, month: month, day: day, hour: hour
            )))
        }
        let now = try date(8, 19, 12)
        let start = try date(7, 1)
        let subscriptionStart = try date(8, 10, 9)
        let store = try makeStore()
        try store.commit(batch(
            events: [
                usage("closed", at: now.addingTimeInterval(-60), total: 10,
                      threadID: "parent", turnID: "closed"),
                usage("active", at: now.addingTimeInterval(-20), total: 10,
                      threadID: "parent", turnID: "active"),
                usage("active-again", at: now.addingTimeInterval(-10), total: 10,
                      threadID: "parent", turnID: "active"),
                usage("child", at: now.addingTimeInterval(-10), total: 10,
                      threadID: "child", turnID: "child"),
                usage("stale", at: now.addingTimeInterval(-10), total: 10,
                      threadID: "stale", turnID: "stale")
            ],
            quotas: [],
            stateEvents: [
                lifecycle("start", threadID: "parent", turnID: "closed", kind: .started, at: start),
                lifecycle("end", threadID: "parent", turnID: "closed", kind: .completed,
                          at: now.addingTimeInterval(-60)),
                lifecycle("active", threadID: "parent", turnID: "active", kind: .started,
                          at: now.addingTimeInterval(-30)),
                lifecycle("no-usage-start", threadID: "no-usage", turnID: "closed", kind: .started,
                          at: now.addingTimeInterval(-120)),
                lifecycle("no-usage-end", threadID: "no-usage", turnID: "closed", kind: .completed,
                          at: now.addingTimeInterval(-60)),
                lifecycle("stale", threadID: "stale", turnID: "stale", kind: .started, at: start),
                lifecycle("child-start", threadID: "child", turnID: "child", kind: .started,
                          at: now.addingTimeInterval(-20)),
                lifecycle("child-end", threadID: "child", turnID: "child", kind: .completed,
                          at: now.addingTimeInterval(-10)),
                lifecycle("future", threadID: "future", turnID: "future", kind: .started,
                          at: now.addingTimeInterval(60))
            ],
            sessions: [
                session(threadID: "parent", updatedAtMilliseconds: Int64(now.timeIntervalSince1970 * 1_000),
                        activity: .running, activeTurnID: "active"),
                session(threadID: "child", createdAtMilliseconds:
                    Int64(now.addingTimeInterval(-25).timeIntervalSince1970 * 1_000),
                        updatedAtMilliseconds: Int64(now.timeIntervalSince1970 * 1_000))
            ]
        ))
        let snapshot = try DashboardQueryService(store: store).snapshot(
            now: now,
            calendar: calendar,
            firstSubscriptionDate: subscriptionStart,
            metadata: .init(
                parentThreadIDsByChildThreadID: ["child": "parent"]
            )
        )
        let expectedStarts: [String: Date] = [
            "today": try date(8, 19),
            "sevenDays": try date(8, 13),
            "thirtyDays": try date(7, 21),
            "subscriptionCycle": subscriptionStart,
            "allTime": start
        ]
        XCTAssertEqual(snapshot.periods.count, 5)
        for period in snapshot.periods {
            let lowerBound = try XCTUnwrap(expectedStarts[period.id])
            XCTAssertEqual(period.total, 50)
            XCTAssertEqual(period.aiWorktimeMilliseconds,
                           Int64(now.timeIntervalSince(lowerBound) * 1_000) - 30_000,
                           period.id)
        }
        let empty = try DashboardQueryService(store: makeStore()).snapshot(now: now, calendar: calendar)
        XCTAssertTrue(empty.periods.allSatisfy { $0.aiWorktimeMilliseconds == 0 })
    }

    func testWorkspaceUsageAggregatesAIWorktimeByRangeAndClampsLifecycle() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 8, day: 19, hour: 12
        )))
        let store = try makeStore()

        try store.commit(batch(
            events: [
                usage(
                    "recent-1", at: now.addingTimeInterval(-5_400),
                    total: 10, threadID: "work", turnID: "turn-1"
                ),
                usage(
                    "recent-2", at: now.addingTimeInterval(-900),
                    total: 10, threadID: "work", turnID: "turn-2"
                ),
                usage(
                    "recent-3", at: now.addingTimeInterval(-300),
                    total: 10, threadID: "work", turnID: "turn-3"
                ),
                usage(
                    "old", at: now.addingTimeInterval(-40 * 86_400),
                    total: 10, threadID: "work", turnID: "old-turn"
                )
            ],
            quotas: [],
            stateEvents: [
                lifecycle(
                    "recent-1-start", threadID: "work", turnID: "turn-1",
                    kind: .started, at: now.addingTimeInterval(-7_200)
                ),
                lifecycle(
                    "recent-1-end", threadID: "work", turnID: "turn-1",
                    kind: .completed, at: now.addingTimeInterval(-5_400)
                ),
                lifecycle(
                    "recent-2-start", threadID: "work", turnID: "turn-2",
                    kind: .started, at: now.addingTimeInterval(-2_700)
                ),
                lifecycle(
                    "recent-2-end", threadID: "work", turnID: "turn-2",
                    kind: .completed, at: now.addingTimeInterval(-900)
                ),
                lifecycle(
                    "recent-3-start", threadID: "work", turnID: "turn-3",
                    kind: .started, at: now.addingTimeInterval(-300)
                ),
                lifecycle(
                    "old-start", threadID: "work", turnID: "old-turn",
                    kind: .started, at: now.addingTimeInterval(-(40 * 86_400 + 1_200))
                ),
                lifecycle(
                    "old-end", threadID: "work", turnID: "old-turn",
                    kind: .completed, at: now.addingTimeInterval(-40 * 86_400)
                )
            ],
            sessions: [
                session(
                    threadID: "work",
                    updatedAtMilliseconds: Int64((now.timeIntervalSince1970 * 1_000).rounded()),
                    activity: .running,
                    activeTurnID: "turn-3"
                )
            ]
        ))

        let snapshot = try DashboardQueryService(store: store).snapshot(
            now: now,
            calendar: calendar
        )

        let rankings = [
            snapshot.workspaceUsage.today,
            snapshot.workspaceUsage.sevenDays,
            snapshot.workspaceUsage.thirtyDays,
            snapshot.workspaceUsage.allTime
        ]
        XCTAssertEqual(
            snapshot.periods.map(\.aiWorktimeMilliseconds),
            [3_900_000, 3_900_000, 3_900_000, 5_100_000]
        )
        XCTAssertEqual(
            rankings.map(\.totalAIWorktimeMilliseconds),
            [3_900_000, 3_900_000, 3_900_000, 5_100_000]
        )
        XCTAssertEqual(
            rankings.map { $0.entries.first?.aiWorktimeMilliseconds },
            [3_900_000, 3_900_000, 3_900_000, 5_100_000]
        )
        XCTAssertEqual(
            snapshot.workspaceUsage.today.todayTasks.map(\.aiWorktimeMilliseconds),
            [3_900_000]
        )
        XCTAssertEqual(
            snapshot.workspaceUsage.today.todayTasks.first?.conversation.replies
                .map(\.aiWorktimeMilliseconds)
                .reduce(0, +),
            3_900_000
        )
    }

    func testAllTimeWorktimeSumsSeparateLifecycleSegmentsWithoutCountingTheGap() throws {
        let now = Date(timeIntervalSince1970: 1_000)
        let store = try makeStore()
        try store.commit(batch(
            events: [
                usage(
                    "reply", at: now.addingTimeInterval(-10), total: 10,
                    threadID: "reused-thread", turnID: "reused-turn"
                )
            ],
            quotas: [],
            stateEvents: [
                lifecycle(
                    "first-start", threadID: "reused-thread", turnID: "reused-turn",
                    kind: .started, at: now.addingTimeInterval(-120)
                ),
                lifecycle(
                    "first-end", threadID: "reused-thread", turnID: "reused-turn",
                    kind: .completed, at: now.addingTimeInterval(-110)
                ),
                lifecycle(
                    "second-start", threadID: "reused-thread", turnID: "reused-turn",
                    kind: .started, at: now.addingTimeInterval(-30)
                ),
                lifecycle(
                    "second-end", threadID: "reused-thread", turnID: "reused-turn",
                    kind: .completed, at: now.addingTimeInterval(-10)
                )
            ]
        ))

        let ranking = try DashboardQueryService(store: store)
            .snapshot(now: now, calendar: .current)
            .workspaceUsage.allTime

        XCTAssertEqual(ranking.totalAIWorktimeMilliseconds, 30_000)
        XCTAssertEqual(ranking.entries.first?.aiWorktimeMilliseconds, 30_000)
    }

    func testAllTimeWorktimeOnlyExtendsUnfinishedLifecycleForTheActiveTurn() throws {
        let now = Date(timeIntervalSince1970: 2_000)
        let store = try makeStore()
        try store.commit(batch(
            events: [
                usage(
                    "stale", at: now.addingTimeInterval(-290), total: 10,
                    threadID: "stale-thread", turnID: "stale-turn"
                ),
                usage(
                    "active", at: now.addingTimeInterval(-20), total: 10,
                    threadID: "active-thread", turnID: "active-turn"
                )
            ],
            quotas: [],
            stateEvents: [
                lifecycle(
                    "stale-start", threadID: "stale-thread", turnID: "stale-turn",
                    kind: .started, at: now.addingTimeInterval(-300)
                ),
                lifecycle(
                    "active-start", threadID: "active-thread", turnID: "active-turn",
                    kind: .started, at: now.addingTimeInterval(-30)
                )
            ],
            sessions: [
                session(
                    threadID: "stale-thread",
                    updatedAtMilliseconds: Int64((now.addingTimeInterval(-290).timeIntervalSince1970 * 1_000).rounded())
                ),
                session(
                    threadID: "active-thread",
                    updatedAtMilliseconds: Int64((now.addingTimeInterval(-20).timeIntervalSince1970 * 1_000).rounded()),
                    activity: .running,
                    activeTurnID: "active-turn"
                )
            ]
        ))

        let service = DashboardQueryService(store: store)
        let ranking = try service.snapshot(now: now, calendar: .current).workspaceUsage.allTime
        XCTAssertEqual(ranking.totalAIWorktimeMilliseconds, 30_000)
        let later = try service.snapshot(now: now.addingTimeInterval(10), calendar: .current)
        XCTAssertEqual(later.workspaceUsage.allTime.totalAIWorktimeMilliseconds, 40_000)
        let replies = ranking.entries.flatMap(\.conversations).flatMap(\.replies)
        XCTAssertEqual(replies.first { $0.id == "stale-turn" }?.aiWorktimeMilliseconds, 0)
        XCTAssertEqual(replies.first { $0.id == "active-turn" }?.aiWorktimeMilliseconds, 30_000)
    }

    func testSnapshotGroupsUsageIntoAnchoredSubscriptionCycleTrend() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let firstSubscribedAt = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 1, day: 31, hour: 9, minute: 30
        )))
        let februaryBoundary = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 2, day: 28, hour: 9, minute: 30
        )))
        let marchBoundary = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 3, day: 31, hour: 9, minute: 30
        )))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 4, day: 15, hour: 12
        )))
        let store = try makeStore()
        try store.commit(batch(
            events: [
                usage("before-subscription", at: firstSubscribedAt.addingTimeInterval(-1), total: 90),
                usage("first-cycle", at: firstSubscribedAt, total: 100),
                usage("second-cycle-boundary", at: februaryBoundary, total: 200),
                usage("second-cycle-latest", at: marchBoundary.addingTimeInterval(-1), total: 300),
                usage("third-cycle-boundary", at: marchBoundary, total: 400),
                usage("third-cycle-current", at: now, total: 500),
                usage("future", at: now.addingTimeInterval(1), total: 600)
            ],
            quotas: []
        ))

        let snapshot = try DashboardQueryService(store: store).snapshot(
            now: now,
            calendar: calendar,
            firstSubscriptionDate: firstSubscribedAt
        )

        XCTAssertEqual(
            snapshot.subscriptionCycleUsage.map(\.id),
            ["2026-01-31T09:30", "2026-02-28T09:30", "2026-03-31T09:30"]
        )
        XCTAssertEqual(
            snapshot.subscriptionCycleUsage.map(\.day),
            ["1/31–2/28", "2/28–3/31", "3/31–4/30"]
        )
        XCTAssertEqual(snapshot.subscriptionCycleUsage.map(\.total), [100, 500, 900])
    }

    func testSubscriptionCycleTrendIncludesGPT55ReferencePricedModels() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let firstSubscribedAt = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 7, day: 1, hour: 9
        )))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 7, day: 15, hour: 12
        )))
        let store = try makeStore()
        try store.commit(batch(events: [
            usage(
                "sol-cycle-cost",
                at: firstSubscribedAt.addingTimeInterval(60),
                total: 10_000_000,
                usage: .init(
                    uncachedInput: 1_000_000,
                    cachedInput: 2_000_000,
                    visibleOutput: 3_000_000,
                    reasoning: 4_000_000
                ),
                model: "gpt-5.6-sol"
            ),
            usage(
                "terra-cycle-cost",
                at: firstSubscribedAt.addingTimeInterval(120),
                total: 4_000_000,
                usage: .init(
                    uncachedInput: 1_000_000,
                    cachedInput: 1_000_000,
                    visibleOutput: 1_000_000,
                    reasoning: 1_000_000
                ),
                model: "gpt-5.6-terra"
            ),
            usage(
                "unpriced-cycle-cost",
                at: firstSubscribedAt.addingTimeInterval(180),
                total: 100,
                model: "codex-auto-review"
            )
        ], quotas: []))

        let cycle = try XCTUnwrap(
            DashboardQueryService(store: store).snapshot(
                now: now,
                calendar: calendar,
                firstSubscriptionDate: firstSubscribedAt
            ).subscriptionCycleUsage.first
        )

        XCTAssertEqual(try XCTUnwrap(cycle.estimatedCostUSD), 242.2005, accuracy: 0.000_001)
        XCTAssertEqual(cycle.unpricedModelCount, 0)
        XCTAssertEqual(cycle.referencePricedModelCount, 1)
        XCTAssertEqual(cycle.modelEntries.count, 3)
        XCTAssertEqual(cycle.modelEntries.reduce(0) { $0 + $1.totalTokens }, cycle.total)
        XCTAssertEqual(cycle.modelEntries.reduce(0) { $0 + ($1.estimatedCostUSD ?? 0) },
                       try XCTUnwrap(cycle.estimatedCostUSD), accuracy: 0.000_001)
        XCTAssertEqual(cycle.modelEntries.first?.model, "gpt-5.6-sol")
    }

    func testModelTrendSeriesKeepsDatesAndFillsMissingModelDaysWithZero() throws {
        let entry = ModelUsageEntry(model: "gpt-5.6-sol", totalTokens: 100,
                                    uncachedInputTokens: 40, cachedInputTokens: 30,
                                    visibleOutputTokens: 20, reasoningTokens: 10,
                                    share: 1, estimatedCostUSD: 0.000772)
        let days = [
            DailyUsage(id: "2026-07-11", day: "7/11", total: 100, modelEntries: [entry]),
            DailyUsage(id: "2026-07-12", day: "7/12", total: 0)
        ]
        let series = UsageTrendSeries.make(from: days)
        XCTAssertEqual(series.map(\.id), ["total", "model:gpt-5.6-sol"])
        let model = try XCTUnwrap(series.last)
        XCTAssertEqual(model.points.map(\.id), days.map(\.id))
        XCTAssertEqual(model.points.map(\.total), [100, 0])
        XCTAssertEqual(model.points[0].uncachedInput, 40)
        XCTAssertEqual(model.points[0].cachedInput, 30)
        XCTAssertEqual(model.points[0].output, 20)
        XCTAssertEqual(model.points[0].reasoning, 10)
        XCTAssertEqual(model.points[0].estimatedCostUSD, entry.estimatedCostUSD)
        XCTAssertEqual(model.points[1].estimatedCostUSD, 0)
        XCTAssertTrue(model.points.allSatisfy { $0.modelEntries.isEmpty })
        XCTAssertEqual(UsageTrendSeries.make(from: []).count, 1)
    }

    func testTrendHoverChoosesNearestDateThenHighestVisiblePoint() {
        let targets = [
            UsageTrendHitTarget(selection: .init(seriesID: "total", dayID: "day-a"), position: CGPoint(x: 10, y: 20)),
            UsageTrendHitTarget(selection: .init(seriesID: "model:a", dayID: "day-a"), position: CGPoint(x: 10, y: 80)),
            UsageTrendHitTarget(selection: .init(seriesID: "total", dayID: "day-b"), position: CGPoint(x: 30, y: 80))
        ]
        XCTAssertEqual(UsageTrendHitTarget.nearest(to: CGPoint(x: 12, y: 75), in: targets),
                       UsageTrendSelection(seriesID: "total", dayID: "day-a"))
        XCTAssertEqual(UsageTrendHitTarget.nearest(to: CGPoint(x: 12, y: 25), in: targets),
                       UsageTrendSelection(seriesID: "total", dayID: "day-a"))
        XCTAssertEqual(UsageTrendHitTarget.nearest(to: CGPoint(x: 29, y: 20), in: targets),
                       UsageTrendSelection(seriesID: "total", dayID: "day-b"))
        // Hiding the total curve anchors to the highest remaining model.
        XCTAssertEqual(UsageTrendHitTarget.nearest(to: CGPoint(x: 12, y: 0), in: Array(targets.dropFirst())),
                       UsageTrendSelection(seriesID: "model:a", dayID: "day-a"))
        // A midpoint selects the earlier date consistently, independent of cursor height.
        XCTAssertEqual(UsageTrendHitTarget.nearest(to: CGPoint(x: 20, y: 80), in: targets.reversed()),
                       UsageTrendSelection(seriesID: "total", dayID: "day-a"))
        let tiedTargets = [
            UsageTrendHitTarget(selection: .init(seriesID: "model:a", dayID: "day-a"), position: .zero),
            UsageTrendHitTarget(selection: .init(seriesID: "total", dayID: "day-a"), position: .zero)
        ]
        XCTAssertEqual(UsageTrendHitTarget.nearest(to: .zero, in: tiedTargets),
                       UsageTrendSelection(seriesID: "total", dayID: "day-a"))
        XCTAssertNil(UsageTrendHitTarget.nearest(to: .zero, in: []))
    }

    func testDailyModelBreakdownAggregatesRepeatedModelsAndReferenceCosts() throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-07-12T12:00:00Z"))
        let store = try makeStore()
        try store.commit(batch(events: [
            usage("sol-a", at: now.addingTimeInterval(-60), total: 100,
                  usage: .init(uncachedInput: 40, cachedInput: 30, visibleOutput: 20, reasoning: 10),
                  model: "gpt-5.6-sol"),
            usage("sol-b", at: now, total: 100,
                  usage: .init(uncachedInput: 10, cachedInput: 20, visibleOutput: 30, reasoning: 40),
                  model: "gpt-5.6-sol"),
            usage("reference", at: now, total: 100, model: "unknown-daily-model"),
            usage("previous-day", at: now.addingTimeInterval(-86_400), total: 500, model: "gpt-5.6-terra")
        ], quotas: []))
        let snapshot = try DashboardQueryService(store: store).snapshot(
            now: now, calendar: UsageCalendar.utc, usageCalendar: UsageCalendar.utc
        )
        let day = try XCTUnwrap(snapshot.dailyUsage.first { $0.id == "2026-07-12" })
        XCTAssertEqual(day.modelEntries.map(\.model), ["gpt-5.6-sol", "unknown-daily-model"])
        let sol = try XCTUnwrap(day.modelEntries.first)
        XCTAssertEqual(sol.totalTokens, 200)
        XCTAssertEqual(sol.uncachedInputTokens, 50)
        XCTAssertEqual(sol.cachedInputTokens, 50)
        XCTAssertEqual(sol.visibleOutputTokens, 50)
        XCTAssertEqual(sol.reasoningTokens, 50)
        XCTAssertEqual(sol.share, 2.0 / 3.0, accuracy: 0.000_001)
        XCTAssertEqual(try XCTUnwrap(sol.estimatedCostUSD), 0.003275, accuracy: 0.000_001)
        XCTAssertEqual(try XCTUnwrap(day.estimatedCostUSD), 0.003775, accuracy: 0.000_001)
        XCTAssertEqual(day.referencePricedModelCount, 1)
        XCTAssertEqual(day.unpricedModelCount, 0)
        XCTAssertEqual(day.modelEntries.reduce(0) { $0 + $1.totalTokens }, day.total)
        XCTAssertTrue(snapshot.dailyUsage.filter { $0.total == 0 }.allSatisfy {
            $0.modelEntries.isEmpty && $0.estimatedCostUSD == 0 && $0.referencePricedModelCount == 0
        })
    }

    func testDailyUsageUsesCodexUTCDateWithoutChangingLocalTodayWindow() throws {
        var localCalendar = Calendar(identifier: .gregorian)
        localCalendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let now = try XCTUnwrap(localCalendar.date(from: DateComponents(
            year: 2026, month: 7, day: 12, hour: 12
        )))
        let eventDate = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-07-11T16:05:00Z"))
        let store = try makeStore()
        try store.commit(batch(events: [usage("utc-boundary", at: eventDate, total: 100)], quotas: []))

        let snapshot = try DashboardQueryService(store: store).snapshot(
            now: now,
            calendar: localCalendar,
            usageCalendar: UsageCalendar.utc
        )

        XCTAssertEqual(snapshot.periods.first?.total, 100, "北京时间仍属于 7 月 12 日的今日用量")
        XCTAssertEqual(snapshot.dailyUsage.first { $0.id == "2026-07-11" }?.total, 100)
        XCTAssertEqual(snapshot.dailyUsage.first { $0.id == "2026-07-12" }?.total, 0)
        XCTAssertEqual(UsageCalendar.utc.timeZone.secondsFromGMT(), 0)
    }

    func testBuildsLocalDayPeriodsTrendModelsQuotasAndDeterministicPlan() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 7, day: 14, hour: 12
        )))
        let todayStart = calendar.startOfDay(for: now)
        let sevenDayStart = try XCTUnwrap(calendar.date(byAdding: .day, value: -6, to: todayStart))
        let thirtyDayStart = try XCTUnwrap(calendar.date(byAdding: .day, value: -29, to: todayStart))
        let store = try makeStore()

        let events = [
            usage("today", at: todayStart.addingTimeInterval(60), total: 160,
                  usage: .init(uncachedInput: 100, cachedInput: 20, visibleOutput: 30, reasoning: 10)),
            usage("before-today", at: todayStart.addingTimeInterval(-1), total: 200),
            usage("seven-start", at: sevenDayStart, total: 300),
            usage("before-seven", at: sevenDayStart.addingTimeInterval(-1), total: 400),
            usage("thirty-start", at: thirtyDayStart, total: 500),
            usage("before-thirty", at: thirtyDayStart.addingTimeInterval(-1), total: 600),
            usage("latest-a", at: now.addingTimeInterval(-1), total: 1, model: "model-a", planRaw: "free"),
            usage("latest-z", at: now.addingTimeInterval(-1), total: 1, model: "model-z", planRaw: "plus")
        ]
        try store.commit(batch(
            events: events,
            quotas: [
                quota("5h", kind: .fiveHour, now: now, reset: now.addingTimeInterval(2 * 3_600)),
                quota("7d", kind: .weekly, now: now, reset: now.addingTimeInterval(7 * 86_400))
            ]
        ))

        let snapshot = try DashboardQueryService(store: store).snapshot(now: now, calendar: calendar)

        XCTAssertEqual(snapshot.periods.map(\.id), ["today", "sevenDays", "thirtyDays", "allTime"])
        XCTAssertEqual(snapshot.periods.map(\.title), ["今日", "7 日", "30 日", "累计"])
        XCTAssertEqual(snapshot.periods.map(\.total), [162, 662, 1_562, 2_162])
        XCTAssertEqual(snapshot.breakdown.input, 102)
        XCTAssertEqual(snapshot.breakdown.cachedInput, 20)
        XCTAssertEqual(snapshot.breakdown.output, 30)
        XCTAssertEqual(snapshot.breakdown.reasoning, 10)
        XCTAssertEqual(snapshot.periods.first?.output, 40, "PeriodUsage.output remains raw output")
        XCTAssertEqual(snapshot.visibleQuotas.map(\.id), ["7d"])
        XCTAssertEqual(snapshot.visibleQuotas.map(\.resetText), ["07-21"])
        XCTAssertEqual(snapshot.planName, "Plus")
        XCTAssertTrue(snapshot.issues.isEmpty)
        XCTAssertEqual(snapshot.dailyUsage.count, 31)
        XCTAssertEqual(snapshot.dailyUsage.map(\.id), snapshot.dailyUsage.map(\.id).sorted())
        XCTAssertTrue(snapshot.dailyUsage.contains { $0.total == 0 })
        let todayUsage = try XCTUnwrap(snapshot.dailyUsage.first { $0.id == "2026-07-14" })
        XCTAssertEqual(todayUsage.total, 162)
        XCTAssertEqual(todayUsage.uncachedInput, 102)
        XCTAssertEqual(todayUsage.cachedInput, 20)
        XCTAssertEqual(todayUsage.output, 30)
        XCTAssertEqual(todayUsage.reasoning, 10)
        XCTAssertTrue(snapshot.dailyUsage.filter { $0.total == 0 }.allSatisfy {
            $0.uncachedInput == 0
                && $0.cachedInput == 0
                && $0.output == 0
                && $0.reasoning == 0
        })
        XCTAssertEqual(snapshot.models.first?.name, "test-model")
        XCTAssertEqual(snapshot.models.reduce(0) { $0 + $1.share }, 1, accuracy: 0.000_001)
        XCTAssertTrue(snapshot.models.allSatisfy { $0.share.isFinite && $0.share >= 0 })
    }

    func testQuotaResetFormatterShowsTimeOnlyOnResetDay() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 7, day: 21, hour: 23, minute: 30
        )))
        let sameDayReset = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 7, day: 21, hour: 23, minute: 58
        )))
        let nextDayReset = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 7, day: 22, hour: 0, minute: 8
        )))

        XCTAssertEqual(
            QuotaResetFormatter.string(
                resetsAtMilliseconds: Int64(sameDayReset.timeIntervalSince1970 * 1_000),
                now: now,
                calendar: calendar
            ),
            "23:58"
        )
        XCTAssertEqual(
            QuotaResetFormatter.string(
                resetsAtMilliseconds: Int64(nextDayReset.timeIntervalSince1970 * 1_000),
                now: now,
                calendar: calendar
            ),
            "07-22"
        )
    }

    func testIgnoresFiveHourQuotaAndReportsInvalidWeeklyQuota() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let now = Date(timeIntervalSince1970: 1_000)
        let store = try makeStore()
        try store.commit(batch(
            events: [],
            quotas: [
                quota("expired", kind: .fiveHour, now: now, reset: now.addingTimeInterval(-1)),
                quota("missing-reset", kind: .weekly, now: now, reset: nil)
            ]
        ))

        let snapshot = try DashboardQueryService(store: store).snapshot(now: now, calendar: calendar)

        XCTAssertTrue(snapshot.visibleQuotas.isEmpty)
        XCTAssertEqual(Set(snapshot.issues), [.invalidQuota(id: "7d")])
    }

    func testReturnsFourZeroPeriodsWhenStoreHasNoUsage() throws {
        let snapshot = try DashboardQueryService(store: makeStore()).snapshot(
            now: Date(timeIntervalSince1970: 1_000),
            calendar: .current
        )

        XCTAssertEqual(snapshot.periods.count, 4)
        XCTAssertTrue(snapshot.periods.allSatisfy { $0.total == 0 })
        XCTAssertTrue(snapshot.quotas.isEmpty)
        XCTAssertTrue(snapshot.models.isEmpty)
        XCTAssertTrue(snapshot.dailyUsage.isEmpty)
        XCTAssertEqual(snapshot.planName, DashboardSnapshot.unknownCodexPlan)
        XCTAssertEqual(snapshot.activityRankings, .empty)
        XCTAssertEqual(snapshot.workspaceUsage, .empty)
    }

    func testBuildsWorkspaceUsageForTodaySevenThirtyAndAllTimeRanges() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 7, day: 14, hour: 12
        )))
        let todayStart = calendar.startOfDay(for: now)
        let sevenDayStart = try XCTUnwrap(calendar.date(byAdding: .day, value: -6, to: todayStart))
        let thirtyDayStart = try XCTUnwrap(calendar.date(byAdding: .day, value: -29, to: todayStart))
        let projectA = ProjectIdentity(id: "project-a", name: "AgentVista")
        let projectB = ProjectIdentity(id: "project-b", name: "Website")
        let sameNameDifferentPath = ProjectIdentity(id: "project-c", name: "AgentVista")
        let legacy = ProjectIdentity(id: "project-legacy", name: "Legacy")
        let future = ProjectIdentity(id: "project-future", name: "Future")
        let store = try makeStore()
        try store.commit(batch(events: [
            usage("a-today", at: todayStart.addingTimeInterval(60), total: 100, project: projectA),
            usage("a-seven-edge", at: sevenDayStart, total: 20, project: projectA),
            usage("b-before-seven", at: sevenDayStart.addingTimeInterval(-1), total: 80, project: projectB),
            usage("same-name", at: thirtyDayStart, total: 30, project: sameNameDifferentPath),
            usage("legacy", at: thirtyDayStart.addingTimeInterval(-1), total: 50, project: legacy),
            usage("future", at: now.addingTimeInterval(86_400), total: 1_000, project: future)
        ], quotas: []))

        let snapshot = try DashboardQueryService(store: store).snapshot(now: now, calendar: calendar)
        let today = snapshot.workspaceUsage.ranking(for: .today)
        let sevenDays = snapshot.workspaceUsage.ranking(for: .sevenDays)
        let thirtyDays = snapshot.workspaceUsage.ranking(for: .thirtyDays)
        let allTime = snapshot.workspaceUsage.ranking(for: .allTime)

        XCTAssertEqual(today.entries.map(\.id), ["workspace-project-a"])
        XCTAssertEqual(today.workspaceCount, 1)
        XCTAssertEqual(today.projectCount, 1)
        XCTAssertEqual(today.totalTokens, 100)
        XCTAssertEqual(today.entries.first?.dailyUsage.count, 7)
        XCTAssertEqual(today.entries.first?.dailyUsage.map(\.tokens), [20, 0, 0, 0, 0, 0, 100])
        XCTAssertEqual(sevenDays.entries.map(\.id), ["workspace-project-a"])
        XCTAssertEqual(sevenDays.totalTokens, 120)
        XCTAssertEqual(sevenDays.entries.first?.share, 1)
        XCTAssertEqual(thirtyDays.entries.map(\.tokens), [120, 80, 30])
        XCTAssertEqual(thirtyDays.workspaceCount, 3)
        XCTAssertEqual(thirtyDays.projectCount, 3)
        XCTAssertEqual(allTime.totalTokens, 280)
        XCTAssertEqual(allTime.workspaceCount, 4)
        XCTAssertEqual(allTime.projectCount, 4)
        XCTAssertEqual(allTime.entries.filter { $0.name == "AgentVista" }.count, 2,
                       "Same leaf names from different project paths remain distinct")
        XCTAssertFalse(allTime.entries.contains { $0.id == "workspace-project-future" })
    }

    func testProjectUsageIncludesConversationsSortedByLastMessageWithUsageSortAvailable() throws {
        let now = Date(timeIntervalSince1970: 20_000)
        let recentMessageAt = Int64((now.addingTimeInterval(-60).timeIntervalSince1970 * 1_000).rounded())
        let olderMessageAt = Int64((now.addingTimeInterval(-120).timeIntervalSince1970 * 1_000).rounded())
        let project = ProjectIdentity(id: "project-a", name: "AgentVista")
        let store = try makeStore()
        try store.commit(batch(
            events: [
                usage(
                    "recent-a", at: now.addingTimeInterval(-30), total: 30,
                    usage: .init(
                        uncachedInput: 10,
                        cachedInput: 5,
                        visibleOutput: 10,
                        reasoning: 5
                    ),
                    project: project, threadID: "recent-thread", turnID: "recent-turn-1"
                ),
                usage(
                    "recent-b", at: now.addingTimeInterval(-20), total: 20,
                    project: project, threadID: "recent-thread", turnID: "recent-turn-2"
                ),
                usage(
                    "older", at: now.addingTimeInterval(-10), total: 100,
                    project: project, threadID: "older-thread"
                )
            ],
            quotas: [],
            stateEvents: [
                lifecycle(
                    "recent-start-1", threadID: "recent-thread", turnID: "recent-turn-1",
                    kind: .started, at: now.addingTimeInterval(-40)
                ),
                lifecycle(
                    "recent-complete-1", threadID: "recent-thread", turnID: "recent-turn-1",
                    kind: .completed, at: now.addingTimeInterval(-25)
                ),
                lifecycle(
                    "recent-start-2", threadID: "recent-thread", turnID: "recent-turn-2",
                    kind: .started, at: now.addingTimeInterval(-22)
                )
            ],
            activityEvents: [
                activity(
                    "recent-skill", kind: .skill, name: "build-macos-apps:swiftui-patterns",
                    at: now.addingTimeInterval(-38),
                    threadID: "recent-thread", turnID: "recent-turn-1"
                ),
                activity(
                    "recent-tool-1", kind: .tool, name: "exec_command",
                    at: now.addingTimeInterval(-37),
                    threadID: "recent-thread", turnID: "recent-turn-1"
                ),
                activity(
                    "recent-tool-2", kind: .tool, name: "exec_command",
                    at: now.addingTimeInterval(-36),
                    threadID: "recent-thread", turnID: "recent-turn-1"
                ),
                activity(
                    "recent-tool-3", kind: .tool, name: "view_image",
                    at: now.addingTimeInterval(-35),
                    threadID: "recent-thread", turnID: "recent-turn-1"
                ),
                activity(
                    "unattributed-tool", kind: .tool, name: "ignored",
                    at: now.addingTimeInterval(-34),
                    threadID: "recent-thread", turnID: nil
                )
            ],
            sessions: [
                session(
                    threadID: "recent-thread",
                    updatedAtMilliseconds: recentMessageAt,
                    activity: .running,
                    activeTurnID: "recent-turn-2"
                ),
                session(threadID: "older-thread", updatedAtMilliseconds: olderMessageAt)
            ]
        ))

        let ranking = try DashboardQueryService(store: store)
            .snapshot(
                now: now,
                calendar: .current,
                metadata: .init(
                    displayTitlesByThreadID: ["recent-thread": "工作区用量对话名称"]
                )
            )
            .workspaceUsage
            .ranking(for: .allTime)
        let entry = try XCTUnwrap(ranking.entries.first)

        XCTAssertEqual(entry.conversations.map(\.tokens), [50, 100])
        XCTAssertEqual(
            entry.conversations.map(\.lastMessageAtMilliseconds),
            [recentMessageAt, olderMessageAt]
        )
        XCTAssertTrue(entry.conversations.allSatisfy { $0.shortThreadID.hasPrefix("thread-") })
        XCTAssertFalse(entry.conversations.contains { $0.shortThreadID == "recent-thread" })
        XCTAssertEqual(entry.conversations.map(\.displayTitle), ["工作区用量对话名称", nil])
        let recentReplies = entry.conversations[0].replies
        XCTAssertEqual(recentReplies.map(\.id), ["recent-turn-2", "recent-turn-1"])
        XCTAssertEqual(recentReplies.map(\.status), [.inProgress, .completed])
        XCTAssertEqual(recentReplies[1].uncachedInputTokens, 10)
        XCTAssertEqual(recentReplies[1].cachedInputTokens, 5)
        XCTAssertEqual(recentReplies[1].visibleOutputTokens, 10)
        XCTAssertEqual(recentReplies[1].reasoningTokens, 5)
        XCTAssertEqual(recentReplies[1].durationMilliseconds, 15_000)
        XCTAssertEqual(recentReplies.map(\.aiWorktimeMilliseconds), [22_000, 15_000])
        XCTAssertEqual(entry.aiWorktimeMilliseconds, 37_000)
        XCTAssertEqual(
            recentReplies[1].skillCalls,
            [ProjectReplyActivityCall(
                name: "build-macos-apps:swiftui-patterns",
                count: 1
            )]
        )
        XCTAssertEqual(
            recentReplies[1].toolCalls,
            [
                ProjectReplyActivityCall(name: "exec_command", count: 2),
                ProjectReplyActivityCall(name: "view_image", count: 1)
            ]
        )
        XCTAssertEqual(recentReplies[1].skillCallCount, 1)
        XCTAssertEqual(recentReplies[1].toolCallCount, 3)
        XCTAssertTrue(recentReplies[0].skillCalls.isEmpty)
        XCTAssertTrue(recentReplies[0].toolCalls.isEmpty)
        XCTAssertEqual(entry.conversations[1].unattributedTokens, 100)
        XCTAssertEqual(
            ProjectConversationSortOrder.usage.sorted(entry.conversations).map(\.tokens),
            [100, 50]
        )
    }

    func testTodayTasksPrioritizeRunningThenSortSameStatusByLatestUpdate() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 8, day: 24, hour: 16
        )))
        let project = ProjectIdentity(id: "project-a", name: "AgentVista")
        let store = try makeStore()
        try store.commit(batch(
            events: [
                usage(
                    "running", at: now.addingTimeInterval(-40), total: 40,
                    usage: .init(
                        uncachedInput: 10,
                        cachedInput: 15,
                        visibleOutput: 9,
                        reasoning: 6
                    ),
                    project: project, threadID: "running-thread", turnID: "running-turn"
                ),
                usage(
                    "completed-new", at: now.addingTimeInterval(-30), total: 30,
                    project: project, threadID: "completed-new-thread", turnID: "completed-new-turn"
                ),
                usage(
                    "completed-old", at: now.addingTimeInterval(-20), total: 20,
                    project: project, threadID: "completed-old-thread", turnID: "completed-old-turn"
                )
            ],
            quotas: [],
            stateEvents: [
                lifecycle(
                    "running-start", threadID: "running-thread", turnID: "running-turn",
                    kind: .started, at: now.addingTimeInterval(-45)
                ),
                lifecycle(
                    "completed-new-start", threadID: "completed-new-thread",
                    turnID: "completed-new-turn", kind: .started,
                    at: now.addingTimeInterval(-40)
                ),
                lifecycle(
                    "completed-new-end", threadID: "completed-new-thread",
                    turnID: "completed-new-turn", kind: .completed,
                    at: now.addingTimeInterval(-25)
                ),
                lifecycle(
                    "completed-old-start", threadID: "completed-old-thread",
                    turnID: "completed-old-turn", kind: .started,
                    at: now.addingTimeInterval(-35)
                ),
                lifecycle(
                    "completed-old-end", threadID: "completed-old-thread",
                    turnID: "completed-old-turn", kind: .completed,
                    at: now.addingTimeInterval(-15)
                )
            ],
            sessions: [
                session(
                    threadID: "running-thread",
                    updatedAtMilliseconds: Int64((now.addingTimeInterval(-10).timeIntervalSince1970 * 1_000).rounded()),
                    activity: .running,
                    activeTurnID: "running-turn"
                ),
                session(
                    threadID: "completed-new-thread",
                    updatedAtMilliseconds: Int64((now.addingTimeInterval(-5).timeIntervalSince1970 * 1_000).rounded())
                ),
                session(
                    threadID: "completed-old-thread",
                    updatedAtMilliseconds: Int64((now.addingTimeInterval(-15).timeIntervalSince1970 * 1_000).rounded())
                )
            ]
        ))

        let tasks = try DashboardQueryService(store: store)
            .snapshot(
                now: now,
                calendar: calendar,
                metadata: .init(
                    displayTitlesByThreadID: [
                        "running-thread": "进行中的任务",
                        "completed-new-thread": "最近完成的任务",
                        "completed-old-thread": "较早完成的任务"
                    ]
                )
            )
            .workspaceUsage.today.todayTasks

        XCTAssertEqual(tasks.map(\.title), ["进行中的任务", "最近完成的任务", "较早完成的任务"])
        XCTAssertEqual(tasks.map(\.status), [.inProgress, .completed, .completed])
        XCTAssertEqual(tasks.first?.workspace.name, "AgentVista")
        XCTAssertEqual(tasks.first?.conversation.tokens, 40)
        XCTAssertEqual(tasks.first?.tokenBreakdown.input, 10)
        XCTAssertEqual(tasks.first?.tokenBreakdown.cachedInput, 15)
        XCTAssertEqual(tasks.first?.tokenBreakdown.output, 9)
        XCTAssertEqual(tasks.first?.tokenBreakdown.reasoning, 6)
        XCTAssertEqual(tasks.first?.unattributedTokens, 0)
        XCTAssertEqual(tasks.map(\.aiWorktimeMilliseconds), [45_000, 15_000, 20_000])
    }

    func testSubagentListKeepsNestedAgentsSeparateAndRespectsTimeRange() throws {
        let now = Date(timeIntervalSince1970: 200_000)
        let store = try makeStore()
        try store.commit(batch(
            events: [
                usage("root", at: now.addingTimeInterval(-20), total: 30,
                      threadID: "root", turnID: "root-turn"),
                usage("child", at: now.addingTimeInterval(-10), total: 20,
                      threadID: "child", turnID: "child-turn"),
                usage("grandchild", at: now.addingTimeInterval(-5), total: 10,
                      threadID: "grandchild", turnID: "grandchild-turn"),
                usage("old-child", at: now.addingTimeInterval(-172_800), total: 5,
                      threadID: "old-child", turnID: "old-turn"),
                usage("other-child", at: now.addingTimeInterval(-5), total: 7,
                      threadID: "other-child", turnID: "other-turn"),
                usage("guardian", at: now.addingTimeInterval(-5), total: 1,
                      threadID: "guardian", turnID: "guardian-turn")
            ],
            quotas: []
        ))
        let snapshot = try DashboardQueryService(store: store).snapshot(
            now: now,
            calendar: UsageCalendar.utc,
            metadata: .init(
                displayTitlesByThreadID: ["guardian": "命令权限检查"],
                parentThreadIDsByChildThreadID: [
                    "child": "root", "grandchild": "child", "old-child": "root",
                    "guardian": "root", "no-usage": "root", "other-child": "other-root"
                ]
            )
        )
        let today = try XCTUnwrap(snapshot.workspaceUsage.today.entries.first)
        XCTAssertEqual(today.subagents.map(\.tokens).sorted(), [7, 10, 20])
        XCTAssertEqual(today.visibleConversations.count, 2)
        XCTAssertEqual(today.tokens, 68)
        let root = try XCTUnwrap(today.visibleConversations.first { $0.id == ThreadDisplayIdentifier.make(from: "root") })
        let otherRoot = try XCTUnwrap(today.visibleConversations.first { $0.id == ThreadDisplayIdentifier.make(from: "other-root") })
        XCTAssertEqual(root.tokens, 60)
        XCTAssertEqual(root.subagents.map(\.tokens).sorted(), [10, 20])
        XCTAssertEqual(otherRoot.subagents.map(\.tokens), [7])
        let allTime = try XCTUnwrap(snapshot.workspaceUsage.allTime.entries.first)
        XCTAssertEqual(allTime.subagents.map(\.tokens).sorted(), [5, 7, 10, 20])
        XCTAssertEqual(allTime.tokens, 73)
    }

    func testSubagentUsageMergesIntoReplyThatSpawnedIt() throws {
        let now = Date(timeIntervalSince1970: 20_000)
        let project = ProjectIdentity(id: "project-a", name: "AgentVista")
        let store = try makeStore()
        try store.commit(batch(
            events: [
                usage(
                    "parent-shared", at: now.addingTimeInterval(-40), total: 30,
                    model: "parent-model", project: project,
                    threadID: "parent-thread", turnID: "shared-turn"
                ),
                usage(
                    "child-shared", at: now.addingTimeInterval(-30), total: 20,
                    model: "child-model", project: project,
                    threadID: "child-thread", turnID: "child-turn"
                ),
                usage(
                    "child-shared-later-snapshot", at: now.addingTimeInterval(-25), total: 5,
                    model: "child-model", project: project,
                    threadID: "child-thread", turnID: "child-turn"
                ),
                usage(
                    "parent-other", at: now.addingTimeInterval(-10), total: 10,
                    model: "parent-model", project: project,
                    threadID: "parent-thread", turnID: "other-turn"
                )
            ],
            quotas: [],
            stateEvents: [
                lifecycle(
                    "parent-start", threadID: "parent-thread", turnID: "shared-turn",
                    kind: .started, at: now.addingTimeInterval(-50)
                ),
                lifecycle(
                    "child-start", threadID: "child-thread", turnID: "child-turn",
                    kind: .started, at: now.addingTimeInterval(-34)
                ),
                lifecycle(
                    "child-complete", threadID: "child-thread", turnID: "child-turn",
                    kind: .completed, at: now.addingTimeInterval(-20)
                ),
                lifecycle(
                    "parent-complete", threadID: "parent-thread", turnID: "shared-turn",
                    kind: .completed, at: now.addingTimeInterval(-5)
                )
            ],
            activityEvents: [
                activity(
                    "parent-spawn", kind: .tool, name: "spawn_agent",
                    at: now.addingTimeInterval(-35),
                    threadID: "parent-thread", turnID: "shared-turn"
                ),
                activity(
                    "child-tool", kind: .tool, name: "exec_command",
                    at: now.addingTimeInterval(-25),
                    threadID: "child-thread", turnID: "child-turn"
                ),
                activity(
                    "child-skill", kind: .skill, name: "ai-code-review",
                    at: now.addingTimeInterval(-24),
                    threadID: "child-thread", turnID: "child-turn"
                )
            ],
            sessions: [
                session(threadID: "parent-thread", updatedAtMilliseconds: 19_900_000),
                session(
                    threadID: "child-thread",
                    createdAtMilliseconds: 19_965_100,
                    updatedAtMilliseconds: 19_980_000
                )
            ]
        ))

        let entry = try XCTUnwrap(
            DashboardQueryService(store: store)
                .snapshot(
                    now: now,
                    calendar: .current,
                    metadata: .init(
                        displayTitlesByThreadID: [
                            "parent-thread": "主任务",
                            "child-thread": "Codex 子任务 · Ada"
                        ],
                        parentThreadIDsByChildThreadID: ["child-thread": "parent-thread"]
                    )
                )
                .workspaceUsage
                .ranking(for: .allTime)
                .entries
                .first
        )
        let projectEntry = try XCTUnwrap(entry.projects.first)

        let agent = try XCTUnwrap(entry.subagents.first)
        XCTAssertEqual(entry.subagents.count, 1)
        XCTAssertEqual(agent.displayTitle, "Codex 子任务 · Ada")
        XCTAssertEqual(agent.tokens, 25)
        XCTAssertEqual(agent.aiWorktimeMilliseconds, 14_000)
        XCTAssertEqual(agent.replies.count, 1)
        XCTAssertEqual(agent.replies.first?.subagentCount, 0)
        XCTAssertEqual(agent.replies.first?.status, .completed)
        XCTAssertEqual(agent.modelCalls, [ProjectReplyActivityCall(name: "child-model", count: 1)])
        XCTAssertEqual(agent.toolCalls, [ProjectReplyActivityCall(name: "exec_command", count: 1)])
        XCTAssertEqual(agent.skillCalls, [ProjectReplyActivityCall(name: "ai-code-review", count: 1)])
        XCTAssertEqual(entry.tokens, 65)

        XCTAssertEqual(entry.conversations.count, 1)
        let conversation = try XCTUnwrap(entry.conversations.first)
        XCTAssertEqual(conversation.displayTitle, "主任务")
        XCTAssertEqual(conversation.subagents, [agent])
        XCTAssertEqual(conversation.tokens, 65)
        XCTAssertEqual(conversation.aiWorktimeMilliseconds, 45_000)
        XCTAssertEqual(entry.aiWorktimeMilliseconds, 45_000)
        XCTAssertEqual(conversation.lastMessageAtMilliseconds, 19_980_000)
        XCTAssertEqual(conversation.replies.count, 2)
        XCTAssertEqual(
            conversation.modelCalls,
            [
                ProjectReplyActivityCall(name: "child-model", count: 1),
                ProjectReplyActivityCall(name: "parent-model", count: 2)
            ]
        )
        XCTAssertEqual(
            conversation.skillCalls,
            [ProjectReplyActivityCall(name: "ai-code-review", count: 1)]
        )
        XCTAssertEqual(
            conversation.toolCalls,
            [
                ProjectReplyActivityCall(name: "exec_command", count: 1),
                ProjectReplyActivityCall(name: "spawn_agent", count: 1)
            ]
        )
        XCTAssertEqual(projectEntry.conversationCount, 1)
        XCTAssertEqual(projectEntry.replyCount, 2)

        let sharedReply = try XCTUnwrap(conversation.replies.first { $0.id == "shared-turn" })
        XCTAssertEqual(sharedReply.subagentCount, 1)
        XCTAssertEqual(conversation.replies.first { $0.id == "other-turn" }?.subagentCount, 0)
        XCTAssertEqual(sharedReply.totalTokens, 55)
        XCTAssertEqual(sharedReply.model, "child-model ×1 · parent-model ×1")
        XCTAssertEqual(sharedReply.status, .completed)
        XCTAssertEqual(sharedReply.durationMilliseconds, 45_000)
        XCTAssertEqual(sharedReply.aiWorktimeMilliseconds, 45_000)
        XCTAssertEqual(
            sharedReply.skillCalls,
            [ProjectReplyActivityCall(name: "ai-code-review", count: 1)]
        )
        XCTAssertEqual(
            sharedReply.toolCalls,
            [
                ProjectReplyActivityCall(name: "exec_command", count: 1),
                ProjectReplyActivityCall(name: "spawn_agent", count: 1)
            ]
        )
    }

    func testReplySubagentCountDeduplicatesNestedThreadsWithinTheSelectedRange() throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let store = try makeStore()
        let records: [(String, String, TimeInterval, Int64)] = [
            ("parent", "first", -10, 10), ("parent", "second", -1, 20),
            ("child", "child-first", -25, 5), ("child", "child-second", -15, 6),
            ("nested", "nested-turn", -10, 7), ("second-child", "second-child-turn", -1, 8),
            ("old-child", "old-turn", -172_800, 9), ("guardian", "guardian-turn", -10, 1),
            ("unresolved", "unresolved-turn", -10, 4)
        ]
        try store.commit(batch(
            events: records.map { thread, turn, offset, tokens in
                usage("\(thread)-\(turn)", at: now.addingTimeInterval(offset), total: tokens,
                      threadID: thread, turnID: turn)
            }, quotas: [],
            stateEvents: [
                lifecycle("first-start", threadID: "parent", turnID: "first", kind: .started,
                          at: now.addingTimeInterval(-259_200)),
                lifecycle("second-start", threadID: "parent", turnID: "second", kind: .started,
                          at: now.addingTimeInterval(-5)),
                lifecycle("child-start", threadID: "child", turnID: "child-first", kind: .started,
                          at: now.addingTimeInterval(-30))
            ]
        ))
        let creationOffsets: [String: TimeInterval] = [
            "child": -30, "second-child": -2, "old-child": -172_801,
            "guardian": -30, "no-usage": -30
        ]
        var relations = creationOffsets.mapValues { offset in
            ChildThreadRelation(
                parentThreadID: "parent",
                childCreatedAtMilliseconds: Int64(now.addingTimeInterval(offset).timeIntervalSince1970 * 1_000)
            )
        }
        relations["nested"] = ChildThreadRelation(
            parentThreadID: "child",
            childCreatedAtMilliseconds: Int64(now.addingTimeInterval(-20).timeIntervalSince1970 * 1_000)
        )
        let snapshot = try DashboardQueryService(store: store).snapshot(
            now: now, calendar: UsageCalendar.utc,
            metadata: .init(
                displayTitlesByThreadID: ["guardian": "命令权限检查"],
                parentThreadIDsByChildThreadID: ["unresolved": "parent"],
                childThreadRelationsByChildThreadID: relations
            )
        )

        for range in [ActivityRange.today, .sevenDays, .thirtyDays, .allTime] {
            let ranking = snapshot.workspaceUsage.ranking(for: range)
            let conversation = try XCTUnwrap(ranking.entries.first?.visibleConversations.first)
            XCTAssertEqual(conversation.replies.first { $0.id == "first" }?.subagentCount,
                           range == .today ? 2 : 3)
            XCTAssertEqual(conversation.replies.first { $0.id == "second" }?.subagentCount, 1)
            XCTAssertEqual(conversation.replies.first { $0.id == "unresolved-turn" }?.subagentCount, 0)
            XCTAssertEqual(ranking.totalTokens, range == .today ? 61 : 70)
        }
    }

    func testSubagentUsageFallsBackToActiveParentReplyWithoutSpawnActivity() throws {
        let now = Date(timeIntervalSince1970: 20_000)
        let project = ProjectIdentity(id: "project-a", name: "AgentVista")
        let store = try makeStore()
        try store.commit(batch(
            events: [
                usage(
                    "parent", at: now.addingTimeInterval(-40), total: 30,
                    project: project, threadID: "parent-thread", turnID: "parent-turn"
                ),
                usage(
                    "child", at: now.addingTimeInterval(-20), total: 20,
                    project: project, threadID: "child-thread", turnID: "child-turn"
                )
            ],
            quotas: [],
            stateEvents: [
                lifecycle(
                    "parent-start", threadID: "parent-thread", turnID: "parent-turn",
                    kind: .started, at: now.addingTimeInterval(-50)
                ),
                lifecycle(
                    "child-complete", threadID: "child-thread", turnID: "child-turn",
                    kind: .completed, at: now.addingTimeInterval(-10)
                )
            ],
            sessions: [
                session(threadID: "parent-thread", updatedAtMilliseconds: 19_990_000),
                session(
                    threadID: "child-thread",
                    createdAtMilliseconds: 19_965_000,
                    updatedAtMilliseconds: 19_995_000
                )
            ]
        ))

        let conversation = try XCTUnwrap(
            DashboardQueryService(store: store)
                .snapshot(
                    now: now,
                    calendar: .current,
                    metadata: .init(
                        displayTitlesByThreadID: [
                            "parent-thread": "主任务",
                            "child-thread": "Codex 子任务"
                        ],
                        parentThreadIDsByChildThreadID: ["child-thread": "parent-thread"]
                    )
                )
                .workspaceUsage
                .ranking(for: .allTime)
                .entries.first?
                .conversations.first
        )

        XCTAssertEqual(conversation.replies.map(\.id), ["parent-turn"])
        XCTAssertEqual(conversation.replies.first?.totalTokens, 50)
    }

    func testSubagentReplyWorktimeBelongsToRootWorkspaceWithoutDoubleCounting() throws {
        let now = Date(timeIntervalSince1970: 20_000)
        let parentProject = ProjectIdentity(id: "parent-project", name: "Parent")
        let childProject = ProjectIdentity(id: "child-project", name: "Child")
        let store = try makeStore()
        try store.commit(batch(
            events: [
                usage(
                    "parent", at: now.addingTimeInterval(-40), total: 30,
                    project: parentProject, threadID: "parent-thread", turnID: "parent-turn"
                ),
                usage(
                    "child", at: now.addingTimeInterval(-20), total: 20,
                    project: childProject, threadID: "child-thread", turnID: "child-turn"
                )
            ],
            quotas: [],
            stateEvents: [
                lifecycle(
                    "parent-start", threadID: "parent-thread", turnID: "parent-turn",
                    kind: .started, at: now.addingTimeInterval(-50)
                ),
                lifecycle(
                    "parent-end", threadID: "parent-thread", turnID: "parent-turn",
                    kind: .completed, at: now.addingTimeInterval(-5)
                )
            ],
            sessions: [
                session(threadID: "parent-thread", updatedAtMilliseconds: 19_990_000),
                session(
                    threadID: "child-thread",
                    createdAtMilliseconds: 19_965_000,
                    updatedAtMilliseconds: 19_995_000
                )
            ]
        ))

        let ranking = try DashboardQueryService(store: store)
            .snapshot(
                now: now,
                calendar: .current,
                metadata: .init(
                    displayTitlesByThreadID: [
                        "parent-thread": "主任务",
                        "child-thread": "子任务"
                    ],
                    parentThreadIDsByChildThreadID: ["child-thread": "parent-thread"]
                )
            )
            .workspaceUsage.allTime

        XCTAssertEqual(ranking.totalAIWorktimeMilliseconds, 45_000)
        XCTAssertEqual(
            ranking.entries.first { $0.name == "Parent" }?.aiWorktimeMilliseconds,
            45_000
        )
        XCTAssertEqual(
            ranking.entries.first { $0.name == "Child" }?.aiWorktimeMilliseconds,
            0
        )
    }

    func testCompletedChildDoesNotCompleteRunningParentTask() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 8, day: 24, hour: 16
        )))
        let project = ProjectIdentity(id: "project-a", name: "AgentVista")
        let store = try makeStore()
        try store.commit(batch(
            events: [
                usage(
                    "parent", at: now.addingTimeInterval(-40), total: 30,
                    project: project, threadID: "parent-thread", turnID: "parent-turn"
                ),
                usage(
                    "child", at: now.addingTimeInterval(-20), total: 20,
                    project: project, threadID: "child-thread", turnID: "child-turn"
                )
            ],
            quotas: [],
            stateEvents: [
                lifecycle(
                    "parent-start", threadID: "parent-thread", turnID: "parent-turn",
                    kind: .started, at: now.addingTimeInterval(-50)
                ),
                lifecycle(
                    "child-complete", threadID: "child-thread", turnID: "child-turn",
                    kind: .completed, at: now.addingTimeInterval(-10)
                )
            ],
            sessions: [
                session(
                    threadID: "parent-thread",
                    updatedAtMilliseconds: Int64((now.timeIntervalSince1970 * 1_000).rounded()),
                    activity: .running,
                    activeTurnID: "parent-turn"
                ),
                session(
                    threadID: "child-thread",
                    createdAtMilliseconds: Int64(
                        (now.addingTimeInterval(-30).timeIntervalSince1970 * 1_000).rounded()
                    ),
                    updatedAtMilliseconds: Int64(
                        (now.addingTimeInterval(-10).timeIntervalSince1970 * 1_000).rounded()
                    )
                )
            ]
        ))

        let task = try XCTUnwrap(
            DashboardQueryService(store: store)
                .snapshot(
                    now: now,
                    calendar: calendar,
                    metadata: .init(
                        displayTitlesByThreadID: [
                            "parent-thread": "仍在运行的主任务",
                            "child-thread": "已完成的子任务"
                        ],
                        parentThreadIDsByChildThreadID: ["child-thread": "parent-thread"]
                    )
                )
                .workspaceUsage.today.todayTasks.first
        )

        XCTAssertEqual(task.title, "仍在运行的主任务")
        XCTAssertEqual(task.status, .inProgress)
        XCTAssertEqual(task.aiWorktimeMilliseconds, 50_000)
    }

    func testProjectOverviewCountIgnoresTaskSelectionAndRemovedFilters() throws {
        let now = Date(timeIntervalSince1970: 200_000)
        let project = ProjectIdentity(id: "project-a", name: "Example")
        let store = try makeStore()
        try store.commit(batch(events: [
            usage("first", at: now.addingTimeInterval(-90_000), total: 30,
                  project: project, threadID: "older", turnID: "first"),
            usage("second", at: now.addingTimeInterval(-20), total: 40,
                  project: project, threadID: "recent", turnID: "second"),
            usage("third", at: now.addingTimeInterval(-10), total: 50,
                  project: project, threadID: "recent", turnID: "third")
        ], quotas: []))
        let usage = try DashboardQueryService(store: store).snapshot(now: now, calendar: UsageCalendar.utc).workspaceUsage
        let entry = try XCTUnwrap(usage.allTime.entries.first)
        let earlier = try XCTUnwrap(entry.visibleConversations.first { $0.tokens == 30 })
        let selection = ProjectReplySelection(entry: entry, conversationID: earlier.id)
        XCTAssertEqual(selection.rows.count, 1)
        XCTAssertEqual(entry.visibleReplyCount, 3)
        let all = ProjectReplySelection(entry: entry, conversationID: nil)
        XCTAssertEqual(all.rows.map(\.reply.totalTokens), [50, 40, 30])
        let today = try XCTUnwrap(usage.ranking(for: .today).entries.first)
        let changed = ProjectReplySelection(entry: today, conversationID: earlier.id)
        XCTAssertNil(changed.conversation)
        XCTAssertEqual(changed.rows.count, 2)
        XCTAssertEqual(today.visibleReplyCount, 2)
    }

    func testGuardianUsageKeepsTokensButIsExcludedFromEveryTaskAndReplyMetric() throws {
        let now = Date(timeIntervalSince1970: 20_000)
        let project = ProjectIdentity(id: "project-a", name: "AgentVista")
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("GuardianIndexTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let index = try SQLiteDatabase(url: root.appendingPathComponent("state_5.sqlite"))
        try index.execute(sql: """
            CREATE TABLE threads(
              id TEXT, rollout_path TEXT, source TEXT, name TEXT, title TEXT,
              created_at_ms INTEGER, updated_at_ms INTEGER, archived INTEGER
            )
            """)
        try index.execute(sql: """
            INSERT INTO threads VALUES
              ('visible-thread', '/tmp/visible.jsonl', 'vscode', '可见任务', '可见任务', 0, 10000, 0),
              ('guardian-thread', '/tmp/guardian.jsonl', '{"subagent":{"other":"guardian"}}',
               'Guardian review', 'Guardian review', 0, 19000, 0)
            """)
        let store = try makeStore()
        try store.commit(batch(
            events: [
                usage(
                    "visible", at: now.addingTimeInterval(-20), total: 30,
                    project: project, threadID: "visible-thread", turnID: "visible-turn"
                ),
                usage(
                    "guardian", at: now.addingTimeInterval(-10), total: 70,
                    project: project, threadID: "guardian-thread", turnID: "guardian-turn"
                )
            ],
            quotas: [],
            stateEvents: [
                lifecycle(
                    "visible-start", threadID: "visible-thread", turnID: "visible-turn",
                    kind: .started, at: now.addingTimeInterval(-30)
                ),
                lifecycle(
                    "visible-end", threadID: "visible-thread", turnID: "visible-turn",
                    kind: .completed, at: now.addingTimeInterval(-20)
                ),
                lifecycle(
                    "guardian-start", threadID: "guardian-thread", turnID: "guardian-turn",
                    kind: .started, at: now.addingTimeInterval(-18)
                ),
                lifecycle(
                    "guardian-end", threadID: "guardian-thread", turnID: "guardian-turn",
                    kind: .completed, at: now.addingTimeInterval(-10)
                )
            ],
            sessions: [
                session(threadID: "visible-thread", updatedAtMilliseconds: 10_000),
                session(threadID: "guardian-thread", updatedAtMilliseconds: 19_000)
            ]
        ))

        let snapshot = try DashboardQueryService(store: store).snapshot(
            now: now,
            calendar: UsageCalendar.utc,
            firstSubscriptionDate: now.addingTimeInterval(-3_600),
            metadata: .init(
                displayTitlesByThreadID: CodexSourceDiscovery().threadDisplayTitles(rootURL: root),
                parentThreadIDsByChildThreadID: ["guardian-thread": "visible-thread"]
            )
        )
        let entry = try XCTUnwrap(snapshot.workspaceUsage.allTime.entries.first)
        XCTAssertEqual(snapshot.periods.count, 5)
        for period in snapshot.periods {
            XCTAssertEqual(period.total, 100)
            XCTAssertEqual(period.aiWorktimeMilliseconds, 10_000, period.id)
        }
        for (periodID, range) in [
            ("today", ActivityRange.today), ("sevenDays", .sevenDays),
            ("thirtyDays", .thirtyDays), ("allTime", .allTime)
        ] {
            XCTAssertEqual(
                snapshot.periods.first { $0.id == periodID }?.aiWorktimeMilliseconds,
                snapshot.workspaceUsage.ranking(for: range).totalAIWorktimeMilliseconds,
                periodID
            )
        }
        let projectEntry = try XCTUnwrap(entry.projects.first)

        XCTAssertEqual(entry.tokens, 100, "Internal checks still contribute to actual usage")
        XCTAssertEqual(entry.conversations.count, 2, "Raw conversations remain available for usage")
        XCTAssertEqual(entry.visibleConversations.map(\.displayTitle), ["可见任务"])
        XCTAssertEqual(entry.visibleConversations.first?.tokens, 30)
        XCTAssertEqual(entry.visibleConversations.first?.replies.first?.status, .completed)
        XCTAssertEqual(entry.visibleConversations.first?.subagents.count, 0)
        XCTAssertEqual(entry.visibleReplyCount, 1)
        XCTAssertEqual(entry.aiWorktimeMilliseconds, 10_000)
        XCTAssertEqual(entry.lastVisibleActivityAtMilliseconds, 10_000)
        XCTAssertEqual(projectEntry.conversationCount, 1)
        XCTAssertEqual(projectEntry.replyCount, 1)
        XCTAssertEqual(projectEntry.lastActivityAtMilliseconds, 10_000)
    }

    func testBuildsModelUsageRankingWithPublishedAndReferencePrices() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 7, day: 14, hour: 12
        )))
        let todayStart = calendar.startOfDay(for: now)
        let store = try makeStore()
        try store.commit(batch(events: [
            usage(
                "sol",
                at: todayStart.addingTimeInterval(60),
                total: 10_000_000,
                usage: .init(
                    uncachedInput: 1_000_000,
                    cachedInput: 2_000_000,
                    visibleOutput: 3_000_000,
                    reasoning: 4_000_000
                ),
                model: "gpt-5.6-sol"
            ),
            usage(
                "terra",
                at: todayStart.addingTimeInterval(120),
                total: 4_000_000,
                usage: .init(
                    uncachedInput: 1_000_000,
                    cachedInput: 1_000_000,
                    visibleOutput: 1_000_000,
                    reasoning: 1_000_000
                ),
                model: "gpt-5.6-terra"
            ),
            usage(
                "internal-review",
                at: todayStart.addingTimeInterval(180),
                total: 100,
                model: "codex-auto-review"
            )
        ], quotas: []))

        let ranking = try DashboardQueryService(store: store)
            .snapshot(now: now, calendar: calendar)
            .modelUsage
            .ranking(for: .today)

        XCTAssertEqual(ranking.entries.map(\.model), [
            "gpt-5.6-sol", "gpt-5.6-terra", "codex-auto-review"
        ])
        XCTAssertEqual(ranking.totalTokens, 14_000_100)
        XCTAssertEqual(ranking.entries.first?.uncachedInputTokens, 1_000_000)
        XCTAssertEqual(ranking.entries.first?.cachedInputTokens, 2_000_000)
        XCTAssertEqual(ranking.entries.first?.visibleOutputTokens, 3_000_000)
        XCTAssertEqual(ranking.entries.first?.reasoningTokens, 4_000_000)
        XCTAssertEqual(
            try XCTUnwrap(ranking.entries.first?.estimatedCostUSD),
            216,
            accuracy: 0.000_001
        )
        XCTAssertEqual(
            try XCTUnwrap(ranking.entries[1].estimatedCostUSD),
            26.2,
            accuracy: 0.000_001
        )
        XCTAssertEqual(
            try XCTUnwrap(ranking.entries.last?.estimatedCostUSD),
            0.0005,
            accuracy: 0.000_001
        )
        XCTAssertEqual(ranking.estimatedCostUSD, 242.2005, accuracy: 0.000_001)
        XCTAssertEqual(ranking.unpricedModelCount, 0)
        XCTAssertEqual(ranking.referencePricedModelCount, 1)
    }

    func testModelPricingCatalogUsesPublishedRatesAndGPT55ReferenceFallback() throws {
        let sol = try XCTUnwrap(ModelPricingCatalog.rule(for: "gpt-5.6-sol"))
        let flash38 = try XCTUnwrap(ModelPricingCatalog.rule(for: "gemini-3.8-flash"))
        let expectedRates: [(String, Double, Double, Double)] = [
            ("gpt-6.3-astra", 8, 0.4, 40),
            ("gpt-6.2-astra", 8, 0.4, 40),
            ("gpt-6.2-sol", 2, 0.1, 10),
            ("gpt-6-astra", 10, 1, 50),
            ("gpt-6.1-sol", 2, 0.1, 10),
            ("gpt-6.1-terra", 1, 0.05, 5),
            ("gpt-6-sol", 2, 0.2, 10),
            ("gpt-6-luna", 0.1, 0.01, 0.5),
            ("gpt-5.6-sol", 5, 0.5, 30),
            ("gpt-5.6-terra", 2, 0.2, 12),
            ("gpt-5.6-luna", 0.2, 0.02, 1.2),
            ("gpt-5.5", 5, 0.5, 30),
            ("gpt-5.4", 2.5, 0.25, 15),
            ("gpt-5.4-mini", 0.75, 0.075, 4.5),
            ("gemini-4-carbon", 4, 0.2, 20),
            ("gemini-4-neon", 3, 0.15, 15),
            ("gemini-4-hydrogen", 1.5, 0.075, 7.5),
            ("gemini-3.8-flash", flash38.inputPerMillionUSD, flash38.cachedInputPerMillionUSD, flash38.outputPerMillionUSD),
            ("gemini-3.1-pro-preview", 2, 0.2, 12),
            ("gemini-3.1-flash-lite", 0.25, 0.025, 1.5),
            ("gemini-3-flash-preview", 0.5, 0.05, 3),
            ("gemini-2.5-pro", 1.25, 0.125, 10),
            ("gemini-2.5-flash", 0.3, 0.03, 2.5),
            ("gemini-2.5-flash-lite", 0.1, 0.01, 0.4)
        ]
        XCTAssertEqual(ModelPricingCatalog.publishedRules.map(\.modelID), expectedRates.map { $0.0 })
        XCTAssertEqual(
            ModelPricingCatalog.listedModelIDs,
            expectedRates.map { $0.0 } + ["gpt-5.3-codex-spark"]
        )
        for (modelID, input, cached, output) in expectedRates {
            let rule = try XCTUnwrap(ModelPricingCatalog.rule(for: modelID))
            XCTAssertEqual(rule.inputPerMillionUSD, input, modelID)
            XCTAssertEqual(rule.cachedInputPerMillionUSD, cached, modelID)
            XCTAssertEqual(rule.outputPerMillionUSD, output, modelID)
            XCTAssertFalse(ModelPricingCatalog.usesReferencePricing(for: modelID), modelID)
        }
        XCTAssertEqual(ModelPricingCatalog.rule(for: "gpt-5.6"), sol)
        for suffix in ["-low", "-medium", "-high"] {
            XCTAssertEqual(ModelPricingCatalog.rule(for: "GEMINI-4-CARBON\(suffix)")?.modelID, "gemini-4-carbon")
            XCTAssertFalse(ModelPricingCatalog.usesReferencePricing(for: "gemini-4-carbon\(suffix)"))
        }
        XCTAssertEqual(ModelPricingCatalog.rule(for: "gemini-future-high")?.modelID, "gemini-4-hydrogen")
        XCTAssertTrue(ModelPricingCatalog.usesReferencePricing(for: "gemini-future-high"))
        let beforePriceChange = Date(timeIntervalSince1970: 1_798_761_599)
        let afterPriceChange = Date(timeIntervalSince1970: 1_798_761_600)
        XCTAssertEqual(ModelPricingCatalog.rule(for: "gemini-3.8-flash", asOf: beforePriceChange)?.inputPerMillionUSD, 0.75)
        XCTAssertEqual(ModelPricingCatalog.rule(for: "gemini-3.8-flash", asOf: afterPriceChange)?.inputPerMillionUSD, 1.5)
        XCTAssertEqual(ModelPricingCatalog.rule(for: "gemini-3.8-flash", asOf: afterPriceChange)?.cachedInputPerMillionUSD, 0.15)
        XCTAssertEqual(ModelPricingCatalog.rule(for: "gemini-3.8-flash", asOf: afterPriceChange)?.outputPerMillionUSD, 7.5)
        XCTAssertEqual(ModelPricingCatalog.rule(for: "  GPT-5.6-LUNA\n")?.modelID, "gpt-5.6-luna")
        XCTAssertEqual(ModelPricingCatalog.rule(for: "  GPT-6.3-ASTRA\n")?.modelID, "gpt-6.3-astra")
        XCTAssertEqual(ModelPricingCatalog.rule(for: "  GPT-6.2-ASTRA\n")?.modelID, "gpt-6.2-astra")
        XCTAssertEqual(ModelPricingCatalog.rule(for: "  GPT-6.2-SOL\n")?.modelID, "gpt-6.2-sol")
        XCTAssertEqual(ModelPricingCatalog.rule(for: "  GPT-6-ASTRA\n")?.modelID, "gpt-6-astra")
        XCTAssertEqual(ModelPricingCatalog.rule(for: "  GPT-6-SOL\n")?.modelID, "gpt-6-sol")
        XCTAssertEqual(ModelPricingCatalog.rule(for: "  GPT-6.1-SOL\n")?.modelID, "gpt-6.1-sol")
        XCTAssertEqual(ModelPricingCatalog.rule(for: "  GPT-6-LUNA\n")?.modelID, "gpt-6-luna")
        for modelID in [
            "gpt-5.3-codex-spark", "Unknown Model", "gpt-reserve", "gpt-5.6-unknown",
            "gpt-6-unknown", "gpt-6.1-unknown", "gpt-6.2-unknown", "gpt-6.3-unknown"
        ] {
            XCTAssertTrue(ModelPricingCatalog.usesReferencePricing(for: modelID), modelID)
            XCTAssertEqual(ModelPricingCatalog.rule(for: modelID)?.modelID, "gpt-5.5", modelID)
        }
        XCTAssertEqual(ModelCostFormatter.rate(0.075), "$0.075")
        XCTAssertEqual(ModelCostFormatter.rate(0.02), "$0.02")
        XCTAssertEqual(ModelCostFormatter.rate(4.5), "$4.50")
        let autoReview = try XCTUnwrap(ModelPricingCatalog.rule(for: "codex-auto-review"))
        XCTAssertEqual(autoReview.modelID, "gpt-5.5")
        XCTAssertFalse(ModelPricingCatalog.usesReferencePricing(for: "gpt-5.5"))
        XCTAssertFalse(ModelPricingCatalog.usesReferencePricing(for: "gpt-5.6"))
        XCTAssertTrue(ModelPricingCatalog.usesReferencePricing(for: "codex-auto-review"))
        XCTAssertEqual(ModelCostFormatter.usd(0.0005, approximate: true), "≈$0.0005")
        XCTAssertEqual(
            autoReview.estimate(
                uncachedInputTokens: 1_000_000,
                cachedInputTokens: 1_000_000,
                visibleOutputTokens: 1_000_000,
                reasoningTokens: 1_000_000
            ),
            65.5,
            accuracy: 0.000_001
        )
    }

    func testGPT6StandardEstimatesAreConsistentAcrossRankingReplyTaskAndSubscriptionCycle() throws {
        let cases: [(String, ModelCostBreakdown)] = [
            ("gpt-6.3-astra", .init(uncachedInputUSD: 8, cachedInputUSD: 0.8, visibleOutputUSD: 120, reasoningUSD: 160)),
            ("gpt-6.2-astra", .init(uncachedInputUSD: 8, cachedInputUSD: 0.8, visibleOutputUSD: 120, reasoningUSD: 160)),
            ("gpt-6.2-sol", .init(uncachedInputUSD: 2, cachedInputUSD: 0.2, visibleOutputUSD: 30, reasoningUSD: 40)),
            ("gpt-6-astra", .init(uncachedInputUSD: 10, cachedInputUSD: 2, visibleOutputUSD: 150, reasoningUSD: 200)),
            ("gpt-6.1-sol", .init(uncachedInputUSD: 2, cachedInputUSD: 0.2, visibleOutputUSD: 30, reasoningUSD: 40)),
            ("gpt-6.1-terra", .init(uncachedInputUSD: 1, cachedInputUSD: 0.1, visibleOutputUSD: 15, reasoningUSD: 20)),
            ("gpt-6-sol", .init(uncachedInputUSD: 2, cachedInputUSD: 0.4, visibleOutputUSD: 30, reasoningUSD: 40))
        ]
        for (modelID, expected) in cases {
            let now = Date(timeIntervalSince1970: 20_000)
            let store = try makeStore()
            try store.commit(batch(events: [usage(
                "model-cost",
                at: now.addingTimeInterval(-1),
                total: 10_000_000,
                usage: .init(
                    uncachedInput: 1_000_000,
                    cachedInput: 2_000_000,
                    visibleOutput: 3_000_000,
                    reasoning: 4_000_000
                ),
                model: modelID,
                turnID: "turn-model"
            )], quotas: []))

            let snapshot = try DashboardQueryService(store: store).snapshot(
                now: now,
                calendar: .current,
                firstSubscriptionDate: now.addingTimeInterval(-3_600)
            )
            let ranking = snapshot.modelUsage.ranking(for: .allTime)
            // Aggregate input above 272K must not trigger a request-level multiplier.
            XCTAssertEqual(ranking.estimatedCostUSD, expected.totalUSD, accuracy: 0.000_001)
            XCTAssertEqual(ranking.referencePricedModelCount, 0)
            let conversation = try XCTUnwrap(
                snapshot.workspaceUsage.ranking(for: .allTime).entries.first?.conversations.first
            )
            let reply = try XCTUnwrap(conversation.replies.first)
            let breakdown = try XCTUnwrap(reply.estimatedCostBreakdown)
            XCTAssertEqual(breakdown.uncachedInputUSD, expected.uncachedInputUSD, accuracy: 0.000_001)
            XCTAssertEqual(breakdown.cachedInputUSD, expected.cachedInputUSD, accuracy: 0.000_001)
            XCTAssertEqual(breakdown.visibleOutputUSD, expected.visibleOutputUSD, accuracy: 0.000_001)
            XCTAssertEqual(breakdown.reasoningUSD, expected.reasoningUSD, accuracy: 0.000_001)
            XCTAssertEqual(breakdown.totalUSD, expected.totalUSD, accuracy: 0.000_001)
            XCTAssertEqual(reply.referencePricedModelCount, 0)
            XCTAssertEqual(try XCTUnwrap(conversation.estimatedCostBreakdown).totalUSD, expected.totalUSD, accuracy: 0.000_001)
            XCTAssertEqual(conversation.referencePricedModelCount, 0)
            let cycle = try XCTUnwrap(snapshot.subscriptionCycleUsage.first)
            XCTAssertEqual(try XCTUnwrap(cycle.estimatedCostUSD), expected.totalUSD, accuracy: 0.000_001)
            XCTAssertEqual(cycle.referencePricedModelCount, 0)
        }
    }

    func testModelRankingUsesMiniPublishedPriceWithoutReferenceMarker() throws {
        let now = Date(timeIntervalSince1970: 20_000)
        let store = try makeStore()
        try store.commit(batch(events: [usage(
            "mini-cached-input",
            at: now.addingTimeInterval(-1),
            total: 1_000_000,
            usage: .init(uncachedInput: 0, cachedInput: 1_000_000, visibleOutput: 0, reasoning: 0),
            model: "gpt-5.4-mini"
        )], quotas: []))

        let ranking = try DashboardQueryService(store: store)
            .snapshot(now: now, calendar: .current).modelUsage.ranking(for: .allTime)
        XCTAssertEqual(ranking.estimatedCostUSD, 0.075, accuracy: 0.000_001)
        XCTAssertEqual(ranking.referencePricedModelCount, 0)
    }

    func testReplyCostEstimateUsesTokenAttributionForEachModel() throws {
        let now = Date(timeIntervalSince1970: 20_000)
        let store = try makeStore()
        try store.commit(batch(events: [
            usage(
                "reply-sol",
                at: now.addingTimeInterval(-3),
                total: 10_000_000,
                usage: TokenUsageDelta(
                    uncachedInput: 1_000_000,
                    cachedInput: 2_000_000,
                    visibleOutput: 3_000_000,
                    reasoning: 4_000_000
                ),
                model: "gpt-5.6-sol",
                turnID: "turn-1"
            ),
            usage(
                "reply-terra",
                at: now.addingTimeInterval(-2),
                total: 4_000_000,
                usage: TokenUsageDelta(
                    uncachedInput: 1_000_000,
                    cachedInput: 1_000_000,
                    visibleOutput: 1_000_000,
                    reasoning: 1_000_000
                ),
                model: "gpt-5.6-terra",
                turnID: "turn-1"
            ),
            usage(
                "reply-unpriced",
                at: now.addingTimeInterval(-1),
                total: 100,
                model: "codex-auto-review",
                turnID: "turn-1"
            )
        ], quotas: []))

        let conversation = try XCTUnwrap(
            DashboardQueryService(store: store)
                .snapshot(now: now, calendar: .current)
                .workspaceUsage
                .ranking(for: .allTime)
                .entries
                .first?
                .conversations
                .first
        )
        let reply = try XCTUnwrap(conversation.replies.first)

        XCTAssertEqual(reply.totalTokens, 14_000_100)
        let cost = try XCTUnwrap(reply.estimatedCostBreakdown)
        XCTAssertEqual(cost.cachedInputUSD, 1.2, accuracy: 0.000_001)
        XCTAssertEqual(cost.visibleOutputUSD, 102, accuracy: 0.000_001)
        XCTAssertEqual(cost.reasoningUSD, 132, accuracy: 0.000_001)
        XCTAssertEqual(cost.uncachedInputUSD, 7.0005, accuracy: 0.000_001)
        XCTAssertEqual(cost.totalUSD, 242.2005, accuracy: 0.000_001)
        XCTAssertEqual(reply.unpricedModelCount, 0)
        XCTAssertEqual(reply.referencePricedModelCount, 1)

        let taskCost = try XCTUnwrap(conversation.estimatedCostBreakdown)
        XCTAssertEqual(taskCost.cachedInputUSD, 1.2, accuracy: 0.000_001)
        XCTAssertEqual(taskCost.visibleOutputUSD, 102, accuracy: 0.000_001)
        XCTAssertEqual(taskCost.reasoningUSD, 132, accuracy: 0.000_001)
        XCTAssertEqual(taskCost.uncachedInputUSD, 7.0005, accuracy: 0.000_001)
        XCTAssertEqual(taskCost.totalUSD, 242.2005, accuracy: 0.000_001)
        XCTAssertEqual(conversation.unpricedModelCount, 0)
        XCTAssertEqual(conversation.referencePricedModelCount, 1)
    }

    func testWorkspaceUsageReturnsEveryWorkspaceInSelectedRange() throws {
        let now = Date(timeIntervalSince1970: 20_000)
        let store = try makeStore()
        let events = (0..<25).map { index in
            usage(
                "project-\(index)",
                at: now.addingTimeInterval(-1),
                total: Int64(index + 1),
                project: ProjectIdentity(id: "project-id-\(index)", name: "project-\(index)")
            )
        }
        try store.commit(batch(events: events, quotas: []))

        let snapshot = try DashboardQueryService(store: store).snapshot(
            now: now,
            calendar: .current
        )
        let allTime = snapshot.workspaceUsage.ranking(for: .allTime)

        XCTAssertEqual(allTime.workspaceCount, 25)
        XCTAssertEqual(allTime.projectCount, 25)
        XCTAssertEqual(allTime.entries.count, 25)
        XCTAssertEqual(allTime.entries.first?.tokens, 25)
        XCTAssertEqual(allTime.entries.last?.tokens, 1)
    }

    func testWorkspaceUsageGroupsChildDirectoriesByNameThenGitRepositoryIdentity() throws {
        let now = Date(timeIntervalSince1970: 20_000)
        let observedAt = now.addingTimeInterval(-1)
        let store = try makeStore()
        let workspace = WorkspaceIdentity(id: "workspace-shop", name: "Shop workspace", rootCount: 4)
        try store.commit(batch(events: [
            usage(
                "same-repo-a",
                at: observedAt,
                total: 100,
                project: ProjectIdentity(id: "path-a", name: "Shop", repositoryID: "repo-1"),
                workspace: workspace
            ),
            usage(
                "same-repo-b",
                at: observedAt,
                total: 50,
                project: ProjectIdentity(id: "path-b", name: "Shop", repositoryID: "repo-1"),
                workspace: workspace
            ),
            usage(
                "same-path-changed-remote",
                at: observedAt,
                total: 10,
                project: ProjectIdentity(id: "path-a", name: "Shop", repositoryID: "repo-3"),
                workspace: workspace
            ),
            usage(
                "different-repo",
                at: observedAt,
                total: 30,
                project: ProjectIdentity(id: "path-c", name: "Shop", repositoryID: "repo-2"),
                workspace: workspace
            ),
            usage(
                "different-name",
                at: observedAt,
                total: 20,
                project: ProjectIdentity(id: "path-d", name: "ShopCopy", repositoryID: "repo-1"),
                workspace: workspace
            )
        ], quotas: []))

        let ranking = try DashboardQueryService(store: store).snapshot(now: now, calendar: .current)
            .workspaceUsage.ranking(for: .allTime)

        XCTAssertEqual(ranking.workspaceCount, 1)
        XCTAssertEqual(ranking.projectCount, 3)
        let entry = try XCTUnwrap(ranking.entries.first)
        XCTAssertEqual(entry.name, "Shop workspace")
        XCTAssertEqual(entry.tokens, 210)
        XCTAssertEqual(entry.projects.filter { $0.name == "Shop" }.map(\.tokens), [160, 30])
        XCTAssertEqual(entry.projects.first { $0.tokens == 160 }?.id, "path-a")
        XCTAssertEqual(entry.projects.first { $0.name == "ShopCopy" }?.tokens, 20)
    }

    func testDirectoryListIncludesAllConfiguredRootsRegardlessOfUsage() throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let store = try makeStore()
        try store.commit(batch(events: [
            usage("public-usage", at: now.addingTimeInterval(-1), total: 120,
                  project: ProjectIdentity(id: "public-path", name: "public-project"),
                  workspace: WorkspaceIdentity(id: "two-roots", name: "Project", rootCount: 2))
        ], quotas: []))
        try store.upsertWorkspaceConfiguration(
            StoredWorkspaceConfiguration(
                id: "configured-project", name: "Project",
                directories: [
                    WorkspaceDirectory(id: "public-path", name: "public-project"),
                    WorkspaceDirectory(id: "private-path", name: "private-project")
                ], updatedAtMilliseconds: 2000
            ), matchingWorkspaceIDs: ["two-roots"], isCurrent: true
        )

        let snapshot = try DashboardQueryService(store: store).snapshot(now: now, calendar: .current)
        for ranking in [snapshot.workspaceUsage.today, snapshot.workspaceUsage.sevenDays,
                        snapshot.workspaceUsage.thirtyDays, snapshot.workspaceUsage.allTime] {
            let entry = try XCTUnwrap(ranking.entries.first)
            XCTAssertEqual(entry.directories.map(\.name), ["public-project", "private-project"])
            XCTAssertEqual(entry.directories.map(\.id), ["public-path", "private-path"])
            XCTAssertEqual(ranking.projectCount, 2)
            XCTAssertEqual(entry.projects.count, 1)
            XCTAssertEqual(entry.tokens, 120)
        }
    }

    func testConfiguredWorkspacesWithSameNameRemainSeparateAcrossAllRanges() throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let store = try makeStore()
        let project = ProjectIdentity(id: "shared-cwd", name: "shared")
        try store.commit(batch(events: [
            usage("old-a", at: now.addingTimeInterval(-3), total: 40, project: project,
                  workspace: WorkspaceIdentity(id: "old-roots-a", name: "Same name", rootCount: 1)),
            usage("new-a", at: now.addingTimeInterval(-2), total: 20, project: project,
                  workspace: WorkspaceIdentity(id: "new-roots-a", name: "Same name", rootCount: 2)),
            usage("b", at: now.addingTimeInterval(-1), total: 30, project: project,
                  workspace: WorkspaceIdentity(id: "roots-b", name: "Same name", rootCount: 1))
        ], quotas: []))
        try store.upsertWorkspaceConfiguration(
            StoredWorkspaceConfiguration(
                id: "configuration-a", name: "Same name",
                directories: [WorkspaceDirectory(id: "a", name: "Latest A")], updatedAtMilliseconds: 2000
            ),
            matchingWorkspaceIDs: ["old-roots-a", "new-roots-a"], isCurrent: true
        )
        try store.upsertWorkspaceConfiguration(
            StoredWorkspaceConfiguration(
                id: "configuration-b", name: "Same name",
                directories: [WorkspaceDirectory(id: "b", name: "Latest B")], updatedAtMilliseconds: 2000
            ),
            matchingWorkspaceIDs: ["roots-b"], isCurrent: true
        )

        let snapshot = try DashboardQueryService(store: store).snapshot(now: now, calendar: .current)

        for ranking in [snapshot.workspaceUsage.today, snapshot.workspaceUsage.sevenDays,
                        snapshot.workspaceUsage.thirtyDays, snapshot.workspaceUsage.allTime] {
            XCTAssertEqual(ranking.workspaceCount, 2)
            XCTAssertEqual(ranking.entries.map(\.id), ["configuration-a", "configuration-b"])
            XCTAssertEqual(ranking.entries.map(\.tokens), [60, 30])
            XCTAssertEqual(ranking.entries.map(\.rootCount), [1, 1])
            XCTAssertEqual(ranking.entries.map { $0.configuredDirectories.map(\.name) }, [["Latest A"], ["Latest B"]])
            XCTAssertEqual(ranking.entries.map { $0.directories.map(\.name) }, [["Latest A"], ["Latest B"]])
            XCTAssertEqual(ranking.projectCount, 2)
        }
        XCTAssertEqual(try store.totalUsage(), 90)
        XCTAssertEqual(try store.usageEventCount(), 3)
    }

    func testExplicitAliasCanTargetLatestConfigurationWithoutNewUsage() throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let store = try makeStore()
        try store.commit(batch(events: [
            usage("temporary", at: now.addingTimeInterval(-1), total: 40,
                  workspace: WorkspaceIdentity(id: "temporary", name: "Temporary", rootCount: 1))
        ], quotas: []))
        let service = DashboardQueryService(store: store)
        let original = try service.snapshot(now: now, calendar: .current)
        XCTAssertEqual(original.workspaceUsage.allTime.entries.first?.id, "temporary")
        try store.upsertWorkspaceConfiguration(
            StoredWorkspaceConfiguration(
                id: "configured-project", name: "Target",
                directories: [WorkspaceDirectory(id: "target-directory", name: "Current root")],
                updatedAtMilliseconds: 2000
            ),
            matchingWorkspaceIDs: ["old-target-roots"], isCurrent: true
        )
        try store.setWorkspaceAlias(sourceWorkspaceID: "temporary", targetWorkspaceID: "old-target-roots")

        let entry = try XCTUnwrap(service
            .snapshot(now: now, calendar: .current).workspaceUsage.allTime.entries.first)

        XCTAssertEqual(entry.id, "configured-project")
        XCTAssertEqual(entry.name, "Target")
        XCTAssertEqual(entry.configuredDirectories.map(\.name), ["Current root"])
        XCTAssertEqual(entry.tokens, 40)
    }

    func testTaskProjectAssignmentsOverrideSharedRootsAndFollowSubagentLineage() throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let store = try makeStore()
        let project = ProjectIdentity(id: "shared-path", name: "shared")
        let workspace = WorkspaceIdentity(id: "shared-roots", name: "Shared", rootCount: 1)
        let tokensByThread: [String: Int64] = [
            "parent": 40, "child": 20, "grandchild": 10, "assigned-child": 5, "unassigned": 25
        ]
        try store.commit(batch(
            events: tokensByThread.map { threadID, tokens in
                usage(threadID, at: now.addingTimeInterval(-2), total: tokens,
                      project: project, workspace: workspace, threadID: threadID, turnID: "turn")
            },
            quotas: [],
            stateEvents: [
                lifecycle("start", threadID: "parent", turnID: "turn", kind: .started,
                          at: now.addingTimeInterval(-50)),
                lifecycle("end", threadID: "parent", turnID: "turn", kind: .completed,
                          at: now.addingTimeInterval(-5))
            ]
        ))
        let sharedDirectory = WorkspaceDirectory(id: project.id, name: project.name)
        try store.upsertWorkspaceConfiguration(
            StoredWorkspaceConfiguration(
                id: "agent", name: "Shared", directories: [
                    sharedDirectory, WorkspaceDirectory(id: "second-path", name: "second")
                ], updatedAtMilliseconds: 2000
            ), matchingWorkspaceIDs: [], isCurrent: true
        )
        try store.upsertWorkspaceConfiguration(
            StoredWorkspaceConfiguration(
                id: "assistant", name: "Shared", directories: [sharedDirectory],
                updatedAtMilliseconds: 2000
            ), matchingWorkspaceIDs: [workspace.id], isCurrent: true
        )
        let snapshot = try DashboardQueryService(store: store).snapshot(
            now: now,
            calendar: UsageCalendar.utc,
            metadata: .init(
                parentThreadIDsByChildThreadID: [
                    "child": "parent", "grandchild": "child", "assigned-child": "parent"
                ],
                workspaceConfigurationIDsByThreadID: ["parent": "agent", "assigned-child": "assistant"]
            )
        )

        for range in [ActivityRange.today, .sevenDays, .thirtyDays, .allTime] {
            let ranking = snapshot.workspaceUsage.ranking(for: range)
            XCTAssertEqual(ranking.totalTokens, 100)
            XCTAssertEqual(ranking.entries.map(\.id), ["agent", "assistant"])
            XCTAssertEqual(ranking.entries.map(\.tokens), [70, 30])
            let agent = try XCTUnwrap(ranking.entries.first)
            XCTAssertEqual(agent.conversations.map(\.id), [ThreadDisplayIdentifier.make(from: "parent")])
            XCTAssertEqual(agent.subagents.map(\.tokens).sorted(), [10, 20])
            XCTAssertEqual(agent.configuredDirectories.map(\.name), ["shared", "second"])
            XCTAssertEqual(agent.dailyUsage.reduce(0) { $0 + $1.tokens }, 70)
            XCTAssertEqual(agent.conversations.flatMap(\.replies).reduce(0) { $0 + $1.totalTokens }, 70)
            XCTAssertEqual(agent.aiWorktimeMilliseconds, 45_000)
            let assistant = try XCTUnwrap(ranking.entries.last)
            XCTAssertEqual(assistant.subagents.map(\.tokens), [5])
            XCTAssertEqual(assistant.dailyUsage.reduce(0) { $0 + $1.tokens }, 30)
            XCTAssertEqual(assistant.aiWorktimeMilliseconds, 0)
        }
        XCTAssertEqual(try store.usageEvents().map(\.workspace), Array(repeating: workspace, count: 5))
        XCTAssertEqual(try store.totalUsage(), 100)
    }

    func testSameDirectoryUsageIsSeparatedByWorkspaceIdentity() throws {
        let now = Date(timeIntervalSince1970: 20_000)
        let retailSales = ProjectIdentity(id: "retail-path", name: "retail-sales")
        let retailOnly = WorkspaceIdentity(
            id: "workspace-retail-only", name: "retail-sales", rootCount: 1
        )
        let openAPI = WorkspaceIdentity(
            id: "workspace-open-api",
            name: "guide-performance + retail-sales",
            rootCount: 2
        )
        let store = try makeStore()
        try store.commit(batch(events: [
            usage(
                "retail-only", at: now.addingTimeInterval(-2), total: 10,
                project: retailSales, workspace: retailOnly,
                threadID: "retail-thread", turnID: "retail-turn"
            ),
            usage(
                "open-api", at: now.addingTimeInterval(-1), total: 90,
                project: retailSales, workspace: openAPI,
                threadID: "open-api-thread", turnID: "open-api-turn"
            )
        ], quotas: []))

        let ranking = try DashboardQueryService(store: store).snapshot(now: now, calendar: .current)
            .workspaceUsage.ranking(for: .allTime)

        XCTAssertEqual(ranking.workspaceCount, 2)
        XCTAssertEqual(ranking.projectCount, 2)
        XCTAssertEqual(ranking.totalTokens, 100)
        XCTAssertEqual(ranking.entries.map(\.id), ["workspace-open-api", "workspace-retail-only"])
        XCTAssertEqual(ranking.entries.map(\.tokens), [90, 10])
        XCTAssertTrue(ranking.entries.allSatisfy { $0.projects.map(\.name) == ["retail-sales"] })
        XCTAssertTrue(ranking.entries.allSatisfy { $0.directories.map(\.name) == ["retail-sales"] })
        XCTAssertEqual(ranking.entries.map { $0.conversations.count }, [1, 1])
    }

    func testSameNamedSingletonWorkspaceMergesPathAndRepositoryIdentities() throws {
        let now = Date(timeIntervalSince1970: 20_000)
        let projectPath = "shared-project-path"
        let pathBackedWorkspace = WorkspaceIdentity(
            id: "workspace-path-backed", name: "data-work", rootCount: 1
        )
        let repositoryBackedWorkspace = WorkspaceIdentity(
            id: "workspace-repository-backed", name: "data-work", rootCount: 1
        )
        let store = try makeStore()
        try store.commit(batch(events: [
            usage(
                "path-backed", at: now.addingTimeInterval(-2), total: 40,
                project: ProjectIdentity(id: projectPath, name: "data-work"),
                workspace: pathBackedWorkspace,
                threadID: "path-thread", turnID: "path-turn"
            ),
            usage(
                "repository-backed", at: now.addingTimeInterval(-1), total: 60,
                project: ProjectIdentity(
                    id: projectPath,
                    name: "data-work",
                    repositoryID: "shared-repository"
                ),
                workspace: repositoryBackedWorkspace,
                threadID: "repository-thread", turnID: "repository-turn"
            )
        ], quotas: []))

        let ranking = try DashboardQueryService(store: store).snapshot(now: now, calendar: .current)
            .workspaceUsage.ranking(for: .allTime)

        XCTAssertEqual(ranking.workspaceCount, 1)
        XCTAssertEqual(ranking.projectCount, 1)
        XCTAssertEqual(ranking.totalTokens, 100)
        let entry = try XCTUnwrap(ranking.entries.first)
        XCTAssertEqual(entry.id, repositoryBackedWorkspace.id)
        XCTAssertEqual(entry.name, "data-work")
        XCTAssertEqual(entry.tokens, 100)
        XCTAssertEqual(entry.projects.map(\.tokens), [100])
        XCTAssertEqual(entry.conversations.count, 2)
    }

    func testSameNamedSingletonWorkspacesWithDifferentProjectsRemainSeparate() throws {
        let now = Date(timeIntervalSince1970: 20_000)
        let store = try makeStore()
        try store.commit(batch(events: [
            usage(
                "first-copy", at: now.addingTimeInterval(-2), total: 40,
                project: ProjectIdentity(id: "first-path", name: "website"),
                workspace: WorkspaceIdentity(
                    id: "first-workspace", name: "website", rootCount: 1
                ),
                threadID: "first-thread"
            ),
            usage(
                "second-copy", at: now.addingTimeInterval(-1), total: 60,
                project: ProjectIdentity(id: "second-path", name: "website"),
                workspace: WorkspaceIdentity(
                    id: "second-workspace", name: "website", rootCount: 1
                ),
                threadID: "second-thread"
            )
        ], quotas: []))

        let ranking = try DashboardQueryService(store: store).snapshot(now: now, calendar: .current)
            .workspaceUsage.ranking(for: .allTime)

        XCTAssertEqual(ranking.workspaceCount, 2)
        XCTAssertEqual(ranking.projectCount, 2)
        XCTAssertEqual(ranking.entries.map(\.name), ["website", "website"])
        XCTAssertEqual(ranking.entries.map(\.tokens), [60, 40])
    }

    func testExplicitWorkspaceAliasMergesDifferentNamesIntoChosenTarget() throws {
        let now = Date(timeIntervalSince1970: 20_000)
        let temporaryWorkspace = WorkspaceIdentity(
            id: "temporary-new-chat", name: "new-chat", rootCount: 1
        )
        let targetWorkspace = WorkspaceIdentity(
            id: "expectant-father-workspace", name: "expectant-father", rootCount: 1
        )
        let store = try makeStore()
        try store.setWorkspaceAlias(
            sourceWorkspaceID: temporaryWorkspace.id,
            targetWorkspaceID: targetWorkspace.id
        )
        try store.commit(batch(events: [
            usage(
                "temporary-task", at: now.addingTimeInterval(-2), total: 40,
                project: ProjectIdentity(id: "temporary-path", name: "new-chat"),
                workspace: temporaryWorkspace,
                threadID: "temporary-thread"
            ),
            usage(
                "target-task", at: now.addingTimeInterval(-1), total: 60,
                project: ProjectIdentity(id: "target-path", name: "expectant-father"),
                workspace: targetWorkspace,
                threadID: "target-thread"
            )
        ], quotas: []))

        let ranking = try DashboardQueryService(store: store).snapshot(now: now, calendar: .current)
            .workspaceUsage.ranking(for: .allTime)

        XCTAssertEqual(ranking.workspaceCount, 1)
        XCTAssertEqual(ranking.projectCount, 2)
        XCTAssertEqual(ranking.totalTokens, 100)
        let entry = try XCTUnwrap(ranking.entries.first)
        XCTAssertEqual(entry.id, targetWorkspace.id)
        XCTAssertEqual(entry.name, targetWorkspace.name)
        XCTAssertEqual(entry.tokens, 100)
        XCTAssertEqual(entry.conversations.count, 2)
        XCTAssertEqual(Set(entry.projects.map(\.name)), ["new-chat", "expectant-father"])
    }

    func testInferredWorkspaceMergesIntoConfirmedDirectory() throws {
        let now = Date(timeIntervalSince1970: 20_000)
        let project = ProjectIdentity(id: "expectant-path", name: "expectant-father")
        let inferred = try XCTUnwrap(WorkspaceIdentity.inferFromProject(project))
        let confirmed = WorkspaceIdentity(
            id: "confirmed-expectant", name: "expectant-father", rootCount: 1
        )
        let store = try makeStore()
        try store.commit(batch(events: [
            usage(
                "inferred", at: now.addingTimeInterval(-2), total: 70,
                project: project, workspace: inferred, threadID: "inferred-thread"
            ),
            usage(
                "confirmed", at: now.addingTimeInterval(-1), total: 30,
                project: project, workspace: confirmed, threadID: "confirmed-thread"
            )
        ], quotas: []))

        let ranking = try DashboardQueryService(store: store).snapshot(now: now, calendar: .current)
            .workspaceUsage.ranking(for: .allTime)

        XCTAssertEqual(ranking.workspaceCount, 1)
        XCTAssertEqual(ranking.entries.first?.id, confirmed.id)
        XCTAssertEqual(ranking.entries.first?.tokens, 100)
        XCTAssertEqual(ranking.entries.first?.isInferred, false)
        XCTAssertEqual(ranking.entries.first?.conversations.count, 2)
    }

    func testInferredDirectoryUsesRenamedConfigurationAndKeepsOtherPathsSeparate() throws {
        let now = Date(timeIntervalSince1970: 20_000)
        let project = ProjectIdentity(id: "original-path", name: "same-name")
        let other = ProjectIdentity(id: "different-path", name: "same-name")
        let inferred = try XCTUnwrap(WorkspaceIdentity.inferFromProject(project))
        let otherInferred = try XCTUnwrap(WorkspaceIdentity.inferFromProject(other))
        let store = try makeStore()
        try store.upsertWorkspaceConfiguration(StoredWorkspaceConfiguration(
            id: "configured-project", name: "Renamed project",
            directories: [WorkspaceDirectory(id: project.id, name: project.name)],
            updatedAtMilliseconds: 1
        ), matchingWorkspaceIDs: [], isCurrent: true)
        try store.commit(batch(events: [
            usage("original", at: now.addingTimeInterval(-2), total: 70,
                  project: project, workspace: inferred, threadID: "first-thread"),
            usage("other", at: now.addingTimeInterval(-1), total: 30,
                  project: other, workspace: otherInferred, threadID: "second-thread")
        ], quotas: []))
        let snapshot = try DashboardQueryService(store: store).snapshot(now: now, calendar: .current)
        for range in [ActivityRange.today, .sevenDays, .thirtyDays, .allTime] {
            let ranking = snapshot.workspaceUsage.ranking(for: range)
            XCTAssertEqual(ranking.workspaceCount, 2)
            XCTAssertEqual(ranking.entries.map(\.name), ["Renamed project", "same-name"])
            XCTAssertTrue(ranking.entries.allSatisfy { !$0.isInferred })
            XCTAssertEqual(ranking.totalTokens, 100)
        }
    }

    func testBuildsActivityRankingsForTodaySevenThirtyAndAllTimeLocalDayBoundaries() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 7, day: 14, hour: 12
        )))
        let todayStart = calendar.startOfDay(for: now)
        let sevenDayStart = try XCTUnwrap(calendar.date(byAdding: .day, value: -6, to: todayStart))
        let thirtyDayStart = try XCTUnwrap(calendar.date(byAdding: .day, value: -29, to: todayStart))
        let store = try makeStore()
        var activityEvents = [
            activity("skill-today", kind: .skill, name: "swiftui-patterns", at: todayStart.addingTimeInterval(60)),
            activity("skill-seven-edge", kind: .skill, name: "swiftui-patterns", at: sevenDayStart),
            activity("skill-before-seven", kind: .skill, name: "imagegen", at: sevenDayStart.addingTimeInterval(-1)),
            activity("skill-thirty-edge", kind: .skill, name: "imagegen", at: thirtyDayStart),
            activity("skill-before-thirty", kind: .skill, name: "legacy-skill", at: thirtyDayStart.addingTimeInterval(-1)),
            activity("tool-a-1", kind: .tool, name: "alpha", at: todayStart.addingTimeInterval(1)),
            activity("tool-a-2", kind: .tool, name: "alpha", at: todayStart.addingTimeInterval(2)),
            activity("tool-b", kind: .tool, name: "beta", at: todayStart.addingTimeInterval(3)),
            activity("tool-c", kind: .tool, name: "charlie", at: todayStart.addingTimeInterval(4)),
            activity("tool-d", kind: .tool, name: "delta", at: todayStart.addingTimeInterval(5)),
            activity("tool-e", kind: .tool, name: "echo", at: todayStart.addingTimeInterval(6)),
            activity("tool-f", kind: .tool, name: "foxtrot", at: todayStart.addingTimeInterval(7)),
            activity("tool-g", kind: .tool, name: "golf", at: todayStart.addingTimeInterval(8)),
            activity("tool-future", kind: .tool, name: "future", at: calendar.date(byAdding: .day, value: 1, to: todayStart)!)
        ]
        activityEvents += (0..<14).map { index in
            activity(
                "tool-extra-\(index)",
                kind: .tool,
                name: String(format: "tool-%02d", index),
                at: todayStart.addingTimeInterval(TimeInterval(20 + index))
            )
        }
        try store.commit(batch(events: [], quotas: [], activityEvents: activityEvents))

        let snapshot = try DashboardQueryService(store: store).snapshot(now: now, calendar: calendar)
        let today = snapshot.activityRankings.ranking(for: .today)
        let sevenDays = snapshot.activityRankings.ranking(for: .sevenDays)
        let thirtyDays = snapshot.activityRankings.ranking(for: .thirtyDays)
        let allTime = snapshot.activityRankings.ranking(for: .allTime)

        XCTAssertEqual(today.skills.map(\.name), ["swiftui-patterns"])
        XCTAssertEqual(today.skills.map(\.count), [1])
        XCTAssertEqual(today.tools.count, 20)
        XCTAssertFalse(today.tools.contains { $0.name == "future" })
        XCTAssertEqual(sevenDays.skills.map(\.name), ["swiftui-patterns"])
        XCTAssertEqual(sevenDays.skills.map(\.count), [2])
        XCTAssertEqual(thirtyDays.skills.map(\.name), ["imagegen", "swiftui-patterns"],
                       "Ties use ascending normalized names")
        XCTAssertEqual(thirtyDays.skills.map(\.count), [2, 2])
        XCTAssertEqual(allTime.skills.map(\.name), ["imagegen", "swiftui-patterns", "legacy-skill"])
        XCTAssertEqual(allTime.skills.map(\.count), [2, 2, 1])
        XCTAssertEqual(sevenDays.tools.count, 20, "Skills and Tools rankings are capped at Top 20")
        XCTAssertEqual(sevenDays.tools.first?.name, "alpha")
        XCTAssertEqual(sevenDays.tools.first?.count, 2)
        XCTAssertTrue(sevenDays.tools.contains { $0.name == "golf" })
        XCTAssertFalse(sevenDays.tools.contains { $0.name == "tool-13" },
                       "The stable alphabetical tie break determines the twentieth item")
        XCTAssertFalse(sevenDays.tools.contains { $0.name == "future" })
    }

    func testSkillRankingGroupsNamespacesBeforeApplyingTopTwenty() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 8, day: 7, hour: 12
        )))
        var events = (0..<25).map { index in
            let detailName: String
            switch index {
            case 0: detailName = "appkit-interop"
            case 1: detailName = "build-run-debug"
            case 2: detailName = "swiftui-patterns"
            default: detailName = String(format: "detail-%02d", index)
            }
            return activity(
                "grouped-skill-\(index)",
                kind: .skill,
                name: "build-macos-apps:\(detailName)",
                at: now.addingTimeInterval(-1)
            )
        }
        events += (0..<19).flatMap { index in
            (0..<2).map { invocation in
                activity(
                    "standalone-\(index)-\(invocation)",
                    kind: .skill,
                    name: String(format: "standalone-%02d", index),
                    at: now.addingTimeInterval(-1)
                )
            }
        }
        events.append(activity(
            "namespaced-tool",
            kind: .tool,
            name: "server:call",
            at: now.addingTimeInterval(-1)
        ))
        let store = try makeStore()
        try store.commit(batch(events: [], quotas: [], activityEvents: events))

        let ranking = try DashboardQueryService(store: store)
            .snapshot(now: now, calendar: calendar)
            .activityRankings
            .ranking(for: .today)

        XCTAssertEqual(ranking.skills.count, 20)
        XCTAssertEqual(ranking.skills.first?.name, "build-macos-apps")
        XCTAssertEqual(ranking.skills.first?.count, 25)
        XCTAssertEqual(ranking.skills.first?.details.count, 25,
                       "Every sub-skill must contribute before the grouped Top 20 is selected")
        XCTAssertEqual(ranking.skills.first?.details.map(\.count), Array(repeating: 1, count: 25))
        XCTAssertTrue(ranking.skills.first?.details.contains {
            $0.name == "swiftui-patterns"
        } == true)
        XCTAssertEqual(ranking.tools.first?.name, "server:call",
                       "Tools remain ungrouped even when their names contain a namespace")
        XCTAssertTrue(ranking.tools.first?.details.isEmpty == true)
    }

    func testDisplaysLatestRecognizedPlanByItsPublishedName() throws {
        let now = Date(timeIntervalSince1970: 10_000)
        let cases = [
            ("free", "Free"),
            ("go", "Go"),
            ("prolite", "Pro 100"),
            ("pro", "Pro 200"),
            ("promax", "Pro 500"),
            ("team", "Business Standard"),
            ("business", "Business Standard"),
            ("self_serve_business_prolite", "Business Premium"),
            ("self_serve_business_usage_based", "Business 按量计费"),
            ("enterprise", "Enterprise"),
            ("ent26", "Enterprise"),
            ("hc_consumption", "Enterprise"),
            ("law", "Enterprise"),
            ("finserv", "Enterprise"),
            ("enterprise_cbp_automation", "Enterprise 自动化"),
            ("enterprise_cbp_usage_based", "Enterprise 按量计费"),
            ("edu", "Edu"),
            ("education", "Edu"),
            ("edu_plus", "Edu Plus"),
            ("edu_pro", "Edu Pro"),
            ("sci", "Academic Researchers"),
            ("sci_plus", "Academic Researchers Plus"),
            (" PROLITE ", "Pro 100")
        ]
        for (rawPlan, expectedName) in cases {
            let store = try makeStore()
            try store.commit(batch(
                events: [
                    usage("previous-plan", at: now.addingTimeInterval(-1), total: 1, planRaw: "plus"),
                    usage("current-plan", at: now, total: 1, planRaw: rawPlan)
                ],
                quotas: []
            ))

            let snapshot = try DashboardQueryService(store: store).snapshot(now: now, calendar: .current)

            XCTAssertEqual(snapshot.planName, expectedName, rawPlan)
        }
    }

    func testCodexPlanFollowsQuotaOnlyChangesAcrossChannelsAndIgnoresUnconfirmedTiers() throws {
        let now = Date(timeIntervalSince1970: 10_000)
        let store = try makeStore()
        func weekly(_ id: String, _ seconds: TimeInterval, _ raw: String?) -> StoredQuotaEvent {
            StoredQuotaEvent(fingerprint: id, threadID: "thread-1", observation: .init(
                kind: .weekly, observedAtMilliseconds: Int64((10_000 + seconds) * 1000),
                windowMinutes: 10_080, remaining: 0.5, resetsAtMilliseconds: 20_000_000,
                plan: PlanResolver.resolve(rawValue: raw)), sourceKind: .cli)
        }
        try store.commit(batch(events: [
            usage("plus", at: now.addingTimeInterval(-10), total: 1, planRaw: "plus"),
            usage("newer", at: now.addingTimeInterval(-2), total: 1, planRaw: "")
        ], quotas: [
            weekly("older", -20, "free"), weekly("upgrade", -5, "prolite"),
            weekly("inferred", -1, "unknown"), weekly("future", 1, "promax")
        ]))
        let query = DashboardQueryService(store: store)
        for channel in [UsageChannel.all, .codex, .glm, .antigravity, .noneSelected] {
            let current = try query.snapshot(now: now, calendar: .current, channel: channel)
            XCTAssertEqual(current.planName, "Pro 100")
        }
        XCTAssertEqual(try query.snapshot(now: now.addingTimeInterval(2), calendar: .current).planName, "Pro 500")
        XCTAssertEqual(try query.snapshot(now: now.addingTimeInterval(-6), calendar: .current).planName, "Plus")
    }

    func testCodexPlanUsesWeeklyObservationWhenNoUsageHasAnExplicitTier() throws {
        let now = Date(timeIntervalSince1970: 10_000)
        let store = try makeStore()
        try store.commit(batch(events: [usage("unknown", at: now.addingTimeInterval(-2), total: 1, planRaw: "unrecognized")],
                               quotas: [quota("weekly", kind: .weekly, now: now, reset: now.addingTimeInterval(600))]))
        let query = DashboardQueryService(store: store)
        XCTAssertEqual(try query.snapshot(now: now.addingTimeInterval(-1), calendar: .current).planName,
                       DashboardSnapshot.unknownCodexPlan)
        XCTAssertEqual(try query.snapshot(now: now, calendar: .current).planName, "Plus")
    }

    func testLegacyPlanStorageUsesRecognizedRawPlanInsteadOfItsOldFallback() throws {
        let now = Date(timeIntervalSince1970: 10_000)
        let cases: [(PlanResolution, String)] = [
            (.init(kind: .proLite, rawValue: "pro", isInferred: false), "Pro 200"),
            (.init(kind: .free, rawValue: "promax", isInferred: true), "Pro 500")
        ]
        for (storedPlan, expectedName) in cases {
            let store = try makeStore()
            let legacyEvent = StoredUsageEvent(
                fingerprint: "legacy-plan",
                observedAtMilliseconds: 10_000_000,
                threadID: "thread-1",
                sourceKind: .desktop,
                model: "test-model",
                plan: storedPlan,
                usage: .init(uncachedInput: 1, cachedInput: 0, visibleOutput: 0, reasoning: 0),
                sourceFileID: "file-1",
                sourceOffset: 1
            )
            try store.commit(batch(events: [legacyEvent], quotas: []))

            let snapshot = try DashboardQueryService(store: store).snapshot(now: now, calendar: .current)

            XCTAssertEqual(snapshot.planName, expectedName)
        }
    }

    func testAggregateOverflowThrowsInsteadOfWrapping() throws {
        let store = try makeStore()
        try store.commit(batch(
            events: [
                usage("max", at: Date(timeIntervalSince1970: 0), total: Int64.max),
                usage("one", at: Date(timeIntervalSince1970: 3_600), total: 1)
            ],
            quotas: []
        ))

        XCTAssertThrowsError(try DashboardQueryService(store: store).snapshot(
            now: Date(timeIntervalSince1970: 7_200), calendar: .current
        )) { error in
            guard case DashboardQueryError.tokenOverflow = error else {
                return XCTFail("Expected controlled token overflow, got \(error)")
            }
        }
    }

    func testLocalDayBoundariesFollowSpringAndFallDSTTransitions() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let cases = [
            (DateComponents(year: 2026, month: 3, day: 8, hour: 12), 23.0),
            (DateComponents(year: 2026, month: 11, day: 1, hour: 12), 25.0)
        ]

        for (components, expectedDayHours) in cases {
            let now = try XCTUnwrap(calendar.date(from: components))
            let start = calendar.startOfDay(for: now)
            let nextStart = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: start))
            XCTAssertEqual(nextStart.timeIntervalSince(start) / 3_600, expectedDayHours)
            let store = try makeStore()
            try store.commit(batch(
                events: [
                    usage("inside", at: start, total: 1),
                    usage("outside", at: start.addingTimeInterval(-0.001), total: 9)
                ],
                quotas: []
            ))

            let snapshot = try DashboardQueryService(store: store).snapshot(
                now: now, calendar: calendar
            )

            XCTAssertEqual(snapshot.todayTokens, 1)
        }
    }

    func testEmptyAndMalformedSnapshotsUseStableIDLookupWithoutCrashing() {
        let empty = DashboardSnapshot.empty(updatedText: "未刷新")
        XCTAssertEqual(empty.periods.map(\.id), ["today", "sevenDays", "thirtyDays", "allTime"])
        XCTAssertEqual(empty.todayTokens, 0)
        XCTAssertEqual(empty.breakdown.total, 0)

        let malformed = DashboardSnapshot(
            planName: "Free",
            updatedText: "未刷新",
            periods: [PeriodUsage(
                id: "allTime", title: "累计", total: 7,
                uncachedInput: 7, cachedInput: 0, output: 0, reasoning: 0
            )],
            quotas: [],
            models: [],
            dailyUsage: []
        )
        XCTAssertEqual(malformed.todayTokens, 0)
        XCTAssertEqual(malformed.sevenDayTokens, 0)
        XCTAssertEqual(malformed.thirtyDayTokens, 0)
        XCTAssertEqual(malformed.totalTokens, 7)
        XCTAssertEqual(malformed.breakdown.total, 0)
    }

    private func makeStore() throws -> UsageStore {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("DashboardQueryServiceTests-\(UUID().uuidString).sqlite3")
        return try UsageStore(databaseURL: url)
    }

    private func usage(
        _ fingerprint: String,
        at date: Date,
        total: Int64,
        usage: TokenUsageDelta? = nil,
        model: String = "test-model",
        planRaw: String = "plus",
        project: ProjectIdentity = .unknown,
        workspace: WorkspaceIdentity? = nil,
        threadID: String = "thread-1",
        turnID: String? = nil
    ) -> StoredUsageEvent {
        StoredUsageEvent(
            fingerprint: fingerprint,
            observedAtMilliseconds: Int64((date.timeIntervalSince1970 * 1_000).rounded()),
            threadID: threadID,
            turnID: turnID,
            sourceKind: .cli,
            model: model,
            plan: PlanResolver.resolve(rawValue: planRaw),
            usage: usage ?? .init(uncachedInput: total, cachedInput: 0, visibleOutput: 0, reasoning: 0),
            sourceFileID: "file-1",
            sourceOffset: 1,
            project: project,
            workspace: workspace ?? WorkspaceIdentity(
                id: "workspace-\(project.id)",
                name: project.name,
                rootCount: project == .unknown ? 0 : 1
            )
        )
    }

    private func session(
        threadID: String,
        createdAtMilliseconds: Int64? = nil,
        updatedAtMilliseconds: Int64,
        activity: SessionActivityState = .completed,
        activeTurnID: String? = nil
    ) -> StoredSession {
        StoredSession(
            threadID: threadID,
            sourceKind: .cli,
            createdAtMilliseconds: createdAtMilliseconds ?? updatedAtMilliseconds - 1_000,
            updatedAtMilliseconds: updatedAtMilliseconds,
            state: SessionStateSnapshot(
                threadID: threadID,
                activity: activity,
                archive: .active,
                childEdgeStatus: nil,
                activeTurnID: activeTurnID,
                lastActivityAtMilliseconds: updatedAtMilliseconds,
                lastActivityEventKey: "\(threadID):1",
                archiveObservedAtMilliseconds: nil
            ),
            lastModel: "test-model",
            lastPlan: .plus,
            sourceFileID: "file-1"
        )
    }

    private func quota(
        _ fingerprint: String,
        kind: QuotaKind,
        now: Date,
        reset: Date?
    ) -> StoredQuotaEvent {
        StoredQuotaEvent(
            fingerprint: fingerprint,
            threadID: "thread-1",
            observation: QuotaObservation(
                kind: kind,
                observedAtMilliseconds: Int64((now.timeIntervalSince1970 * 1_000).rounded()),
                windowMinutes: kind == .fiveHour ? 300 : 10_080,
                remaining: 0.75,
                resetsAtMilliseconds: reset.map { Int64(($0.timeIntervalSince1970 * 1_000).rounded()) },
                plan: PlanResolver.resolve(rawValue: "plus")
            ),
            sourceKind: .cli
        )
    }

    private func activity(
        _ fingerprint: String,
        kind: ActivityKind,
        name: String,
        at date: Date,
        threadID: String = "thread-1",
        turnID: String? = "turn-1"
    ) -> StoredActivityEvent {
        StoredActivityEvent(
            fingerprint: fingerprint,
            observedAtMilliseconds: Int64((date.timeIntervalSince1970 * 1_000).rounded()),
            threadID: threadID,
            turnID: turnID,
            kind: kind,
            name: name,
            sourceKind: .cli,
            sourceFileID: "file-1",
            sourceOffset: 1
        )
    }

    private func lifecycle(
        _ fingerprint: String,
        threadID: String,
        turnID: String,
        kind: SessionLifecycleKind,
        at date: Date
    ) -> StoredSessionStateEvent {
        StoredSessionStateEvent(
            fingerprint: fingerprint,
            threadID: threadID,
            turnID: turnID,
            observedAtMilliseconds: Int64((date.timeIntervalSince1970 * 1_000).rounded()),
            kind: kind,
            sourceFileID: "file-1",
            sourceOffset: 1
        )
    }

    private func batch(
        events: [StoredUsageEvent],
        quotas: [StoredQuotaEvent],
        stateEvents: [StoredSessionStateEvent] = [],
        activityEvents: [StoredActivityEvent] = [],
        sessions: [StoredSession] = []
    ) -> ImportBatch {
        ImportBatch(
            file: FileCheckpoint(
                fileID: "file-1", deviceID: 1, inode: 1,
                path: "/synthetic/dashboard.jsonl", fileSize: 10, committedOffset: 10,
                generation: 0, threadID: "thread-1", lastRecordAtMilliseconds: nil,
                lastSuccessAtMilliseconds: nil, formatStatus: "supported", lastError: nil
            ),
            usageEvents: events,
            quotaEvents: quotas,
            stateEvents: stateEvents,
            activityEvents: activityEvents,
            sessions: sessions,
            threadCheckpoints: []
        )
    }
}

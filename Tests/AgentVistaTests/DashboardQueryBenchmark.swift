#if DASHBOARD_BENCHMARK
import Darwin
import XCTest
@testable import AgentVista

/// Opt-in query benchmarks. Keep the fixture and checks identical when comparing implementations.
final class DashboardQueryBenchmark: XCTestCase {
    // First selection after startup, while the importer owns the writer.
    @MainActor
    func testFirstCodexSelection() async throws {
        try await measureFirstSelection(.codex, expectedTokens: 7_500_000)
    }

    @MainActor
    func testFirstAntigravitySelection() async throws {
        try await measureFirstSelection(.antigravity, expectedTokens: 2_500_000)
    }

    @MainActor
    private func measureFirstSelection(_ provider: UsageProvider, expectedTokens: Int) async throws {
        let channel = UsageChannel(providers: [provider])
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("fixture.sqlite")
        _ = try UsageStore(databaseURL: url)
        try seed(SQLiteDatabase(url: url))
        let (entered, signal) = AsyncStream<Void>.makeStream()
        let client = try LiveDashboardDataClient(
            codexRootURL: root.appendingPathComponent("codex"),
            databaseURL: url, now: { Date(timeIntervalSince1970: 1_810_368_000) },
            calendar: UsageCalendar.utc,
            firstSubscriptionDate: { Date(timeIntervalSince1970: 1_800_000_030) },
            beforeImport: { scope in
                guard scope == .foreground else { return }
                signal.yield()
                signal.finish()
                try? await Task.sleep(for: .seconds(3))
            }
        )
        let store = DashboardStore(client: client, automaticRefreshEnabled: false)
        let start = ProcessInfo.processInfo.systemUptime
        await store.loadCached()
        let firstPaint = ProcessInfo.processInfo.systemUptime
        XCTAssertEqual(store.snapshot?.totalTokens, 10_000_000)
        let refresh = Task { try await client.refreshUsage() }
        for await _ in entered { break }
        let click = ProcessInfo.processInfo.systemUptime
        store.selectChannel(channel)
        while store.snapshot?.channel != channel && ProcessInfo.processInfo.systemUptime - click < 45 {
            try await Task.sleep(for: .milliseconds(5))
        }
        let visible = ProcessInfo.processInfo.systemUptime
        XCTAssertEqual(store.snapshot?.channel, channel)
        XCTAssertEqual(store.snapshot?.totalTokens, expectedTokens)
        XCTAssertEqual(store.snapshot?.workspaceUsage.allTime.totalTokens, expectedTokens)
        XCTAssertEqual(store.aggregateSnapshot?.totalTokens, 10_000_000)
        print("DASH_BENCH initial_ms=\(Int((firstPaint - start) * 1000)) first_\(provider.rawValue)_ms=\(Int((visible - click) * 1000))")
        refresh.cancel()
        _ = await refresh.result
    }

    /// Bypass DashboardStore and its startup tasks. A shared read/write queue
    /// would add the entire simulated import to the first request.
    @MainActor
    func testUncachedQueriesDuringImport() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("fixture.sqlite")
        _ = try UsageStore(databaseURL: url)
        try seed(SQLiteDatabase(url: url))
        let (entered, signal) = AsyncStream<Void>.makeStream()
        let client = try LiveDashboardDataClient(
            codexRootURL: root.appendingPathComponent("codex"), databaseURL: url,
            now: { Date(timeIntervalSince1970: 1_810_368_000) }, calendar: UsageCalendar.utc,
            firstSubscriptionDate: { Date(timeIntervalSince1970: 1_800_000_030) },
            beforeImport: { _ in
                signal.finish()
                try? await Task.sleep(for: .seconds(15))
            }
        )
        let refresh = Task { try await client.refreshUsage() }
        defer { refresh.cancel() }
        for await _ in entered { break }
        let cases: [(UsageChannel, Int, String)] = [
            (.codex, 7_500_000, "codex"), (.antigravity, 2_500_000, "antigravity"), (.all, 10_000_000, "all")
        ]
        for (channel, tokens, name) in cases {
            let start = ProcessInfo.processInfo.systemUptime
            guard case .loaded(let snapshot, _) = try await client.loadCached(channel: channel) else {
                return XCTFail("Expected a snapshot")
            }
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            XCTAssertEqual(snapshot.channel, channel)
            XCTAssertEqual(snapshot.totalTokens, tokens)
            XCTAssertEqual(snapshot.workspaceUsage.allTime.totalTokens, tokens)
            print("DASH_BENCH uncached_\(name)_ms=\(Int(elapsed * 1000))")
        }
        refresh.cancel()
        guard case .failure(let error) = await refresh.result, error is CancellationError else {
            return XCTFail("Queries waited for the paused importer")
        }
    }

    // Start an uncached channel read as soon as the aggregate acquires the reader.
    // Compare idle and active WAL traffic without changing the measured usage rows.
    @MainActor
    func testConcurrentChannelQueries() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("fixture.sqlite")
        _ = try UsageStore(databaseURL: url)
        let db = try SQLiteDatabase(url: url)
        try seed(db)
        try db.execute(sql: "CREATE TABLE benchmark_writes (payload BLOB NOT NULL)")
        let (entries, signal) = AsyncStream<Double>.makeStream()
        defer { signal.finish() }
        var times = entries.makeAsyncIterator()
        let client = try LiveDashboardDataClient(
            codexRootURL: root.appendingPathComponent("synthetic-codex"), databaseURL: url,
            now: { Date(timeIntervalSince1970: 1_810_368_000) }, calendar: UsageCalendar.utc,
            firstSubscriptionDate: { Date(timeIntervalSince1970: 1_800_000_030) },
            beforeQuery: { signal.yield(ProcessInfo.processInfo.systemUptime) }
        )
        func now() -> Double { ProcessInfo.processInfo.systemUptime }
        func ms(_ seconds: Double) -> Int { Int((seconds * 1000).rounded()) }
        _ = try await client.loadCached()
        _ = await times.next()
        let cases: [(UsageChannel, Int, String)] = [(.codex, 7_500_000, "codex"), (.antigravity, 2_500_000, "antigravity")]
        for writing in [false, true] {
            let writer = Task.detached { () throws -> Int in
                guard writing else { return 0 }
                let conn = try SQLiteDatabase(url: url)
                var commits = 0
                while !Task.isCancelled {
                    try conn.execute(sql: "INSERT INTO benchmark_writes VALUES(zeroblob(4096))")
                    commits += 1
                    try? await Task.sleep(for: .milliseconds(10))
                }
                return commits
            }
            defer { writer.cancel() }
            for run in 1...5 {
                for (channel, expected, name) in cases {
                    let solo = now()
                    guard case .loaded(let baseline, _) = try await client.loadCached(channel: channel) else {
                        return XCTFail("Expected a baseline")
                    }
                    let soloMS = ms(now() - solo)
                    _ = await times.next()
                    XCTAssertEqual(baseline.totalTokens, expected)
                    let all = Task { try await client.loadCached() }
                    guard let first = await times.next() else { return XCTFail("Expected all to have acquired reader") }
                    let click = now()
                    guard case .loaded(let result, _) = try await client.loadCached(channel: channel) else {
                        return XCTFail("Expected a channel result")
                    }
                    let done = now()
                    guard let start = await times.next() else { return XCTFail("Expected channel to have acquired reader") }
                    guard case .loaded(let aggregate, _) = try await all.value else { return XCTFail("Missing aggregate") }
                    XCTAssertEqual(aggregate.totalTokens, 10_000_000)
                    XCTAssertEqual(result.totalTokens, expected)
                    XCTAssertEqual(result.workspaceUsage.allTime.totalTokens, expected)
                    XCTAssertEqual(result.modelUsage.allTime.totalTokens, expected)
                    XCTAssertEqual(result.channel, channel)
                    print("DASH_QUEUE writer=\(writing) run=\(run) channel=\(name) solo=\(soloMS) delay=\(ms(click-first)) wait=\(ms(start-click)) work=\(ms(done-start)) total=\(ms(done-click))")
                }
            }
            writer.cancel()
            let count = try await writer.value
            print("DASH_QUEUE writer=\(writing) commits=\(count)")
            if writing { XCTAssertGreaterThan(count, 0) }
        }
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        print("DASH_QUEUE peakRSS=\(usage.ru_maxrss)")
    }

    private actor ReadCounter {
        private var value = 0

        func record() { value += 1 }

        func drain() -> Int {
            defer { value = 0 }
            return value
        }
    }

    private func seedSourceFiles(_ writer: UsageStore) throws {
        try seed(writer.database)
        try writer.database.execute(sql: """
            UPDATE usage_events SET source_file_id =
              (CASE WHEN provider='codex' THEN 'file:' ELSE 'agy-file:' END) || thread_id
            """)
    }

    private func bindAllWorkspaces(_ writer: UsageStore) throws {
        for n in 0..<50 {
            let id = String(format: "%064d", n)
            try writer.upsertWorkspaceConfiguration(
                .init(id: id, name: "workspace-\(n)", directories: [], updatedAtMilliseconds: 1),
                matchingWorkspaceIDs: [id], isCurrent: true
            )
        }
    }

    func testCodexBindingCandidates() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try UsageStore(databaseURL: url)
        try seedSourceFiles(writer)
        let ids = Set((0..<1_000).map { n in
            (n % 4 == 3 ? "agy-file:" : "file:") + String(format: "thread-%036d", n)
        })
        for bound in [false, true] {
            if bound { try bindAllWorkspaces(writer) }
            for run in 0...5 {
                let start = ProcessInfo.processInfo.systemUptime
                let candidates = try writer.unboundCodexWorkspaceUsage(fileIDs: ids)
                let grouped = Dictionary(grouping: candidates, by: \.sourceFileID)
                let elapsed = (ProcessInfo.processInfo.systemUptime - start) * 1_000
                let agy = grouped.filter { $0.key.hasPrefix("agy-file:") }.values.reduce(0) { $0 + $1.count }
                XCTAssertEqual(candidates.count, bound ? 0 : 75_000)
                XCTAssertEqual(agy, 0)
                print("DASH_BIND bound=\(bound) run=\(run) count=\(candidates.count) agy=\(agy) ms=\(Int(elapsed.rounded()))")
            }
        }
    }

    @MainActor
    func testSelectedChannelRefresh() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let codex = root.appendingPathComponent("codex")
        let roots = AntigravitySourceRoots(home: root)
        for dir in [codex, roots.ide, roots.cli, roots.orca] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let url = root.appendingPathComponent("temp.sqlite")
        let writer = try UsageStore(databaseURL: url)
        try seedSourceFiles(writer)
        let counts = ReadCounter()
        let client = try LiveDashboardDataClient(
            codexRootURL: codex, databaseURL: url,
            now: { Date(timeIntervalSince1970: 1_810_368_000) }, calendar: UsageCalendar.utc,
            firstSubscriptionDate: { Date(timeIntervalSince1970: 1_800_000_030) },
            antigravityRoots: roots,
            antigravityPreferences: { AntigravityPreferences(isCollectionEnabled: true) },
            beforeQuery: { await counts.record() }
        )
        let store = DashboardStore(client: client, automaticRefreshEnabled: false)
        func clock() -> Double { ProcessInfo.processInfo.systemUptime }
        func settle(_ channel: UsageChannel) async throws {
            let start = clock()
            while (store.isChannelLoading || store.snapshot?.channel != channel) && clock() - start < 8 {
                try await Task.sleep(for: .milliseconds(1))
            }
            XCTAssertFalse(store.isChannelLoading)
            XCTAssertEqual(store.snapshot?.channel, channel)
        }
        await store.loadCached()
        for channel in [UsageChannel.codex, .antigravity, .all] {
            store.selectChannel(channel)
            try await settle(channel)
        }
        let cases: [(UsageChannel, String, Int)] = [(.all, "all", 10_000_000),
            (.codex, "codex", 7_500_000), (.antigravity, "antigravity", 2_500_000)]
        for bound in [false, true] {
            if bound { try bindAllWorkspaces(writer) }
            for run in 0...5 {
                for offset in 0..<3 {
                    let (channel, name, expected) = cases[(run + offset) % 3]
                    store.selectChannel(channel)
                    try await settle(channel)
                    _ = await counts.drain()
                    let t0 = clock()
                    await store.refreshUsage()
                    let t1 = clock()
                    try await settle(channel)
                    let t2 = clock()
                    let calls = await counts.drain()
                    XCTAssertEqual(store.snapshot?.totalTokens, expected)
                    XCTAssertEqual(store.snapshot?.modelUsage.allTime.totalTokens, expected)
                    XCTAssertEqual(store.snapshot?.workspaceUsage.allTime.totalTokens, expected)
                    XCTAssertEqual(store.aggregateSnapshot?.totalTokens, 10_000_000)
                    if case .loaded = store.state {} else { XCTFail("Expected a healthy refresh") }
                    XCTAssertEqual(calls, 1)
                    print("DASH_REFRESH bound=\(bound) run=\(run) channel=\(name) reads=\(calls) before=\(Int(((t1-t0)*1000).rounded())) after=\(Int(((t2-t1)*1000).rounded())) total=\(Int(((t2-t0)*1000).rounded()))")
                }
            }
        }
        var memory = rusage()
        getrusage(RUSAGE_SELF, &memory)
        print("DASH_MEMORY selected_refresh peakRSS=\(memory.ru_maxrss)")
    }

    func testFullHistory() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let store = try UsageStore(databaseURL: url)
        try seed(SQLiteDatabase(url: url))
        let service = DashboardQueryService(store: store)
        let now = Date(timeIntervalSince1970: 1_810_368_000)
        let start = Date(timeIntervalSince1970: 1_800_000_030)
        let calendar = UsageCalendar.utc
        var samples: [Double] = []
        for run in 0...5 {
            let begin = ProcessInfo.processInfo.systemUptime
            let snapshot = try service.snapshot(now: now, calendar: calendar, firstSubscriptionDate: start)
            let elapsed = 1_000 * (ProcessInfo.processInfo.systemUptime - begin)
            if run > 0 { samples.append(elapsed) }
            XCTAssertEqual(snapshot.workspaceUsage.allTime.totalTokens, 10_000_000)
            XCTAssertEqual(snapshot.modelUsage.allTime.totalTokens, 10_000_000)
            XCTAssertEqual(snapshot.dailyUsage.reduce(0) { $0 + $1.total }, 10_000_000)
            XCTAssertEqual(snapshot.subscriptionCycleUsage.reduce(0) { $0 + $1.total }, 9_999_900)
            XCTAssertEqual(snapshot.providerUsage.map(\.allTimeTokens), [7_500_000, 2_500_000])
        }
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        print("DASH_BENCH ms=\(samples.map { Int($0) }) median=\(Int(samples.sorted()[2])) peakRSS=\(usage.ru_maxrss)")
        try measureStages(store: store, now: now, start: start, calendar: calendar)
    }

    // Compare the same committed inputs with a new service and a long-lived
    // reader. Change the cutoff every time, even on unrelated WAL commits.
    func testRepeatedFullHistory() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try UsageStore(databaseURL: url)
        let db = writer.database
        try seed(db)
        try db.execute(sql: "CREATE TABLE benchmark_writes (n INTEGER)")
        let reader = try UsageReader(readOnlyURL: url)
        let service = DashboardQueryService(store: reader)
        var now = Date(timeIntervalSince1970: 1_810_368_000)
        func measure(_ query: DashboardQueryService) throws -> (DashboardSnapshot, Int) {
            let begin = ProcessInfo.processInfo.systemUptime
            let snapshot = try query.snapshot(
                now: now, calendar: UsageCalendar.utc, firstSubscriptionDate: Date(timeIntervalSince1970: 1_800_000_030)
            )
            return (snapshot, Int(1000 * (ProcessInfo.processInfo.systemUptime - begin)))
        }
        _ = try measure(service)
        for run in 1...5 {
            now.addTimeInterval(1)
            try db.execute(sql: """
                INSERT INTO usage_events(
                    fingerprint, observed_at_ms, thread_id, turn_id, source_kind, provider, model,
                    plan, plan_raw, plan_is_inferred, uncached_input_tokens, cached_input_tokens,
                    visible_output_tokens, reasoning_tokens, total_tokens, source_file_id, source_offset)
                VALUES (?, ?, 'tail', 'active', 'cli', 'codex', 'gpt-5.5',
                    'plus', 'plus', 0, 50, 20, 20, 10, 100, 'fixture', ?)
                """, bindings: [.text("append-\(run)"), .integer(DashboardQueryWindow.milliseconds(for: now)), .integer(Int64(run))])
            let (changed, appendMS) = try measure(service)
            let (reference, coldMS) = try measure(DashboardQueryService(store: reader))
            try db.execute(sql: "INSERT INTO benchmark_writes VALUES (1)")
            now.addTimeInterval(1)
            let (unchanged, reuseMS) = try measure(service)
            for result in [changed, unchanged] {
                XCTAssertEqual(result.workspaceUsage.allTime.totalTokens, 10_000_000 + 100 * run)
                XCTAssertTrue(result.workspaceUsage == reference.workspaceUsage)
                XCTAssertTrue(result.modelUsage == reference.modelUsage)
                XCTAssertEqual(result.providerUsage.map(\.allTimeTokens), reference.providerUsage.map(\.allTimeTokens))
                XCTAssertEqual(result.dailyUsage.map(\.total), reference.dailyUsage.map(\.total))
                XCTAssertEqual(result.subscriptionCycleUsage.map(\.total), reference.subscriptionCycleUsage.map(\.total))
            }
            print("DASH_BENCH run=\(run) fresh=\(coldMS) append=\(appendMS) unchanged=\(reuseMS)")
        }
    }

    private func measureStages(store: UsageStore, now: Date, start: Date, calendar: Calendar) throws {
        var last = ProcessInfo.processInfo.systemUptime
        func mark(_ stage: String) {
            let uptime = ProcessInfo.processInfo.systemUptime
            print("DASH_BENCH \(stage) ms=\(Int((uptime - last) * 1000))")
            last = uptime
        }
        let window = try DashboardQueryWindow(
            now: now, calendar: calendar, usageCalendar: nil, firstSubscriptionDate: start
        )
        let events = try store.usageEvents()
        mark("read")
        let rows = DashboardUsageRows(events, window: window)
        mark("partition")
        let activity = try ActivityRankingQuery(store: store, window: window, channel: .all)
        let workspace = try WorkspaceUsageQuery(store: store, window: window, channel: .all).analyze(
            rows: rows, window: window, channel: .all, metadata: .init(), activityCounts: activity.counts
        )
        mark("workspace")
        let quota = try DashboardQuotaQuery(
            store: store, channel: .all, rows: rows, window: window, antigravityQuotas: []
        ).analyze()
        mark("quota")
        let trends = UsageTrendAnalysis(rows: rows, window: window, consumption: quota.consumption)
        _ = try trends.periods(worktimeByPeriodID: workspace.worktimeByPeriodID)
        _ = try trends.days(quotaDays: quota.days)
        mark("days")
        _ = try trends.subscriptionCycles()
        mark("subscription")
        _ = try activity.rankings()
        _ = try ModelUsageAnalysis.rankings(for: rows)
        _ = try ModelUsageAnalysis.providerSummaries(for: rows)
        mark("other")
    }

    // 120 days, two providers, 1,000 threads, 10,000 turns and 100,000 events.
    private func seed(_ db: SQLiteDatabase) throws {
        try db.execute(sql: """
            WITH RECURSIVE series(n) AS (SELECT 0 UNION ALL SELECT n+1 FROM series WHERE n < 99999)
            INSERT INTO usage_events(
              fingerprint, observed_at_ms, thread_id, turn_id, source_kind, provider, model,
              plan, plan_raw, plan_is_inferred, uncached_input_tokens, cached_input_tokens,
              visible_output_tokens, reasoning_tokens, total_tokens, source_file_id, source_offset,
              project_id, project_name, workspace_id, workspace_name, workspace_root_count)
            SELECT printf('%064d',n), 1800000000000+n*103680, printf('thread-%036d',n/100),
                   printf('turn-%036d',n/10),
                   CASE WHEN n/100%4=3 THEN 'antigravityIDE' ELSE 'cli' END,
                   CASE WHEN n/100%4=3 THEN 'antigravity' ELSE 'codex' END,
                   CASE WHEN n/100%4=3 THEN 'gemini-3.1-pro' ELSE 'gpt-5.5' END,
                   'plus','plus',0,50,20,20,10,100,'fixture',n,
                   printf('%064d',n/100%50),'project-'||(n/100%50),
                   printf('%064d',n/100%50),'workspace-'||(n/100%50),1 FROM series
            """)
        try db.execute(sql: """
            INSERT INTO activity_events(fingerprint, observed_at_ms, thread_id, turn_id, kind,
                                        name, source_kind, provider, source_file_id, source_offset)
            SELECT fingerprint,observed_at_ms,thread_id,turn_id,
                   CASE WHEN source_offset%10=0 THEN 'skill' ELSE 'tool' END,
                   'action-'||(source_offset%37),source_kind,provider,source_file_id,source_offset
            FROM usage_events WHERE source_offset%5=0
            """)
        try db.execute(sql: """
            INSERT INTO quota_snapshots(fingerprint,observed_at_ms,thread_id,kind,window_minutes,
                                        remaining,resets_at_ms,plan,plan_raw,plan_is_inferred,source_kind)
            SELECT fingerprint,observed_at_ms,thread_id,'weekly',10080,
                   1.0-(source_offset%5800)/5800.0,1800000000000+(source_offset/5800+1)*601344000,
                   plan,plan_raw,plan_is_inferred,source_kind
            FROM usage_events WHERE provider='codex' AND source_offset%25=0
            """)
    }
}
#endif

import Foundation
import XCTest
@testable import AgentVista

final class AntigravityImporterTests: XCTestCase {
    private let firstID = "11111111-1111-4111-8111-111111111111"
    private let secondID = "22222222-2222-4222-8222-222222222222"
    private let thirdID = "33333333-3333-4333-8333-333333333333"

    func testDiscoveryFindsThreeRootsAndDeduplicatesConversationIDs() throws {
        let home = try temporaryDirectory()
        let roots = AntigravitySourceRoots(home: home)
        let old = Date(timeIntervalSince1970: 1_700_000_000)
        let new = old.addingTimeInterval(100)
        _ = try transcript(at: roots.ide, id: firstID, modified: old)
        _ = try transcript(at: roots.cli, id: secondID, modified: old)
        let orcaRoot = roots.orca.appendingPathComponent("session-1")
        let duplicate = try transcript(at: orcaRoot, id: firstID, modified: new)
        _ = try transcript(at: orcaRoot, id: thirdID, modified: new)

        let sources = try AntigravitySourceDiscovery(roots: roots).discover(scope: .history, now: new)
        XCTAssertEqual(Set(sources.map(\.threadID)), Set(["agy:\(firstID)", "agy:\(secondID)", "agy:\(thirdID)"]))
        XCTAssertEqual(sources.first { $0.threadID == "agy:\(firstID)" }?.url.resolvingSymlinksInPath(), duplicate.resolvingSymlinksInPath())
        XCTAssertEqual(sources.first { $0.threadID == "agy:\(firstID)" }?.kind, .antigravityOrca)
        XCTAssertEqual(sources.first { $0.threadID == "agy:\(secondID)" }?.kind, .antigravityCLI)
    }

    func testForegroundUsesTranscriptModificationTimeNotAncestorDirectory() throws {
        let home = try temporaryDirectory()
        let roots = AntigravitySourceRoots(home: home)
        let now = Date(timeIntervalSince1970: 1_700_060_000)
        let old = now.addingTimeInterval(-3 * 86_400)
        let recent = now.addingTimeInterval(-30)
        let orcaRoot = roots.orca.appendingPathComponent("session-1")
        _ = try transcript(at: orcaRoot, id: firstID, modified: recent)
        _ = try transcript(at: roots.ide, id: secondID, modified: old)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: orcaRoot.path)

        let sources = try AntigravitySourceDiscovery(roots: roots).discover(scope: .foreground, now: now)
        XCTAssertTrue(sources.contains { $0.threadID == "agy:\(firstID)" })
    }

    func testDecoderReadsOnlyWhitelistedMetadataAndSplitsTokens() throws {
        let json = #"{"type":"PLANNER_RESPONSE","step_index":2,"created_at":"2026-01-01T00:00:01Z","model":"gemini-test-high","input_tokens":11,"cache_read_tokens":5,"output_tokens":7,"thinking_tokens":3,"content":"secret reply","thinking":"secret thinking","tool_calls":[{"name":"read_file","args":{"Path":"/synthetic/skills/example-skill/SKILL.md","Content":"secret input"}},{"name":"run_command","args":{"CommandLine":"secret command"}}]}"#
        let event = try XCTUnwrap(AntigravityEventDecoder().decode(line: Data(json.utf8)))
        XCTAssertEqual(event.usage, TokenUsageDelta(uncachedInput: 11, cachedInput: 5, visibleOutput: 4, reasoning: 3))
        XCTAssertEqual(event.toolCalls.map(\.name), ["read_file", "run_command"])
        XCTAssertEqual(event.toolCalls.first?.skillName, "example-skill")
        XCTAssertEqual(event.toolCalls.last?.paths, [])
        XCTAssertTrue(event.hasToolCalls)
    }

    func testPathLikeModelAndToolIdentifiersDoNotEnterStatistics() async throws {
        let home = try temporaryDirectory()
        let roots = AntigravitySourceRoots(home: home)
        let url = try transcript(at: roots.ide, id: firstID, modified: Date())
        let line = #"{"type":"PLANNER_RESPONSE","step_index":1,"created_at":"2026-01-01T00:00:01Z","model":"/synthetic/private-model","input_tokens":10,"tool_calls":[{"name":"/synthetic/private-tool"},{"name":"read_file","args":{"Path":"/synthetic/skills/example-skill/SKILL.md"}}]}"#
        try Data((line + "\n").utf8).write(to: url)
        let databaseURL = home.appendingPathComponent("test.sqlite")
        let store = try UsageStore(databaseURL: databaseURL)
        let result = await AntigravityImporter(roots: roots, store: store).refresh(scope: .history)
        XCTAssertTrue(result.issues.isEmpty)
        XCTAssertEqual(try store.totalUsage(), 10)
        XCTAssertEqual(try store.activityCounts(kind: .tool).map(\.name), ["read_file"])
        XCTAssertEqual(try store.activityCounts(kind: .skill).map(\.name), ["example-skill"])
        let database = try SQLiteDatabase(url: databaseURL)
        let models = try database.query(sql: "SELECT DISTINCT model FROM usage_events")
        XCTAssertEqual(models.compactMap { $0["model"]?.string }, ["unknown"])

        let decoder = AntigravityEventDecoder()
        for identifier in ["file:///synthetic/private", "C:/synthetic/private", "namespace/../private"] {
            let object: [String: Any] = ["type": "PLANNER_RESPONSE", "step_index": 2,
                                         "created_at": "2026-01-01T00:00:02Z", "model": identifier,
                                         "tool_calls": [["name": identifier]]]
            let event = try XCTUnwrap(decoder.decode(line: JSONSerialization.data(withJSONObject: object)))
            XCTAssertNil(event.model)
            XCTAssertTrue(event.toolCalls.isEmpty)
        }
        let valid = #"{"type":"PLANNER_RESPONSE","step_index":3,"created_at":"2026-01-01T00:00:03Z","model":"google/gemini-4-hydrogen","tool_calls":[{"name":"functions.exec"}]}"#
        let event = try XCTUnwrap(decoder.decode(line: Data(valid.utf8)))
        XCTAssertEqual(event.model, "google/gemini-4-hydrogen")
        XCTAssertEqual(event.toolCalls.map(\.name), ["functions.exec"])
    }

    func testEarlyHistoryReuseIsOneShotAndVerifiesNewFilesAndAppends() async throws {
        let home = try temporaryDirectory()
        let roots = AntigravitySourceRoots(home: home)
        let store = try UsageStore(databaseURL: home.appendingPathComponent("test.sqlite"))
        let importer = AntigravityImporter(roots: roots, store: store)
        let sources = UsageSources([AntigravityUsageSource(
            importer: importer, preferences: { .init(isCollectionEnabled: true) }, now: Date.init
        )])
        _ = try await sources.run(.refresh(.history), earlyOnly: true)
        for scope in [ImportScope.foreground, .history] {
            let reused = try await sources.run(.refresh(scope))
            XCTAssertTrue(reused.isEmpty)
        }
        let regular = try await sources.run(.refresh(.foreground))
        XCTAssertNotNil(regular[.antigravity])
        _ = try await sources.run(.refresh(.history), earlyOnly: true)
        let url = try transcript(at: roots.ide, id: firstID, modified: Date())
        let first = #"{"type":"PLANNER_RESPONSE","step_index":1,"created_at":"2026-01-01T00:00:01Z","model":"gemini-test","input_tokens":10}"#
        try Data((first + "\n").utf8).write(to: url)
        _ = try await sources.run(.refresh(.foreground))
        XCTAssertEqual(try store.totalUsage(), 10)
        _ = try await sources.run(.refresh(.history), earlyOnly: true)
        let skipped = try await sources.run(.refresh(.foreground))
        XCTAssertTrue(skipped.isEmpty)
        let second = #"{"type":"PLANNER_RESPONSE","step_index":2,"created_at":"2026-01-01T00:00:02Z","model":"gemini-test","input_tokens":10}"#
        try append(second + "\n", to: url)
        _ = try await sources.run(.refresh(.history))
        XCTAssertEqual(try store.totalUsage(), 20)
    }

    func testIncrementalImportRetainsPartialLinesAndDoesNotDoubleCount() async throws {
        let home = try temporaryDirectory()
        let roots = AntigravitySourceRoots(home: home)
        let url = try transcript(at: roots.ide, id: firstID, modified: Date())
        let user = #"{"type":"USER_INPUT","step_index":0,"created_at":"2026-01-01T00:00:00Z"}"# + "\n"
        let planner = #"{"type":"PLANNER_RESPONSE","step_index":1,"created_at":"2026-01-01T00:00:01Z","model":"gemini-test","input_tokens":10,"cache_read_tokens":5,"output_tokens":8,"tool_calls":[{"name":"read_file","args":{"Path":"/synthetic/skills/example-skill/SKILL.md"}}]}"# + "\n"
        let last = #"{"type":"PLANNER_RESPONSE","step_index":2,"created_at":"2026-01-01T00:00:02Z","model":"gemini-test","input_tokens":3,"cache_read_tokens":2,"output_tokens":1,"tool_calls":[]}"#
        let split = last.index(last.startIndex, offsetBy: last.count / 2)
        try Data((user + planner + last[..<split]).utf8).write(to: url)
        let store = try UsageStore(databaseURL: home.appendingPathComponent("test.sqlite"))
        let importer = AntigravityImporter(roots: roots, store: store)

        let first = await importer.refresh(scope: .history)
        XCTAssertTrue(first.issues.isEmpty)
        XCTAssertEqual(try store.totalUsage(), 23)
        XCTAssertEqual(try store.fileCheckpoint(fileID: "agy-file:\(firstID)")?.committedOffset, Int64((user + planner).utf8.count))
        XCTAssertEqual(try store.sessions().first?.activity, .running)
        XCTAssertEqual(try store.activityCounts(kind: .skill).first?.name, "example-skill")

        try append(String(last[split...]) + "\n", to: url)
        let second = await importer.refresh(scope: .history)
        XCTAssertTrue(second.issues.isEmpty)
        _ = await importer.refresh(scope: .history)
        XCTAssertEqual(try store.totalUsage(), 29)
        XCTAssertEqual(try store.usageEventCount(), 2)
        XCTAssertEqual(try store.sessions().first?.activity, .completed)
    }

    func testToolErrorCanRecoverAndNextUserInterruptsOpenTurn() async throws {
        let home = try temporaryDirectory()
        let roots = AntigravitySourceRoots(home: home)
        let url = try transcript(at: roots.ide, id: firstID, modified: Date())
        let lines = [
            #"{"type":"USER_INPUT","step_index":0,"created_at":"2026-01-01T00:00:00Z"}"#,
            #"{"type":"PLANNER_RESPONSE","step_index":1,"created_at":"2026-01-01T00:00:01Z","model":"gemini-test","input_tokens":1,"tool_calls":[{"name":"read_file"}]}"#,
            #"{"type":"GENERIC","step_index":2,"created_at":"2026-01-01T00:00:02Z","status":"ERROR","error":"private detail"}"#,
            #"{"type":"PLANNER_RESPONSE","step_index":3,"created_at":"2026-01-01T00:00:03Z","model":"gemini-test","input_tokens":2,"tool_calls":[{"name":"read_file"}]}"#,
            #"{"type":"USER_INPUT","step_index":4,"created_at":"2026-01-01T00:00:04Z"}"#,
            #"{"type":"PLANNER_RESPONSE","step_index":5,"created_at":"2026-01-01T00:00:05Z","model":"gemini-test","input_tokens":3,"tool_calls":[]}"#
        ]
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
        let store = try UsageStore(databaseURL: home.appendingPathComponent("test.sqlite"))
        let result = await AntigravityImporter(roots: roots, store: store).refresh(scope: .history)
        XCTAssertTrue(result.issues.isEmpty)
        let events = try store.turnLifecycleEvents()
        XCTAssertEqual(events.filter { $0.turnID == "step-0" }.map(\.kind), [.started, .interrupted])
        XCTAssertEqual(events.filter { $0.turnID == "step-4" }.map(\.kind), [.started, .completed])
        XCTAssertEqual(try store.totalUsage(), 6)
    }

    func testReplacingOneTranscriptDoesNotResetOtherConversation() async throws {
        let home = try temporaryDirectory()
        let roots = AntigravitySourceRoots(home: home)
        let a = try transcript(at: roots.ide, id: firstID, modified: Date())
        let b = try transcript(at: roots.ide, id: secondID, modified: Date())
        func line(_ tokens: Int) -> Data {
            Data("{\"type\":\"PLANNER_RESPONSE\",\"step_index\":1,\"created_at\":\"2026-01-01T00:00:01Z\",\"model\":\"gemini-test\",\"input_tokens\":\(tokens)}\n".utf8)
        }
        try line(100).write(to: a)
        try line(200).write(to: b)
        let store = try UsageStore(databaseURL: home.appendingPathComponent("test.sqlite"))
        let importer = AntigravityImporter(roots: roots, store: store)
        _ = await importer.refresh(scope: .history)
        XCTAssertEqual(try store.totalUsage(), 300)

        try line(60).write(to: a, options: .atomic)
        let result = await importer.refresh(scope: .history)
        XCTAssertTrue(result.issues.isEmpty)
        XCTAssertEqual(try store.totalUsage(), 260)
        XCTAssertEqual(try store.usageEventCount(), 2)
    }

    func testOrcaIndexUsesOwnRowsAndFiltersScratchWorkspace() throws {
        let home = try temporaryDirectory()
        let roots = AntigravitySourceRoots(home: home)
        let root = roots.orca.appendingPathComponent("session-1")
        _ = try transcript(at: root, id: firstID, modified: Date())
        _ = try transcript(at: root, id: secondID, modified: Date())
        let db = try SQLiteDatabase(url: root.appendingPathComponent("conversation_summaries.db"))
        try db.execute(sql: "CREATE TABLE conversation_summaries(conversation_id TEXT, title TEXT, workspace_uris TEXT, parent_conversation_id TEXT, status TEXT, app_data_dir TEXT)")
        let workspace = home.appendingPathComponent("projects/SyntheticProject").absoluteString
        let scratch = home.appendingPathComponent("Library/Application Support/orca/chat-scratch/session-1").absoluteString
        let encoded = String(data: try JSONEncoder().encode([workspace, scratch]), encoding: .utf8)!
        try db.execute(sql: "INSERT INTO conversation_summaries VALUES (?, ?, ?, ?, ?, ?)", bindings: [.text(firstID), .text("Synthetic title"), .text(encoded), .text(thirdID), .text("CASCADE_RUN_STATUS_IDLE"), .text("session-1")])
        try db.execute(sql: "INSERT INTO conversation_summaries VALUES (?, ?, ?, NULL, NULL, ?)", bindings: [.text(secondID), .text("Mirrored title"), .text(encoded), .text("antigravity")])
        let sources = try AntigravitySourceDiscovery(roots: roots).discover(scope: .history)
        var reader = AntigravityIndexReader(home: home)
        let own = try XCTUnwrap(reader.metadata(for: try XCTUnwrap(sources.first { $0.conversationID == firstID })))
        XCTAssertEqual(own.title, "Synthetic title")
        XCTAssertEqual(own.workspace?.name, "SyntheticProject")
        XCTAssertEqual(own.workspace?.rootCount, 1)
        XCTAssertEqual(own.parentThreadID, "agy:\(thirdID)")
        XCTAssertNil(reader.metadata(for: try XCTUnwrap(sources.first { $0.conversationID == secondID })))
    }

    func testIndexCacheNoticesWALUpdates() throws {
        let home = try temporaryDirectory()
        let roots = AntigravitySourceRoots(home: home)
        _ = try transcript(at: roots.ide, id: firstID, modified: Date())
        let db = try SQLiteDatabase(url: roots.ide.appendingPathComponent("conversation_summaries.db"))
        _ = try db.query(sql: "PRAGMA journal_mode = WAL")
        try db.execute(sql: "CREATE TABLE conversation_summaries(conversation_id TEXT, title TEXT)")
        try db.execute(sql: "INSERT INTO conversation_summaries VALUES (?, ?)", bindings: [.text(firstID), .text("Before")])
        let source = try XCTUnwrap(AntigravitySourceDiscovery(roots: roots).discover(scope: .history).first)
        var reader = AntigravityIndexReader(home: home)
        XCTAssertEqual(reader.metadata(for: source)?.title, "Before")
        try db.execute(sql: "UPDATE conversation_summaries SET title = ?", bindings: [.text("After")])
        XCTAssertEqual(reader.metadata(for: source)?.title, "After")
    }

    func testIndexDoesNotCreateMissingWALSharedMemorySidecar() throws {
        let home = try temporaryDirectory()
        let roots = AntigravitySourceRoots(home: home)
        _ = try transcript(at: roots.ide, id: firstID, modified: Date())
        let database = roots.ide.appendingPathComponent("conversation_summaries.db")
        do {
            let db = try SQLiteDatabase(url: database)
            try db.execute(sql: "CREATE TABLE conversation_summaries(conversation_id TEXT)")
        }
        try Data("synthetic WAL".utf8).write(to: URL(fileURLWithPath: database.path + "-wal"))
        let source = try XCTUnwrap(AntigravitySourceDiscovery(roots: roots).discover(scope: .history).first)
        var reader = AntigravityIndexReader(home: home)
        XCTAssertNil(reader.metadata(for: source))
        XCTAssertFalse(FileManager.default.fileExists(atPath: database.path + "-shm"))
    }

    func testIdleIndexClosesAnUnfinishedTurnAfterFileStopsChanging() async throws {
        let home = try temporaryDirectory()
        let roots = AntigravitySourceRoots(home: home)
        let url = try transcript(at: roots.ide, id: firstID, modified: Date())
        let data = [
            #"{"type":"USER_INPUT","step_index":0,"created_at":"2026-01-01T00:00:00Z"}"#,
            #"{"type":"PLANNER_RESPONSE","step_index":1,"created_at":"2026-01-01T00:00:01Z","model":"gemini-test","input_tokens":1,"tool_calls":[{"name":"read_file"}]}"#,
            #"{"type":"GENERIC","step_index":2,"created_at":"2026-01-01T00:00:02Z","status":"ERROR"}"#
        ].joined(separator: "\n") + "\n"
        try Data(data.utf8).write(to: url)
        let db = try SQLiteDatabase(url: roots.ide.appendingPathComponent("conversation_summaries.db"))
        try db.execute(sql: "CREATE TABLE conversation_summaries(conversation_id TEXT, status TEXT, last_modified_time TEXT)")
        try db.execute(sql: "INSERT INTO conversation_summaries VALUES (?, ?, ?)", bindings: [.text(firstID), .text("CASCADE_RUN_STATUS_RUNNING"), .text("2026-01-01 00:00:02.000000+00:00")])
        let store = try UsageStore(databaseURL: home.appendingPathComponent("test.sqlite"))
        let importer = AntigravityImporter(roots: roots, store: store)
        _ = await importer.refresh(scope: .history)
        XCTAssertEqual(try store.sessions().first?.activity, .running)

        try db.execute(sql: "UPDATE conversation_summaries SET status = ?, last_modified_time = ?", bindings: [.text("CASCADE_RUN_STATUS_IDLE"), .text("2026-01-01 00:00:03.000000+00:00")])
        _ = await importer.refresh(scope: .history)
        XCTAssertEqual(try store.sessions().first?.activity, .interrupted)
        XCTAssertEqual(try store.turnLifecycleEvents().map(\.kind), [.started, .interrupted])
    }

    func testMalformedReplacementPreservesPreviousImportedData() async throws {
        let home = try temporaryDirectory()
        let roots = AntigravitySourceRoots(home: home)
        let url = try transcript(at: roots.ide, id: firstID, modified: Date())
        let valid = #"{"type":"PLANNER_RESPONSE","step_index":1,"created_at":"2026-01-01T00:00:01Z","model":"gemini-test","input_tokens":123}"# + "\n"
        try Data(valid.utf8).write(to: url)
        let store = try UsageStore(databaseURL: home.appendingPathComponent("test.sqlite"))
        let importer = AntigravityImporter(roots: roots, store: store)
        _ = await importer.refresh(scope: .history)
        try Data("{bad-json}\n".utf8).write(to: url, options: .atomic)
        let result = await importer.refresh(scope: .history)
        XCTAssertFalse(result.issues.isEmpty)
        XCTAssertEqual(try store.totalUsage(), 123)
        XCTAssertEqual(try store.usageEventCount(), 1)
    }

    func testSameInodeSameSizeRewriteIsReimported() async throws {
        let home = try temporaryDirectory()
        let roots = AntigravitySourceRoots(home: home)
        let url = try transcript(at: roots.ide, id: firstID, modified: Date())
        let original = #"{"type":"PLANNER_RESPONSE","step_index":1,"created_at":"2026-01-01T00:00:01Z","model":"gemini-test","input_tokens":100}"# + "\n"
        let replacement = original.replacingOccurrences(of: "100", with: "200")
        try Data(original.utf8).write(to: url)
        let oldTime = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: oldTime], ofItemAtPath: url.path)
        let store = try UsageStore(databaseURL: home.appendingPathComponent("test.sqlite"))
        let importer = AntigravityImporter(roots: roots, store: store)
        _ = await importer.refresh(scope: .history)
        XCTAssertEqual(try store.totalUsage(), 100)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data(replacement.utf8))
        try handle.close()
        try FileManager.default.setAttributes([.modificationDate: oldTime.addingTimeInterval(2)], ofItemAtPath: url.path)
        _ = await importer.refresh(scope: .history)
        XCTAssertEqual(try store.totalUsage(), 200)
    }

    func testRewriteAndGrowthChecksPreviousMetadataBeforeAppending() async throws {
        let home = try temporaryDirectory()
        let roots = AntigravitySourceRoots(home: home)
        let url = try transcript(at: roots.ide, id: firstID, modified: Date())
        let original = #"{"type":"PLANNER_RESPONSE","step_index":1,"created_at":"2026-01-01T00:00:01Z","model":"gemini-test","input_tokens":100}"# + "\n"
        let next = #"{"type":"PLANNER_RESPONSE","step_index":2,"created_at":"2026-01-01T00:00:02Z","model":"gemini-test","input_tokens":10}"# + "\n"
        try Data(original.utf8).write(to: url)
        let store = try UsageStore(databaseURL: home.appendingPathComponent("test.sqlite"))
        let importer = AntigravityImporter(roots: roots, store: store)
        _ = await importer.refresh(scope: .history)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data((original.replacingOccurrences(of: "100", with: "200") + next).utf8))
        try handle.close()
        let result = await importer.refresh(scope: .history)
        XCTAssertTrue(result.issues.isEmpty)
        XCTAssertEqual(try store.totalUsage(), 210)
    }

    func testUnavailableSourceDoesNotBlockOtherRoots() async throws {
        let home = try temporaryDirectory()
        let roots = AntigravitySourceRoots(home: home)
        try FileManager.default.createDirectory(at: roots.ide, withIntermediateDirectories: true)
        try Data().write(to: roots.ide.appendingPathComponent("brain"))
        let url = try transcript(at: roots.cli, id: firstID, modified: Date())
        try Data((#"{"type":"PLANNER_RESPONSE","step_index":1,"created_at":"2026-01-01T00:00:01Z","model":"gemini-test","input_tokens":12}"# + "\n").utf8).write(to: url)
        let store = try UsageStore(databaseURL: home.appendingPathComponent("test.sqlite"))
        let result = await AntigravityImporter(roots: roots, store: store).refresh(scope: .history)
        XCTAssertEqual(try store.totalUsage(), 12)
        XCTAssertEqual(result.issues.map(\.kind), [.discovery])
    }

    func testPathFallbackRepairsEarlierEventsWithoutSavingToolInputs() async throws {
        let home = try temporaryDirectory()
        let roots = AntigravitySourceRoots(home: home)
        let url = try transcript(at: roots.ide, id: firstID, modified: Date())
        let first = #"{"type":"PLANNER_RESPONSE","step_index":1,"created_at":"2026-01-01T00:00:01Z","model":"gemini-test","input_tokens":10,"content":"synthetic-secret-reply"}"# + "\n"
        try Data(first.utf8).write(to: url)
        let databaseURL = home.appendingPathComponent("test.sqlite")
        let store = try UsageStore(databaseURL: databaseURL)
        let importer = AntigravityImporter(roots: roots, store: store)
        _ = await importer.refresh(scope: .history)
        XCTAssertEqual(try store.usageEvents().first?.workspace, .unknown)

        let projectPath = home.appendingPathComponent("Documents/SyntheticProject/file.swift").path
        let pathJSON = String(data: try JSONEncoder().encode(projectPath), encoding: .utf8)!
        let second = "{\"type\":\"PLANNER_RESPONSE\",\"step_index\":2,\"created_at\":\"2026-01-01T00:00:02Z\",\"model\":\"gemini-test\",\"input_tokens\":20,\"tool_calls\":[{\"name\":\"read_file\",\"args\":{\"Path\":\(pathJSON),\"Content\":\"synthetic-secret-tool-input\"}}]}\n"
        try append(second, to: url)
        let result = await importer.refresh(scope: .history)
        XCTAssertTrue(result.issues.isEmpty)
        XCTAssertEqual(try store.usageEvents().map(\.workspace.name), ["SyntheticProject", "SyntheticProject"])
        XCTAssertTrue(try store.usageEvents().allSatisfy { $0.workspace.isInferred })
        let db = try SQLiteDatabase(url: databaseURL)
        let tables = ["usage_events", "activity_events", "sessions", "thread_checkpoints", "source_files"]
        for table in tables {
            let rows = try db.query(sql: "SELECT * FROM \(table)")
            let values = rows.flatMap { $0.values.compactMap(\.string) }
            XCTAssertFalse(values.contains { $0.contains(projectPath) || $0.contains("synthetic-secret") })
        }
    }

    func testIndexAppearingLaterRepairsEarlierProjectAttribution() async throws {
        let home = try temporaryDirectory()
        let roots = AntigravitySourceRoots(home: home)
        let url = try transcript(at: roots.ide, id: firstID, modified: Date())
        let line = #"{"type":"PLANNER_RESPONSE","step_index":1,"created_at":"2026-01-01T00:00:01Z","model":"gemini-test","input_tokens":42}"# + "\n"
        try Data(line.utf8).write(to: url)
        let store = try UsageStore(databaseURL: home.appendingPathComponent("test.sqlite"))
        let importer = AntigravityImporter(roots: roots, store: store)
        _ = await importer.refresh(scope: .history)
        XCTAssertEqual(try store.usageEvents().first?.workspace, .unknown)

        let db = try SQLiteDatabase(url: roots.ide.appendingPathComponent("conversation_summaries.db"))
        try db.execute(sql: "CREATE TABLE conversation_summaries(conversation_id TEXT, workspace_uris TEXT)")
        let root = home.appendingPathComponent("Documents/SyntheticProject").absoluteString
        let uris = String(data: try JSONEncoder().encode([root]), encoding: .utf8)!
        try db.execute(sql: "INSERT INTO conversation_summaries VALUES (?, ?)", bindings: [.text(firstID), .text(uris)])
        let result = await importer.refresh(scope: .history)
        XCTAssertTrue(result.issues.isEmpty)
        XCTAssertEqual(try store.usageEventCount(), 1)
        XCTAssertEqual(try store.totalUsage(), 42)
        XCTAssertEqual(try store.usageEvents().first?.workspace.name, "SyntheticProject")
    }

    func testDirectoryPathCanIdentifyWorkspaceRootWithoutOpeningIt() throws {
        let home = try temporaryDirectory()
        let root = home.appendingPathComponent("Documents/SyntheticProject").path
        let candidate = AntigravityToolPath(value: root, isDirectory: true)
        let workspace = AntigravityWorkspaceResolver.fallback(paths: [candidate], home: home)?.1
        XCTAssertEqual(workspace?.name, "SyntheticProject")
        XCTAssertEqual(workspace?.isInferred, true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root))
    }

    func testHistoryImportConsumesMultipleBoundedBatches() async throws {
        let home = try temporaryDirectory()
        let roots = AntigravitySourceRoots(home: home)
        let url = try transcript(at: roots.ide, id: firstID, modified: Date())
        let padding = String(repeating: "x", count: 65_536)
        var data = Data()
        for index in 0..<70 {
            let line = "{\"type\":\"PLANNER_RESPONSE\",\"step_index\":\(index),\"created_at\":\"2026-01-01T00:00:01Z\",\"model\":\"gemini-test\",\"input_tokens\":1,\"content\":\"\(padding)\"}\n"
            data.append(Data(line.utf8))
        }
        try data.write(to: url)
        let store = try UsageStore(databaseURL: home.appendingPathComponent("test.sqlite"))
        let result = await AntigravityImporter(roots: roots, store: store).refresh(scope: .history)
        XCTAssertTrue(result.issues.isEmpty)
        XCTAssertEqual(try store.usageEventCount(), 70)
        XCTAssertEqual(try store.totalUsage(), 70)
        XCTAssertEqual(try store.fileCheckpoint(fileID: "agy-file:\(firstID)")?.committedOffset, Int64(data.count))
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("AgentVista-AGY-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func append(_ text: String, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
    }

    @discardableResult
    private func transcript(at root: URL, id: String, modified: Date) throws -> URL {
        let url = root.appendingPathComponent("brain/\(id)/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        return url
    }
}

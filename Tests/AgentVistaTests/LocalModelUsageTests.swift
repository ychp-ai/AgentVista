import Foundation
import XCTest
@testable import AgentVista

final class LocalModelUsageTests: XCTestCase {
    private let header = #"{"type":"session","id":"session-secret","cwd":"/example/project"}"# + "\n"
    private let glm = #"{"type":"assistant/message","time":1700000000000,"data":{"message":{"role":"assistant","source":{"kind":"model","model":"glm-5.2"},"id":"a"},"usage":{"inputTokens":5,"outputTokens":3,"cacheReadTokens":20,"cacheWriteTokens":2}}}"# + "\n"
    private let deep = #"{"type":"assistant/message","time":1700000001000,"data":{"message":{"role":"assistant","source":{"kind":"model","model":"deepseek-v4-pro"},"id":"b"},"usage":{"inputTokens":9,"outputTokens":5,"cacheReadTokens":10,"cacheWriteTokens":1,"totalTokens":25}}}"# + "\n"
    private let pi = #"{"type":"message","id":"r","timestamp":"2023-11-14T22:13:21.500Z","message":{"role":"assistant","responseId":"response-secret","model":"zai/GLM-5.4","content":[{"text":"ignored"}],"usage":{"input":10,"output":3,"cacheRead":30,"cacheWrite":1,"totalTokens":44}}}"# + "\n"

    private func temporaryHome() throws -> URL {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("AgentVista-models-\(UUID())")
        for directory in [".dsh/sessions/group/chat", ".pi/agent/sessions/project", ".zcode/cli/db"] {
            try FileManager.default.createDirectory(at: home.appendingPathComponent(directory), withIntermediateDirectories: true)
        }
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        return home
    }

    // A single-segment Zstandard frame containing one raw block.
    private func compressed(_ text: String) -> Data {
        let payload = Data(text.utf8)
        var bytes = Data([0x28, 0xb5, 0x2f, 0xfd, 0xa0])
        withUnsafeBytes(of: UInt32(payload.count).littleEndian) { bytes.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(payload.count << 3 | 1).littleEndian) { bytes.append(contentsOf: $0.prefix(3)) }
        return bytes + payload
    }

    func testLocalRefreshSeparatesProvidersAndMergesSessionVersionsWithoutPIOverlap() async throws {
        let home = try temporaryHome()
        let db = home.appendingPathComponent("events.sqlite")
        let dsh = home.appendingPathComponent(".dsh/sessions/group/chat")
        try compressed(header + glm + deep).write(to: dsh.appendingPathComponent("session.jsonl.zstd"))
        try compressed(header + deep).write(to: dsh.appendingPathComponent("session.v4.jsonl.zstd"))
        let skipped = pi.replacingOccurrences(of: "assistant", with: "user")
            + pi.replacingOccurrences(of: "GLM-5.4", with: "unrelated")
        let other = pi.replacingOccurrences(of: "zai/GLM-5.4", with: "deepseek-flash")
            .replacingOccurrences(of: "response-secret", with: "response-other")
        try Data((header + pi + skipped + pi + other).utf8).write(to: home.appendingPathComponent(".pi/agent/sessions/project/test.jsonl"))
        let client = try LiveDashboardDataClient(codexRootURL: home.appendingPathComponent(".codex"),
            databaseURL: db, now: { Date(timeIntervalSince1970: 1_700_000_100) },
            modelUsageHome: home, modelUsageEnabled: { _ in true })
        let first = try await client.refreshForDisplay(in: .init(usageProviders: [.glm]))
        guard case .loaded(let glmSnapshot, let summary) = first.aggregate else { return XCTFail("GLM import failed") }
        XCTAssertEqual(glmSnapshot.totalTokens, 74)
        XCTAssertEqual(summary.modelSources, [.glmDSH, .glmPI])
        XCTAssertNotNil(summary.modelLastRefresh[.glm])
        let update = try await client.refreshForDisplay(in: .init(usageProviders: [.deepSeek]))
        guard case .loaded(let all, _) = update.aggregate else { return XCTFail("DeepSeek import failed") }
        XCTAssertEqual(all.totalTokens, 143)
        XCTAssertTrue(all.quotas.isEmpty)
        XCTAssertNil(all.deepSeekBalance)
        for (channel, count) in [(UsageChannel.glm, 74), (.deepSeek, 69), (.codex, 0)] {
            guard case .loaded(let filtered, _) = try await client.loadCached(channel: channel) else {
                return XCTFail("Missing channel")
            }
            XCTAssertEqual(filtered.totalTokens, count)
        }
        let reader = try UsageReader(readOnlyURL: db)
        let rows = try reader.usageEvents()
        XCTAssertEqual(rows.count, 4)
        XCTAssertTrue(rows.allSatisfy { UsageProvider(threadID: $0.threadID) == $0.provider })
        XCTAssertTrue(rows.allSatisfy { $0.project.name == "project" && !$0.threadID.contains("secret") })
        XCTAssertEqual(rows.first { $0.model == "glm-5.2" }?.uncachedInputTokens, 7)
        XCTAssertEqual(rows.first { $0.model == "glm-5.4" }?.observedAtMilliseconds, 1_700_000_001_500)
    }

    func testSessionTitlesFlowToBothChannelsAndRenameWithoutChangingUsage() async throws {
        let home = try temporaryHome()
        let databaseURL = home.appendingPathComponent("events.sqlite")
        let file = home.appendingPathComponent(".dsh/sessions/group/chat/session.jsonl.zstd")
        let title = #"{"type":"session/title","data":{"title":"  Latest\n  title  "}}"# + "\n"
        let old = #"{"type":"session/title","data":{"title":"old"}}"# + "\n"
        try compressed(header + old + glm + deep + title).write(to: file)
        let client = try LiveDashboardDataClient(codexRootURL: home.appendingPathComponent(".codex"),
            databaseURL: databaseURL, now: { Date(timeIntervalSince1970: 1_700_000_100) },
            modelUsageHome: home, modelUsageEnabled: { _ in true })
        func names() async throws -> [String] {
            let result = try await client.refreshForDisplay(in: .init(usageProviders: [.glm, .deepSeek]))
            guard case let .loaded(snapshot, _) = result.aggregate else { return [] }
            XCTAssertEqual(snapshot.totalTokens, 55)
            return snapshot.workspaceUsage.allTime.entries.flatMap(\.conversations).compactMap(\.displayTitle)
        }
        let initial = try await names()
        XCTAssertEqual(initial, ["Latest title", "Latest title"])
        let replacement = title.replacingOccurrences(of: "Latest", with: "Changed")
        try compressed(header + glm + deep + replacement).write(to: file, options: .atomic)
        let updated = try await names()
        XCTAssertEqual(updated, ["Changed title", "Changed title"])
        XCTAssertEqual(try UsageReader(readOnlyURL: databaseURL).usageEvents().count, 2)
        for suffix in ["", "-wal"] {
            if let data = try? Data(contentsOf: URL(fileURLWithPath: databaseURL.path + suffix)) {
                XCTAssertNil(data.range(of: Data("Latest title".utf8)))
                XCTAssertNil(data.range(of: Data("Changed title".utf8)))
            }
        }
    }

    func testPITitleUsesOnlyExactOrcaHandleAndTracksRenamesWithoutUsageWrites() async throws {
        let home = try temporaryHome()
        let piFile = home.appendingPathComponent(".pi/agent/sessions/project/test.jsonl")
        try Data((header + pi).utf8).write(to: piFile)
        let folder = home.appendingPathComponent("Library/Application Support/orca")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let index = try SQLiteDatabase(url: folder.appendingPathComponent("agent-session-domain.db"))
        _ = try index.query(sql: "PRAGMA journal_mode = WAL")
        try index.execute(sql: "CREATE TABLE agent_session_records(record_json TEXT)")
        func add(_ provider: String, _ path: String, _ title: String) throws {
            let row: [String: Any] = ["provider": provider, "conversationName": title,
                "providerHandleChain": [["handle": ["nativeId": path]]]]
            let json = String(decoding: try JSONSerialization.data(withJSONObject: row), as: UTF8.self)
            try index.execute(sql: "INSERT INTO agent_session_records VALUES (?)", bindings: [.text(json)])
        }
        try add("other", piFile.path, "wrong provider")
        try add("pi", "/unrelated/test.jsonl", "wrong file")
        let store = try UsageStore(databaseURL: home.appendingPathComponent("events.sqlite"))
        let importer = LocalModelUsageImporter(home: home, store: store)
        func titles() -> [String] { Array(importer.threadMetadata(for: .glm).displayTitlesByThreadID.values) }
        _ = try await importer.refresh(.glm, scope: .foreground)
        XCTAssertTrue(titles().isEmpty)
        try add("pi", piFile.path, "Orca name")
        let rename = try await importer.refresh(.glm, scope: .foreground)
        XCTAssertTrue(rename.hasDashboardChanges)
        XCTAssertEqual(rename.processedFileCount, 0)
        XCTAssertEqual(titles(), ["Orca name"])
        try add("pi", piFile.path, "conflicting name")
        _ = try await importer.refresh(.glm, scope: .foreground)
        XCTAssertTrue(titles().isEmpty)
        let info = #"{"type":"session_info","name":"PI name"}"# + "\n"
        try Data((header + pi + info).utf8).write(to: piFile)
        _ = try await importer.refresh(.glm, scope: .foreground)
        XCTAssertEqual(titles(), ["PI name"])
        XCTAssertEqual(try store.usageEvents().count, 1)
    }

    func testZCodeReadOnlyCompletedRequestsIncludeCacheAndObserveWAL() async throws {
        let home = try temporaryHome()
        let database = try SQLiteDatabase(url: home.appendingPathComponent(".zcode/cli/db/db.sqlite"))
        _ = try database.query(sql: "PRAGMA journal_mode = WAL")
        try database.execute(sql: """
            CREATE TABLE model_usage(id TEXT, session_id TEXT, turn_id TEXT, model_id TEXT, status TEXT,
                started_at INTEGER, completed_at INTEGER, input_tokens INTEGER, output_tokens INTEGER,
                reasoning_tokens INTEGER, cache_read_input_tokens INTEGER, provider_total_tokens INTEGER)
            """)
        func insert(_ id: String, _ status: String) throws {
            try database.execute(sql: """
                INSERT INTO model_usage VALUES (?, 'session', 'turn', 'GLM-5.4', ?,
                    1700000000000, 1700000002000, 50, 9, 3, 40, 59)
                """, bindings: [.text(id), .text(status)])
        }
        try insert("one", "completed")
        try insert("two", "cancelled")
        let store = try UsageStore(databaseURL: home.appendingPathComponent("events.sqlite"))
        let importer = LocalModelUsageImporter(home: home, store: store)
        let first = try await importer.refresh(.glm, scope: .foreground)
        XCTAssertTrue(first.isSuccessful)
        let row = try XCTUnwrap(store.usageEvents().first)
        XCTAssertEqual(row.totalTokens, 59)
        XCTAssertEqual(row.cachedInputTokens, 40)
        XCTAssertEqual(row.uncachedInputTokens, 10)
        XCTAssertEqual(row.reasoningTokens, 3)
        XCTAssertEqual(row.visibleOutputTokens, 6)
        try database.execute(sql: "CREATE TABLE session(id TEXT, title TEXT)")
        try database.execute(sql: "INSERT INTO session VALUES ('session', 'ZCode title')")
        _ = try await importer.refresh(.glm, scope: .foreground)
        XCTAssertEqual(Array(importer.threadMetadata(for: .glm).displayTitlesByThreadID.values), ["ZCode title"])
        try database.execute(sql: "UPDATE session SET title = NULL")
        try insert("three", "completed")
        _ = try await importer.refresh(.glm, scope: .foreground)
        XCTAssertEqual(try store.usageEvents().count, 2)
        let result = try await LocalModelUsageImporter(home: home, store: store).refresh(.glm, scope: .history)
        XCTAssertFalse(result.hasDashboardChanges)
        XCTAssertEqual(try database.query(sql: "SELECT id FROM model_usage").count, 3)
    }

    func testPartialAppendRewriteAndFailedRebuildPreserveCommittedData() async throws {
        let home = try temporaryHome()
        let url = home.appendingPathComponent(".dsh/sessions/group/chat/session.jsonl")
        let store = try UsageStore(databaseURL: home.appendingPathComponent("events.sqlite"))
        let importer = LocalModelUsageImporter(home: home, store: store)
        try Data((header + glm + deep + glm.prefix(16)).utf8).write(to: url)
        for service in [AccountService.glm, .deepSeek] {
            _ = try await importer.refresh(service, scope: .foreground)
        }
        let second = try await importer.refresh(.glm, scope: .history)
        XCTAssertFalse(second.hasDashboardChanges)
        XCTAssertEqual(try store.usageEvents().count, 2)
        let extra = glm.replacingOccurrences(of: "\"a\"", with: "\"c\"")
        try Data((header + glm + deep + extra).utf8).write(to: url, options: .atomic)
        _ = try await importer.refresh(.glm, scope: .foreground)
        XCTAssertEqual(try store.usageEvents().count, 3)
        try Data((header + deep + extra).utf8).write(to: url, options: .atomic)
        _ = try await importer.refresh(.glm, scope: .foreground)
        XCTAssertEqual(try store.usageEvents().count, 2)
        try Data("not json\n".utf8).write(to: url)
        let failed = try await importer.refresh(.glm, scope: .history, rebuilding: true)
        XCTAssertFalse(failed.isSuccessful)
        XCTAssertEqual(try store.usageEvents().count, 2)
        try Data((header + deep).utf8).write(to: url)
        _ = try await importer.refresh(.glm, scope: .history, rebuilding: true)
        XCTAssertEqual(try store.usageEvents().map(\.provider), [.deepSeek])
    }

    func testInterruptedZstdWriteRetainsHistoryAndRecoversWithoutDuplicatingHourlyTotals() async throws {
        let home = try temporaryHome()
        let url = home.appendingPathComponent(".dsh/sessions/group/chat/session.jsonl.zstd")
        let store = try UsageStore(databaseURL: home.appendingPathComponent("events.sqlite"))
        let importer = LocalModelUsageImporter(home: home, store: store)
        let original = compressed(header + deep)
        try original.write(to: url)
        let first = try await importer.refresh(.deepSeek, scope: .foreground)
        XCTAssertEqual(first.processedFileCount, 1)
        let second = deep.replacingOccurrences(of: "\"b\"", with: "\"another\"")
        let updated = compressed(header + deep + second)
        try updated.dropLast(10).write(to: url, options: .atomic)
        let partial = try await importer.refresh(.deepSeek, scope: .foreground)
        XCTAssertTrue(partial.hasTransientFailure)
        XCTAssertEqual(try store.hourlyUsage().map(\.totalTokens), [25])
        try updated.write(to: url, options: .atomic)
        let recovered = try await importer.refresh(.deepSeek, scope: .foreground)
        XCTAssertTrue(recovered.isSuccessful)
        XCTAssertEqual(try store.hourlyUsage().map(\.totalTokens), [50])
        let reopened = LocalModelUsageImporter(home: home, store: store)
        let replay = try await reopened.refresh(.deepSeek, scope: .history)
        XCTAssertFalse(replay.hasDashboardChanges)
        XCTAssertEqual(try store.usageEvents().count, 2)
    }

    func testDisabledUsageAndSymlinksNeverImport() async throws {
        let home = try temporaryHome()
        let store = try UsageStore(databaseURL: home.appendingPathComponent("events.sqlite"))
        let importer = LocalModelUsageImporter(home: home, store: store)
        let url = home.appendingPathComponent(".dsh/sessions/group/chat/session.jsonl")
        try Data((header + glm).utf8).write(to: url)
        let sources = UsageSources([LocalModelUsageSource(service: .glm, importer: importer, enabled: { _ in false })])
        let results = try await sources.run(.refresh(.foreground))
        XCTAssertTrue(results.isEmpty)
        let original = home.appendingPathComponent("outside.jsonl")
        try FileManager.default.moveItem(at: url, to: original)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: original)
        _ = try await importer.refresh(.glm, scope: .foreground)
        XCTAssertTrue(try store.usageEvents().isEmpty)
    }

    func testKnownModelsUseTheirOwnUSDRatesAndUnknownModelsAreLabelledAsReferences() {
        XCTAssertEqual(ModelPricingCatalog.rule(for: "glm-5.4")?.cachedInputPerMillionUSD, 0.26)
        XCTAssertEqual(ModelPricingCatalog.rule(for: "deepseek-v4-pro")?.outputPerMillionUSD, 3.96)
        XCTAssertTrue(ModelPricingCatalog.usesReferencePricing(for: "deepseek-v4-pro"))
        XCTAssertFalse(ModelPricingCatalog.usesReferencePricing(for: "glm-5.4"))
        XCTAssertTrue(ModelPricingCatalog.usesReferencePricing(for: "glm-unknown"))
        XCTAssertTrue(ModelPricingCatalog.usesReferencePricing(for: "deepseek-unknown"))
    }
}

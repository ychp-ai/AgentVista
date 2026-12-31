import Foundation
import XCTest
@testable import AgentVista

final class CodexImporterTests: XCTestCase {
    func testTaskProjectAssignmentsSeparateSharedDirectoryUsageWithoutReimporting() async throws {
        let fixture = try CodexFixture.make(events: [
            .sessionCLI, .turn(model: "gpt-synthetic"),
            .token(input: 100, cached: 40, output: 20, reasoning: 5, plan: "plus")
        ])
        let root = "/synthetic/guide-ai-assistant"
        let rollout = try String(contentsOf: fixture.rolloutURL, encoding: .utf8)
            .replacingOccurrences(of: "/synthetic/AgentVistaFixture", with: root)
        try Data(rollout.utf8).write(to: fixture.rolloutURL)
        try Data(rollout.replacingOccurrences(of: CodexFixture.threadID, with: "assistant-thread").utf8)
            .write(to: fixture.rolloutURL.deletingLastPathComponent().appending(path: "assistant.jsonl"))
        let projects: [String: Any] = [
            "assistant": ["name": "guide-ai-assistant", "rootPaths": [root]],
            "agent": ["name": "guide-agent", "rootPaths": [root, "/synthetic/guide-promotion"]]
        ]
        let stateURL = fixture.codexRoot.appending(path: ".codex-global-state.json")
        try JSONSerialization.data(withJSONObject: ["local-projects": projects]).write(to: stateURL)
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-07-14T01:03:00Z"))
        let client = try LiveDashboardDataClient(
            codexRootURL: fixture.codexRoot, databaseURL: fixture.databaseURL,
            now: { now }, calendar: UsageCalendar.utc
        )
        guard case let .loaded(initial, _) = try await client.backfillHistory() else {
            return XCTFail("Expected imported dashboard")
        }
        XCTAssertEqual(initial.workspaceUsage.allTime.entries.map(\.name), ["guide-ai-assistant"])
        let store = try UsageStore(databaseURL: fixture.databaseURL)
        let originalRows = try store.usageEvents()
        let assignments: [String: Any] = [
            CodexFixture.threadID: ["projectKind": "local", "projectId": "agent"],
            "assistant-thread": ["projectKind": "local", "projectId": "assistant"]
        ]
        try JSONSerialization.data(withJSONObject: [
            "local-projects": projects, "thread-project-assignments": assignments
        ]).write(to: stateURL)

        guard case let .loaded(corrected, _) = try await client.loadCached() else {
            return XCTFail("Expected corrected cached dashboard")
        }
        for range in [ActivityRange.today, .sevenDays, .thirtyDays, .allTime] {
            let ranking = corrected.workspaceUsage.ranking(for: range)
            XCTAssertEqual(Set(ranking.entries.map(\.name)), ["guide-agent", "guide-ai-assistant"])
            XCTAssertEqual(ranking.entries.map(\.tokens), [120, 120])
            XCTAssertEqual(ranking.totalTokens, 240)
            let agent = try XCTUnwrap(ranking.entries.first { $0.name == "guide-agent" })
            XCTAssertEqual(agent.conversations.map(\.id), [ThreadDisplayIdentifier.make(from: CodexFixture.threadID)])
            XCTAssertEqual(agent.configuredDirectories.map(\.name), ["guide-ai-assistant", "guide-promotion"])
            XCTAssertEqual(agent.dailyUsage.reduce(0) { $0 + $1.tokens }, 120)
        }

        // Moving a task must update cached history; stale backup assignments must not restore it.
        try FileManager.default.copyItem(at: stateURL, to: stateURL.appendingPathExtension("bak"))
        try JSONSerialization.data(withJSONObject: [
            "local-projects": projects,
            "thread-project-assignments": [
                CodexFixture.threadID: ["projectKind": "local", "projectId": "assistant"]
            ]
        ]).write(to: stateURL)
        guard case let .loaded(moved, _) = try await client.loadCached() else {
            return XCTFail("Expected updated cached assignment")
        }
        XCTAssertEqual(moved.workspaceUsage.allTime.entries.map(\.name), ["guide-ai-assistant"])
        XCTAssertEqual(moved.workspaceUsage.allTime.totalTokens, 240)
        XCTAssertEqual(try store.usageEvents().map(\.workspace), originalRows.map(\.workspace))
        XCTAssertEqual(try store.usageEvents().map(\.fingerprint), originalRows.map(\.fingerprint))
    }

    func testForkWithoutParentMetadataDeduplicatesTruncatedPrefixAndPreservesNewUsage() async throws {
        let fixture = try CodexFixture.make(events: [.sessionCLI, .turn(model: "gpt-synthetic"),
            .token(input: 100, cached: 40, output: 20, reasoning: 5, plan: "plus"),
            .token(input: 200, cached: 80, output: 40, reasoning: 10, plan: "plus", second: 7)])
        let child = try writeFork(fixture: fixture)
        try fixture.append(.token(input: 250, cached: 100, output: 50, reasoning: 12, plan: "plus", second: 8), to: child)
        // This repeats an older counter value in a new segment: it is real new usage.
        try fixture.append(.token(input: 100, cached: 40, output: 20, reasoning: 5, plan: "plus", second: 9), to: child)
        try fixture.setRolloutModificationDate(Date(timeIntervalSince1970: 1_000))
        let store = try UsageStore(databaseURL: fixture.databaseURL)
        let importer = CodexImporter(rootURL: fixture.codexRoot, store: store)
        // Newest child is imported first, before its original source is available in the store.
        let foreground = await importer.refresh(scope: .foreground)
        XCTAssertTrue(foreground.isSuccessful, "\(foreground.issues)")
        XCTAssertEqual(try store.totalUsage(), 420)
        let history = await importer.refresh(scope: .history)
        XCTAssertTrue(history.isSuccessful, "\(history.issues)")
        XCTAssertEqual(try store.totalUsage(), 420)
        XCTAssertEqual(try store.usageEventCount(), 4)
        let restarted = CodexImporter(rootURL: fixture.codexRoot, store: store)
        _ = await restarted.refresh(scope: .history)
        XCTAssertEqual(try store.totalUsage(), 420)
        let compressed = child.appendingPathExtension("zst")
        try syntheticZstd(Data(contentsOf: child)).write(to: compressed)
        try FileManager.default.removeItem(at: child)
        _ = await restarted.rebuildFromLocalData()
        XCTAssertEqual(try store.totalUsage(), 420)
        XCTAssertEqual(try store.hourlyUsage().reduce(0) { $0 + $1.totalTokens }, 420)
    }

    func testForkDeduplicationRequiresExplicitLineageCompatibleTurnAndOlderOriginal() async throws {
        for variant in ["unrelated", "different-turn", "parent-after-fork", "missing-parent"] {
            let fixture = try CodexFixture.make(events: [.sessionCLI, .turn(model: "gpt-synthetic"),
                .token(input: 200, cached: 80, output: 40, reasoning: 10, plan: "plus")])
            _ = try writeFork(fixture: fixture, variant: variant)
            if variant == "missing-parent" { try FileManager.default.removeItem(at: fixture.rolloutURL) }
            let store = try UsageStore(databaseURL: fixture.databaseURL)
            let result = await CodexImporter(rootURL: fixture.codexRoot, store: store).refresh(scope: .history)
            XCTAssertTrue(result.isSuccessful, "\(variant): \(result.issues)")
            XCTAssertEqual(try store.totalUsage(), variant == "missing-parent" ? 240 : 480, variant)
        }
    }

    private func makeNestedFork() throws -> CodexFixture {
        let fixture = try CodexFixture.make(events: [.sessionCLI, .turn(model: "gpt-synthetic"),
            .token(input: 100, cached: 40, output: 20, reasoning: 5, plan: "plus"),
            .token(input: 200, cached: 80, output: 40, reasoning: 10, plan: "plus", second: 7)])
        let child = try writeFork(fixture: fixture)
        let childText = try String(contentsOf: child, encoding: .utf8)
        let nestedText = childText
            .replacingOccurrences(of: "synthetic-child", with: "synthetic-grandchild")
            .replacingOccurrences(of: CodexFixture.threadID, with: "synthetic-child")
            .replacingOccurrences(of: "2026-07-15", with: "2026-07-16")
            .split(separator: "\n").filter { !$0.contains("turn_context") }.joined(separator: "\n") + "\n"
        try Data(nestedText.utf8).write(to: child.deletingLastPathComponent().appending(path: "nested.jsonl"))
        return fixture
    }

    func testCancelledForkImportRetriesUnfinishedReconciliation() async throws {
        for cutoff in 0...3 {
            let fixture = try makeNestedFork()
            let store = try UsageStore(databaseURL: fixture.databaseURL)
            let importer = CodexImporter(rootURL: fixture.codexRoot, store: store)
            let task = Task {
                await importer.refresh(scope: .history, progress: { progress in
                    if progress.stage == .importing && progress.completedFileCount == cutoff {
                        withUnsafeCurrentTask { $0?.cancel() }
                    }
                })
            }
            let interrupted = await task.value
            XCTAssertFalse(interrupted.isSuccessful)
            XCTAssertEqual(interrupted.processedFileCount, cutoff)
            let retry = await importer.refresh(scope: .history)
            XCTAssertTrue(retry.isSuccessful)
            XCTAssertEqual(try store.totalUsage(), 240)
            XCTAssertEqual(try store.hourlyUsage().reduce(0) { $0 + $1.totalTokens }, 240)
            let rebuilt = await importer.rebuildFromLocalData()
            XCTAssertTrue(rebuilt.isSuccessful)
            XCTAssertEqual(try store.totalUsage(), 240)
        }
    }

    func testNestedForkWithMissingTurnContextKeepsOneOriginalAcrossRebuild() async throws {
        let fixture = try makeNestedFork()
        let store = try UsageStore(databaseURL: fixture.databaseURL)
        let importer = CodexImporter(rootURL: fixture.codexRoot, store: store)
        let result = await importer.refresh(scope: .history)
        XCTAssertTrue(result.isSuccessful, "\(result.issues)")
        XCTAssertEqual(try store.totalUsage(), 240)
        XCTAssertEqual(try store.usageEventCount(), 2)
        XCTAssertEqual(Set(try store.usageEvents().map(\.threadID)), [CodexFixture.threadID])
        _ = await importer.rebuildFromLocalData()
        XCTAssertEqual(try store.totalUsage(), 240)
        XCTAssertEqual(try store.hourlyUsage().reduce(0) { $0 + $1.totalTokens }, 240)
    }

    func testForkLifecycleTurnRewritingDoesNotHideCopiedCounters() async throws {
        let fixture = try CodexFixture.make(events: [.sessionCLI, .turn(model: "gpt-synthetic"),
            .token(input: 200, cached: 80, output: 40, reasoning: 10, plan: "plus")])
        let child = try writeFork(fixture: fixture)
        var lines = try String(contentsOf: child, encoding: .utf8).split(separator: "\n").map(String.init)
        lines.insert("""
            {"timestamp":"2026-07-15T01:00:00.000Z","type":"event_msg","payload":{"type":"task_started","turn_id":"rewritten-child-task"}}
            """, at: 2)
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: child)
        let store = try UsageStore(databaseURL: fixture.databaseURL)
        let result = await CodexImporter(rootURL: fixture.codexRoot, store: store).refresh(scope: .history)
        XCTAssertTrue(result.isSuccessful, "\(result.issues)")
        XCTAssertEqual(try store.totalUsage(), 240)
        XCTAssertEqual(try store.usageEventCount(), 1)
    }

    func testForkHeaderFailureIsRetriedWithUnchangedDiscoverySnapshot() throws {
        let fixture = try CodexFixture.make(events: [.sessionCLI, .turn(model: "gpt-synthetic"),
            .token(input: 200, cached: 80, output: 40, reasoning: 10, plan: "plus")])
        let child = try writeFork(fixture: fixture)
        let files = try CodexSourceDiscovery().discover(rootURL: fixture.codexRoot).rollouts
        let hidden = child.appendingPathExtension("temporary")
        try FileManager.default.moveItem(at: child, to: hidden)
        var deduplicator = ForkUsageDeduplicator()
        var failures: [String] = []
        let partial = try deduplicator.copiedFingerprints(in: files) { failures.append($0) }
        XCTAssertTrue(partial.isEmpty)
        XCTAssertEqual(failures.count, 1)
        try FileManager.default.moveItem(at: hidden, to: child)
        XCTAssertEqual(try deduplicator.copiedFingerprints(in: files).count, 1)
    }

    func testForkReconciliationHandlesLargeResponseItems() throws {
        let fixture = try CodexFixture.make(events: [.sessionCLI, .turn(model: "gpt-synthetic"),
            .token(input: 200, cached: 80, output: 40, reasoning: 10, plan: "plus")])
        defer { try? FileManager.default.removeItem(at: fixture.codexRoot) }
        _ = try writeFork(fixture: fixture)
        let handle = try FileHandle(forWritingTo: fixture.rolloutURL)
        try handle.seekToEnd()
        let padding = String(repeating: "x", count: 256 * 1_024)
        let response = Data("{\"type\":\"response_item\",\"payload\":{\"type\":\"message\",\"content\":\"\(padding)\"}}\n".utf8)
        for _ in 0..<128 { try handle.write(contentsOf: response) }
        try handle.close()

        let files = try CodexSourceDiscovery().discover(rootURL: fixture.codexRoot).rollouts
        var deduplicator = ForkUsageDeduplicator()
        let copies = try deduplicator.copiedFingerprints(in: files)
        XCTAssertEqual(copies.count, 1)
    }

    func testForkReconciliationDefersRecordsAppendedAfterDiscovery() throws {
        let fixture = try CodexFixture.make(events: [.sessionCLI, .turn(model: "gpt-synthetic"),
            .token(input: 200, cached: 80, output: 40, reasoning: 10, plan: "plus")])
        defer { try? FileManager.default.removeItem(at: fixture.codexRoot) }
        let child = try writeFork(fixture: fixture)
        let lines = try String(contentsOf: child, encoding: .utf8).split(separator: "\n")
        let copiedToken = try XCTUnwrap(lines.last)
        try Data((lines.dropLast().joined(separator: "\n") + "\n").utf8).write(to: child)
        let discovery = CodexSourceDiscovery()
        let beforeAppend = try discovery.discover(rootURL: fixture.codexRoot).rollouts

        let handle = try FileHandle(forWritingTo: child)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((copiedToken + "\n").utf8))
        try handle.close()

        var deduplicator = ForkUsageDeduplicator()
        XCTAssertTrue(try deduplicator.copiedFingerprints(in: beforeAppend).isEmpty)
        let afterAppend = try discovery.discover(rootURL: fixture.codexRoot).rollouts
        XCTAssertEqual(try deduplicator.copiedFingerprints(in: afterAppend).count, 1)
    }

    func testForkHeaderAcrossChunksInPlainAndCompressedFiles() throws {
        let fixture = try CodexFixture.make(events: [.sessionCLI, .turn(model: "gpt-synthetic"),
            .token(input: 200, cached: 80, output: 40, reasoning: 10, plan: "plus")])
        defer { try? FileManager.default.removeItem(at: fixture.codexRoot) }
        let child = try writeFork(fixture: fixture)
        let original = try String(contentsOf: child, encoding: .utf8)
        let padding = String(repeating: "x", count: 10 * 1_024)
        let expanded = original
            .replacingOccurrences(of: "2026-07-15T00:00:00.000Z", with: "2026-07-15T00:00:00Z")
            .replacingOccurrences(of: "\"cli_version\":", with: "\"padding\":\"\(padding)\",\"cli_version\":")
        try Data(expanded.utf8).write(to: child)
        let discovery = CodexSourceDiscovery()
        var deduplicator = ForkUsageDeduplicator()
        XCTAssertEqual(try deduplicator.copiedFingerprints(in: discovery.discover(rootURL: fixture.codexRoot).rollouts).count, 1)

        try syntheticZstd(Data(expanded.utf8)).write(to: child.appendingPathExtension("zst"))
        try FileManager.default.removeItem(at: child)
        XCTAssertEqual(try deduplicator.copiedFingerprints(in: discovery.discover(rootURL: fixture.codexRoot).rollouts).count, 1)
    }

    func testForkReconciliationHandlesManyUsageEvents() throws {
        let fixture = try CodexFixture.make(events: [.sessionCLI, .turn(model: "gpt-synthetic"),
            .token(input: 200, cached: 80, output: 40, reasoning: 10, plan: "plus")])
        defer { try? FileManager.default.removeItem(at: fixture.codexRoot) }
        _ = try writeFork(fixture: fixture)
        let handle = try FileHandle(forWritingTo: fixture.rolloutURL)
        try handle.seekToEnd()
        let event = CodexFixture.Event.token(input: 200, cached: 80, output: 40, reasoning: 10, plan: "plus")
        let batch = Data(String(repeating: event.line + "\n", count: 5_000).utf8)
        try handle.write(contentsOf: batch)
        try handle.close()

        let files = try CodexSourceDiscovery().discover(rootURL: fixture.codexRoot).rollouts
        var deduplicator = ForkUsageDeduplicator()
        let copies = try deduplicator.copiedFingerprints(in: files)
        XCTAssertEqual(copies.count, 1)
    }

    private func writeFork(fixture: CodexFixture, variant: String = "copied") throws -> URL {
        let child = fixture.rolloutURL.deletingLastPathComponent().appending(path: "child.jsonl")
        let relationship = variant == "unrelated" ? "parent_thread_id" : "forked_from_id"
        let timestamp = variant == "parent-after-fork" ? "2026-07-13T00:00:00.000Z" : "2026-07-15T00:00:00.000Z"
        let turn = variant == "different-turn" ? "child-own-turn" : "turn-1"
        let lines = [
            "{\"timestamp\":\"\(timestamp)\",\"type\":\"session_meta\",\"payload\":{\"id\":\"synthetic-child\",\"cli_version\":\"1.0.0\",\"\(relationship)\":\"\(CodexFixture.threadID)\"}}",
            "{\"type\":\"turn_context\",\"payload\":{\"turn_id\":\"\(turn)\",\"model\":\"gpt-synthetic\"}}",
            CodexFixture.Event.token(input: 200, cached: 80, output: 40, reasoning: 10, plan: "plus", second: 7).line
                .replacingOccurrences(of: "2026-07-14", with: "2026-07-15")
        ]
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: child)
        return child
    }

    func testCompressedHistorySurvivesRefreshRestartArchiveAndRebuildWithoutDuplicates() async throws {
        let fixture = try CodexFixture.make(events: [.sessionCLI, .turn(model: "gpt-synthetic"),
            .token(input: 100, cached: 40, output: 20, reasoning: 5, plan: "plus")])
        try fixture.installIndex(archived: false, childEdgeStatus: "running", updatedAtMilliseconds: 2_000)
        let store = try UsageStore(databaseURL: fixture.databaseURL)
        let importer = CodexImporter(rootURL: fixture.codexRoot, store: store)
        let initial = await importer.refresh(scope: .history)
        XCTAssertTrue(initial.isSuccessful, "\(initial.issues)")
        let compressed = fixture.rolloutURL.appendingPathExtension("zst")
        try syntheticZstd(Data(contentsOf: fixture.rolloutURL)).write(to: compressed)
        let overlap = await importer.refresh(scope: .history)
        XCTAssertTrue(overlap.isSuccessful, "\(overlap.issues)")
        XCTAssertEqual(overlap.discoveredFileIDs?.count, 2)
        XCTAssertEqual(try store.totalUsage(), 120)
        XCTAssertEqual(try store.usageEventCount(), 1)
        try FileManager.default.removeItem(at: fixture.rolloutURL)
        let restarted = CodexImporter(rootURL: fixture.codexRoot, store: store)
        let repeated = await restarted.refresh(scope: .history)
        XCTAssertTrue(repeated.isSuccessful, "\(repeated.issues)")
        XCTAssertEqual(repeated.processedFileCount, 0)
        let rebuilt = await restarted.rebuildFromLocalData()
        XCTAssertTrue(rebuilt.isSuccessful, "\(rebuilt.issues)")
        XCTAssertEqual(try store.totalUsage(), 120)
        XCTAssertEqual(try store.usageEventCount(), 1)
        let archive = fixture.codexRoot.appending(path: "archived_sessions/rollout.jsonl.zst")
        try FileManager.default.createDirectory(at: archive.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: compressed, to: archive)
        let archived = await restarted.refresh(scope: .history)
        XCTAssertTrue(archived.isSuccessful, "\(archived.issues)")
        XCTAssertEqual(try store.totalUsage(), 120)
        XCTAssertEqual(try store.usageEventCount(), 1)
    }

    func testDamagedCompressedSourceDoesNotCommitAndRecoversWhenCompleted() async throws {
        let fixture = try CodexFixture.make(events: [.sessionCLI, .turn(model: "gpt-synthetic"),
            .token(input: 100, cached: 40, output: 20, reasoning: 5, plan: "plus")])
        let compressed = fixture.rolloutURL.appendingPathExtension("zst")
        let frame = try syntheticZstd(Data(contentsOf: fixture.rolloutURL))
        try frame.dropLast().write(to: compressed)
        try FileManager.default.removeItem(at: fixture.rolloutURL)
        let store = try UsageStore(databaseURL: fixture.databaseURL)
        let importer = CodexImporter(rootURL: fixture.codexRoot, store: store)
        let failed = await importer.refresh(scope: .history)
        XCTAssertEqual(failed.issues.map(\.kind), [.read])
        XCTAssertEqual(try store.totalUsage(), 0)
        let fileID = try XCTUnwrap(failed.discoveredFileIDs?.first)
        XCTAssertNil(try store.fileCheckpoint(fileID: fileID))
        try frame.write(to: compressed)
        let recovered = await importer.refresh(scope: .history)
        XCTAssertTrue(recovered.isSuccessful)
        XCTAssertEqual(try store.totalUsage(), 120)
        let checkpoint = try XCTUnwrap(store.fileCheckpoint(fileID: fileID))
        XCTAssertGreaterThan(checkpoint.committedOffset, checkpoint.fileSize)
        XCTAssertEqual(checkpoint.committedOffset, checkpoint.activityCommittedOffset)
    }

    func testVisualizationRootsMergeHistoricalUsageWithoutChangingTokensOrCheckpoint() async throws {
        let fixture = try CodexFixture.make(events: [.sessionCLI])
        let root = "/synthetic/business"
        let output = fixture.codexRoot.appending(path:
            "visualizations/2026/09/02/00000000-0000-4000-8000-000000000001").path
        try fixture.append(.turnInWorkspace(model: "gpt-synthetic", roots: [root, output]))
        try fixture.append(.token(input: 100, cached: 40, output: 20, reasoning: 5, plan: "plus"))
        let store = try UsageStore(databaseURL: fixture.databaseURL)
        let initial = await CodexImporter(rootURL: fixture.codexRoot, store: store).refresh(scope: .history)
        XCTAssertTrue(initial.isSuccessful)
        let clean = try XCTUnwrap(store.usageEvents().first?.workspace)
        XCTAssertEqual(clean.name, "business")
        XCTAssertEqual(clean.rootCount, 1)
        let fileID = try XCTUnwrap(initial.discoveredFileIDs?.first)
        let offset = try store.fileCheckpoint(fileID: fileID)?.committedOffset

        // Recreate the identity saved by older versions, retaining original event evidence.
        let legacy = try XCTUnwrap(WorkspaceIdentity.resolve(rootPaths: [root, output]))
        let database = try SQLiteDatabase(url: fixture.databaseURL)
        try database.execute(sql:
            "UPDATE usage_events SET workspace_id = ?, workspace_name = ?, workspace_root_count = 2",
            bindings: [.text(legacy.id), .text(legacy.name)])
        let restarted = CodexImporter(rootURL: fixture.codexRoot, store: store)
        let repaired = await restarted.refresh(scope: .foreground)
        XCTAssertTrue(repaired.isSuccessful)
        XCTAssertEqual(try store.workspaceAliases()[legacy.id], clean.id)
        XCTAssertEqual(try store.fileCheckpoint(fileID: fileID)?.committedOffset, offset)
        XCTAssertEqual(try store.usageEvents().first?.workspace, legacy)

        try fixture.append(.turnInWorkspace(model: "gpt-synthetic", roots: [root]))
        try fixture.append(.token(input: 200, cached: 80, output: 40, reasoning: 10, plan: "plus", second: 6))
        let refreshed = await restarted.refresh(scope: .history)
        XCTAssertTrue(refreshed.isSuccessful)
        let ranking = try DashboardQueryService(store: store)
            .snapshot(now: Date(timeIntervalSince1970: 2_000_000_000), calendar: .current).workspaceUsage.allTime
        XCTAssertEqual(ranking.workspaceCount, 1)
        XCTAssertEqual(ranking.entries.first?.name, "business")
        XCTAssertEqual(ranking.totalTokens, 240)
        let rebuilt = await restarted.rebuildFromLocalData()
        XCTAssertTrue(rebuilt.isSuccessful)
        XCTAssertEqual(try store.totalUsage(), 240)
        XCTAssertTrue(try store.usageEvents().allSatisfy { $0.workspace == clean })
    }

    func testVisualizationFilteringPreservesBusinessUUIDDirectoriesAndMultipleRoots() async throws {
        let fixture = try CodexFixture.make(events: [.sessionCLI])
        let roots = ["/synthetic/business", "/synthetic/00000000-0000-4000-8000-000000000001"]
        let output = fixture.codexRoot.appending(path:
            "visualizations/2026/09/02/00000000-0000-4000-8000-000000000002").path
        try fixture.append(.turnInWorkspace(model: "gpt-synthetic", roots: roots + [output]))
        try fixture.append(.token(input: 100, cached: 40, output: 20, reasoning: 5, plan: "plus"))
        let store = try UsageStore(databaseURL: fixture.databaseURL)
        let result = await CodexImporter(rootURL: fixture.codexRoot, store: store).refresh(scope: .history)
        XCTAssertTrue(result.isSuccessful)
        XCTAssertEqual(try store.usageEvents().first?.workspace, WorkspaceIdentity.resolve(rootPaths: roots))
    }

    func testRefreshBindsHistoricalUsageAfterRepositoryIdentityChanges() async throws {
        try await checkHistoricalBindingAfterIdentityChange(warmBeforeConfiguration: false)
    }

    func testHistoricalBindingRechecksUnchangedFileWhenConfigurationAppears() async throws {
        try await checkHistoricalBindingAfterIdentityChange(warmBeforeConfiguration: true)
    }

    private func checkHistoricalBindingAfterIdentityChange(warmBeforeConfiguration: Bool) async throws {
        let roots = ["/synthetic/public-project", "/synthetic/private-project"]
        let fixture = try CodexFixture.make(events: [
            .sessionCLI,
            .turnInWorkspace(model: "gpt-synthetic", roots: roots),
            .token(input: 100, cached: 40, output: 20, reasoning: 5, plan: "plus")
        ])
        let store = try UsageStore(databaseURL: fixture.databaseURL)
        let originalImporter = CodexImporter(
            rootURL: fixture.codexRoot, store: store,
            repositoryResolver: MappingRepositoryIdentityResolver(repositoryIDs: [
                roots[0]: "old-public-repository", roots[1]: "old-private-repository"
            ])
        )
        let imported = await originalImporter.refresh(scope: .history)
        XCTAssertTrue(imported.isSuccessful)
        let originalUsage = try XCTUnwrap(store.usageEvents().first)
        let fileID = try XCTUnwrap(imported.discoveredFileIDs?.first)
        let originalOffset = try store.fileCheckpoint(fileID: fileID)?.committedOffset
        let restartedImporter = CodexImporter(
            rootURL: fixture.codexRoot, store: store,
            repositoryResolver: MappingRepositoryIdentityResolver(repositoryIDs: [
                roots[0]: "new-public-repository", roots[1]: "new-private-repository"
            ])
        )

        if warmBeforeConfiguration {
            for _ in 0..<2 {
                let result = await restartedImporter.refresh(scope: .foreground)
                XCTAssertTrue(result.isSuccessful)
                XCTAssertTrue(try store.boundWorkspaceIDs().isEmpty)
            }
        }
        try Data(#"{"local-projects":{"project-a":{"name":"Two directories","rootPaths":["/synthetic/public-project","/synthetic/private-project"],"updatedAt":2000}}}"#.utf8)
            .write(to: fixture.codexRoot.appending(path: ".codex-global-state.json"))
        let refreshed = await restartedImporter.refresh(scope: .foreground)
        let entry = try XCTUnwrap(DashboardQueryService(store: store)
            .snapshot(now: Date(timeIntervalSince1970: 2_000_000_000), calendar: .current)
            .workspaceUsage.allTime.entries.first)

        XCTAssertTrue(refreshed.isSuccessful)
        XCTAssertEqual(refreshed.processedFileCount, 0)
        XCTAssertEqual(entry.name, "Two directories")
        XCTAssertEqual(entry.configuredDirectories.map(\.name), ["private-project", "public-project"])
        XCTAssertEqual(entry.tokens, 120)
        XCTAssertEqual(try store.usageEventCount(), 1)
        XCTAssertEqual(try store.usageEvents().first?.workspace, originalUsage.workspace)
        XCTAssertEqual(try store.fileCheckpoint(fileID: fileID)?.committedOffset, originalOffset)
    }

    func testHistoricalBindingRepairKeepsReusedTurnIDsInDifferentRootSetsSeparate() async throws {
        let firstRoots = ["/synthetic/first", "/synthetic/first-private"]
        let secondRoots = ["/synthetic/second", "/synthetic/second-private"]
        let fixture = try CodexFixture.make(events: [
            .sessionCLI,
            .turnInWorkspace(model: "gpt-synthetic", roots: firstRoots),
            .token(input: 100, cached: 40, output: 20, reasoning: 5, plan: "plus"),
            .turnInWorkspace(model: "gpt-synthetic", roots: secondRoots),
            .token(input: 200, cached: 80, output: 40, reasoning: 10, plan: "plus", second: 6)
        ])
        let store = try UsageStore(databaseURL: fixture.databaseURL)
        let roots = firstRoots + secondRoots
        let oldImporter = CodexImporter(
            rootURL: fixture.codexRoot, store: store,
            repositoryResolver: MappingRepositoryIdentityResolver(
                repositoryIDs: Dictionary(uniqueKeysWithValues: roots.map { ($0, "old-\($0)") })
            )
        )
        let initial = await oldImporter.refresh(scope: .history)
        XCTAssertTrue(initial.isSuccessful)
        let state: [String: Any] = ["local-projects": [
            "a": ["name": "First", "rootPaths": firstRoots],
            "b": ["name": "Second", "rootPaths": secondRoots]
        ]]
        try JSONSerialization.data(withJSONObject: state)
            .write(to: fixture.codexRoot.appending(path: ".codex-global-state.json"))
        let newImporter = CodexImporter(
            rootURL: fixture.codexRoot, store: store,
            repositoryResolver: MappingRepositoryIdentityResolver(
                repositoryIDs: Dictionary(uniqueKeysWithValues: roots.map { ($0, "new-\($0)") })
            )
        )

        let refreshed = await newImporter.refresh(scope: .foreground)
        let ranking = try DashboardQueryService(store: store)
            .snapshot(now: Date(timeIntervalSince1970: 2_000_000_000), calendar: .current)
            .workspaceUsage.allTime

        XCTAssertTrue(refreshed.isSuccessful)
        XCTAssertEqual(ranking.entries.map(\.name), ["First", "Second"])
        XCTAssertEqual(ranking.entries.map(\.tokens), [120, 120])
        XCTAssertEqual(ranking.entries.map { $0.configuredDirectories.map(\.name) },
                       [["first", "first-private"], ["second", "second-private"]])
        XCTAssertEqual(try store.usageEventCount(), 2)
    }

    func testWorkspaceDirectoryChangesRefreshWithoutNewUsageAndSurviveRestart() async throws {
        let fixture = try CodexFixture.make(events: [
            .sessionCLI,
            .turnInWorkspace(model: "gpt-synthetic", roots: ["/synthetic/first", "/synthetic/second"]),
            .token(input: 100, cached: 40, output: 20, reasoning: 5, plan: "plus")
        ])
        let stateURL = fixture.codexRoot.appending(path: ".codex-global-state.json")
        try Data(#"{"local-projects":{"project-a":{"name":"Project A","rootPaths":["/synthetic/first","/synthetic/second"],"updatedAt":1000}}}"#.utf8).write(to: stateURL)
        let store = try UsageStore(databaseURL: fixture.databaseURL)
        let importer = CodexImporter(rootURL: fixture.codexRoot, store: store)
        let first = await importer.refresh(scope: .history)
        XCTAssertTrue(first.isSuccessful)
        let query = DashboardQueryService(store: store)
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let original = try XCTUnwrap(query.snapshot(now: now, calendar: .current).workspaceUsage.allTime.entries.first)
        XCTAssertEqual(original.rootCount, 2)

        try Data(#"{"local-projects":{"project-a":{"name":"Renamed Project","rootPaths":["/synthetic/first","/synthetic/second","/synthetic/third"],"updatedAt":2000}}}"#.utf8).write(to: stateURL)
        let refreshed = await importer.refresh(scope: .foreground)
        XCTAssertTrue(refreshed.isSuccessful)
        XCTAssertEqual(refreshed.processedFileCount, 0)
        let updated = try XCTUnwrap(query.snapshot(now: now, calendar: .current).workspaceUsage.allTime.entries.first)
        XCTAssertEqual(updated.id, original.id)
        XCTAssertEqual(updated.name, "Renamed Project")
        XCTAssertEqual(updated.rootCount, 3)
        XCTAssertEqual(updated.configuredDirectories.map(\.name), ["first", "second", "third"])
        XCTAssertEqual(updated.tokens, 120)

        // A replacement removes both original roots; matching by overlap cannot repair this.
        try Data(#"{"local-projects":{"project-a":{"name":"Renamed Project","rootPaths":["/synthetic/replacement"],"updatedAt":3000}}}"#.utf8).write(to: stateURL)
        let reopenedStore = try UsageStore(databaseURL: fixture.databaseURL)
        let restarted = CodexImporter(rootURL: fixture.codexRoot, store: reopenedStore)
        let result = await restarted.refresh(scope: .foreground)
        XCTAssertTrue(result.isSuccessful)
        let final = try XCTUnwrap(DashboardQueryService(store: reopenedStore)
            .snapshot(now: now, calendar: .current).workspaceUsage.allTime.entries.first)
        XCTAssertEqual(final.id, original.id)
        XCTAssertEqual(final.rootCount, 1)
        XCTAssertEqual(final.configuredDirectories.map(\.name), ["replacement"])
        XCTAssertEqual(final.tokens, 120)
        XCTAssertEqual(try reopenedStore.usageEventCount(), 1)

        try fixture.append(.turnInWorkspace(model: "gpt-synthetic", roots: ["/synthetic/replacement"]))
        try fixture.append(.token(input: 200, cached: 80, output: 40, reasoning: 10, plan: "plus", second: 6))
        let appended = await restarted.refresh(scope: .history)
        XCTAssertTrue(appended.isSuccessful)
        let ranking = try DashboardQueryService(store: reopenedStore)
            .snapshot(now: now, calendar: .current).workspaceUsage.allTime
        XCTAssertEqual(ranking.workspaceCount, 1)
        XCTAssertEqual(ranking.totalTokens, 240)
        XCTAssertEqual(ranking.entries.first?.id, original.id)

        try FileManager.default.removeItem(at: stateURL)
        let rebuilt = await restarted.rebuildFromLocalData()
        XCTAssertTrue(rebuilt.isSuccessful)
        let restored = try XCTUnwrap(DashboardQueryService(store: reopenedStore)
            .snapshot(now: now, calendar: .current).workspaceUsage.allTime.entries.first)
        XCTAssertEqual(restored.id, original.id)
        XCTAssertEqual(restored.configuredDirectories.map(\.name), ["replacement"])
        XCTAssertEqual(restored.tokens, 240)
    }

    func testImportsUsageQuotaAndSessionOnceAcrossRefreshes() async throws {
        let fixture = try CodexFixture.make(events: [
            .sessionDesktop,
            .turn(model: "gpt-synthetic"),
            .started,
            .token(input: 1_000, cached: 600, output: 100, reasoning: 40, plan: "plus"),
            .completed,
            .unknown
        ])
        let store = try UsageStore(databaseURL: fixture.databaseURL)
        let importer = CodexImporter(rootURL: fixture.codexRoot, store: store)

        let first = await importer.refresh(scope: .history)
        let second = await importer.refresh(scope: .history)

        XCTAssertTrue(first.isSuccessful)
        XCTAssertEqual(first.processedFileCount, 1)
        XCTAssertEqual(first.discoveredFileIDs?.count, 1)
        XCTAssertEqual(second.skippedFileCount, 1)
        XCTAssertEqual(try store.totalUsage(), 1_100)
        XCTAssertEqual(try store.usageEvents().first?.project.name, "AgentVistaFixture")
        XCTAssertEqual(try store.usageEvents().first?.workspace.name, "AgentVistaFixture")
        XCTAssertTrue(try store.usageEvents().first?.workspace.isInferred ?? false)
        let inferredWorkspace = try XCTUnwrap(store.usageEvents().first?.workspace)
        let fileID = try XCTUnwrap(first.discoveredFileIDs?.first)
        XCTAssertEqual(try store.fileCheckpoint(fileID: fileID)?.workspace, inferredWorkspace)
        XCTAssertEqual(
            try store.threadCheckpoint(threadID: CodexFixture.threadID)?.currentWorkspace,
            inferredWorkspace
        )
        XCTAssertEqual(try store.usageEvents().first?.turnID, "turn-1")
        XCTAssertEqual(try store.latestQuotas().map(\.observation.kind), [.fiveHour, .weekly])
        XCTAssertEqual(try store.sessions().first?.activity, .completed)
        XCTAssertEqual(try store.sessions().first?.sourceKind, .desktop)
        XCTAssertEqual(try store.usageEventCount(), 1)
        XCTAssertEqual(try store.quotaEventCount(), 2)
        XCTAssertEqual(try store.sessionStateEventCount(), 2)
    }

    func testImporterAttributesUsageAndCheckpointsToTurnWorkspace() async throws {
        let roots = [
            "/synthetic/guide-performance",
            "/synthetic/retail-sales"
        ]
        let fixture = try CodexFixture.make(events: [
            .sessionCLI,
            .turnInWorkspace(model: "gpt-synthetic", roots: roots),
            .token(input: 100, cached: 40, output: 20, reasoning: 5, plan: "plus")
        ])
        let store = try UsageStore(databaseURL: fixture.databaseURL)
        let result = await CodexImporter(rootURL: fixture.codexRoot, store: store)
            .refresh(scope: .history)

        XCTAssertTrue(result.isSuccessful, "workspace import issues: \(result.issues)")
        let expected = try XCTUnwrap(WorkspaceIdentity.resolve(rootPaths: roots))
        XCTAssertEqual(try store.usageEvents().first?.workspace, expected)
        XCTAssertFalse(try store.usageEvents().first?.workspace.isInferred ?? true)
        let fileID = try XCTUnwrap(result.discoveredFileIDs?.first)
        XCTAssertEqual(try store.fileCheckpoint(fileID: fileID)?.workspace, expected)
        XCTAssertEqual(
            try store.threadCheckpoint(threadID: CodexFixture.threadID)?.currentWorkspace,
            expected
        )
    }

    func testImporterUsesArchivedCodexWorkspaceNameAndKeepsItAcrossRebuilds() async throws {
        let roots = ["/synthetic/retail-sales", "/synthetic/guide-performance"]
        let fixture = try CodexFixture.make(events: [
            .sessionCLI,
            .turnInWorkspace(model: "gpt-synthetic", roots: roots),
            .token(input: 100, cached: 40, output: 20, reasoning: 5, plan: "plus")
        ])
        let archivedState = fixture.codexRoot
            .appending(path: "..codex-global-state.json.tmp-archived")
        try Data(#"{"local-projects":{"archived":{"name":"open-api","rootPaths":["/synthetic/retail-sales","/synthetic/guide-performance"]}}}"#.utf8)
            .write(to: archivedState)
        let repositoryResolver = MappingRepositoryIdentityResolver(repositoryIDs: [
            "/synthetic/retail-sales": "retail-repository",
            "/synthetic/guide-performance": "guide-repository"
        ])
        let store = try UsageStore(databaseURL: fixture.databaseURL)
        let firstImporter = CodexImporter(
            rootURL: fixture.codexRoot,
            store: store,
            repositoryResolver: repositoryResolver
        )

        let first = await firstImporter.refresh(scope: .history)

        XCTAssertTrue(first.isSuccessful)
        let firstWorkspace = try XCTUnwrap(store.usageEvents().first?.workspace)
        XCTAssertEqual(firstWorkspace.name, "open-api")
        XCTAssertEqual(firstWorkspace.rootCount, 2)

        try FileManager.default.removeItem(at: archivedState)
        let secondImporter = CodexImporter(
            rootURL: fixture.codexRoot,
            store: store,
            repositoryResolver: repositoryResolver
        )
        let rebuilt = await secondImporter.rebuildFromLocalData()

        XCTAssertTrue(rebuilt.isSuccessful)
        XCTAssertEqual(try store.usageEvents().first?.workspace, firstWorkspace)
        XCTAssertEqual(try store.workspaceCatalog()[firstWorkspace.id]?.name, "open-api")
    }

    func testImporterPersistsRepositoryIdentityResolvedFromSessionWorkingDirectory() async throws {
        let fixture = try CodexFixture.make(events: [
            .sessionCLI,
            .turn(model: "gpt-synthetic"),
            .token(input: 100, cached: 40, output: 20, reasoning: 5, plan: "plus")
        ])
        let store = try UsageStore(databaseURL: fixture.databaseURL)
        let importer = CodexImporter(
            rootURL: fixture.codexRoot,
            store: store,
            repositoryResolver: FixedRepositoryIdentityResolver(repositoryID: "repository-1")
        )

        let result = await importer.refresh(scope: .history)

        XCTAssertTrue(result.isSuccessful)
        XCTAssertEqual(try store.usageEvents().first?.project.repositoryID, "repository-1")
        XCTAssertEqual(
            try store.fileCheckpoint(fileID: try XCTUnwrap(result.discoveredFileIDs?.first))?
                .project?.repositoryID,
            "repository-1"
        )
    }

    func testDefaultImporterDoesNotInspectSessionWorkingDirectory() async throws {
        let fixture = try CodexFixture.make(events: [.sessionCLI])
        let workingDirectory = fixture.codexRoot.appending(path: "private-project")
        let gitDirectory = workingDirectory.appending(path: ".git")
        let fileManager = FileManager.default
        try fileManager.createDirectory(
            at: gitDirectory.appending(path: "objects"), withIntermediateDirectories: true
        )
        try fileManager.createDirectory(
            at: gitDirectory.appending(path: "refs/heads"), withIntermediateDirectories: true
        )
        try Data("ref: refs/heads/main\n".utf8)
            .write(to: gitDirectory.appending(path: "HEAD"))
        let remote = "https://example.invalid/private-project.git"
        try Data("[core]\n\trepositoryformatversion = 0\n\tbare = false\n[remote \"origin\"]\n\turl = \(remote)\n".utf8)
            .write(to: gitDirectory.appending(path: "config"))
        // A cold /usr/bin/git can take several seconds on the macOS runner.
        // This positive control checks the fixture before the default importer runs.
        let resolver = GitRepositoryIdentityResolver(commandTimeout: .seconds(10))
        let repositoryID = try XCTUnwrap(resolver.repositoryID(forWorkingDirectory: workingDirectory.path))
        XCTAssertEqual(repositoryID, GitRepositoryIdentityResolver.repositoryID(repositoryURL: remote))
        try fixture.appendRaw("""
            {"type":"session_meta","payload":{"id":"\(CodexFixture.threadID)","source":"cli","cli_version":"1.0.0","cwd":"\(workingDirectory.path)"}}
            """ + "\n")
        try fixture.append(.turnInWorkspace(
            model: "gpt-synthetic", roots: [workingDirectory.path]
        ))
        try fixture.append(.token(
            input: 100, cached: 40, output: 20, reasoning: 5, plan: "plus"
        ))
        let store = try UsageStore(databaseURL: fixture.databaseURL)

        let result = await CodexImporter(rootURL: fixture.codexRoot, store: store)
            .refresh(scope: .history)

        XCTAssertTrue(result.isSuccessful)
        XCTAssertNil(try store.usageEvents().first?.project.repositoryID)
        XCTAssertEqual(
            try store.usageEvents().first?.workspace,
            WorkspaceIdentity.resolve(rootPaths: [workingDirectory.path])
        )
    }

    func testImporterPrefersEmbeddedRepositoryIdentityOverWorkingDirectoryFallback() async throws {
        let fixture = try CodexFixture.make(events: [
            .sessionCLIWithRepository,
            .turn(model: "gpt-synthetic"),
            .token(input: 100, cached: 40, output: 20, reasoning: 5, plan: "plus")
        ])
        let store = try UsageStore(databaseURL: fixture.databaseURL)
        let importer = CodexImporter(
            rootURL: fixture.codexRoot,
            store: store,
            repositoryResolver: FixedRepositoryIdentityResolver(repositoryID: "fallback-repository")
        )

        let result = await importer.refresh(scope: .history)

        XCTAssertTrue(result.isSuccessful)
        XCTAssertEqual(
            try store.usageEvents().first?.project.repositoryID,
            GitRepositoryIdentityResolver.repositoryID(
                repositoryURL: "git@github.com:ychp-ai/AgentVista.git"
            )
        )
    }

    func testRebuildFromLocalDataClearsAllImportedRowsAndRescansHistory() async throws {
        let fixture = try CodexFixture.make(events: [
            .sessionCLI,
            .turn(model: "gpt-synthetic"),
            .activity,
            .token(input: 100, cached: 40, output: 20, reasoning: 5, plan: "plus")
        ])
        let store = try UsageStore(databaseURL: fixture.databaseURL)
        let importer = CodexImporter(rootURL: fixture.codexRoot, store: store)
        _ = await importer.refresh(scope: .history)

        try store.commit(ImportBatch(
            file: FileCheckpoint(
                fileID: "stale-file", deviceID: 1, inode: 1,
                path: "/synthetic/stale.jsonl", fileSize: 1, committedOffset: 1,
                generation: 0, threadID: "stale-thread", lastRecordAtMilliseconds: 1_000,
                lastSuccessAtMilliseconds: 1_000, formatStatus: "supported", lastError: nil,
                activityCommittedOffset: 1
            ),
            usageEvents: [StoredUsageEvent(
                fingerprint: "stale-usage", observedAtMilliseconds: 1_000,
                threadID: "stale-thread", sourceKind: .cli, model: "stale-model",
                plan: PlanResolver.resolve(rawValue: "plus"),
                usage: TokenUsageDelta(
                    uncachedInput: 500, cachedInput: 0, visibleOutput: 0, reasoning: 0
                ),
                sourceFileID: "stale-file", sourceOffset: 1
            )],
            quotaEvents: [],
            stateEvents: [],
            activityEvents: [StoredActivityEvent(
                fingerprint: "stale-activity", observedAtMilliseconds: 1_000,
                threadID: "stale-thread", turnID: "stale-turn", kind: .tool,
                name: "stale-tool", sourceKind: .cli,
                sourceFileID: "stale-file", sourceOffset: 1
            )],
            sessions: [],
            threadCheckpoints: []
        ))
        XCTAssertEqual(try store.totalUsage(), 620)
        XCTAssertEqual(try store.activityEventCount(), 3)

        let progressRecorder = ImportProgressRecorder()
        let result = await importer.rebuildFromLocalData { progress in
            await progressRecorder.record(progress)
        }

        XCTAssertTrue(result.isSuccessful)
        XCTAssertEqual(result.scope, .history)
        XCTAssertEqual(result.processedFileCount, 1)
        let progressUpdates = await progressRecorder.updates
        XCTAssertEqual(
            progressUpdates,
            [
                .resetting,
                .discovering,
                .importing(completed: 0, total: 1),
                .importing(completed: 1, total: 1)
            ]
        )
        XCTAssertEqual(try store.totalUsage(), 120)
        XCTAssertEqual(try store.activityEventCount(), 2)
        XCTAssertNil(try store.fileCheckpoint(fileID: "stale-file"))
        XCTAssertEqual(
            try store.activityCounts(
                kind: .tool, fromMilliseconds: nil, toMilliseconds: nil, limit: 6
            ).map(\.name),
            ["exec_command"]
        )
    }

    func testActivityHistoryBackfillUsesIndependentCheckpointAndIsIdempotent() async throws {
        let fixture = try CodexFixture.make(events: [
            .sessionCLI,
            .turn(model: "gpt-synthetic"),
            .started,
            .activity,
            .completed
        ])
        let store = try UsageStore(databaseURL: fixture.databaseURL)
        let importer = CodexImporter(rootURL: fixture.codexRoot, store: store)
        _ = await importer.refresh(scope: .history)
        XCTAssertEqual(try store.activityEventCount(), 2)

        let database = try SQLiteDatabase(url: fixture.databaseURL)
        try database.execute(sql: "DELETE FROM activity_events")
        try database.execute(sql: "UPDATE source_files SET activity_committed_offset = 0")

        let backfill = await CodexImporter(rootURL: fixture.codexRoot, store: store).refresh(scope: .history)
        let checkpoint = try XCTUnwrap(try store.fileCheckpoint(fileID: try XCTUnwrap(
            CodexSourceDiscovery().discover(rootURL: fixture.codexRoot).rollouts.first?.fileID
        )))

        XCTAssertTrue(backfill.isSuccessful)
        XCTAssertEqual(backfill.processedFileCount, 1)
        XCTAssertEqual(checkpoint.committedOffset, try fixture.rolloutSize())
        XCTAssertEqual(checkpoint.activityCommittedOffset, try fixture.rolloutSize())
        XCTAssertEqual(try store.activityEventCount(), 2)
        let skills = try store.activityCounts(
            kind: .skill, fromMilliseconds: nil, toMilliseconds: nil, limit: 6
        )
        let tools = try store.activityCounts(
            kind: .tool, fromMilliseconds: nil, toMilliseconds: nil, limit: 6
        )
        XCTAssertEqual(skills.map(\.name), ["ai-code-review"])
        XCTAssertEqual(skills.map(\.count), [1])
        XCTAssertEqual(tools.map(\.name), ["exec_command"])
        XCTAssertEqual(tools.map(\.count), [1])

        let repeated = await CodexImporter(rootURL: fixture.codexRoot, store: store).refresh(scope: .history)
        XCTAssertEqual(repeated.skippedFileCount, 1)
        XCTAssertEqual(try store.activityEventCount(), 2)
    }

    func testMalformedActivityPayloadDoesNotBlockUsageImport() async throws {
        let fixture = try CodexFixture.make(events: [
            .sessionCLI,
            .turn(model: "gpt-synthetic")
        ])
        try fixture.appendRaw(#"{"timestamp":"not-a-date","type":"response_item","payload":{"type":"function_call","name":"exec_command"}}"# + "\n")
        try fixture.append(.token(
            input: 100, cached: 40, output: 20, reasoning: 5, plan: "plus"
        ))
        let store = try UsageStore(databaseURL: fixture.databaseURL)

        let result = await CodexImporter(rootURL: fixture.codexRoot, store: store).refresh(scope: .history)

        XCTAssertTrue(result.isSuccessful)
        XCTAssertTrue(result.issues.isEmpty)
        XCTAssertEqual(try store.totalUsage(), 120)
        XCTAssertEqual(try store.activityEventCount(), 0)
        let fileID = try XCTUnwrap(try store.sessions().first?.sourceFileID)
        let checkpoint = try XCTUnwrap(try store.fileCheckpoint(fileID: fileID))
        XCTAssertEqual(checkpoint.committedOffset, try fixture.rolloutSize())
        XCTAssertEqual(checkpoint.activityCommittedOffset, try fixture.rolloutSize())
    }

    func testAppendAddsOnlyPositiveDeltaAndArchiveMoveDoesNotDuplicate() async throws {
        let fixture = try CodexFixture.make(events: [
            .sessionCLI,
            .turn(model: "gpt-synthetic"),
            .token(input: 1_000, cached: 500, output: 100, reasoning: 20, plan: nil)
        ])
        let store = try UsageStore(databaseURL: fixture.databaseURL)
        let importer = CodexImporter(rootURL: fixture.codexRoot, store: store)
        _ = await importer.refresh(scope: .history)

        try fixture.append(.token(
            input: 1_500,
            cached: 700,
            output: 160,
            reasoning: 30,
            plan: nil,
            second: 6
        ))
        _ = await importer.refresh(scope: .history)
        try fixture.archiveRollout()
        _ = await importer.refresh(scope: .history)

        XCTAssertEqual(try store.totalUsage(), 1_660)
        XCTAssertEqual(try store.sessions().first?.archive, .archived)
        XCTAssertEqual(try store.usageEventCount(), 2)
    }

    @MainActor
    func testPersistentMalformedTailDoesNotDoubleForegroundImportAndRepairsOnNextRefresh() async throws {
        let fixture = try CodexFixture.make(events: [.sessionCLI, .turn(model: "gpt-synthetic"),
            .token(input: 100, cached: 40, output: 20, reasoning: 5, plan: "plus")])
        try fixture.appendRaw("{\n")
        let counter = RefreshCounts()
        let client = try LiveDashboardDataClient(
            codexRootURL: fixture.codexRoot, databaseURL: fixture.databaseURL,
            beforeImport: { _ in await counter.recordImport() }, beforeQuery: { await counter.recordQuery() }
        )
        let dashboard = DashboardStore(client: client, automaticRefreshEnabled: false)
        for round in 1...2 {
            await dashboard.refreshUsage()
            guard case .stale(let snapshot, _, _) = dashboard.state else { return XCTFail() }
            XCTAssertEqual(snapshot.totalTokens, 120)
            let imports = await counter.imports
            let queries = await counter.queries
            XCTAssertEqual(imports, round)
            XCTAssertEqual(queries, round)
        }
        try fixture.replace(events: [.sessionCLI, .turn(model: "gpt-synthetic"),
            .token(input: 100, cached: 40, output: 20, reasoning: 5, plan: "plus"),
            .token(input: 200, cached: 80, output: 40, reasoning: 10, plan: "plus", second: 7)])
        await dashboard.refreshUsage()
        guard case .loaded(let snapshot, _) = dashboard.state else { return XCTFail() }
        XCTAssertEqual(snapshot.totalTokens, 240)
        let imports = await counter.imports
        XCTAssertEqual(imports, 3)
    }

    private actor RefreshCounts {
        var imports = 0
        var queries = 0
        func recordImport() { imports += 1 }
        func recordQuery() { queries += 1 }
    }

    func testMalformedKnownEventStopsAtBadLineAndReportsOnlyControlledDetail() async throws {
        let fixture = try CodexFixture.make(events: [
            .sessionCLI,
            .turn(model: "gpt-synthetic"),
            .token(input: 100, cached: 40, output: 20, reasoning: 5, plan: "plus")
        ])
        let goodOffset = try fixture.rolloutSize()
        let secret = "SENSITIVE-SENTINEL"
        try fixture.appendRaw("{\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"secret\":\"\(secret)\"}\n")
        let store = try UsageStore(databaseURL: fixture.databaseURL)
        let importer = CodexImporter(rootURL: fixture.codexRoot, store: store)

        let result = await importer.refresh(scope: .history)
        let checkpoint = try XCTUnwrap(try store.sessions().first?.sourceFileID)
        let file = try XCTUnwrap(try store.fileCheckpoint(fileID: checkpoint))

        XCTAssertEqual(result.issues.map(\.kind), [.decode])
        XCTAssertTrue(result.successfullyProcessedFileIDs.isEmpty)
        XCTAssertFalse(result.issues[0].detail.contains(secret))
        XCTAssertFalse(result.issues[0].detail.contains(fixture.codexRoot.path))
        XCTAssertEqual(file.committedOffset, goodOffset)
        XCTAssertEqual(file.formatStatus, "error")
        XCTAssertEqual(file.lastError, "malformed-event")
        XCTAssertEqual(try store.totalUsage(), 120)

        let retry = await importer.refresh(scope: .history)
        XCTAssertEqual(retry.issues.map(\.kind), [.decode])
        XCTAssertEqual(try store.fileCheckpoint(fileID: checkpoint)?.committedOffset, goodOffset)
        XCTAssertEqual(try store.usageEventCount(), 1)
    }

    func testForegroundRetriesPreviouslyFailedOldFileEvenWhenCheckpointIsUnchanged() async throws {
        let fixture = try CodexFixture.make(events: [
            .sessionCLI,
            .turn(model: "gpt-synthetic"),
            .token(input: 100, cached: 40, output: 20, reasoning: 5, plan: "plus")
        ])
        try fixture.setRolloutModificationDate(Date(timeIntervalSince1970: 1_000))
        let newer = fixture.rolloutURL.deletingLastPathComponent().appending(path: "newer.jsonl")
        let newerData = try String(contentsOf: fixture.rolloutURL, encoding: .utf8)
            .replacingOccurrences(of: CodexFixture.threadID, with: "00000000-0000-0000-0000-000000000002")
        try Data(newerData.utf8).write(to: newer)

        let store = try UsageStore(databaseURL: fixture.databaseURL)
        let importer = CodexImporter(rootURL: fixture.codexRoot, store: store)
        let initial = await importer.refresh(scope: .history)
        XCTAssertTrue(initial.isSuccessful)
        let inventory = try CodexSourceDiscovery().discover(rootURL: fixture.codexRoot)
        let oldFileID = try XCTUnwrap(inventory.rollouts.first { $0.url.lastPathComponent == "rollout.jsonl" }?.fileID)
        try store.persistSourceStatus(
            indexHealth: inventory.indexHealth,
            discoveredFileIDs: inventory.rollouts.map(\.fileID),
            issues: [.init(kind: .read, fileID: oldFileID, detail: "read-failed")],
            processedFileCount: 0
        )

        let retry = await importer.refresh(scope: .foreground)

        XCTAssertTrue(retry.isSuccessful)
        XCTAssertEqual(retry.processedFileCount, 1,
                       "The old failed file must be read again rather than skipped")
        XCTAssertEqual(retry.successfullyProcessedFileIDs, [oldFileID])
        try store.persistSourceStatus(
            indexHealth: retry.indexHealth,
            discoveredFileIDs: retry.discoveredFileIDs,
            issues: retry.issues,
            processedFileCount: retry.processedFileCount,
            successfullyProcessedFileIDs: retry.successfullyProcessedFileIDs
        )
        XCTAssertFalse(try store.sourceFacts().hasDegradedFiles)
        XCTAssertEqual(try store.totalUsage(), 240)
    }

    func testAppendBetweenDiscoveryAndReadIsImportedOnNextRefresh() async throws {
        let fixture = try CodexFixture.make(events: [
            .sessionCLI,
            .turn(model: "gpt-synthetic"),
            .token(input: 100, cached: 40, output: 20, reasoning: 5, plan: "plus")
        ])
        let store = try UsageStore(databaseURL: fixture.databaseURL)
        let importer = CodexImporter(rootURL: fixture.codexRoot, store: store)

        let initial = await importer.refresh(scope: .history) { progress in
            guard progress.stage == .importing, progress.completedFileCount == 0 else { return }
            try? fixture.append(.token(input: 200, cached: 80, output: 40, reasoning: 10, plan: "plus", second: 7))
        }

        XCTAssertTrue(initial.isSuccessful, "A concurrent append must not invalidate the checkpoint")
        XCTAssertEqual(try store.totalUsage(), 120)
        let second = await importer.refresh(scope: .history)
        XCTAssertTrue(second.isSuccessful)
        XCTAssertEqual(try store.totalUsage(), 240)
        XCTAssertEqual(try store.usageEventCount(), 2)
    }

    func testForegroundRetriesHistoricalFailuresInBoundedRotatingBatches() async throws {
        let fixture = try CodexFixture.make(events: [
            .sessionCLI,
            .turn(model: "gpt-synthetic"),
            .token(input: 100, cached: 40, output: 20, reasoning: 5, plan: "plus")
        ])
        let initialText = try String(contentsOf: fixture.rolloutURL, encoding: .utf8)
        let directory = fixture.rolloutURL.deletingLastPathComponent()
        let oldDate = Date(timeIntervalSince1970: 1_000)
        try fixture.setRolloutModificationDate(oldDate)
        for index in 2...11 {
            let url = directory.appending(path: "old-\(index).jsonl")
            let threadID = String(format: "00000000-0000-0000-0000-%012d", index)
            try Data(initialText.replacingOccurrences(of: CodexFixture.threadID, with: threadID).utf8)
                .write(to: url)
            try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: url.path)
        }
        let newest = directory.appending(path: "newest.jsonl")
        try Data(initialText.replacingOccurrences(
            of: CodexFixture.threadID, with: "00000000-0000-0000-0000-000000000099"
        ).utf8).write(to: newest)

        let store = try UsageStore(databaseURL: fixture.databaseURL)
        let importer = CodexImporter(rootURL: fixture.codexRoot, store: store)
        let initial = await importer.refresh(scope: .history)
        XCTAssertTrue(initial.isSuccessful)
        let inventory = try CodexSourceDiscovery().discover(rootURL: fixture.codexRoot)
        let oldIDs = Set(inventory.rollouts.filter { $0.url.lastPathComponent != "newest.jsonl" }.map(\.fileID))
        XCTAssertEqual(oldIDs.count, 11)
        try store.persistSourceStatus(
            indexHealth: inventory.indexHealth,
            discoveredFileIDs: inventory.rollouts.map(\.fileID),
            issues: oldIDs.map { .init(kind: .read, fileID: $0, detail: "read-failed") },
            processedFileCount: 0
        )

        var retried: Set<String> = []
        for _ in 0..<2 {
            let result = await importer.refresh(scope: .foreground)
            let oldSuccesses = Set(result.successfullyProcessedFileIDs).intersection(oldIDs)
            XCTAssertLessThanOrEqual(oldSuccesses.count, 8)
            retried.formUnion(oldSuccesses)
            try store.persistSourceStatus(
                indexHealth: result.indexHealth,
                discoveredFileIDs: result.discoveredFileIDs,
                issues: result.issues,
                processedFileCount: result.processedFileCount,
                successfullyProcessedFileIDs: result.successfullyProcessedFileIDs
            )
        }
        XCTAssertEqual(retried, oldIDs)
        XCTAssertFalse(try store.sourceFacts().hasDegradedFiles)
        XCTAssertEqual(try store.totalUsage(), 1_440)
    }

    @MainActor
    func testPreferenceReadDuringBackfillDoesNotHideLaterCommits() async throws {
        let fixture = try CodexFixture.make(events: [
            .sessionCLI, .turn(model: "gpt-synthetic"),
            .token(input: 100, cached: 20, output: 10, reasoning: 1, plan: "plus")
        ])
        let (started, signal) = AsyncStream<Void>.makeStream()
        let (blocked, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let client = try LiveDashboardDataClient(
            codexRootURL: fixture.codexRoot, databaseURL: fixture.databaseURL,
            beforeImport: { scope in
                guard scope == .history else { return }
                signal.finish()
                for await _ in blocked { break }
            }
        )
        let store = DashboardStore(client: client, automaticRefreshEnabled: false)
        await store.start()
        for await _ in started { break }
        await store.subscriptionPreferenceDidChange()
        XCTAssertEqual(store.snapshot?.totalTokens, 110)
        try fixture.append(.token(input: 200, cached: 20, output: 15, reasoning: 1, plan: "plus", second: 8))
        release.finish()
        for _ in 0..<200 where store.snapshot?.totalTokens != 215 {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(store.snapshot?.totalTokens, 215)
    }

    func testInPlaceRewriteAndGrowthMatchFullReplayAcrossRestart() async throws {
        for grows in [false, true] {
            let fixture = try CodexFixture.make(events: [.sessionCLI, .turn(model: "gpt-synthetic"),
                .token(input: 100, cached: 40, output: 20, reasoning: 5, plan: "plus")])
            let store = try UsageStore(databaseURL: fixture.databaseURL)
            _ = await CodexImporter(rootURL: fixture.codexRoot, store: store).refresh(scope: .history)
            let original = try XCTUnwrap(CodexSourceDiscovery().discover(rootURL: fixture.codexRoot).rollouts.first)
            try fixture.replace(events: [.sessionCLI, .turn(model: "gpt-synthetic"),
                .token(input: 350, cached: 40, output: 20, reasoning: 5, plan: "plus")])
            if grows {
                try fixture.append(.token(input: 150, cached: 50, output: 40, reasoning: 10, plan: "plus", second: 8))
            }
            try fixture.setRolloutModificationDate(Date().addingTimeInterval(3))
            let changed = try XCTUnwrap(CodexSourceDiscovery().discover(rootURL: fixture.codexRoot).rollouts.first)
            XCTAssertEqual(original.inode, changed.inode)
            XCTAssertEqual(original.fileSize == changed.fileSize, !grows)
            let importer = CodexImporter(rootURL: fixture.codexRoot, store: store)
            let result = await importer.refresh(scope: .foreground)
            XCTAssertTrue(result.isSuccessful)
            let expected: Int64 = grows ? 560 : 370
            XCTAssertEqual(try store.totalUsage(), expected)
            XCTAssertEqual(try store.hourlyUsage().reduce(0) { $0 + $1.totalTokens }, expected)
            let retry = await importer.refresh(scope: .history)
            XCTAssertEqual(retry.skippedFileCount, 1)
            _ = await importer.rebuildFromLocalData()
            XCTAssertEqual(try store.totalUsage(), expected)
        }
    }

    func testIncompleteAutomaticReplacementRetainsPreviousCheckpointsAndRecovers() async throws {
        let fixture = try CodexFixture.make(events: [.sessionCLI, .turn(model: "gpt-synthetic"),
            .token(input: 100, cached: 40, output: 20, reasoning: 5, plan: "plus")])
        let store = try UsageStore(databaseURL: fixture.databaseURL)
        let importer = CodexImporter(rootURL: fixture.codexRoot, store: store)
        _ = await importer.refresh(scope: .history)
        let id = try XCTUnwrap(store.sessions().first?.sourceFileID)
        let initial = try XCTUnwrap(store.fileCheckpoint(fileID: id))
        for content in ["", "{", "{\n", "{}\n", CodexFixture.Event.sessionCLI.line + "\n{"] {
            try Data(content.utf8).write(to: fixture.rolloutURL)
            let result = await importer.refresh(scope: .foreground)
            XCTAssertFalse(result.isSuccessful)
            XCTAssertEqual(try store.totalUsage(), 120)
            XCTAssertEqual(try store.hourlyUsage().first?.totalTokens, 120)
            XCTAssertEqual(try store.fileCheckpoint(fileID: id)?.committedOffset, initial.committedOffset)
        }
        try fixture.replace(events: [.sessionCLI, .token(input: 50, cached: 0, output: 0, reasoning: 0, plan: nil)])
        let result = await importer.refresh(scope: .foreground)
        XCTAssertTrue(result.isSuccessful)
        XCTAssertEqual(try store.totalUsage(), 50)
    }

    func testOrdinaryCommittedUsageStaysReadableDuringUnfinishedScan() async throws {
        let fixture = try CodexFixture.make(events: [.sessionCLI, .turn(model: "gpt-synthetic"),
            .token(input: 100, cached: 40, output: 20, reasoning: 5, plan: "plus")])
        let store = try UsageStore(databaseURL: fixture.databaseURL)
        let importer = CodexImporter(rootURL: fixture.codexRoot, store: store)
        let result = await Task {
            await importer.refresh(scope: .history, progress: { progress in
                if progress.stage == .importing && progress.completedFileCount == 1 {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            })
        }.value
        XCTAssertFalse(result.isSuccessful)
        let client = try LiveDashboardDataClient(codexRootURL: fixture.codexRoot, databaseURL: fixture.databaseURL)
        guard case .loaded(let snapshot, _) = try await client.loadCached() else { return XCTFail() }
        XCTAssertEqual(snapshot.totalTokens, 120)
    }

    func testUsageIdentityStillMatchesPersistedV2Events() {
        let counters = TokenCounters(input: 100, cachedInput: 40, output: 20, reasoning: 5)
        XCTAssertEqual(
            UsageEventIdentity.fingerprint(threadID: "synthetic", segment: 2, counters: counters),
            "6b23fe75b4d96a6eb7248ceba87dcf35133cd13453c44b39ed4e0496e3b1811d"
        )
    }

    func testUnchangedForkFilesAreRecheckedAfterDatabaseOnlyChange() async throws {
        let fixture = try makeNestedFork()
        let store = try UsageStore(databaseURL: fixture.databaseURL)
        let importer = CodexImporter(rootURL: fixture.codexRoot, store: store)
        let cancelled = await Task {
            await importer.refresh(scope: .history, progress: { progress in
                if progress.stage == .importing && progress.completedFileCount == 3 {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            })
        }.value
        XCTAssertFalse(cancelled.isSuccessful)
        try store.database.execute(sql: "CREATE TEMP TABLE before_repair AS SELECT * FROM usage_events")
        for _ in 0..<2 {
            let result = await importer.refresh(scope: .history)
            XCTAssertTrue(result.isSuccessful)
            XCTAssertEqual(try store.totalUsage(), 240)
        }
        try store.database.execute(sql: "INSERT OR IGNORE INTO usage_events SELECT * FROM before_repair")
        XCTAssertEqual(try store.totalUsage(), 720)
        let repaired = await importer.refresh(scope: .history)
        XCTAssertTrue(repaired.isSuccessful)
        XCTAssertEqual(repaired.skippedFileCount, 3)
        XCTAssertEqual(try store.totalUsage(), 240)
        XCTAssertEqual(try store.hourlyUsage().reduce(0) { $0 + $1.totalTokens }, 240)
    }

    func testPendingForkCannotBeClearedByAnIncompleteInventory() async throws {
        let fixture = try makeNestedFork()
        let store = try UsageStore(databaseURL: fixture.databaseURL)
        let importer = CodexImporter(rootURL: fixture.codexRoot, store: store)
        _ = await Task {
            await importer.refresh(scope: .history, progress: { progress in
                if progress.stage == .importing && progress.completedFileCount == 3 {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            })
        }.value
        let hidden = fixture.rolloutURL.appendingPathExtension("incomplete")
        try FileManager.default.moveItem(at: fixture.rolloutURL, to: hidden)
        let client = try LiveDashboardDataClient(codexRootURL: fixture.codexRoot, databaseURL: fixture.databaseURL)
        do {
            _ = try await client.loadInitial()
            XCTFail("The missing original must not turn copied usage into complete data")
        } catch LiveDashboardDataError.pendingForkReconciliation {}
        XCTAssertTrue(try store.hasPendingForkReconciliation())
        // Even a replacement of a different file must not clear this pending original.
        let remaining = try XCTUnwrap(CodexSourceDiscovery().discover(rootURL: fixture.codexRoot).rollouts.first)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: remaining.url.path
        )
        do {
            _ = try await client.loadInitial()
            XCTFail("Automatic replay cannot discard the missing original")
        } catch LiveDashboardDataError.pendingForkReconciliation {}
        XCTAssertTrue(try store.hasPendingForkReconciliation())
        try FileManager.default.moveItem(at: hidden, to: fixture.rolloutURL)
        try fixture.archiveRollout()
        guard case .loaded(let snapshot, _) = try await client.loadInitial().aggregate else { return XCTFail() }
        XCTAssertEqual(snapshot.totalTokens, 240)
        XCTAssertFalse(try store.hasPendingForkReconciliation())
    }

    func testFailedForkDeletionRetainsMarkerAndBlocksCachedTotalsUntilRecovery() async throws {
        let fixture = try makeNestedFork()
        let store = try UsageStore(databaseURL: fixture.databaseURL)
        try store.database.execute(sql: """
            CREATE TRIGGER prevent_removal BEFORE DELETE ON usage_events
            BEGIN SELECT RAISE(ABORT, 'synthetic rollback'); END
            """)
        let importer = CodexImporter(rootURL: fixture.codexRoot, store: store)
        let result = await importer.refresh(scope: .history)
        XCTAssertFalse(result.isSuccessful)
        XCTAssertEqual(try store.totalUsage(), 720)
        let client = try LiveDashboardDataClient(codexRootURL: fixture.codexRoot, databaseURL: fixture.databaseURL)
        for channel in [UsageChannel.all, .codex] {
            do {
                _ = try await client.loadCached(channel: channel)
                XCTFail("An unfinished reconciliation must not be visible")
            } catch LiveDashboardDataError.pendingForkReconciliation {}
        }
        guard case .loaded(let other, _) = try await client.loadCached(channel: .antigravity) else {
            return XCTFail("Antigravity must remain available")
        }
        XCTAssertEqual(other.totalTokens, 0)
        try store.database.execute(sql: "DROP TRIGGER prevent_removal")
        guard case .loaded(let snapshot, _) = try await client.loadInitial().aggregate else { return XCTFail() }
        XCTAssertEqual(snapshot.totalTokens, 240)
        XCTAssertEqual(try store.hourlyUsage().reduce(0) { $0 + $1.totalTokens }, 240)
        XCTAssertFalse(try store.hasPendingForkReconciliation())
    }

    func testColdReadAfterCancelledForkReconcilesBeforePrewarming() async throws {
        for cutoff in 1...3 {
            let fixture = try makeNestedFork()
            let store = try UsageStore(databaseURL: fixture.databaseURL)
            let importer = CodexImporter(rootURL: fixture.codexRoot, store: store)
            let task = Task {
                await importer.refresh(scope: .history, progress: { progress in
                    if progress.stage == .importing && progress.completedFileCount == cutoff {
                        withUnsafeCurrentTask { $0?.cancel() }
                    }
                })
            }
            let cancelled = await task.value
            XCTAssertFalse(cancelled.isSuccessful)
            let client = try LiveDashboardDataClient(codexRootURL: fixture.codexRoot, databaseURL: fixture.databaseURL)
            let first = try await client.loadInitial()
            guard case .loaded(let snapshot, _) = first.aggregate else { return XCTFail() }
            XCTAssertEqual(snapshot.totalTokens, 240)
            let prewarmed = await first.channels[.codex]?.value
            XCTAssertEqual(prewarmed?.totalTokens, 240)
            XCTAssertEqual(try store.hourlyUsage().reduce(0) { $0 + $1.totalTokens }, 240)
            guard case .loaded(let final, _) = try await client.backfillHistory() else { return XCTFail() }
            XCTAssertEqual(final.totalTokens, 240)
        }
    }

    func testTruncationRebuildsDerivedUsageFromReplacement() async throws {
        let fixture = try CodexFixture.make(events: [
            .sessionCLI,
            .turn(model: "gpt-synthetic"),
            .token(input: 1_000, cached: 500, output: 100, reasoning: 20, plan: "plus")
        ])
        let store = try UsageStore(databaseURL: fixture.databaseURL)
        let importer = CodexImporter(rootURL: fixture.codexRoot, store: store)
        _ = await importer.refresh(scope: .history)
        let fileID = try XCTUnwrap(try store.sessions().first?.sourceFileID)

        try fixture.replace(events: [
            .sessionCLI,
            .turn(model: "gpt-synthetic"),
            .token(input: 10, cached: 4, output: 2, reasoning: 1, plan: nil, second: 8)
        ])
        // A cancelled wait for the dashboard reader must leave history intact.
        let interrupted = await importer.refresh(scope: .history, beforeReset: { throw CancellationError() })
        XCTAssertFalse(interrupted.isSuccessful)
        XCTAssertEqual(try store.totalUsage(), 1_100)
        _ = await importer.refresh(scope: .history)

        let reset = try XCTUnwrap(try store.fileCheckpoint(fileID: fileID))
        XCTAssertEqual(reset.generation, 0)
        XCTAssertEqual(reset.committedOffset, try fixture.rolloutSize())
        XCTAssertEqual(reset.counters?.input, 10)
        XCTAssertEqual(try store.totalUsage(), 12)

        _ = await importer.refresh(scope: .history)
        XCTAssertEqual(try store.totalUsage(), 12)
        XCTAssertEqual(try store.fileCheckpoint(fileID: fileID)?.generation, 0)
    }

    func testCodexTruncationAndManualRebuildPreserveOtherProviderData() async throws {
        let fixture = try CodexFixture.make(events: [
            .sessionCLI, .turn(model: "gpt-synthetic"),
            .token(input: 1_000, cached: 500, output: 100, reasoning: 20, plan: "plus")
        ])
        let store = try UsageStore(databaseURL: fixture.databaseURL)
        let importer = CodexImporter(rootURL: fixture.codexRoot, store: store)
        _ = await importer.refresh(scope: .history)
        try store.commit(ImportBatch(
            provider: .antigravity,
            file: FileCheckpoint(
                fileID: "agy-file", deviceID: 1, inode: 2, path: "/synthetic/agy.jsonl",
                fileSize: 1, committedOffset: 1, generation: 0, threadID: "agy:thread",
                lastRecordAtMilliseconds: 1_000, lastSuccessAtMilliseconds: 1_000,
                formatStatus: "supported", lastError: nil
            ),
            usageEvents: [StoredUsageEvent(
                fingerprint: "agy-usage", observedAtMilliseconds: 1_000, threadID: "agy:thread",
                sourceKind: .antigravityOrca, model: "synthetic-model",
                plan: PlanResolution(kind: .antigravityLocalBudget, rawValue: nil, isInferred: false),
                usage: TokenUsageDelta(uncachedInput: 200, cachedInput: 0, visibleOutput: 0, reasoning: 0),
                sourceFileID: "agy-file", sourceOffset: 1
            )],
            quotaEvents: [], stateEvents: [], sessions: [], threadCheckpoints: []
        ))
        try fixture.replace(events: [
            .sessionCLI, .turn(model: "gpt-synthetic"),
            .token(input: 10, cached: 4, output: 2, reasoning: 1, plan: nil, second: 8)
        ])

        let refreshed = await importer.refresh(scope: .history)
        XCTAssertTrue(refreshed.isSuccessful, "\(refreshed.issues)")
        XCTAssertEqual(try store.totalUsage(), 212)
        XCTAssertNotNil(try store.fileCheckpoint(fileID: "agy-file"))

        let rebuilt = await importer.rebuildFromLocalData()
        XCTAssertTrue(rebuilt.isSuccessful, "\(rebuilt.issues)")
        XCTAssertEqual(try store.totalUsage(), 212)
        XCTAssertEqual(Set(try store.usageEvents().map(\.provider)), [.codex, .antigravity])
        XCTAssertNotNil(try store.fileCheckpoint(fileID: "agy-file"))
    }

    func testExplicitPlanSurvivesImporterRestartWhenLaterSnapshotOmitsPlan() async throws {
        let fixture = try CodexFixture.make(events: [
            .sessionCLI,
            .turn(model: "gpt-synthetic"),
            .token(input: 100, cached: 40, output: 20, reasoning: 5, plan: "plus")
        ])
        let store = try UsageStore(databaseURL: fixture.databaseURL)
        _ = await CodexImporter(rootURL: fixture.codexRoot, store: store).refresh(scope: .history)

        try fixture.append(.token(
            input: 200,
            cached: 80,
            output: 40,
            reasoning: 10,
            plan: nil,
            second: 7
        ))
        _ = await CodexImporter(rootURL: fixture.codexRoot, store: store).refresh(scope: .history)

        XCTAssertEqual(try store.hourlyUsage().map(\.plan), [.plus])
        XCTAssertEqual(try store.threadCheckpoint(threadID: CodexFixture.threadID)?.currentPlan?.kind, .plus)
    }

    func testForegroundSelectsNewestOldCandidateAndHistoryDeduplicatesOtherSource() async throws {
        let fixture = try CodexFixture.make(events: [
            .sessionCLI,
            .turn(model: "gpt-synthetic"),
            .token(input: 100, cached: 40, output: 20, reasoning: 5, plan: "plus")
        ])
        try fixture.setRolloutModificationDate(Date(timeIntervalSince1970: 1_000))
        _ = try fixture.duplicateRollout(
            named: "newer-old.jsonl",
            modificationDate: Date(timeIntervalSince1970: 2_000)
        )
        let store = try UsageStore(databaseURL: fixture.databaseURL)
        let importer = CodexImporter(rootURL: fixture.codexRoot, store: store)

        let foreground = await importer.refresh(scope: .foreground)
        let history = await importer.refresh(scope: .history)

        XCTAssertEqual(foreground.processedFileCount, 1)
        XCTAssertEqual(foreground.skippedFileCount, 1)
        XCTAssertEqual(history.processedFileCount, 1)
        XCTAssertEqual(history.skippedFileCount, 1)
        XCTAssertEqual(try store.totalUsage(), 120)
        XCTAssertEqual(try store.usageEventCount(), 1)
    }

    func testCopiedParentHistoryWithRewrittenTimestampsIsDeduplicated() async throws {
        let fixture = try CodexFixture.make(events: [
            .sessionCLI,
            .turn(model: "gpt-synthetic"),
            .token(input: 100, cached: 40, output: 20, reasoning: 5, plan: "plus"),
            .token(input: 200, cached: 80, output: 40, reasoning: 10, plan: "plus", second: 7)
        ])
        try fixture.setRolloutModificationDate(Date(timeIntervalSince1970: 1_000))
        let child = try fixture.duplicateRollout(
            named: "child-with-copied-history.jsonl",
            modificationDate: Date(timeIntervalSince1970: 2_000)
        )
        let childThreadID = "00000000-0000-0000-0000-000000000002"
        let copiedHistory = """
        {"timestamp":"2026-07-15T02:00:00.000Z","type":"session_meta","payload":{"id":"\(childThreadID)","source":{"subagent":{"thread_spawn":{"parent_thread_id":"\(CodexFixture.threadID)"}}},"cli_version":"1.0.0","cwd":"/synthetic/AgentVistaFixture"}}
        {"timestamp":"2026-07-15T02:00:00.001Z","type":"session_meta","payload":{"id":"\(CodexFixture.threadID)","source":"vscode","cli_version":"1.0.0","cwd":"/synthetic/AgentVistaFixture"}}
        {"type":"turn_context","payload":{"turn_id":"copied-turn","model":"gpt-synthetic"}}
        {"timestamp":"2026-07-15T02:00:00.002Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":100,"cached_input_tokens":40,"output_tokens":20,"reasoning_output_tokens":5}}}}
        {"timestamp":"2026-07-15T02:00:00.003Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":200,"cached_input_tokens":80,"output_tokens":40,"reasoning_output_tokens":10}}}}
        {"timestamp":"2026-07-15T02:00:01.000Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":50,"cached_input_tokens":20,"output_tokens":10,"reasoning_output_tokens":2}}}}
        {"timestamp":"2026-07-15T02:00:02.000Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":100,"cached_input_tokens":40,"output_tokens":20,"reasoning_output_tokens":5}}}}
        """ + "\n"
        try Data(copiedHistory.utf8).write(to: child)

        let store = try UsageStore(databaseURL: fixture.databaseURL)
        let result = await CodexImporter(rootURL: fixture.codexRoot, store: store).refresh(scope: .history)

        XCTAssertTrue(result.isSuccessful, "copied history import issues: \(result.issues)")
        XCTAssertEqual(try store.totalUsage(), 360)
        XCTAssertEqual(try store.usageEventCount(), 4)
    }

    func testCounterRollbackKeepsLegitimateRepeatedCounterSnapshot() async throws {
        let fixture = try CodexFixture.make(events: [
            .sessionCLI,
            .turn(model: "gpt-synthetic"),
            .token(input: 100, cached: 40, output: 20, reasoning: 5, plan: "plus"),
            .token(input: 200, cached: 80, output: 40, reasoning: 10, plan: "plus", second: 7),
            .token(input: 100, cached: 40, output: 20, reasoning: 5, plan: "plus", second: 8)
        ])
        let store = try UsageStore(databaseURL: fixture.databaseURL)

        _ = await CodexImporter(rootURL: fixture.codexRoot, store: store).refresh(scope: .history)

        XCTAssertEqual(try store.totalUsage(), 360)
        XCTAssertEqual(try store.usageEventCount(), 3)
    }

    func testExactFileThreadMappingSurvivesOtherRolloutWinningSessionThenRestart() async throws {
        let fixture = try CodexFixture.make(events: [
            .sessionCLI,
            .turn(model: "gpt-synthetic"),
            .started,
            .token(input: 100, cached: 40, output: 20, reasoning: 5, plan: "plus")
        ])
        try fixture.setRolloutModificationDate(Date(timeIntervalSince1970: 3_000))
        let second = try fixture.duplicateRollout(
            named: "second.jsonl",
            modificationDate: Date(timeIntervalSince1970: 2_000)
        )
        let store = try UsageStore(databaseURL: fixture.databaseURL)
        _ = await CodexImporter(rootURL: fixture.codexRoot, store: store).refresh(scope: .history)
        let secondFileID = try XCTUnwrap(
            CodexSourceDiscovery().discover(rootURL: fixture.codexRoot).rollouts
                .first { $0.url.lastPathComponent == second.lastPathComponent }?.fileID
        )
        XCTAssertEqual(try store.sessions().first?.sourceFileID, secondFileID)

        try fixture.append(.token(
            input: 200,
            cached: 80,
            output: 40,
            reasoning: 10,
            plan: nil,
            second: 7
        ))
        try fixture.append(.completed)
        let result = await CodexImporter(rootURL: fixture.codexRoot, store: store).refresh(scope: .history)
        let firstRollout = try XCTUnwrap(
            CodexSourceDiscovery().discover(rootURL: fixture.codexRoot).rollouts
                .first { $0.url.lastPathComponent == fixture.rolloutURL.lastPathComponent }
        )

        XCTAssertTrue(result.isSuccessful)
        XCTAssertEqual(try store.fileCheckpoint(fileID: firstRollout.fileID)?.threadID, CodexFixture.threadID)
        XCTAssertEqual(try store.totalUsage(), 240)
        XCTAssertEqual(try store.usageEventCount(), 2)
        XCTAssertEqual(try store.sessions().first?.activity, .completed)
    }

    func testTokenCheckpointsRemainIsolatedAcrossFilesForSameThread() async throws {
        let fixture = try CodexFixture.make(events: [
            .sessionCLI,
            .turn(model: "gpt-synthetic"),
            .token(input: 100, cached: 40, output: 20, reasoning: 5, plan: "plus")
        ])
        let second = try fixture.duplicateRollout(
            named: "second.jsonl",
            modificationDate: Date(timeIntervalSince1970: 2_000)
        )
        let store = try UsageStore(databaseURL: fixture.databaseURL)
        let importer = CodexImporter(rootURL: fixture.codexRoot, store: store)
        _ = await importer.refresh(scope: .history)

        try fixture.append(.token(
            input: 200,
            cached: 80,
            output: 40,
            reasoning: 10,
            plan: nil,
            second: 7
        ))
        _ = await importer.refresh(scope: .history)

        try fixture.append(.token(
            input: 150,
            cached: 60,
            output: 30,
            reasoning: 8,
            plan: nil,
            second: 8
        ), to: second)
        _ = await importer.refresh(scope: .history)

        XCTAssertEqual(try store.totalUsage(), 300)
        let checkpoints = try CodexSourceDiscovery().discover(rootURL: fixture.codexRoot).rollouts
            .compactMap { try store.fileCheckpoint(fileID: $0.fileID) }
        XCTAssertEqual(Set(checkpoints.compactMap { $0.counters?.input }), [150, 200])
    }

    func testEmbeddedSessionMetadataOverridesStaleIndexThreadWithoutDroppingUsage() async throws {
        let fixture = try CodexFixture.make(events: [
            .sessionCLI,
            .turn(model: "gpt-synthetic"),
            .token(input: 100, cached: 40, output: 20, reasoning: 5, plan: "plus")
        ])
        try fixture.installIndex(
            archived: false,
            childEdgeStatus: "closed",
            updatedAtMilliseconds: 9_000,
            threadID: "stale-index-thread"
        )
        let store = try UsageStore(databaseURL: fixture.databaseURL)
        let importer = CodexImporter(rootURL: fixture.codexRoot, store: store)

        let first = await importer.refresh(scope: .history)
        let second = await importer.refresh(scope: .history)

        XCTAssertTrue(first.isSuccessful)
        XCTAssertEqual(second.skippedFileCount, 1)
        XCTAssertEqual(try store.totalUsage(), 120)
        XCTAssertEqual(try store.sessions().map(\.threadID), [CodexFixture.threadID])
        let fileID = try XCTUnwrap(store.sessions().first?.sourceFileID)
        XCTAssertEqual(try store.fileCheckpoint(fileID: fileID)?.threadID, CodexFixture.threadID)
    }

    func testArchiveFactAggregatesAcrossSameThreadFilesInEitherOrderAndRestart() async throws {
        for archivedIsNewer in [false, true] {
            let fixture = try CodexFixture.make(events: [.sessionCLI, .turn(model: "gpt-synthetic")])
            try fixture.setRolloutModificationDate(Date(timeIntervalSince1970: archivedIsNewer ? 1_000 : 3_000))
            _ = try fixture.duplicateRolloutToArchive(
                named: "archived.jsonl",
                modificationDate: Date(timeIntervalSince1970: archivedIsNewer ? 3_000 : 1_000)
            )
            let store = try UsageStore(databaseURL: fixture.databaseURL)

            _ = await CodexImporter(rootURL: fixture.codexRoot, store: store).refresh(scope: .history)
            XCTAssertEqual(try store.sessions().first?.archive, .archived)
            let observedAt = try XCTUnwrap(store.sessions().first?.state.archiveObservedAtMilliseconds)
            XCTAssertEqual(observedAt, 3_000_000)

            _ = await CodexImporter(rootURL: fixture.codexRoot, store: store).refresh(scope: .history)
            XCTAssertEqual(try store.sessions().first?.archive, .archived)
            XCTAssertEqual(try store.sessions().first?.state.archiveObservedAtMilliseconds, observedAt)
        }
    }

    func testIndexArchiveAndChildFactsUpdateWithoutNewJSONLLines() async throws {
        let fixture = try CodexFixture.make(events: [.sessionCLI, .turn(model: "gpt-synthetic")])
        let store = try UsageStore(databaseURL: fixture.databaseURL)
        let importer = CodexImporter(rootURL: fixture.codexRoot, store: store)
        _ = await importer.refresh(scope: .history)
        let checkpointBefore = try XCTUnwrap(
            try store.fileCheckpoint(fileID: XCTUnwrap(store.sessions().first?.sourceFileID))
        )
        let rolloutModifiedAt = try XCTUnwrap(
            CodexSourceDiscovery().discover(rootURL: fixture.codexRoot).rollouts.first
        ).modificationTimeMilliseconds

        try fixture.installIndex(archived: true, childEdgeStatus: "open", updatedAtMilliseconds: 9_000)
        _ = await importer.refresh(scope: .history)

        let session = try XCTUnwrap(store.sessions().first)
        XCTAssertEqual(session.archive, .archived)
        XCTAssertEqual(session.childEdgeStatus, "open")
        XCTAssertEqual(session.state.archiveObservedAtMilliseconds, max(9_000, rolloutModifiedAt))
        XCTAssertEqual(
            try store.fileCheckpoint(fileID: checkpointBefore.fileID)?.committedOffset,
            checkpointBefore.committedOffset
        )
    }

    func testNewerExplicitActiveIndexRestoresThreadAfterArchivedFileDisappears() async throws {
        let fixture = try CodexFixture.make(events: [.sessionCLI, .turn(model: "gpt-synthetic")])
        try fixture.setRolloutModificationDate(Date(timeIntervalSince1970: 3_000))
        let archived = try fixture.duplicateRolloutToArchive(
            named: "archived.jsonl",
            modificationDate: Date(timeIntervalSince1970: 2_000)
        )
        let store = try UsageStore(databaseURL: fixture.databaseURL)
        let importer = CodexImporter(rootURL: fixture.codexRoot, store: store)
        _ = await importer.refresh(scope: .history)
        XCTAssertEqual(try store.sessions().first?.archive, .archived)
        XCTAssertEqual(try store.sessions().first?.state.archiveObservedAtMilliseconds, 3_000_000)

        try FileManager.default.removeItem(at: archived)
        try fixture.installIndex(
            archived: false,
            childEdgeStatus: "closed",
            updatedAtMilliseconds: 4_000_000
        )
        _ = await importer.refresh(scope: .history)

        XCTAssertEqual(try store.sessions().first?.archive, .active)
        XCTAssertEqual(try store.sessions().first?.state.archiveObservedAtMilliseconds, 4_000_000)
    }

    func testFilesystemArchiveOverridesNewerActiveWhenIndexBecomesUnavailable() async throws {
        for degraded in [false, true] {
            let fixture = try CodexFixture.make(events: [.sessionCLI, .turn(model: "gpt-synthetic")])
            try fixture.setRolloutModificationDate(Date(timeIntervalSince1970: 3_000))
            try fixture.installIndex(
                archived: false,
                childEdgeStatus: "open",
                updatedAtMilliseconds: 4_000_000
            )
            let store = try UsageStore(databaseURL: fixture.databaseURL)
            _ = await CodexImporter(rootURL: fixture.codexRoot, store: store).refresh(scope: .history)
            XCTAssertEqual(try store.sessions().first?.archive, .active)
            XCTAssertEqual(try store.sessions().first?.childEdgeStatus, "open")
            XCTAssertEqual(try store.sessions().first?.state.archiveObservedAtMilliseconds, 4_000_000)

            try fixture.makeIndexUnavailable(degraded: degraded)
            try fixture.archiveRollout()
            let inventory = try CodexSourceDiscovery().discover(rootURL: fixture.codexRoot)
            if degraded {
                guard case .degraded = inventory.indexHealth else {
                    return XCTFail("expected degraded index")
                }
            } else {
                XCTAssertEqual(inventory.indexHealth, .missing)
            }
            _ = await CodexImporter(rootURL: fixture.codexRoot, store: store).refresh(scope: .history)

            XCTAssertEqual(try store.sessions().first?.archive, .archived)
            XCTAssertEqual(try store.sessions().first?.childEdgeStatus, "open")
            XCTAssertEqual(try store.sessions().first?.state.archiveObservedAtMilliseconds, 4_000_000)
        }
    }
}

private actor ImportProgressRecorder {
    private(set) var updates: [ImportProgress] = []

    func record(_ progress: ImportProgress) {
        updates.append(progress)
    }
}

private struct FixedRepositoryIdentityResolver: RepositoryIdentityResolving {
    let repositoryID: String?

    func repositoryID(forWorkingDirectory workingDirectory: String) -> String? {
        repositoryID
    }
}

private struct MappingRepositoryIdentityResolver: RepositoryIdentityResolving {
    let repositoryIDs: [String: String]

    func repositoryID(forWorkingDirectory workingDirectory: String) -> String? {
        repositoryIDs[workingDirectory]
    }
}

private final class CodexFixture: @unchecked Sendable {
    static let threadID = "00000000-0000-0000-0000-000000000001"

    let codexRoot: URL
    let databaseURL: URL
    private(set) var rolloutURL: URL

    private init(codexRoot: URL, databaseURL: URL, rolloutURL: URL) {
        self.codexRoot = codexRoot
        self.databaseURL = databaseURL
        self.rolloutURL = rolloutURL
    }

    static func make(events: [Event]) throws -> CodexFixture {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "AgentVista-CodexImporterTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        let rollout = root.appending(path: "sessions/2026/07/14/rollout.jsonl")
        try FileManager.default.createDirectory(
            at: rollout.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let fixture = CodexFixture(
            codexRoot: root,
            databaseURL: root.appending(path: "usage.sqlite3"),
            rolloutURL: rollout
        )
        try fixture.replace(events: events)
        return fixture
    }

    func append(_ event: Event) throws {
        try appendRaw(event.line + "\n")
    }

    func append(_ event: Event, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((event.line + "\n").utf8))
    }

    func appendRaw(_ value: String) throws {
        let handle = try FileHandle(forWritingTo: rolloutURL)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(value.utf8))
    }

    func replace(events: [Event]) throws {
        let data = Data((events.map(\.line).joined(separator: "\n") + "\n").utf8)
        try data.write(to: rolloutURL)
    }

    func archiveRollout() throws {
        let archived = codexRoot.appending(path: "archived_sessions/rollout.jsonl")
        try FileManager.default.createDirectory(
            at: archived.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.moveItem(at: rolloutURL, to: archived)
        rolloutURL = archived
    }

    func setRolloutModificationDate(_ date: Date) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: rolloutURL.path)
    }

    func duplicateRollout(named name: String, modificationDate: Date) throws -> URL {
        let duplicate = rolloutURL.deletingLastPathComponent().appending(path: name)
        try FileManager.default.copyItem(at: rolloutURL, to: duplicate)
        try FileManager.default.setAttributes([.modificationDate: modificationDate], ofItemAtPath: duplicate.path)
        return duplicate
    }

    func duplicateRolloutToArchive(named name: String, modificationDate: Date) throws -> URL {
        let duplicate = codexRoot.appending(path: "archived_sessions/\(name)")
        try FileManager.default.createDirectory(
            at: duplicate.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.copyItem(at: rolloutURL, to: duplicate)
        try FileManager.default.setAttributes([.modificationDate: modificationDate], ofItemAtPath: duplicate.path)
        return duplicate
    }

    func installIndex(
        archived: Bool,
        childEdgeStatus: String,
        updatedAtMilliseconds: Int64,
        threadID: String = CodexFixture.threadID
    ) throws {
        let database = try SQLiteDatabase(url: codexRoot.appending(path: "state_1.sqlite"))
        try database.execute(sql: """
            CREATE TABLE threads(
              id TEXT NOT NULL, rollout_path TEXT NOT NULL, source TEXT NOT NULL, model TEXT,
              created_at_ms INTEGER NOT NULL, updated_at_ms INTEGER NOT NULL, archived INTEGER NOT NULL
            )
            """)
        try database.execute(
            sql: "INSERT INTO threads VALUES (?, ?, ?, ?, ?, ?, ?)",
            bindings: [
                .text(threadID), .text(rolloutURL.path), .text("cli"), .text("gpt-index"),
                .integer(1_000), .integer(updatedAtMilliseconds), .integer(archived ? 1 : 0)
            ]
        )
        try database.execute(sql: "CREATE TABLE thread_spawn_edges(child_thread_id TEXT, status TEXT)")
        try database.execute(
            sql: "INSERT INTO thread_spawn_edges VALUES (?, ?)",
            bindings: [.text(threadID), .text(childEdgeStatus)]
        )
    }

    func makeIndexUnavailable(degraded: Bool) throws {
        let fileManager = FileManager.default
        for name in ["state_1.sqlite", "state_1.sqlite-wal", "state_1.sqlite-shm"] {
            let url = codexRoot.appending(path: name)
            if fileManager.fileExists(atPath: url.path) {
                try fileManager.removeItem(at: url)
            }
        }
        if degraded {
            let database = try SQLiteDatabase(url: codexRoot.appending(path: "state_2.sqlite"))
            try database.execute(sql: "CREATE TABLE unrelated(value TEXT)")
        }
    }

    func rolloutSize() throws -> Int64 {
        let attributes = try FileManager.default.attributesOfItem(atPath: rolloutURL.path)
        return try XCTUnwrap((attributes[.size] as? NSNumber)?.int64Value)
    }

    enum Event {
        case sessionDesktop
        case sessionCLI
        case sessionCLIWithRepository
        case turn(model: String)
        case turnInWorkspace(model: String, roots: [String])
        case started
        case completed
        case activity
        case unknown
        case token(
            input: Int64,
            cached: Int64,
            output: Int64,
            reasoning: Int64,
            plan: String?,
            second: Int = 4
        )

        var line: String {
            switch self {
            case .sessionDesktop:
                return """
                {"type":"session_meta","payload":{"id":"\(CodexFixture.threadID)","originator":"Codex Desktop","cli_version":"1.0.0","cwd":"/synthetic/AgentVistaFixture"}}
                """
            case .sessionCLI:
                return """
                {"type":"session_meta","payload":{"id":"\(CodexFixture.threadID)","source":"cli","cli_version":"1.0.0","cwd":"/synthetic/AgentVistaFixture"}}
                """
            case .sessionCLIWithRepository:
                return """
                {"type":"session_meta","payload":{"id":"\(CodexFixture.threadID)","source":"cli","cli_version":"1.0.0","cwd":"/synthetic/AgentVistaFixture","git":{"commit_hash":"abc123","repository_url":"git@github.com:ychp-ai/AgentVista.git"}}}
                """
            case let .turn(model):
                return """
                {"type":"turn_context","payload":{"turn_id":"turn-1","model":"\(model)"}}
                """
            case let .turnInWorkspace(model, roots):
                let rootsJSON = roots.map { "\"\($0)\"" }.joined(separator: ",")
                return """
                {"type":"turn_context","payload":{"turn_id":"turn-1","model":"\(model)","workspace_roots":[\(rootsJSON)]}}
                """
            case .started:
                return """
                {"timestamp":"2026-07-14T01:02:03.000Z","type":"event_msg","payload":{"type":"task_started","turn_id":"turn-1"}}
                """
            case .completed:
                return """
                {"timestamp":"2026-07-14T01:02:05.000Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"turn-1"}}
                """
            case .activity:
                return #"""
                {"timestamp":"2026-07-14T01:02:04.000Z","type":"response_item","payload":{"type":"function_call","name":"exec_command","call_id":"call-activity","arguments":"{\"cmd\":\"sed -n '1,200p' /Users/example/.agents/skills/ai-code-review/SKILL.md\"}"}}
                """#
            case .unknown:
                return """
                {"type":"future_event","payload":{"synthetic":true}}
                """
            case let .token(input, cached, output, reasoning, plan, second):
                let planField = plan.map { ",\"plan_type\":\"\($0)\"" } ?? ""
                return """
                {"timestamp":"2026-07-14T01:02:\(String(format: "%02d", second)).000Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":\(input),"cached_input_tokens":\(cached),"output_tokens":\(output),"reasoning_output_tokens":\(reasoning)}},"rate_limits":{"primary":{"used_percent":25,"window_minutes":300,"resets_at":2000000000},"secondary":{"used_percent":50,"window_minutes":10080,"resets_at":2000100000}\(planField)}}}
                """
            }
        }
    }
}

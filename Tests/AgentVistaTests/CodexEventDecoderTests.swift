import XCTest
@testable import AgentVista

final class CodexEventDecoderTests: XCTestCase {
    func testLegacyUnknownWorkspaceNameUsesProjectCopy() {
        let identity = WorkspaceIdentity(
            id: "unknown",
            name: "未识别工作区",
            rootCount: 0
        )

        XCTAssertEqual(identity.name, "未识别项目")
    }

    private let decoder = CodexEventDecoder()

    func testDecodesDesktopSessionAndTurnModel() throws {
        let session = #"{"timestamp":"2026-07-14T06:55:00.000Z","type":"session_meta","payload":{"id":"thread-1","source":"vscode","originator":"Codex Desktop","cli_version":"0.144.4","model_provider":"openai"}}"#
        let turn = #"{"timestamp":"2026-07-14T06:55:01.000Z","type":"turn_context","payload":{"turn_id":"turn-1","model":"gpt-5.6-sol"}}"#

        XCTAssertEqual(try decoder.decode(line: Data(session.utf8)), .session(.init(threadID: "thread-1", source: .desktop, formatVersion: "0.144.4")))
        XCTAssertEqual(
            try decoder.decode(line: Data(turn.utf8)),
            .turn(.init(turnID: "turn-1", model: "gpt-5.6-sol", workspace: nil))
        )
    }

    func testTurnCapturesStableWorkspaceIdentityWithoutKeepingFullRootPaths() throws {
        let turn = #"{"type":"turn_context","payload":{"turn_id":"turn-workspace","model":"gpt-5.6-sol","workspace_roots":["/Users/example/work/retail-sales/","/Users/example/work/guide-performance","/Users/example/work/retail-sales"]}}"#

        guard case let .turn(context) = try decoder.decode(line: Data(turn.utf8)) else {
            return XCTFail("Expected turn context")
        }
        let workspace = try XCTUnwrap(context.workspace)
        XCTAssertEqual(workspace.name, "guide-performance + retail-sales")
        XCTAssertEqual(workspace.rootCount, 2)
        XCTAssertFalse(workspace.isInferred)
        XCTAssertEqual(workspace.id.count, 64)
        XCTAssertFalse(workspace.id.contains("/Users/example"))
        XCTAssertEqual(
            workspace,
            WorkspaceIdentity.resolve(rootPaths: [
                "/Users/example/work/guide-performance",
                "/Users/example/work/retail-sales"
            ])
        )
    }

    func testRepositoryBackedWorkspaceIdentityMergesLinkedWorktreeAndUsesCatalogName() throws {
        let mainPath = "/Users/example/work/AgentVista"
        let worktreePath = "/Users/example/.codex/worktrees/abc/AgentVista"
        let main = try XCTUnwrap(WorkspaceIdentity.resolve(
            rootPaths: [mainPath],
            repositoryIDsByRootPath: [mainPath: "repository-id"],
            displayName: "AgentVista Workspace"
        ))
        let worktree = try XCTUnwrap(WorkspaceIdentity.resolve(
            rootPaths: [worktreePath],
            fallbackSingletonRepositoryID: "repository-id",
            displayName: "AgentVista Workspace"
        ))

        XCTAssertEqual(main, worktree)
        XCTAssertEqual(main.name, "AgentVista Workspace")
        XCTAssertFalse(main.id.contains("/Users/example"))
    }

    func testSessionCapturesHashedProjectIdentityWithoutKeepingFullPath() throws {
        let session = #"{"type":"session_meta","payload":{"id":"thread-project","source":"cli","cli_version":"1.0.0","cwd":"/Users/example/work/AgentVista"}}"#

        guard case let .session(metadata) = try decoder.decode(line: Data(session.utf8)) else {
            return XCTFail("Expected session metadata")
        }
        XCTAssertEqual(metadata.project?.name, "AgentVista")
        XCTAssertEqual(metadata.project?.id.count, 64)
        XCTAssertFalse(metadata.project?.id.contains("/Users/example") ?? true)
    }

    func testSessionUsesEmbeddedGitRepositoryWhenWorkingDirectoryNoLongerExists() throws {
        let session = #"{"type":"session_meta","payload":{"id":"thread-worktree","source":"cli","cli_version":"1.0.0","cwd":"/deleted/worktree/AgentVista","git":{"commit_hash":"abc123","repository_url":"git@github.com:ychp-ai/AgentVista.git"}}}"#

        guard case let .session(metadata) = try decoder.decode(line: Data(session.utf8)) else {
            return XCTFail("Expected session metadata")
        }

        XCTAssertEqual(metadata.project?.name, "AgentVista")
        XCTAssertEqual(
            metadata.project?.repositoryID,
            GitRepositoryIdentityResolver.repositoryID(
                repositoryURL: "git@github.com:ychp-ai/AgentVista.git"
            )
        )
    }

    func testSessionSourceObjectIsIgnoredWhileDesktopOriginatorRemainsAuthoritative() throws {
        let session = #"{"type":"session_meta","payload":{"id":"thread-object-desktop","source":{"subagent":true},"originator":"Codex Desktop","cli_version":"1.0.0"}}"#

        XCTAssertEqual(
            try decoder.decode(line: Data(session.utf8)),
            .session(.init(
                threadID: "thread-object-desktop",
                source: .desktop,
                formatVersion: "1.0.0"
            ))
        )
    }

    func testSessionStringCLISourceRemainsCLI() throws {
        let session = #"{"type":"session_meta","payload":{"id":"thread-cli","source":"cli","cli_version":"1.0.0"}}"#

        XCTAssertEqual(
            try decoder.decode(line: Data(session.utf8)),
            .session(.init(threadID: "thread-cli", source: .cli, formatVersion: "1.0.0"))
        )
    }

    func testSessionUnknownSourceObjectWithoutOriginatorMapsToUnknown() throws {
        let session = #"{"type":"session_meta","payload":{"id":"thread-object-unknown","source":{"subagent":true},"cli_version":"1.0.0"}}"#

        XCTAssertEqual(
            try decoder.decode(line: Data(session.utf8)),
            .session(.init(
                threadID: "thread-object-unknown",
                source: .unknown,
                formatVersion: "1.0.0"
            ))
        )
    }

    func testDecodesTokenCountersQuotasAndPlan() throws {
        let line = #"{"timestamp":"2026-07-14T06:55:23.433Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":32450,"cached_input_tokens":21248,"output_tokens":327,"reasoning_output_tokens":158,"total_tokens":32777}},"rate_limits":{"plan_type":"plus","primary":{"used_percent":15.0,"window_minutes":300,"resets_at":1784600433},"secondary":{"used_percent":16.0,"window_minutes":10080,"resets_at":1785200000}}}}"#

        guard case let .token(snapshot) = try decoder.decode(line: Data(line.utf8)) else {
            return XCTFail("Expected token event")
        }
        XCTAssertEqual(snapshot.counters, TokenCounters(input: 32_450, cachedInput: 21_248, output: 327, reasoning: 158))
        XCTAssertEqual(snapshot.planRaw, "plus")
        XCTAssertEqual(snapshot.quotas.map(\.windowMinutes), [300, 10_080])
    }

    func testDecodesDefaultCodexQuotaPool() throws {
        let line = #"{"timestamp":"2026-07-16T10:00:00.000Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":100,"cached_input_tokens":25,"output_tokens":10,"reasoning_output_tokens":5}},"rate_limits":{"limit_id":"codex","plan_type":"plus","primary":{"used_percent":23.0,"window_minutes":10080,"resets_at":1784800000}}}}"#

        guard case let .token(snapshot) = try decoder.decode(line: Data(line.utf8)) else {
            return XCTFail("Expected token event")
        }
        XCTAssertEqual(snapshot.quotas.count, 1)
        XCTAssertEqual(snapshot.quotas.first?.windowMinutes, 10_080)
        XCTAssertEqual(snapshot.quotas.first?.usedPercent, 23)
    }

    func testModelSpecificQuotaPoolDoesNotOverrideDefaultQuota() throws {
        let line = #"{"timestamp":"2026-07-16T10:00:00.000Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":100,"cached_input_tokens":25,"output_tokens":10,"reasoning_output_tokens":5}},"rate_limits":{"limit_id":"codex_bengalfox","limit_name":"GPT-5.3-Codex-Spark","plan_type":"plus","primary":{"used_percent":0.0,"window_minutes":10080,"resets_at":1784800000}}}}"#

        guard case let .token(snapshot) = try decoder.decode(line: Data(line.utf8)) else {
            return XCTFail("Expected token event")
        }
        XCTAssertEqual(snapshot.counters, TokenCounters(input: 100, cachedInput: 25, output: 10, reasoning: 5))
        XCTAssertEqual(snapshot.planRaw, "plus")
        XCTAssertTrue(snapshot.quotas.isEmpty)
    }

    func testDecodesOnlyWhitelistedLifecycleEventsAndIgnoresMessages() throws {
        let started = #"{"timestamp":"2026-07-14T06:55:02.000Z","type":"event_msg","payload":{"type":"task_started","turn_id":"turn-1","model_context_window":258400}}"#
        let message = #"{"timestamp":"2026-07-14T06:55:03.000Z","type":"event_msg","payload":{"type":"user_message","message":"must never enter the store"}}"#

        guard case let .lifecycle(event) = try decoder.decode(line: Data(started.utf8)) else {
            return XCTFail("Expected lifecycle event")
        }
        XCTAssertEqual(event.kind, .started)
        XCTAssertNil(try decoder.decode(line: Data(message.utf8)))
    }

    func testDecodesAllConfirmedLifecycleMappings() throws {
        let completed = #"{"timestamp":"2026-07-14T06:55:04.000Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"turn-2"}}"#
        let interrupted = #"{"timestamp":"2026-07-14T06:55:05.000Z","type":"event_msg","payload":{"type":"turn_aborted","reason":"interrupted"}}"#
        let otherAbort = #"{"timestamp":"2026-07-14T06:55:06.000Z","type":"event_msg","payload":{"type":"turn_aborted","reason":"replaced"}}"#
        let rolledBack = #"{"timestamp":"2026-07-14T06:55:07.000Z","type":"event_msg","payload":{"type":"thread_rolled_back"}}"#

        XCTAssertEqual(
            try decoder.decode(line: Data(completed.utf8)),
            .lifecycle(.init(kind: .completed, observedAtMilliseconds: 1_784_012_104_000, turnID: "turn-2"))
        )
        XCTAssertEqual(
            try decoder.decode(line: Data(interrupted.utf8)),
            .lifecycle(.init(kind: .interrupted, observedAtMilliseconds: 1_784_012_105_000, turnID: nil))
        )
        XCTAssertNil(try decoder.decode(line: Data(otherAbort.utf8)))
        XCTAssertEqual(
            try decoder.decode(line: Data(rolledBack.utf8)),
            .lifecycle(.init(kind: .rolledBack, observedAtMilliseconds: 1_784_012_107_000, turnID: nil))
        )
    }

    func testUnknownEventsIgnorePayloadShapeAndConflictingFields() throws {
        let unknownTopLevel = #"{"timestamp":"2026-07-14T06:55:08.000Z","type":"future_record","payload":"not-an-object"}"#
        let unknownMessage = #"{"timestamp":"2026-07-14T06:55:09.000Z","type":"event_msg","payload":{"type":"future_event","turn_id":42,"info":"not-an-object","rate_limits":false}}"#
        let message = #"{"timestamp":"2026-07-14T06:55:10.000Z","type":"event_msg","payload":{"type":"user_message","turn_id":42,"info":"not-an-object","rate_limits":false}}"#

        XCTAssertNil(try decoder.decode(line: Data(unknownTopLevel.utf8)))
        XCTAssertNil(try decoder.decode(line: Data(unknownMessage.utf8)))
        XCTAssertNil(try decoder.decode(line: Data(message.utf8)))
    }

    func testStatisticsDecoderSkipsActivityPayloadWithoutHidingMalformedRecords() throws {
        let responseWithUnexpectedPayload = Data(#"{"type":"response_item","payload":false}"#.utf8)
        XCTAssertNil(try decoder.decodeForStatistics(line: responseWithUnexpectedPayload))
        XCTAssertThrowsError(try decoder.decode(line: responseWithUnexpectedPayload))
        XCTAssertThrowsError(try decoder.decodeForStatistics(line: Data(#"{"type":"response_item","payload":"#.utf8)))

        let token = Data(#"{"timestamp":"2026-07-14T06:55:23.433Z","type":"event_msg","payload":{"type":"token_count"}}"#.utf8)
        XCTAssertEqual(try decoder.decodeForStatistics(line: token), try decoder.decode(line: token))
        let invalidTimestamp = Data(#"{"timestamp":"invalid","type":"event_msg","payload":{"type":"token_count"}}"#.utf8)
        XCTAssertThrowsError(try decoder.decodeForStatistics(line: invalidTimestamp))
    }

    func testSharedTimestampParserHandlesConcurrentFormats() async throws {
        let parser = CodexTimestampParser()
        let expected = try XCTUnwrap(parser.date(from: "2026-07-14T06:55:00.000Z"))
        let succeeded = await withTaskGroup(of: Bool.self, returning: Bool.self) { group in
            for _ in 0..<16 {
                group.addTask {
                    for _ in 0..<50 {
                        guard parser.date(from: "2026-07-14T06:55:00.000Z") == expected,
                              parser.date(from: "2026-07-14T06:55:00Z", allowWholeSeconds: true) == expected,
                              parser.date(from: "2026-07-14T06:55:00Z") == nil else { return false }
                    }
                    return true
                }
            }
            var allSucceeded = true
            for await result in group { allSucceeded = allSucceeded && result }
            return allSucceeded
        }
        XCTAssertTrue(succeeded)
    }

    func testDecodesDirectToolCallAndCanonicalizesLoadedLocalSkill() throws {
        let data = try responseItem(
            type: "function_call",
            name: "exec_command",
            arguments: "sed -n 1,200p /Users/example/.agents/skills/ai-code-review/SKILL.md",
            callID: "call-direct"
        )

        XCTAssertEqual(
            try decoder.decode(line: data),
            .activity(.init(
                observedAtMilliseconds: 1_784_012_110_000,
                callID: "call-direct",
                toolNames: ["exec_command"],
                skillNames: ["ai-code-review"]
            ))
        )
    }

    func testCustomExecExtractsLogicalToolsAndIgnoresStringsCommentsAndDuplicatesSkills() throws {
        let input = """
        const ignored = "tools.fake({})";
        // await tools.commented({});
        /* tools.also_commented({}) */
        const first = await tools.exec_command({cmd: "pwd"});
        const second = await tools.view_image({path: "/tmp/image.png"});
        const pathA = "/Users/example/.codex/plugins/cache/openai-curated-remote/build-macos-apps/0.1.4/skills/swiftui-patterns/SKILL.md";
        const pathB = "/Users/example/.codex/plugins/cache/openai-curated-remote/build-macos-apps/0.1.4/skills/swiftui-patterns/SKILL.md";
        const systemPath = "/Users/example/.codex/skills/.system/imagegen/SKILL.md";
        """
        let data = try responseItem(
            type: "custom_tool_call",
            name: "exec",
            input: input,
            callID: "call-exec"
        )

        XCTAssertEqual(
            try decoder.decode(line: data),
            .activity(.init(
                observedAtMilliseconds: 1_784_012_110_000,
                callID: "call-exec",
                toolNames: ["exec_command", "view_image"],
                skillNames: ["build-macos-apps:swiftui-patterns", "imagegen"]
            ))
        )
    }

    func testCustomExecFallsBackToExecAndMessagesNeverCreateSkillEvents() throws {
        let execData = try responseItem(
            type: "custom_tool_call",
            name: "exec",
            input: "return 42;",
            callID: "call-fallback"
        )
        let message = #"{"timestamp":"2026-07-14T06:55:10.000Z","type":"response_item","payload":{"type":"message","text":"/Users/example/.agents/skills/secret/SKILL.md"}}"#

        guard case let .activity(snapshot) = try decoder.decode(line: execData) else {
            return XCTFail("Expected activity event")
        }
        XCTAssertEqual(snapshot.toolNames, ["exec"])
        XCTAssertTrue(snapshot.skillNames.isEmpty)
        XCTAssertNil(try decoder.decode(line: Data(message.utf8)))
    }

    private func responseItem(
        type: String,
        name: String,
        input: String? = nil,
        arguments: String? = nil,
        callID: String
    ) throws -> Data {
        var payload: [String: Any] = [
            "type": type,
            "name": name,
            "call_id": callID
        ]
        if let input { payload["input"] = input }
        if let arguments { payload["arguments"] = arguments }
        return try JSONSerialization.data(withJSONObject: [
            "timestamp": "2026-07-14T06:55:10.000Z",
            "type": "response_item",
            "payload": payload
        ])
    }
}

final class GitRepositoryIdentityResolverTests: XCTestCase {
    private let resolver = GitRepositoryIdentityResolver()

    func testHungGitCommandTimesOutWithoutBlockingRepositoryDetection() throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let executable = root.appending(path: "slow-git")
        try Data("#!/bin/sh\nexec /bin/sleep 5\n".utf8).write(to: executable)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: executable.path
        )
        let resolver = GitRepositoryIdentityResolver(
            executableURL: executable,
            commandTimeout: .milliseconds(50)
        )
        let startedAt = Date()

        XCTAssertNil(resolver.repositoryID(forWorkingDirectory: root.path))
        XCTAssertLessThan(Date().timeIntervalSince(startedAt), 1)
    }

    func testLinkedWorktreesWithTheSameProjectNameShareRepositoryIdentity() throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = root.appending(path: "main/Shop")
        let worktree = root.appending(path: "secondary/Shop")
        try createRepository(at: repository, content: "main")
        try FileManager.default.createDirectory(
            at: worktree.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try runGit(["-C", repository.path, "worktree", "add", "-q", "-b", "test-worktree", worktree.path])

        let repositoryID = try XCTUnwrap(
            resolver.repositoryID(forWorkingDirectory: repository.path)
        )
        let worktreeID = try XCTUnwrap(
            resolver.repositoryID(forWorkingDirectory: worktree.path)
        )

        XCTAssertEqual(repository.lastPathComponent, worktree.lastPathComponent)
        XCTAssertEqual(repositoryID, worktreeID)
    }

    func testMovedRepositoryKeepsIdentityWhileUnrelatedSameNameRepositoryDoesNotMatch() throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = root.appending(path: "before/Shop")
        let moved = root.appending(path: "after/Shop")
        let unrelated = root.appending(path: "other/Shop")
        try createRepository(at: original, content: "original")
        let originalID = try XCTUnwrap(
            resolver.repositoryID(forWorkingDirectory: original.path)
        )

        try FileManager.default.createDirectory(
            at: moved.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.moveItem(at: original, to: moved)
        try createRepository(at: unrelated, content: "unrelated")

        XCTAssertEqual(
            resolver.repositoryID(forWorkingDirectory: moved.path),
            originalID
        )
        XCTAssertNotEqual(
            resolver.repositoryID(forWorkingDirectory: unrelated.path),
            originalID
        )
    }

    private func createRepository(at url: URL, content: String) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try runGit(["init", "-q", url.path])
        try Data(content.utf8).write(to: url.appending(path: "fixture.txt"))
        try runGit(["-C", url.path, "add", "fixture.txt"])
        try runGit([
            "-C", url.path,
            "-c", "user.name=AgentVista Tests",
            "-c", "user.email=agentvista-tests@example.invalid",
            "commit", "-q", "-m", "fixture"
        ])
    }

    @discardableResult
    private func runGit(_ arguments: [String]) throws -> String {
        let process = Process()
        let output = Pipe()
        let errors = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let detail = String(
                data: errors.fileHandleForReading.readDataToEndOfFile(),
                encoding: .utf8
            ) ?? "git failed"
            throw NSError(
                domain: "GitRepositoryIdentityResolverTests",
                code: Int(process.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: detail]
            )
        }
        return String(
            data: output.fileHandleForReading.readDataToEndOfFile(),
            encoding: .utf8
        )?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appending(path: "AgentVista-GitIdentityTests-\(UUID().uuidString)")
    }
}

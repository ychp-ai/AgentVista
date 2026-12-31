import Foundation
import XCTest
@testable import AgentVista

final class LocalModelReplyTraceTests: XCTestCase {
    private func makeHome() throws -> URL {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("AgentVista-traces-\(UUID())")
        for subpath in [".dsh/sessions/group/chat", ".pi/agent/sessions/project", ".zcode/cli/db"] {
            try FileManager.default.createDirectory(at: home.appendingPathComponent(subpath), withIntermediateDirectories: true)
        }
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        return home
    }

    private func replies(_ home: URL, channel: UsageChannel) async throws -> [ProjectReplyUsage] {
        let client = try LiveDashboardDataClient(codexRootURL: home.appendingPathComponent(".codex"),
            databaseURL: home.appendingPathComponent("usage.sqlite"),
            now: { Date(timeIntervalSince1970: 1_700_005_000) }, modelUsageHome: home, modelUsageEnabled: { _ in true })
        let update = try await client.refreshForDisplay(in: .init(usageProviders: channel.providers))
        guard case .loaded = update.aggregate,
              case .loaded(let snapshot, _) = try await client.loadCached(channel: channel) else {
            XCTFail("Local import failed")
            return []
        }
        return snapshot.workspaceUsage.allTime.entries.flatMap(\.conversations).flatMap(\.replies)
    }

    private func zstd(_ text: String) -> Data {
        let payload = Data(text.utf8)
        var bytes = Data([0x28, 0xb5, 0x2f, 0xfd, 0xa0])
        withUnsafeBytes(of: UInt32(payload.count).littleEndian) { bytes.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(payload.count << 3 | 1).littleEndian) { bytes.append(contentsOf: $0.prefix(3)) }
        return bytes + payload
    }

    func testDeepSeekCompressedStepsParallelToolsAndMixedModels() async throws {
        let home = try makeHome()
        let url = home.appendingPathComponent(".dsh/sessions/group/chat/session.v4.jsonl.zstd")
        let text = """
        {"type":"session","id":"private-session","cwd":"/example/project"}
        {"type":"turn/start","time":1700000000000,"data":{"turn":1}}
        {"type":"step/start","time":1700000000100,"data":{"turn":1,"step":1}}
        {"type":"user/message","data":{"role":"user","source":{"kind":"user"},"content":[{"type":"text","text":"private-question"}]}}
        {"type":"assistant/message","time":1700000001000,"data":{"turn":1,"step":1,"message":{"role":"assistant","source":{"model":"deepseek-v4-pro"},"id":"one","content":[{"type":"reasoning","text":"private-thinking"},{"type":"tool-call","id":"a","name":"search","arguments":"private-args"},{"type":"tool-call","id":"b","name":"run"}]},"usage":{"inputTokens":10,"cacheReadTokens":5,"outputTokens":4}}}
        {"type":"tool/call","time":1700000001100,"data":{"turn":1,"step":1,"callId":"a","name":"search","arguments":"private-args"}}
        {"type":"tool/call","time":1700000001200,"data":{"turn":1,"step":1,"callId":"b","name":"run","arguments":"other"}}
        {"type":"tool/result","time":1700000001300,"data":{"turn":1,"step":1,"message":{"role":"tool","toolCallId":"b","isError":true,"content":[{"type":"text","text":"failure"}]}}}
        {"type":"tool/result","time":1700000001500,"data":{"turn":1,"step":1,"message":{"role":"user","source":{"callId":"a"},"content":[{"type":"tool-result","toolCallId":"a","isError":false,"content":[{"type":"text","text":"private-result"}]}]}}}
        {"type":"step/start","time":1700000001600,"data":{"turn":1,"step":2}}
        {"type":"assistant/message","time":1700000001800,"data":{"turn":1,"step":2,"message":{"role":"assistant","source":{"model":"glm-5.2"},"id":"other","content":[{"type":"text","text":"excluded"}]},"usage":{"inputTokens":11,"outputTokens":1}}}
        {"type":"step/start","time":1700000001900,"data":{"turn":1,"step":3}}
        {"type":"assistant/message","time":1700000002000,"data":{"turn":1,"step":3,"message":{"role":"assistant","source":{"model":"deepseek-v4-pro"},"id":"two","content":[{"type":"text","text":"answer"}]},"usage":{"inputTokens":5,"outputTokens":1}}}
        {"type":"turn/end","time":1700000002100,"data":{"turn":1,"reason":{"kind":"completed"}}}
        """ + "\n"
        try zstd(text).write(to: url)
        try zstd(text).write(to: url.deletingLastPathComponent().appendingPathComponent("session.jsonl.zst"))
        let deep = try await replies(home, channel: .deepSeek)
        XCTAssertEqual(deep.count, 1)
        let reply = try XCTUnwrap(deep.first)
        XCTAssertEqual(reply.modelCalls.first?.count, 2)
        XCTAssertEqual(reply.toolCalls.count, 2)
        XCTAssertEqual(reply.totalTokens, 25)
        let service = ReplyTraceService(modelUsageHome: home)
        let trace = try await service.load(reply: reply)
        XCTAssertEqual(trace.root?.duration, 2100)
        XCTAssertEqual(trace.nodes.filter { $0.kind == .usage }.count, 2)
        XCTAssertEqual(trace.toolCount, 2)
        XCTAssertEqual(trace.failureCount, 1)
        XCTAssertEqual(trace.cacheHitRate, 0.25)
        XCTAssertEqual(trace.nodes.compactMap(\.tokens).map(\.totalTokens), [19, 6])
        XCTAssertEqual(trace.slowestTools.first?.duration, 400)
        XCTAssertFalse(String(describing: trace).contains("private-"))
        XCTAssertFalse(String(describing: trace).contains("glm-5.2"))
        let tool = try XCTUnwrap(trace.slowestTools.first)
        XCTAssertTrue(tool.supportsContent)
        let details = try await service.loadContent(node: tool)
        XCTAssertEqual(details.input.map(\.text), ["private-args"])
        XCTAssertEqual(details.output.map(\.text), ["private-result"])
        let phase = try XCTUnwrap(trace.nodes.first { $0.kind == .reasoning })
        let thoughts = try await service.loadContent(node: phase)
        XCTAssertEqual(thoughts.input.map(\.text), ["private-question"])
        XCTAssertEqual(thoughts.output.map(\.text), ["private-thinking"])
        let glm = try await replies(home, channel: .glm)
        let other = try await service.load(reply: XCTUnwrap(glm.first))
        XCTAssertEqual(other.toolCount, 0)
        XCTAssertEqual(other.nodes.compactMap(\.tokens).map(\.totalTokens), [12])
        XCTAssertEqual(Set(trace.nodes.map(\.id)).count, trace.nodes.count)
    }

    func testPIReconstructsReplyByParentAndKeepsNodeContentScoped() async throws {
        let home = try makeHome()
        let url = home.appendingPathComponent(".pi/agent/sessions/project/log.jsonl")
        let text = """
        {"type":"session","id":"pi-session"}
        {"type":"message","id":"user-a","message":{"role":"user","content":[{"type":"text","text":"first question"}]}}
        {"type":"message","id":"a","parentId":"user-a","message":{"role":"assistant","model":"glm-5.4","timestamp":1700000001000,"durationMs":700,"thinkingLevel":"high","stopReason":"toolUse","usage":{"input":8,"output":4},"content":[{"type":"thinking","thinking":"first thought","thinkingSignature":"secret"},{"type":"toolCall","id":"t","name":"read_file","arguments":{"query":"cat"}}]}}
        {"type":"message","id":"out","parentId":"a","message":{"role":"toolResult","toolCallId":"t","timestamp":1700000002000,"durationMs":120,"isError":false,"content":[{"type":"text","text":"only text"},{"type":"image","data":"secret"}]}}
        {"type":"message","id":"other","parentId":"out","message":{"role":"user","content":"separate question"}}
        {"type":"message","id":"end","parentId":"out","message":{"role":"assistant","model":"glm-5.4","timestamp":1700000003000,"durationMs":350,"stopReason":"stop","usage":{"input":12,"output":8},"content":[{"type":"text","text":"first answer"}]}}
        {"type":"message","id":"alt","parentId":"other","message":{"role":"assistant","model":"deepseek-flash","timestamp":1700000004000,"usage":{"input":40,"output":10},"content":[{"type":"text","text":"second answer"}]}}
        """ + "\n"
        try Data(text.utf8).write(to: url)
        let service = ReplyTraceService(modelUsageHome: home)
        let records = try await replies(home, channel: .glm)
        XCTAssertEqual(records.count, 1)
        let reply = try XCTUnwrap(records.first)
        XCTAssertEqual(reply.totalTokens, 32)
        let trace = try await service.load(reply: reply)
        XCTAssertEqual(trace.root?.reasoningEffort, .high)
        XCTAssertEqual(trace.root?.status, .completed)
        XCTAssertEqual(trace.slowestTools.first?.duration, 120)
        XCTAssertEqual(trace.nodes.first { $0.kind == .usage }?.duration, 700)
        let output = try await service.loadContent(node: XCTUnwrap(trace.slowestTools.first))
        XCTAssertTrue(output.input.first?.text.contains("cat") == true)
        XCTAssertEqual(output.output.map(\.text), ["only text"])
        let message = try XCTUnwrap(trace.nodes.first { $0.kind == .message })
        let details = try await service.loadContent(node: message)
        XCTAssertEqual(details.input.map(\.text), ["first question"])
        XCTAssertEqual(details.output.map(\.text), ["first answer"])
        let deep = try await replies(home, channel: .deepSeek)
        let deepTrace = try await service.load(reply: XCTUnwrap(deep.first))
        let deepDetails = try await service.loadContent(node: XCTUnwrap(deepTrace.nodes.first { $0.kind == .usage }))
        XCTAssertEqual(deepDetails.input.map(\.text), ["separate question"])
        XCTAssertEqual(deepDetails.output.map(\.text), ["second answer"])
        try Data(text.replacingOccurrences(of: "pi-session", with: "new-session").utf8).write(to: url)
        do {
            _ = try await service.loadContent(node: message)
            XCTFail("A replacement session cannot satisfy an old node")
        } catch ReplyTraceError.missingSource {}
    }

    func testMissingStartAndTurnEndDoNotInventToolDurationOrReplyCompletion() async throws {
        let home = try makeHome()
        let url = home.appendingPathComponent(".dsh/sessions/group/chat/session.jsonl")
        let text = """
        {"type":"session","id":"session"}
        {"type":"turn/start","time":1700000000000,"data":{"turn":1}}
        {"type":"assistant/message","time":1700000000100,"data":{"turn":1,"step":1,"message":{"role":"assistant","source":{"model":"glm-5.2"},"id":"one","content":[{"type":"tool-call","id":"a","name":"search"}]},"usage":{"inputTokens":10,"outputTokens":4}}}
        {"type":"tool/result","time":1700000000450,"data":{"turn":1,"step":1,"message":{"role":"tool","toolCallId":"a","isError":false,"content":"tool result"}}}
        """ + "\n"
        try Data(text.utf8).write(to: url)
        let service = ReplyTraceService(modelUsageHome: home)
        let records = try await replies(home, channel: .glm)
        let reply = try XCTUnwrap(records.first)
        XCTAssertEqual(reply.status, .unknown)
        let trace = try await service.load(reply: reply)
        XCTAssertEqual(trace.root?.status, .unknown)
        XCTAssertEqual(trace.nodes.first { $0.kind == .usage }?.timing, .point)
        let tool = try XCTUnwrap(trace.nodes.first { $0.kind == .tool })
        XCTAssertNil(tool.duration)
        XCTAssertEqual(tool.startedAt, 1700000000450)
        XCTAssertEqual(tool.status, .completed)
        XCTAssertTrue(trace.slowestTools.isEmpty)
        let details = try await service.loadContent(node: tool)
        XCTAssertEqual(details.output.map(\.text), ["tool result"])
    }

    func testZCodeUsesExactMessageAndToolIDsAndCapsText() async throws {
        let home = try makeHome()
        let db = try SQLiteDatabase(url: home.appendingPathComponent(".zcode/cli/db/db.sqlite"))
        try db.execute(sql: """
            CREATE TABLE model_usage(id TEXT, session_id TEXT, turn_id TEXT, assistant_message_id TEXT,
            parent_user_message_id TEXT, model_id TEXT, status TEXT, started_at INTEGER, completed_at INTEGER,
            input_tokens INTEGER, output_tokens INTEGER, time_to_first_token_ms INTEGER)
            """)
        try db.execute(sql: """
            INSERT INTO model_usage VALUES ('request','session','turn','assistant','user','GLM-5.4','completed',
                1700000000000,1700000000800,50,20,100)
            """)
        try db.execute(sql: "CREATE TABLE part(id TEXT, message_id TEXT, session_id TEXT, sequence INTEGER, data TEXT)")
        try db.execute(sql: """
            INSERT INTO part VALUES
            ('input','user','session',1,'{"type":"text","text":"question"}'),
            ('unrelated','user','other',1,'{"type":"text","text":"excluded"}'),
            ('thinking','assistant','session',2,'{"type":"reasoning","text":"private-thought","time":{"start":1700000000100,"end":1700000000200}}'),
            ('tool','assistant','session',3,'{"type":"tool","tool":"read","callID":"call","state":{"input":{"path":"sample"},"output":"private-output"}}'),
            ('text','assistant','session',4,?)
            """, bindings: [.text("{\"type\":\"text\",\"text\":\"" + String(repeating: "a", count: 18_000) + "\"}")])
        try db.execute(sql: """
            CREATE TABLE tool_usage(session_id TEXT, turn_id TEXT, tool_call_id TEXT, started_at INTEGER,
                completed_at INTEGER, status TEXT, exit_code INTEGER)
            """)
        try db.execute(sql: "INSERT INTO tool_usage VALUES ('session','turn','call',1700000000900,1700000001000,'error',1)")
        try db.execute(sql: """
            CREATE TABLE turn_usage(session_id TEXT, turn_id TEXT, started_at INTEGER, completed_at INTEGER,
                status TEXT, time_to_first_token_ms INTEGER)
            """)
        try db.execute(sql: "INSERT INTO turn_usage VALUES ('session','turn',1700000000000,1700000001200,'completed',110)")
        let service = ReplyTraceService(modelUsageHome: home)
        let records = try await replies(home, channel: .glm)
        let trace = try await service.load(reply: XCTUnwrap(records.first))
        XCTAssertEqual(trace.root?.timeToFirstTokenMilliseconds, 110)
        XCTAssertEqual(trace.root?.duration, 1200)
        XCTAssertEqual(trace.nodes.first { $0.kind == .usage }?.timeToFirstTokenMilliseconds, 100)
        XCTAssertEqual(trace.nodes.first { $0.kind == .reasoning }?.duration, 100)
        XCTAssertEqual(trace.slowestTools.first?.exitCode, 1)
        XCTAssertEqual(trace.failureCount, 1)
        XCTAssertFalse(String(describing: trace).contains("private-"))
        let details = try await service.loadContent(node: XCTUnwrap(trace.slowestTools.first))
        XCTAssertEqual(details.output.map(\.text), ["private-output"])
        XCTAssertTrue(details.input.first?.text.contains("sample") == true)
        let message = try await service.loadContent(node: XCTUnwrap(trace.nodes.first { $0.kind == .message }))
        XCTAssertTrue(message.truncated)
        XCTAssertEqual(message.input.map(\.text), ["question"])
        XCTAssertEqual(message.output.first?.text.count, ReplyTraceContentReader.maximumBlockCharacters)
    }
}

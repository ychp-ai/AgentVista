import Foundation

/// A phase contains no conversation text, argument values or raw identifiers.
struct LocalCallPart: Sendable {
    let id: String
    let kind: ReplyTraceNodeKind
    let name: String
    var start: Int64
    var end: Int64?
    var status: ReplyTraceStatus
    var exitCode: Int?
    var timing: ReplyTraceTiming { end == nil ? .point : .recorded }

    static func tool(_ name: String?) -> String {
        guard let name, name.utf8.count <= 120, name.wholeMatch(of: /[A-Za-z0-9_.:\/-]+/) != nil else { return "工具" }
        return name
    }

    static func status(_ value: String?) -> ReplyTraceStatus {
        switch value {
        case "completed", "success": .completed
        case "cancelled", "aborted", "interrupted": .interrupted
        case "error", "failed": .failed
        case "running", "pending": .running
        default: .unknown
        }
    }
}

/// One synchronous inspection, never shared with the import cache. Only an
/// explicit node inspection supplies a target and permits decoding text.
final class LocalTraceLookup {
    let threadID: String
    let turnID: String
    let provider: UsageProvider
    let target: ReplyTraceNode?
    var content = ReplyTraceNodeContent()

    init(threadID: String, turnID: String, target: ReplyTraceNode? = nil) {
        self.threadID = threadID
        self.turnID = turnID
        self.provider = UsageProvider(threadID: threadID)
        self.target = target
        content.inputScopeOverride = target?.kind == .tool
            ? "本地记录中的工具参数。" : "本轮关联的用户输入，未包含完整历史、系统指令和附件。"
        content.outputScopeOverride = target?.kind == .tool
            ? "按工具调用 ID 关联的文本结果。" : "仅显示所选模型步骤或阶段记录的文本。"
    }

    func matches(client: LocalUsageSession.Client, sessionID: String, call: LocalModelCall) -> Bool {
        guard call.service.usageProvider == provider, call.turn == turnID else { return false }
        return provider.threadID(for: LocalUsageSession(client: client, id: sessionID).key) == threadID
    }

    func append(_ text: String?, title: String, input: Bool = false) {
        guard target != nil, let text, !text.isEmpty else { return }
        let blocks = input ? content.input : content.output
        let remaining = ReplyTraceContentReader.maximumSectionCharacters - blocks.reduce(0) { $0 + $1.text.count }
        guard blocks.count < ReplyTraceContentReader.maximumBlocks, remaining > 0 else {
            content.truncated = true
            return
        }
        let value = String(text.prefix(min(remaining, ReplyTraceContentReader.maximumBlockCharacters)))
        let clipped = value.utf8.count < text.utf8.count
        let block = ReplyTraceTextBlock(id: "\(input ? "in" : "out")-\(blocks.count)",
                                       title: title, text: value, truncated: clipped)
        if input { content.input.append(block) } else { content.output.append(block) }
        content.truncated = content.truncated || clipped
    }
}

struct LocalModelReplyTraceReader: ReplyTraceReading {
    let home: URL

    func load(reply: ProjectReplyUsage, threadID: String) throws -> ReplyTrace {
        try read(threadID: threadID, turnID: reply.id, target: nil).trace
    }

    func loadContent(node: ReplyTraceNode) throws -> ReplyTraceNodeContent {
        guard node.supportsContent, let turn = node.turnID, node.responseID != nil else { return .init() }
        let result = try read(threadID: node.threadID, turnID: turn, target: node)
        guard result.trace.nodes.contains(where: {
            $0.id == node.id && $0.sourceItemID == node.sourceItemID && $0.kind == node.kind && $0.responseID == node.responseID
        }) else { throw ReplyTraceError.missingSource }
        return result.content
    }

    private func read(threadID: String, turnID: String, target: ReplyTraceNode?) throws
        -> (trace: ReplyTrace, content: ReplyTraceNodeContent) {
        try Task.checkCancellation()
        let fields = threadID.split(separator: ":")
        guard fields.count == 3, let client = LocalUsageSession.Client(rawValue: String(fields[1])),
              let provider = UsageProvider(rawValue: String(fields[0])),
              provider == .glm || provider == .deepSeek, client != .zcode || provider == .glm else {
            throw ReplyTraceError.missingSource
        }
        let files = try LocalModelFiles(home: home).files(for: client)
        var matches: [String: LocalModelCall] = [:]
        var content = ReplyTraceNodeContent()
        var incomplete = false
        for url in files {
            try Task.checkCancellation()
            let lookup = LocalTraceLookup(threadID: threadID, turnID: turnID, target: target)
            do {
                let sessions = try client == .zcode ? LocalModelUsageReader.zcode(url, lookup: lookup)
                    : [LocalModelUsageReader.session(url, client: client, lookup: lookup)]
                for session in sessions where provider.threadID(for: session.key) == threadID {
                    for call in session.calls where call.turn == turnID && call.service.usageProvider == provider {
                        matches[call.id] = call
                        if call.id == target?.responseID { content = lookup.content }
                    }
                }
            } catch LocalModelUsageReader.ReadError.otherSession {
                continue
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                incomplete = true
            }
        }
        let calls = matches.values.sorted { ($0.completed, $0.id) < ($1.completed, $1.id) }
        guard let first = calls.first else {
            throw incomplete ? ReplyTraceError.unreadableSource : ReplyTraceError.missingSource
        }
        let rootID = "reply:\(threadID):\(turnID)"
        let start = calls.map { $0.turnStart ?? $0.started ?? $0.completed }.min() ?? first.completed
        let end = calls.map { $0.turnEnd ?? $0.lastActivity }.max() ?? first.completed
        let interval = first.started != nil || end > start
        let recorded = first.turnStart != nil && first.turnEnd != nil
        let models = Set(calls.map(\.model)).sorted().joined(separator: " · ")
        var nodes = [ReplyTraceNode(id: rootID, parentID: nil, threadID: threadID, turnID: turnID,
            kind: .reply, name: "本次回复", status: calls.last?.turnStatus ?? .unknown, startedAt: start, endedAt: interval ? end : nil,
            timing: recorded ? .recorded : interval ? .estimated : .point, model: models, reasoningEffort: first.effort,
            timeToFirstTokenMilliseconds: first.turnFirstToken)]
        var notices: [String] = []
        if incomplete { notices.append("有本地记录未能读取，仅展示可核对的步骤。") }
        for call in calls {
            try Task.checkCancellation()
            let id = "\(rootID):\(call.id)"
            let usage = call.usage
            let tokens = ReplyTraceTokens(inputTokens: Int(usage.uncachedInput + usage.cachedInput),
                                          cachedInputTokens: Int(usage.cachedInput),
                                          outputTokens: Int(usage.visibleOutput + usage.reasoning),
                                          reasoningOutputTokens: Int(usage.reasoning), totalTokens: Int(usage.total))
            nodes.append(ReplyTraceNode(id: id, parentID: rootID, threadID: threadID, turnID: turnID,
                kind: .usage, name: call.model, status: .completed, startedAt: call.started ?? call.completed,
                endedAt: call.started == nil ? nil : call.completed, timing: call.started == nil ? .point : client == .zcode ? .recorded : .estimated,
                model: call.model, tokens: tokens, reasoningEffort: call.effort,
                timeToFirstTokenMilliseconds: call.firstToken, sourceItemID: call.id, responseID: call.id))
            var emitted: Set<String> = []
            for part in call.parts where nodes.count < 5_000 && emitted.insert(part.id).inserted {
                nodes.append(ReplyTraceNode(id: "\(id):\(part.id)", parentID: id, threadID: threadID, turnID: turnID,
                    kind: part.kind, name: part.name, status: part.status, startedAt: part.start,
                    endedAt: part.end, timing: client == .pi && part.end != nil ? .estimated : part.timing, model: call.model, exitCode: part.exitCode,
                    sourceItemID: part.id, responseID: call.id))
            }
            if nodes.count >= 5_000 {
                notices.append("节点较多，仅展示前 5,000 个。")
                break
            }
        }
        if nodes.contains(where: { $0.timing == .point }) {
            notices.append("缺少起止时间的步骤仅显示时间点。")
        }
        return (ReplyTrace(nodes: nodes, notices: notices), content)
    }
}

import Foundation

/// Reads metadata only until the user opens an individual node's input/output.
struct AntigravityReplyTraceReader: ReplyTraceReading {
    let roots: AntigravitySourceRoots
    var lineReader = ReplyTraceLineReader()

    func load(reply: ProjectReplyUsage, threadID: String) throws -> ReplyTrace {
        let inventory = AntigravitySourceDiscovery(roots: roots).scan(scope: .history)
        guard let source = inventory.sources.first(where: { $0.threadID == threadID }) else {
            throw ReplyTraceError.missingSource
        }
        let rootID = "reply:\(threadID):\(reply.id)"
        let slice = try readMetadata(source: source, turnID: reply.id, interval: nil, parentID: rootID)
        let start = slice.start ?? reply.startedAtMilliseconds ?? reply.lastUsageAtMilliseconds
        let end = reply.endedAtMilliseconds
        let status: ReplyTraceStatus = switch reply.status {
        case .completed: .completed
        case .interrupted, .rolledBack: .interrupted
        case .inProgress: .running
        case .unknown: .unknown
        }
        let root = ReplyTraceNode(id: rootID, parentID: nil, threadID: threadID, turnID: reply.id,
                                  kind: .reply, name: "本次回复", status: status, startedAt: start,
                                  endedAt: end, timing: end == nil ? .point : .estimated,
                                  model: reply.modelCalls.map(\.name).joined(separator: " · "))
        var nodes = [root] + slice.nodes
        var notices = slice.notices
        let interval = start...max(start, end ?? Int64(Date().timeIntervalSince1970 * 1_000))
        var index = AntigravityIndexReader()
        let parents = inventory.sources.reduce(into: [String: String]()) { result, item in
            if let parent = index.metadata(for: item)?.parentThreadID { result[item.threadID] = parent }
        }
        var queue = [threadID]
        var visited: Set<String> = [threadID]
        while !queue.isEmpty && visited.count < 24 && nodes.count < 6_000 {
            try Task.checkCancellation()
            let parent = queue.removeFirst()
            for child in inventory.sources where parents[child.threadID] == parent && !visited.contains(child.threadID) {
                visited.insert(child.threadID)
                let groupID = "agent:\(child.threadID)"
                let childSlice: MetadataSlice
                do {
                    childSlice = try readMetadata(source: child, turnID: nil, interval: interval, parentID: groupID)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    notices.append("部分子代理记录读取失败。")
                    continue
                }
                guard !childSlice.nodes.isEmpty else { continue }
                let parentID = parent == threadID ? rootID : "agent:\(parent)"
                nodes.append(ReplyTraceNode(id: groupID, parentID: parentID, threadID: child.threadID,
                                            turnID: nil, kind: .subagent, name: "子代理 · \(ThreadDisplayIdentifier.make(from: child.threadID))",
                                            status: .unknown, startedAt: childSlice.start ?? start,
                                            endedAt: nil, timing: .estimated))
                nodes.append(contentsOf: childSlice.nodes)
                notices.append(contentsOf: childSlice.notices)
                queue.append(child.threadID)
                if visited.count >= 24 || nodes.count >= 6_000 { break }
            }
        }
        if !queue.isEmpty { notices.append("记录较多，部分子代理未展开。") }
        if slice.nodes.isEmpty { notices.append("这次回复没有可展示的节点元数据。") }
        return ReplyTrace(nodes: nodes, notices: Array(Set(notices)).sorted())
    }

    private struct MetadataSlice {
        var nodes: [ReplyTraceNode] = []
        var notices: [String] = []
        var start: Int64?
    }

    private func readMetadata(source: AntigravitySource, turnID: String?, interval: ClosedRange<Int64>?,
                              parentID: String) throws -> MetadataSlice {
        var result = MetadataSlice()
        var currentTurn: String?
        let decoder = JSONDecoder()
        let incomplete = try lineReader.read(source.url) { data in
            guard let event = try? decoder.decode(AntigravityTraceMetadata.self, from: data),
                  let eventTime = event.observedAtMilliseconds else { return }
            if event.type == "USER_INPUT" { currentTurn = "step-\(event.stepIndex)" }
            guard let currentTurn, (turnID == nil || turnID == currentTurn),
                  interval?.contains(eventTime) ?? true else { return }
            result.start = min(result.start ?? eventTime, eventTime)
            guard event.type == "PLANNER_RESPONSE", result.nodes.count < 5_000 else { return }
            let itemID = "step-\(event.stepIndex)"
            let nodeID = "usage:\(source.threadID):\(currentTurn):\(itemID)"
            let tokens = event.usage.map { usage in
                ReplyTraceTokens(inputTokens: Int(clamping: usage.uncachedInput + usage.cachedInput),
                                 cachedInputTokens: Int(clamping: usage.cachedInput),
                                 outputTokens: Int(clamping: usage.visibleOutput + usage.reasoning),
                                 reasoningOutputTokens: Int(clamping: usage.reasoning), totalTokens: Int(clamping: usage.total))
            }
            result.nodes.append(ReplyTraceNode(id: nodeID, parentID: parentID, threadID: source.threadID,
                                               turnID: currentTurn, kind: .usage, name: event.model ?? "模型调用",
                                               status: .unknown, startedAt: eventTime,
                                               timing: .point, model: event.model, tokens: tokens,
                                               sourceItemID: itemID, responseID: itemID))
            for (ordinal, tool) in event.toolCalls.enumerated() where result.nodes.count < 5_000 {
                result.nodes.append(ReplyTraceNode(id: "tool:\(source.threadID):\(currentTurn):\(itemID):\(ordinal)",
                                                   parentID: nodeID, threadID: source.threadID, turnID: currentTurn,
                                                   kind: .tool, name: tool.name ?? "工具", status: .unknown,
                                                   startedAt: eventTime, timing: .point,
                                                   model: event.model, sourceItemID: "\(event.stepIndex):\(ordinal)"))
            }
        }
        if incomplete { result.notices.append("部分记录尚未写完或超过读取上限。") }
        if result.nodes.count >= 5_000 { result.notices.append("节点较多，仅展示前 5,000 条元数据。") }
        return result
    }

    func loadContent(node: ReplyTraceNode) throws -> ReplyTraceNodeContent {
        guard node.supportsContent, let turnID = node.turnID, let item = node.sourceItemID else { return .init() }
        let inventory = AntigravitySourceDiscovery(roots: roots).scan(scope: .history)
        guard let source = inventory.sources.first(where: { $0.threadID == node.threadID }) else {
            throw ReplyTraceError.missingSource
        }
        let full = source.url.deletingLastPathComponent().appendingPathComponent("transcript_full.jsonl")
        let url = FileManager.default.fileExists(atPath: full.path) ? full : source.url
        let parts = item.split(separator: ":")
        let step = Int64(parts[0].replacingOccurrences(of: "step-", with: ""))
        let ordinal = parts.count > 1 ? Int(parts[1]) : nil
        guard let step else { return .init() }
        var result = ReplyTraceNodeContent()
        result.inputScopeOverride = node.kind == .tool
            ? "本地记录中该工具调用的输入参数。"
            : "本轮记录的用户输入；不包含完整模型请求。"
        result.outputScopeOverride = node.kind == .tool
            ? "单工具调用后的相邻记录按顺序关联，可能不属于该工具；多工具调用不推断输出。"
            : "该模型步骤记录的推理和输出文本。"
        var currentTurn: String?
        var inputText: String?
        var awaitingSingleToolOutput = false
        let decoder = JSONDecoder()
        let incomplete = try lineReader.read(url) { data in
            guard let event = try? decoder.decode(AntigravityTraceMetadata.self, from: data),
                  event.observedAtMilliseconds != nil else { return }
            if event.type == "USER_INPUT" {
                currentTurn = "step-\(event.stepIndex)"
                inputText = nil
                awaitingSingleToolOutput = false
                if currentTurn == turnID, let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    inputText = raw["content"] as? String
                }
            }
            guard currentTurn == turnID else { return }
            if event.type == "GENERIC", awaitingSingleToolOutput, event.stepIndex > step {
                awaitingSingleToolOutput = false
                if let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let content = raw["content"] as? String {
                    append(content, title: "相邻工具输出（估算关联）", input: false, result: &result)
                    result.outputIsEstimated = true
                }
                return
            }
            if event.type == "PLANNER_RESPONSE", event.stepIndex != step { awaitingSingleToolOutput = false }
            guard event.type == "PLANNER_RESPONSE", event.stepIndex == step,
                  let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            result.found = true
            if node.kind == .usage {
                if let inputText { append(inputText, title: "用户输入", input: true, result: &result) }
                if let thinking = raw["thinking"] as? String { append(thinking, title: "推理", input: false, result: &result) }
                if let content = raw["content"] as? String { append(content, title: "模型输出", input: false, result: &result) }
            } else if let ordinal, let calls = raw["tool_calls"] as? [[String: Any]] {
                let valid = calls.filter { call in
                    guard let name = call["name"] as? String else { return false }
                    return AntigravityTraceMetadata.safeName(name) != nil
                }
                if valid.indices.contains(ordinal), let arguments = valid[ordinal]["args"] {
                    let text: String
                    if let string = arguments as? String { text = string }
                    else if JSONSerialization.isValidJSONObject(arguments),
                            let bytes = try? JSONSerialization.data(withJSONObject: arguments, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
                            let string = String(data: bytes, encoding: .utf8) { text = string }
                    else { return }
                    append(text, title: "工具输入", input: true, result: &result)
                }
                awaitingSingleToolOutput = valid.count == 1 && ordinal == 0
            }
        }
        result.incomplete = incomplete
        return result
    }

    private func append(_ value: String, title: String, input: Bool, result: inout ReplyTraceNodeContent) {
        var blocks = input ? result.input : result.output
        guard !value.isEmpty, blocks.count < ReplyTraceContentReader.maximumBlocks else { return }
        let remaining = max(0, ReplyTraceContentReader.maximumSectionCharacters - blocks.reduce(0) { $0 + $1.text.count })
        let limit = min(remaining, ReplyTraceContentReader.maximumBlockCharacters)
        let truncated = value.count > limit
        blocks.append(ReplyTraceTextBlock(id: "agy-\(title)-\(blocks.count)", title: title,
                                          text: String(value.prefix(limit)), truncated: truncated))
        if input { result.input = blocks } else { result.output = blocks }
        result.truncated = result.truncated || truncated
    }
}


/// A strict whitelist: unlike import decoding, trace metadata never touches tool arguments.
private struct AntigravityTraceMetadata: Decodable {
    struct Tool: Decodable { let name: String? }
    let type: String
    let stepIndex: Int64
    let createdAt: String
    let modelValue: String?
    let input: Int64?
    let cached: Int64?
    let output: Int64?
    let thinking: Int64?
    let tools: [Tool]?

    enum CodingKeys: String, CodingKey {
        case type, modelValue = "model", stepIndex = "step_index", createdAt = "created_at"
        case input = "input_tokens", cached = "cache_read_tokens", output = "output_tokens"
        case thinking = "thinking_tokens", tools = "tool_calls"
    }
    var observedAtMilliseconds: Int64? {
        guard stepIndex >= 0 else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var date = formatter.date(from: createdAt)
        if date == nil { formatter.formatOptions = [.withInternetDateTime]; date = formatter.date(from: createdAt) }
        guard let date else { return nil }
        let value = date.timeIntervalSince1970 * 1_000
        guard value.isFinite, value >= Double(Int64.min), value < Double(Int64.max) else { return nil }
        return Int64(value.rounded())
    }
    static func safeName(_ value: String?) -> String? {
        guard let value, !value.isEmpty, value.utf8.count <= 120,
              value.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) ||
                  (97...122).contains($0) || [45, 46, 47, 58, 95].contains($0) }) else { return nil }
        return value
    }
    var model: String? { Self.safeName(modelValue) }
    var toolCalls: [Tool] { (tools ?? []).filter { Self.safeName($0.name) != nil } }
    var usage: TokenUsageDelta? {
        guard type == "PLANNER_RESPONSE", input != nil || cached != nil || output != nil else { return nil }
        let uncached = max(input ?? 0, 0), cache = max(cached ?? 0, 0), out = max(output ?? 0, 0)
        let reasoning = min(max(thinking ?? 0, 0), out)
        let (combined, overflow1) = uncached.addingReportingOverflow(cache)
        let (_, overflow2) = combined.addingReportingOverflow(out)
        guard !overflow1 && !overflow2 else { return nil }
        return TokenUsageDelta(uncachedInput: uncached, cachedInput: cache, visibleOutput: out - reasoning, reasoning: reasoning)
    }
}

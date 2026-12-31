import Foundation

/// Reconstruct only explicit reply and tool relationships. The two file formats
/// share model counters, but DSH identifies steps and PI links entries by parent.
struct LocalJSONTrace {
    let client: LocalUsageSession.Client
    let lookup: LocalTraceLookup?
    private let decoder = JSONDecoder()
    private(set) var calls: [LocalModelCall] = []
    private var userByEntry: [String: String] = [:]
    private var activeTurn: Int64?
    private var turnStarts: [Int64: Int64] = [:]
    private var callsByTurn: [Int64: [Int]] = [:]
    private var starts: [Step: Int64] = [:]
    private var steps: [Step: Int] = [:]
    private var startedTools: Set<String> = []
    private var tools: [String: (call: Int, part: Int)] = [:]

    init(client: LocalUsageSession.Client, lookup: LocalTraceLookup?) {
        self.client = client
        self.lookup = lookup
    }

    private struct Step: Hashable {
        let turn: Int64
        let ordinal: Int64

        init?(_ turn: Int64?, _ step: Int64?) {
            guard let turn, let step else { return nil }
            self.turn = turn
            ordinal = step
        }
    }

    /// Only types, names, links and success flags. No input, output or reasoning text.
    private struct Block: Decodable {
        let type, id, name, toolCallId: String?
        let isError: Bool?
    }
    private struct Message: Decodable {
        struct Source: Decodable { let kind, callId: String? }
        let role, toolCallId: String?
        let isError: Bool?
        let source: Source?
        private struct Blocks: Decodable {
            let values: [Block]
            init(from decoder: Decoder) throws {
                // Plain strings have no phase metadata. The inspector loads them separately.
                guard var items = try? decoder.unkeyedContainer() else { values = []; return }
                var result: [Block] = []
                while !items.isAtEnd && result.count < 5_000 { result.append(try items.decode(Block.self)) }
                values = result
            }
        }
        private let content: Blocks?
        var blocks: [Block] { content?.values ?? [] }
    }
    private struct Envelope: Decodable {
        struct Payload: Decodable {
            struct Reason: Decodable { let kind: String? }
            let reason: Reason?
            let turn, step: Int64?
            let name, callId: String?
            let message: Message?
            let source: Message.Source?
        }
        let time: Int64?
        let data: Payload?
        let message: Message?
    }

    mutating func consume(kind: String, data: Data) throws {
        if client == .pi {
            try consumePI(kind, data)
            return
        }
        guard ["turn/start", "turn/end", "step/start", "user/message", "assistant/message", "tool/call", "tool/result"].contains(kind)
        else { return }
        let envelope = try? decoder.decode(Envelope.self, from: data)
        let payload = envelope?.data
        let step = Step(payload?.turn, payload?.step)
        switch kind {
        case "turn/start":
            activeTurn = payload?.turn
            if let turn = activeTurn { turnStarts[turn] = validTime(envelope?.time) }
        case "turn/end":
            guard let turn = payload?.turn else { return }
            for index in callsByTurn[turn] ?? [] {
                calls[index].turnStatus = LocalCallPart.status(payload?.reason?.kind)
                if let end = validTime(envelope?.time), end >= calls[index].completed { calls[index].turnEnd = end }
            }
            activeTurn = nil
        case "step/start":
            activeTurn = payload?.turn
            if let step, let time = validTime(envelope?.time) { starts[step] = time }
        case "user/message":
            guard let payload, payload.source?.kind == "user" || payload.source == nil, let turn = payload.turn ?? activeTurn,
                  let lookup, let target = lookup.target, target.kind != .tool,
                  LocalUsageSession.digest(String(turn)) == lookup.turnID else { return }
            lookup.readUser(data, client: client)
        case "assistant/message":
            let entry = try decoder.decode(LocalModelUsageReader.DSHEntry.self, from: data)
            guard var call = entry.call(started: step.flatMap { starts[$0] }) else { return }
            if let turn = entry.data?.turn {
                callsByTurn[turn, default: []].append(calls.count)
                if let start = turnStarts[turn], start <= call.completed { call.turnStart = start }
            }
            if let step { steps[step] = calls.count }
            addBlocks(to: &call, blocks: payload?.message?.blocks ?? [], data: data)
            calls.append(call)
        case "tool/call":
            guard let step, let index = steps[step], let id = payload?.callId, !id.isEmpty else { return }
            let key = LocalUsageSession.digest(id)
            let time = validTime(envelope?.time)
            if time != nil { startedTools.insert(key) }
            let start = time ?? calls[index].completed
            if let existing = tools[key], existing.call == index {
                calls[index].parts[existing.part].start = start
            } else {
                tools[key] = (index, calls[index].parts.count)
                calls[index].parts.append(.init(id: key, kind: .tool, name: LocalCallPart.tool(payload?.name),
                                                start: start, status: .unknown))
            }
            if let lookup, lookup.selectsTool(calls[index], key), lookup.content.input.isEmpty {
                lookup.readArguments(data)
            }
        case "tool/result":
            guard let message = payload?.message else { return }
            let nested = message.blocks.first { $0.type == "tool-result" }
            guard let id = message.toolCallId ?? message.source?.callId ?? nested?.toolCallId else { return }
            finishTool(id: id, step: step, start: nil, end: envelope?.time, error: message.isError ?? nested?.isError,
                       data: data)
        default: break
        }
    }

    private mutating func consumePI(_ kind: String, _ data: Data) throws {
        let entry = try decoder.decode(LocalModelUsageReader.PIEntry.self, from: data)
        let role = kind == "message" ? entry.message?.role : nil
        let user = role == "user" ? entry.id : entry.parentId.flatMap { userByEntry[$0] }
        if let entryID = entry.id, let user { userByEntry[entryID] = user }
        switch role {
        case "user":
            if let lookup, let target = lookup.target, target.kind != .tool,
               let user, LocalUsageSession.digest(user) == lookup.turnID {
                lookup.readUser(data, client: client)
            }
        case "assistant":
            guard var call = entry.call(turn: user) else { return }
            if entry.message?.stopReason == "stop" { call.turnStatus = .completed }
            let blocks = try? decoder.decode(Envelope.self, from: data).message?.blocks
            addBlocks(to: &call, blocks: blocks ?? [], data: data)
            calls.append(call)
        case "toolResult":
            guard let message = try? decoder.decode(Envelope.self, from: data).message,
                  let id = message.toolCallId else { return }
            if let user, let owner = tools[LocalUsageSession.digest(id)],
               calls[owner.call].turn != LocalUsageSession.digest(user) { return }
            finishTool(id: id, step: nil, start: entry.startTime, end: entry.eventTime,
                       error: message.isError, data: data)
        default: break
        }
    }

    private mutating func addBlocks(to call: inout LocalModelCall, blocks: [Block], data: Data) {
        for (index, block) in blocks.enumerated() {
            let item: LocalCallPart
            switch block.type {
            case "thinking", "reasoning", "text":
                let kind: ReplyTraceNodeKind = block.type == "text" ? .message : .reasoning
                item = .init(id: "block-\(index)", kind: kind, name: kind.title, start: call.completed, status: .completed)
            case "tool-call", "toolCall":
                guard let id = block.id, !id.isEmpty else { continue }
                let key = LocalUsageSession.digest(id)
                if tools[key]?.call == calls.count { continue }
                startedTools.remove(key)
                tools[key] = (calls.count, call.parts.count)
                item = .init(id: key, kind: .tool, name: LocalCallPart.tool(block.name),
                             start: call.completed, status: .unknown)
            default: continue
            }
            call.parts.append(item)
        }
        if let lookup, lookup.target?.responseID == call.id, lookup.turnID == call.turn,
           lookup.provider == call.service.usageProvider {
            lookup.readAssistant(data, client: client)
        }
    }

    private mutating func finishTool(id: String, step: Step?, start: Int64?, end: Int64?, error: Bool?, data: Data) {
        let key = LocalUsageSession.digest(id)
        guard let ref = tools[key] else { return }
        if let step, steps[step] != ref.call { return }
        var item = calls[ref.call].parts[ref.part]
        item.status = error == nil ? .unknown : error == true ? .failed : .completed
        let start = validTime(start)
        if let start { item.start = start }
        if let end = validTime(end), end >= item.start {
            if start == nil && !startedTools.contains(key) { item.start = end }
            else { item.end = end }
        }
        calls[ref.call].parts[ref.part] = item
        if let lookup, lookup.selectsTool(calls[ref.call], key) {
            lookup.readToolOutput(data, client: client, key: key)
        }
    }

    private func validTime(_ time: Int64?) -> Int64? {
        time.flatMap { (1_000_000_000_000...9_999_999_999_999).contains($0) ? $0 : nil }
    }
}

// Only the selected reply's inspector reaches these functions. Ignore images,
// signatures, unrelated fields and referenced resources.
private extension LocalTraceLookup {
    typealias Object = [String: Any]

    func selectsTool(_ call: LocalModelCall, _ key: String) -> Bool {
        target?.kind == .tool && target?.sourceItemID == key && target?.responseID == call.id
            && turnID == call.turn && provider == call.service.usageProvider
    }

    func object(_ data: Data, client: LocalUsageSession.Client) -> Object? {
        guard let entry = try? JSONSerialization.jsonObject(with: data) as? Object else { return nil }
        return client == .pi ? entry : entry["data"] as? Object
    }

    func readUser(_ data: Data, client: LocalUsageSession.Client) {
        let payload = object(data, client: client)
        let user = client == .pi ? payload?["message"] as? Object : payload
        appendText(user?["content"], title: "用户输入", input: true)
    }

    func readAssistant(_ data: Data, client: LocalUsageSession.Client) {
        guard let target, let message = object(data, client: client)?["message"] as? Object else { return }
        if target.kind == .usage {
            content.found = true
            append(message["content"] as? String, title: "模型输出")
        }
        for (index, block) in (message["content"] as? [Object] ?? []).enumerated() {
            if target.kind == .tool {
                if let id = block["id"] as? String, LocalUsageSession.digest(id) == target.sourceItemID {
                    appendArguments(block["arguments"])
                }
            } else if target.kind == .usage || target.sourceItemID == "block-\(index)" {
                content.found = true
                switch block["type"] as? String {
                case "thinking", "reasoning": append((block["thinking"] ?? block["text"]) as? String, title: "推理")
                case "text": append(block["text"] as? String, title: "模型输出")
                default: break
                }
            }
        }
    }

    func readArguments(_ data: Data) {
        appendArguments(object(data, client: .dsh)?["arguments"])
    }

    func appendArguments(_ value: Any?) {
        content.found = true
        if let text = value as? String { append(text, title: "工具输入", input: true) }
        else if let value, JSONSerialization.isValidJSONObject(value),
                let bytes = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .prettyPrinted]) {
            append(String(data: bytes, encoding: .utf8), title: "工具输入", input: true)
        }
    }

    func readToolOutput(_ data: Data, client: LocalUsageSession.Client, key: String) {
        guard let message = object(data, client: client)?["message"] as? Object else { return }
        content.found = true
        let body = message["content"]
        if message["role"] as? String == "user" {
            for block in body as? [Object] ?? [] where block["type"] as? String == "tool-result" {
                guard let id = block["toolCallId"] as? String, LocalUsageSession.digest(id) == key else { continue }
                appendText(block["content"], title: "工具输出", input: false)
            }
        } else {
            appendText(body, title: "工具输出", input: false)
        }
    }

    func appendText(_ value: Any?, title: String, input: Bool) {
        if let text = value as? String { append(text, title: title, input: input) }
        for item in value as? [Object] ?? [] where item["type"] as? String == "text" {
            append(item["text"] as? String, title: title, input: input)
        }
    }
}

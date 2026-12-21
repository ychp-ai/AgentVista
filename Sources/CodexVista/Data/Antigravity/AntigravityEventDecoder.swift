import Foundation

struct AntigravityToolCall: Equatable, Sendable {
    let name: String
    /// Paths are transient input to workspace resolution; never persist or log them.
    let paths: [AntigravityToolPath]
    let skillName: String?
}

struct AntigravityToolPath: Equatable, Sendable {
    let value: String
    let isDirectory: Bool
}

struct AntigravityEvent: Sendable {
    let type: String
    let stepIndex: Int64
    let observedAtMilliseconds: Int64
    let status: String?
    let model: String?
    let usage: TokenUsageDelta?
    let toolCalls: [AntigravityToolCall]
    let hasToolCalls: Bool
}

struct AntigravityEventDecoder: Sendable {
    func decode(line: Data) throws -> AntigravityEvent? {
        let decoder = JSONDecoder()
        let header = try decoder.decode(Header.self, from: line)
        guard ["USER_INPUT", "PLANNER_RESPONSE", "GENERIC"].contains(header.type) else { return nil }
        let raw = try decoder.decode(RawEvent.self, from: line)
        guard raw.stepIndex >= 0, let time = Self.milliseconds(raw.createdAt) else {
            throw AntigravityDecodingError.invalidMetadata
        }
        let calls = (raw.toolCalls ?? []).compactMap { call -> AntigravityToolCall? in
            guard let name = Self.safeIdentifier(call.name) else { return nil }
            let paths = call.paths.filter { path in
                path.value.hasPrefix("/") && path.value.utf8.count <= 4_096 && !path.value.contains("\0")
            }
            let skill = name == "read_file" ? paths.compactMap { Self.skillName($0.value) }.first : nil
            return AntigravityToolCall(name: name, paths: paths, skillName: skill)
        }
        let usage: TokenUsageDelta?
        if raw.type == "PLANNER_RESPONSE",
           raw.inputTokens != nil || raw.cacheReadTokens != nil || raw.outputTokens != nil {
            let input = max(raw.inputTokens ?? 0, 0)
            let cached = max(raw.cacheReadTokens ?? 0, 0)
            let output = max(raw.outputTokens ?? 0, 0)
            let reasoning = min(max(raw.thinkingTokens ?? 0, 0), output)
            let (_, overflow1) = input.addingReportingOverflow(cached)
            let (inputs, _) = input.addingReportingOverflow(cached)
            let (_, overflow2) = inputs.addingReportingOverflow(output)
            guard !overflow1, !overflow2 else { throw AntigravityDecodingError.invalidMetadata }
            usage = TokenUsageDelta(uncachedInput: input, cachedInput: cached,
                                    visibleOutput: output - reasoning, reasoning: reasoning)
        } else {
            usage = nil
        }
        return AntigravityEvent(type: raw.type, stepIndex: raw.stepIndex, observedAtMilliseconds: time,
                                status: raw.status, model: raw.model.flatMap(Self.safeIdentifier),
                                usage: usage, toolCalls: calls, hasToolCalls: !(raw.toolCalls ?? []).isEmpty)
    }

    private static func milliseconds(_ value: String) -> Int64? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var date = formatter.date(from: value)
        if date == nil {
            formatter.formatOptions = [.withInternetDateTime]
            date = formatter.date(from: value)
        }
        guard let date else { return nil }
        let number = date.timeIntervalSince1970 * 1_000
        guard number.isFinite, number >= Double(Int64.min), number < Double(Int64.max) else { return nil }
        return Int64(number.rounded())
    }

    private static func safeIdentifier(_ value: String?) -> String? {
        guard let value, !value.isEmpty, value.utf8.count <= 120,
              !value.hasPrefix("/"), !value.lowercased().hasPrefix("file:"),
              !value.contains("://"),
              !value.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
              !(value.utf8.count >= 3 && value.utf8.dropFirst().prefix(2).elementsEqual([58, 47])),
              value.utf8.allSatisfy({ byte in
                  (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) ||
                  [45, 46, 47, 58, 95].contains(byte)
              }) else { return nil }
        return value
    }

    private static func skillName(_ path: String) -> String? {
        let components = URL(fileURLWithPath: path).standardizedFileURL.pathComponents
        guard components.count >= 3, components.last == "SKILL.md",
              components[components.count - 3] == "skills" else { return nil }
        return safeIdentifier(components[components.count - 2])
    }
}

private struct Header: Decodable { let type: String }

private struct RawEvent: Decodable {
    let type: String
    let stepIndex: Int64
    let createdAt: String
    let status: String?
    let model: String?
    let inputTokens: Int64?
    let cacheReadTokens: Int64?
    let outputTokens: Int64?
    let thinkingTokens: Int64?
    let toolCalls: [RawToolCall]?

    enum CodingKeys: String, CodingKey {
        case type, status, model
        case stepIndex = "step_index", createdAt = "created_at"
        case inputTokens = "input_tokens", cacheReadTokens = "cache_read_tokens"
        case outputTokens = "output_tokens", thinkingTokens = "thinking_tokens", toolCalls = "tool_calls"
    }
}

private struct RawToolCall: Decodable {
    let name: String?
    let paths: [AntigravityToolPath]

    enum CodingKeys: String, CodingKey { case name, args }
    enum PathKeys: String, CodingKey { case path = "Path", directoryPath = "DirectoryPath", searchPath = "SearchPath" }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try? container.decode(String.self, forKey: .name)
        let pathTools: Set<String> = ["read_file", "write_file", "list_dir", "find_by_name", "grep_search",
                                      "view_file", "view_file_outline", "replace_file_content", "multi_replace_file_content"]
        if let name, pathTools.contains(name),
           let arguments = try? container.nestedContainer(keyedBy: PathKeys.self, forKey: .args) {
            paths = [
                (try? arguments.decode(String.self, forKey: .path)).map { AntigravityToolPath(value: $0, isDirectory: false) },
                (try? arguments.decode(String.self, forKey: .directoryPath)).map { AntigravityToolPath(value: $0, isDirectory: true) },
                (try? arguments.decode(String.self, forKey: .searchPath)).map { AntigravityToolPath(value: $0, isDirectory: true) }
            ].compactMap { $0 }
        } else {
            paths = []
        }
    }
}

enum AntigravityDecodingError: Error { case invalidMetadata }

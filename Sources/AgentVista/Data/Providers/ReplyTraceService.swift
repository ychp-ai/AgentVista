import Foundation

enum ReplyTraceError: Error, LocalizedError {
    case missingSource, unreadableSource

    var errorDescription: String? {
        switch self {
        case .missingSource: "找不到这次回复的本地记录。记录可能已移动或删除。"
        case .unreadableSource: "无法读取本地调用记录，请检查数据目录后重试。"
        }
    }
}

protocol ReplyTraceReading: Sendable {
    func load(reply: ProjectReplyUsage, threadID: String) throws -> ReplyTrace
    func loadContent(node: ReplyTraceNode) throws -> ReplyTraceNodeContent
}

actor ReplyTraceService {
    static let shared = ReplyTraceService()
    private let codex: CodexReplyTraceReader
    private let localModels: LocalModelReplyTraceReader
    private let antigravity: AntigravityReplyTraceReader

    init(rootURL: URL = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".codex"),
         antigravityRoots: AntigravitySourceRoots = AntigravitySourceRoots(),
         modelUsageHome: URL? = nil) {
        localModels = LocalModelReplyTraceReader(home: modelUsageHome ?? rootURL.deletingLastPathComponent())
        codex = CodexReplyTraceReader(rootURL: rootURL)
        antigravity = AntigravityReplyTraceReader(roots: antigravityRoots)
    }

    func load(reply: ProjectReplyUsage) throws -> ReplyTrace {
        guard let threadID = reply.traceThreadID else { throw ReplyTraceError.missingSource }
        return try reader(for: threadID).load(reply: reply, threadID: threadID)
    }

    func loadContent(node: ReplyTraceNode) throws -> ReplyTraceNodeContent {
        try Task.checkCancellation()
        return try reader(for: node.threadID).loadContent(node: node)
    }

    private func reader(for threadID: String) -> any ReplyTraceReading {
        switch UsageProvider(threadID: threadID) {
        case .codex: codex
        case .antigravity: antigravity
        case .glm, .deepSeek: localModels
        }
    }
}

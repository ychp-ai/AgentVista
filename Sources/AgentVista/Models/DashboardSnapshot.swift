import Foundation

struct OutputTokenRate: Equatable, Sendable {
    let outputTokens: Int64
    let durationMilliseconds: Int64
    let measuredAt: Date

    var tokensPerSecond: Double? {
        Self.average(outputTokens: outputTokens, durationMilliseconds: durationMilliseconds)
    }

    static func average(outputTokens: Int64, durationMilliseconds: Int64) -> Double? {
        guard outputTokens >= 0, durationMilliseconds > 0 else { return nil }
        return Double(outputTokens) / (Double(durationMilliseconds) / 1_000)
    }
}

struct ProviderUsageSummary: Sendable {
    let provider: UsageProvider
    let todayTokens: Int
    let sevenDayTokens: Int
    let thirtyDayTokens: Int
    let subscriptionCycleTokens: Int?
    let allTimeTokens: Int
    let estimatedCostUSD: Double
    let referencePricedModelCount: Int
}

struct DashboardSnapshot: Sendable {
    let cacheContext: DashboardCacheContext?
    let channel: UsageChannel
    let planName: String
    let updatedText: String
    let periods: [PeriodUsage]
    let subscriptionCycle: SubscriptionCycle?
    private(set) var deepSeekBalance: DeepSeekBalance?
    private(set) var quotas: [QuotaSnapshot]
    private(set) var antigravityPlanInference: AntigravityPlanInference?
    let quotaHistory: QuotaHistorySnapshot
    let rollingSevenDayQuotaConsumption: QuotaConsumption
    let outputTokenRate: OutputTokenRate?
    let models: [ModelUsage]
    let dailyUsage: [DailyUsage]
    let subscriptionCycleUsage: [DailyUsage]
    let activityRankings: ActivityRankingSnapshot
    let workspaceUsage: WorkspaceUsageSnapshot
    let modelUsage: ModelUsageSnapshot
    let issues: [DashboardIssue]
    let providerUsage: [ProviderUsageSummary]

    init(
        planName: String,
        updatedText: String,
        periods: [PeriodUsage],
        subscriptionCycle: SubscriptionCycle? = nil,
        quotas: [QuotaSnapshot],
        deepSeekBalance: DeepSeekBalance? = nil,
        quotaHistory: QuotaHistorySnapshot = .empty,
        rollingSevenDayQuotaConsumption: QuotaConsumption = .init(),
        outputTokenRate: OutputTokenRate? = nil,
        models: [ModelUsage],
        dailyUsage: [DailyUsage],
        subscriptionCycleUsage: [DailyUsage] = [],
        activityRankings: ActivityRankingSnapshot = .empty,
        workspaceUsage: WorkspaceUsageSnapshot = .empty,
        modelUsage: ModelUsageSnapshot = .empty,
        issues: [DashboardIssue] = [],
        providerUsage: [ProviderUsageSummary] = [],
        channel: UsageChannel = .all,
        antigravityPlanInference: AntigravityPlanInference? = nil,
        cacheContext: DashboardCacheContext? = nil
    ) {
        self.cacheContext = cacheContext
        self.planName = planName
        self.updatedText = updatedText
        self.periods = periods
        self.subscriptionCycle = subscriptionCycle
        self.quotas = quotas
        self.deepSeekBalance = deepSeekBalance
        self.antigravityPlanInference = antigravityPlanInference
        self.quotaHistory = quotaHistory
        self.rollingSevenDayQuotaConsumption = rollingSevenDayQuotaConsumption
        self.outputTokenRate = outputTokenRate
        self.models = models
        self.dailyUsage = dailyUsage
        self.subscriptionCycleUsage = subscriptionCycleUsage
        self.activityRankings = activityRankings
        self.workspaceUsage = workspaceUsage
        self.modelUsage = modelUsage
        self.issues = issues
        self.providerUsage = providerUsage
        self.channel = channel
    }

    var todayTokens: Int { period(id: "today").total }
    var todayQuotaConsumption: QuotaConsumption { period(id: "today").quotaConsumption }
    var sevenDayTokens: Int { period(id: "sevenDays").total }
    var thirtyDayTokens: Int { period(id: "thirtyDays").total }
    var totalTokens: Int { period(id: "allTime").total }

    var fiveHourQuota: QuotaSnapshot? {
        visibleQuotas.first { $0.window == .fiveHour }
    }

    var weeklyQuota: QuotaSnapshot? {
        visibleQuotas.first { $0.window == .weekly }
    }

    /// Only live windows and the CLI plan hint expire. Historical observations
    /// remain valid at their original observation times.
    func displayed(at date: Date) -> Self {
        var value = self
        if deepSeekBalance?.isCurrent(at: date) == false { value.deepSeekBalance = nil }
        if quotas.contains(where: { !$0.isCurrent(at: date) }) {
            value.quotas = quotas.filter { $0.isCurrent(at: date) }
        }
        if antigravityPlanInference?.isCurrent(at: date) == false { value.antigravityPlanInference = nil }
        return value
    }

    var visibleQuotas: [QuotaSnapshot] {
        quotas.filter { $0.window != nil }.sorted {
            let leftWindow = $0.window?.sortRank ?? Int.max
            let rightWindow = $1.window?.sortRank ?? Int.max
            if leftWindow != rightWindow { return leftWindow < rightWindow }
            if $0.provider != $1.provider { return $0.provider.sortRank < $1.provider.sortRank }
            return $0.id < $1.id
        }
    }

    func visibleQuotas(in scope: QuotaDisplayScope) -> [QuotaSnapshot] {
        visibleQuotas.filter { scope.includes($0) }
    }

    var menuBarQuotaLabel: String {
        menuBarLabel(configuration: .standard)
    }

    func menuBarLabel(configuration: MenuBarLabelConfiguration) -> String {
        guard configuration.showsLivePreview else { return "AgentVista" }
        var components = visibleQuotas(in: configuration.quotaScope)
            .map { $0.label(for: configuration.quotaDisplay) }
        if configuration.quotaScope[.deepSeekBalance], let deepSeekBalance {
            components.append("DeepSeek \(deepSeekBalance.formatted)")
        }
        return components.isEmpty ? "AgentVista" : components.joined(separator: " · ")
    }

    var breakdown: TokenBreakdown {
        let today = period(id: "today")
        return TokenBreakdown(
            input: today.uncachedInput,
            cachedInput: today.cachedInput,
            output: today.visibleOutput,
            reasoning: today.reasoning
        )
    }

    static let unknownCodexPlan = "未检测到套餐"

    static func empty(updatedText: String) -> DashboardSnapshot {
        DashboardSnapshot(
            planName: unknownCodexPlan,
            updatedText: updatedText,
            periods: [
                zeroPeriod(id: "today", title: "今日"),
                zeroPeriod(id: "sevenDays", title: "7 日"),
                zeroPeriod(id: "thirtyDays", title: "30 日"),
                zeroPeriod(id: "allTime", title: "累计")
            ],
            quotas: [],
            models: [],
            dailyUsage: []
        )
    }

    private func period(id: String) -> PeriodUsage {
        periods.first { $0.id == id } ?? Self.zeroPeriod(id: id, title: "")
    }

    private static func zeroPeriod(id: String, title: String) -> PeriodUsage {
        PeriodUsage(
            id: id, title: title, total: 0, uncachedInput: 0,
            cachedInput: 0, output: 0, reasoning: 0
        )
    }

}

enum ActivityRange: String, CaseIterable, Identifiable, Sendable {
    case today = "今日"
    case sevenDays = "7 日"
    case thirtyDays = "30 日"
    case allTime = "累计"

    static let defaultRange: ActivityRange = .sevenDays

    var id: Self { self }
}

struct ActivityRankingDetail: Identifiable, Equatable, Sendable {
    let name: String
    let count: Int

    var id: String { name }
}

struct ActivityRankingEntry: Identifiable, Equatable, Sendable {
    let name: String
    let count: Int
    let details: [ActivityRankingDetail]

    init(name: String, count: Int, details: [ActivityRankingDetail] = []) {
        self.name = name
        self.count = count
        self.details = details
    }

    var id: String { name }
}

struct ActivityRanking: Equatable, Sendable {
    let skills: [ActivityRankingEntry]
    let tools: [ActivityRankingEntry]

    static let empty = ActivityRanking(skills: [], tools: [])
}

struct ActivityRankingSnapshot: Equatable, Sendable {
    let today: ActivityRanking
    let sevenDays: ActivityRanking
    let thirtyDays: ActivityRanking
    let allTime: ActivityRanking

    static let empty = ActivityRankingSnapshot(
        today: .empty,
        sevenDays: .empty,
        thirtyDays: .empty,
        allTime: .empty
    )

    func ranking(for range: ActivityRange) -> ActivityRanking {
        switch range {
        case .today: today
        case .sevenDays: sevenDays
        case .thirtyDays: thirtyDays
        case .allTime: allTime
        }
    }
}

struct WorkspaceUsageEntry: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let rootCount: Int
    let isInferred: Bool
    let tokens: Int
    let share: Double
    let projects: [WorkspaceProjectUsageEntry]
    let conversations: [ProjectConversationUsage]
    let dailyUsage: [ProjectDailyUsage]
    var configuredDirectories: [WorkspaceDirectory] = []
    var subagents: [ProjectConversationUsage] {
        conversations.flatMap(\.subagents)
    }

    var directories: [WorkspaceDirectory] {
        if !configuredDirectories.isEmpty { return configuredDirectories }
        return projects.map { WorkspaceDirectory(id: $0.id, name: $0.name) }
    }

    var visibleConversations: [ProjectConversationUsage] {
        conversations.filter(\.isIncludedInTaskMetrics)
    }

    var visibleReplyCount: Int {
        visibleConversations.reduce(0) { $0 + $1.replies.count }
    }

    var aiWorktimeMilliseconds: Int64 {
        visibleConversations.reduce(into: Int64(0)) { total, conversation in
            total = Self.saturatingAdd(total, conversation.aiWorktimeMilliseconds)
        }
    }

    var lastVisibleActivityAtMilliseconds: Int64? {
        visibleConversations.compactMap(\.lastMessageAtMilliseconds).max()
    }

    private static func saturatingAdd(_ left: Int64, _ right: Int64) -> Int64 {
        let (result, overflow) = left.addingReportingOverflow(right)
        return overflow ? Int64.max : result
    }
}

struct WorkspaceProjectUsageEntry: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let tokens: Int
    let share: Double
    let conversationCount: Int
    let replyCount: Int
    let lastActivityAtMilliseconds: Int64?
}

struct ProjectDailyUsage: Identifiable, Equatable, Sendable {
    let dayStartMilliseconds: Int64
    let tokens: Int

    var id: Int64 { dayStartMilliseconds }
}

struct ProjectConversationUsage: Identifiable, Equatable, Sendable {
    let shortThreadID: String
    let displayTitle: String?
    let tokens: Int
    let lastMessageAtMilliseconds: Int64?
    let replies: [ProjectReplyUsage]
    let unattributedTokens: Int
    let subagents: [ProjectConversationUsage]
    let sourceKind: UsageSourceKind

    init(
        shortThreadID: String,
        displayTitle: String?,
        tokens: Int,
        lastMessageAtMilliseconds: Int64?,
        replies: [ProjectReplyUsage] = [],
        unattributedTokens: Int = 0,
        subagents: [ProjectConversationUsage] = [],
        sourceKind: UsageSourceKind = .unknown
    ) {
        self.shortThreadID = shortThreadID
        self.displayTitle = displayTitle
        self.tokens = tokens
        self.lastMessageAtMilliseconds = lastMessageAtMilliseconds
        self.replies = replies
        self.unattributedTokens = unattributedTokens
        self.subagents = subagents
        self.sourceKind = sourceKind
    }

    var id: String { shortThreadID }

    var sourceLabel: String {
        switch sourceKind {
        case .glmZCode: "ZCode · GLM"
        case .glmDSH: "DSH · GLM"
        case .glmPI: "PI · GLM"
        case .deepSeekCLI: "DeepSeek CLI"
        case .deepSeekPI: "PI · DeepSeek"
        case .antigravityOrca: "Orca · AGY"
        case .antigravityIDE, .antigravityCLI: "AGY"
        case .cli, .desktop, .unknown: "Codex"
        }
    }

    var modelCalls: [ProjectReplyActivityCall] {
        Self.mergedCalls(replies.flatMap(\.modelCalls))
            .sorted {
                $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
    }

    var skillCalls: [ProjectReplyActivityCall] {
        Self.mergedCalls(replies.flatMap(\.skillCalls))
    }

    var toolCalls: [ProjectReplyActivityCall] {
        Self.mergedCalls(replies.flatMap(\.toolCalls))
    }

    var estimatedCostBreakdown: ModelCostBreakdown? {
        var total = ModelCostBreakdown()
        var hasPricedUsage = false

        for reply in replies {
            guard let breakdown = reply.estimatedCostBreakdown else { continue }
            total.add(breakdown)
            hasPricedUsage = true
        }

        return hasPricedUsage ? total : nil
    }

    var estimatedCostUSD: Double? {
        estimatedCostBreakdown?.totalUSD
    }

    var aiWorktimeMilliseconds: Int64 {
        replies.reduce(into: Int64(0)) { total, reply in
            let (result, overflow) = total.addingReportingOverflow(
                reply.aiWorktimeMilliseconds
            )
            total = overflow ? Int64.max : result
        }
    }

    var averageOutputTokensPerSecond: Double? {
        guard unattributedTokens == 0,
              replies.allSatisfy({ $0.totalTokens == 0 || $0.aiWorktimeMilliseconds > 0 })
        else { return nil }
        var outputTokens: Int64 = 0
        for reply in replies {
            let (sum, overflow) = outputTokens.addingReportingOverflow(reply.outputTokens)
            guard !overflow else { return nil }
            outputTokens = sum
        }
        return OutputTokenRate.average(
            outputTokens: outputTokens, durationMilliseconds: aiWorktimeMilliseconds
        )
    }

    var unpricedModelCount: Int {
        modelCalls.count { ModelPricingCatalog.rule(for: $0.name) == nil }
    }

    var referencePricedModelCount: Int {
        modelCalls.count { ModelPricingCatalog.usesReferencePricing(for: $0.name) }
    }

    var isIncludedInTaskMetrics: Bool {
        Self.isIncludedInTaskMetrics(displayTitle: displayTitle)
    }

    static func isIncludedInTaskMetrics(displayTitle: String?) -> Bool {
        let normalizedTitle = displayTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        return normalizedTitle != "命令权限检查"
    }

    private static func mergedCalls(
        _ calls: [ProjectReplyActivityCall]
    ) -> [ProjectReplyActivityCall] {
        Dictionary(grouping: calls, by: \.name)
            .map { name, calls in
                ProjectReplyActivityCall(
                    name: name,
                    count: calls.reduce(0) { $0 + $1.count }
                )
            }
            .sorted { left, right in
                if left.count != right.count { return left.count > right.count }
                return left.name.localizedCaseInsensitiveCompare(right.name) == .orderedAscending
            }
    }
}

enum ProjectReplyUsageStatus: String, Equatable, Sendable {
    case completed
    case interrupted
    case rolledBack
    case inProgress
    case unknown
}

struct ProjectReplyUsage: Identifiable, Equatable, Sendable {
    let id: String
    let status: ProjectReplyUsageStatus
    let modelCalls: [ProjectReplyActivityCall]
    let uncachedInputTokens: Int
    let cachedInputTokens: Int
    let visibleOutputTokens: Int
    let reasoningTokens: Int
    let totalTokens: Int
    let estimatedCostBreakdown: ModelCostBreakdown?
    let unpricedModelCount: Int
    let referencePricedModelCount: Int
    let startedAtMilliseconds: Int64?
    let endedAtMilliseconds: Int64?
    let aiWorktimeMilliseconds: Int64
    let lastUsageAtMilliseconds: Int64
    let skillCalls: [ProjectReplyActivityCall]
    let toolCalls: [ProjectReplyActivityCall]

    /// Distinct visible child threads contributing usage to this reply, including nested agents.
    var subagentCount: Int = 0

    /// In-memory source identity for on-demand trace loading; never persisted separately.
    var traceThreadID: String? = nil

    var model: String {
        modelCalls.map { "\($0.name) ×\($0.count)" }.joined(separator: " · ")
    }

    var estimatedCostUSD: Double? {
        estimatedCostBreakdown?.totalUSD
    }

    var displayAtMilliseconds: Int64 {
        endedAtMilliseconds ?? lastUsageAtMilliseconds
    }

    var durationMilliseconds: Int64? {
        guard let startedAtMilliseconds, let endedAtMilliseconds else { return nil }
        return max(0, endedAtMilliseconds - startedAtMilliseconds)
    }

    /// These stored categories are disjoint; together they include reasoning exactly once.
    var outputTokens: Int64 {
        Int64(visibleOutputTokens) + Int64(reasoningTokens)
    }

    var averageOutputTokensPerSecond: Double? {
        OutputTokenRate.average(
            outputTokens: outputTokens, durationMilliseconds: aiWorktimeMilliseconds
        )
    }

    var skillCallCount: Int {
        skillCalls.reduce(0) { $0 + $1.count }
    }

    var toolCallCount: Int {
        toolCalls.reduce(0) { $0 + $1.count }
    }
}

struct ProjectReplyActivityCall: Identifiable, Equatable, Sendable {
    let name: String
    let count: Int

    var id: String { name }
}

enum ProjectConversationSortOrder: String, CaseIterable, Identifiable, Sendable {
    case recent = "最近消息"
    case usage = "用量"

    static let defaultOrder: ProjectConversationSortOrder = .recent

    var id: Self { self }

    func sorted(_ conversations: [ProjectConversationUsage]) -> [ProjectConversationUsage] {
        conversations.sorted { left, right in
            switch self {
            case .recent:
                let leftTime = left.lastMessageAtMilliseconds ?? Int64.min
                let rightTime = right.lastMessageAtMilliseconds ?? Int64.min
                if leftTime != rightTime { return leftTime > rightTime }
                if left.tokens != right.tokens { return left.tokens > right.tokens }
            case .usage:
                if left.tokens != right.tokens { return left.tokens > right.tokens }
                let leftTime = left.lastMessageAtMilliseconds ?? Int64.min
                let rightTime = right.lastMessageAtMilliseconds ?? Int64.min
                if leftTime != rightTime { return leftTime > rightTime }
            }
            return left.shortThreadID < right.shortThreadID
        }
    }
}

struct WorkspaceUsageRanking: Equatable, Sendable {
    let entries: [WorkspaceUsageEntry]
    let totalTokens: Int
    let workspaceCount: Int
    let projectCount: Int

    static let empty = WorkspaceUsageRanking(
        entries: [],
        totalTokens: 0,
        workspaceCount: 0,
        projectCount: 0
    )

    var totalAIWorktimeMilliseconds: Int64 {
        entries.reduce(into: Int64(0)) { total, entry in
            let (result, overflow) = total.addingReportingOverflow(
                entry.aiWorktimeMilliseconds
            )
            total = overflow ? Int64.max : result
        }
    }

    var todayTasks: [TodayTaskUsageEntry] {
        entries.flatMap { workspace in
            workspace.visibleConversations.map { conversation in
                TodayTaskUsageEntry(workspace: workspace, conversation: conversation)
            }
        }
        .sorted { left, right in
            if left.status.sortPriority != right.status.sortPriority {
                return left.status.sortPriority < right.status.sortPriority
            }
            if left.lastUpdatedAtMilliseconds != right.lastUpdatedAtMilliseconds {
                return left.lastUpdatedAtMilliseconds > right.lastUpdatedAtMilliseconds
            }
            if left.title != right.title {
                return left.title.localizedCaseInsensitiveCompare(right.title) == .orderedAscending
            }
            return left.id < right.id
        }
    }
}

struct TodayTaskUsageEntry: Identifiable, Equatable, Sendable {
    let workspace: WorkspaceUsageEntry
    let conversation: ProjectConversationUsage

    var id: String { "\(workspace.id)::\(conversation.id)" }

    var title: String {
        conversation.displayTitle ?? conversation.shortThreadID
    }

    var status: ProjectReplyUsageStatus {
        if conversation.replies.contains(where: { $0.status == .inProgress }) {
            return .inProgress
        }
        return conversation.replies.max {
            if $0.displayAtMilliseconds != $1.displayAtMilliseconds {
                return $0.displayAtMilliseconds < $1.displayAtMilliseconds
            }
            return $0.id > $1.id
        }?.status ?? .unknown
    }

    var lastUpdatedAtMilliseconds: Int64 {
        max(
            conversation.lastMessageAtMilliseconds ?? Int64.min,
            conversation.replies.map(\.displayAtMilliseconds).max() ?? Int64.min
        )
    }

    var tokenBreakdown: TokenBreakdown {
        conversation.replies.reduce(
            into: TokenBreakdown(input: 0, cachedInput: 0, output: 0, reasoning: 0)
        ) { result, reply in
            result = TokenBreakdown(
                input: result.input + reply.uncachedInputTokens,
                cachedInput: result.cachedInput + reply.cachedInputTokens,
                output: result.output + reply.visibleOutputTokens,
                reasoning: result.reasoning + reply.reasoningTokens
            )
        }
    }

    var unattributedTokens: Int {
        max(0, conversation.tokens - tokenBreakdown.total)
    }

    var aiWorktimeMilliseconds: Int64 {
        conversation.aiWorktimeMilliseconds
    }
}

private extension ProjectReplyUsageStatus {
    var sortPriority: Int {
        switch self {
        case .inProgress: 0
        case .completed: 1
        case .interrupted: 2
        case .rolledBack: 3
        case .unknown: 4
        }
    }
}

struct WorkspaceUsageSnapshot: Equatable, Sendable {
    let today: WorkspaceUsageRanking
    let sevenDays: WorkspaceUsageRanking
    let thirtyDays: WorkspaceUsageRanking
    let allTime: WorkspaceUsageRanking

    static let empty = WorkspaceUsageSnapshot(
        today: .empty,
        sevenDays: .empty,
        thirtyDays: .empty,
        allTime: .empty
    )

    func ranking(for range: ActivityRange) -> WorkspaceUsageRanking {
        switch range {
        case .today: today
        case .sevenDays: sevenDays
        case .thirtyDays: thirtyDays
        case .allTime: allTime
        }
    }
}

enum DashboardIssue: Hashable, Sendable {
    case expiredQuota(id: String)
    case invalidQuota(id: String)
}

enum TrendRange: String, CaseIterable, Identifiable, Sendable {
    case sevenDays = "7 天"
    case thirtyDays = "30 天"
    case subscriptionCycles = "周期"

    static let defaultRange: TrendRange = .sevenDays

    var id: Self { self }

    var showsXAxis: Bool {
        self == .sevenDays
    }

    func select(
        from usage: [DailyUsage],
        subscriptionCycleUsage: [DailyUsage] = []
    ) -> [DailyUsage] {
        switch self {
        case .sevenDays:
            return Array(usage.suffix(7))
        case .thirtyDays:
            return Array(usage.suffix(30))
        case .subscriptionCycles:
            return subscriptionCycleUsage
        }
    }
}

struct PeriodUsage: Identifiable, Sendable {
    let id: String
    let title: String
    let total: Int
    let uncachedInput: Int
    let cachedInput: Int
    let output: Int
    let reasoning: Int
    var aiWorktimeMilliseconds: Int64 = 0
    var quotaConsumption: QuotaConsumption = .init()

    var visibleOutput: Int { max(0, output - reasoning) }

    func share(of value: Int) -> Double {
        guard total > 0 else { return 0 }
        return min(max(Double(value) / Double(total), 0), 1)
    }
}

/// Only percentage-based limits have a window and support used/remaining display.
enum QuotaProvider: String, CaseIterable, Sendable {
    case codex, antigravity, glm

    var displayName: String {
        switch self {
        case .codex: "Codex"
        case .antigravity: "Antigravity"
        case .glm: "GLM"
        }
    }

    var sortRank: Int {
        switch self {
        case .codex: 0
        case .antigravity: 1
        case .glm: 2
        }
    }

    func isVisible(in channel: UsageChannel) -> Bool {
        switch self {
        case .codex: channel.includes(.codex)
        case .antigravity: channel.includes(.antigravity)
        case .glm: channel != .noneSelected
        }
    }
}

enum QuotaWindow: String, Sendable {
    case fiveHour = "5h"
    case weekly = "7d"
    /// A calendar-month pool that resets on the plan's billing day, not after 30 days.
    case monthly = "monthly"

    var sortRank: Int {
        switch self {
        case .fiveHour: 0
        case .weekly: 1
        case .monthly: 2
        }
    }
}

/// An account observation. This tier does not describe historical usage events.
enum GLMPlanLevel: String, Sendable {
    case lite = "Lite"
    case pro = "Pro"
    case max = "Max"

    init?(apiValue: String?) {
        switch apiValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "lite": self = .lite
        case "pro": self = .pro
        case "max": self = .max
        default: return nil
        }
    }
}

extension Sequence where Element == QuotaSnapshot {
    func glmPlan(at date: Date) -> GLMPlanLevel? {
        first { $0.provider == .glm && $0.isCurrent(at: date) && $0.glmPlan != nil }?.glmPlan
    }
}

struct QuotaSnapshot: Identifiable, Equatable, Sendable {
    // An idle GLM window can report 0% used without a reset. Expire the
    // observation after five minutes without turning that expiry into a reset.
    var expiresAt: Date? {
        if provider == .glm, resetsAt == nil { return observedAt?.addingTimeInterval(300) }
        return resetsAt
    }

    func isCurrent(at date: Date) -> Bool {
        expiresAt.map { $0 > date } ?? true
    }

    let id: String
    let title: String
    let remaining: Double
    let resetText: String
    let resetsAt: Date?
    let observedAt: Date?
    let provider: QuotaProvider
    let window: QuotaWindow?
    let group: String?
    let observationSource: String?
    let glmPlan: GLMPlanLevel?

    init(
        id: String,
        title: String,
        remaining: Double,
        resetText: String,
        resetsAt: Date? = nil,
        observedAt: Date? = nil,
        provider: QuotaProvider = .codex,
        window: QuotaWindow? = nil,
        group: String? = nil,
        observationSource: String? = nil,
        glmPlan: GLMPlanLevel? = nil
    ) {
        self.id = id
        self.title = title
        self.remaining = remaining
        self.resetText = resetText
        self.resetsAt = resetsAt
        self.observedAt = observedAt
        self.provider = provider
        self.window = window ?? QuotaWindow(rawValue: id)
        self.group = group
        self.observationSource = observationSource
        self.glmPlan = glmPlan
    }

    var remainingPercent: Int { Int((remaining * 100).rounded()) }

    var compactTitle: String {
        let windowTitle: String = switch window {
        case .fiveHour: "5H"
        case .weekly: "7d"
        case .monthly: "月"
        case nil: title
        }
        return switch provider {
        case .codex: windowTitle
        case .antigravity: ["AGY", group, windowTitle].compactMap { $0 }.joined(separator: " ")
        case .glm: "GLM \(window == .monthly ? title : windowTitle)"
        }
    }

    var displayTitle: String {
        let name = provider.displayName
        return [name, group, title].compactMap { $0 }.joined(separator: " ")
    }

    var remainingLabel: String {
        "\(compactTitle) \(remainingPercent)%"
    }

    var remainingDescription: String {
        "剩余额度"
    }

    func label(for preference: QuotaDisplayPreference) -> String {
        let percent: Int
        switch preference {
        case .used:
            percent = Int(((1 - remaining) * 100).rounded())
        case .remaining:
            percent = remainingPercent
        }
        return "\(compactTitle) \(percent)%"
    }

    func resetCountdown(now: Date = Date()) -> String? {
        resetInterval(now: now).map { "\($0.amount)\($0.compactUnit)" }
    }

    func resetDescription(now: Date = Date()) -> String? {
        resetInterval(now: now).map { "\($0.amount) \($0.chineseUnit)后\(resetAction)" }
    }

    func detailedResetDescription(now: Date = Date()) -> String? {
        guard let seconds = resetSeconds(now: now) else { return nil }
        let totalMinutes = max(1, Int(ceil(seconds / 60)))
        let days = totalMinutes / (24 * 60)
        let hours = totalMinutes % (24 * 60) / 60
        let minutes = totalMinutes % 60

        if days > 0 {
            if hours > 0 {
                return "\(days) 天 \(hours) 小时后\(resetAction)"
            }
            if minutes > 0 {
                return "\(days) 天 \(minutes) 分钟后\(resetAction)"
            }
            return "\(days) 天后\(resetAction)"
        }
        if hours > 0 {
            if minutes > 0 {
                return "\(hours) 小时 \(minutes) 分钟后\(resetAction)"
            }
            return "\(hours) 小时后\(resetAction)"
        }
        return "\(totalMinutes) 分钟后\(resetAction)"
    }

    var resetAction: String { provider == .glm && resetsAt == nil ? "" : "重置" }

    func observationDescription(now: Date = Date()) -> String? {
        guard let observedAt else { return nil }
        let seconds = max(now.timeIntervalSince(observedAt), 0)
        if seconds < 60 { return "刚刚观测" }
        if seconds < 3_600 { return "\(max(1, Int(seconds / 60))) 分钟前观测" }
        if seconds < 86_400 { return "\(max(1, Int(seconds / 3_600))) 小时前观测" }
        return "\(max(1, Int(seconds / 86_400))) 天前观测"
    }

    func sourceObservationDescription(now: Date = Date()) -> String? {
        let parts = [observationSource, observationDescription(now: now)].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func resetInterval(now: Date) -> (amount: Int, compactUnit: String, chineseUnit: String)? {
        guard let seconds = resetSeconds(now: now) else { return nil }

        if seconds < 3_600 {
            return (max(1, Int(ceil(seconds / 60))), "m", "分钟")
        }
        if seconds < 86_400 {
            return (max(1, Int(ceil(seconds / 3_600))), "h", "小时")
        }
        return (max(1, Int(ceil(seconds / 86_400))), "d", "天")
    }

    private func resetSeconds(now: Date) -> TimeInterval? {
        guard let resetsAt else { return nil }
        let seconds = resetsAt.timeIntervalSince(now)
        return seconds > 0 ? seconds : nil
    }
}

struct TokenBreakdown: Sendable {
    let input: Int
    let cachedInput: Int
    let output: Int
    let reasoning: Int

    var total: Int {
        [input, cachedInput, output, reasoning].reduce(0) { partial, value in
            let (sum, overflow) = partial.addingReportingOverflow(value)
            return overflow ? Int.max : sum
        }
    }
}

struct ModelUsage: Identifiable, Sendable {
    let id: String
    let name: String
    let share: Double
}

struct ModelUsageEntry: Identifiable, Equatable, Sendable {
    let model: String
    let totalTokens: Int
    let uncachedInputTokens: Int
    let cachedInputTokens: Int
    let visibleOutputTokens: Int
    let reasoningTokens: Int
    let share: Double
    let estimatedCostUSD: Double?

    var id: String { model }
}

struct ModelUsageRanking: Equatable, Sendable {
    let entries: [ModelUsageEntry]
    let totalTokens: Int
    let estimatedCostUSD: Double
    let unpricedModelCount: Int
    let referencePricedModelCount: Int

    static let empty = ModelUsageRanking(
        entries: [],
        totalTokens: 0,
        estimatedCostUSD: 0,
        unpricedModelCount: 0,
        referencePricedModelCount: 0
    )
}

struct ModelUsageSnapshot: Equatable, Sendable {
    let today: ModelUsageRanking
    let sevenDays: ModelUsageRanking
    let thirtyDays: ModelUsageRanking
    let subscriptionCycle: ModelUsageRanking
    let allTime: ModelUsageRanking

    init(
        today: ModelUsageRanking,
        sevenDays: ModelUsageRanking,
        thirtyDays: ModelUsageRanking,
        subscriptionCycle: ModelUsageRanking = .empty,
        allTime: ModelUsageRanking
    ) {
        self.today = today
        self.sevenDays = sevenDays
        self.thirtyDays = thirtyDays
        self.subscriptionCycle = subscriptionCycle
        self.allTime = allTime
    }

    static let empty = ModelUsageSnapshot(
        today: .empty,
        sevenDays: .empty,
        thirtyDays: .empty,
        subscriptionCycle: .empty,
        allTime: .empty
    )

    func ranking(for range: ActivityRange) -> ModelUsageRanking {
        switch range {
        case .today: today
        case .sevenDays: sevenDays
        case .thirtyDays: thirtyDays
        case .allTime: allTime
        }
    }

    func ranking(forPeriodID periodID: String) -> ModelUsageRanking {
        switch periodID {
        case "today": today
        case "sevenDays": sevenDays
        case "thirtyDays": thirtyDays
        case "subscriptionCycle": subscriptionCycle
        case "allTime": allTime
        default: .empty
        }
    }
}

struct DailyQuotaChange: Identifiable, Sendable {
    let id: String
    let observedAt: Date
    let remaining: Double
    let reason: String
}

struct DailyQuotaStatistics: Sendable {
    var changes: [DailyQuotaChange] = []
    var consumedPercentagePoints: Double = 0
    var matchedTokens: Double = 0

    var tokensPerPercent: Double? {
        guard consumedPercentagePoints > 0, matchedTokens > 0 else { return nil }
        return matchedTokens / consumedPercentagePoints
    }
}

/// Percentage points of a full weekly allowance, summed over comparable local observations.
struct QuotaConsumption: Sendable {
    let percentagePoints: Double?

    init(_ percentagePoints: Double? = nil) {
        self.percentagePoints = percentagePoints
    }

    static func total(in usage: [DailyUsage]) -> Self {
        let values = usage.compactMap(\.quotaConsumption.percentagePoints)
        return Self(values.isEmpty ? nil : values.reduce(0, +))
    }

    var formatted: String {
        guard let percentagePoints else { return "—" }
        return (percentagePoints / 100).formatted(.percent.precision(.fractionLength(0...1)))
    }

    static let help = "累计本机观测到的 7 天额度降幅，按观测时间归入所选范围。跨额度周期累计可超过 100%。缺少可比观测时显示 —。"
}

struct DailyUsage: Identifiable, Sendable {
    let id: String
    let day: String
    let total: Int
    let uncachedInput: Int
    let cachedInput: Int
    let output: Int
    let reasoning: Int
    let estimatedCostUSD: Double?
    let unpricedModelCount: Int
    let referencePricedModelCount: Int
    let modelEntries: [ModelUsageEntry]
    var quotaStatistics: DailyQuotaStatistics? = nil
    let quotaConsumption: QuotaConsumption

    init(
        id: String,
        day: String,
        total: Int,
        uncachedInput: Int = 0,
        cachedInput: Int = 0,
        output: Int = 0,
        reasoning: Int = 0,
        estimatedCostUSD: Double? = nil,
        unpricedModelCount: Int = 0,
        referencePricedModelCount: Int = 0,
        modelEntries: [ModelUsageEntry] = [],
        quotaConsumption: QuotaConsumption = .init()
    ) {
        self.id = id
        self.day = day
        self.total = total
        self.uncachedInput = uncachedInput
        self.cachedInput = cachedInput
        self.output = output
        self.reasoning = reasoning
        self.estimatedCostUSD = estimatedCostUSD
        self.unpricedModelCount = unpricedModelCount
        self.referencePricedModelCount = referencePricedModelCount
        self.modelEntries = modelEntries
        self.quotaConsumption = quotaConsumption
    }
}

struct QuotaHistorySnapshot: Sendable {
    struct PointChange: Sendable {
        let quotaDecreasePercentagePoints: Double
        let tokenIncrease: Int64
    }

    struct Point: Identifiable, Sendable {
        let id: String
        let observedAt: Date
        let remaining: Double
        let segment: Int
        let cycle: Int
        let tokens: Int64

        init(id: String, observedAt: Date, remaining: Double, segment: Int,
             cycle: Int = 0, tokens: Int64 = 0) {
            self.id = id
            self.observedAt = observedAt
            self.remaining = remaining
            self.segment = segment
            self.cycle = cycle
            self.tokens = tokens
        }
    }

    struct Bridge: Identifiable, Sendable {
        let start: Point
        let end: Point

        var id: String { "\(start.id)-\(end.id)" }
    }

    let start: Date
    let end: Date
    let points: [Point]
    static let empty = QuotaHistorySnapshot(start: .distantPast, end: .distantPast, points: [])

    var chartDomain: ClosedRange<Date> {
        let firstObservation = points.first?.observedAt ?? start
        return firstObservation...max(end, firstObservation.addingTimeInterval(1))
    }

    func changeFromPrevious(at index: Int) -> PointChange? {
        guard points.indices.contains(index), index > 0 else { return nil }
        let previous = points[index - 1]
        let current = points[index]
        guard previous.cycle == current.cycle else { return nil }
        return PointChange(
            quotaDecreasePercentagePoints: (previous.remaining - current.remaining) * 100,
            tokenIncrease: max(0, current.tokens - previous.tokens)
        )
    }

    var bridges: [Bridge] {
        guard points.count > 1 else { return [] }
        return zip(points, points.dropFirst()).compactMap { start, end in
            start.segment == end.segment ? nil : Bridge(start: start, end: end)
        }
    }

    func today(in calendar: Calendar = .current, now: Date = .now) -> Self {
        let dayStart = calendar.startOfDay(for: now)
        return Self(start: dayStart, end: max(now, dayStart.addingTimeInterval(1)),
                    points: points.filter { $0.observedAt >= dayStart && $0.observedAt <= now })
    }

    static func make(events: [StoredQuotaEvent], usageRows: [StoredUsageQueryRow] = [], now: Date) -> Self {
        let start = now.addingTimeInterval(-7 * 24 * 60 * 60)
        let groups = Dictionary(grouping: events.filter {
            let time = Date(timeIntervalSince1970: Double($0.observation.observedAtMilliseconds) / 1_000)
            return $0.observation.kind == .weekly && $0.observation.windowMinutes == 10_080 &&
                time >= start && time <= now
        }, by: { $0.observation.observedAtMilliseconds })
        var points: [Point] = []
        var segment = 0
        var cycle = 0
        var referenceReset: Int64?
        var referencePlan: PlanResolution?
        var cycleTokenBaseline: Int64 = 0
        var cumulativeTokens: Int64 = 0
        let tokenRows = usageRows.filter { row in
            let time = Date(timeIntervalSince1970: Double(row.observedAtMilliseconds) / 1_000)
            return time >= start && time <= now
        }.sorted { $0.observedAtMilliseconds < $1.observedAtMilliseconds }
        var tokenIndex = 0
        for timestamp in groups.keys.sorted() {
            while tokenIndex < tokenRows.count, tokenRows[tokenIndex].observedAtMilliseconds <= timestamp {
                let (sum, overflow) = cumulativeTokens.addingReportingOverflow(max(0, tokenRows[tokenIndex].totalTokens))
                cumulativeTokens = overflow ? Int64.max : sum
                tokenIndex += 1
            }
            let group = groups[timestamp]!.sorted {
                if $0.observation.plan.isInferred != $1.observation.plan.isInferred {
                    return !$0.observation.plan.isInferred
                }
                return $0.fingerprint < $1.fingerprint
            }
            let event = group[0]
            let observation = event.observation
            guard observation.remaining.isFinite, (0...1).contains(observation.remaining),
                  let reset = observation.resetsAtMilliseconds, reset > timestamp,
                  group.allSatisfy({
                      $0.observation.remaining == observation.remaining &&
                      ($0.observation.plan.isInferred ||
                       observation.plan.isInferred ||
                       $0.observation.plan == observation.plan) &&
                      $0.observation.resetsAtMilliseconds.map {
                          $0 > timestamp && abs(Double($0) - Double(reset)) <= 60_000
                      } == true
            }) else {
                segment += 1
                referenceReset = nil
                referencePlan = nil
                continue
            }
            let changedCycle = referenceReset.map {
                timestamp >= $0 || abs(Double(reset) - Double($0)) > 60_000
            } ?? true
            let changedPlan = !observation.plan.isInferred &&
                referencePlan.map { !$0.isInferred && $0 != observation.plan } == true
            if changedCycle || changedPlan {
                if !points.isEmpty { cycle += 1 }
                if referenceReset != nil { segment += 1 }
                referenceReset = reset
                referencePlan = observation.plan
                cycleTokenBaseline = cumulativeTokens
            } else if referencePlan?.isInferred == true && !observation.plan.isInferred {
                referencePlan = observation.plan
            }
            // Keep the cycle's first observation as a baseline, then plot only quota changes.
            // Token totals still accumulate while the quota remains flat.
            if let previous = points.last,
               previous.cycle == cycle,
               previous.segment == segment,
               previous.remaining == observation.remaining {
                continue
            }
            let point = Point(id: event.fingerprint,
                observedAt: Date(timeIntervalSince1970: Double(timestamp) / 1_000),
                remaining: observation.remaining, segment: segment, cycle: cycle,
                tokens: cumulativeTokens - cycleTokenBaseline)
            points.append(point)
        }
        return Self(start: start, end: now, points: points)
    }
}

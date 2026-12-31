import Foundation

// Handwritten examples only. No local sessions, account queries, task names or paths.
enum DocumentationFixture {
    static let now = ISO8601DateFormatter().date(from: "2026-09-04T08:00:00Z")!
    static let milliseconds = Int64(now.timeIntervalSince1970 * 1_000)
    static let modelNames = ["gpt-5.6-sol", "gpt-5.6-terra", "gpt-5.5", "gpt-5.4", "gpt-5.3-codex", "example-model"]
    static let weights = [36, 24, 16, 12, 8, 4]

    static func cost(_ tokens: Int, model: String = "gpt-5.5") -> ModelCostBreakdown {
        ModelPricingCatalog.rule(for: model)!.estimateBreakdown(
            uncachedInputTokens: Int64(tokens / 5), cachedInputTokens: Int64(tokens * 3 / 5),
            visibleOutputTokens: Int64(tokens / 10), reasoningTokens: Int64(tokens / 10))
    }

    static func reply(_ index: Int, tokens: Int, running: Bool = false) -> ProjectReplyUsage {
        let model = modelNames[index % modelNames.count]
        let start = milliseconds - Int64(index + 1) * 1_800_000
        return ProjectReplyUsage(
            id: "example-reply-\(index)", status: running ? .inProgress : .completed,
            modelCalls: [.init(name: model, count: 1)],
            uncachedInputTokens: tokens / 5, cachedInputTokens: tokens * 3 / 5,
            visibleOutputTokens: tokens / 10, reasoningTokens: tokens / 10,
            totalTokens: tokens, estimatedCostBreakdown: cost(tokens, model: model),
            unpricedModelCount: 0, referencePricedModelCount: ModelPricingCatalog.usesReferencePricing(for: model) ? 1 : 0,
            startedAtMilliseconds: start, endedAtMilliseconds: running ? nil : start + 600_000,
            aiWorktimeMilliseconds: running ? milliseconds - start : 600_000,
            lastUsageAtMilliseconds: running ? milliseconds : start + 600_000,
            skillCalls: [.init(name: "build-web-apps:frontend-app-builder", count: 1),
                         .init(name: "build-web-apps:react-best-practices", count: 2)],
            toolCalls: [.init(name: "exec_command", count: 8), .init(name: "apply_patch", count: 3),
                        .init(name: "view_image", count: 2)],
            traceThreadID: "example-trace-thread-\(index)")
    }

    static let workspaces: [WorkspaceUsageEntry] = {
        let titles = [["完善首页导航", "优化设置页布局"], ["补充接口示例", "整理快速入门"], ["增加筛选条件", "检查趋势图展示"]]
        let names = ["示例网站", "示例文档", "示例看板"]
        return (0..<3).map { project in
            let conversations = (0..<2).map { task in
                let index = project * 2 + task
                let tokens = 12_000 * weights[index]
                let replies = [reply(index, tokens: tokens * 3 / 5, running: index == 0),
                               reply(index + 6, tokens: tokens * 2 / 5)]
                let subagents: [ProjectConversationUsage]
                if index == 0 {
                    let agentTokens = tokens / 5
                    let agentReplies = [reply(12, tokens: agentTokens)]
                    subagents = [ProjectConversationUsage(
                        shortThreadID: "example-agent-0",
                        displayTitle: "Codex 子任务 · 界面核验",
                        tokens: agentTokens,
                        lastMessageAtMilliseconds: agentReplies[0].lastUsageAtMilliseconds,
                        replies: agentReplies
                    )]
                } else {
                    subagents = []
                }
                return ProjectConversationUsage(shortThreadID: "example-task-\(index)",
                    displayTitle: titles[project][task], tokens: tokens,
                    lastMessageAtMilliseconds: replies.map(\.lastUsageAtMilliseconds).max(), replies: replies,
                    subagents: subagents)
            }
            let total = conversations.reduce(0) { $0 + $1.tokens }
            return WorkspaceUsageEntry(id: "example-project-\(project)", name: names[project],
                rootCount: 2, isInferred: false, tokens: total, share: Double(total) / 1_200_000,
                projects: [], conversations: conversations,
                dailyUsage: (0..<7).map { offset in
                    .init(dayStartMilliseconds: milliseconds - 28_800_000 - Int64(6 - offset) * 86_400_000,
                          tokens: offset == 6 ? total : 0)
                }, configuredDirectories: [.init(id: "example-root-\(project)-1", name: "app"),
                                           .init(id: "example-root-\(project)-2", name: "docs")])
        }
    }()

    static let workspaceRanking = WorkspaceUsageRanking(entries: workspaces, totalTokens: 1_200_000,
                                                        workspaceCount: 3, projectCount: 6)
    static let activity = ActivityRanking(
        skills: [.init(name: "build-web-apps", count: 36, details: [
            .init(name: "frontend-app-builder", count: 12), .init(name: "react-best-practices", count: 24)])],
        tools: [.init(name: "exec_command", count: 96), .init(name: "apply_patch", count: 36),
                .init(name: "view_image", count: 24)])

    static func ranking(total: Int) -> ModelUsageRanking {
        let entries = modelNames.enumerated().map { index, model in
            let tokens = total * weights[index] / 100
            return ModelUsageEntry(model: model, totalTokens: tokens,
                uncachedInputTokens: tokens / 5, cachedInputTokens: tokens * 3 / 5,
                visibleOutputTokens: tokens / 10, reasoningTokens: tokens / 10,
                share: Double(weights[index]) / 100, estimatedCostUSD: cost(tokens, model: model).totalUSD)
        }
        return .init(entries: entries, totalTokens: total,
                     estimatedCostUSD: entries.compactMap(\.estimatedCostUSD).reduce(0, +),
                     unpricedModelCount: 0,
                     referencePricedModelCount: entries.filter { ModelPricingCatalog.usesReferencePricing(for: $0.model) }.count)
    }

    static let daily: [DailyUsage] = (0..<30).map { index in
        let date = now.addingTimeInterval(Double(index - 29) * 86_400)
        let day = ISO8601DateFormatter().string(from: date).prefix(10)
        // Examples contain an intentionally quiet week before today's tasks.
        let tokens = index == 29 ? 1_200_000 : (index >= 23 ? 0 : (index % 5 + 1) * 120_000)
        var usage = DailyUsage(id: String(day), day: String(day.suffix(5)), total: tokens,
                               uncachedInput: tokens / 5, cachedInput: tokens * 3 / 5,
                               output: tokens / 10, reasoning: tokens / 10,
                               estimatedCostUSD: ranking(total: tokens).estimatedCostUSD,
                               referencePricedModelCount: tokens > 0 ? ranking(total: tokens).referencePricedModelCount : 0,
                               modelEntries: tokens > 0 ? ranking(total: tokens).entries : [])
        if index == 29 {
            usage.quotaStatistics = DailyQuotaStatistics(
                changes: [
                    .init(id: "quota-initial", observedAt: now.addingTimeInterval(-7_200), remaining: 0.72,
                          reason: "首次观测"),
                    .init(id: "quota-consumed-1", observedAt: now.addingTimeInterval(-3_600), remaining: 0.70,
                          reason: "额度消耗"),
                    .init(id: "quota-consumed-2", observedAt: now, remaining: 0.68,
                          reason: "额度消耗")
                ],
                consumedPercentagePoints: 4,
                matchedTokens: 1_200_000
            )
        }
        return usage
    }

    static let denseWorkspace = WorkspaceUsageEntry(
        id: "example-dense-project", name: "示例项目 · 跨平台组件与长名称布局验证", rootCount: 2,
        isInferred: false, tokens: 1_200_000, share: 1, projects: [],
        conversations: (0..<30).map { index in
            ProjectConversationUsage(shortThreadID: "example-dense-task-\(index)",
                displayTitle: "布局验证任务 \(index + 1) · 检查长名称、回复列表与窄窗口适配",
                tokens: 40_000, lastMessageAtMilliseconds: milliseconds - Int64(index) * 60_000,
                replies: (0..<5).map { reply(index * 5 + $0, tokens: 8_000) })
        }, dailyUsage: [], configuredDirectories: [.init(id: "example-dense-root", name: "components")])

    static let trace = ReplyTrace(nodes: (0..<10).map(traceNode) + [
        ReplyTraceNode(id: "example-agent", parentID: "example-node-0", threadID: "example-child", turnID: nil,
            kind: .subagent, name: "子代理 · Ada", status: .completed, startedAt: milliseconds + 4_000,
            endedAt: milliseconds + 30_000, timing: .estimated, model: "example-child-model", reasoningEffort: .low,
            agent: .init(nickname: "Ada", role: "reviewer")),
        ReplyTraceNode(id: "example-compaction", parentID: "example-agent", threadID: "example-child", turnID: "example-child-turn",
            kind: .compaction, name: "上下文压缩", status: .completed, startedAt: milliseconds + 20_000,
            endedAt: milliseconds + 22_000, timing: .recorded, modelContextWindow: 200_000),
        ReplyTraceNode(id: "example-mcp", parentID: "example-node-0", threadID: "example-thread", turnID: "example-turn",
            kind: .tool, name: "example_plugin.lookup", status: .completed, startedAt: milliseconds + 23_000,
            endedAt: milliseconds + 24_000, timing: .recorded,
            tool: .init(pluginID: "example-plugin", readOnlyHint: true))
    ], notices: [])

    private static func traceNode(_ index: Int) -> ReplyTraceNode {
        let start = milliseconds + Int64(index) * 5_000
        let phase: ReplyTraceMessagePhase? = switch index {
        case 1: .commentary
        case 8: .partialAnswer
        case 9: .finalAnswer
        default: nil
        }
        let kind: ReplyTraceNodeKind = index == 0 ? .reply : index == 7 ? .usage : phase != nil ? .message : .tool
        let name = index == 0 ? "示例回复" : index == 7 ? "模型用量" : phase?.title ?? (index == 3 ? "write_stdin" : "exec_command")
        return ReplyTraceNode(id: "example-node-\(index)", parentID: index == 0 ? nil : "example-node-0",
            threadID: "example-thread", turnID: "example-turn", kind: kind,
            name: name, status: index == 4 ? .failed : .completed,
            startedAt: start, endedAt: index == 7 ? nil : index == 0 ? milliseconds + 49_000 : start + Int64(index) * 400,
            timing: index == 7 ? .point : index == 3 ? .estimated : .recorded, model: "example-model",
            tokens: index == 7 ? .init(inputTokens: 30_000, cachedInputTokens: 15_000, outputTokens: 10_000,
                                     reasoningOutputTokens: 2_000, totalTokens: 40_000) : nil,
            reasoningEffort: .high, messagePhase: phase, timeToFirstTokenMilliseconds: index == 0 ? 920 : nil,
            tool: [2, 3].contains(index) ? .init(source: index == 2 ? .unifiedExecStartup : .unifiedExecInteraction,
                processID: "example-session", pluginID: "example-plugin") : nil,
            modelContextWindow: 200_000, contextWindowNumber: index == 0 ? 2 : nil)
    }

    static let snapshot = makeSnapshot(channel: .all)
    static let codexSnapshot = makeSnapshot(channel: .codex)
    static let popoverSnapshot = makeSnapshot(channel: .all, includeAccounts: true)

    private static func makeSnapshot(channel: UsageChannel, includeAccounts: Bool = false) -> DashboardSnapshot {
        let monthly = daily.reduce(0) { $0 + $1.total }
        let totals = [("today", "今日", 1_200_000, 8_400_000),
                      ("sevenDays", "7 日", 1_200_000, 8_400_000),
                      ("thirtyDays", "30 日", monthly, 31_200_000),
                      ("allTime", "累计", monthly, 43_800_000),
                      ("subscriptionCycle", "当前订阅周期", monthly, 31_200_000)]
        let periods = totals.map { id, title, total, worktime in
            PeriodUsage(id: id, title: title, total: total, uncachedInput: total / 5,
                        cachedInput: total * 3 / 5, output: total / 5, reasoning: total / 10,
                        aiWorktimeMilliseconds: Int64(worktime),
                        quotaConsumption: .init(id == "today" ? 8 : 24))
        }
        var quotas: [QuotaSnapshot] = [
            .init(id: "7d", title: "7 天额度", remaining: 0.68, resetText: "2 天后",
                  resetsAt: now.addingTimeInterval(2 * 86_400), observedAt: now),
            .init(id: "agy-gemini-5h", title: "5 小时", remaining: 0.84, resetText: "3 小时后",
                  resetsAt: now.addingTimeInterval(3 * 3_600), observedAt: now,
                  provider: .antigravity, window: .fiveHour, group: "Gemini", observationSource: "AGY CLI 最近观测"),
            .init(id: "agy-gemini-7d", title: "7 天", remaining: 0.53, resetText: "4 天后",
                  resetsAt: now.addingTimeInterval(4 * 86_400), observedAt: now,
                  provider: .antigravity, window: .weekly, group: "Gemini", observationSource: "AGY CLI 最近观测")
        ]
        var balance: DeepSeekBalance?
        if includeAccounts {
            quotas.append(.init(id: "glm-china-fiveHour", title: "5 小时", remaining: 0.76, resetText: "2 小时后",
                                resetsAt: now.addingTimeInterval(7_200), observedAt: now,
                                provider: .glm, window: .fiveHour, group: "GLM Coding Plan",
                                observationSource: "GLM API 最近观测", glmPlan: .lite))
            balance = DeepSeekBalance(amounts: [.init(currency: "CNY", total: "36.80")],
                                      isAvailable: true, observedAt: now)
        }
        return DashboardSnapshot(planName: PlanKind.proLite.displayName, updatedText: "刚刚刷新", periods: periods,
            subscriptionCycle: SubscriptionCycle(start: now.addingTimeInterval(-29 * 86_400),
                                                  end: now.addingTimeInterval(2 * 86_400)),
            quotas: quotas.filter { $0.provider.isVisible(in: channel) },
            deepSeekBalance: balance,
            quotaHistory: QuotaHistorySnapshot(
                start: now.addingTimeInterval(-7 * 86_400),
                end: now,
                points: [
                    .init(id: "example-quota-0", observedAt: now.addingTimeInterval(-6 * 86_400),
                          remaining: 0.92, segment: 0, tokens: 0),
                    .init(id: "example-quota-1", observedAt: now.addingTimeInterval(-5 * 86_400),
                          remaining: 0.88, segment: 0, tokens: 190_000),
                    .init(id: "example-quota-2", observedAt: now.addingTimeInterval(-4 * 86_400),
                          remaining: 0.81, segment: 0, tokens: 380_000),
                    .init(id: "example-quota-3", observedAt: now.addingTimeInterval(-3 * 86_400),
                          remaining: 0.76, segment: 0, tokens: 520_000),
                    .init(id: "example-quota-4", observedAt: now.addingTimeInterval(-7.5 * 3_600),
                          remaining: 0.72, segment: 0, tokens: 610_000),
                    .init(id: "example-quota-5", observedAt: now.addingTimeInterval(-4 * 3_600),
                          remaining: 0.70, segment: 0, tokens: 920_000),
                    .init(id: "example-quota-6", observedAt: now,
                          remaining: 0.68, segment: 0, tokens: 1_200_000)
                ]
            ),
            rollingSevenDayQuotaConsumption: .init(24),
            outputTokenRate: .init(outputTokens: 3_000, durationMilliseconds: 60_000, measuredAt: now),
            models: [], dailyUsage: daily,
            activityRankings: .init(today: activity, sevenDays: activity, thirtyDays: activity, allTime: activity),
            workspaceUsage: .init(today: workspaceRanking, sevenDays: workspaceRanking,
                                  thirtyDays: workspaceRanking, allTime: workspaceRanking),
            modelUsage: .init(today: ranking(total: 1_200_000), sevenDays: ranking(total: 1_200_000),
                              thirtyDays: ranking(total: monthly), subscriptionCycle: ranking(total: monthly),
                              allTime: ranking(total: monthly)),
            channel: channel)
    }
}

struct DocumentationDataClient: DashboardDataClient {
    let snapshot: DashboardSnapshot

    init(snapshot: DashboardSnapshot = DocumentationFixture.snapshot) {
        self.snapshot = snapshot
    }

    func loadCached() async throws -> DashboardDataResult { result }
    func refreshUsage() async throws -> DashboardDataResult { result }
    func backfillHistory() async throws -> DashboardDataResult { result }
    func rebuildFromLocalData(progress: @escaping ImportProgressHandler) async throws -> DashboardDataResult { result }
    var result: DashboardDataResult { .loaded(snapshot, Self.summary) }
    static let summary = SourceSummary(cli: .connected, desktop: .connected, index: .connected,
                                       lastSuccessfulRefresh: DocumentationFixture.now,
                                       codexLastSuccessfulRefresh: DocumentationFixture.now,
                                       antigravityLastSuccessfulRefresh: DocumentationFixture.now,
                                       antigravity: .connected, antigravityIDE: .connected,
                                       antigravityCLISessions: .installed, antigravityCLI: .connected, antigravityOrca: .connected, antigravityEnabled: true,
                                       modelSources: [.glmZCode, .glmPI, .glmDSH, .deepSeekCLI],
                                       modelLastRefresh: [.glm: DocumentationFixture.now, .deepSeek: DocumentationFixture.now])
}

struct DocumentationUpdates: AppReleaseProviding {
    func latestRelease() async throws -> AppRelease { throw CancellationError() }
    func downloadInstaller(for release: AppRelease) async throws -> URL { throw CancellationError() }
}

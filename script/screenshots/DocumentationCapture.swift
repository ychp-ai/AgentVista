import AppKit
import SwiftUI

@main
@MainActor
enum DocumentationCapture {
    static var captures: [[String: Any]] = []
    static var output: URL!

    static func main() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        output = URL(fileURLWithPath: CommandLine.arguments[1])
        // Volatile defaults in a distinct bundle; never alter the user's preferences.
        UserDefaults.standard.setVolatileDomain([
            AppPreferenceKeys.skin: "standard", AppPreferenceKeys.colorScheme: "light",
            AppPreferenceKeys.firstSubscriptionDate: DocumentationFixture.snapshot.subscriptionCycle!.start.timeIntervalSince1970,
            AppPreferenceKeys.antigravityPlan: AntigravityPlanPreference.pro.rawValue,
            QuotaDisplaySurface.dashboard.key(for: .glmMonthly): false,
            QuotaDisplaySurface.menuBar.key(for: .glmFiveHour): false,
            AppPreferenceKeys.automaticRefreshEnabled: true,
            AppPreferenceKeys.automaticRefresh(.antigravity): false,
            AppPreferenceKeys.automaticallyChecksForUpdates: false,
            "AppleLanguages": ["zh-Hans"], "AppleLocale": "zh_CN"
        ], forName: UserDefaults.argumentDomain)

        let store = DashboardStore(client: DocumentationDataClient(), automaticRefreshEnabled: false)
        store.publish(DashboardUpdate(aggregate: DocumentationDataClient().result))
        let updates = AppUpdateService(provider: DocumentationUpdates())
        updates.state = .upToDate(checkedAt: DocumentationFixture.now)
        let settings = SettingsView(store: store, updateService: updates)
        let snapshot = DocumentationFixture.snapshot

        for tab in DashboardAnalyticsTab.allCases {
            let names: [DashboardAnalyticsTab: String] = [.todayTasks: "today-tasks", .trend: "dashboard",
                                                          .activity: "activity-usage", .project: "project-usage"]
            try capture("agentvista-\(names[tab]!).png", title: tab.rawValue,
                        width: 1060, height: 840,
                        DashboardContentView(snapshot: snapshot, quotaSnapshot: snapshot, selectedRange: tab == .trend ? .thirtyDays : .sevenDays, selectedAnalyticsTab: tab))
        }
        try capture("agentvista-dashboard-compact.png", title: "最小窗口 · 紧凑概览", width: 920, height: 690,
                    DashboardContentView(snapshot: snapshot, quotaSnapshot: snapshot, selectedAnalyticsTab: .todayTasks, showsExpandedOverview: false))
        try capture("agentvista-subscription-composition.png", title: "订阅周期 · Token 构成", width: 920, height: 690,
                    DashboardContentView(snapshot: snapshot, quotaSnapshot: snapshot, selectedPeriodID: "subscriptionCycle", showsExpandedOverview: true))
        let workspace = DocumentationFixture.workspaces[0]
        let conversation = workspace.conversations[0]
        let replyRow = ProjectReplyDetailRow(id: "example-row", conversationTitle: conversation.displayTitle!,
                                            reply: conversation.replies[0])
        let task = TodayTaskUsageEntry(workspace: workspace, conversation: conversation)
        let detail = ProjectDetailView(entry: workspace, rank: 1, range: .sevenDays,
                                       onClose: {}, onDetailHover: { _ in })
        for tab in ProjectDetailTab.allCases {
            let names: [ProjectDetailTab: String] = [.overview: "project-overview", .conversations: "task-details", .replies: "reply-details"]
            try capture("agentvista-\(names[tab]!).png", title: "项目 · \(tab.rawValue)", width: 1120, height: 700,
                        ProjectDetailView(entry: workspace, rank: 1, range: .sevenDays,
                                          onClose: {}, onDetailHover: { _ in }, selectedTab: tab))
        }
        try capture("agentvista-today-task-detail.png", title: "今日任务详情", width: 960, height: 800,
                    TodayTaskDetailView(task: task, onClose: {}, onReplyHover: { _ in }))
        try capture("agentvista-task-activity-detail.png", title: "任务调用明细", width: 520,
                    ProjectConversationHoverCard(conversation: conversation))
        try capture("agentvista-reply-activity-detail.png", title: "回复调用明细", width: 520,
                    ProjectReplyHoverCard(row: replyRow))
        try capture("agentvista-today-task-reply-hover.png", title: "今日任务 · 回复调用明细", width: 520,
                    ProjectReplyHoverCard(row: replyRow))
        try capture("agentvista-project-trend-hover.png", title: "项目趋势节点", width: 300,
                    detail.trendTooltip(for: workspace.dailyUsage.last!).padding(24))

        let usage = snapshot.dailyUsage.last!
        try capture("agentvista-trend-hover.png", title: "趋势节点明细", width: 430,
                    DailyUsageHoverCard(usage: usage, dateText: "2026年9月4日", showsModelDetails: .constant(false)).padding(24))
        try capture("agentvista-trend-hover-details.png", title: "趋势节点 · 模型明细", width: 430,
                    DailyUsageHoverCard(usage: usage, dateText: "2026年9月4日", showsModelDetails: .constant(true)).padding(24))
        try capture("agentvista-calendar-day-hover.png", title: "用量日历 · 日期明细", width: 430,
                    VStack(spacing: 14) {
                        UsageCalendarPanel(usage: snapshot.dailyUsage, today: DocumentationFixture.now).frame(height: 270)
                        DailyUsageHoverCard(usage: usage, dateText: "2026年9月4日", showsModelDetails: .constant(false))
                    }.padding(24))
        try capture("agentvista-calendar-legend-hover.png", title: "用量日历 · 图例明细", width: 340,
                    UsageHeatLegendHoverCard(level: 4, range: 1_200_000...1_200_000,
                                            maximum: 1_200_000, color: AgentVistaTheme.dashboardAccent).padding(24))
        try capture("agentvista-skill-breakdown-hover.png", title: "Skills · 命名空间细分", width: 450,
                    SkillBreakdownPopover(entry: DocumentationFixture.activity.skills[0]).padding(16))
        try capture("agentvista-model-hover-details.png", title: "7 日 · 完整模型排行", width: 780,
                    PeriodModelRankingPopover(periodTitle: "7 日", periodSubtitle: nil,
                        ranking: snapshot.modelUsage.sevenDays, isPinned: true, onTogglePin: {}, onClose: {}))
        try capture("agentvista-model-preview.png", title: "7 日 · 前五名模型预览", width: 780,
                    PeriodModelRankingPopover(periodTitle: "7 日", periodSubtitle: nil,
                        ranking: snapshot.modelUsage.sevenDays, isPinned: false, onTogglePin: {}, onClose: {}))
        try capture("agentvista-model-cost-hover-details.png", title: "模型费用明细", width: 430,
                    ModelCostDetailCard(entry: snapshot.modelUsage.today.entries[0]).padding(20))
        try capture("agentvista-model-token-hover-details.png", title: "模型 Token 明细", width: 430,
                    ModelTokenDetailCard(entry: snapshot.modelUsage.today.entries[0]).padding(20))
        try capture("agentvista-model-pricing-popover.png", title: "Codex API 计费与模型费用", width: 550,
                    ModelPricingExplanationView(service: .codex).padding(20))
        for service in [SubscriptionService.antigravity, .glm, .deepSeek] {
            try capture("agentvista-pricing-\(service.rawValue.lowercased()).png",
                        title: "\(service.title) API 计费", width: 550,
                        ModelPricingExplanationView(service: service).padding(20))
        }
        try capture("agentvista-codex-plans.png", title: "Codex 套餐对比", width: 464,
                    CodexPlanList(currentPlanName: snapshot.planName))

        let popoverClient = DocumentationDataClient(snapshot: DocumentationFixture.popoverSnapshot)
        let popoverStore = DashboardStore(client: popoverClient, automaticRefreshEnabled: false)
        popoverStore.publish(DashboardUpdate(aggregate: popoverClient.result))
        try capture("agentvista-popover.png", title: "四渠道额度与余额", width: 390,
                    MenuBarPopoverView(store: popoverStore, updateService: updates, screenHeight: 1_080))

        let categories = [("appearance", "外观"), ("dashboard", "看板与摘要"),
                          ("data", "数据与更新"), ("plans", "订阅与额度")]
        // Native Settings toolbar is checked in the product. Offscreen capture renders
        // each production content page directly, since NSTabView draws a black strip.
        let settingsPages = [
            AnyView(settings.settingsPage { settings.appearanceSettings }),
            AnyView(settings.settingsPage { settings.dashboardAndSummarySettings }),
            AnyView(settings.settingsPage { settings.dataAndRefreshSettings; settings.softwareUpdateSettings }),
            AnyView(settings.settingsPage { settings.planAndBillingSettings; settings.privacyNotice })
        ]
        for (index, category) in categories.enumerated() {
            try capture("agentvista-settings-\(category.0).png", title: category.1, width: 640, height: 700,
                settingsPages[index].padding(12))
        }
        try capture("agentvista-settings.png", title: "设置 · 外观", width: 640, height: 700, settingsPages[0].padding(12))
        try capture("layout/daily-reading.png", title: "完整用量明细", width: 620, height: 640,
                    DailyUsageHoverCard(usage: usage, dateText: "2026年9月4日", showsModelDetails: .constant(true), isExpanded: true))
        for tab in DashboardAnalyticsTab.allCases {
            try capture("layout/main-\(tab).png", title: "最小窗口 · \(tab.rawValue)", width: 920, height: 690,
                        DashboardContentView(snapshot: snapshot, quotaSnapshot: snapshot, selectedAnalyticsTab: tab))
        }
        for tab in ProjectDetailTab.allCases {
            try capture("layout/project-\(tab).png", title: "最小项目详情 · \(tab.rawValue)", width: 760, height: 560,
                        ProjectDetailView(entry: workspace, rank: 1, range: .sevenDays,
                                          onClose: {}, onDetailHover: { _ in }, selectedTab: tab))
        }
        let dense = DocumentationFixture.denseWorkspace
        for tab in ["回复明细", "用量与调用", "关联目录"] {
            try capture("layout/task-\(tab).png", title: "最小任务详情 · \(tab)", width: 760, height: 560,
                TodayTaskDetailView(task: .init(workspace: dense, conversation: dense.conversations[0]),
                                   onClose: {}, onReplyHover: { _ in }, selectedDetailTab: tab))
        }
        let denseRanking = WorkspaceUsageRanking(entries: [dense], totalTokens: dense.tokens, workspaceCount: 1, projectCount: 1)
        let denseSnapshot = DashboardSnapshot(planName: snapshot.planName, updatedText: snapshot.updatedText,
            periods: snapshot.periods, quotas: snapshot.quotas, models: snapshot.models, dailyUsage: snapshot.dailyUsage,
            workspaceUsage: .init(today: denseRanking, sevenDays: denseRanking, thirtyDays: denseRanking, allTime: denseRanking))
        try capture("layout/main-dense.png", title: "30 条任务 · 最小窗口 · 手动收起概览", width: 920, height: 690,
                    DashboardContentView(snapshot: denseSnapshot, quotaSnapshot: denseSnapshot, showsExpandedOverview: false))
        let longActivity = ActivityRanking(skills: DocumentationFixture.activity.skills,
            tools: [.init(name: String(repeating: "example_namespace_", count: 5), count: 999)])
        try capture("layout/activity-long-name.png", title: "长工具名称", width: 880, height: 400,
                    ActivityRankingPanel(ranking: longActivity))
        for width: CGFloat in [880, 1_040] {
            try capture("layout/reply-trace-\(Int(width)).png", title: "回复调用链", width: width, height: 560,
                        ReplyTraceContent(trace: DocumentationFixture.trace, totalTokens: 40_000))
        }
        try capture("layout/reply-trace-slow-tools.png", title: "调用链 · 慢工具排行", width: 420,
                    ReplyTraceSlowTools(nodes: DocumentationFixture.trace.slowestTools,
                                        traceStart: DocumentationFixture.trace.start, onSelect: { _ in }))

        try capture("layout/reply-trace-context.png", title: "调用链 · 上下文与压缩", width: 440,
                    ReplyTraceContextDetails(trace: DocumentationFixture.trace, onSelect: { _ in }))
        for (name, id) in [("execution", "example-node-2"), ("agent", "example-agent"), ("mcp", "example-mcp")] {
            if let node = DocumentationFixture.trace.nodes.first(where: { $0.id == id }) {
                try capture("layout/reply-trace-\(name).png", title: "调用链 · 节点详情", width: 320, height: 700,
                            ReplyTraceInspector(node: node, trace: DocumentationFixture.trace, onSelect: { _ in }))
            }
        }

        for (name, isModel) in [("model", true), ("reasoning", false)] {
            let content = ReplyTraceNodeContent(
                input: [.init(id: "input", title: "用户输入", text: "请检查示例页面的布局，并列出优先改进的地方。")],
                output: isModel
                    ? [.init(id: "answer", title: "模型回复", text: "建议先统一详情栏宽度，再调整图表与列表的留白。窄窗口可收起详情，保留主要内容。")]
                    : [.init(id: "reasoning", title: "推理正文", text: "先核对窗口最小宽度，再检查主内容与详情栏是否有足够的阅读空间。"),
                       .init(id: "summary", title: "推理摘要", text: "优先检查窄窗口的布局和详情入口。")],
                found: true, outputIsEstimated: isModel)
            try capture("layout/reply-trace-\(name)-content.png", title: "调用链 · \(isModel ? "模型" : "推理")输入输出", width: 320, height: 700,
                        ScrollView { ReplyTraceContentDetails(content: content).padding(16) })
        }

        // Keep the same single-quota example across the skin and summary comparisons.
        let codex = DocumentationFixture.codexSnapshot
        let presentation = StatusItemPresentation(snapshot: codex, configuration: .standard, now: DocumentationFixture.now)
        try capture("agentvista-status-bar.png", title: "状态栏摘要", width: 350,
                    summary(presentation, skin: .standard, dark: false).padding(24))
        try capture("agentvista-notch-summary.png", title: "刘海下方摘要", width: 350,
                    NotchSummaryView(presentation: presentation, quotaDisplay: .remaining,
                                     theme: .init(skin: .standard, dark: false)).padding(24))
        let themes: [(AppSkinPreference, Bool, String)] = [
            (.standard, false, "light"), (.standard, true, "dark"), (.ink, false, "ink-light"),
            (.celadon, false, "celadon-light"), (.celadon, true, "celadon-dark"),
            (.dusk, false, "dusk-light"), (.dusk, true, "dusk-dark"),
            (.cyber, true, "cyber-dark"), (.xianxia, false, "xianxia-light")]
        for (skin, dark, suffix) in themes {
            setTheme(skin, dark: dark)
            try capture("themes/agentvista-token-colors-\(suffix).png",
                        title: "\(skin.title) · \(dark ? "深色" : "浅色") · Token 配色", width: 430,
                        VStack(alignment: .leading, spacing: 24) {
                            Text("四类 Token 对照").font(.headline)
                            TokenCompositionView(breakdown: .init(input: 25_000, cachedInput: 25_000,
                                                                 output: 25_000, reasoning: 25_000))
                            Text("缓存占比 95.4% · 紧凑浮层").font(.headline)
                            TokenCompositionView(breakdown: .init(input: 4_200, cachedInput: 95_400,
                                                                 output: 300, reasoning: 100), compact: true)
                        }.padding(24))
            try capture("themes/agentvista-\(suffix).png", title: "\(skin.title) · \(dark ? "深色" : "浅色")",
                        width: 1060, height: 840,
                        DashboardContentView(snapshot: codex, quotaSnapshot: codex, selectedAnalyticsTab: .todayTasks))
        }
        setTheme(.standard, dark: false)
        try capture("themes/agentvista-summary-themes.png", title: "状态栏与刘海 · 全部配色", width: 850,
                    VStack(spacing: 12) {
                        ForEach(themes.indices, id: \.self) { index in
                            let (skin, dark, _) = themes[index]
                            HStack(spacing: 32) {
                                Text("\(skin.title) · \(dark ? "深色" : "浅色")").frame(width: 130, alignment: .leading)
                                summary(presentation, skin: skin, dark: dark)
                                NotchSummaryView(presentation: presentation, quotaDisplay: .remaining,
                                                 theme: .init(skin: skin, dark: dark))
                            }.padding(14).frame(maxWidth: .infinity)
                                .background(dark ? Color(white: 0.16) : Color(white: 0.94))
                                .foregroundStyle(dark ? .white : .black)
                        }
                    }.padding(24))
        try capture("agentvista-loading.png", title: "首次载入", width: 1060, height: 840,
                    DashboardLoadingView())
        let emptyStore = DashboardStore(client: DocumentationDataClient(), automaticRefreshEnabled: false)
        // Render the production empty-state component without its data-loading task.
        try capture("agentvista-empty.png", title: "尚无本地数据", width: 800, height: 450,
                    DashboardView(store: emptyStore).unavailableView("未检测到本地数据", systemImage: "tray",
                        description: "使用 Codex 或 Antigravity 后刷新即可查看 Token 用量。"))
        let data = try JSONSerialization.data(withJSONObject: captures, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: output.appendingPathComponent("complete.json"))
    }

    static func setTheme(_ skin: AppSkinPreference, dark: Bool) {
        var domain = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        domain[AppPreferenceKeys.skin] = skin.rawValue
        domain[AppPreferenceKeys.colorScheme] = dark ? "dark" : "light"
        UserDefaults.standard.setVolatileDomain(domain, forName: UserDefaults.argumentDomain)
        NSApp.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    }

    static func summary(_ presentation: StatusItemPresentation, skin: AppSkinPreference, dark: Bool) -> some View {
        Image(nsImage: StatusItemRenderer(theme: .init(skin: skin, dark: dark)).render(
            presentation, appearance: NSAppearance(named: dark ? .darkAqua : .aqua)!))
    }

    static func capture<V: View>(_ path: String, title: String, width: CGFloat,
                                 height: CGFloat? = nil, _ content: V) throws {
        try path.write(to: output.appendingPathComponent("progress.txt"), atomically: true, encoding: .utf8)
        let dark = AppColorSchemePreference.load() == .dark
        let view = VStack(spacing: 0) {
            HStack {
                Text("AgentVista · \(title)").font(.system(size: 13, weight: .semibold))
                Spacer()
                Text("示例数据").font(.system(size: 10))
            }.padding(.horizontal, 20).frame(height: 42)
                .background(AgentVistaTheme.dashboardSurface)
            content.frame(width: width, height: height)
        }
        .frame(width: width)
        .environment(\.colorScheme, dark ? .dark : .light)
        .environment(\.locale, Locale(identifier: "zh_CN"))
        .transaction { $0.disablesAnimations = true }
        .tint(AgentVistaTheme.accent)
        .foregroundStyle(AgentVistaTheme.dashboardPrimaryText)
        .background(AgentVistaTheme.dashboardBackground)
        let hosting = NSHostingView(rootView: view)
        let size = hosting.fittingSize
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = hosting
        window.setFrameOrigin(NSPoint(x: -16_000, y: 0))
        window.orderFrontRegardless()
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        hosting.layoutSubtreeIfNeeded()
        try save(hosting, path: path, title: title)
        window.orderOut(nil)
    }

    static func save(_ view: NSView, path: String, title: String) throws {
        let bounds = view.bounds
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(bounds.width * 2),
            pixelsHigh: Int(bounds.height * 2), bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        bitmap.size = bounds.size
        view.cacheDisplay(in: bounds, to: bitmap)
        let url = output.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bitmap.representation(using: .png, properties: [:])!.write(to: url)
        captures.append(["path": path, "title": title, "width": bitmap.pixelsWide, "height": bitmap.pixelsHigh])
    }

}

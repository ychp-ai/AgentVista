import AppKit
import SwiftUI
import Charts

enum MenuBarAvailabilityText {
    static func text(for state: DashboardLoadState) -> String {
        switch state {
        case .loaded: "可用"
        case .stale: "数据待更新"
        case .loading: "载入中"
        case .empty: "暂无数据"
        case .failed, .unsupported: "不可用"
        }
    }
}

enum MenuBarUpdateText {
    static func text(
        for state: DashboardLoadState,
        calendar: Calendar = .current
    ) -> String {
        switch state {
        case .loading:
            "正在载入"
        case .loaded(let snapshot, let summary):
            snapshotText(snapshot, summary: summary, calendar: calendar)
        case .empty:
            "未检测到本地数据"
        case .stale(let snapshot, let summary, _):
            "部分数据待更新 · \(snapshotText(snapshot, summary: summary, calendar: calendar))"
        case .failed(let message), .unsupported(let message):
            message
        }
    }

    private static func snapshotText(
        _ snapshot: DashboardSnapshot,
        summary: SourceSummary,
        calendar: Calendar
    ) -> String {
        let statusText = snapshot.updatedText == "刚刚刷新" ? "刚刚更新" : snapshot.updatedText
        guard let refreshedAt = summary.lastSuccessfulRefresh else { return statusText }

        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "HH:mm"
        return "\(statusText) · \(formatter.string(from: refreshedAt))"
    }
}

enum MenuBarQuotaResetText {
    static func text(for quota: QuotaSnapshot, now: Date = Date()) -> String {
        quota.detailedResetDescription(now: now) ?? "\(quota.resetText) 重置"
    }
}

enum MenuBarQuotaTimingText {
    static func text(for quota: QuotaSnapshot, now: Date = Date()) -> String {
        let resetText = MenuBarQuotaResetText.text(for: quota, now: now)
        guard let observationText = quota.observationSource == nil
            ? quota.observationDescription(now: now) : quota.sourceObservationDescription(now: now) else {
            return resetText
        }
        return "\(resetText) · \(observationText)"
    }
}

enum MenuBarOutputTokenRate {
    static func latest(for state: DashboardLoadState) -> OutputTokenRate? {
        switch state {
        case .loaded(let snapshot, _), .stale(let snapshot, _, _):
            guard let rate = snapshot.outputTokenRate, rate.tokensPerSecond != nil else { return nil }
            return rate
        case .loading, .empty, .failed, .unsupported:
            return nil
        }
    }
}

struct MenuBarUnavailableContent: Equatable {
    let title: String
    let description: String
    let systemImage: String
    let showsRefresh: Bool

    static func content(for state: DashboardLoadState) -> MenuBarUnavailableContent? {
        switch state {
        case .loading:
            MenuBarUnavailableContent(
                title: "正在载入本地数据",
                description: "CodexVista 正在读取本地统计。",
                systemImage: "chart.bar.doc.horizontal",
                showsRefresh: false
            )
        case .empty:
            MenuBarUnavailableContent(
                title: "未检测到本地数据",
                description: "使用 Codex 或 Antigravity 后重新刷新即可查看 Token 用量。",
                systemImage: "tray",
                showsRefresh: true
            )
        case .failed(let message):
            MenuBarUnavailableContent(
                title: "暂时无法读取数据",
                description: message,
                systemImage: "exclamationmark.triangle",
                showsRefresh: true
            )
        case .unsupported(let message):
            MenuBarUnavailableContent(
                title: "数据格式暂不兼容",
                description: message,
                systemImage: "doc.badge.ellipsis",
                showsRefresh: true
            )
        case .loaded, .stale:
            nil
        }
    }
}

enum MenuBarSummaryLayout: Equatable {
    case sideBySide
    case stacked

    static func layout(forQuotaCount count: Int) -> MenuBarSummaryLayout {
        count > 1 ? .stacked : .sideBySide
    }
}

struct MenuBarQuotaGroup: Identifiable {
    let provider: UsageProvider
    let quotas: [QuotaSnapshot]

    var id: String { provider.rawValue }

    static func groups(channel: UsageChannel, quotas: [QuotaSnapshot]) -> [MenuBarQuotaGroup] {
        [UsageProvider.codex, .antigravity]
            .filter { channel.includes($0) }
            .map { provider in
                MenuBarQuotaGroup(provider: provider, quotas: quotas.filter { $0.provider == provider })
            }
    }
}

private struct MenuBarContentHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

struct MenuBarAdaptiveScrollView<Content: View>: View {
    let screenHeight: CGFloat
    private let content: Content
    private let onHeightChange: () -> Void
    @State private var contentHeight: CGFloat = 0

    init(screenHeight: CGFloat, onHeightChange: @escaping () -> Void = {}, @ViewBuilder content: () -> Content) {
        self.screenHeight = screenHeight
        self.onHeightChange = onHeightChange
        self.content = content()
    }

    var body: some View {
        ScrollView {
            content.background {
                GeometryReader { geometry in
                    Color.clear.preference(key: MenuBarContentHeightKey.self, value: geometry.size.height)
                }
            }
        }
        .scrollIndicators(.automatic)
        .frame(height: min(contentHeight > 0 ? contentHeight : 270, max(160, screenHeight - 180)))
        .onPreferenceChange(MenuBarContentHeightKey.self) { height in
            guard abs(contentHeight - height) > 0.5 else { return }
            contentHeight = height
            onHeightChange()
        }
    }
}

struct MenuBarPopoverView: View {
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(AppPreferenceKeys.showsFiveHourQuota) private var showsFiveHourQuota = true
    @AppStorage(AppPreferenceKeys.showsWeeklyQuota) private var showsWeeklyQuota = true
    @AppStorage(AppPreferenceKeys.antigravityPlan) private var antigravityPlanRaw = AntigravityPlanPreference.unspecified.rawValue

    let store: DashboardStore
    let updateService: AppUpdateService
    private let onOpenDashboard: (() -> Void)?
    private let onOpenSettings: (() -> Void)?
    private let onContentHeightChange: () -> Void
    private let screenHeight: CGFloat
    @State private var showsDetails = false
    @State private var quotaRange: MenuBarQuotaRange = .today

    private var visibleQuotas: [QuotaSnapshot] {
        store.snapshot?.visibleQuotas(showsFiveHour: showsFiveHourQuota, showsWeekly: showsWeeklyQuota) ?? []
    }

    private func missingAntigravityWeeklyText(in quotas: [QuotaSnapshot]) -> String? {
        guard showsWeeklyQuota, !quotas.contains(where: { $0.window == .weekly }) else { return nil }
        return "7d 暂无额度数据"
    }

    init(
        store: DashboardStore,
        updateService: AppUpdateService,
        screenHeight: CGFloat = NSScreen.main?.visibleFrame.height ?? 800,
        onContentHeightChange: @escaping () -> Void = {},
        onOpenDashboard: (() -> Void)? = nil,
        onOpenSettings: (() -> Void)? = nil
    ) {
        self.store = store
        self.updateService = updateService
        self.screenHeight = screenHeight
        self.onContentHeightChange = onContentHeightChange
        self.onOpenDashboard = onOpenDashboard
        self.onOpenSettings = onOpenSettings
    }

    var body: some View {
        CodexVistaGlassGroup(spacing: 10) {
            VStack(spacing: 10) {
                header
                MenuBarAdaptiveScrollView(screenHeight: screenHeight, onHeightChange: onContentHeightChange) {
                    VStack(spacing: 10) {
                        popoverContent
                        if store.snapshot != nil {
                            Button {
                                showsDetails.toggle()
                                quotaRange = .today
                            } label: {
                                Label(showsDetails ? "收起趋势与构成" : "展开趋势与构成", systemImage: showsDetails ? "chevron.up" : "chevron.down")
                                    .frame(maxWidth: .infinity, minHeight: 24)
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(CodexVistaTheme.dashboardAccent)
                        }
                    }
                }
                if showsUpdateStatus { updateStatus }
                footerActions
            }
        }
        .padding(16)
        .frame(width: 390)
        .background { CodexVistaBackdrop() }
        .foregroundStyle(CodexVistaTheme.dashboardPrimaryText)
        .onChange(of: showsUpdateStatus) { _, _ in onContentHeightChange() }
        .task { await store.start() }
        .task(id: store.isAutomaticRefreshEnabled) {
            await store.refreshWhileMenuBarIsPresented()
        }
    }

    private var showsUpdateStatus: Bool {
        switch updateService.state {
        case .idle, .upToDate: false
        case .checking, .available, .downloading, .ready, .failed: true
        }
    }

    private var updateStatus: some View {
        HStack(spacing: 8) {
            Image(systemName: updateStatusSymbol)
                .foregroundStyle(updateStatusColor)

            VStack(alignment: .leading, spacing: 1) {
                Text(updateStatusTitle)
                    .font(.caption.weight(.medium))
            }

            Spacer(minLength: 8)

            updateStatusControl
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .help(Text(verbatim: "当前版本 v\(updateService.currentVersion)"))
    }

    @ViewBuilder
    private var updateStatusControl: some View {
        switch updateService.state {
        case .checking:
            ProgressView()
                .controlSize(.small)
        case .available:
            HStack(spacing: 6) {
                Button("手动下载") { updateService.openReleasePage() }
                    .buttonStyle(.plain)
                    .foregroundStyle(CodexVistaTheme.dashboardMutedText)
                Button("更新") {
                    Task { await updateService.updateNow() }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        case .downloading:
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text("下载中")
                    .font(.caption)
                    .foregroundStyle(CodexVistaTheme.dashboardMutedText)
            }
        case .ready:
            Button("打开安装包") {
                Task { await updateService.updateNow() }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        case .idle, .upToDate, .failed:
            Button("检查更新") {
                Task { await updateService.checkForUpdates() }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
    }

    private var updateStatusTitle: String {
        switch updateService.state {
        case .idle: "软件更新"
        case .checking: "正在检查更新"
        case .upToDate: "已是最新版本"
        case .available(let release): "新版本 v\(release.version) 可用"
        case .downloading(let release): "正在下载 v\(release.version)"
        case .ready(let release, _): "v\(release.version) 已下载"
        case .failed: "暂时无法检查更新"
        }
    }

    private var updateStatusSymbol: String {
        switch updateService.state {
        case .available, .ready: "arrow.down.circle.fill"
        case .failed: "exclamationmark.triangle.fill"
        case .upToDate: "checkmark.circle.fill"
        case .idle, .checking, .downloading: "arrow.triangle.2.circlepath"
        }
    }

    private var updateStatusColor: Color {
        switch updateService.state {
        case .available, .ready: CodexVistaTheme.accent
        case .failed: .orange
        case .upToDate: .green
        case .idle, .checking, .downloading: CodexVistaTheme.dashboardMutedText
        }
    }

    @ViewBuilder
    private var popoverContent: some View {
        if store.selectedChannel == .noneSelected {
            unavailableCard(MenuBarUnavailableContent(
                title: "未选择渠道", description: "选择 Codex 或 Antigravity 查看用量。",
                systemImage: "line.3.horizontal.decrease.circle", showsRefresh: false
            ))
        } else if let content = MenuBarUnavailableContent.content(for: store.state) {
            unavailableCard(content)
        } else if let snapshot = store.snapshot {
            ForEach(MenuBarQuotaGroup.groups(channel: snapshot.channel, quotas: visibleQuotas)) { group in
                usageCard(group)
            }
            todayCard
        }
    }

    private func unavailableCard(_ content: MenuBarUnavailableContent) -> some View {
        VStack(spacing: 9) {
            Image(systemName: content.systemImage)
                .font(.system(size: 24, weight: .medium))
                .foregroundStyle(unavailableIconColor)

            Text(content.title)
                .font(CodexVistaTheme.headingFont(size: 13))

            Text(content.description)
                .font(.caption)
                .foregroundStyle(CodexVistaTheme.dashboardMutedText)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            if content.showsRefresh {
                Button("重新刷新", systemImage: "arrow.clockwise") {
                    Task { await store.refresh() }
                }
                .buttonStyle(.bordered)
                .disabled(store.isRefreshing || store.isChannelLoading)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 136)
        .dashboardCard(padding: 14)
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image("MenuBarIcon")
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .frame(width: 21.5, height: 21.5)
                .foregroundStyle(.white)
                .padding(6.5)
                .background(CodexVistaTheme.brandGradient, in: RoundedRectangle(cornerRadius: CodexVistaTheme.cornerRadius(8)))

            VStack(alignment: .leading, spacing: 3) {
                Text("CodexVista")
                    .font(CodexVistaTheme.headingFont(size: 14.5))
                Text(store.selectedChannel == .noneSelected ? "请选择渠道"
                    : store.isChannelLoading ? "正在更新渠道数据" : MenuBarUpdateText.text(for: store.state))
                    .font(.system(size: 10.5))
                    .foregroundStyle(CodexVistaTheme.dashboardMutedText)
                    .lineLimit(1)
            }

            Spacer()

            UsageChannelPicker(store: store, compact: true)

            Button {
                Task { await store.refresh() }
            } label: {
                ZStack {
                    RoundedRectangle(cornerRadius: CodexVistaTheme.cornerRadius(8))
                        .fill(CodexVistaTheme.dashboardControlBackground)

                    if store.isRefreshing || store.isChannelLoading {
                        ProgressView()
                            .controlSize(.small)
                            .tint(CodexVistaTheme.accent)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 13, weight: .semibold))
                    }
                }
                .frame(width: 30, height: 30)
            }
            .buttonStyle(.plain)
            .disabled(store.isRefreshing || store.isChannelLoading)
            .accessibilityLabel(store.isRefreshing ? "正在刷新" : store.isChannelLoading ? "正在更新渠道数据" : "刷新")
            .help(store.isRefreshing ? "正在刷新" : store.isChannelLoading ? "正在更新渠道数据" : "刷新")
        }
    }

    private func usageCard(_ group: MenuBarQuotaGroup) -> some View {
        VStack(spacing: 12) {
            HStack {
                HStack(spacing: 6) {
                    if group.provider == .codex {
                        Image("CodexIcon")
                            .resizable()
                            .scaledToFit()
                            .frame(width: 18, height: 18)
                    } else {
                        Image(systemName: "sparkles")
                    }
                    TimelineView(.periodic(from: .now, by: 60)) { context in
                        let title = group.provider == .codex
                            ? "Codex · \(store.snapshot?.planName ?? "未检测到")"
                            : AntigravityPlanPreference.resolved(from: antigravityPlanRaw).providerLabel(
                                "Antigravity", inference: store.snapshot?.antigravityPlanInference, at: context.date
                            )
                        Text(title)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .help(title)
                    }
                }
                .font(CodexVistaTheme.headingFont(size: 13))
                Spacer()
            }

            quotaSection(group)

            if let snapshot = store.snapshot,
               group.provider == .codex,
               group.quotas.contains(where: { $0.window == .weekly }) {
                HStack {
                    LabeledContent(quotaRange == .today ? "Codex 今日额度消耗" : "Codex 近 7 日额度消耗") {
                        Text(quotaRange.consumption(in: snapshot).formatted)
                            .font(CodexVistaTheme.metricFont(size: 16))
                            .foregroundStyle(CodexVistaTheme.dashboardAccent)
                            .monospacedDigit()
                    }
                    .font(.caption)
                    .accessibilityElement(children: .combine)
                    .help(QuotaConsumption.help)
                    if showsDetails {
                        Picker("趋势范围", selection: $quotaRange) {
                            Text("今日").tag(MenuBarQuotaRange.today)
                            Text("7 日").tag(MenuBarQuotaRange.sevenDays)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 112)
                    }
                }
                if showsDetails {
                    Divider().overlay(CodexVistaTheme.dashboardBorder)
                    MenuBarQuotaHistoryChart(history: snapshot.quotaHistory, timeRange: quotaRange)
                }
            }
        }
        .dashboardCard(padding: 14)
    }

    private var todayCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 16) {
                todayTokenSummary
                    .frame(maxWidth: .infinity, alignment: .leading)
                tokenRateSummary
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            if showsDetails {
                Divider().overlay(CodexVistaTheme.dashboardBorder)
                TokenCompositionView(breakdown: store.snapshot?.breakdown,
                                     total: store.snapshot?.todayTokens,
                                     compact: true)
            }
        }
        .dashboardCard(padding: 14)
    }

    private var footerActions: some View {
        HStack(spacing: 10) {
            Button("打开看板", systemImage: "square.grid.2x2") {
                if let onOpenDashboard {
                    onOpenDashboard()
                } else {
                    openWindow(id: "dashboard")
                }
                NSApp.activate(ignoringOtherApps: true)
            }
            .buttonStyle(.borderedProminent)

            Button("设置", systemImage: "gearshape") {
                if let onOpenSettings {
                    onOpenSettings()
                } else {
                    openSettings()
                }
                NSApp.activate(ignoringOtherApps: true)
            }
            .buttonStyle(.bordered)

            Spacer(minLength: 0)

            Divider()
                .frame(height: 18)

            Button(role: .destructive) {
                NSApp.terminate(nil)
            } label: {
                Label("退出", systemImage: "power")
            }
            .buttonStyle(.plain)
            .foregroundStyle(CodexVistaTheme.dashboardMutedText)
            .help("退出 CodexVista")
        }
    }

    private var todayTokenSummary: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("今日总 Token")
                .font(.caption)
                .foregroundStyle(CodexVistaTheme.dashboardMutedText)

            todayTokenValue
        }
        .accessibilityElement(children: .combine)
    }

    private var todayTokenValue: some View {
        Text(store.snapshot.map { TokenFormatter.compact($0.todayTokens) } ?? "--")
            .font(CodexVistaTheme.metricFont(size: 20))
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.75)
    }

    private var tokenRateSummary: some View {
        let rate = MenuBarOutputTokenRate.latest(for: store.state)
        return VStack(alignment: .trailing, spacing: 4) {
            Text("最近输出速率")
                .font(.caption)
                .foregroundStyle(CodexVistaTheme.dashboardMutedText)

            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(rate?.tokensPerSecond.map(TokenFormatter.rate) ?? "—")
                    .font(CodexVistaTheme.metricFont(size: 20))
                    .monospacedDigit()
                Text("Token/s")
                    .font(.caption)
                    .foregroundStyle(CodexVistaTheme.dashboardMutedText)
                TokenRateInfoButton(explanation: .latestReply(completedAt: rate?.measuredAt))
            }
            .lineLimit(1)
            .minimumScaleFactor(0.75)
        }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private func quotaSection(_ group: MenuBarQuotaGroup) -> some View {
        let quotas = group.quotas
        let missingWeeklyText = group.provider == .antigravity ? missingAntigravityWeeklyText(in: quotas) : nil

        if quotas.isEmpty {
            HStack(spacing: 8) {
                Image(systemName: "gauge.with.dots.needle.33percent")
                    .font(CodexVistaTheme.headingFont(size: 13))
                    .foregroundStyle(CodexVistaTheme.dashboardMutedText)

                VStack(alignment: .leading, spacing: 3) {
                    Text(!showsFiveHourQuota && !showsWeeklyQuota ? "额度显示已关闭" : "暂无可用额度数据")
                        .font(.subheadline.weight(.semibold))
                    Text(!showsFiveHourQuota && !showsWeeklyQuota
                         ? "在设置中启用额度显示" : missingWeeklyText ?? "等待官方额度数据")
                        .font(.caption)
                        .foregroundStyle(CodexVistaTheme.dashboardMutedText)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 62, alignment: .leading)
        } else {
            VStack(spacing: 10) {
                ForEach(quotas) { quota in
                    quotaColumn(quota, color: quotaColor(for: quota))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let missingWeeklyText {
                Text(missingWeeklyText)
                    .font(.caption2)
                    .foregroundStyle(CodexVistaTheme.dashboardMutedText)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func quotaColumn(_ quota: QuotaSnapshot, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text("\([quota.group, quota.title].compactMap { $0 }.joined(separator: " "))剩余")
                    .font(.caption)
                    .foregroundStyle(CodexVistaTheme.dashboardMutedText)
                Spacer(minLength: 6)
                Text("\(quota.remainingPercent)%")
                    .font(CodexVistaTheme.metricFont(size: 16))
                    .monospacedDigit()
                    .foregroundStyle(color)
            }

            ProgressView(value: quota.remaining)
                .tint(color)
                .controlSize(.mini)

            Text(MenuBarQuotaTimingText.text(for: quota))
                .font(.caption)
                .foregroundStyle(CodexVistaTheme.dashboardMutedText)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .allowsTightening(true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(quota.sourceObservationDescription() ?? "额度信息来自最近一次本地观测")
    }

    private func quotaColor(for quota: QuotaSnapshot) -> Color {
        quota.provider == .codex ? CodexVistaTheme.accent : CodexVistaTheme.accentBlue
    }

    private var unavailableIconColor: Color {
        switch store.state {
        case .failed, .unsupported:
            .red
        case .stale:
            .orange
        case .loading, .empty, .loaded:
            CodexVistaTheme.popoverPrimary
        }
    }
}

enum MenuBarQuotaRange: Hashable {
    case today
    case sevenDays

    func consumption(in snapshot: DashboardSnapshot) -> QuotaConsumption {
        switch self {
        case .today: snapshot.todayQuotaConsumption
        case .sevenDays: snapshot.rollingSevenDayQuotaConsumption
        }
    }
}

struct MenuBarQuotaHistoryChart: View {
    let history: QuotaHistorySnapshot
    let timeRange: MenuBarQuotaRange
    @State private var hoveredDate: Date?

    private var visibleHistory: QuotaHistorySnapshot {
        timeRange == .today ? history.today(now: history.end) : history
    }

    private func changeDescription(_ change: QuotaHistorySnapshot.PointChange) -> String {
        let percentagePoints = abs(change.quotaDecreasePercentagePoints)
            .formatted(.number.precision(.fractionLength(1)))
        let quotaChange: String
        if change.quotaDecreasePercentagePoints > 0.0001 {
            quotaChange = "额度减少 \(percentagePoints) 个百分点"
        } else if change.quotaDecreasePercentagePoints < -0.0001 {
            quotaChange = "额度回升 \(percentagePoints) 个百分点"
        } else {
            quotaChange = "额度持平"
        }
        return "较上一节点 · \(quotaChange) · Token 增加 \(change.tokenIncrease.formatted())"
    }

    var body: some View {
        let displayedHistory = visibleHistory
        let tokenMaximum = displayedHistory.points.map(\.tokens).max() ?? 0
        let selectedIndex = hoveredDate.flatMap { hoveredDate in
            displayedHistory.points.indices.min {
                abs(displayedHistory.points[$0].observedAt.timeIntervalSince(hoveredDate)) <
                    abs(displayedHistory.points[$1].observedAt.timeIntervalSince(hoveredDate))
            }
        }
        let selected = selectedIndex.map { displayedHistory.points[$0] }
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("额度趋势")
                    .font(CodexVistaTheme.headingFont(size: 12))
                Spacer()
                Text("● 剩余 %")
                    .font(.system(size: 10))
                    .foregroundStyle(CodexVistaTheme.dashboardAccent)
                if tokenMaximum > 0 {
                    Text("● 周期 Token")
                        .font(.system(size: 10))
                        .foregroundStyle(CodexVistaTheme.dashboardCachedInput)
                }
            }
            Group {
                if displayedHistory.points.isEmpty {
                    Text(timeRange == .today ? "今日暂无额度观测" : "近 7 天暂无额度观测")
                        .font(.caption)
                        .foregroundStyle(CodexVistaTheme.dashboardMutedText)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    Chart {
                        ForEach(displayedHistory.points) { point in
                            LineMark(
                                x: .value("时间", point.observedAt),
                                y: .value("剩余额度", point.remaining * 100),
                                series: .value("序列", "quota")
                            )
                            .interpolationMethod(.monotone)
                            .foregroundStyle(CodexVistaTheme.dashboardAccent)
                            PointMark(x: .value("时间", point.observedAt), y: .value("剩余额度", point.remaining * 100))
                                .symbolSize(7)
                                .foregroundStyle(CodexVistaTheme.dashboardAccent)
                        }
                        if tokenMaximum > 0 {
                            ForEach(displayedHistory.points) { point in
                                LineMark(
                                    x: .value("时间", point.observedAt),
                                    y: .value("周期累计 Token", Double(point.tokens) / Double(tokenMaximum) * 100),
                                    series: .value("序列", "token")
                                )
                                .interpolationMethod(.monotone)
                                .lineStyle(StrokeStyle(lineWidth: 1.5))
                                .foregroundStyle(CodexVistaTheme.dashboardCachedInput)
                            }
                        }
                        if let selected {
                            RuleMark(x: .value("时间", selected.observedAt))
                                .foregroundStyle(CodexVistaTheme.dashboardMutedText.opacity(0.5))
                            PointMark(x: .value("时间", selected.observedAt), y: .value("剩余额度", selected.remaining * 100))
                                .symbolSize(30)
                                .foregroundStyle(CodexVistaTheme.dashboardAccent)
                            if tokenMaximum > 0 {
                                PointMark(
                                    x: .value("时间", selected.observedAt),
                                    y: .value("周期累计 Token", Double(selected.tokens) / Double(tokenMaximum) * 100)
                                )
                                .symbolSize(30)
                                .foregroundStyle(CodexVistaTheme.dashboardCachedInput)
                            }
                        }
                    }
                    .chartXScale(domain: displayedHistory.chartDomain)
                    .chartYScale(domain: 0...100)
                    .chartYAxis {
                        AxisMarks(position: .leading, values: [0, 50, 100]) { value in
                            AxisGridLine()
                            AxisValueLabel { Text("\(value.as(Int.self) ?? 0)%").font(.system(size: 9)) }
                        }
                        if tokenMaximum > 0 {
                            AxisMarks(position: .trailing, values: [0, 50, 100]) { value in
                                AxisValueLabel {
                                    let tokens = Int64(Double(tokenMaximum) * Double(value.as(Int.self) ?? 0) / 100)
                                    Text(TokenFormatter.compact(Int(clamping: tokens)))
                                        .font(.system(size: 9))
                                }
                            }
                        }
                    }
                    .chartXAxis {
                        if timeRange == .today {
                            AxisMarks(values: .stride(by: .hour, count: 2)) { value in
                                if let date = value.as(Date.self),
                                   date <= displayedHistory.end.addingTimeInterval(-45 * 60) {
                                    AxisValueLabel(format: .dateTime.hour())
                                        .font(.system(size: 9))
                                }
                            }
                        } else {
                            AxisMarks(values: .stride(by: .day, count: 2)) { value in
                                if let date = value.as(Date.self),
                                   date <= displayedHistory.end.addingTimeInterval(-24 * 60 * 60) {
                                    AxisValueLabel(format: .dateTime.month().day())
                                        .font(.system(size: 9))
                                }
                            }
                        }
                    }
                    .chartOverlay { proxy in
                        GeometryReader { geometry in
                            Rectangle().fill(.clear).contentShape(Rectangle())
                                .onContinuousHover { phase in
                                    switch phase {
                                    case .active(let location):
                                        guard let plot = proxy.plotFrame else { return }
                                        let frame = geometry[plot]
                                        hoveredDate = frame.contains(location)
                                            ? proxy.value(atX: location.x - frame.minX, as: Date.self) : nil
                                    case .ended:
                                        hoveredDate = nil
                                    }
                                }
                        }
                    }
                }
            }
            .frame(height: 120)
            VStack(alignment: .leading, spacing: 2) {
                Text(selected.map {
                    $0.observedAt.formatted(.dateTime.month().day().hour().minute()) +
                        " · 剩余 " + TokenFormatter.percentage($0.remaining) +
                        (tokenMaximum > 0 ? " · 周期累计 " + TokenFormatter.compact(Int(clamping: $0.tokens)) + " Token" : "")
                } ?? "本地观测 · 按变动节点连线")
                    .lineLimit(1)
                if let selectedIndex {
                    Text(displayedHistory.changeFromPrevious(at: selectedIndex).map(changeDescription)
                         ?? (selectedIndex == 0 ? "本范围首个观测点" : "新周期首个观测点"))
                        .lineLimit(1)
                }
            }
            .font(.system(size: 9))
            .foregroundStyle(CodexVistaTheme.dashboardMutedText)
            .frame(maxWidth: .infinity, alignment: .leading)
            // Reserve both detail lines so selecting a point never resizes the popover.
            .frame(height: 28, alignment: .top)
        }
        .onChange(of: timeRange) { _, _ in hoveredDate = nil }
    }
}

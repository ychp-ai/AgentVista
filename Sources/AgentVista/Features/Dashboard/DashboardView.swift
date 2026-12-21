import AppKit
import Charts
import SwiftUI

enum DashboardRefreshBadge: Equatable {
    case success
    case warning
    case failure

    var symbolName: String {
        switch self {
        case .success: "checkmark.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .failure: "xmark.circle.fill"
        }
    }
}

enum DashboardRefreshStatus: Equatable {
    case refreshed(String)
    case warning(String)

    static func resolve(from state: DashboardLoadState) -> DashboardRefreshStatus? {
        switch state {
        case .loaded(let snapshot, _):
            return .refreshed(snapshot.updatedText)
        case .stale(_, _, let message):
            return .warning(message)
        case .loading, .empty, .failed, .unsupported:
            return nil
        }
    }

    var badge: DashboardRefreshBadge {
        switch self {
        case .refreshed: .success
        case .warning: .warning
        }
    }

    var buttonHelp: String {
        switch self {
        case .refreshed(let text): "\(text)，点击再次刷新"
        case .warning(let message): "\(message) 点击重试刷新"
        }
    }
}

struct DashboardView: View {
    let store: DashboardStore
    @AppStorage(AppPreferenceKeys.keepsDashboardOnTop) private var keepsDashboardOnTop = false

    var body: some View {
        Group {
            if store.selectedChannel == .noneSelected {
                ContentUnavailableView(
                    "未选择渠道",
                    systemImage: "line.3.horizontal.decrease.circle",
                    description: Text("选择 Codex 或 Antigravity 查看用量。")
                )
                .frame(
                    minWidth: DashboardWindowLayout.baseExpandedContentSize.width,
                    minHeight: DashboardWindowLayout.baseExpandedContentSize.height
                )
                .background(AgentVistaTheme.dashboardBackground)
            } else {
                switch store.state {
                case .loading:
                    DashboardLoadingView()
                case .loaded(let snapshot, _):
                    DashboardContentView(snapshot: snapshot)
                case .empty:
                    unavailableView(
                        "未检测到本地数据",
                        systemImage: "tray",
                        description: "使用 Codex 或 Antigravity 后刷新即可查看 Token 用量。"
                    )
                case .stale(let snapshot, _, _):
                    DashboardContentView(snapshot: snapshot)
                case .failed(let message):
                    unavailableView(
                        "暂时无法载入数据",
                        systemImage: "exclamationmark.triangle",
                        description: message
                    )
                case .unsupported(let message):
                    unavailableView(
                        "Codex 数据格式暂不兼容",
                        systemImage: "doc.badge.ellipsis",
                        description: message
                    )
                }
            }
        }
        .task { await store.start() }
        .background {
            AgentVistaBackdrop()
        }
        .background(DashboardWindowSizingBridge(
            expandedContentSize: DashboardWindowLayout.expandedContentSize(
                hasSubscriptionCycle: store.snapshot?.subscriptionCycle != nil
            )
        ))
        .background(DashboardWindowChromeBridge())
        .toolbar {
            dashboardToolbar
        }
    }

    @ToolbarContentBuilder
    private var dashboardToolbar: some ToolbarContent {
        if #available(macOS 26.0, *) {
            ToolbarSpacer(.flexible, placement: .primaryAction)
            dashboardToolbarItems
                .sharedBackgroundVisibility(.hidden)
        } else {
            dashboardToolbarItems
        }
    }

    @ToolbarContentBuilder
    private var dashboardToolbarItems: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            UsageChannelButton(store: store, provider: .codex, compact: false)
            UsageChannelButton(store: store, provider: .antigravity, compact: false)

            Button {
                Task { await store.refresh() }
            } label: {
                DashboardRefreshButtonLabel(
                    isRefreshing: store.isRefreshing || store.isChannelLoading,
                    badge: refreshButtonBadge
                )
                .accessibilityHidden(true)
            }
            .disabled(store.isRefreshing || store.isChannelLoading)
            .keyboardShortcut("r", modifiers: .command)
            .accessibilityLabel(refreshButtonAccessibilityLabel)
            .accessibilityHint(refreshButtonHelp)
            .help(refreshButtonTooltipText)

            SettingsLink {
                Label("设置", systemImage: "gearshape")
                    .labelStyle(.iconOnly)
                    .frame(width: 16, height: 16)
            }
            .help("设置")

            Button {
                keepsDashboardOnTop.toggle()
            } label: {
                Image(systemName: keepsDashboardOnTop ? "pin.fill" : "pin")
                    .foregroundStyle(keepsDashboardOnTop ? Color.accentColor : Color.primary)
                    .frame(width: 16, height: 16)
            }
            .accessibilityLabel(keepsDashboardOnTop ? "取消看板置顶" : "置顶看板")
            .accessibilityValue(keepsDashboardOnTop ? "已置顶" : "未置顶")
            .accessibilityAddTraits(keepsDashboardOnTop ? .isSelected : [])
            .help(keepsDashboardOnTop ? "取消看板置顶" : "置顶看板")
        }
    }

    private var refreshButtonStatus: DashboardRefreshStatus? {
        DashboardRefreshStatus.resolve(from: store.state)
    }

    private var refreshButtonBadge: DashboardRefreshBadge? {
        guard !store.isRefreshing && !store.isChannelLoading else { return nil }
        if let refreshButtonStatus {
            return refreshButtonStatus.badge
        }
        return switch store.state {
        case .failed: .failure
        case .unsupported: .warning
        case .loading, .loaded, .empty, .stale: nil
        }
    }

    private var refreshButtonHelp: String {
        if store.isRefreshing {
            return "正在重新读取本机数据"
        }
        if store.isChannelLoading {
            return "正在更新所选渠道的数据"
        }
        if let refreshButtonStatus {
            return refreshButtonStatus.buttonHelp
        }
        return switch store.state {
        case .failed(let message), .unsupported(let message):
            "\(message) 点击重试刷新"
        case .loading, .loaded, .empty, .stale:
            "刷新本机数据"
        }
    }

    private var refreshButtonTooltipTitle: String {
        if store.isRefreshing {
            return "正在刷新"
        }
        if store.isChannelLoading {
            return "正在更新渠道"
        }
        return switch store.state {
        case .loaded: "数据已刷新"
        case .stale: "部分数据未刷新"
        case .failed: "刷新失败"
        case .unsupported: "数据格式不兼容"
        case .loading, .empty: "刷新看板数据"
        }
    }

    private var refreshButtonTooltipText: String {
        "\(refreshButtonTooltipTitle)\n\(refreshButtonHelp)\n快捷键 ⌘R"
    }

    private var refreshButtonAccessibilityLabel: String {
        if store.isRefreshing {
            return "正在刷新本机数据"
        }
        if store.isChannelLoading {
            return "正在更新渠道数据"
        }
        return switch store.state {
        case .loaded(let snapshot, _): "\(snapshot.updatedText)，再次刷新"
        case .stale: "部分数据未刷新，重试"
        case .failed: "刷新失败，重试"
        case .unsupported: "数据格式不兼容，重试刷新"
        case .loading, .empty: "刷新本机数据"
        }
    }

    private func unavailableView(
        _ title: String,
        systemImage: String,
        description: String
    ) -> some View {
        ContentUnavailableView {
            Label(title, systemImage: systemImage)
        } description: {
            Text(description)
        } actions: {
            Button("刷新数据") { Task { await store.refresh() } }
                .disabled(store.isRefreshing || store.isChannelLoading)
            SettingsLink { Text("打开设置") }
        }
        .frame(
            minWidth: DashboardWindowLayout.baseExpandedContentSize.width,
            minHeight: DashboardWindowLayout.baseExpandedContentSize.height
        )
        .background(AgentVistaTheme.dashboardBackground)
    }
}

struct UsageChannelPicker: View {
    let store: DashboardStore
    var compact = false

    var body: some View {
        HStack(spacing: 6) {
            UsageChannelButton(store: store, provider: .codex, compact: compact)
            UsageChannelButton(store: store, provider: .antigravity, compact: compact)
        }
        .fixedSize()
    }
}

private struct UsageChannelButton: View {
    let store: DashboardStore
    let provider: UsageProvider
    let compact: Bool

    private var title: String {
        provider == .codex ? "Codex" : "Antigravity"
    }

    private var selected: Bool {
        store.selectedChannel.includes(provider)
    }

    var body: some View {
        Button {
            store.toggleChannel(provider)
        } label: {
            HStack(spacing: 4) {
                if provider == .codex {
                    Image("CodexIcon")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 13, height: 13)
                        .accessibilityHidden(true)
                } else {
                    Image(systemName: "sparkles")
                        .font(.system(size: 11, weight: .semibold))
                        .accessibilityHidden(true)
                }
                Text(title)
            }
            .font(.system(size: compact ? 10 : 11, weight: .medium))
            .foregroundStyle(selected ? AgentVistaTheme.dashboardAccent : AgentVistaTheme.dashboardMutedText)
            .padding(.horizontal, compact ? 6 : 8)
            .frame(height: 26)
            .background(selected ? AgentVistaTheme.dashboardAccent.opacity(0.13) : .clear,
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(selected ? AgentVistaTheme.dashboardAccent.opacity(0.55)
                            : AgentVistaTheme.dashboardBorder, lineWidth: 0.8)
            }
            .opacity(selected ? 1 : 0.7)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: title + "渠道"))
        .accessibilityValue(selected ? "已选中" : "未选中")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("usage-channel-\(provider.rawValue)")
        .help(selected ? "取消选择 \(title)" : "选择 \(title)")
    }
}

private struct DashboardRefreshButtonLabel: View {
    let isRefreshing: Bool
    let badge: DashboardRefreshBadge?

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            Group {
                if isRefreshing {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: "arrow.clockwise")
                }
            }
            .frame(width: 16, height: 16)

            if let badge, !isRefreshing {
                Image(systemName: badge.symbolName)
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(badgeColor(for: badge))
                    .background {
                        Circle()
                            .fill(Color(nsColor: .windowBackgroundColor))
                            .frame(width: 7, height: 7)
                    }
                    .offset(x: 3, y: 3)
            }
        }
        .frame(width: 18, height: 18)
    }

    private func badgeColor(for badge: DashboardRefreshBadge) -> Color {
        switch badge {
        case .success: .green
        case .warning: .orange
        case .failure: .red
        }
    }
}

private struct DashboardLoadingView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHighlighted = false

    var body: some View {
        ZStack {
            DashboardBackdrop()

            AgentVistaGlassGroup(spacing: 16) {
                VStack(alignment: .leading, spacing: 16) {
                    loadingOverview
                        .frame(height: DashboardWindowLayout.compactOverviewHeight)
                    loadingAnalytics
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 20)
            .padding(.top, 10)
        }
        .frame(
            minWidth: DashboardWindowLayout.baseExpandedContentSize.width,
            minHeight: DashboardWindowLayout.baseExpandedContentSize.height
        )
        .foregroundStyle(AgentVistaTheme.dashboardPrimaryText)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("正在载入本地统计")
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 1.15).repeatForever(autoreverses: true)) {
                isHighlighted = true
            }
        }
    }

    private var loadingOverview: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                DashboardLoadingBlock(width: 210, height: 20, isHighlighted: isHighlighted)
                Spacer()
                DashboardLoadingBlock(width: 90, height: 16, isHighlighted: isHighlighted)
            }
            HStack(spacing: 12) {
                ForEach(0..<5, id: \.self) { _ in
                    VStack(alignment: .leading, spacing: 8) {
                        DashboardLoadingBlock(width: 48, height: 12, isHighlighted: isHighlighted)
                        DashboardLoadingBlock(width: 78, height: 22, isHighlighted: isHighlighted)
                        DashboardLoadingBlock(width: 56, height: 10, isHighlighted: isHighlighted)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .dashboardPanel(padding: 14, strong: true)
    }

    private var loadingAnalytics: some View {
        VStack(spacing: 9) {
            HStack(spacing: 2) {
                ForEach(
                    Array(["今日任务", "用量趋势", "Skills / Tools", "项目用量"].enumerated()),
                    id: \.offset
                ) { index, title in
                    Text(title)
                        .font(.system(size: 11, weight: index == 0 ? .semibold : .medium))
                        .foregroundStyle(
                            index == 0
                                ? AgentVistaTheme.dashboardPrimaryText.opacity(0.76)
                                : AgentVistaTheme.dashboardMutedText.opacity(0.7)
                        )
                        .frame(width: index == 2 ? 102 : 82, height: 24)
                        .background {
                            if index == 0 {
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(AgentVistaTheme.dashboardSurfaceStrong.opacity(0.72))
                            }
                        }
                }
            }
            .padding(3)
            .background(
                AgentVistaTheme.dashboardControlBackground,
                in: RoundedRectangle(cornerRadius: 9, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .stroke(AgentVistaTheme.dashboardBorder.opacity(0.72))
            }
            .frame(height: 30)
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: "chart.xyaxis.line")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(AgentVistaTheme.dashboardAccent)
                    DashboardLoadingBlock(width: 76, height: 10, isHighlighted: isHighlighted)
                    Spacer()
                    DashboardLoadingBlock(width: 108, height: 9, isHighlighted: isHighlighted)
                }

                GeometryReader { geometry in
                    VStack(spacing: 12) {
                        ForEach(0..<5, id: \.self) { index in
                            HStack(spacing: 10) {
                                DashboardLoadingBlock(
                                    width: 24,
                                    height: 8,
                                    isHighlighted: isHighlighted
                                )
                                DashboardLoadingBlock(
                                    width: max(120, geometry.size.width * loadingBarFraction(index)),
                                    height: 8,
                                    isHighlighted: isHighlighted
                                )
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(
                AgentVistaTheme.dashboardTile.opacity(0.72),
                in: RoundedRectangle(cornerRadius: AgentVistaTheme.cornerRadius(12), style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: AgentVistaTheme.cornerRadius(12), style: .continuous)
                    .stroke(AgentVistaTheme.dashboardBorder.opacity(0.78))
            }
        }
        .dashboardPanel(padding: 10)
    }

    private func loadingBarFraction(_ index: Int) -> CGFloat {
        [0.74, 0.52, 0.82, 0.43, 0.64][index]
    }
}

private struct DashboardLoadingMetricTile: View {
    let index: Int
    let isHighlighted: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(AgentVistaTheme.dashboardControlBackground)
                    .frame(width: 26, height: 26)
                    .overlay {
                        Image(systemName: index < 2 ? "calendar" : "chart.bar.fill")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(AgentVistaTheme.dashboardAccent.opacity(0.72))
                    }
                DashboardLoadingBlock(width: 46, height: 10, isHighlighted: isHighlighted)
                Spacer()
                DashboardLoadingBlock(width: 72, height: 16, isHighlighted: isHighlighted)
            }

            Rectangle()
                .fill(AgentVistaTheme.dashboardBorder.opacity(0.72))
                .frame(height: 1)

            HStack {
                DashboardLoadingBlock(width: 64, height: 8, isHighlighted: isHighlighted)
                Spacer()
                DashboardLoadingBlock(width: 48, height: 8, isHighlighted: isHighlighted)
            }
            HStack {
                DashboardLoadingBlock(width: 54, height: 8, isHighlighted: isHighlighted)
                Spacer()
                DashboardLoadingBlock(width: 58, height: 8, isHighlighted: isHighlighted)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            AgentVistaTheme.dashboardTile.opacity(0.74),
            in: RoundedRectangle(cornerRadius: AgentVistaTheme.cornerRadius(12), style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: AgentVistaTheme.cornerRadius(12), style: .continuous)
                .stroke(AgentVistaTheme.dashboardBorder.opacity(0.78))
        }
    }
}

private struct DashboardLoadingBlock: View {
    let width: CGFloat
    let height: CGFloat
    let isHighlighted: Bool

    var body: some View {
        RoundedRectangle(cornerRadius: height / 2, style: .continuous)
            .fill(
                LinearGradient(
                    colors: [
                        AgentVistaTheme.dashboardControlBackground.opacity(0.74),
                        AgentVistaTheme.dashboardAccent.opacity(isHighlighted ? 0.16 : 0.07),
                        AgentVistaTheme.dashboardControlBackground.opacity(0.74)
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
            )
            .frame(width: width, height: height)
            .opacity(isHighlighted ? 1 : 0.72)
    }
}

private struct DashboardBackdrop: View {
    var body: some View { AgentVistaBackdrop() }
}

enum DashboardWindowLayout {
    static let compactOverviewHeight: CGFloat = 140
    static let standardOverviewHeight: CGFloat = 310
    static let subscriptionOverviewHeight: CGFloat = 310
    static let baseExpandedContentSize = CGSize(width: 920, height: 690)

    static func overviewHeight(hasSubscriptionCycle: Bool) -> CGFloat {
        hasSubscriptionCycle ? subscriptionOverviewHeight : standardOverviewHeight
    }

    static func expandedContentSize(hasSubscriptionCycle: Bool) -> CGSize {
        let additionalHeight = overviewHeight(hasSubscriptionCycle: hasSubscriptionCycle)
            - standardOverviewHeight
        return CGSize(
            width: baseExpandedContentSize.width,
            height: baseExpandedContentSize.height + additionalHeight
        )
    }

    static func targetExpandedContentSize(current: CGSize, requested: CGSize) -> CGSize {
        CGSize(width: max(current.width, requested.width), height: max(current.height, requested.height))
    }

    /// NSWindow content size can include the transparent toolbar; dashboard size cannot.
    static func windowContentSize(for usableSize: CGSize, contentSize: CGSize, layoutSize: CGSize) -> CGSize {
        CGSize(
            width: usableSize.width + max(0, contentSize.width - layoutSize.width),
            height: usableSize.height + max(0, contentSize.height - layoutSize.height)
        )
    }
}

private struct DashboardWindowSizingBridge: NSViewRepresentable {
    let expandedContentSize: CGSize

    func makeNSView(context: Context) -> DashboardWindowSizingView {
        let view = DashboardWindowSizingView()
        view.setLayout(expandedContentSize: expandedContentSize)
        return view
    }

    func updateNSView(_ nsView: DashboardWindowSizingView, context: Context) {
        nsView.setLayout(expandedContentSize: expandedContentSize)
    }
}

private struct DashboardWindowChromeBridge: NSViewRepresentable {
    func makeNSView(context: Context) -> DashboardWindowChromeView {
        DashboardWindowChromeView()
    }

    func updateNSView(_ nsView: DashboardWindowChromeView, context: Context) {
        nsView.hideWindowTitle()
    }
}

@MainActor
private final class DashboardWindowChromeView: NSView {
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        hideWindowTitle()
    }

    func hideWindowTitle() {
        window?.titleVisibility = .hidden
    }
}

@MainActor
final class DashboardWindowSizingView: NSView {
    private var requestedExpandedContentSize = DashboardWindowLayout.baseExpandedContentSize
    private weak var managedWindow: NSWindow?
    private var layoutObservation: NSKeyValueObservation?
    private var sizingUpdatePending = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard managedWindow !== window else { return }
        layoutObservation = nil
        managedWindow = window
        // SwiftUI may install or rebuild its toolbar after this view joins the window.
        layoutObservation = window?.observe(\.contentLayoutRect, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async { self?.scheduleSizingUpdate() }
        }
        scheduleSizingUpdate()
    }

    func setLayout(expandedContentSize: CGSize) {
        guard requestedExpandedContentSize != expandedContentSize else { return }
        requestedExpandedContentSize = expandedContentSize
        scheduleSizingUpdate()
    }

    private func scheduleSizingUpdate() {
        guard !sizingUpdatePending else { return }
        sizingUpdatePending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.sizingUpdatePending = false
            self.applyRequestedState()
        }
    }

    private func applyRequestedState() {
        guard let window, !window.styleMask.contains(.fullScreen) else { return }
        let layoutSize = window.contentLayoutRect.size
        guard layoutSize.width > 0, layoutSize.height > 0 else { return }
        var frame = window.frame
        let contentSize = window.contentRect(forFrameRect: frame).size
        let minimumContentSize = DashboardWindowLayout.windowContentSize(
            for: requestedExpandedContentSize, contentSize: contentSize, layoutSize: layoutSize
        )
        if window.contentMinSize != minimumContentSize {
            window.contentMinSize = minimumContentSize
        }
        let targetSize = DashboardWindowLayout.targetExpandedContentSize(
            current: layoutSize, requested: requestedExpandedContentSize
        )
        guard targetSize.width - layoutSize.width > 0.5 || targetSize.height - layoutSize.height > 0.5 else { return }

        let heightIncrease = targetSize.height - layoutSize.height
        frame.size.width += targetSize.width - layoutSize.width
        frame.size.height += heightIncrease
        frame.origin.y -= heightIncrease
        // Immediate sizing avoids overlapping animated resizes during loading/skin changes.
        window.setFrame(frame, display: true, animate: false)
    }
}

struct DashboardQuotaGroup: Identifiable {
    let provider: UsageProvider
    let quotas: [QuotaSnapshot]
    let unavailableText: String?

    var id: String { provider.rawValue }
    var itemCount: Int { quotas.count + (unavailableText == nil ? 0 : 1) }

    func limited(to maximum: Int) -> DashboardQuotaGroup {
        DashboardQuotaGroup(
            provider: provider,
            quotas: Array(quotas.prefix(maximum)),
            unavailableText: quotas.count < maximum ? unavailableText : nil
        )
    }

    static func groups(
        channel: UsageChannel,
        quotas: [QuotaSnapshot],
        showsWeekly: Bool
    ) -> [DashboardQuotaGroup] {
        [UsageProvider.codex, .antigravity].compactMap { provider in
            guard channel.includes(provider) else { return nil }
            let providerQuotas = quotas.filter { $0.provider == provider }
            let unavailableText: String?
            if provider == .antigravity && showsWeekly && !providerQuotas.contains(where: { $0.window == .weekly }) {
                unavailableText = "7d 暂无额度数据"
            } else if provider == .codex && providerQuotas.isEmpty {
                unavailableText = "暂无额度数据"
            } else {
                unavailableText = nil
            }
            guard !providerQuotas.isEmpty || unavailableText != nil else { return nil }
            return DashboardQuotaGroup(provider: provider, quotas: providerQuotas, unavailableText: unavailableText)
        }
    }
}

private struct DashboardQuotaContentHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct DashboardContentView: View {
    let snapshot: DashboardSnapshot
    @AppStorage(AppPreferenceKeys.showsFiveHourQuota) private var showsFiveHourQuota = true
    @AppStorage(AppPreferenceKeys.showsWeeklyQuota) private var showsWeeklyQuota = true
    @AppStorage(AppPreferenceKeys.antigravityPlan) private var antigravityPlanRaw = AntigravityPlanPreference.unspecified.rawValue
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var selectedRange = TrendRange.defaultRange
    @State private var selectedAnalyticsTab = DashboardAnalyticsTab.defaultTab
    @State private var selectedActivityRange = ActivityRange.defaultRange
    @State private var selectedProjectRange = ActivityRange.defaultRange
    @State private var selectedPeriodID = "today"
    @State private var showsExpandedOverview = true
    @State private var showsAllQuotas = false
    @State private var allQuotaContentHeight: CGFloat = 0

    private var visibleQuotas: [QuotaSnapshot] {
        snapshot.visibleQuotas(showsFiveHour: showsFiveHourQuota, showsWeekly: showsWeeklyQuota)
    }

    private var quotaGroups: [DashboardQuotaGroup] {
        DashboardQuotaGroup.groups(channel: snapshot.channel, quotas: visibleQuotas, showsWeekly: showsWeeklyQuota)
    }

    private var quotaUnavailableText: String {
        if !showsFiveHourQuota && !showsWeeklyQuota { return "额度显示已关闭" }
        return snapshot.channel.includes(.antigravity) ? "暂无 Antigravity 官方额度数据" : "暂无额度数据"
    }

    private var missingAntigravityWeeklyText: String? {
        guard snapshot.channel.includes(.antigravity), showsWeeklyQuota,
              !visibleQuotas.contains(where: { $0.provider == .antigravity && $0.window == .weekly })
        else { return nil }
        return "AGY 7d 暂无额度数据"
    }

    private var hasSubscriptionCycle: Bool {
        snapshot.subscriptionCycle != nil
    }

    private var overviewHeight: CGFloat {
        DashboardWindowLayout.overviewHeight(hasSubscriptionCycle: hasSubscriptionCycle)
    }

    private var expandedContentSize: CGSize {
        DashboardWindowLayout.expandedContentSize(hasSubscriptionCycle: hasSubscriptionCycle)
    }

    var body: some View {
        ZStack {
            DashboardBackdrop()

            AgentVistaGlassGroup(spacing: 16) {
                VStack(alignment: .leading, spacing: 16) {
                    if showsExpandedOverview {
                        VStack(spacing: 8) {
                            HStack {
                                Text("额度与周期概览")
                                    .font(AgentVistaTheme.headingFont(size: 12))
                                Spacer()
                                overviewDisclosure
                            }
                            overviewPanel.frame(height: overviewHeight)
                        }
                    } else {
                        compactOverview.frame(height: DashboardWindowLayout.compactOverviewHeight)
                    }
                    analyticsPanel.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 20)
            .padding(.top, 10)
        }
        .frame(
            minWidth: expandedContentSize.width,
            minHeight: expandedContentSize.height
        )
        .foregroundStyle(AgentVistaTheme.dashboardPrimaryText)
    }

    private var overviewPanel: some View {
        HStack(spacing: 16) {
            currentQuotaSection.frame(width: 280)
            Rectangle()
                .fill(AgentVistaTheme.dashboardBorder)
                .frame(width: 1)
            periodMetricsSection
        }
        .dashboardPanel(padding: 14, strong: true)
    }

    private var overviewDisclosure: some View {
        Button {
            showsExpandedOverview.toggle()
        } label: {
            Label(showsExpandedOverview ? "收起概览" : "展开概览",
                  systemImage: showsExpandedOverview ? "chevron.up" : "chevron.down")
        }
        .buttonStyle(.plain)
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(AgentVistaTheme.dashboardAccent)
        .padding(.vertical, 4)
        .accessibilityValue(showsExpandedOverview ? "已展开" : "已收起")
    }

    private var compactOverview: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 14) {
                Label("剩余额度", systemImage: "gauge.with.dots.needle.50percent")
                    .font(AgentVistaTheme.headingFont(size: 12))
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 14) {
                        if visibleQuotas.isEmpty {
                            Text(quotaUnavailableText).foregroundStyle(AgentVistaTheme.dashboardMutedText)
                        }
                        ForEach(visibleQuotas) { quota in
                            HStack(spacing: 6) {
                                Text("\(quota.compactTitle) · \(quota.remainingPercent)%")
                                    .font(AgentVistaTheme.metricFont(size: 16))
                                    .foregroundStyle(quotaColor(for: quota))
                                Text("\(quota.resetText)\(quota.resetAction)")
                                    .foregroundStyle(AgentVistaTheme.dashboardMutedText)
                            }
                            .monospacedDigit()
                            .help(quota.sourceObservationDescription() ?? "本地观测额度")
                            .accessibilityElement(children: .combine)
                        }
                        if !visibleQuotas.isEmpty, let missingAntigravityWeeklyText {
                            Text(missingAntigravityWeeklyText)
                                .foregroundStyle(AgentVistaTheme.dashboardMutedText)
                        }
                    }
                }
                if let period = selectedPeriod {
                    PeriodModelUsageControl(
                        periodTitle: period.title,
                        periodSubtitle: period.id == "subscriptionCycle"
                            ? snapshot.subscriptionCycle.map(subscriptionCycleRangeText) : nil,
                        ranking: snapshot.modelUsage.ranking(forPeriodID: period.id)
                    )
                }
                overviewDisclosure
            }
            .font(.system(size: 11))
            HStack(spacing: 6) {
                ForEach(snapshot.periods) { period in
                    periodSelector(period, compact: true)
                }
            }
        }
        .dashboardPanel(padding: 12, strong: true)
    }

    private var currentQuotaSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Label("额度使用", systemImage: "gauge.with.dots.needle.50percent")
                    .font(AgentVistaTheme.headingFont(size: 14))
                    .foregroundStyle(AgentVistaTheme.dashboardPrimaryText)

                Spacer(minLength: 8)

                if visibleQuotas.isEmpty || (quotaGroups.count == 1 && quotaGroups[0].itemCount == 1) {
                    quotaIdentityBadge
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("额度使用")

            if visibleQuotas.isEmpty {
                ContentUnavailableView(
                    quotaUnavailableText,
                    systemImage: "chart.donut"
                )
                .foregroundStyle(AgentVistaTheme.dashboardMutedText)
            } else if quotaGroups.count > 1 || quotaGroups.first?.itemCount != 1 {
                quotaGroupsOverview
            } else if AgentVistaTheme.isInk {
                VStack(spacing: 8) {
                    ForEach(visibleQuotas) { quota in
                        AgentVistaInkQuota(quota: quota, compact: visibleQuotas.count > 1)
                    }
                    Spacer(minLength: 4)
                    quotaResetList
                        .padding(.horizontal, 20)
                        .padding(.top, 6)
                    AgentVistaInkPainting()
                        .frame(height: visibleQuotas.count > 1 ? 44 : 68)
                        .overlay(alignment: .bottomTrailing) {
                            AgentVistaInkSeal().padding(.trailing, 4).padding(.bottom, 2)
                        }
                }
                .padding(.top, 8)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if AgentVistaTheme.skin == .xianxia {
                VStack(spacing: 16) {
                    AgentVistaXianxiaQuota(quotas: visibleQuotas)
                    quotaResetList
                        .padding(.top, 10)
                        .overlay(alignment: .top) {
                            Rectangle().fill(AgentVistaTheme.dashboardBorder).frame(height: 0.5)
                        }
                }
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 5) {
                    quotaRingGroup
                    quotaResetList
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(alignment: .bottom) {
            if !AgentVistaTheme.isInk && AgentVistaTheme.skin != .xianxia {
                AgentVistaSkinMotif(skin: AgentVistaTheme.skin)
                    .frame(height: 54)
            }
        }
    }

    private var quotaGroupsOverview: some View {
        let maxItems = quotaGroups.map(\.itemCount).max() ?? 0
        return ViewThatFits(in: .vertical) {
            quotaGroupList(quotaGroups)

            if maxItems > 2 {
                quotaGroupList(quotaGroups.map { $0.limited(to: 2) }, showsMore: true)
            }
            if maxItems > 1 {
                quotaGroupList(quotaGroups.map { $0.limited(to: 1) }, showsMore: true)
            }

            // Keep the entry point available even at unusually large text sizes.
            VStack(alignment: .leading, spacing: 8) {
                ForEach(quotaGroups) { group in
                    quotaGroupHeader(group.provider)
                }
                moreQuotasButton
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func quotaGroupList(_ groups: [DashboardQuotaGroup], showsMore: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            quotaGroupCards(groups)
            if showsMore {
                moreQuotasButton
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func quotaGroupCards(_ groups: [DashboardQuotaGroup]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(groups) { group in
                VStack(alignment: .leading, spacing: 7) {
                    quotaGroupHeader(group.provider)
                    ForEach(group.quotas) { quota in
                        quotaProgressRow(quota)
                    }
                    if let unavailableText = group.unavailableText {
                        Text(unavailableText)
                            .font(.system(size: 10))
                            .foregroundStyle(AgentVistaTheme.dashboardMutedText)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(AgentVistaTheme.dashboardControlBackground.opacity(0.45),
                            in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .stroke(AgentVistaTheme.dashboardBorder.opacity(0.7), lineWidth: 0.7)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func quotaGroupHeader(_ provider: UsageProvider) -> some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            let title = provider == .codex
                ? "Codex · \(snapshot.planName)"
                : AntigravityPlanPreference.resolved(from: antigravityPlanRaw).providerLabel(
                    "Antigravity", inference: snapshot.antigravityPlanInference, at: context.date
                )
            HStack(spacing: 6) {
                if provider == .codex {
                    Image("CodexIcon")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 16, height: 16)
                        .accessibilityHidden(true)
                } else {
                    Image(systemName: "sparkles")
                        .frame(width: 16, height: 16)
                        .accessibilityHidden(true)
                }
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(title)
            }
            .foregroundStyle(AgentVistaTheme.dashboardPrimaryText)
            .accessibilityElement(children: .combine)
        }
    }

    private var moreQuotasButton: some View {
        Button {
            showsAllQuotas.toggle()
        } label: {
            HStack(spacing: 4) {
                Text("更多")
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
            }
            .font(.system(size: 11, weight: .semibold))
            .frame(maxWidth: .infinity, alignment: .trailing)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(AgentVistaTheme.dashboardAccent)
        .accessibilityLabel("查看全部渠道额度")
        .popover(isPresented: $showsAllQuotas, arrowEdge: .trailing) {
            allQuotasPopover
        }
    }

    private var allQuotasPopover: some View {
        let screenHeight = NSScreen.main?.visibleFrame.height ?? 700
        let maxContentHeight = min(420, max(180, screenHeight - 180))
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("全部渠道额度")
                    .font(AgentVistaTheme.headingFont(size: 14))
                Spacer()
                Button {
                    showsAllQuotas = false
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.plain)
                .foregroundStyle(AgentVistaTheme.dashboardMutedText)
                .accessibilityLabel("关闭额度详情")
            }
            Divider()
            ScrollView(.vertical) {
                quotaGroupCards(quotaGroups)
                    .background {
                        GeometryReader { geometry in
                            Color.clear.preference(key: DashboardQuotaContentHeightKey.self, value: geometry.size.height)
                        }
                    }
            }
            .frame(height: min(allQuotaContentHeight > 0 ? allQuotaContentHeight : 180, maxContentHeight))
            .onPreferenceChange(DashboardQuotaContentHeightKey.self) { height in
                if abs(allQuotaContentHeight - height) > 0.5 {
                    allQuotaContentHeight = height
                }
            }
        }
        .padding(14)
        .frame(width: 340)
        .foregroundStyle(AgentVistaTheme.dashboardPrimaryText)
        .background(AgentVistaTheme.dashboardSurfaceStrong)
    }

    private var quotaIdentityBadge: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            let identity = quotaIdentity(at: context.date)
            HStack(spacing: 6) {
                if visibleQuotas.contains(where: { $0.provider == .codex }) {
                    Image("CodexIcon")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 18, height: 18)
                        .accessibilityHidden(true)
                } else {
                    Image(systemName: "sparkles")
                        .accessibilityHidden(true)
                }

                Circle()
                    .fill(Color.green)
                    .frame(width: 5, height: 5)
                    .accessibilityHidden(true)

                Text(identity)
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
                    .help(identity)
            }
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(AgentVistaTheme.dashboardMutedText)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(AgentVistaTheme.dashboardControlBackground, in: Capsule())
            .overlay {
                Capsule()
                    .stroke(AgentVistaTheme.dashboardBorder.opacity(0.7), lineWidth: 0.7)
            }
        }
    }

    private func quotaIdentity(at date: Date) -> String {
        let hasCodex = visibleQuotas.contains { $0.provider == .codex }
        let hasAGY = visibleQuotas.contains { $0.provider == .antigravity }
        let agyPlan = AntigravityPlanPreference.resolved(from: antigravityPlanRaw)
        let shortLabel = agyPlan.providerLabel("AGY", inference: snapshot.antigravityPlanInference, at: date)
        let longLabel = agyPlan.providerLabel("Antigravity", inference: snapshot.antigravityPlanInference, at: date)
        if hasCodex && hasAGY { return "Codex · \(snapshot.planName) / \(shortLabel)" }
        if hasAGY { return longLabel }
        if !hasCodex && snapshot.channel.includes(.antigravity) { return longLabel }
        return "Codex · \(snapshot.planName)"
    }

    private func quotaColor(for quota: QuotaSnapshot) -> Color {
        quota.provider == .codex ? AgentVistaTheme.dashboardAccent : AgentVistaTheme.dashboardAccentSecondary
    }

    private func quotaProgressRow(_ quota: QuotaSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(quota.compactTitle).font(.system(size: 11, weight: .semibold))
                Spacer()
                Text("\(quota.remainingPercent)%")
                    .font(AgentVistaTheme.metricFont(size: 15))
                    .foregroundStyle(quotaColor(for: quota))
            }
            ProgressView(value: quota.remaining).tint(quotaColor(for: quota)).controlSize(.mini)
            Text(["\(quota.resetText)\(quota.resetAction)", quota.sourceObservationDescription()]
                .compactMap { $0 }.joined(separator: " · "))
                .font(.system(size: 9))
                .foregroundStyle(AgentVistaTheme.dashboardMutedText)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var quotaRingGroup: some View {
        if AgentVistaTheme.skin == .cyber {
            VStack(spacing: 10) {
                ForEach(visibleQuotas) { quota in
                    AgentVistaCyberQuota(quota: quota, compact: visibleQuotas.count > 1)
                }
            }
        } else {
            instrumentQuotaRingGroup
        }
    }

    private var instrumentQuotaRingGroup: some View {
        ZStack {
            ForEach(visibleQuotas) { quota in
                quotaRing(
                    quota,
                    diameter: quotaDiameter(for: quota),
                    lineWidth: quotaLineWidth(for: quota),
                    color: quotaColor(for: quota)
                )
            }

            if visibleQuotas.count == 1,
               let quota = visibleQuotas.first {
                quotaCenterLabel(quota)
            } else {
                if let weeklyQuota = visibleQuotas.first(where: { $0.id == "7d" }) {
                    quotaCenterLabel(weeklyQuota)
                }
                if let fiveHourQuota = visibleQuotas.first(where: { $0.id == "5h" }) {
                    quotaOuterLabel(fiveHourQuota)
                        .offset(y: -56)
                }
            }
        }
        .frame(width: 132, height: 122)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("剩余额度")
    }

    private func quotaDiameter(for quota: QuotaSnapshot) -> CGFloat {
        guard visibleQuotas.count > 1 else { return 112 }
        return quota.id == "5h" ? 112 : 86
    }

    private func quotaLineWidth(for quota: QuotaSnapshot) -> CGFloat {
        guard visibleQuotas.count > 1 else { return 6 }
        return quota.id == "5h" ? 4.5 : 6.5
    }

    private func quotaCenterLabel(_ quota: QuotaSnapshot) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(quota.compactTitle)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(quotaColor(for: quota))
            Text("\(quota.remainingPercent)%")
                .font(AgentVistaTheme.metricFont(size: 24))
                .monospacedDigit()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(quota.remainingLabel)
    }

    private func quotaOuterLabel(_ quota: QuotaSnapshot) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(quota.compactTitle)
                .font(.system(size: 10, weight: .semibold))
            Text("\(quota.remainingPercent)%")
                .font(.system(size: 14, weight: .bold, design: .rounded))
                .monospacedDigit()
        }
        .foregroundStyle(quotaColor(for: quota))
        .padding(.horizontal, 7)
        .background(AgentVistaTheme.dashboardSurfaceStrong)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(quota.remainingLabel)
    }

    private func quotaRing(
        _ quota: QuotaSnapshot,
        diameter: CGFloat,
        lineWidth: CGFloat,
        color: Color
    ) -> some View {
        ZStack {
            Circle()
                .stroke(AgentVistaTheme.dashboardControlBackground, lineWidth: lineWidth)
            Circle()
                .trim(from: 0, to: quota.remaining)
                .stroke(
                    AngularGradient(
                        colors: [color.opacity(0.68), color, color.opacity(0.82)],
                        center: .center,
                        startAngle: .degrees(-90),
                        endAngle: .degrees(270)
                    ),
                    style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                )
                .rotationEffect(.degrees(-90))
        }
        .frame(width: diameter, height: diameter)
        .overlay {
            if AgentVistaTheme.skin == .celadon || AgentVistaTheme.skin == .dusk {
                Circle()
                    .stroke(AgentVistaTheme.dashboardAccent.opacity(0.28), lineWidth: 0.75)
                    .frame(width: diameter + 18, height: diameter + 18)
                    .accessibilityHidden(true)
            } else {
                AgentVistaDialTicks(remaining: quota.remaining)
                    .frame(width: diameter + 20, height: diameter + 20)
            }
        }
    }

    private var quotaResetList: some View {
        VStack(spacing: 0) {
            ForEach(visibleQuotas) { quota in
                quotaResetRow(quota, color: quotaColor(for: quota))
                if let observation = quota.observationSource == nil ? nil : quota.sourceObservationDescription() {
                    Text(observation)
                        .font(.system(size: 9))
                        .foregroundStyle(AgentVistaTheme.dashboardMutedText)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }

                if quota.id != visibleQuotas.last?.id {
                    Rectangle()
                        .fill(AgentVistaTheme.dashboardBorder)
                        .frame(height: 1)
                }
            }
            if let missingAntigravityWeeklyText {
                Text(missingAntigravityWeeklyText)
                    .font(.caption2)
                    .foregroundStyle(AgentVistaTheme.dashboardMutedText)
                    .padding(.top, 5)
            }
        }
        .frame(maxWidth: 200)
    }

    private func quotaResetRow(_ quota: QuotaSnapshot, color: Color) -> some View {
        HStack(spacing: 7) {
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)

            Text("\(quota.compactTitle) \(quota.resetAction)")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(AgentVistaTheme.dashboardPrimaryText.opacity(0.8))

            Spacer(minLength: 8)

            Text(quota.resetText)
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .foregroundStyle(AgentVistaTheme.dashboardPrimaryText.opacity(0.86))
                .monospacedDigit()
        }
        .frame(height: 22)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(quota.compactTitle) \(quota.resetAction) \(quota.resetText)")
        .help(quota.sourceObservationDescription() ?? "本地观测额度")
    }

    private var selectedPeriod: PeriodUsage? {
        snapshot.periods.first { $0.id == selectedPeriodID } ?? snapshot.periods.first
    }

    private var periodMetricsSection: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 6) {
                ForEach(snapshot.periods) { period in
                    periodSelector(period)
                }
            }

            if let period = selectedPeriod {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(alignment: .center, spacing: 12) {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text("\(period.title) · Token 构成")
                                .font(AgentVistaTheme.headingFont(size: 14))
                                .lineLimit(1)
                            if period.id == "subscriptionCycle", let cycle = snapshot.subscriptionCycle {
                                Text(subscriptionCycleRangeText(cycle))
                                    .font(.system(size: 11))
                                    .lineLimit(1)
                                    .foregroundStyle(AgentVistaTheme.dashboardMutedText)
                            }
                        }
                        Spacer(minLength: 0)
                        if snapshot.channel.includes(.codex) {
                            summaryMetric("Codex 额度消耗", value: period.quotaConsumption.formatted)
                                .help(QuotaConsumption.help)
                        }
                        PeriodModelUsageControl(
                            periodTitle: period.title,
                            periodSubtitle: period.id == "subscriptionCycle"
                                ? snapshot.subscriptionCycle.map(subscriptionCycleRangeText) : nil,
                            ranking: snapshot.modelUsage.ranking(forPeriodID: period.id)
                        )
                    }
                    TokenCompositionView(breakdown: periodTokenBreakdown(period), total: period.total)
                }
                .padding(.horizontal, 12)
            }
            Spacer(minLength: 0)
        }
        .padding(.top, 4)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func periodSelector(_ period: PeriodUsage, compact: Bool = false) -> some View {
        let isSelected = selectedPeriod?.id == period.id
        return Button {
            selectedPeriodID = period.id
            if compact { showsExpandedOverview = true }
        } label: {
            VStack(alignment: .leading, spacing: compact ? 4 : 9) {
                Text(period.id == "subscriptionCycle" ? "订阅周期" : period.title)
                    .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? AgentVistaTheme.dashboardAccent : AgentVistaTheme.dashboardMutedText)
                Text(TokenFormatter.compact(period.total))
                    .font(AgentVistaTheme.metricFont(size: compact ? 18 : 20))
                    .foregroundStyle(AgentVistaTheme.dashboardPrimaryText)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Text(TokenFormatter.compactWorktime(period.aiWorktimeMilliseconds))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(AgentVistaTheme.dashboardMutedText)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, compact ? 6 : 12)
            .background(isSelected ? AgentVistaTheme.dashboardControlBackground : Color.clear,
                        in: RoundedRectangle(cornerRadius: AgentVistaTheme.cornerRadius(10)))
            .overlay(alignment: .bottom) {
                if isSelected {
                    Capsule().fill(AgentVistaTheme.dashboardAccent).frame(height: 2)
                        .padding(.horizontal, 10)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("\(period.title)回复累计耗时：\(TokenFormatter.worktime(period.aiWorktimeMilliseconds))；点击查看 Token 构成与模型用量")
        .accessibilityLabel("\(period.title)，总 Token \(period.total.formatted())，耗时 \(TokenFormatter.worktime(period.aiWorktimeMilliseconds))")
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    private func subscriptionCycleRangeText(_ cycle: SubscriptionCycle) -> String {
        let start = cycle.start.formatted(.dateTime.month().day())
        let end = cycle.end.formatted(.dateTime.month().day())
        return "\(start) – \(end)"
    }

    private func periodTokenBreakdown(_ period: PeriodUsage) -> TokenBreakdown {
        TokenBreakdown(input: period.uncachedInput, cachedInput: period.cachedInput,
                       output: period.visibleOutput, reasoning: period.reasoning)
    }

    private var selectedUsage: [DailyUsage] {
        selectedRange.select(
            from: snapshot.dailyUsage,
            subscriptionCycleUsage: snapshot.subscriptionCycleUsage
        )
    }

    private var availableTrendRanges: [TrendRange] {
        snapshot.subscriptionCycle == nil
            ? [.sevenDays, .thirtyDays]
            : TrendRange.allCases
    }

    private var selectedActivityRanking: ActivityRanking {
        snapshot.activityRankings.ranking(for: selectedActivityRange)
    }

    private var selectedWorkspaceRanking: WorkspaceUsageRanking {
        snapshot.workspaceUsage.ranking(for: selectedProjectRange)
    }

    private var analyticsPanel: some View {
        VStack(spacing: 9) {
            HStack(spacing: 10) {
                analyticsTabSelector
                Spacer()
                if selectedAnalyticsTab == .activity {
                    activityRangeSelector
                } else if selectedAnalyticsTab == .project {
                    projectRangeSelector
                }
            }
            .frame(height: 30)

            analyticsContent
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var analyticsContent: some View {
        GeometryReader { geometry in
            Group {
                switch selectedAnalyticsTab {
                case .todayTasks:
                    TodayTaskPanel(
                        ranking: snapshot.workspaceUsage.today,
                        quotaConsumption: snapshot.todayQuotaConsumption,
                        showsCodexQuota: snapshot.channel.includes(.codex)
                    )
                case .trend:
                    trendRow
                case .activity:
                    ActivityRankingPanel(ranking: selectedActivityRanking)
                case .project:
                    ProjectUsagePanel(
                        ranking: selectedWorkspaceRanking,
                        range: selectedProjectRange
                    )
                }
            }
            .id(selectedAnalyticsTab)
            .frame(
                width: geometry.size.width,
                height: geometry.size.height,
                alignment: .topLeading
            )
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
    }

    private var analyticsTabSelector: some View {
        HStack(spacing: 2) {
            ForEach(DashboardAnalyticsTab.allCases) { tab in
                dashboardSelectorButton(
                    title: tab.rawValue,
                    isSelected: selectedAnalyticsTab == tab,
                    width: tab == .activity ? 102 : 82
                ) {
                    selectedAnalyticsTab = tab
                }
            }
        }
        .padding(3)
        .background(
            AgentVistaTheme.dashboardControlBackground,
            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .stroke(AgentVistaTheme.dashboardBorder.opacity(0.72))
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("看板内容")
    }

    private var activityRangeSelector: some View {
        analyticsRangeSelector(
            selectedRange: selectedActivityRange,
            accessibilityLabel: "排行榜时间范围"
        ) { selectedActivityRange = $0 }
    }

    private var projectRangeSelector: some View {
        analyticsRangeSelector(
            selectedRange: selectedProjectRange,
            accessibilityLabel: "项目用量时间范围"
        ) { selectedProjectRange = $0 }
    }

    private func analyticsRangeSelector(
        selectedRange: ActivityRange,
        accessibilityLabel: String,
        onSelect: @escaping (ActivityRange) -> Void
    ) -> some View {
        HStack(spacing: 2) {
            ForEach(ActivityRange.allCases) { range in
                dashboardSelectorButton(
                    title: range.rawValue,
                    isSelected: selectedRange == range,
                    width: 48
                ) {
                    onSelect(range)
                }
            }
        }
        .padding(3)
        .background(
            AgentVistaTheme.dashboardControlBackground,
            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .stroke(AgentVistaTheme.dashboardBorder.opacity(0.72))
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilityLabel)
    }

    private func dashboardSelectorButton(
        title: String,
        isSelected: Bool,
        width: CGFloat,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? AgentVistaTheme.selectionText : AgentVistaTheme.dashboardMutedText)
                .frame(width: width, height: 24)
                .background {
                    if isSelected {
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(AgentVistaTheme.selectionSurface)
                            .shadow(
                                color: AgentVistaTheme.dashboardShadow,
                                radius: 5,
                                y: 2
                            )
                    }
                }
        }
        .buttonStyle(AgentVistaControlStyle())
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var selectedTotal: Int {
        selectedUsage.reduce(0) { partial, item in
            let (sum, overflow) = partial.addingReportingOverflow(item.total)
            return overflow ? Int.max : sum
        }
    }

    private var selectedAverage: Int {
        guard !selectedUsage.isEmpty else { return 0 }
        return selectedTotal / selectedUsage.count
    }

    private var trendRow: some View {
        HStack(spacing: 14) {
            UsageCalendarPanel(usage: snapshot.dailyUsage, isEmbedded: true,
                               showsCodexQuota: snapshot.channel.includes(.codex))
                .frame(width: 300)
                .padding(.horizontal, 4)
            trendPanel
        }
    }

    private var trendPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    trendControls
                    Spacer(minLength: 0)
                    trendMetrics
                }
                VStack(alignment: .leading, spacing: 6) {
                    trendControls
                    trendMetrics
                }
            }

            UsageTrendChart(
                usage: selectedUsage,
                showsXAxis: selectedRange.showsXAxis,
                modelNames: Array(Set((snapshot.dailyUsage + snapshot.subscriptionCycleUsage)
                    .flatMap { $0.modelEntries.map(\.model) })).sorted(),
                showsCodexQuota: snapshot.channel.includes(.codex)
            )
            .id(selectedRange)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.bottom, 10)
        }
    }

    private var trendControls: some View {
        HStack(spacing: 12) {
            Label("Token 趋势", systemImage: "chart.xyaxis.line")
                .font(AgentVistaTheme.headingFont(size: 14))
            rangeSelector
        }
        .fixedSize()
    }

    private var trendMetrics: some View {
        HStack(spacing: 12) {
            summaryMetric("总计", value: TokenFormatter.compact(selectedTotal))
            summaryMetric(selectedRange == .subscriptionCycles ? "周期均值" : "日均",
                         value: TokenFormatter.compact(selectedAverage))
            if snapshot.channel.includes(.codex) {
                summaryMetric("Codex 额度消耗", value: QuotaConsumption.total(in: selectedUsage).formatted)
                    .help(QuotaConsumption.help)
            }
        }
        .fixedSize()
    }

    private var rangeSelector: some View {
        HStack(spacing: 2) {
            ForEach(availableTrendRanges) { range in
                Button {
                    selectedRange = range
                } label: {
                    Text(range.rawValue)
                        .font(.system(size: 11, weight: selectedRange == range ? .semibold : .medium))
                        .foregroundStyle(
                            selectedRange == range ? AgentVistaTheme.selectionText : AgentVistaTheme.dashboardMutedText
                        )
                        .frame(width: 54, height: 26)
                        .background {
                            if selectedRange == range {
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(AgentVistaTheme.selectionSurface)
                                    .shadow(color: AgentVistaTheme.dashboardShadow, radius: 5, y: 2)
                            }
                        }
                }
                .buttonStyle(AgentVistaControlStyle())
                .accessibilityAddTraits(selectedRange == range ? .isSelected : [])
            }
        }
        .padding(3)
        .background(
            AgentVistaTheme.dashboardControlBackground,
            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .stroke(AgentVistaTheme.dashboardBorder.opacity(0.72))
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("趋势时间范围")
    }

    private func summaryMetric(_ title: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(title)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(AgentVistaTheme.dashboardMutedText)
            Text(value)
                .font(.system(size: 13, weight: .semibold, design: .rounded))
                .foregroundStyle(AgentVistaTheme.dashboardAccent)
                .monospacedDigit()
        }
    }
}

enum DashboardAnalyticsTab: String, CaseIterable, Identifiable {
    case todayTasks = "今日任务"
    case trend = "用量趋势"
    case activity = "Skills / Tools"
    case project = "项目用量"

    static let defaultTab: DashboardAnalyticsTab = .todayTasks

    var id: Self { self }
}

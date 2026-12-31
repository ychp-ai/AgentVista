import AppKit
import SwiftUI

enum UsagePlaceholderText {
    private static let channels = "Codex、Antigravity、GLM 或 DeepSeek"
    static let noSelection = "选择 \(channels) 查看用量。"
    static let empty = "使用 \(channels) 后，刷新即可查看 Token 用量。"
}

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
                usagePlaceholder {
                    ContentUnavailableView(
                        "未选择渠道",
                        systemImage: "line.3.horizontal.decrease.circle",
                        description: Text(UsagePlaceholderText.noSelection)
                    )
                }
            } else {
                switch store.state {
                case .loading:
                    if store.aggregateSnapshot != nil {
                        usagePlaceholder { ProgressView("正在加载用量") }
                    } else {
                        DashboardLoadingView()
                    }
                case .loaded(let snapshot, _), .stale(let snapshot, _, _):
                    DashboardContentView(snapshot: snapshot, quotaSnapshot: store.aggregateSnapshot ?? snapshot)
                case .empty:
                    unavailableView(
                        "未检测到本地数据",
                        systemImage: "tray",
                        description: UsagePlaceholderText.empty
                    )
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
            ForEach(UsageProvider.allCases, id: \.self) { provider in
                UsageChannelButton(store: store, provider: provider, compact: false)
            }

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
        usagePlaceholder {
            ContentUnavailableView {
                Label(title, systemImage: systemImage)
            } description: {
                Text(description)
            } actions: {
                Button("刷新数据") { Task { await store.refresh() } }
                    .disabled(store.isRefreshing || store.isChannelLoading)
                SettingsLink { Text("打开设置") }
            }
        }
    }

    // Usage can be empty or loading while the aggregate still has live account data.
    private func usagePlaceholder<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        Group {
            if let aggregate = store.aggregateSnapshot {
                VStack(alignment: .leading, spacing: 8) {
                    Text("额度与周期概览")
                        .font(AgentVistaTheme.headingFont(size: 12))
                    DashboardOverviewPanel(quotaSnapshot: aggregate) {
                        content().frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 20)
                .padding(.top, 10)
                .foregroundStyle(AgentVistaTheme.dashboardPrimaryText)
            } else {
                content().background(AgentVistaTheme.dashboardBackground)
            }
        }
        .frame(
            minWidth: DashboardWindowLayout.baseExpandedContentSize.width,
            minHeight: DashboardWindowLayout.baseExpandedContentSize.height
        )
    }
}

struct UsageChannelPicker: View {
    let store: DashboardStore
    var compact = false

    var body: some View {
        HStack(spacing: compact ? 4 : 6) {
            ForEach(UsageProvider.allCases, id: \.self) { provider in
                UsageChannelButton(store: store, provider: provider, compact: compact)
            }
        }
        .fixedSize()
    }
}

private struct UsageChannelButton: View {
    let store: DashboardStore
    let provider: UsageProvider
    let compact: Bool

    private var title: String {
        provider.displayName
    }

    private var selected: Bool {
        store.selectedChannel.includes(provider)
    }

    var body: some View {
        Button {
            store.toggleChannel(provider)
        } label: {
            HStack(spacing: compact ? 3 : 4) {
                switch provider {
                case .codex:
                    SubscriptionServiceIcon(service: .codex, size: 13)
                case .antigravity:
                    SubscriptionServiceIcon(service: .antigravity, size: 13)
                case .glm:
                    SubscriptionServiceIcon(service: .glm, size: compact ? 15 : 13)
                case .deepSeek:
                    SubscriptionServiceIcon(service: .deepSeek, size: compact ? 15 : 13)
                }
                if !compact { Text(title) }
            }
            .font(.system(size: compact ? 10 : 11, weight: .medium))
            .foregroundStyle(selected ? AgentVistaTheme.dashboardAccent : AgentVistaTheme.dashboardMutedText)
            .padding(.horizontal, compact ? 0 : 8)
            .frame(width: compact ? 28 : nil, height: 26)
            .background(selected ? AgentVistaTheme.dashboardAccent.opacity(0.13) : .clear,
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(selected ? AgentVistaTheme.dashboardAccent.opacity(0.55)
                            : AgentVistaTheme.dashboardBorder, lineWidth: 0.8)
            }
            .saturation(selected ? 1 : 0)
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

private struct DashboardContentView: View {
    let snapshot: DashboardSnapshot
    let quotaSnapshot: DashboardSnapshot
    @State private var selectedRange = TrendRange.defaultRange
    @State private var selectedAnalyticsTab = DashboardAnalyticsTab.defaultTab
    @State private var selectedPeriodID = "today"
    @State private var showsExpandedOverview = true

    private var expandedContentSize: CGSize {
        DashboardWindowLayout.expandedContentSize(hasSubscriptionCycle: snapshot.subscriptionCycle != nil)
    }

    var body: some View {
        ZStack {
            AgentVistaBackdrop()

            AgentVistaGlassGroup(spacing: 16) {
                VStack(alignment: .leading, spacing: 16) {
                    DashboardOverview(
                        snapshot: snapshot, quotaSnapshot: quotaSnapshot, selectedPeriodID: $selectedPeriodID,
                        showsExpandedOverview: $showsExpandedOverview
                    )
                    DashboardAnalyticsPanel(
                        snapshot: snapshot, selectedRange: $selectedRange,
                        selectedAnalyticsTab: $selectedAnalyticsTab
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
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
}

struct DashboardSummaryMetric: View {
    let title: String
    let value: String

    var body: some View {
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

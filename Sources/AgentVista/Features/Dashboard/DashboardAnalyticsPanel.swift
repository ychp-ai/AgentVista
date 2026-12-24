import SwiftUI

struct DashboardAnalyticsPanel: View {
    let snapshot: DashboardSnapshot
    @Binding var selectedRange: TrendRange
    @Binding var selectedAnalyticsTab: DashboardAnalyticsTab
    @State private var selectedActivityRange = ActivityRange.defaultRange
    @State private var selectedProjectRange = ActivityRange.defaultRange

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

    var body: some View {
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
            DashboardSummaryMetric(title: "总计", value: TokenFormatter.compact(selectedTotal))
            DashboardSummaryMetric(title: selectedRange == .subscriptionCycles ? "周期均值" : "日均",
                         value: TokenFormatter.compact(selectedAverage))
            if snapshot.channel.includes(.codex) {
                DashboardSummaryMetric(title: "Codex 额度消耗", value: QuotaConsumption.total(in: selectedUsage).formatted)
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
}

enum DashboardAnalyticsTab: String, CaseIterable, Identifiable {
    case todayTasks = "今日任务"
    case trend = "用量趋势"
    case activity = "Skills / Tools"
    case project = "项目用量"

    static let defaultTab: DashboardAnalyticsTab = .todayTasks

    var id: Self { self }
}

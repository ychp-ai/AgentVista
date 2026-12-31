import SwiftUI

struct DashboardOverview: View {
    let snapshot: DashboardSnapshot
    let quotaSnapshot: DashboardSnapshot
    @Binding var selectedPeriodID: String
    @Binding var showsExpandedOverview: Bool

    var body: some View {
        if showsExpandedOverview {
            VStack(spacing: 8) {
                HStack {
                    Text("额度与周期概览")
                        .font(AgentVistaTheme.headingFont(size: 12))
                    Spacer()
                    overviewDisclosure
                }
                DashboardOverviewPanel(quotaSnapshot: quotaSnapshot) {
                    periodMetricsSection
                }
            }
        } else {
            compactOverview.frame(height: DashboardWindowLayout.compactOverviewHeight)
        }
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
                DashboardQuotaPanel(snapshot: quotaSnapshot, compact: true)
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
                            DashboardSummaryMetric(title: "Codex 额度消耗", value: period.quotaConsumption.formatted)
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
}

struct DashboardOverviewPanel<Content: View>: View {
    let quotaSnapshot: DashboardSnapshot
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 16) {
            DashboardQuotaPanel(snapshot: quotaSnapshot, compact: false).frame(width: 280)
            Rectangle()
                .fill(AgentVistaTheme.dashboardBorder)
                .frame(width: 1)
            content
        }
        .dashboardPanel(padding: 14, strong: true)
        .frame(height: DashboardWindowLayout.overviewHeight(
            hasSubscriptionCycle: quotaSnapshot.subscriptionCycle != nil
        ))
    }
}

private struct DashboardQuotaPanel: View {
    let snapshot: DashboardSnapshot
    let compact: Bool
    var settings = DashboardQuotaSettings()

    var body: some View {
        let quotaPresentation = settings.presentation(for: snapshot)
        if compact {
            DashboardCompactQuotas(display: quotaPresentation)
        } else {
            DashboardQuotaSection(display: quotaPresentation)
        }
    }
}

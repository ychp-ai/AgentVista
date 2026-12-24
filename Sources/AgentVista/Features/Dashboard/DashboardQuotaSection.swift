import SwiftUI

private struct DashboardQuotaContentHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

struct DashboardQuotaSection: View {
    let display: DashboardQuotaPresentation
    @State private var showsAllQuotas = false
    @State private var allQuotaContentHeight: CGFloat = 0

    private var visibleQuotas: [QuotaSnapshot] { display.visibleQuotas }
    private var quotaGroups: [DashboardQuotaGroup] { display.groups }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Label("额度使用", systemImage: "gauge.with.dots.needle.50percent")
                    .font(AgentVistaTheme.headingFont(size: 14))
                    .foregroundStyle(AgentVistaTheme.dashboardPrimaryText)

                Spacer(minLength: 8)

                if display.showsIdentity {
                    quotaIdentityBadge
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("额度使用")

            if visibleQuotas.isEmpty {
                ContentUnavailableView(
                    display.unavailableText,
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
            let title = display.title(for: provider, at: context.date)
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
            let identity = display.identity(at: context.date)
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

    private func quotaProgressRow(_ quota: QuotaSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(quota.compactTitle).font(.system(size: 11, weight: .semibold))
                Spacer()
                Text("\(quota.remainingPercent)%")
                    .font(AgentVistaTheme.metricFont(size: 15))
                    .foregroundStyle(quota.dashboardColor)
            }
            ProgressView(value: quota.remaining).tint(quota.dashboardColor).controlSize(.mini)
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
                    color: quota.dashboardColor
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
                .foregroundStyle(quota.dashboardColor)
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
        .foregroundStyle(quota.dashboardColor)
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
                quotaResetRow(quota, color: quota.dashboardColor)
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
            if let missingAntigravityWeeklyText = display.missingWeeklyText {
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
}

private extension QuotaSnapshot {
    @MainActor var dashboardColor: Color {
        provider == .codex ? AgentVistaTheme.dashboardAccent : AgentVistaTheme.dashboardAccentSecondary
    }
}

struct DashboardCompactQuotas: View {
    let display: DashboardQuotaPresentation

    var body: some View {
        let visibleQuotas = display.visibleQuotas
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 14) {
                if visibleQuotas.isEmpty {
                    Text(display.unavailableText).foregroundStyle(AgentVistaTheme.dashboardMutedText)
                }
                ForEach(visibleQuotas) { quota in
                    HStack(spacing: 6) {
                        Text("\(quota.compactTitle) · \(quota.remainingPercent)%")
                            .font(AgentVistaTheme.metricFont(size: 16))
                            .foregroundStyle(quota.dashboardColor)
                        Text("\(quota.resetText)\(quota.resetAction)")
                            .foregroundStyle(AgentVistaTheme.dashboardMutedText)
                    }
                    .monospacedDigit()
                    .help(quota.sourceObservationDescription() ?? "本地观测额度")
                    .accessibilityElement(children: .combine)
                }
                if !visibleQuotas.isEmpty, let missingAntigravityWeeklyText = display.missingWeeklyText {
                    Text(missingAntigravityWeeklyText)
                        .foregroundStyle(AgentVistaTheme.dashboardMutedText)
                }
            }
        }
    }
}

import SwiftUI

struct DashboardQuotaSection: View {
    let display: DashboardQuotaPresentation

    private var visibleQuotas: [QuotaSnapshot] { display.visibleQuotas }
    private var quotaGroups: [DashboardQuotaGroup] { display.groups }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Label(display.balance == nil ? "额度使用" : "额度与余额", systemImage: "gauge.with.dots.needle.50percent")
                    .font(AgentVistaTheme.headingFont(size: 14))
                    .foregroundStyle(AgentVistaTheme.dashboardPrimaryText)

                Spacer(minLength: 8)

                if display.showsIdentity, let group = quotaGroups.first {
                    quotaIdentityBadge(group.provider)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(display.balance == nil ? "额度使用" : "额度与余额")

            if display.cards.count > 1 || (quotaGroups.first?.itemCount ?? 0) > 1 {
                quotaList
            } else if let balance = display.balance {
                DeepSeekBalanceRow(balance: balance)
                    .frame(maxHeight: .infinity)
            } else if visibleQuotas.isEmpty {
                ContentUnavailableView(display.unavailableText, systemImage: "chart.donut")
                    .foregroundStyle(AgentVistaTheme.dashboardMutedText)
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

    private var quotaList: some View {
        AgentVistaScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(display.cards) { card in
                    quotaCard(card).modifier(QuotaGroupStyle())
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder
    private func quotaCard(_ card: DashboardQuotaCard) -> some View {
        switch card {
        case .group(let group):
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
        case .balance(let balance):
            DeepSeekBalanceRow(balance: balance)
        }
    }

    private struct QuotaGroupStyle: ViewModifier {
        func body(content: Content) -> some View {
            content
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

    private func quotaGroupHeader(_ provider: QuotaProvider) -> some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            let title = display.title(for: provider, at: context.date)
            HStack(spacing: 6) {
                SubscriptionServiceIcon(service: .init(provider: provider), size: 16)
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

    private func quotaIdentityBadge(_ provider: QuotaProvider) -> some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            let identity = display.identity(at: context.date)
            HStack(spacing: 6) {
                SubscriptionServiceIcon(service: .init(provider: provider))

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
        Group {
            if quota.provider == .codex {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(quota.compactTitle)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(quota.dashboardColor)
                    Text("\(quota.remainingPercent)%")
                        .font(AgentVistaTheme.metricFont(size: 24))
                        .monospacedDigit()
                }
            } else {
                VStack(spacing: 1) {
                    Text(quota.compactTitle)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(quota.dashboardColor)
                        .lineLimit(1)
                        .minimumScaleFactor(0.72)
                    Text("\(quota.remainingPercent)%")
                        .font(AgentVistaTheme.metricFont(size: 22))
                        .monospacedDigit()
                }
                .frame(maxWidth: 88)
            }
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
        AgentVistaScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 14) {
                if display.cards.isEmpty {
                    Text(display.unavailableText).foregroundStyle(AgentVistaTheme.dashboardMutedText)
                } else {
                    ForEach(display.cards) { card in
                        switch card {
                        case .balance(let balance):
                            Text("DeepSeek · \(balance.formatted)")
                                .font(AgentVistaTheme.metricFont(size: 16))
                                .foregroundStyle(AgentVistaTheme.dashboardAccentSecondary)
                                .help(balance.detail)
                        case .group(let group):
                            ForEach(group.quotas) { quota in
                                compactQuota(quota)
                            }
                            if let missing = group.unavailableText {
                                Text(compactMissingText(missing, for: group.provider))
                                    .foregroundStyle(AgentVistaTheme.dashboardMutedText)
                            }
                        }
                    }
                }
            }
        }
    }

    private func compactMissingText(_ text: String, for provider: QuotaProvider) -> String {
        switch provider {
        case .codex: "Codex \(text)"
        case .antigravity: "AGY \(text)"
        case .glm: text
        }
    }

    private func compactQuota(_ quota: QuotaSnapshot) -> some View {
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
}

struct DeepSeekBalanceRow: View {
    let balance: DeepSeekBalance

    private var title: some View {
        HStack(spacing: 6) {
            SubscriptionServiceIcon(service: .deepSeek)
            Text("DeepSeek")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            ViewThatFits(in: .horizontal) {
                HStack {
                    title.fixedSize()
                    Spacer(minLength: 6)
                    amount.fixedSize()
                }
                VStack(alignment: .leading, spacing: 3) {
                    title
                    amount
                }
            }
            .font(AgentVistaTheme.headingFont(size: 12))
            Text(balance.detail)
                .font(.caption2)
                .foregroundStyle(AgentVistaTheme.dashboardMutedText)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var amount: some View {
        Text(balance.formatted)
            .font(AgentVistaTheme.metricFont(size: 16))
            .monospacedDigit()
            .foregroundStyle(AgentVistaTheme.dashboardAccentSecondary)
    }
}

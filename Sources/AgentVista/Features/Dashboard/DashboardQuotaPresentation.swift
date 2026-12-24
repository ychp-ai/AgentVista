import Foundation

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
        UsageProvider.allCases.compactMap { provider in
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

/// Resolve display preferences once for both the compact and expanded overview.
/// Time-dependent plan labels still use the TimelineView observation date.
struct DashboardQuotaPresentation {
    let visibleQuotas: [QuotaSnapshot]
    let groups: [DashboardQuotaGroup]
    let unavailableText: String
    let missingWeeklyText: String?
    private let channel: UsageChannel
    private let planName: String
    private let antigravityPlan: AntigravityPlanPreference
    private let inference: AntigravityPlanInference?

    init(
        snapshot: DashboardSnapshot, showsFiveHour: Bool, showsWeekly: Bool,
        antigravityPlan: AntigravityPlanPreference
    ) {
        channel = snapshot.channel
        planName = snapshot.planName
        self.antigravityPlan = antigravityPlan
        inference = snapshot.antigravityPlanInference
        visibleQuotas = snapshot.visibleQuotas(showsFiveHour: showsFiveHour, showsWeekly: showsWeekly)
        groups = DashboardQuotaGroup.groups(channel: channel, quotas: visibleQuotas, showsWeekly: showsWeekly)
        if !showsFiveHour && !showsWeekly {
            unavailableText = "额度显示已关闭"
        } else {
            unavailableText = channel.includes(.antigravity) ? "暂无 Antigravity 官方额度数据" : "暂无额度数据"
        }
        if channel.includes(.antigravity), showsWeekly,
           !visibleQuotas.contains(where: { $0.provider == .antigravity && $0.window == .weekly }) {
            missingWeeklyText = "AGY 7d 暂无额度数据"
        } else {
            missingWeeklyText = nil
        }
    }

    var showsIdentity: Bool {
        visibleQuotas.isEmpty || (groups.count == 1 && groups[0].itemCount == 1)
    }

    func title(for provider: UsageProvider, at date: Date) -> String {
        switch provider {
        case .codex: "Codex · \(planName)"
        case .antigravity: antigravityPlan.providerLabel("Antigravity", inference: inference, at: date)
        }
    }

    func identity(at date: Date) -> String {
        let codex = visibleQuotas.contains { $0.provider == .codex }
        let agy = visibleQuotas.contains { $0.provider == .antigravity }
        if codex && agy {
            let short = antigravityPlan.providerLabel("AGY", inference: inference, at: date)
            return "\(title(for: .codex, at: date)) / \(short)"
        }
        return title(for: agy || (!codex && channel.includes(.antigravity)) ? .antigravity : .codex, at: date)
    }
}

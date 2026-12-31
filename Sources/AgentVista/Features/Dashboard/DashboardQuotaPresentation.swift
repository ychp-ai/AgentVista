import SwiftUI

struct DashboardQuotaGroup {
    let provider: QuotaProvider
    let quotas: [QuotaSnapshot]
    let unavailableText: String?

    var itemCount: Int { quotas.count + (unavailableText == nil ? 0 : 1) }

    static func groups(
        channel: UsageChannel,
        quotas: [QuotaSnapshot],
        scope: QuotaDisplayScope,
        glmEnabled: Bool = false
    ) -> [DashboardQuotaGroup] {
        QuotaProvider.allCases.compactMap { provider in
            guard provider.isVisible(in: channel) else { return nil }
            let providerQuotas = quotas.filter { $0.provider == provider }
            let unavailableText: String?
            if provider == .antigravity, scope[.antigravityWeekly],
               !providerQuotas.contains(where: { $0.window == .weekly }) {
                unavailableText = "7d 暂无额度数据"
            } else if provider == .codex, scope[.codexWeekly], providerQuotas.isEmpty {
                unavailableText = "暂无额度数据"
            } else if provider == .glm, glmEnabled, scope.includesAny(for: .glm), providerQuotas.isEmpty {
                // Only when the user turned GLM on; an idle opt-in provider stays out of the way.
                unavailableText = "GLM 额度暂无数据"
            } else {
                unavailableText = nil
            }
            guard !providerQuotas.isEmpty || unavailableText != nil else { return nil }
            return DashboardQuotaGroup(provider: provider, quotas: providerQuotas, unavailableText: unavailableText)
        }
    }
}

enum DashboardQuotaCard: Identifiable {
    case group(DashboardQuotaGroup)
    case balance(DeepSeekBalance)

    var id: String {
        switch self {
        case .group(let group):
            let available = (group.quotas.first?.remainingPercent ?? 0) > 0
            return group.provider.rawValue + (available ? "" : "-inactive")
        case .balance: return "deepseek"
        }
    }

    static func ordered(groups: [DashboardQuotaGroup], balance: DeepSeekBalance?) -> [Self] {
        var available: [Self] = []
        var inactive: [Self] = []
        for group in groups {
            // Match the rounded percentage on screen. A missing window belongs with the
            // zeroes even when another window from the same provider is still usable.
            let positive = group.quotas.filter { $0.remainingPercent > 0 }
            let zero = group.quotas.filter { $0.remainingPercent <= 0 }
            if !positive.isEmpty {
                available.append(.group(.init(provider: group.provider, quotas: positive, unavailableText: nil)))
            }
            if !zero.isEmpty || group.unavailableText != nil {
                inactive.append(.group(.init(provider: group.provider, quotas: zero, unavailableText: group.unavailableText)))
            }
        }
        if let balance {
            if balance.isExhausted {
                inactive.append(.balance(balance))
            } else {
                available.append(.balance(balance))
            }
        }
        return available + inactive
    }
}

/// The dashboard and the menu bar popover share the dashboard switches.
/// The status item, notch and their settings preview have a separate scope.
struct DashboardQuotaSettings: DynamicProperty {
    @QuotaDisplayPreferences(.dashboard) private var quotaScope
    @AppStorage(AppPreferenceKeys.antigravityPlan) private var antigravityPlanRaw = AntigravityPlanPreference.unspecified.rawValue
    @AppStorage(AppPreferenceKeys.deepSeekCollectionEnabled) private var deepSeekCollectionEnabled = false
    @AppStorage(AppPreferenceKeys.glmCollectionEnabled) private var glmCollectionEnabled = false

    func presentation(for snapshot: DashboardSnapshot) -> DashboardQuotaPresentation {
        DashboardQuotaPresentation(
            snapshot: snapshot, quotaScope: quotaScope,
            antigravityPlan: .resolved(from: antigravityPlanRaw), glmEnabled: glmCollectionEnabled,
            deepSeekEnabled: deepSeekCollectionEnabled
        )
    }
}

/// Resolve display preferences once for the dashboard and the popover.
/// Time-dependent plan labels still use the TimelineView observation date.
struct DashboardQuotaPresentation {
    let visibleQuotas: [QuotaSnapshot]
    let groups: [DashboardQuotaGroup]
    let cards: [DashboardQuotaCard]
    let unavailableText: String
    let missingWeeklyText: String?
    private let channel: UsageChannel
    private let planName: String
    private let antigravityPlan: AntigravityPlanPreference
    private let inference: AntigravityPlanInference?
    let balance: DeepSeekBalance?

    init(
        snapshot: DashboardSnapshot, quotaScope: QuotaDisplayScope,
        antigravityPlan: AntigravityPlanPreference, glmEnabled: Bool = false, deepSeekEnabled: Bool = false
    ) {
        channel = snapshot.channel
        planName = snapshot.planName
        self.antigravityPlan = antigravityPlan
        balance = quotaScope[.deepSeekBalance] ? snapshot.deepSeekBalance : nil
        inference = snapshot.antigravityPlanInference
        visibleQuotas = snapshot.visibleQuotas(in: quotaScope)
        groups = DashboardQuotaGroup.groups(
            channel: channel, quotas: visibleQuotas, scope: quotaScope, glmEnabled: glmEnabled
        )
        cards = DashboardQuotaCard.ordered(groups: groups, balance: balance)
        if deepSeekEnabled && quotaScope[.deepSeekBalance] && balance == nil && groups.isEmpty {
            unavailableText = "暂无 DeepSeek 余额数据"
        } else if !quotaScope.includesAny(in: channel, glmEnabled: glmEnabled) {
            unavailableText = "额度显示已关闭"
        } else if groups.count == 1, groups.first?.provider == .glm {
            unavailableText = "暂无 GLM 额度数据"
        } else {
            unavailableText = channel.includes(.antigravity) ? "暂无 Antigravity 官方额度数据" : "暂无额度数据"
        }
        if channel.includes(.antigravity), quotaScope[.antigravityWeekly],
           !visibleQuotas.contains(where: { $0.provider == .antigravity && $0.window == .weekly }) {
            missingWeeklyText = "AGY 7d 暂无额度数据"
        } else {
            missingWeeklyText = nil
        }
    }

    var showsIdentity: Bool {
        balance == nil && groups.count == 1 && groups[0].itemCount == 1
    }

    func title(for provider: QuotaProvider, at date: Date) -> String {
        switch provider {
        case .codex: "Codex · \(planName)"
        case .antigravity: antigravityPlan.providerLabel("Antigravity", inference: inference, at: date)
        case .glm:
            [AccountService.glm.title, visibleQuotas.glmPlan(at: date)?.rawValue].compactMap { $0 }.joined(separator: " · ")
        }
    }

    func identity(at date: Date) -> String {
        let codex = visibleQuotas.contains { $0.provider == .codex }
        let agy = visibleQuotas.contains { $0.provider == .antigravity }
        if codex && agy {
            let short = antigravityPlan.providerLabel("AGY", inference: inference, at: date)
            return "\(title(for: .codex, at: date)) / \(short)"
        }
        if codex { return title(for: .codex, at: date) }
        if groups.count == 1 { return title(for: groups[0].provider, at: date) }
        let preferred = visibleQuotas.first?.provider ?? (channel.includes(.antigravity) ? .antigravity : .codex)
        return title(for: preferred, at: date)
    }
}

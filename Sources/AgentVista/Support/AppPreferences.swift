import SwiftUI

enum AppPreferenceKeys {
    static let colorScheme = "appearance.colorScheme"
    static let skin = "appearance.skin"
    static let keepsDashboardOnTop = "dashboard.keepsOnTop"
    static let dashboardCloseBehavior = "dashboard.closeBehavior"
    static let automaticRefreshEnabled = "data.automaticRefreshEnabled"
    static let quotaAutomaticRefreshEnabled = "quota.automaticRefreshEnabled"
    static let antigravityQuotaEnabled = "quota.antigravity.enabled"
    static func automaticRefresh(_ service: SubscriptionService) -> String {
        "data.automaticRefresh.\(service.rawValue)"
    }
    static let antigravityCollectionEnabled = "antigravity.collectionEnabled"
    static let antigravityPlan = "antigravity.manualPlan"
    static let glmUsageEnabled = "data.glm.usageEnabled"
    static let deepSeekUsageEnabled = "data.deepseek.usageEnabled"
    static let glmCollectionEnabled = "glm.collectionEnabled"
    static let deepSeekCollectionEnabled = "deepseek.collectionEnabled"
    static let showsFiveHourQuota = "menuBar.showsFiveHourQuota"
    static let showsWeeklyQuota = "menuBar.showsWeeklyQuota"
    static let showsLivePreview = "menuBar.showsLivePreview"
    static let summaryPlacement = "menuBar.summaryPlacement"
    static let showsResetCountdown = "menuBar.showsResetCountdown"
    static let quotaDisplay = "menuBar.quotaDisplay"
    static let usageChannelCodex = "usage.channels.codex"
    static let usageChannelAntigravity = "usage.channels.antigravity"

    static func usageChannel(_ provider: UsageProvider) -> String {
        "usage.channels.\(provider.rawValue)"
    }
    static let firstSubscriptionDate = "subscription.firstSubscribedAt"
    static let automaticallyChecksForUpdates = "updates.automaticallyChecks"
    static let automaticallyDownloadsUpdates = "updates.automaticallyDownloads"
}

/// Usage imports and remote account observations can run independently, even for the same service.
struct DashboardRefreshScope: Equatable, Sendable {
    let usageProviders: Set<UsageProvider>
    let quotaServices: Set<SubscriptionService>

    init(usageProviders: Set<UsageProvider> = [], quotaServices: Set<SubscriptionService> = []) {
        self.usageProviders = usageProviders
        self.quotaServices = quotaServices
    }

    static let local = Self(usageProviders: Set(UsageProvider.allCases))
    static let quotas = Self(quotaServices: [.antigravity, .glm, .deepSeek])
    static let all = Self(usageProviders: local.usageProviders, quotaServices: quotas.quotaServices)

    var isEmpty: Bool { usageProviders.isEmpty && quotaServices.isEmpty }

    func covers(_ other: Self) -> Bool {
        other.usageProviders.isSubset(of: usageProviders) && other.quotaServices.isSubset(of: quotaServices)
    }

    static func automatic(in defaults: UserDefaults?, usage: Bool, quotas: Bool) -> Self {
        guard let defaults else {
            return Self(usageProviders: usage ? all.usageProviders : [], quotaServices: quotas ? all.quotaServices : [])
        }
        let agy = AntigravityPreferences.load(from: defaults)
        var providers: Set<UsageProvider> = []
        var services: Set<SubscriptionService> = []
        if usage {
            func selected(_ service: SubscriptionService) -> Bool {
                defaults.object(forKey: AppPreferenceKeys.automaticRefresh(service)) as? Bool ?? true
            }
            if selected(.glm) && AccountService.glm.collectsUsage(in: defaults) { providers.insert(.glm) }
            if selected(.deepSeek) && AccountService.deepSeek.collectsUsage(in: defaults) { providers.insert(.deepSeek) }
            if selected(.codex) { providers.insert(.codex) }
            if agy.isCollectionEnabled && selected(.antigravity) { providers.insert(.antigravity) }
        }
        if quotas {
            if agy.isQuotaEnabled { services.insert(.antigravity) }
            if defaults.bool(forKey: AppPreferenceKeys.glmCollectionEnabled) { services.insert(.glm) }
            if defaults.bool(forKey: AppPreferenceKeys.deepSeekCollectionEnabled) { services.insert(.deepSeek) }
        }
        return Self(usageProviders: providers, quotaServices: services)
    }
}

struct AntigravityPreferences: Equatable, Sendable {
    let isCollectionEnabled: Bool
    let isQuotaEnabled: Bool

    init(isCollectionEnabled: Bool, isQuotaEnabled: Bool? = nil) {
        self.isCollectionEnabled = isCollectionEnabled
        self.isQuotaEnabled = isQuotaEnabled ?? isCollectionEnabled
    }

    static func load(from defaults: UserDefaults = .standard) -> Self {
        Self(
            isCollectionEnabled: defaults.object(forKey: AppPreferenceKeys.antigravityCollectionEnabled) as? Bool ?? true,
            isQuotaEnabled: defaults.object(forKey: AppPreferenceKeys.antigravityQuotaEnabled) as? Bool ?? true
        )
    }
}

/// A short-lived hint based on CLI quota windows, not an account subscription record.
struct AntigravityPlanInference: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case fiveHour
        case advancedModel
        case weeklyOnly
    }

    let kind: Kind
    let observedAt: Date
    let expiresAt: Date

    func isCurrent(at date: Date) -> Bool {
        date >= observedAt && date < expiresAt
    }

    var title: String {
        switch kind {
        case .fiveHour, .advancedModel: "可能为 Pro / Ultra"
        case .weeklyOnly: "周额度套餐"
        }
    }

    var detail: String {
        switch kind {
        case .fiveHour:
            "AGY CLI 检测到 Gemini 5H 窗口，可能为 Pro / Ultra；具体套餐与价格以账户为准。"
        case .advancedModel:
            "AGY CLI 模型列表包含 Neon / Carbon，可能为 Pro / Ultra 或企业套餐；具体套餐与价格以账户为准。"
        case .weeklyOnly:
            "AGY CLI 检测到 Gemini 7d 窗口且无 5H，可能为 Free、Plus 或试用等；具体套餐以账户为准。"
        }
    }

    var sourceLabel: String {
        kind == .advancedModel ? "AGY CLI 模型推测" : "AGY CLI 额度推测"
    }
}

enum AntigravityPlanPreference: String, CaseIterable, Identifiable, Sendable {
    case unspecified
    case free
    case plus
    case proTrial
    case pro
    case ultra5x
    case ultra20x
    case teamStandard
    case teamPremium
    case enterprise
    case other

    var id: Self { self }

    var title: String {
        switch self {
        case .unspecified: "自动推测"
        case .free: "Free"
        case .plus: "Google AI Plus"
        case .proTrial: "Google AI Pro（普通试用）"
        case .pro: "Google AI Pro"
        case .ultra5x: "Google AI Ultra 5x"
        case .ultra20x: "Google AI Ultra 20x"
        case .teamStandard: "Gemini Team Standard"
        case .teamPremium: "Gemini Team Premium"
        case .enterprise: "Gemini Enterprise"
        case .other: "其他"
        }
    }

    var priceSummary: String {
        switch self {
        case .unspecified: "未设置"
        case .free: "$0/月"
        case .plus: "$4.99/月"
        case .proTrial: "试用价因活动而异"
        case .pro: "$19.99/月"
        case .ultra5x: "$99.99/月"
        case .ultra20x: "$199.99/月"
        case .teamStandard: "年付 $20/席/月起"
        case .teamPremium: "年付 $100/席/月起"
        case .enterprise: "年付 $30/席/月起"
        case .other: "价格因方案而异"
        }
    }

    var pickerTitle: String {
        guard self != .unspecified else { return title }
        return "\(title) · \(priceSummary)"
    }

    var detail: String {
        switch self {
        case .unspecified: "等待 AGY CLI 有效额度窗口，也可手动选择套餐"
        case .free: "美国参考价 \(priceSummary) · 基础额度通常按周刷新"
        case .plus: "美国参考价 \(priceSummary) · 额度通常按周刷新"
        case .proTrial: "试用价因活动而异 · 权益可能低于付费 Pro"
        case .pro, .ultra5x, .ultra20x:
            "美国参考价 \(priceSummary) · 通常每 5 小时刷新并受周额度限制"
        case .teamStandard: "美国参考价 \(priceSummary) · 月付 $25/席/月"
        case .teamPremium: "美国参考价 \(priceSummary) · 月付 $125/席/月"
        case .enterprise: "美国参考价 \(priceSummary) · 月付 $35/席/月起 · 也可按量计费"
        case .other: "价格因方案而异 · 额度和权益以账户及官方说明为准"
        }
    }

    func detail(inference: AntigravityPlanInference?, at date: Date = Date()) -> String {
        guard self == .unspecified, let inference, inference.isCurrent(at: date) else { return detail }
        return inference.detail
    }

    func providerLabel(
        _ provider: String,
        inference: AntigravityPlanInference? = nil,
        at date: Date = Date()
    ) -> String {
        guard self == .unspecified else { return "\(provider) · \(title)（手动）" }
        guard let inference, inference.isCurrent(at: date) else { return provider }
        return "\(provider) · \(inference.title)（\(inference.sourceLabel)）"
    }

    static func resolved(from rawValue: String) -> Self {
        Self(rawValue: rawValue) ?? .unspecified
    }

    static func load(from defaults: UserDefaults = .standard) -> Self {
        resolved(from: defaults.string(forKey: AppPreferenceKeys.antigravityPlan) ?? "")
    }
}

enum AppTooltipConfiguration {
    static func apply(to defaults: UserDefaults = .standard) {
        defaults.set(500, forKey: "NSInitialToolTipDelay")
    }
}

enum AppColorSchemePreference: String, CaseIterable, Identifiable, Sendable {
    case system
    case light
    case dark

    var id: Self { self }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }

    static func resolved(from rawValue: String) -> Self {
        Self(rawValue: rawValue) ?? .system
    }

    static func load(from defaults: UserDefaults = .standard) -> Self {
        guard let rawValue = defaults.string(forKey: AppPreferenceKeys.colorScheme) else {
            return .system
        }
        return resolved(from: rawValue)
    }
}

enum AppSkinPreference: String, CaseIterable, Identifiable, Sendable {
    case standard
    case ink
    case celadon
    case dusk
    case cyber
    case xianxia

    var id: Self { self }
    var title: String {
        switch self {
        case .standard: "经典"
        case .ink: "水墨"
        case .celadon: "青瓷"
        case .dusk: "暮霞"
        case .cyber: "未来科技"
        case .xianxia: "仙侠"
        }
    }

    var detail: String {
        switch self {
        case .standard: "精密刻度 · 铝灰与钴蓝"
        case .ink: "雾白纸面 · 石墨与朱砂"
        case .celadon: "温润瓷白 · 青绿与涟漪"
        case .dusk: "落日余晖 · 暖灰与胭脂"
        case .cyber: "电光青 · 分段仪表与电路"
        case .xianxia: "月白青玉 · 长剑与远山"
        }
    }

    var fixedColorScheme: ColorScheme? {
        switch self {
        case .ink, .xianxia: .light
        case .cyber: .dark
        default: nil
        }
    }

    func effectiveColorScheme(for preference: AppColorSchemePreference) -> ColorScheme? {
        fixedColorScheme ?? preference.colorScheme
    }

    func calendarOpacity(for level: Int) -> Double {
        switch level {
        case 1: self == .ink ? 0.12 : 0.16
        case 2: self == .ink ? 0.22 : 0.28
        case 3: self == .ink ? 0.32 : 0.38
        default: 1
        }
    }

    static func resolved(from rawValue: String) -> Self {
        Self(rawValue: rawValue) ?? .standard
    }

    static func load(from defaults: UserDefaults = .standard) -> Self {
        resolved(from: defaults.string(forKey: AppPreferenceKeys.skin) ?? "")
    }
}

enum SubscriptionCyclePreference {
    static func load(from defaults: UserDefaults = .standard) -> Date? {
        guard defaults.object(forKey: AppPreferenceKeys.firstSubscriptionDate) != nil else {
            return nil
        }
        let timestamp = defaults.double(forKey: AppPreferenceKeys.firstSubscriptionDate)
        guard timestamp.isFinite, timestamp > 0 else { return nil }
        return Date(timeIntervalSince1970: timestamp)
    }
}

struct SubscriptionCycle: Equatable, Sendable {
    let start: Date
    let end: Date
}

enum SubscriptionCycleCalculator {
    static func cycle(
        containing date: Date,
        firstSubscribedAt: Date,
        calendar: Calendar
    ) -> SubscriptionCycle? {
        guard firstSubscribedAt <= date else { return nil }

        let firstComponents = calendar.dateComponents([.year, .month], from: firstSubscribedAt)
        let dateComponents = calendar.dateComponents([.year, .month], from: date)
        guard let firstYear = firstComponents.year,
              let firstMonth = firstComponents.month,
              let dateYear = dateComponents.year,
              let dateMonth = dateComponents.month else {
            return nil
        }

        var cycleIndex = max(0, (dateYear - firstYear) * 12 + dateMonth - firstMonth)
        guard var start = boundary(
            cycleIndex: cycleIndex,
            firstSubscribedAt: firstSubscribedAt,
            calendar: calendar
        ) else {
            return nil
        }

        if start > date {
            cycleIndex -= 1
            guard cycleIndex >= 0,
                  let previousStart = boundary(
                    cycleIndex: cycleIndex,
                    firstSubscribedAt: firstSubscribedAt,
                    calendar: calendar
                  ) else {
                return nil
            }
            start = previousStart
        }

        guard let end = boundary(
            cycleIndex: cycleIndex + 1,
            firstSubscribedAt: firstSubscribedAt,
            calendar: calendar
        ) else {
            return nil
        }
        return SubscriptionCycle(start: start, end: end)
    }

    private static func boundary(
        cycleIndex: Int,
        firstSubscribedAt: Date,
        calendar: Calendar
    ) -> Date? {
        calendar.date(byAdding: .month, value: cycleIndex, to: firstSubscribedAt)
    }
}

enum DashboardCloseBehavior: String, CaseIterable, Identifiable, Sendable {
    case closeDashboard
    case quitApplication

    var id: Self { self }

    var terminatesApplication: Bool {
        self == .quitApplication
    }

    static func resolved(from rawValue: String) -> Self {
        Self(rawValue: rawValue) ?? .closeDashboard
    }

    static func load(from defaults: UserDefaults = .standard) -> Self {
        guard let rawValue = defaults.string(
            forKey: AppPreferenceKeys.dashboardCloseBehavior
        ) else {
            return .closeDashboard
        }
        return resolved(from: rawValue)
    }
}

enum QuotaDisplayPreference: String, CaseIterable, Identifiable, Sendable {
    case used
    case remaining

    var id: Self { self }
}

enum SummaryPlacementPreference: String, CaseIterable, Identifiable, Sendable {
    case notch
    case menuBar

    var id: Self { self }

    static func load(from defaults: UserDefaults = .standard) -> Self {
        Self(rawValue: defaults.string(forKey: AppPreferenceKeys.summaryPlacement) ?? "") ?? .menuBar
    }
}

struct MenuBarLabelConfiguration: Equatable, Sendable {
    let showsLivePreview: Bool
    let quotaDisplay: QuotaDisplayPreference
    /// Which quotas the status item and notch show, independent of the dashboard and its popover.
    let quotaScope: QuotaDisplayScope
    let showsResetCountdown: Bool

    static let standard = MenuBarLabelConfiguration(
        showsLivePreview: true,
        quotaDisplay: .remaining,
        quotaScope: .all,
        showsResetCountdown: true
    )

    static func load(from defaults: UserDefaults = .standard) -> Self {
        Self(
            showsLivePreview: defaults.object(forKey: AppPreferenceKeys.showsLivePreview) as? Bool ?? true,
            quotaDisplay: QuotaDisplayPreference(
                rawValue: defaults.string(forKey: AppPreferenceKeys.quotaDisplay) ?? ""
            ) ?? .remaining,
            quotaScope: .load(.menuBar, from: defaults),
            showsResetCountdown: defaults.object(forKey: AppPreferenceKeys.showsResetCountdown) as? Bool ?? true
        )
    }
}

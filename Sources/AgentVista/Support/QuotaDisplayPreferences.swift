import SwiftUI

// Raw values form the persisted keys. The dashboard includes the popover, and the status item includes the notch.
enum QuotaDisplaySurface: String, CaseIterable, Sendable {
    case dashboard
    case menuBar

    func key(for option: QuotaDisplayOption) -> String {
        "\(rawValue).quotas.\(option.rawValue)"
    }
}

enum QuotaDisplayOption: String, CaseIterable, Sendable {
    case codexWeekly
    case antigravityFiveHour
    case antigravityWeekly
    case glmFiveHour
    case glmMonthly
    case deepSeekBalance

    var title: String {
        switch self {
        case .codexWeekly, .antigravityWeekly: "7 天额度"
        case .antigravityFiveHour, .glmFiveHour: "5 小时额度"
        case .glmMonthly: "月度额度"
        case .deepSeekBalance: "可用余额"
        }
    }

    var provider: QuotaProvider? {
        switch self {
        case .codexWeekly: .codex
        case .antigravityFiveHour, .antigravityWeekly: .antigravity
        case .glmFiveHour, .glmMonthly: .glm
        case .deepSeekBalance: nil
        }
    }

    // All pools of the same provider and window share one choice, regardless of model.
    init(quota: QuotaSnapshot) {
        switch quota.provider {
        case .codex: self = .codexWeekly
        case .antigravity: self = quota.window == .fiveHour ? .antigravityFiveHour : .antigravityWeekly
        case .glm: self = quota.window == .fiveHour ? .glmFiveHour : .glmMonthly
        }
    }

    func legacyValue(for surface: QuotaDisplaySurface, in defaults: UserDefaults) -> Bool? {
        if self == .deepSeekBalance { return nil }
        if provider == .glm {
            let old = self == .glmMonthly ? "piMonthly" : "piFiveHour"
            if let value = defaults.object(forKey: "\(surface.rawValue).quotas.\(old)") as? Bool { return value }
        }
        let fiveHour = self == .antigravityFiveHour || self == .glmFiveHour
        let key = fiveHour ? AppPreferenceKeys.showsFiveHourQuota : AppPreferenceKeys.showsWeeklyQuota
        return defaults.object(forKey: key) as? Bool
    }
}

struct QuotaDisplayScope: Equatable, Sendable {
    private let enabled: Set<QuotaDisplayOption>

    init(_ enabled: Set<QuotaDisplayOption>) {
        self.enabled = enabled
    }

    static let all = Self(Set(QuotaDisplayOption.allCases))
    static let none = Self([])

    static func load(_ surface: QuotaDisplaySurface, from defaults: UserDefaults = .standard) -> Self {
        Self(Set(QuotaDisplayOption.allCases.filter { option in
            defaults.object(forKey: surface.key(for: option)) as? Bool ?? option.legacyValue(for: surface, in: defaults) ?? true
        }))
    }

    subscript(_ option: QuotaDisplayOption) -> Bool { enabled.contains(option) }

    func includes(_ quota: QuotaSnapshot) -> Bool {
        self[QuotaDisplayOption(quota: quota)]
    }

    func includesAny(for provider: QuotaProvider) -> Bool {
        enabled.contains { $0.provider == provider }
    }

    func includesAny(in channel: UsageChannel, glmEnabled: Bool = false) -> Bool {
        enabled.contains { option in
            guard let provider = option.provider, provider != .glm || glmEnabled else { return false }
            return provider.isVisible(in: channel)
        }
    }
}

/// SwiftUI observes the individual defaults so a toggle writes only its own key.
/// Each surface observes only its own keys.
@propertyWrapper
struct QuotaDisplayPreferences: DynamicProperty {
    @AppStorage private var codexWeekly: Bool
    @AppStorage private var antigravityFiveHour: Bool
    @AppStorage private var antigravityWeekly: Bool
    @AppStorage private var glmFiveHour: Bool
    @AppStorage private var glmMonthly: Bool
    @AppStorage private var deepSeekBalance: Bool

    init(_ surface: QuotaDisplaySurface, store: UserDefaults? = nil) {
        func storage(_ option: QuotaDisplayOption) -> AppStorage<Bool> {
            AppStorage(
                wrappedValue: option.legacyValue(for: surface, in: store ?? .standard) ?? true,
                surface.key(for: option), store: store
            )
        }
        _codexWeekly = storage(.codexWeekly)
        _antigravityFiveHour = storage(.antigravityFiveHour)
        _antigravityWeekly = storage(.antigravityWeekly)
        _glmFiveHour = storage(.glmFiveHour)
        _glmMonthly = storage(.glmMonthly)
        _deepSeekBalance = storage(.deepSeekBalance)
    }

    func binding(for option: QuotaDisplayOption) -> Binding<Bool> {
        switch option {
        case .codexWeekly: $codexWeekly
        case .antigravityFiveHour: $antigravityFiveHour
        case .antigravityWeekly: $antigravityWeekly
        case .glmFiveHour: $glmFiveHour
        case .glmMonthly: $glmMonthly
        case .deepSeekBalance: $deepSeekBalance
        }
    }

    var projectedValue: Self { self }

    var wrappedValue: QuotaDisplayScope {
        QuotaDisplayScope(Set(QuotaDisplayOption.allCases.filter { binding(for: $0).wrappedValue }))
    }
}

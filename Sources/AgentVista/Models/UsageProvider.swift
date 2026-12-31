import Foundation

enum UsageProvider: String, Codable, CaseIterable, Sendable {
    case codex
    case antigravity
    case glm
    case deepSeek = "deepseek"

    var displayName: String {
        switch self {
        case .codex: "Codex"
        case .antigravity: "Antigravity"
        case .glm: "GLM"
        case .deepSeek: "DeepSeek"
        }
    }

    var sortRank: Int {
        switch self {
        case .codex: 0
        case .antigravity: 1
        case .glm: 2
        case .deepSeek: 3
        }
    }

    // Persisted Codex thread IDs predate namespacing. Preserve both formats on disk.
    private static let antigravityPrefix = "agy:"

    init(threadID: String) {
        if threadID.hasPrefix("glm:") {
            self = .glm
        } else if threadID.hasPrefix("deepseek:") {
            self = .deepSeek
        } else if threadID.hasPrefix(Self.antigravityPrefix) {
            self = .antigravity
        } else {
            self = .codex
        }
    }

    func threadID(for localID: String) -> String {
        switch self {
        case .codex: localID
        case .antigravity: Self.antigravityPrefix + localID
        case .glm, .deepSeek: rawValue + ":" + localID
        }
    }

    /// Which meters a provider exposes and where each one comes from. Quota and
    /// usage are measured independently; branches read this instead of the provider.
    struct Meters: Equatable, Sendable {
        enum QuotaStorage: Equatable, Sendable {
            /// Persisted with the thread's own records and attributed to its tokens.
            case persistedThreadBound
            /// Observed per account, kept in memory only, never attributed.
            case inMemoryAccountLevel
        }
        enum PlanSource: Equatable, Sendable {
            case quotaEvent
            case cliInference
            /// Derived statically from the provider identifier recorded with each usage event.
            case providerIdentifier
        }
        let quotaStorage: QuotaStorage
        let supportsTokenAttribution: Bool
        let planSource: PlanSource
    }

    var meters: Meters {
        switch self {
        case .codex:
            .init(quotaStorage: .persistedThreadBound, supportsTokenAttribution: true, planSource: .quotaEvent)
        case .antigravity:
            .init(quotaStorage: .inMemoryAccountLevel, supportsTokenAttribution: false, planSource: .cliInference)
        case .glm, .deepSeek:
            .init(quotaStorage: .inMemoryAccountLevel, supportsTokenAttribution: false, planSource: .providerIdentifier)
        }
    }
}

enum UsageSourceKind: String, Codable, Sendable {
    case cli
    case desktop
    case unknown
    case antigravityIDE
    case antigravityCLI
    case antigravityOrca
    case glmZCode, glmDSH, glmPI, deepSeekCLI, deepSeekPI

    var provider: UsageProvider {
        switch self {
        case .cli, .desktop, .unknown: .codex
        case .glmZCode, .glmDSH, .glmPI: .glm
        case .deepSeekCLI, .deepSeekPI: .deepSeek
        case .antigravityIDE, .antigravityCLI, .antigravityOrca: .antigravity
        }
    }
}

/// A filter on imported data, independent of collection preferences.
struct UsageChannel: Hashable, Sendable {
    let providers: Set<UsageProvider>

    static let all = UsageChannel(providers: Set(UsageProvider.allCases))
    static let noneSelected = UsageChannel(providers: [])
    static let codex = UsageChannel(providers: [.codex])
    static let antigravity = UsageChannel(providers: [.antigravity])
    static let glm = UsageChannel(providers: [.glm])
    static let deepSeek = UsageChannel(providers: [.deepSeek])

    func includes(_ provider: UsageProvider) -> Bool {
        providers.contains(provider)
    }

    func toggling(_ provider: UsageProvider) -> UsageChannel {
        UsageChannel(providers: providers.symmetricDifference([provider]))
    }

    /// The selected channel is a persisted setting shared by the dashboard and the popover;
    /// it survives restarts instead of resetting to everything.
    static func persisted(from defaults: UserDefaults = .standard) -> UsageChannel {
        func saved(_ provider: UsageProvider) -> Bool? {
            defaults.object(forKey: AppPreferenceKeys.usageChannel(provider)) as? Bool
        }
        // Older installations had only two active importers. Preserve a narrowed
        // filter on upgrade and include new sources for users viewing all usage.
        let includeNew = saved(.codex) != false && saved(.antigravity) != false
        return UsageChannel(providers: Set(UsageProvider.allCases.filter { provider in
            saved(provider) ?? (provider == .codex || provider == .antigravity || includeNew)
        }))
    }

    func save(to defaults: UserDefaults) {
        for provider in UsageProvider.allCases {
            defaults.set(includes(provider), forKey: AppPreferenceKeys.usageChannel(provider))
        }
    }
}

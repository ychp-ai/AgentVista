enum UsageProvider: String, Codable, CaseIterable, Sendable {
    case codex
    case antigravity

    var displayName: String {
        switch self {
        case .codex: "Codex"
        case .antigravity: "Antigravity"
        }
    }

    // Persisted Codex thread IDs predate namespacing. Preserve both formats on disk.
    private static let antigravityPrefix = "agy:"

    init(threadID: String) {
        self = threadID.hasPrefix(Self.antigravityPrefix) ? .antigravity : .codex
    }

    func threadID(for localID: String) -> String {
        switch self {
        case .codex: localID
        case .antigravity: Self.antigravityPrefix + localID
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

    var provider: UsageProvider {
        switch self {
        case .cli, .desktop, .unknown: .codex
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

    func includes(_ provider: UsageProvider) -> Bool {
        providers.contains(provider)
    }

    func toggling(_ provider: UsageProvider) -> UsageChannel {
        UsageChannel(providers: providers.symmetricDifference([provider]))
    }
}

enum PlanKind: String, Codable, Sendable {
    case free
    case go
    case plus
    case proLite
    case pro20x
    case proMax
    case businessStandard
    case businessPremium
    case enterprise
    case edu
    case antigravityLocalBudget

    var displayName: String {
        switch self {
        case .free: "Free"
        case .go: "Go"
        case .plus: "Plus"
        case .proLite: "Pro 100"
        case .pro20x: "Pro 200"
        case .proMax: "Pro 500"
        case .businessStandard: "Business Standard"
        case .businessPremium: "Business Premium"
        case .enterprise: "Enterprise"
        case .edu: "Edu"
        case .antigravityLocalBudget: "Antigravity"
        }
    }
}

struct PlanResolution: Equatable, Sendable {
    let kind: PlanKind
    let rawValue: String?
    let isInferred: Bool
}

struct TokenUsageDelta: Equatable, Sendable {
    let uncachedInput: Int64
    let cachedInput: Int64
    let visibleOutput: Int64
    let reasoning: Int64

    var total: Int64 {
        uncachedInput + cachedInput + visibleOutput + reasoning
    }
}

enum SessionLifecycleKind: String, Codable, Sendable {
    case started
    case completed
    case interrupted
    case rolledBack
}

struct SessionLifecycleEvent: Equatable, Sendable {
    let kind: SessionLifecycleKind
    let observedAtMilliseconds: Int64
    let turnID: String?
}

enum ActivityKind: String, Codable, Sendable {
    case skill
    case tool
}

struct ActivityCallSnapshot: Equatable, Sendable {
    let observedAtMilliseconds: Int64
    let callID: String?
    let toolNames: [String]
    let skillNames: [String]
}

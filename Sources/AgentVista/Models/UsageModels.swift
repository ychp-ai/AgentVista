enum PlanKind: String, Codable, Sendable {
    case free
    case go
    case plus
    case proLite
    case pro20x
    case proMax
    case businessStandard
    case businessPremium
    case businessUsage
    case enterprise
    case enterpriseAutomation
    case enterpriseUsage
    case edu, eduPlus, eduPro
    case research, researchPlus
    case glm, deepSeek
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
        case .businessUsage: "Business 按量计费"
        case .enterprise: "Enterprise"
        case .enterpriseAutomation: "Enterprise 自动化"
        case .enterpriseUsage: "Enterprise 按量计费"
        case .edu: "Edu"
        case .eduPlus: "Edu Plus"
        case .eduPro: "Edu Pro"
        case .research: "Academic Researchers"
        case .researchPlus: "Academic Researchers Plus"
        case .glm: "GLM"
        case .deepSeek: "DeepSeek"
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

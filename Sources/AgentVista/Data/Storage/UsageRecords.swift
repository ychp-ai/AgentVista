import Foundation

struct StoredUsageEvent: Sendable {
    let fingerprint: String
    let observedAtMilliseconds: Int64
    let threadID: String
    let turnID: String?
    let sourceKind: UsageSourceKind
    let model: String
    let plan: PlanResolution
    let usage: TokenUsageDelta
    let sourceFileID: String
    let sourceOffset: Int64
    let project: ProjectIdentity
    let workspace: WorkspaceIdentity

    init(
        fingerprint: String,
        observedAtMilliseconds: Int64,
        threadID: String,
        turnID: String? = nil,
        sourceKind: UsageSourceKind,
        model: String,
        plan: PlanResolution,
        usage: TokenUsageDelta,
        sourceFileID: String,
        sourceOffset: Int64,
        project: ProjectIdentity = .unknown,
        workspace: WorkspaceIdentity = .unknown
    ) {
        self.fingerprint = fingerprint
        self.observedAtMilliseconds = observedAtMilliseconds
        self.threadID = threadID
        self.turnID = turnID
        self.sourceKind = sourceKind
        self.model = model
        self.plan = plan
        self.usage = usage
        self.sourceFileID = sourceFileID
        self.sourceOffset = sourceOffset
        self.project = project
        self.workspace = workspace
    }
}

struct StoredWorkspaceBindingUsage: Sendable {
    let workspaceID: String
    let threadID: String
    let turnID: String
    let sourceFileID: String
    let sourceOffset: Int64
}

struct StoredQuotaEvent: Sendable {
    let fingerprint: String
    let threadID: String
    let observation: QuotaObservation
    let sourceKind: UsageSourceKind
}

struct StoredSessionStateEvent: Sendable {
    let fingerprint: String
    let threadID: String
    let turnID: String?
    let observedAtMilliseconds: Int64
    let kind: SessionLifecycleKind
    let sourceFileID: String
    let sourceOffset: Int64
}

struct StoredActivityEvent: Sendable {
    let fingerprint: String
    let observedAtMilliseconds: Int64
    let threadID: String
    let turnID: String?
    let kind: ActivityKind
    let name: String
    let sourceKind: UsageSourceKind
    let sourceFileID: String
    let sourceOffset: Int64
}

struct StoredActivityCount: Equatable, Sendable {
    let name: String
    let count: Int64
}

struct StoredDashboardActivityCount: Equatable, Sendable {
    let provider: UsageProvider
    let threadID: String
    let turnID: String?
    let kind: ActivityKind
    let name: String
    let today: Int
    let sevenDays: Int
    let thirtyDays: Int
    let allTime: Int
}

struct StoredSpawnActivity: Equatable, Sendable {
    let provider: UsageProvider
    let threadID: String
    let turnID: String
    let observedAtMilliseconds: Int64
}

struct StoredSession: Equatable, Sendable {
    let threadID: String
    let sourceKind: UsageSourceKind
    let createdAtMilliseconds: Int64?
    let updatedAtMilliseconds: Int64?
    let state: SessionStateSnapshot
    let lastModel: String?
    let lastPlan: PlanKind?
    let sourceFileID: String?

    // Preserve the stored discriminator even for sessions with an unknown source kind.
    var provider: UsageProvider = .codex

    var activity: SessionActivityState { state.activity }
    var archive: SessionArchiveState { state.archive }
    var childEdgeStatus: String? { state.childEdgeStatus }
    var activeTurnID: String? { state.activeTurnID }
}

struct FileCheckpoint: Sendable {
    let fileID: String
    let deviceID: Int64
    let inode: Int64
    let path: String
    let fileSize: Int64
    let committedOffset: Int64
    let generation: Int64
    let threadID: String?
    let lastRecordAtMilliseconds: Int64?
    let lastSuccessAtMilliseconds: Int64?
    let formatStatus: String
    let lastError: String?

    let currentModel: String?
    let currentTurnID: String?
    let currentPlan: PlanResolution?
    let counters: TokenCounters?
    let counterSegment: Int64
    let lastTokenAtMilliseconds: Int64?
    let activityCommittedOffset: Int64
    let project: ProjectIdentity?
    let workspace: WorkspaceIdentity?
    let sourceModifiedAtMilliseconds: Int64?
    let validationLineOffset: Int64?
    let validationFingerprint: String?

    init(
        fileID: String,
        deviceID: Int64,
        inode: Int64,
        path: String,
        fileSize: Int64,
        committedOffset: Int64,
        generation: Int64,
        threadID: String?,
        lastRecordAtMilliseconds: Int64?,
        lastSuccessAtMilliseconds: Int64?,
        formatStatus: String,
        lastError: String?,
        currentModel: String? = nil,
        currentTurnID: String? = nil,
        currentPlan: PlanResolution? = nil,
        counters: TokenCounters? = nil,
        counterSegment: Int64 = 0,
        lastTokenAtMilliseconds: Int64? = nil,
        activityCommittedOffset: Int64 = 0,
        project: ProjectIdentity? = nil,
        workspace: WorkspaceIdentity? = nil,
        sourceModifiedAtMilliseconds: Int64? = nil,
        validationLineOffset: Int64? = nil,
        validationFingerprint: String? = nil
    ) {
        self.fileID = fileID
        self.deviceID = deviceID
        self.inode = inode
        self.path = path
        self.fileSize = fileSize
        self.committedOffset = committedOffset
        self.generation = generation
        self.threadID = threadID
        self.lastRecordAtMilliseconds = lastRecordAtMilliseconds
        self.lastSuccessAtMilliseconds = lastSuccessAtMilliseconds
        self.formatStatus = formatStatus
        self.lastError = lastError
        self.currentModel = currentModel
        self.currentTurnID = currentTurnID
        self.currentPlan = currentPlan
        self.counters = counters
        self.counterSegment = counterSegment
        self.lastTokenAtMilliseconds = lastTokenAtMilliseconds
        self.activityCommittedOffset = activityCommittedOffset
        self.project = project
        self.workspace = workspace
        self.sourceModifiedAtMilliseconds = sourceModifiedAtMilliseconds
        self.validationLineOffset = validationLineOffset
        self.validationFingerprint = validationFingerprint
    }
}

struct ThreadCheckpoint: Sendable {
    let threadID: String
    let currentModel: String?
    let currentTurnID: String?
    let currentPlan: PlanResolution?
    let counters: TokenCounters?
    let counterSegment: Int64
    let lastTokenAtMilliseconds: Int64?
    let currentWorkspace: WorkspaceIdentity?

    init(
        threadID: String,
        currentModel: String?,
        currentTurnID: String? = nil,
        currentPlan: PlanResolution?,
        counters: TokenCounters?,
        counterSegment: Int64,
        lastTokenAtMilliseconds: Int64?,
        currentWorkspace: WorkspaceIdentity? = nil
    ) {
        self.threadID = threadID
        self.currentModel = currentModel
        self.currentTurnID = currentTurnID
        self.currentPlan = currentPlan
        self.counters = counters
        self.counterSegment = counterSegment
        self.lastTokenAtMilliseconds = lastTokenAtMilliseconds
        self.currentWorkspace = currentWorkspace
    }
}

struct ImportBatch: Sendable {
    let provider: UsageProvider
    let file: FileCheckpoint
    let usageEvents: [StoredUsageEvent]
    let quotaEvents: [StoredQuotaEvent]
    let stateEvents: [StoredSessionStateEvent]
    let activityEvents: [StoredActivityEvent]
    let sessions: [StoredSession]
    let threadCheckpoints: [ThreadCheckpoint]

    init(
        provider: UsageProvider = .codex,
        file: FileCheckpoint,
        usageEvents: [StoredUsageEvent],
        quotaEvents: [StoredQuotaEvent],
        stateEvents: [StoredSessionStateEvent],
        activityEvents: [StoredActivityEvent] = [],
        sessions: [StoredSession],
        threadCheckpoints: [ThreadCheckpoint]
    ) {
        self.provider = provider
        self.file = file
        self.usageEvents = usageEvents
        self.quotaEvents = quotaEvents
        self.stateEvents = stateEvents
        self.activityEvents = activityEvents
        self.sessions = sessions
        self.threadCheckpoints = threadCheckpoints
    }
}

struct StoredHourlyUsage: Equatable, Sendable {
    let hourStartMilliseconds: Int64
    let provider: UsageProvider
    let model: String
    let plan: PlanKind
    let uncachedInputTokens: Int64
    let cachedInputTokens: Int64
    let visibleOutputTokens: Int64
    let reasoningTokens: Int64
    let totalTokens: Int64
}

struct StoredUsageQueryRow: Sendable {
    let fingerprint: String
    let provider: UsageProvider
    let observedAtMilliseconds: Int64
    let threadID: String
    let turnID: String?
    let model: String
    let plan: PlanResolution
    let uncachedInputTokens: Int64
    let cachedInputTokens: Int64
    let visibleOutputTokens: Int64
    let reasoningTokens: Int64
    let totalTokens: Int64
    let project: ProjectIdentity
    let workspace: WorkspaceIdentity
    var sourceKind: UsageSourceKind = .unknown
}

struct StoredTurnLifecycleQueryRow: Equatable, Sendable {
    let threadID: String
    let turnID: String
    let observedAtMilliseconds: Int64
    let kind: SessionLifecycleKind
    let provider: UsageProvider
}

struct StoredSessionQueryRow: Sendable {
    let session: StoredSession
    let sourceLastRecordAtMilliseconds: Int64?
    let totalTokens: Int64
}

struct StoredSourceFacts: Sendable {
    let hasCLIData: Bool
    let hasDesktopData: Bool
    let indexHealth: SourceIndexHealth
    let lastSuccessfulRefreshMilliseconds: Int64?
    let hasDegradedFiles: Bool
    let hasUnsupportedFiles: Bool
}

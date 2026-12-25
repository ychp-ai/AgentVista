enum SourceIndexHealth: Equatable, Sendable {
    case available
    case missing
    case degraded(String)
}

enum ImportScope: Sendable, Equatable {
    case foreground
    case history
}

enum ImportIssueKind: String, Sendable {
    case discovery
    case index
    case read
    case decode
    case store
    case unsupportedFormat
}

struct ImportIssue: Error, Sendable, Equatable {
    let kind: ImportIssueKind
    let fileID: String?
    let detail: String
}

struct ImportResult: Sendable {
    let scope: ImportScope
    let processedFileCount: Int
    let skippedFileCount: Int
    let issues: [ImportIssue]
    let indexHealth: SourceIndexHealth
    let discoveredFileIDs: [String]?
    let successfullyProcessedFileIDs: [String]
    // A scan may advance checkpoints without changing any visible records.
    // In-memory titles and parent edges can also change without new events.
    var hasDashboardChanges: Bool

    init(
        scope: ImportScope,
        processedFileCount: Int,
        skippedFileCount: Int,
        issues: [ImportIssue],
        indexHealth: SourceIndexHealth,
        discoveredFileIDs: [String]?,
        successfullyProcessedFileIDs: [String] = [],
        hasDashboardChanges: Bool? = nil
    ) {
        self.scope = scope
        self.processedFileCount = processedFileCount
        self.skippedFileCount = skippedFileCount
        self.issues = issues
        self.indexHealth = indexHealth
        self.discoveredFileIDs = discoveredFileIDs
        self.successfullyProcessedFileIDs = successfullyProcessedFileIDs
        self.hasDashboardChanges = hasDashboardChanges ?? (processedFileCount > 0)
    }

    var isSuccessful: Bool { issues.isEmpty }

    var hasTransientFailure: Bool {
        issues.contains { issue in
            switch issue.kind {
            case .discovery, .read, .index: true
            case .decode, .unsupportedFormat, .store: false
            }
        }
    }
}

struct ImportProgress: Sendable, Equatable {
    enum Stage: Sendable, Equatable {
        case resetting
        case discovering
        case importing
        case finalizing
    }

    let stage: Stage
    let completedFileCount: Int
    let totalFileCount: Int?

    static let resetting = ImportProgress(
        stage: .resetting,
        completedFileCount: 0,
        totalFileCount: nil
    )

    static let discovering = ImportProgress(
        stage: .discovering,
        completedFileCount: 0,
        totalFileCount: nil
    )

    static func importing(completed: Int, total: Int) -> ImportProgress {
        ImportProgress(
            stage: .importing,
            completedFileCount: completed,
            totalFileCount: total
        )
    }

    static func finalizing(total: Int) -> ImportProgress {
        ImportProgress(
            stage: .finalizing,
            completedFileCount: total,
            totalFileCount: total
        )
    }

    var fractionCompleted: Double? {
        guard let totalFileCount else { return nil }
        guard totalFileCount > 0 else { return 1 }
        return min(max(Double(completedFileCount) / Double(totalFileCount), 0), 1)
    }
}

typealias ImportProgressHandler = @Sendable (ImportProgress) async -> Void

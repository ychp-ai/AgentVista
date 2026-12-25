import Foundation

/// Only the Codex writer calls this synchronous repair. It may add workspace
/// evidence, never rewrite token events or advance a file checkpoint.
final class CodexWorkspaceBindingRepair {
    private let store: UsageStore
    private let reader: IncrementalJSONLReader
    private let workspaces: CodexWorkspaceResolver

    private struct RepairInputs: Equatable {
        let bound: Set<String>
        let aliases: [String: String]
        let configurations: [String: Set<String>]
    }

    private struct RepairFile: Equatable {
        let size: Int64
        let modifiedAt: Int64
        let revision: Int64

        init(_ file: RolloutFile, revision: Int64) {
            self.revision = revision
            size = file.fileSize
            modifiedAt = file.modificationTimeMilliseconds
        }
    }

    private var repairInputs: RepairInputs?
    private var checkedFiles: [String: RepairFile] = [:]
    private var signatures: [String: Int] = [:]

    init(store: UsageStore, reader: IncrementalJSONLReader, workspaces: CodexWorkspaceResolver) {
        self.store = store
        self.reader = reader
        self.workspaces = workspaces
    }

    func reset() {
        repairInputs = nil
        checkedFiles = [:]
        signatures = [:]
    }

    func repair(_ rollouts: [RolloutFile], configurations: [String: Set<String>]) throws {
        guard !rollouts.isEmpty else {
            reset()
            return
        }
        let existingAliases = try store.workspaceAliases()
        let revisions = try store.usageFileRevisions(provider: .codex)
        let inputs = try RepairInputs(
            bound: store.boundWorkspaceIDs(),
            aliases: existingAliases, configurations: configurations
        )
        // A rollout may be imported after this pass, even if its file metadata
        // stays fixed. Changed database inputs must invalidate negative lookups.
        let unchanged = repairInputs == inputs
        var nextFiles: [String: RepairFile] = [:]
        var pendingFiles: Set<String> = []
        for file in rollouts {
            let stamp = RepairFile(file, revision: revisions[file.fileID, default: 0])
            nextFiles[file.fileID] = stamp
            if !unchanged || checkedFiles[file.fileID] != stamp { pendingFiles.insert(file.fileID) }
        }
        let candidates = try store.unboundCodexWorkspaceUsage(fileIDs: pendingFiles)
        let usageByFile = Dictionary(grouping: candidates, by: \.sourceFileID)
        if repairInputs?.configurations != inputs.configurations || repairInputs?.aliases != inputs.aliases {
            signatures.removeAll()
        }
        signatures = signatures.filter {
            nextFiles[$0.key] != nil && (!pendingFiles.contains($0.key) || usageByFile[$0.key] != nil)
        }
        let pendingRollouts = rollouts.filter { usageByFile[$0.fileID] != nil }
        for rollout in pendingRollouts.sorted(by: { $0.fileSize < $1.fileSize }) {
            guard let pending = usageByFile[rollout.fileID] else { continue }
            var hasher = Hasher()
            hasher.combine(rollout.fileSize)
            hasher.combine(rollout.modificationTimeMilliseconds)
            for usage in pending {
                hasher.combine(usage.workspaceID)
                hasher.combine(usage.sourceOffset)
                hasher.combine(usage.threadID)
                hasher.combine(usage.turnID)
            }
            let signature = hasher.finalize()
            guard signatures[rollout.fileID] != signature else { continue }
            guard let batch = try? reader.read(file: rollout.url, fromOffset: 0) else {
                nextFiles[rollout.fileID] = nil
                continue
            }
            try recoverBindings(
                lines: batch.lines, pending: pending, configurations: configurations, existingAliases: existingAliases
            )
            signatures[rollout.fileID] = signature
        }
        repairInputs = inputs
        checkedFiles = nextFiles
    }

    private func recoverBindings(
        lines: [JSONLLine], pending: [StoredWorkspaceBindingUsage],
        configurations: [String: Set<String>], existingAliases: [String: String]
    ) throws {
        let usageByOffset = Dictionary(grouping: pending, by: \.sourceOffset)
        var threadID: String?
        var turnID: String?
        var pathIdentity: String?
        var cleanedWorkspace: WorkspaceIdentity?
        var recoveredByConfiguration: [String: Set<String>] = [:]
        let decoder = JSONDecoder()
        for line in lines {
            guard let envelope = try? decoder.decode(WorkspaceBindingEnvelope.self, from: line.data) else {
                continue
            }
            switch envelope.type {
            case "session_meta":
                threadID = envelope.payload.id
                turnID = nil
                pathIdentity = nil
                cleanedWorkspace = nil
            case "turn_context":
                turnID = envelope.payload.turnID
                let roots = envelope.payload.workspaceRoots ?? []
                let cleanedRoots = workspaces.projectRootPaths(roots)
                pathIdentity = WorkspaceIdentity.resolve(rootPaths: cleanedRoots)?.id
                cleanedWorkspace = cleanedRoots.count < roots.count
                    ? workspaces.resolvedWorkspace(rootPaths: cleanedRoots, project: nil) : nil
            case "event_msg" where envelope.payload.type == "token_count":
                for usage in usageByOffset[line.endOffset] ?? []
                where usage.threadID == threadID && usage.turnID == turnID {
                    if let cleanedWorkspace, cleanedWorkspace.id != usage.workspaceID,
                       existingAliases[usage.workspaceID] == nil {
                        try store.upsertWorkspaceCatalog([cleanedWorkspace])
                        try store.setWorkspaceAlias(
                            sourceWorkspaceID: usage.workspaceID,
                            targetWorkspaceID: cleanedWorkspace.id
                        )
                    }
                    if let pathIdentity,
                       let configurationIDs = configurations[pathIdentity],
                       configurationIDs.count == 1, let configurationID = configurationIDs.first {
                        recoveredByConfiguration[configurationID, default: []].insert(usage.workspaceID)
                    }
                }
            default:
                break
            }
        }
        // Bind only with the original token offset, thread, turn and root-set evidence.
        // This repairs old Git fingerprints without changing usage or import checkpoints.
        for (configurationID, workspaceIDs) in recoveredByConfiguration {
            try store.addWorkspaceConfigurationBindings(workspaceIDs, configurationID: configurationID)
        }
    }
}

private struct WorkspaceBindingEnvelope: Decodable {
    let type: String
    let payload: Payload

    struct Payload: Decodable {
        let type: String?
        let id: String?
        let turnID: String?
        let workspaceRoots: [String]?

        enum CodingKeys: String, CodingKey {
            case type, id
            case turnID = "turn_id"
            case workspaceRoots = "workspace_roots"
        }
    }
}

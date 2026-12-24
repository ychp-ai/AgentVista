import Foundation

enum WorkspaceIdentityResolver {
    static func assignedWorkspaces(
        threadIDs: Set<String>,
        configurationIDsByThreadID: [String: String],
        configurations: [String: StoredWorkspaceConfiguration],
        parentThreadIDsByChildThreadID: [String: String]
    ) -> [String: WorkspaceUsageKey] {
        var result: [String: WorkspaceUsageKey] = [:]
        for threadID in threadIDs {
            var current = threadID
            var visited: Set<String> = []
            while visited.insert(current).inserted {
                if let configurationID = configurationIDsByThreadID[current] {
                    if let configuration = configurations[configurationID] {
                        result[threadID] = WorkspaceUsageKey(identity: configuration.identity)
                    }
                    break
                }
                guard let parent = parentThreadIDsByChildThreadID[current] else { break }
                current = parent
            }
        }
        return result
    }

    static func makeWorkspaceUsageAliases(
        from rows: UsageEventSlice,
        explicitAliases: [String: String],
        catalog: [String: WorkspaceIdentity],
        configurations: [String: StoredWorkspaceConfiguration],
        configurationBindings: [String: String]
    ) -> [WorkspaceUsageKey: WorkspaceUsageKey] {
        var graph = WorkspaceUsageIdentityGraph()
        var resolvedKeys: [WorkspaceUsageKey: WorkspaceUsageKey] = [:]
        // Repeated tokens for the same directory add no new edges. Keep the
        // first occurrence order for the graph and the last for inferred names.
        var seen: Set<WorkspaceProject> = []
        var confirmed: [WorkspaceProject] = []
        var inferred: [WorkspaceUsageKey: ProjectIdentity] = [:]
        for row in rows {
            let key = WorkspaceUsageKey(identity: row.workspace)
            if key.isInferred { inferred[key] = row.project }
            let pair = WorkspaceProject(workspace: key, project: row.project)
            guard seen.insert(pair).inserted else { continue }
            if !key.isInferred { confirmed.append(pair) }
            let configurationID = configurationBindings[row.workspace.id] ?? row.workspace.id
            let configuration = configurations[configurationID]
            let workspace = configuration?.identity ?? catalog[row.workspace.id] ?? row.workspace
            resolvedKeys[key] = WorkspaceUsageKey(identity: workspace)
            graph.add(row, workspace: workspace, mergeByDirectory: configuration == nil)
        }
        for sourceWorkspaceID in explicitAliases.keys.sorted() {
            guard let targetWorkspaceID = resolvedWorkspaceAliasTarget(
                for: sourceWorkspaceID,
                aliases: explicitAliases
            ) else { continue }
            let sourceID = configurationBindings[sourceWorkspaceID] ?? sourceWorkspaceID
            let targetID = configurationBindings[targetWorkspaceID] ?? targetWorkspaceID
            if let target = configurations[targetID]?.identity ?? catalog[targetID] {
                graph.add(identity: target)
            }
            graph.merge(sourceWorkspaceID: sourceID, into: targetID)
        }
        let aliases = graph.canonicalAliases()
        var result = resolvedKeys.mapValues { aliases[$0] ?? $0 }
        guard !inferred.isEmpty else { return result }
        var confirmedByPath: [String: Set<WorkspaceUsageKey>] = [:]
        var confirmedByRepository: [String: Set<WorkspaceUsageKey>] = [:]
        for row in confirmed {
            guard let target = result[row.workspace],
                  target.id != WorkspaceIdentity.unknown.id else { continue }
            confirmedByPath[row.project.id, default: []].insert(target)
            if let repositoryID = row.project.repositoryID {
                confirmedByRepository[repositoryID, default: []].insert(target)
            }
        }
        var configurationsByDirectory: [String: [StoredWorkspaceConfiguration]] = [:]
        for configuration in configurations.values {
            for directory in configuration.directories {
                configurationsByDirectory[directory.id, default: []].append(configuration)
            }
        }
        for (source, project) in inferred {
            guard explicitAliases[source.id] == nil else { continue }
            let configured = configurationsByDirectory[project.id] ?? []
            let singleton = configured.filter { $0.directories.count == 1 }
            let preferred = singleton.isEmpty ? configured : singleton
            let candidates: Set<WorkspaceUsageKey>
            if !preferred.isEmpty {
                candidates = Set(preferred.map { WorkspaceUsageKey(identity: $0.identity) })
            } else if let paths = confirmedByPath[project.id], !paths.isEmpty {
                candidates = paths
            } else if let repositoryID = project.repositoryID {
                candidates = confirmedByRepository[repositoryID] ?? []
            } else {
                candidates = []
            }
            if candidates.count == 1, let target = candidates.first {
                result[source] = target
            } else {
                // Without an unambiguous owner, display the working directory itself.
                result[source] = WorkspaceUsageKey(identity: WorkspaceIdentity(
                    id: source.id, name: project.name, rootCount: 1
                ))
            }
        }
        return result
    }

    private static func resolvedWorkspaceAliasTarget(
        for sourceWorkspaceID: String,
        aliases: [String: String]
    ) -> String? {
        var visited: Set<String> = [sourceWorkspaceID]
        var current = sourceWorkspaceID
        while let next = aliases[current] {
            guard visited.insert(next).inserted else { return nil }
            current = next
        }
        return current == sourceWorkspaceID ? nil : current
    }
}

struct WorkspaceUsageKey: Hashable {
    let id: String
    let name: String
    let rootCount: Int
    let isInferred: Bool

    init(identity: WorkspaceIdentity) {
        id = identity.id
        name = identity.name
        rootCount = identity.rootCount
        isInferred = identity.isInferred
    }
}

private struct WorkspaceProject: Hashable {
    let workspace: WorkspaceUsageKey
    let project: ProjectIdentity
}

private struct WorkspaceUsageMergeAnchor: Hashable {
    let workspaceName: String
    let identity: String
}

private struct WorkspaceUsageIdentityGraph {
    private var parents: [WorkspaceUsageKey: WorkspaceUsageKey] = [:]
    private var workspaceByAnchor: [WorkspaceUsageMergeAnchor: WorkspaceUsageKey] = [:]
    private var workspacesByID: [String: Set<WorkspaceUsageKey>] = [:]
    private var repositoryBackedWorkspaces: Set<WorkspaceUsageKey> = []
    private var explicitTargets: Set<WorkspaceUsageKey> = []

    mutating func add(identity: WorkspaceIdentity) {
        let workspace = WorkspaceUsageKey(identity: identity)
        add(workspace)
        for existing in workspacesByID[workspace.id] ?? [] {
            union(existing, workspace)
        }
        workspacesByID[workspace.id, default: []].insert(workspace)
    }

    mutating func add(_ row: StoredUsageQueryRow, workspace identity: WorkspaceIdentity, mergeByDirectory: Bool) {
        let workspace = WorkspaceUsageKey(identity: identity)
        add(identity: identity)

        if let repositoryID = row.project.repositoryID, !repositoryID.isEmpty {
            repositoryBackedWorkspaces.insert(workspace)
        }
        guard mergeByDirectory,
              workspace.id != WorkspaceIdentity.unknown.id,
              workspace.name != WorkspaceIdentity.unknown.name,
              workspace.rootCount == 1,
              !workspace.isInferred else { return }

        if row.project.id != ProjectIdentity.unknown.id {
            union(
                workspace,
                through: WorkspaceUsageMergeAnchor(
                    workspaceName: workspace.name,
                    identity: "path:\(row.project.id)"
                )
            )
        }
        if let repositoryID = row.project.repositoryID, !repositoryID.isEmpty {
            union(
                workspace,
                through: WorkspaceUsageMergeAnchor(
                    workspaceName: workspace.name,
                    identity: "repository:\(repositoryID)"
                )
            )
        }
    }

    mutating func merge(sourceWorkspaceID: String, into targetWorkspaceID: String) {
        guard let sources = workspacesByID[sourceWorkspaceID],
              let targets = workspacesByID[targetWorkspaceID],
              !sources.isEmpty,
              !targets.isEmpty else { return }
        for source in sources {
            for target in targets {
                union(source, target)
            }
        }
        explicitTargets.formUnion(targets)
    }

    mutating func canonicalAliases() -> [WorkspaceUsageKey: WorkspaceUsageKey] {
        var membersByRoot: [WorkspaceUsageKey: [WorkspaceUsageKey]] = [:]
        for workspace in Array(parents.keys) {
            membersByRoot[root(of: workspace), default: []].append(workspace)
        }

        var aliases: [WorkspaceUsageKey: WorkspaceUsageKey] = [:]
        for members in membersByRoot.values {
            guard let representative = members.sorted(by: isPreferredRepresentative).first else {
                continue
            }
            for workspace in members {
                aliases[workspace] = representative
            }
        }
        return aliases
    }

    private mutating func add(_ workspace: WorkspaceUsageKey) {
        if parents[workspace] == nil { parents[workspace] = workspace }
    }

    private mutating func union(
        _ workspace: WorkspaceUsageKey,
        through anchor: WorkspaceUsageMergeAnchor
    ) {
        guard let existing = workspaceByAnchor[anchor] else {
            workspaceByAnchor[anchor] = workspace
            return
        }
        union(existing, workspace)
    }

    private mutating func union(_ left: WorkspaceUsageKey, _ right: WorkspaceUsageKey) {
        let leftRoot = root(of: left)
        let rightRoot = root(of: right)
        if leftRoot != rightRoot {
            parents[rightRoot] = leftRoot
        }
    }

    private mutating func root(of workspace: WorkspaceUsageKey) -> WorkspaceUsageKey {
        add(workspace)
        guard let parent = parents[workspace], parent != workspace else { return workspace }
        let resolved = root(of: parent)
        parents[workspace] = resolved
        return resolved
    }

    private func isPreferredRepresentative(
        _ left: WorkspaceUsageKey,
        _ right: WorkspaceUsageKey
    ) -> Bool {
        let leftIsExplicitTarget = explicitTargets.contains(left)
        let rightIsExplicitTarget = explicitTargets.contains(right)
        if leftIsExplicitTarget != rightIsExplicitTarget {
            return leftIsExplicitTarget
        }
        let leftHasRepository = repositoryBackedWorkspaces.contains(left)
        let rightHasRepository = repositoryBackedWorkspaces.contains(right)
        if leftHasRepository != rightHasRepository {
            return leftHasRepository
        }
        if left.id != right.id { return left.id < right.id }
        if left.name != right.name { return left.name < right.name }
        if left.rootCount != right.rootCount { return left.rootCount < right.rootCount }
        return !left.isInferred && right.isInferred
    }
}

/// Only one workspace receives the AI worktime of a reply spanning multiple
/// workspaces. Prefer the root reply's own workspace, then the largest share.
struct ReplyWorkspaceOwnership {
    private struct Candidate {
        var tokens: Int64 = 0
        var containsRootUsage = false
    }

    private var candidatesByReply: [ThreadTurnKey: [WorkspaceUsageKey: Candidate]] = [:]

    mutating func record(_ row: StoredUsageQueryRow, reply: ThreadTurnKey, workspace: WorkspaceUsageKey) throws {
        var candidate = candidatesByReply[reply]?[workspace] ?? Candidate()
        candidate.tokens = try checkedAdd(candidate.tokens, row.totalTokens, context: "workspace.reply.owner")
        if row.threadID == reply.threadID && row.turnID == reply.turnID {
            candidate.containsRootUsage = true
        }
        candidatesByReply[reply, default: [:]][workspace] = candidate
    }

    func owners() -> [ThreadTurnKey: WorkspaceUsageKey] {
        candidatesByReply.compactMapValues { candidates in
            candidates.max { left, right in
                if left.value.containsRootUsage != right.value.containsRootUsage {
                    return !left.value.containsRootUsage && right.value.containsRootUsage
                }
                if left.value.tokens != right.value.tokens {
                    return left.value.tokens < right.value.tokens
                }
                if left.key.id != right.key.id { return left.key.id > right.key.id }
                return left.key.name > right.key.name
            }?.key
        }
    }
}

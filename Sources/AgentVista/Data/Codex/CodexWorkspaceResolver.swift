import Foundation

/// One resolver shared by catalog synchronization, repairs and rollout import.
/// Its repository and directory caches are confined to CodexImporter.
final class CodexWorkspaceResolver {
    private let rootURL: URL
    private let repositoryResolver: any RepositoryIdentityResolving
    private var resolvedProjects: [String: ProjectIdentity] = [:]
    private var workspaceCatalogByID: [String: WorkspaceIdentity] = [:]
    private var workspaceRootRepositoryIDs: [String: String] = [:]
    private var attemptedWorkspaceRootRepositories: Set<String> = []

    init(rootURL: URL, repositoryResolver: any RepositoryIdentityResolving) {
        self.rootURL = rootURL
        self.repositoryResolver = repositoryResolver
    }

    func reset() {
        resolvedProjects = [:]
        workspaceCatalogByID = [:]
        workspaceRootRepositoryIDs = [:]
        attemptedWorkspaceRootRepositories = []
    }

    func synchronize(_ inventory: CodexSourceInventory, in store: UsageStore) throws -> [String: Set<String>] {
        var configurations: [String: Set<String>] = [:]
        var discoveredWorkspaces: [WorkspaceIdentity] = []
        for metadata in inventory.workspaceMetadata {
            var matchingWorkspaceIDs: Set<String> = []
            for roots in metadata.historicalRootPaths {
                if let identity = resolvedWorkspace(
                    rootPaths: roots, project: nil, preferredName: metadata.name
                ) {
                    discoveredWorkspaces.append(identity)
                    matchingWorkspaceIDs.insert(identity.id)
                }
                if let pathIdentity = WorkspaceIdentity.resolve(rootPaths: projectRootPaths(roots)) {
                    matchingWorkspaceIDs.insert(pathIdentity.id)
                    configurations[pathIdentity.id, default: []].insert(metadata.configurationID)
                }
            }
            let paths = Set(projectRootPaths(metadata.rootPaths).compactMap { path -> String? in
                let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return nil }
                return URL(fileURLWithPath: trimmed).standardizedFileURL.path
            })
            let directories = paths.sorted().compactMap { path -> WorkspaceDirectory? in
                guard let project = ProjectIdentity.resolve(cwd: path) else { return nil }
                return WorkspaceDirectory(id: project.id, name: project.name)
            }
            try store.upsertWorkspaceConfiguration(
                StoredWorkspaceConfiguration(
                    id: metadata.configurationID,
                    name: metadata.name,
                    directories: directories,
                    updatedAtMilliseconds: metadata.updatedAtMilliseconds
                ),
                matchingWorkspaceIDs: matchingWorkspaceIDs,
                isCurrent: metadata.isCurrent
            )
        }
        try store.upsertWorkspaceCatalog(discoveredWorkspaces)
        workspaceCatalogByID = try store.workspaceCatalog()
        return configurations
    }

    func catalogIdentity(for workspace: WorkspaceIdentity) -> WorkspaceIdentity {
        workspaceCatalogByID[workspace.id] ?? workspace
    }

    func resolvedProject(from metadata: SessionMetadata) -> ProjectIdentity? {
        guard let project = metadata.project else { return nil }
        if project.repositoryID != nil {
            resolvedProjects[project.id] = project
            return project
        }
        if let cached = resolvedProjects[project.id] { return cached }
        let repositoryID = metadata.workingDirectory.flatMap {
            repositoryResolver.repositoryID(forWorkingDirectory: $0)
        }
        let resolved = project.associating(repositoryID: repositoryID)
        resolvedProjects[project.id] = resolved
        return resolved
    }

    func projectRootPaths(_ paths: [String]) -> [String] {
        let base = rootURL.appending(path: "visualizations").standardizedFileURL.path + "/"
        return paths.filter { rawPath in
            let path = URL(fileURLWithPath: rawPath.trimmingCharacters(in: .whitespacesAndNewlines))
                .standardizedFileURL.path
            guard path.hasPrefix(base) else { return true }
            let parts = path.dropFirst(base.count).split(separator: "/")
            guard parts.count == 4,
                  parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
                  parts.prefix(3).allSatisfy({ $0.allSatisfy(\.isNumber) }),
                  UUID(uuidString: String(parts[3])) != nil else { return true }
            return false
        }
    }

    func resolvedWorkspace(
        rootPaths: [String]?,
        project: ProjectIdentity?,
        preferredName: String? = nil
    ) -> WorkspaceIdentity? {
        let normalizedRoots = Array(Set(projectRootPaths(rootPaths ?? []).compactMap { rawPath -> String? in
            let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return URL(fileURLWithPath: trimmed).standardizedFileURL.path
        })).sorted()
        guard !normalizedRoots.isEmpty else { return nil }

        var repositoryIDsByRootPath: [String: String] = [:]
        for rootPath in normalizedRoots {
            if let repositoryID = workspaceRepositoryID(for: rootPath) {
                repositoryIDsByRootPath[rootPath] = repositoryID
            }
        }
        let rootName = normalizedRoots.count == 1
            ? URL(fileURLWithPath: normalizedRoots[0]).lastPathComponent : nil
        let fallbackRepositoryID: String?
        if normalizedRoots.count == 1, rootName == project?.name {
            fallbackRepositoryID = project?.repositoryID
        } else {
            fallbackRepositoryID = nil
        }
        guard let identity = WorkspaceIdentity.resolve(
            rootPaths: normalizedRoots,
            repositoryIDsByRootPath: repositoryIDsByRootPath,
            fallbackSingletonRepositoryID: fallbackRepositoryID,
            displayName: preferredName
        ) else {
            return nil
        }
        if preferredName != nil { return identity }
        guard let catalogIdentity = workspaceCatalogByID[identity.id] else { return identity }
        return WorkspaceIdentity(
            id: identity.id,
            name: catalogIdentity.name,
            rootCount: identity.rootCount,
            isInferred: false
        )
    }

    private func workspaceRepositoryID(for rootPath: String) -> String? {
        if let cached = workspaceRootRepositoryIDs[rootPath] { return cached }
        guard attemptedWorkspaceRootRepositories.insert(rootPath).inserted else { return nil }
        guard let resolved = repositoryResolver.repositoryID(forWorkingDirectory: rootPath) else {
            return nil
        }
        workspaceRootRepositoryIDs[rootPath] = resolved
        return resolved
    }
}

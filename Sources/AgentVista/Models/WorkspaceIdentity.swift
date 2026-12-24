import CryptoKit
import Foundation

struct ProjectIdentity: Hashable, Sendable {
    let id: String
    let name: String
    let repositoryID: String?

    init(id: String, name: String, repositoryID: String? = nil) {
        self.id = id
        self.name = name
        self.repositoryID = repositoryID
    }

    static let unknown = ProjectIdentity(id: "unknown", name: "未识别项目")

    static func resolve(cwd: String?) -> ProjectIdentity? {
        guard let cwd = cwd?.trimmingCharacters(in: .whitespacesAndNewlines),
              !cwd.isEmpty else { return nil }
        let standardizedPath = URL(fileURLWithPath: cwd).standardizedFileURL.path
        let name = URL(fileURLWithPath: standardizedPath).lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != "/" else { return nil }
        let id = SHA256.hash(data: Data(standardizedPath.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        return ProjectIdentity(id: id, name: name)
    }

    func associating(repositoryID: String?) -> ProjectIdentity {
        ProjectIdentity(id: id, name: name, repositoryID: repositoryID)
    }
}

struct WorkspaceIdentity: Equatable, Sendable {
    private static let legacyUnknownName = "未识别工作区"
    private static let unknownName = "未识别项目"

    let id: String
    let name: String
    let rootCount: Int
    let isInferred: Bool

    init(id: String, name: String, rootCount: Int, isInferred: Bool = false) {
        self.id = id
        self.name = name == Self.legacyUnknownName ? Self.unknownName : name
        self.rootCount = rootCount
        self.isInferred = isInferred
    }

    static let unknown = WorkspaceIdentity(
        id: "unknown",
        name: unknownName,
        rootCount: 0,
        isInferred: false
    )

    static func resolve(
        rootPaths: [String]?,
        repositoryIDsByRootPath: [String: String] = [:],
        fallbackSingletonRepositoryID: String? = nil,
        displayName: String? = nil
    ) -> WorkspaceIdentity? {
        let roots = Array(Set((rootPaths ?? []).compactMap { rawPath -> String? in
            let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return URL(fileURLWithPath: trimmed).standardizedFileURL.path
        })).sorted()
        guard !roots.isEmpty else { return nil }

        var normalizedRepositoryIDs: [String: String] = [:]
        for (path, repositoryID) in repositoryIDsByRootPath {
            normalizedRepositoryIDs[
                URL(fileURLWithPath: path).standardizedFileURL.path
            ] = repositoryID
        }
        let rootIDs = roots.map { path -> String in
            if let repositoryID = normalizedRepositoryIDs[path], !repositoryID.isEmpty {
                return "repository:\(repositoryID)"
            }
            if roots.count == 1,
               let fallbackSingletonRepositoryID,
               !fallbackSingletonRepositoryID.isEmpty {
                return "repository:\(fallbackSingletonRepositoryID)"
            }
            let pathID = SHA256.hash(data: Data(path.utf8))
                .map { String(format: "%02x", $0) }
                .joined()
            return "path:\(pathID)"
        }
        let canonical = "workspace-v2|" + rootIDs.sorted().joined(separator: "|")
        let id = SHA256.hash(data: Data(canonical.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        let names = roots.map {
            URL(fileURLWithPath: $0).lastPathComponent
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty }
        let preferredName = displayName?
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        let name = if let preferredName, !preferredName.isEmpty {
            String(preferredName.prefix(120))
        } else {
            names.isEmpty ? unknownName : names.joined(separator: " + ")
        }
        return WorkspaceIdentity(
            id: id,
            name: name,
            rootCount: roots.count,
            isInferred: false
        )
    }

    static func inferFromProject(_ project: ProjectIdentity?) -> WorkspaceIdentity? {
        guard let project, project != .unknown else { return nil }
        let canonical = "workspace-cwd-inference-v1|\(project.id)"
        let id = SHA256.hash(data: Data(canonical.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        return WorkspaceIdentity(
            id: id,
            name: project.name,
            rootCount: 1,
            isInferred: true
        )
    }
}

struct WorkspaceDirectory: Codable, Equatable, Sendable, Identifiable {
    let id: String
    let name: String
}

struct StoredWorkspaceConfiguration: Equatable, Sendable {
    let id: String
    let name: String
    let directories: [WorkspaceDirectory]
    let updatedAtMilliseconds: Int64

    var identity: WorkspaceIdentity {
        WorkspaceIdentity(id: id, name: name, rootCount: directories.count)
    }
}

import CryptoKit
import Darwin
import Foundation

struct SessionMetadata: Equatable, Sendable {
    let threadID: String
    let source: UsageSourceKind
    let formatVersion: String
    let project: ProjectIdentity?
    let workingDirectory: String?

    init(
        threadID: String,
        source: UsageSourceKind,
        formatVersion: String,
        project: ProjectIdentity? = nil,
        workingDirectory: String? = nil
    ) {
        self.threadID = threadID
        self.source = source
        self.formatVersion = formatVersion
        self.project = project
        self.workingDirectory = workingDirectory
    }
}

protocol RepositoryIdentityResolving: Sendable {
    func repositoryID(forWorkingDirectory workingDirectory: String) -> String?
}

// Background imports only use repository metadata already present in Codex records.
// Inspecting recorded working directories can trigger macOS Files and Folders prompts.
struct CodexMetadataRepositoryIdentityResolver: RepositoryIdentityResolving {
    func repositoryID(forWorkingDirectory workingDirectory: String) -> String? { nil }
}

struct GitRepositoryIdentityResolver: RepositoryIdentityResolving {
    private let executableURL: URL
    private let commandTimeout: DispatchTimeInterval

    init(
        executableURL: URL = URL(fileURLWithPath: "/usr/bin/git"),
        commandTimeout: DispatchTimeInterval = .seconds(2)
    ) {
        self.executableURL = executableURL
        self.commandTimeout = commandTimeout
    }

    static func repositoryID(repositoryURL: String?) -> String? {
        guard var normalized = repositoryURL?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !normalized.isEmpty else { return nil }
        while normalized.hasSuffix("/") { normalized.removeLast() }
        if normalized.hasSuffix(".git") { normalized.removeLast(4) }
        return fingerprint("git-repository-v1|remote|\(normalized)")
    }

    func repositoryID(forWorkingDirectory workingDirectory: String) -> String? {
        let directory = URL(fileURLWithPath: workingDirectory).standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory),
              isDirectory.boolValue,
              runGit(["-C", directory.path, "rev-parse", "--is-inside-work-tree"]) == "true" else {
            return nil
        }

        if let repositoryID = Self.repositoryID(repositoryURL: runGit([
            "-C", directory.path, "config", "--get", "remote.origin.url"
        ])) {
            return repositoryID
        }
        let rootCommit = runGit(["-C", directory.path, "rev-list", "--max-parents=0", "HEAD"])?
            .split(whereSeparator: \.isNewline)
            .map(String.init)
            .sorted()
            .joined(separator: ",")

        let canonical: String?
        if let rootCommit, !rootCommit.isEmpty {
            canonical = "git-repository-v1|roots|\(rootCommit)"
        } else if let commonDirectory = runGit([
            "-C", directory.path, "rev-parse", "--path-format=absolute", "--git-common-dir"
        ]), !commonDirectory.isEmpty {
            canonical = "git-repository-v1|common|\(commonDirectory)"
        } else {
            canonical = nil
        }

        guard let canonical else { return nil }
        return Self.fingerprint(canonical)
    }

    private static func fingerprint(_ canonical: String) -> String {
        SHA256.hash(data: Data(canonical.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private func runGit(_ arguments: [String]) -> String? {
        let process = Process()
        let standardOutput = Pipe()
        let completion = DispatchSemaphore(value: 0)
        process.executableURL = executableURL
        process.arguments = arguments
        process.standardOutput = standardOutput
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { _ in completion.signal() }

        do {
            try process.run()
        } catch {
            return nil
        }
        guard completion.wait(timeout: .now() + commandTimeout) == .success else {
            process.terminate()
            if completion.wait(timeout: .now() + 1) == .timedOut, process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                _ = completion.wait(timeout: .now() + 1)
            }
            return nil
        }
        guard process.terminationStatus == 0 else { return nil }
        return String(data: standardOutput.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct TurnContext: Equatable, Sendable {
    let turnID: String
    let model: String
    let workspace: WorkspaceIdentity?
    let workspaceRootPaths: [String]?

    init(
        turnID: String,
        model: String,
        workspace: WorkspaceIdentity?,
        workspaceRootPaths: [String]? = nil
    ) {
        self.turnID = turnID
        self.model = model
        self.workspace = workspace
        self.workspaceRootPaths = workspaceRootPaths
    }
}

struct TokenCounters: Equatable, Sendable {
    let input: Int64
    let cachedInput: Int64
    let output: Int64
    let reasoning: Int64
}

struct RawQuotaWindow: Equatable, Sendable {
    let windowMinutes: Int
    let usedPercent: Double
    let resetsAtSeconds: Int64?
}

struct TokenCounterSnapshot: Equatable, Sendable {
    let observedAtMilliseconds: Int64
    let counters: TokenCounters?
    let planRaw: String?
    let quotas: [RawQuotaWindow]
}

enum CodexDecodedEvent: Equatable, Sendable {
    case session(SessionMetadata)
    case turn(TurnContext)
    case token(TokenCounterSnapshot)
    case lifecycle(SessionLifecycleEvent)
    case activity(ActivityCallSnapshot)
}

import CryptoKit
import Foundation

enum GLMRegion: String, Codable, CaseIterable, Identifiable, Sendable {
    case china
    case global

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .china: "国内（open.bigmodel.cn）"
        case .global: "全球（api.z.ai）"
        }
    }

    /// Z.AI coding-plan usage monitor. Field names and windows are validated by
    /// GLMQuotaReader; nothing here is sent except the key in the Authorization header.
    var quotaEndpoint: URL {
        switch self {
        case .china: URL(string: "https://open.bigmodel.cn/api/monitor/usage/quota/limit")!
        case .global: URL(string: "https://api.z.ai/api/monitor/usage/quota/limit")!
        }
    }
}

enum AccountService: String, Identifiable, Sendable {
    case glm
    case deepSeek = "deepseek"

    var id: String { rawValue }
    var title: String { self == .glm ? "GLM Coding Plan" : "DeepSeek" }
    var usageProvider: UsageProvider { self == .glm ? .glm : .deepSeek }
    var usageKey: String { self == .glm ? AppPreferenceKeys.glmUsageEnabled : AppPreferenceKeys.deepSeekUsageEnabled }
    func collectsUsage(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: usageKey) as? Bool ?? true
    }

    var enabledKey: String {
        self == .glm ? AppPreferenceKeys.glmCollectionEnabled : AppPreferenceKeys.deepSeekCollectionEnabled
    }
    var isEnabled: Bool { UserDefaults.standard.bool(forKey: enabledKey) }

    func store(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> AccountCredentialStore {
        let url = home.appendingPathComponent("Library/Application Support/AgentVista/\(rawValue)-credential.json")
        return AccountCredentialStore(url: url, service: self)
    }
}

struct AccountCredential: Equatable, Sendable {
    let region: GLMRegion?
    let key: String

    init(region: GLMRegion?, key: String) {
        self.region = region
        self.key = key.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var service: AccountService { region == nil ? .deepSeek : .glm }
    var endpointID: String { region?.rawValue ?? AccountService.deepSeek.rawValue }

    var fingerprint: String {
        SHA256.hash(data: Data("\(endpointID)|\(key)".utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func isValidKey(_ key: String) -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed.utf8.count <= 512 && trimmed.utf8.allSatisfy { byte in
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) || [45, 46, 95].contains(byte)
        }
    }
}

/// Separate 0600 files keep each provider's key out of logs, SQLite and preferences.
/// The existing GLM document format and filename remain valid.
struct AccountCredentialStore: Sendable {
    static let maximumFileBytes = 4 * 1_024

    let url: URL

    let service: AccountService

    init(url: URL, service: AccountService = .glm) {
        self.url = url
        self.service = service
    }

    func load() -> AccountCredential? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: Self.maximumFileBytes + 1),
              data.count <= Self.maximumFileBytes,
              let document = try? JSONDecoder().decode(Document.self, from: data),
              document.version == 1,
              AccountCredential.isValidKey(document.key) else { return nil }
        let credential = AccountCredential(region: GLMRegion(rawValue: document.region), key: document.key)
        guard credential.service == service, credential.endpointID == document.region else { return nil }
        return credential
    }

    /// Passing nil removes the stored credential.
    func save(_ credential: AccountCredential?) throws {
        let fileManager = FileManager.default
        guard let credential else {
            if fileManager.fileExists(atPath: url.path) { try fileManager.removeItem(at: url) }
            return
        }
        guard credential.service == service, AccountCredential.isValidKey(credential.key) else { throw AccountCredentialStoreError.invalidKey }
        let data = try JSONEncoder().encode(Document(version: 1, region: credential.endpointID, key: credential.key))
        try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Create with 0600 before any content lands on disk, then swap atomically.
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(service.rawValue)-credential-\(UUID().uuidString).tmp")
        guard fileManager.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw AccountCredentialStoreError.writeFailed
        }
        defer { try? fileManager.removeItem(at: temporary) }
        if fileManager.fileExists(atPath: url.path) {
            _ = try fileManager.replaceItemAt(url, withItemAt: temporary)
        } else {
            try fileManager.moveItem(at: temporary, to: url)
        }
        try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private struct Document: Codable {
        let version: Int
        let region: String
        let key: String
    }
}

enum AccountCredentialStoreError: Error {
    case invalidKey
    case writeFailed
}

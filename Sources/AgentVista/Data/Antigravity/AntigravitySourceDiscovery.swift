import Foundation

struct AntigravitySourceRoots: Sendable {
    let ide: URL
    let cli: URL
    let orca: URL

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        ide = home.appendingPathComponent(".gemini/antigravity", isDirectory: true)
        cli = home.appendingPathComponent(".gemini/antigravity-cli", isDirectory: true)
        orca = home.appendingPathComponent("Library/Application Support/orca/agy-sessions", isDirectory: true)
    }
}

struct AntigravitySource: Equatable, Sendable {
    let fileID: String
    let threadID: String
    let conversationID: String
    let url: URL
    let dataRoot: URL
    let kind: UsageSourceKind
    let appDataDirectory: String?
    let deviceID: Int64
    let inode: Int64
    let fileSize: Int64
    let modifiedAtMilliseconds: Int64
}

struct AntigravitySourceInventory: Sendable {
    let sources: [AntigravitySource]
    let issues: [ImportIssue]
    var evidence: AntigravityScanEvidence?
}

/// A short-lived record of the discovery inputs, including missing transcripts
/// and duplicate roots. A directory timestamp alone cannot detect appends.
struct AntigravityScanEvidence: Sendable {
    private struct Stamp: Equatable, Sendable {
        let device: UInt64?
        let inode: UInt64?
        let size: UInt64?
        let modified: Date?

        init(_ attributes: [FileAttributeKey: Any]?) {
            device = (attributes?[.systemNumber] as? NSNumber)?.uint64Value
            inode = (attributes?[.systemFileNumber] as? NSNumber)?.uint64Value
            size = (attributes?[.size] as? NSNumber)?.uint64Value
            modified = attributes?[.modificationDate] as? Date
        }
    }

    private var inputs: [String: Stamp] = [:]
    private let started = ContinuousClock.now

    mutating func record(_ path: String) {
        record(path, attributes: try? FileManager.default.attributesOfItem(atPath: path))
    }

    mutating func record(_ path: String, attributes: [FileAttributeKey: Any]?) {
        inputs[path] = Stamp(attributes)
    }

    var isCurrent: Bool {
        guard started.duration(to: .now) < .seconds(60) else { return false }
        return inputs.allSatisfy { path, original in
            !Task.isCancelled && Stamp(try? FileManager.default.attributesOfItem(atPath: path)) == original
        }
    }
}

struct AntigravitySourceDiscovery {
    let roots: AntigravitySourceRoots
    private let fileManager = FileManager.default

    init(roots: AntigravitySourceRoots = AntigravitySourceRoots()) {
        self.roots = roots
    }

    func discover(scope: ImportScope, now: Date = Date(), calendar: Calendar = .current) throws -> [AntigravitySource] {
        scan(scope: scope, now: now, calendar: calendar).sources
    }

    func scan(
        scope: ImportScope, now: Date = Date(), calendar: Calendar = .current, trackChanges: Bool = false
    ) -> AntigravitySourceInventory {
        var evidence = trackChanges ? AntigravityScanEvidence() : nil
        evidence?.record(roots.orca.path)
        var rootsToScan: [(URL, UsageSourceKind, String?)] = [
            (roots.ide, .antigravityIDE, nil),
            (roots.cli, .antigravityCLI, nil)
        ]
        var issues: [ImportIssue] = []
        do {
            for entry in try directories(in: roots.orca) {
                rootsToScan.append((entry, .antigravityOrca, entry.lastPathComponent))
            }
        } catch {
            issues.append(.init(kind: .discovery, fileID: nil, detail: "orca-roots-unavailable"))
        }

        var selected: [String: AntigravitySource] = [:]
        for (root, kind, appDataDirectory) in rootsToScan {
            let entries: [URL]
            do {
                let brain = root.appendingPathComponent("brain", isDirectory: true)
                evidence?.record(brain.path)
                if evidence != nil {
                    let index = root.appendingPathComponent("conversation_summaries.db").path
                    for suffix in ["", "-wal", "-shm"] { evidence?.record(index + suffix) }
                }
                entries = try directories(in: brain)
            } catch {
                issues.append(.init(kind: .discovery, fileID: nil, detail: "source-root-unavailable"))
                continue
            }
            for directory in entries {
                guard let uuid = UUID(uuidString: directory.lastPathComponent) else { continue }
                let id = uuid.uuidString.lowercased()
                let url = directory.appendingPathComponent(".system_generated/logs/transcript.jsonl")
                let attributes = try? fileManager.attributesOfItem(atPath: url.path)
                evidence?.record(url.path, attributes: attributes)
                guard let attributes,
                      attributes[.type] as? FileAttributeType == .typeRegular,
                      let device = attributes[.systemNumber] as? NSNumber,
                      let inode = attributes[.systemFileNumber] as? NSNumber,
                      let size = attributes[.size] as? NSNumber,
                      let modified = attributes[.modificationDate] as? Date else { continue }
                let source = AntigravitySource(
                    fileID: "agy-file:\(id)", threadID: UsageProvider.antigravity.threadID(for: id), conversationID: id,
                    url: url, dataRoot: root, kind: kind, appDataDirectory: appDataDirectory,
                    deviceID: Int64(bitPattern: device.uint64Value), inode: Int64(bitPattern: inode.uint64Value),
                    fileSize: size.int64Value,
                    modifiedAtMilliseconds: Int64((modified.timeIntervalSince1970 * 1_000).rounded())
                )
                if let existing = selected[id],
                   existing.modifiedAtMilliseconds > source.modifiedAtMilliseconds ||
                    (existing.modifiedAtMilliseconds == source.modifiedAtMilliseconds && existing.url.path < source.url.path) {
                    continue
                }
                selected[id] = source
            }
        }
        let all = selected.values.sorted { $0.threadID < $1.threadID }
        guard scope == .foreground, let newest = all.max(by: { $0.modifiedAtMilliseconds < $1.modifiedAtMilliseconds }) else {
            return AntigravitySourceInventory(sources: all, issues: issues, evidence: evidence)
        }
        let start = Int64((calendar.startOfDay(for: now).timeIntervalSince1970 * 1_000).rounded())
        return AntigravitySourceInventory(
            sources: all.filter { $0.modifiedAtMilliseconds >= start || $0.threadID == newest.threadID }, issues: issues
        )
    }

    private func directories(in url: URL) throws -> [URL] {
        guard fileManager.fileExists(atPath: url.path) else { return [] }
        return try fileManager.contentsOfDirectory(
            at: url, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles]
        ).filter { entry in
            guard let values = try? entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return false }
            return values.isDirectory == true && values.isSymbolicLink != true
        }.sorted { $0.path < $1.path }
    }
}

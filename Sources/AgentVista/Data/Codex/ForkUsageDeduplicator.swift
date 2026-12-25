import CryptoKit
import Foundation

enum UsageEventIdentity {
    private static let hex = Array("0123456789abcdef".utf8)

    static func fingerprint(threadID: String, segment: Int64, counters: TokenCounters) -> String {
        let value = "usage-v2|\(threadID)|\(segment)|\(counters.input)|\(counters.cachedInput)|\(counters.output)|\(counters.reasoning)"
        // Preserve the v2 bytes without allocating a format string per byte.
        var bytes: [UInt8] = []
        bytes.reserveCapacity(64)
        for byte in SHA256.hash(data: Data(value.utf8)) {
            bytes.append(hex[Int(byte >> 4)])
            bytes.append(hex[Int(byte & 15)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}

/// Older forks can copy usage under the child's ID and rewrite all timestamps.
/// Only explicit fork ancestors with matching counters, segment and compatible turn
/// provide evidence of a copy. Ordinary subagent relationships are not sufficient.
struct ForkUsageDeduplicator {
    private var headerCache: [String: (file: RolloutFile, header: Header?)] = [:]
    private var snapshotCache: [String: (file: RolloutFile, snapshots: [Snapshot])] = [:]
    /// Only a successful, committed reconciliation can be reused. A changed
    /// database (including a late parent), file inventory or marker invalidates it.
    private var reconciled: (files: [RolloutFile], revisions: [Int64: Int64])?
    private let decoder = CodexEventDecoder()
    private let timestampParser = CodexTimestampParser()

    mutating func reconcile(in files: [RolloutFile], store: UsageStore) throws {
        try Task.checkCancellation()
        if let reconciled, reconciled.files == files,
           try !store.hasPendingForkReconciliation(),
           try store.usageDayRevisions() == reconciled.revisions {
            return
        }
        reconciled = nil
        let copies = try checkedCopies(in: files, store: store)
        try Task.checkCancellation()
        try store.removeCopiedUsageEvents(copies)
        if !copies.isEmpty {
            reconciled = (files, try store.usageDayRevisions())
        }
    }

    mutating func checkedCopies(in files: [RolloutFile], store: UsageStore) throws -> [String: String] {
        var failure: ImportIssue?
        let copies = try copiedFingerprints(in: files) { fileID in
            failure = .init(kind: .read, fileID: fileID, detail: "fork-header-read-failed")
        }
        if let failure { throw failure }
        // A temporarily missing file is not evidence that its committed
        // copies disappeared. An archive move may retain the same thread.
        let missing = try store.pendingForkFiles().filter { headerCache[$0]?.header == nil }
        if !missing.isEmpty {
            let available = Set(headerCache.values.compactMap { $0.header?.id })
            let prior = try store.fileCheckpoints(fileIDs: missing)
            for id in missing where prior[id]?.threadID.map(available.contains) != true {
                throw ImportIssue(kind: .read, fileID: id, detail: "fork-source-unavailable")
            }
        }
        return copies
    }

    mutating func copiedFingerprints(
        in files: [RolloutFile], onReadFailure: (String) -> Void = { _ in }
    ) throws -> [String: String] {
        let headers = try readHeaders(in: files, onReadFailure: onReadFailure)
        var ancestors: [String: [(id: String, cutoff: Int64)]] = [:]
        for header in headers.values where header.forkedFromID != nil {
            var chain: [(id: String, cutoff: Int64)] = []
            var seen: Set<String> = [header.id]
            var current = header
            var cutoff = Int64.max
            while let parent = current.forkedFromID, let createdAt = current.createdAt {
                guard seen.insert(parent).inserted else { chain = []; break }
                cutoff = min(cutoff, createdAt)
                chain.append((parent, cutoff))
                guard let next = headers[parent] else { break }
                current = next
            }
            if !chain.isEmpty { ancestors[header.id] = chain }
        }
        guard !ancestors.isEmpty else {
            snapshotCache.removeAll()
            return [:]
        }
        let related = Set(ancestors.keys).union(ancestors.values.flatMap { $0.map(\.id) })
        snapshotCache = snapshotCache.filter { id, _ in
            headerCache[id]?.header.map { related.contains($0.id) } ?? false
        }
        var snapshots: [String: [String: Snapshot]] = [:]
        for file in files {
            try Task.checkCancellation()
            guard let header = headerCache[file.fileID]?.header, related.contains(header.id) else { continue }
            if snapshotCache[file.fileID]?.file != file {
                snapshotCache[file.fileID] = (file, try readSnapshots(file))
            }
            for snapshot in snapshotCache[file.fileID]?.snapshots ?? [] {
                if let existing = snapshots[snapshot.threadID]?[snapshot.counterKey],
                   existing.observedAt <= snapshot.observedAt { continue }
                snapshots[snapshot.threadID, default: [:]][snapshot.counterKey] = snapshot
            }
        }

        var copies: [String: String] = [:]
        for (child, chain) in ancestors {
            try Task.checkCancellation()
            guard let childSnapshots = snapshots[child] else { continue }
            for snapshot in childSnapshots.values {
                // Prefer the oldest ancestor, so a chain of copies never deletes its survivor.
                for ancestor in chain.reversed() {
                    guard let original = snapshots[ancestor.id]?[snapshot.counterKey],
                          original.observedAt <= ancestor.cutoff,
                          snapshot.turnID == nil || original.turnID == nil || snapshot.turnID == original.turnID
                    else { continue }
                    copies[snapshot.fingerprint] = original.fingerprint
                    break
                }
            }
        }
        return copies
    }

    /// Discover both ends of a fork before committing its first batch.
    /// Files outside the lineage remain queryable throughout a long import.
    mutating func filesNeedingReconciliation(
        in files: [RolloutFile], checkpoints: [String: FileCheckpoint]
    ) throws -> Set<String> {
        var unreadable = Set<String>()
        let headers = try readHeaders(in: files) { unreadable.insert($0) }
        // An unreadable previously imported file can hide a parent edge.
        if unreadable.contains(where: { checkpoints[$0]?.counters != nil }) {
            return Set(files.map(\.fileID))
        }
        var related = Set<String>()
        for header in headers.values {
            if let parent = header.forkedFromID {
                related.insert(parent)
                related.insert(header.id)
            }
        }
        let candidates = headerCache.compactMap { id, entry -> String? in
            guard let header = entry.header, related.contains(header.id) else { return nil }
            return id
        }
        return unreadable.union(candidates)
    }

    private mutating func readHeaders(
        in files: [RolloutFile], onReadFailure: (String) -> Void
    ) throws -> [String: Header] {
        try Task.checkCancellation()
        let fileIDs = Set(files.map(\.fileID))
        headerCache = headerCache.filter { fileIDs.contains($0.key) }
        snapshotCache = snapshotCache.filter { fileIDs.contains($0.key) }
        var headers: [String: Header] = [:]
        for file in files {
            try Task.checkCancellation()
            if headerCache[file.fileID]?.file != file {
                headerCache[file.fileID] = nil
                do {
                    headerCache[file.fileID] = (file, try readHeader(file.url))
                } catch is CancellationError {
                    throw CancellationError()
                } catch is DecodingError {
                    // Older files may start without a session envelope. The
                    // importer owns format diagnostics for the first record.
                    continue
                } catch {
                    onReadFailure(file.fileID)
                    continue
                }
            }
            if let header = headerCache[file.fileID]?.header {
                headers[header.id] = header
            }
        }
        return headers
    }

    private func readHeader(_ url: URL) throws -> Header? {
        let stream = try RolloutByteStream(url: url)
        var data = Data()
        // Metadata is the first line. Never read an unbounded body to find it.
        while data.count < 2 * 1_024 * 1_024 {
            guard let chunk = try stream.read(upToCount: 4 * 1_024), !chunk.isEmpty else { return nil }
            if let newline = chunk.firstIndex(of: 0x0A) {
                data.append(contentsOf: chunk[..<newline])
                let envelope = try JSONDecoder().decode(HeaderEnvelope.self, from: data)
                guard envelope.type == "session_meta" else { return nil }
                let payload = envelope.payload
                let timestamp = envelope.timestamp ?? payload.timestamp
                let date = timestamp.flatMap { timestampParser.date(from: $0, allowWholeSeconds: true) }
                return Header(id: payload.id, forkedFromID: payload.forkedFromID,
                              createdAt: date.map { Int64(($0.timeIntervalSince1970 * 1_000).rounded()) })
            }
            data.append(chunk)
        }
        return nil
    }

    private func readSnapshots(_ file: RolloutFile) throws -> [Snapshot] {
        var threadID: String?
        var turnID: String?
        var previous: TokenCounters?
        var segment: Int64 = 0
        var result: [Snapshot] = []
        var encounteredMalformedLine = false
        let snapshotEnd = RolloutByteStream.isCompressed(file.url) ? nil : file.fileSize
        _ = try IncrementalJSONLReader().scan(file: file.url, fromOffset: 0, throughOffset: snapshotEnd) { line in
            guard !encounteredMalformedLine else { return }
            // Match the usage importer's boundary: activity payloads are neither
            // needed nor decoded for this reconciliation.
            // Stop at the same malformed line as the main importer.
            let event: CodexDecodedEvent?
            do { event = try decoder.decodeForStatistics(line: line.data) } catch {
                encounteredMalformedLine = true
                return
            }
            switch event {
            case .session(let metadata):
                if threadID != metadata.threadID {
                    previous = nil
                    segment = 0
                    turnID = nil
                }
                threadID = metadata.threadID
            case .turn(let turn):
                // Only historical turn_context identifies the copied usage turn.
                // Forks can rewrite task_started/task_complete IDs independently.
                turnID = turn.turnID
            case .token(let token):
                guard let threadID, let counters = token.counters else { return }
                let baseline = previous ?? TokenCounters(input: 0, cachedInput: 0, output: 0, reasoning: 0)
                if previous != nil, counters.input < baseline.input || counters.cachedInput < baseline.cachedInput
                    || counters.output < baseline.output || counters.reasoning < baseline.reasoning {
                    segment += 1
                }
                if UsageAccumulator.delta(previous: baseline, current: counters) != nil {
                    result.append(Snapshot(threadID: threadID, turnID: turnID,
                        observedAt: token.observedAtMilliseconds, segment: segment, counters: counters))
                }
                previous = counters
            default: break
            }
        }
        return result
    }

    private struct Snapshot {
        let threadID: String
        let turnID: String?
        let observedAt: Int64
        let segment: Int64
        let counters: TokenCounters

        var counterKey: String {
            "\(segment)|\(counters.input)|\(counters.cachedInput)|\(counters.output)|\(counters.reasoning)"
        }
        var fingerprint: String {
            UsageEventIdentity.fingerprint(threadID: threadID, segment: segment, counters: counters)
        }
    }

    private struct Header {
        let id: String
        let forkedFromID: String?
        let createdAt: Int64?
    }

    private struct HeaderEnvelope: Decodable {
        let type: String
        let timestamp: String?
        let payload: Payload

        struct Payload: Decodable {
            let id: String
            let timestamp: String?
            let forkedFromID: String?

            enum CodingKeys: String, CodingKey {
                case id, timestamp
                case forkedFromID = "forked_from_id"
            }
        }
    }
}

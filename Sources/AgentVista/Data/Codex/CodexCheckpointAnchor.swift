import CryptoKit
import Foundation

/// Keep just one statistical record per file. Prefer the last cumulative
/// snapshot, even if it is followed by lifecycle events or ignored records.
struct CodexCheckpointAnchor {
    private(set) var offset: Int64?
    private let previous: String?
    private var event: CodexDecodedEvent?
    private var end: Int64 = 0
    private var hasCounters: Bool

    init(_ checkpoint: FileCheckpoint?) {
        offset = checkpoint?.validationLineOffset
        previous = checkpoint?.validationFingerprint
        hasCounters = checkpoint?.counters != nil
    }

    mutating func observe(_ value: CodexDecodedEvent, start: Int64, end: Int64) {
        if case .token(let snapshot) = value, snapshot.counters != nil {
            hasCounters = true
        } else if hasCounters {
            return
        }
        event = value
        offset = start
        self.end = end
    }

    var fingerprint: String? {
        guard let event else { return previous }
        // Never digest raw JSON, paths or message content.
        let fields: [String]
        switch event {
        case .session(let session):
            fields = ["session", session.threadID, session.source.rawValue, session.formatVersion]
        case .turn(let turn):
            fields = ["turn", turn.turnID, turn.model]
        case .lifecycle(let value):
            fields = ["state", value.kind.rawValue, value.turnID ?? "", String(value.observedAtMilliseconds)]
        case .token(let value):
            var parts = ["token", String(value.observedAtMilliseconds), value.planRaw ?? ""]
            if let c = value.counters {
                parts += [String(c.input), String(c.cachedInput), String(c.output), String(c.reasoning)]
            }
            for quota in value.quotas {
                parts += [String(quota.windowMinutes), String(quota.usedPercent), String(quota.resetsAtSeconds ?? -1)]
            }
            fields = parts
        case .activity:
            return nil
        }
        let payload = ([String(end)] + fields).joined(separator: "|")
        return Data(SHA256.hash(data: Data(payload.utf8))).base64EncodedString()
    }
}

extension CodexRolloutImporter {
    func requiresReplay(_ file: RolloutFile, after checkpoint: FileCheckpoint) throws -> Bool {
        guard checkpoint.path == file.url.path,
              UInt64(bitPattern: checkpoint.deviceID) == file.deviceID,
              UInt64(bitPattern: checkpoint.inode) == file.inode else { return true }
        let modified = checkpoint.sourceModifiedAtMilliseconds ?? checkpoint.lastRecordAtMilliseconds
        if RolloutByteStream.isCompressed(file.url) {
            return checkpoint.fileSize != file.fileSize || modified != file.modificationTimeMilliseconds
        }
        guard checkpoint.committedOffset > 0 else { return false }
        if checkpoint.committedOffset > file.fileSize { return true }
        if checkpoint.fileSize == file.fileSize {
            return modified != file.modificationTimeMilliseconds
        }

        // Validate a single committed line on growth. Older checkpoints have
        // no anchor. Verify their last known counters once on first append.
        let offset = checkpoint.validationLineOffset ?? 0
        let anchored = checkpoint.validationLineOffset != nil && checkpoint.validationFingerprint != nil
        var observed = CodexCheckpointAnchor(nil)
        var counters: TokenCounterSnapshot?
        do {
            let position = try reader.scan(
                file: file.url, fromOffset: offset, maxBatchBytes: anchored ? 1 : nil,
                throughOffset: checkpoint.committedOffset
            ) { line in
                guard !anchored || observed.offset == nil,
                      let event = try decoder.decodeForStatistics(line: line.data) else { return }
                observed.observe(event, start: offset, end: line.endOffset)
                if case .token(let token) = event, token.counters != nil { counters = token }
            }
            if anchored {
                guard observed.fingerprint == checkpoint.validationFingerprint else { return true }
                if position.committedOffset == checkpoint.committedOffset { return false }
                // The token anchor can precede lifecycle records. The offset
                // used for resuming must still be a complete line boundary.
                let boundary = try reader.read(
                    file: file.url, fromOffset: checkpoint.committedOffset - 1,
                    throughOffset: checkpoint.committedOffset
                )
                return boundary.committedOffset != checkpoint.committedOffset
            }
            return position.committedOffset != checkpoint.committedOffset
                || counters?.counters != checkpoint.counters
                || counters?.observedAtMilliseconds != checkpoint.lastTokenAtMilliseconds
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return true
        }
    }
}

import Foundation
import Darwin
import CZstd

/// Shared streaming input. Offsets and caller limits always refer to decoded bytes.
/// Compressed sources are never expanded to disk and never need an external executable.
final class RolloutByteStream {
    private let handle: FileHandle
    private var decoder: OpaquePointer?
    private var input = Data()
    private var inputPosition = 0
    private var sourceEnded = false
    private var remainingHint = 1

    static func isCompressed(_ url: URL) -> Bool {
        url.lastPathComponent.hasSuffix(".jsonl.zst")
    }

    static func isRollout(_ url: URL) -> Bool {
        url.pathExtension == "jsonl" || isCompressed(url)
    }

    static func uncompressedURL(_ url: URL) -> URL {
        isCompressed(url) ? url.deletingPathExtension() : url
    }

    init(url: URL, zstd: Bool = false) throws {
        handle = try FileHandle(forReadingFrom: url)
        if zstd || Self.isCompressed(url) {
            guard let stream = ZSTD_createDStream() else {
                throw RolloutStreamError.decoderUnavailable
            }
            decoder = stream
            guard ZSTD_isError(ZSTD_initDStream(stream)) == 0,
                  ZSTD_isError(ZSTD_DCtx_setParameter(stream, ZSTD_d_windowLogMax, 27)) == 0 else {
                throw RolloutStreamError.invalidCompressedData
            }
        }
    }

    deinit {
        if let decoder { ZSTD_freeDStream(decoder) }
        try? handle.close()
    }

    /// Called once on a newly opened stream. A zstd offset is reached by decoding/discarding.
    func seek(to offset: Int64) throws -> Bool {
        if decoder == nil {
            guard try handle.seekToEnd() >= UInt64(offset) else { return false }
            try handle.seek(toOffset: UInt64(offset))
            return true
        }
        var remaining = offset
        while remaining > 0 {
            guard let chunk = try read(upToCount: Int(min(remaining, 64 * 1_024))) else { return false }
            remaining -= Int64(chunk.count)
        }
        return true
    }

    func read(upToCount count: Int) throws -> Data? {
        guard count > 0 else { throw IncrementalJSONLReaderError.invalidChunkSize(count) }
        try Task.checkCancellation()
        guard let decoder else { return try handle.read(upToCount: count) }
        var output = Data(count: count)
        while true {
            try Task.checkCancellation()
            if inputPosition == input.count, !sourceEnded {
                input = try handle.read(upToCount: 64 * 1_024) ?? Data()
                inputPosition = 0
                sourceEnded = input.isEmpty
            }
            if sourceEnded, remainingHint == 0 { return nil }
            var written = 0
            let previousPosition = inputPosition
            let hint = input.withUnsafeBytes { source in
                output.withUnsafeMutableBytes { destination in
                    var sourceBuffer = ZSTD_inBuffer(src: source.baseAddress, size: source.count, pos: inputPosition)
                    var destinationBuffer = ZSTD_outBuffer(dst: destination.baseAddress, size: destination.count, pos: 0)
                    let result = ZSTD_decompressStream(decoder, &destinationBuffer, &sourceBuffer)
                    inputPosition = sourceBuffer.pos
                    written = destinationBuffer.pos
                    return result
                }
            }
            guard ZSTD_isError(hint) == 0 else { throw RolloutStreamError.invalidCompressedData }
            remainingHint = hint
            if written > 0 {
                output.count = written
                return output
            }
            if sourceEnded {
                guard hint == 0 else { throw RolloutStreamError.incompleteCompressedData }
                return nil
            }
            guard inputPosition > previousPosition else { throw RolloutStreamError.invalidCompressedData }
        }
    }
}

enum RolloutStreamError: Error {
    case decoderUnavailable
    case invalidCompressedData
    case incompleteCompressedData
}

struct JSONLLine: Equatable, Sendable {
    let data: Data
    let endOffset: Int64
}

struct JSONLReadBatch: Equatable, Sendable {
    let lines: [JSONLLine]
    let committedOffset: Int64
    let wasTruncated: Bool
}

struct JSONLReadPosition: Equatable, Sendable {
    let committedOffset: Int64
    let wasTruncated: Bool
}

enum IncrementalJSONLReaderError: Error, Equatable {
    case invalidChunkSize(Int)
    case invalidOffset(Int64)
    case invalidFileSize
    case offsetOverflow
    case lineTooLong
}

struct IncrementalJSONLReader: Sendable {
    private let chunkSize: Int

    init(chunkSize: Int = 64 * 1_024) {
        self.chunkSize = chunkSize
    }

    func read(file url: URL, fromOffset requestedOffset: Int64,
              maxBatchBytes: Int? = nil, maxLineBytes: Int? = nil,
              throughOffset: Int64? = nil) throws -> JSONLReadBatch {
        var lines: [JSONLLine] = []
        let position = try scan(file: url, fromOffset: requestedOffset, maxBatchBytes: maxBatchBytes,
                                maxLineBytes: maxLineBytes, throughOffset: throughOffset) {
            lines.append($0)
        }
        return JSONLReadBatch(lines: lines, committedOffset: position.committedOffset,
                              wasTruncated: position.wasTruncated)
    }

    /// Delivers each complete line as it is read without retaining the entire batch.
    func scan(file url: URL, fromOffset requestedOffset: Int64,
              maxBatchBytes: Int? = nil, maxLineBytes: Int? = nil,
              throughOffset: Int64? = nil, zstd: Bool = false, onLine: (JSONLLine) throws -> Void) throws -> JSONLReadPosition {
        guard chunkSize > 0 else {
            throw IncrementalJSONLReaderError.invalidChunkSize(chunkSize)
        }
        guard requestedOffset >= 0 else {
            throw IncrementalJSONLReaderError.invalidOffset(requestedOffset)
        }
        if let throughOffset, throughOffset < 0 {
            throw IncrementalJSONLReaderError.invalidOffset(throughOffset)
        }
        if let throughOffset, requestedOffset > throughOffset {
            return JSONLReadPosition(committedOffset: 0, wasTruncated: true)
        }
        guard maxBatchBytes.map({ $0 > 0 }) ?? true, maxLineBytes.map({ $0 > 0 }) ?? true else {
            throw IncrementalJSONLReaderError.invalidChunkSize(0)
        }

        let stream = try RolloutByteStream(url: url, zstd: zstd)
        guard try stream.seek(to: requestedOffset) else {
            return JSONLReadPosition(committedOffset: 0, wasTruncated: true)
        }

        var pending = Data()
        var absoluteChunkStart = requestedOffset
        var committedOffset = requestedOffset

        while true {
            let count = throughOffset.map { min(Int64(chunkSize), $0 - absoluteChunkStart) }
                ?? Int64(chunkSize)
            guard count > 0, let chunk = try stream.read(upToCount: Int(count)), !chunk.isEmpty else { break }
            try chunk.withUnsafeBytes { bytes in
                guard let base = bytes.baseAddress else { return }
                let byteBase = base.assumingMemoryBound(to: UInt8.self)
                var segmentStart = 0
                // Darwin's vectorized byte search avoids visiting every byte in Swift.
                while segmentStart < bytes.count,
                      let newline = memchr(base.advanced(by: segmentStart), 0x0A, bytes.count - segmentStart) {
                    let index = base.distance(to: UnsafeRawPointer(newline))
                    pending.append(byteBase.advanced(by: segmentStart), count: index - segmentStart)
                    if let maxLineBytes, pending.count > maxLineBytes {
                        throw IncrementalJSONLReaderError.lineTooLong
                    }
                    let (endOffset, overflow) = absoluteChunkStart.addingReportingOverflow(Int64(index + 1))
                    guard !overflow else { throw IncrementalJSONLReaderError.offsetOverflow }

                    try onLine(JSONLLine(data: pending, endOffset: endOffset))
                    committedOffset = endOffset
                    pending.removeAll(keepingCapacity: true)
                    segmentStart = index + 1
                }
                pending.append(byteBase.advanced(by: segmentStart), count: bytes.count - segmentStart)
            }
            if let maxLineBytes, pending.count > maxLineBytes { throw IncrementalJSONLReaderError.lineTooLong }
            let (nextChunkStart, overflow) = absoluteChunkStart.addingReportingOverflow(Int64(chunk.count))
            guard !overflow else { throw IncrementalJSONLReaderError.offsetOverflow }
            absoluteChunkStart = nextChunkStart
            if let maxBatchBytes, absoluteChunkStart - requestedOffset >= Int64(maxBatchBytes),
               committedOffset > requestedOffset { break }
        }

        return JSONLReadPosition(committedOffset: committedOffset, wasTruncated: false)
    }
}

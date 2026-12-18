// CodaChain port for Cyanic — adapted from Coda 0.1.7 (commit 1e8deb6).
// Source: Sources/Coda/Core/Player/StreamingAudioCacheFile.swift
// Port notes: top-level types renamed with the CodaChain prefix so the new
// chain coexists with Cyanic's existing player until integration removes it.
// Original attribution below is preserved verbatim.
//
import Foundation

/// Receives only bytes already fetched for playback. Disk work stays off both
/// the decoder and the audio render thread. Offsets refer to the original file,
/// including the MP4 atoms before the streaming parser rearranges them.
final class CodaChainStreamingAudioCacheFile: @unchecked Sendable {
    struct Completed: Sendable {
        let byteCount: Int64
        let contentType: String?
    }

    private let queue = DispatchQueue(label: "coda.streaming-cache.write", qos: .utility)
    private let handle: FileHandle
    private let maximumBytes: Int64
    private let completion: @Sendable (Result<Completed, Error>) -> Void
    private var ranges = CodaChainByteRangePlanner()
    private var totalLength: Int64?
    private var validator: String?
    private var contentType: String?
    private var finished = false
    /// Write coalescing (heat fix H28): contiguous
    /// chunks accumulate here and land in one
    /// seek+write per 256 KB instead of one syscall
    /// pair per HTTP chunk. Range recording happens
    /// on receipt (the planner is a union, so early
    /// recording is exact); the bytes flush before
    /// the completion check can succeed.
    private static let coalesceBytes = 256 * 1024
    private var pendingOffset: Int64 = 0
    private var pendingData = Data()

    init(fileURL: URL, maximumBytes: Int64,
         completion: @escaping @Sendable (Result<Completed, Error>) -> Void) throws {
        handle = try FileHandle(forUpdating: fileURL)
        self.maximumBytes = maximumBytes
        self.completion = completion
    }

    func receive(_ chunk: CodaChainHTTPAudioDataChunk) {
        queue.async { self.write(chunk) }
    }

    func cancel() {
        queue.async { self.finish(.failure(CancellationError())) }
    }

    private func write(_ chunk: CodaChainHTTPAudioDataChunk) {
        guard !finished else { return }
        guard chunk.totalLength > 0, chunk.totalLength <= maximumBytes,
              chunk.offset >= 0, chunk.offset <= chunk.totalLength,
              !chunk.data.isEmpty, Int64(chunk.data.count) <= chunk.totalLength - chunk.offset,
              chunk.contentType?.hasPrefix("text/") != true,
              chunk.contentType != "application/json" else {
            finish(.failure(URLError(.cannotDecodeContentData)))
            return
        }
        if let totalLength {
            guard totalLength == chunk.totalLength, validator == chunk.validator else {
                finish(.failure(URLError(.resourceUnavailable)))
                return
            }
        } else {
            totalLength = chunk.totalLength
            validator = chunk.validator
            contentType = chunk.contentType
        }
        do {
            // A non-contiguous chunk (range jump or
            // retransmit overlap) flushes the pending
            // run first so writes stay in offset order.
            if !pendingData.isEmpty,
               chunk.offset != pendingOffset + Int64(pendingData.count) {
                try flushPending()
            }
            if pendingData.isEmpty {
                pendingOffset = chunk.offset
            }
            pendingData.append(chunk.data)
            ranges.recordCached(chunk.offset..<(chunk.offset + Int64(chunk.data.count)))
            if pendingData.count >= Self.coalesceBytes {
                try flushPending()
            }
            if ranges.isComplete(contentLength: chunk.totalLength) {
                try flushPending()
                try handle.synchronize()
                finish(.success(Completed(byteCount: chunk.totalLength, contentType: contentType)))
            }
        } catch {
            finish(.failure(error))
        }
    }

    private func flushPending() throws {
        guard !pendingData.isEmpty else { return }
        try handle.seek(toOffset: UInt64(pendingOffset))
        try handle.write(contentsOf: pendingData)
        pendingData.removeAll(keepingCapacity: true)
    }

    private func finish(_ result: Result<Completed, Error>) {
        guard !finished else { return }
        finished = true
        try? handle.close()
        completion(result)
    }
}

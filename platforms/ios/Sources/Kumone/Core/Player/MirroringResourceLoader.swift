import AVFoundation
import Foundation
import UniformTypeIdentifiers

/// Byte-mirror resource loader (Coda borrow #8).
///
/// AVPlayer requests for a remote track are served through this
/// loader instead of straight from the network: every byte the
/// player pulls is written into a mirror file at its file
/// offset, and ranges already mirrored are served from disk.
/// When coverage reaches the full content length the mirror is
/// a complete copy of the stream, and `onComplete` hands it to
/// the music cache for the usual validation and registration —
/// the track is cached with no second download. If playback
/// ends before coverage completes, the caller abandons the
/// mirror and the cache falls back to its background download.
///
/// All state is confined to one serial queue: the resource
/// loader delegate queue and the URLSession delegate queue
/// share it, so request bookkeeping needs no locks.
final class MirroringResourceLoader: NSObject, AVAssetResourceLoaderDelegate,
    URLSessionDataDelegate, @unchecked Sendable {

    static let scheme = "cyanic-mirror"

    /// The asset URL AVPlayer sees: the original URL with its
    /// scheme swapped so the resource loader intercepts it.
    static func mirroredURL(for url: URL) -> URL? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        components.scheme = scheme
        return components.url
    }

    private let originalURL: URL
    private let mirrorFileURL: URL
    private let onComplete: @Sendable (Int, String?) -> Void

    private let queue = DispatchQueue(label: "cyanic.mirror.loader")
    private var session: URLSession!
    private var fileHandle: FileHandle?

    // Queue-confined state.
    private var contentLength: Int64?
    private var contentType: String?
    private var byteRangeSupported = false
    private var lastStatusCode = 0
    private var lastMimeType: String?
    private var coverage: [Range<Int64>] = []
    private var completionFired = false
    private var invalidated = false
    /// Mirror writes failed (disk full / IO error): bytes
    /// pass straight through to the player and coverage
    /// freezes, so playback never starves on a cache-write
    /// problem (review P1-1). The cache falls back to its
    /// background download on abandon.
    private var mirrorBroken = false
    private var states: [ObjectIdentifier: RequestState] = [:]
    private var taskStates: [Int: RequestState] = [:]

    private final class RequestState {
        let loadingRequest: AVAssetResourceLoadingRequest
        var task: URLSessionDataTask?
        /// Next byte still to deliver to the data request.
        var nextOffset: Int64
        /// Exclusive end of the data request (Int64.max when
        /// the player wants everything to end of resource).
        var endOffset: Int64
        /// Next byte the current task will deliver.
        var streamOffset: Int64 = 0
        var retries = 0
        var finished = false
        var isProbe = false
        /// Bytes this task delivered; progress resets the
        /// retry budget so long streams with several short
        /// tasks never exhaust it (review P1-2).
        var taskBytesReceived: Int64 = 0

        init(loadingRequest: AVAssetResourceLoadingRequest) {
            self.loadingRequest = loadingRequest
            if let dataRequest = loadingRequest.dataRequest {
                nextOffset = dataRequest.requestedOffset
                endOffset = dataRequest.requestsAllDataToEndOfResource
                    ? Int64.max
                    : dataRequest.requestedOffset + Int64(dataRequest.requestedLength)
            } else {
                nextOffset = 0
                endOffset = 0
            }
        }
    }

    init(originalURL: URL, mirrorFileURL: URL,
         onComplete: @escaping @Sendable (Int, String?) -> Void) {
        self.originalURL = originalURL
        self.mirrorFileURL = mirrorFileURL
        self.onComplete = onComplete
        super.init()
        let operationQueue = OperationQueue()
        operationQueue.maxConcurrentOperationCount = 1
        operationQueue.underlyingQueue = queue
        let configuration = URLSessionConfiguration.default
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: configuration, delegate: self,
                             delegateQueue: operationQueue)
        FileManager.default.createFile(atPath: mirrorFileURL.path, contents: nil)
        fileHandle = try? FileHandle(forUpdating: mirrorFileURL)
    }

    /// Attaches this loader to an asset built from
    /// `mirroredURL(for:)`. The caller retains the loader for
    /// the asset's lifetime (the delegate is not retained).
    func attach(to asset: AVURLAsset) {
        asset.resourceLoader.setDelegate(self, queue: queue)
    }

    deinit {
        session.invalidateAndCancel()
    }

    /// Stops all transfers. In-flight loading requests are
    /// left for AVPlayer to cancel; mirror completion already
    /// fired (if any) stands.
    func invalidate() {
        queue.async { [weak self] in
            guard let self, !invalidated else { return }
            invalidated = true
            for state in states.values {
                state.task?.cancel()
            }
            states.removeAll()
            taskStates.removeAll()
            session.invalidateAndCancel()
            try? fileHandle?.close()
            fileHandle = nil
        }
    }

    // MARK: - AVAssetResourceLoaderDelegate

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        guard !invalidated else { return false }
        let state = RequestState(loadingRequest: loadingRequest)
        states[ObjectIdentifier(loadingRequest)] = state
        if loadingRequest.contentInformationRequest != nil, contentLength == nil {
            // Metadata first: a one-byte probe learns the
            // content length, type, and range support.
            state.isProbe = true
            startTask(for: state, rangeStart: 0, rangeEnd: 1)
        } else {
            fillContentInformation(for: state)
            serveOrFetch(state)
        }
        return true
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        didCancel loadingRequest: AVAssetResourceLoadingRequest
    ) {
        guard let state = states.removeValue(forKey: ObjectIdentifier(loadingRequest)) else {
            return
        }
        state.finished = true
        state.task?.cancel()
        if let task = state.task {
            taskStates[task.taskIdentifier] = nil
        }
    }

    // MARK: - Serving

    private func fillContentInformation(for state: RequestState) {
        guard let info = state.loadingRequest.contentInformationRequest else { return }
        if let contentLength {
            info.contentLength = contentLength
        }
        // Generic MIME (application/octet-stream is common
        // from LX sources) maps to public.data, which
        // AVPlayer cannot use to recognize the track. Fall
        // back to the URL extension, else leave unset so
        // AVPlayer sniffs the stream (review P1-4).
        let mimeType = contentType.flatMap { UTType(mimeType: $0) }
        if let mimeType, mimeType.conforms(to: .audiovisualContent) {
            info.contentType = mimeType.identifier
        } else if let byExtension = UTType(filenameExtension: originalURL.pathExtension),
                  byExtension.conforms(to: .audiovisualContent) {
            info.contentType = byExtension.identifier
        }
        info.isByteRangeAccessSupported = byteRangeSupported
    }

    /// Delivers mirrored bytes the request still needs; starts
    /// a range task for the first gap.
    private func serveOrFetch(_ state: RequestState) {
        guard !state.finished, state.loadingRequest.dataRequest != nil else {
            if !state.finished {
                state.finished = true
                states[ObjectIdentifier(state.loadingRequest)] = nil
                state.loadingRequest.finishLoading()
            }
            return
        }
        deliverMirroredBytes(state)
        if state.finished { return }
        if isSatisfied(state) {
            finish(state)
            return
        }
        startTask(for: state, rangeStart: state.nextOffset, rangeEnd: state.endOffset)
    }

    private func isSatisfied(_ state: RequestState) -> Bool {
        if state.nextOffset >= state.endOffset { return true }
        if let contentLength, state.nextOffset >= contentLength { return true }
        return false
    }

    private func deliverMirroredBytes(_ state: RequestState) {
        guard let dataRequest = state.loadingRequest.dataRequest,
              let fileHandle else { return }
        while state.nextOffset < state.endOffset {
            guard let contiguous = contiguousCoverage(from: state.nextOffset),
                  contiguous.upperBound > state.nextOffset else { break }
            let chunkEnd = min(contiguous.upperBound, state.endOffset,
                               state.nextOffset + 256 * 1024)
            let length = Int(chunkEnd - state.nextOffset)
            guard length > 0 else { break }
            do {
                try fileHandle.seek(toOffset: UInt64(state.nextOffset))
                guard let data = try fileHandle.read(upToCount: length),
                      !data.isEmpty else { break }
                dataRequest.respond(with: data)
                state.nextOffset += Int64(data.count)
                if data.count < length { break }
            } catch {
                break
            }
        }
    }

    private func finish(_ state: RequestState) {
        guard !state.finished else { return }
        state.finished = true
        state.task?.cancel()
        if let task = state.task {
            taskStates[task.taskIdentifier] = nil
        }
        states[ObjectIdentifier(state.loadingRequest)] = nil
        state.loadingRequest.finishLoading()
    }

    private func fail(_ state: RequestState, error: Error) {
        guard !state.finished else { return }
        state.finished = true
        if let task = state.task {
            taskStates[task.taskIdentifier] = nil
        }
        states[ObjectIdentifier(state.loadingRequest)] = nil
        state.loadingRequest.finishLoading(with: error)
    }

    // MARK: - Transfers

    private func startTask(for state: RequestState, rangeStart: Int64, rangeEnd: Int64) {
        var request = URLRequest(url: originalURL)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if rangeEnd == Int64.max {
            request.setValue("bytes=\(rangeStart)-", forHTTPHeaderField: "Range")
        } else if rangeEnd > rangeStart {
            request.setValue("bytes=\(rangeStart)-\(rangeEnd - 1)", forHTTPHeaderField: "Range")
        }
        state.streamOffset = rangeStart
        state.taskBytesReceived = 0
        let task = session.dataTask(with: request)
        state.task = task
        taskStates[task.taskIdentifier] = state
        task.resume()
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let state = taskStates[dataTask.taskIdentifier], !state.finished else {
            completionHandler(.cancel)
            return
        }
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            fail(state, error: URLError(.badServerResponse))
            return
        }
        lastStatusCode = http.statusCode
        if let mimeType = http.mimeType {
            lastMimeType = mimeType
        }
        if http.statusCode == 416 {
            // Range beyond end of file: learn the total from
            // "bytes */total" when present and report EOF
            // instead of failing playback.
            if let range = http.value(forHTTPHeaderField: "Content-Range"),
               let totalText = range.split(separator: "/").last,
               let total = Int64(totalText) {
                contentLength = total
            }
            completionHandler(.cancel)
            if let contentLength, state.nextOffset >= contentLength {
                finish(state)
                checkCompletion()
            } else {
                fail(state, error: URLError(.badServerResponse))
            }
            return
        }
        if http.statusCode >= 400 {
            completionHandler(.cancel)
            fail(state, error: URLError(.badServerResponse))
            return
        }
        if http.statusCode == 206 {
            byteRangeSupported = true
            if let range = http.value(forHTTPHeaderField: "Content-Range"),
               let parsed = Self.parseContentRange(range) {
                state.streamOffset = parsed.start
                if let total = parsed.total {
                    contentLength = total
                }
            }
        } else {
            // Range ignored: the body starts at byte zero.
            state.streamOffset = 0
            if http.expectedContentLength > 0 {
                contentLength = http.expectedContentLength
            }
        }
        if contentType == nil {
            contentType = http.mimeType
        }
        fillContentInformation(for: state)
        if state.isProbe, state.loadingRequest.dataRequest == nil {
            // Metadata-only request: the headers answered
            // it; do not download the body for nothing.
            completionHandler(.cancel)
            finish(state)
            return
        }
        if state.isProbe, http.statusCode == 200 {
            // Range ignored: this probe task is now the
            // full-body stream. Deliver as bytes land
            // instead of holding first audio until the
            // whole file arrives (review P1-3).
            state.isProbe = false
        }
        completionHandler(.allow)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive data: Data
    ) {
        guard let state = taskStates[dataTask.taskIdentifier], !state.finished else { return }
        let start = state.streamOffset
        state.streamOffset += Int64(data.count)
        state.taskBytesReceived += Int64(data.count)
        if !mirrorBroken {
            if let fileHandle {
                do {
                    try fileHandle.seek(toOffset: UInt64(start))
                    try fileHandle.write(contentsOf: data)
                    addCoverage(start..<(start + Int64(data.count)))
                } catch {
                    mirrorBroken = true
                }
            } else {
                mirrorBroken = true
            }
        }
        if mirrorBroken {
            deliverPassthrough(state, data: data, dataStart: start)
        } else if !state.isProbe {
            deliverMirroredBytes(state)
            if isSatisfied(state) {
                finish(state)
            }
        }
        checkCompletion()
    }

    /// Mirror-broken delivery: hand the player the slice of
    /// this chunk overlapping its request, straight from
    /// the network buffer (review P1-1).
    private func deliverPassthrough(_ state: RequestState, data: Data, dataStart: Int64) {
        guard let dataRequest = state.loadingRequest.dataRequest else { return }
        let dataEnd = dataStart + Int64(data.count)
        let overlapStart = max(dataStart, state.nextOffset)
        let overlapEnd = min(dataEnd, state.endOffset)
        if overlapEnd > overlapStart {
            let slice = data.subdata(in: Int(overlapStart - dataStart)..<Int(overlapEnd - dataStart))
            dataRequest.respond(with: slice)
            state.nextOffset = overlapEnd
        }
        if isSatisfied(state) {
            finish(state)
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        guard let state = taskStates.removeValue(forKey: task.taskIdentifier),
              !state.finished else { return }
        state.task = nil
        if let error {
            let urlError = error as? URLError
            if urlError?.code == .cancelled { return }
            if state.taskBytesReceived > 0 {
                state.retries = 0
            }
            if state.retries < 2, !invalidated {
                state.retries += 1
                if state.isProbe {
                    startTask(for: state, rangeStart: 0, rangeEnd: 1)
                } else {
                    startTask(for: state, rangeStart: state.nextOffset, rangeEnd: state.endOffset)
                }
                return
            }
            fail(state, error: error)
            return
        }
        if state.isProbe {
            state.isProbe = false
            serveOrFetch(state)
            return
        }
        deliverMirroredBytes(state)
        if isSatisfied(state) {
            finish(state)
            checkCompletion()
            return
        }
        // The task ended short of the request. Progress
        // resets the retry budget (servers that cap each
        // range response stay resumable); with bytes still
        // missing and no budget left, fail so playback
        // recovery re-resolves instead of treating a
        // truncated stream as EOF (review P1-2).
        if state.taskBytesReceived > 0 {
            state.retries = 0
        }
        if let contentLength, state.nextOffset < contentLength, !invalidated {
            if state.retries < 3 {
                state.retries += 1
                startTask(for: state, rangeStart: state.nextOffset, rangeEnd: state.endOffset)
            } else {
                fail(state, error: URLError(.networkConnectionLost))
            }
        } else {
            if contentLength == nil {
                contentLength = state.streamOffset
            }
            finish(state)
            checkCompletion()
        }
    }

    // MARK: - Coverage

    private func addCoverage(_ range: Range<Int64>) {
        guard !range.isEmpty else { return }
        coverage.append(range)
        coverage.sort { $0.lowerBound < $1.lowerBound }
        var merged: [Range<Int64>] = []
        for item in coverage {
            if let last = merged.last, item.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, item.upperBound)
            } else {
                merged.append(item)
            }
        }
        coverage = merged
    }

    private func contiguousCoverage(from offset: Int64) -> Range<Int64>? {
        coverage.first { $0.lowerBound <= offset && offset < $0.upperBound }
    }

    private func checkCompletion() {
        guard !completionFired, let contentLength, contentLength > 0,
              let first = coverage.first,
              first.lowerBound == 0, first.upperBound >= contentLength else { return }
        completionFired = true
        try? fileHandle?.synchronize()
        onComplete(lastStatusCode == 0 ? 200 : lastStatusCode, lastMimeType)
    }

    private static func parseContentRange(
        _ value: String
    ) -> (start: Int64, total: Int64?)? {
        // "bytes 0-1023/4096" or "bytes 0-1023/*"
        let parts = value.split(separator: " ").last?
            .split(separator: "/") ?? []
        guard parts.count == 2,
              let startText = parts[0].split(separator: "-").first,
              let start = Int64(startText) else { return nil }
        let total = Int64(parts[1])
        return (start, total)
    }
}

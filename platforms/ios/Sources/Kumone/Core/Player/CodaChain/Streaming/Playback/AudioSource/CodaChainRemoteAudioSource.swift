// CodaChain port for Cyanic — adapted from Coda 0.1.7 (commit 1e8deb6).
// Source: Sources/Coda/Core/Player/Streaming/Playback/Audio Source/RemoteAudioSource.swift
// Port notes: top-level types renamed with the CodaChain prefix so the new
// chain coexists with Cyanic's existing player until integration removes it.
// Original attribution below is preserved verbatim.
//
//
//  Created by Dimitrios Chatzieleftheriou on 27/05/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//

import AudioToolbox
import AVFoundation
import Foundation
import Network

class CodaChainRemoteAudioSource: CodaChainAudioStreamSource {
    public weak var delegate: CodaChainAudioStreamSourceDelegate?

    public var position: Int {
        return seekOffset + relativePosition
    }

    public var length: Int {
        guard let parsedHeader = parsedHeaderOutput else { return 0 }
        if let audioSize = decryptedAudioSize.value, parsedHeader.fileLength > 0 {
            return min(parsedHeader.fileLength, audioSize)
        }
        return parsedHeader.fileLength
    }

    private let url: URL
    /// fix227 item 2: the URL requests actually use.
    /// Starts as `NeteaseCDNHost.preferred(for: url)`
    /// and switches to the twin host when a request
    /// fails before any response. Only NetEase
    /// `mN`/`mNc` CDN URLs ever change — the
    /// signature lives in the path, not the host, so
    /// the twin serves the same signed file. Plugin
    /// and LX stream URLs pass through this layer
    /// unchanged except for that host swap; the
    /// stored resolved URL is never rewritten.
    private var activeURL: URL
    /// Whether the current request has seen a
    /// response; CDN failover only applies to
    /// failures before one (after a response, a
    /// timeout is the network, not the host).
    private var hasReceivedResponse = false
    // Cyanic port: Coda's inline QMC/Qishui decryption is replaced by
    // the CodaChainDecryptorProviding injection point (see
    // CodaChainStreamDecryptor.swift). `decryptor` is set either at
    // init (synchronous resolution) or before the first byte
    // (asynchronous resolution, Coda's Qishui path).
    private var decryptor: (any CodaChainStreamDecrypting)?
    /// Exact audio byte count before a trailing metadata block
    /// (Coda's QMC QTag/embedded-key tail), when the decryptor's
    /// tail probe found one.
    private let decryptedAudioSize = CodaChainAtomic<Int?>(nil)
    private let tailProbed = CodaChainAtomic(false)
    /// The original URL while an asynchronous decryptor resolution
    /// is still owed; nil once resolved or when none is needed.
    private var pendingDecryptorURL: URL?
    private let decryptorProvider: (any CodaChainDecryptorProviding)?
    /// Parser hint carried by a resolution before its decryptor
    /// exists (Coda's Qishui M4A hint).
    private var resolutionFileHint: AudioFileTypeID = 0
    /// Plain bytes fetched during resolution, played before the
    /// stream continues (Coda's Qishui initial data).
    private var decryptorInitialData: Data?
    private let httpMethod: String?
    private let httpBody: Data?
    private let networkingClient: CodaChainNetworkingClient
    private var streamRequest: CodaChainNetworkDataStream?
    /// Advanced by every `close()` (and so every seek). A request keeps the
    /// value it was opened under; its events and the bytes it already queued
    /// are dropped once it no longer matches. Cancelling a request does not
    /// stop a chunk the network queue already picked up, and that chunk, fed
    /// to the parser right after a seek, is decoded as if it came from the
    /// new offset: the audio no longer matches the time the player reports.
    private let requestGeneration = CodaChainAtomic(0)

    private var additionalRequestHeaders: [String: String]

    private var parsedHeaderOutput: CodaChainHTTPHeaderParserOutput?
    private var relativePosition: Int
    private var seekOffset: Int
    private var supportsSeek: Bool

    var metadataStreamProcessor: CodaChainMetadataStreamSource

    private var shouldTryParsingIcycastHeaders: Bool = false
    private let icycastHeadersProcessor: CodaChainIcycastHeadersProcessor

    public var audioFileHint: AudioFileTypeID {
        if let decryptor { return decryptor.fileHint }
        if pendingDecryptorURL != nil { return resolutionFileHint }
        guard let output = parsedHeaderOutput, output.typeId != 0 else {
            return codaChainAudioFileType(fileExtension: url.pathExtension)
        }
        return output.typeId
    }

    private let mp4Restructure: CodaChainRemoteMp4Restructure

    public let underlyingQueue: DispatchQueue
    let streamOperationQueue: OperationQueue
    let netStatusService: CodaChainNetStatusProvider
    var waitingForNetwork = false
    let retrierTimeout: CodaChainRetrier
    /// Failures since the last audio byte. An address that never answers, or
    /// keeps dropping, must end in an error: the player only moves on to
    /// another source once it hears one.
    private var consecutiveFailures = 0
    private static let maximumFailures = 4
    /// Before any audio arrived there is nothing to keep playing while waiting.
    private static let maximumOpeningFailures = 2
    private static let openingTimeout: TimeInterval = 12

    init(networking: CodaChainNetworkingClient,
         metadataStreamSource: CodaChainMetadataStreamSource,
         icycastHeadersProcessor: CodaChainIcycastHeadersProcessor,
         netStatusProvider: CodaChainNetStatusProvider,
         retrier: CodaChainRetrier,
         url: URL,
         httpMethod: String?,
         httpBody: Data?,
         underlyingQueue: DispatchQueue,
         httpHeaders: [String: String],
         decryptorProvider: (any CodaChainDecryptorProviding)? = nil,
         userAgent: String = CodaChainEngineSettings.default.userAgent)
    {
        networkingClient = networking
        metadataStreamProcessor = metadataStreamSource
        self.decryptorProvider = decryptorProvider
        if let resolution = decryptorProvider?.synchronousResolution(for: url) {
            decryptor = resolution.decryptor
            decryptorInitialData = resolution.initialData
            resolutionFileHint = resolution.fileHint
            pendingDecryptorURL = nil
            self.url = resolution.cleanURL
            var mergedHeaders = resolution.headers
            if mergedHeaders["User-Agent"] == nil { mergedHeaders["User-Agent"] = userAgent }
            for (k, v) in httpHeaders { mergedHeaders[k] = v }
            additionalRequestHeaders = mergedHeaders
        } else if decryptorProvider?.requiresAsyncResolution(for: url) == true {
            decryptor = nil
            decryptorInitialData = nil
            pendingDecryptorURL = url
            self.url = url
            var mergedHeaders: [String: String] = ["User-Agent": userAgent]
            for (k, v) in httpHeaders { mergedHeaders[k] = v }
            additionalRequestHeaders = mergedHeaders
        } else {
            decryptor = nil
            decryptorInitialData = nil
            pendingDecryptorURL = nil
            self.url = url
            additionalRequestHeaders = httpHeaders
        }
        self.httpMethod = httpMethod
        self.httpBody = httpBody
        relativePosition = 0
        seekOffset = 0
        supportsSeek = false
        netStatusService = netStatusProvider
        self.icycastHeadersProcessor = icycastHeadersProcessor
        self.underlyingQueue = underlyingQueue
        streamOperationQueue = OperationQueue()
        streamOperationQueue.underlyingQueue = underlyingQueue
        streamOperationQueue.maxConcurrentOperationCount = 1
        streamOperationQueue.isSuspended = true
        streamOperationQueue.name = "remote.audio.source.data.stream.queue"
        retrierTimeout = retrier
        activeURL = NeteaseCDNHost.preferred(for: self.url)
        mp4Restructure = CodaChainRemoteMp4Restructure(url: activeURL, networking: networkingClient)
        startNetworkService()
    }
    
    convenience init(networking: CodaChainNetworkingClient,
                     url: URL,
                     httpMethod: String?,
                     httpBody: Data?,
                     underlyingQueue: DispatchQueue,
                     httpHeaders: [String: String],
                     decryptorProvider: (any CodaChainDecryptorProviding)? = nil,
                     userAgent: String = CodaChainEngineSettings.default.userAgent)
    {
        let metadataParser = CodaChainMetadataParser()
        let metadataProcessor = CodaChainMetadataStreamProcessor(parser: metadataParser.eraseToAnyParser())
        let netStatusProvider = CodaChainNetStatusService(network: NWPathMonitor())
        let icyheaderProcessor = CodaChainIcycastHeadersProcessor()
        let retrierTimeout = CodaChainRetrier(interval: .seconds(1), maxInterval: 5, underlyingQueue: nil)
        self.init(networking: networking,
                  metadataStreamSource: metadataProcessor,
                  icycastHeadersProcessor: icyheaderProcessor,
                  netStatusProvider: netStatusProvider,
                  retrier: retrierTimeout,
                  url: url,
                  httpMethod: httpMethod,
                  httpBody: httpBody,
                  underlyingQueue: underlyingQueue,
                  httpHeaders: httpHeaders,
                  decryptorProvider: decryptorProvider,
                  userAgent: userAgent)
    }

    convenience init(networking: CodaChainNetworkingClient,
                     url: URL,
                     underlyingQueue: DispatchQueue,
                     httpHeaders: [String: String],
                     decryptorProvider: (any CodaChainDecryptorProviding)? = nil,
                     userAgent: String = CodaChainEngineSettings.default.userAgent)
    {
        self.init(networking: networking,
                  url: url,
                  httpMethod: nil,
                  httpBody: nil,
                  underlyingQueue: underlyingQueue,
                  httpHeaders: httpHeaders,
                  decryptorProvider: decryptorProvider,
                  userAgent: userAgent)
    }

    convenience init(networking: CodaChainNetworkingClient,
                     url: URL,
                     underlyingQueue: DispatchQueue)
    {
        self.init(networking: networking,
                  url: url,
                  underlyingQueue: underlyingQueue,
                  httpHeaders: [:])
    }

    public func close() {
        requestGeneration.write { $0 &+= 1 }
        retrierTimeout.cancel()
        streamOperationQueue.isSuspended = false
        streamOperationQueue.cancelAllOperations()
        if let streamTask = streamRequest {
            streamTask.cancel()
            networkingClient.remove(task: streamTask)
        }
        streamRequest = nil
    }

    public func seek(at offset: Int) {
        close()

        relativePosition = 0
        seekOffset = offset

        if !supportsSeek, offset != relativePosition {
            return
        }

        mp4Restructure.clear()
        retrierTimeout.cancel()
        metadataStreamProcessor.reset()
        icycastHeadersProcessor.reset()
        shouldTryParsingIcycastHeaders = false

        performOpen(seek: offset)
    }

    public func suspend() {
        streamOperationQueue.isSuspended = true
    }

    public func resume() {
        streamOperationQueue.isSuspended = false
    }

    // MARK: Private

    private func startNetworkService() {
        netStatusService.start { [weak self] connection in
            guard let self = self else { return }
            guard connection.isConnected else { return }
            if self.waitingForNetwork {
                self.seek(at: self.supportsSeek ? self.position : 0)
                self.waitingForNetwork = false
            }
        }
    }

    private func isCurrent(_ generation: Int) -> Bool {
        generation == requestGeneration.value
    }

    private func performOpen(seek seekOffset: Int) {
        let generation = requestGeneration.value
        if seekOffset == 0 {
            if let pendingURL = pendingDecryptorURL, decryptor == nil {
                let queue = underlyingQueue
                let provider = decryptorProvider
                Task.detached(priority: .userInitiated) { [weak self] in
                    let resolution = await provider?.resolve(pendingURL)
                    queue.async { [weak self] in
                        guard let strongSelf = self, strongSelf.isCurrent(generation) else { return }
                        guard let resolution else {
                            strongSelf.delegate?.errorOccurred(
                                source: strongSelf,
                                error: CodaChainDecryptorError.unresolvedEncryptedStream)
                            return
                        }
                        strongSelf.decryptor = resolution.decryptor
                        strongSelf.decryptorInitialData = resolution.initialData
                        strongSelf.resolutionFileHint = resolution.fileHint
                        strongSelf.pendingDecryptorURL = nil
                        strongSelf.openFromStart(generation: generation)
                    }
                }
                return
            }
            openFromStart(generation: generation)
        } else {
            if mp4Restructure.dataOptimized {
                let adjustedOffset = mp4Restructure.seekAdjusted(offset: seekOffset)
                doPerfomOpen(seek: adjustedOffset, generation: generation)
            } else {
                doPerfomOpen(seek: seekOffset, generation: generation)
            }
        }
    }

    private func openFromStart(generation: Int) {
        initialRequest(generation: generation) { [weak self] in
            guard let self else { return }
            if self.decryptor != nil, self.decryptorInitialData != nil {
                if self.supportsSeek, let initial = self.decryptorInitialData, !initial.isEmpty {
                    let total = self.parsedHeaderOutput?.fileLength ?? 0
                    if total > 0, initial.count >= total {
                        let full = Data(initial.prefix(total))
                        self.addStreamOperation(generation: generation) {
                            let audioCount = self.processAudio(data: full)
                            self.relativePosition += audioCount
                        }
                        self.addCompletionOperation { [weak self] in
                            guard let self, self.isCurrent(generation) else { return }
                            self.delegate?.endOfFileOccurred(source: self)
                        }
                        self.streamOperationQueue.isSuspended = false
                    } else {
                        self.addStreamOperation(generation: generation) {
                            let audioCount = self.processAudio(data: initial)
                            self.relativePosition += audioCount
                        }
                        self.doPerfomOpen(seek: initial.count, generation: generation)
                    }
                } else {
                    self.doPerfomOpen(seek: 0, generation: generation)
                }
            } else if self.decryptor == nil, self.parsedHeaderOutput?.isMp4 == true {
                self.handleMp4Files(generation: generation)
            } else {
                self.doPerfomOpen(seek: 0, generation: generation)
            }
        }
    }

    private func doPerfomOpen(seek seekOffset: Int, generation: Int) {
        guard isCurrent(generation) else { return }
        hasReceivedResponse = false
        let urlRequest = buildUrlRequest(with: activeURL, seekIfNeeded: seekOffset)
        streamRequest = networkingClient.stream(request: urlRequest)
            .responseStream { [weak self] event in
                guard let self = self, self.isCurrent(generation) else { return }
                self.handleResponse(event: event, generation: generation)
            }
            .resume()

        metadataStreamProcessor.delegate = self
    }

    private func initialRequest(generation: Int, completion: @escaping () -> Void) {
        hasReceivedResponse = false
        let urlRequest = fetchUrlForPartialContent(with: activeURL)
        let task: CodaChainNetworkDataStream = networkingClient.stream(request: urlRequest)
        // Owned like the main stream, so close() also stops a pending probe.
        streamRequest = task
        task.responseStream { [weak self, weak task] event in
            guard let self, self.isCurrent(generation) else { return }
            switch event {
            case let .response(urlResponse):
                self.hasReceivedResponse = true
                NeteaseCDNHost.markReachable(self.activeURL)
                if let task {
                    task.cancel()
                    self.networkingClient.remove(task: task)
                }
                self.streamRequest = nil
                // A server that refuses the range probe may still serve the file.
                if let status = urlResponse?.statusCode, [405, 416, 501].contains(status) {
                    self.doPerfomOpen(seek: 0, generation: generation)
                    return
                }
                self.parseResponseHeader(response: urlResponse)
                if let status = urlResponse?.statusCode, status >= 300 { return }
                completion()
            case let .stream(.failure(error)):
                self.handleFailedStreamEvent(error: error)
            case let .complete(event):
                // Ended before any response: treat it like a dropped connection.
                self.handleFailedStreamEvent(error: event.error ?? URLError(.badServerResponse))
            case .stream(.success):
                break
            }
        }.resume()
    }

    private func handleMp4Files(generation: Int) {
        mp4Restructure.optimizeIfNeeded { [weak self] result in
            guard let self, self.isCurrent(generation) else { return }
            switch result {
            case let .success(value):
                if let value {
                    self.addStreamOperation(generation: generation) {
                        let audioCount = self.processAudio(data: value.initialData)
                        self.relativePosition += audioCount
                    }
                    self.doPerfomOpen(seek: value.mdatOffset, generation: generation)
                } else {
                    self.doPerfomOpen(seek: 0, generation: generation)
                }
            case let .failure(failure):
                self.delegate?.errorOccurred(source: self, error: failure)
            }
        }
    }

    // MARK: - Network Handle Methods

    private func handleResponse(event: CodaChainNetworkDataStream.ResponseEvent, generation: Int) {
        switch event {
        case let .response(urlResponse):
            hasReceivedResponse = true
            NeteaseCDNHost.markReachable(activeURL)
            parseResponseHeader(response: urlResponse)
            streamOperationQueue.isSuspended = false
        case let .stream(.success(response)):
            handleSuccessfulStreamEvent(response: response, generation: generation)
        case let .stream(.failure(error)):
            handleFailedStreamEvent(error: error)
        case let .complete(event):
            if let error = event.error {
                // fix227 item 2: ended before any
                // response is a dropped connection —
                // the CDN failover in the failure path
                // gets its chance before the stream
                // gives up.
                if hasReceivedResponse {
                    delegate?.errorOccurred(source: self, error: error)
                } else {
                    handleFailedStreamEvent(error: error)
                }
            } else {
                addCompletionOperation { [weak self] in
                    guard let self = self, self.isCurrent(generation) else { return }
                    self.delegate?.endOfFileOccurred(source: self)
                }
            }
        }
    }

    private func handleSuccessfulStreamEvent(response: CodaChainNetworkDataStream.Response, generation: Int) {
        guard let audioData = response.data else {
            delegate?.errorOccurred(source: self, error: CodaChainNetworkError.missingData)
            return
        }
        if let status = response.response?.statusCode, status >= 300 { return }
        if !audioData.isEmpty { consecutiveFailures = 0 }
        addStreamOperation(generation: generation) { [weak self] in
            guard let self = self else { return }
            if self.shouldTryParsingIcycastHeaders {
                let (header, extractedAudio) = self.icycastHeadersProcessor.process(data: audioData)
                if let header = header {
                    self.shouldTryParsingIcycastHeaders = false
                    let parser = CodaChainIcycastHeaderParser()
                    self.parsedHeaderOutput = parser.parse(input: header)
                    if let metadataStep = self.parsedHeaderOutput?.metadataStep {
                        self.metadataStreamProcessor.metadataAvailable(step: metadataStep)
                    }
                }
                let audioCount = self.processAudio(data: extractedAudio)
                self.relativePosition += audioCount
                return
            }
            let audioCount = self.processAudio(data: audioData)
            self.relativePosition += audioCount
        }
    }

    private func handleFailedStreamEvent(error: Error) {
        if !netStatusService.isConnected {
            waitingForNetwork = true
            return
        }
        waitingForNetwork = false
        // fix227 item 2: a connection-class failure
        // before any response on a NetEase CDN pair
        // host records the 10-minute breaker and the
        // retry below goes to the twin. When the twin
        // failed recently too, failover returns nil
        // and the stream fails at once instead of
        // spending another stall on a dead pair —
        // the player moves to its next source.
        if !hasReceivedResponse {
            if let twin = NeteaseCDNHost.failover(from: activeURL, after: error) {
                activeURL = twin
            } else if NeteaseCDNHost.isHostUnreachable(error),
                      NeteaseCDNHost.alternate(for: activeURL) != nil {
                delegate?.errorOccurred(source: self, error: error)
                return
            }
        }
        consecutiveFailures += 1
        let limit = position > 0 ? Self.maximumFailures : Self.maximumOpeningFailures
        guard consecutiveFailures < limit, !Self.isPermanent(error) else {
            delegate?.errorOccurred(source: self, error: error)
            return
        }
        retryOnError()
    }

    /// Certificate and address errors that the same URL will hit every time.
    private static func isPermanent(_ error: Error) -> Bool {
        let error = error as NSError
        guard error.domain == NSURLErrorDomain else { return false }
        return [NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateHasBadDate,
                NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasUnknownRoot,
                NSURLErrorServerCertificateNotYetValid, NSURLErrorBadURL, NSURLErrorUnsupportedURL,
                NSURLErrorAppTransportSecurityRequiresSecureConnection].contains(error.code)
    }

    /// Processing audio data, extracting metadata and decrypting
    /// encrypted streams on the fly (through the installed
    /// `CodaChainStreamDecrypting`, when one resolved).
    /// - Parameter data: The audio to be processed
    /// - Returns: An `Int` value representing the amount of raw bytes consumed.
    private func processAudio(data: Data) -> Int {
        if let decryptor {
            let offset = position
            var slice = data
            if let limit = decryptedAudioSize.value {
                if offset >= limit { return data.count }
                if offset + slice.count > limit {
                    slice = slice.prefix(limit - offset)
                }
            }
            if !slice.isEmpty {
                let decrypted = decryptor.decrypt(slice, offset: offset)
                delegate?.dataAvailable(source: self, data: decrypted)
            }
            return data.count
        }
        if metadataStreamProcessor.canProcessMetadata {
            let extractedAudioData = metadataStreamProcessor.processMetadata(data: data)
            delegate?.dataAvailable(source: self, data: extractedAudioData)
            return extractedAudioData.count
        } else {
            delegate?.dataAvailable(source: self, data: data)
            return data.count
        }
    }

    /// Asynchronously checks the last 1 KB of an encrypted stream so
    /// trailing metadata (Coda's QMC QTag block) is omitted before
    /// EOF without delaying startup. The decryptor decides whether
    /// the tail shrinks the audio byte count.
    private func probeDecryptorTailIfNeeded(fileLength: Int) {
        guard let decryptor, fileLength > 1024, !tailProbed.value else { return }
        tailProbed.write { $0 = true }
        let targetURL = activeURL
        let headers = additionalRequestHeaders
        let audioSize = decryptedAudioSize
        Task.detached(priority: .utility) {
            var request = URLRequest(url: targetURL, timeoutInterval: 6)
            request.setValue("bytes=\(fileLength - 1024)-\(fileLength - 1)", forHTTPHeaderField: "Range")
            for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  let http = response as? HTTPURLResponse, http.statusCode == 206, !data.isEmpty else { return }
            if let limit = decryptor.audioByteLimit(tail: data, fileSize: fileLength) {
                audioSize.write { $0 = limit }
            }
        }
    }

    private func parseResponseHeader(response: HTTPURLResponse?) {
        guard let response = response else { return }
        let httpStatusCode = response.statusCode
        let parser = CodaChainHTTPHeaderParser()
        parsedHeaderOutput = parser.parse(input: response)

        if parsedHeaderOutput == nil {
            shouldTryParsingIcycastHeaders = true
            checkHTTP(statusCode: httpStatusCode)
            return
        }

        if httpStatusCode == 206 {
            supportsSeek = true
        } else if let acceptRanges = parser.value(forHTTPHeaderField: CodaChainHeaderField.acceptRanges, in: response) {
            supportsSeek = acceptRanges != "none"
        }

        if let total = parsedHeaderOutput?.fileLength, total > 1024 {
            probeDecryptorTailIfNeeded(fileLength: total)
        }

        // check to see if we have metadata to process
        if let metadataStep = parsedHeaderOutput?.metadataStep {
            metadataStreamProcessor.metadataAvailable(step: metadataStep)
        }
        checkHTTP(statusCode: httpStatusCode)
    }

    private func checkHTTP(statusCode: Int) {
        // check for error
        if statusCode == 416 { // range not satisfied error
            if length >= 0 { seekOffset = length }
            delegate?.endOfFileOccurred(source: self)
        } else if statusCode >= 300 {
            delegate?.errorOccurred(
                source: self,
                error: CodaChainNetworkError.badStatus(statusCode)
            )
        }
    }

    private func buildUrlRequest(with url: URL, seekIfNeeded seekOffset: Int) -> URLRequest {
        var urlRequest = URLRequest(url: url)
        urlRequest.networkServiceType = .avStreaming
        urlRequest.cachePolicy = .reloadIgnoringLocalCacheData
        urlRequest.timeoutInterval = 60
        urlRequest.httpMethod = httpMethod
        urlRequest.httpBody = httpBody

        for header in additionalRequestHeaders {
            urlRequest.addValue(header.value, forHTTPHeaderField: header.key)
        }
        urlRequest.addValue("*/*", forHTTPHeaderField: "Accept")
        urlRequest.addValue("1", forHTTPHeaderField: "Icy-MetaData")
        urlRequest.addValue("identity", forHTTPHeaderField: "Accept-Encoding")

        if supportsSeek, seekOffset > 0 {
            urlRequest.addValue("bytes=\(seekOffset)-", forHTTPHeaderField: "Range")
        }
        return urlRequest
    }

    private func fetchUrlForPartialContent(with url: URL) -> URLRequest {
        var urlRequest = URLRequest(url: url)
        urlRequest.networkServiceType = .avStreaming
        urlRequest.cachePolicy = .reloadIgnoringLocalCacheData
        urlRequest.timeoutInterval = Self.openingTimeout
        urlRequest.httpMethod = httpMethod
        urlRequest.httpBody = httpBody

        for header in additionalRequestHeaders {
            urlRequest.addValue(header.value, forHTTPHeaderField: header.key)
        }
        urlRequest.addValue("*/*", forHTTPHeaderField: "Accept")
        urlRequest.addValue("1", forHTTPHeaderField: "Icy-MetaData")
        urlRequest.addValue("identity", forHTTPHeaderField: "Accept-Encoding")
        urlRequest.addValue("bytes=0-1", forHTTPHeaderField: "Range")
        return urlRequest
    }

    private func retryOnError() {
        BatteryUsageStore.shared.noteNetworkRetry()
        retrierTimeout.retry { [weak self] in
            guard let self = self else { return }
            // Cyanic port: a dropped connection is retried on a fresh
            // request (seek reopens the stream). A server without
            // range support cannot resume mid-file, and restarting
            // it at byte 0 would feed header bytes into a parser
            // already mid-stream — fail instead, so the player moves
            // to its fallback (whole-file download / next source).
            if !self.supportsSeek, self.position > 0 {
                self.delegate?.errorOccurred(
                    source: self, error: CodaChainNetworkError.missingData)
                return
            }
            self.seek(at: self.supportsSeek ? self.position : 0)
        }
    }

    // MARK: - Network Stream Operation Queue

    /// Schedules the given block on the stream operation queue
    ///
    /// - Parameter block: A closure to be executed
    /// Runs on the source's queue, after any `close()` issued before it, so
    /// the generation check there is the one that keeps stale bytes out.
    private func addStreamOperation(generation: Int, _ block: @escaping () -> Void) {
        let operation = BlockOperation { [weak self] in
            guard let self, self.isCurrent(generation) else { return }
            block()
        }
        operation.qualityOfService = .userInitiated
        streamOperationQueue.addOperation(operation)
    }

    /// Schedules the given block on the stream operation queue as a completion
    ///
    /// - Parameter block: A closure to be executed
    private func addCompletionOperation(_ block: @escaping () -> Void) {
        let operation = BlockOperation(block: block)
        operation.queuePriority = .veryLow
        streamOperationQueue.addOperation(operation)
    }
}

extension CodaChainRemoteAudioSource: CodaChainMetadataStreamSourceDelegate {
    func didReceiveMetadata(metadata: Result<[String: String], CodaChainMetadataParsingError>) {
        guard case let .success(data) = metadata else { return }
        delegate?.metadataReceived(data: data)
    }
}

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
    /// fix249 面B① 流媒体背压：已入队待解析的字节记账。
    /// 网络交付快于解析/渲染消费时（暂停、渲染缓冲满），
    /// 队列曾无界堆积整曲字节（内存与流量双耗）；queuedBytes
    /// 超高水位 suspend 网络任务、回落到低水位以下 resume，
    /// 迟滞避免阈值附近反复启停。判定与 pause（suspend/
    /// resume）、seek/close（generation）合并：用户暂停期间
    /// 不 resume 网络（暂停预载封顶在高水位），旧 generation
    /// 或已被替换的任务永不被误 resume——resume 只发给
    /// 当初被 suspend 的同一任务且 generation 未变时。
    private static let backpressureHighWaterBytes = 8 * 1024 * 1024
    private static let backpressureLowWaterBytes = 2 * 1024 * 1024
    private let backpressureLock = NSLock()
    private var queuedBytes = 0
    private var backpressureLatched = false
    private var userSuspended = false
    private var backpressureSuspendedRequest: CodaChainNetworkDataStream?
    private var backpressureSuspendedGeneration = -1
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
        // fix249 面B①：close/seek 作废旧任务的同时清背压
        // 账本——排队字节随 cancelAllOperations 一并作废，
        // 新 generation 的任务由 doPerfomOpen 正常 resume，
        // 不继承旧任务的 suspend 闩。userSuspended 一并清：
        // 本源重开只经 seek（seek 的 transient suspend 由
        // 新 generation 取代，队列由 close/response 解挂），
        // 暂停态由播放器层持有，不在此跨 generation 残留。
        backpressureLock.lock()
        queuedBytes = 0
        backpressureLatched = false
        userSuspended = false
        backpressureSuspendedRequest = nil
        backpressureSuspendedGeneration = -1
        backpressureLock.unlock()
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
        // fix249 面B①：只挂解析队列（既有语义不变，暂停
        // 预载照旧）；网络任务等 queuedBytes 涨过高水位
        // 才被背压 suspend，暂停期间背压不 resume 网络。
        backpressureLock.lock()
        userSuspended = true
        backpressureLock.unlock()
        streamOperationQueue.isSuspended = true
    }

    public func resume() {
        streamOperationQueue.isSuspended = false
        // fix249 面B①：解除用户暂停后，若队列已回落到
        // 低水位以下且背压闩还挂着，当场 resume 被挂的
        // 同一任务（generation 未变才发）；队列仍高于
        // 低水位时由排空路径在跨过低水位时 resume。
        backpressureLock.lock()
        userSuspended = false
        var toResume: CodaChainNetworkDataStream?
        if backpressureLatched,
           queuedBytes < Self.backpressureLowWaterBytes {
            backpressureLatched = false
            if let suspended = backpressureSuspendedRequest,
               suspended === streamRequest,
               backpressureSuspendedGeneration == requestGeneration.value {
                toResume = suspended
            }
            backpressureSuspendedRequest = nil
            backpressureSuspendedGeneration = -1
        }
        backpressureLock.unlock()
        toResume?.resume()
    }

    /// fix249 面B① 入队记账：字节入解析队列时累计，超
    /// 高水位闩住并 suspend 当前网络任务。闩已挂但任务
    /// 尚未存在（初始数据先行）或已被同 generation 的
    /// 新任务替换时，改挂当前任务（doPerfomOpen 开新
    /// 任务时亦查闩，双保险）。
    private func noteQueuedBytes(_ count: Int, generation: Int) {
        guard count > 0 else { return }
        backpressureLock.lock()
        // 旧 generation 的迟到入队不记新账、不挂新闩
        // （其操作执行时亦被 generation 检查丢弃）。
        guard isCurrent(generation) else {
            backpressureLock.unlock()
            return
        }
        queuedBytes += count
        var toSuspend: CodaChainNetworkDataStream?
        if queuedBytes > Self.backpressureHighWaterBytes {
            backpressureLatched = true
            if let request = streamRequest,
               backpressureSuspendedRequest !== request {
                backpressureSuspendedRequest = request
                backpressureSuspendedGeneration = generation
                toSuspend = request
            }
        }
        backpressureLock.unlock()
        toSuspend?.suspend()
    }

    /// fix249 面B① 出队记账：操作真正执行（或同
    /// generation 内被判定过期丢弃）时扣减；旧
    /// generation 的残余操作不扣新账（close 已清零）。
    /// 回落到低水位以下且非用户暂停时 resume 被挂的
    /// 同一任务；身份或 generation 对不上只清闩、
    /// 不误 resume 旧/新任务（新任务开时已查闩）。
    private func noteDequeuedBytes(_ count: Int, generation: Int) {
        guard count > 0 else { return }
        backpressureLock.lock()
        guard isCurrent(generation) else {
            backpressureLock.unlock()
            return
        }
        queuedBytes = max(0, queuedBytes - count)
        var toResume: CodaChainNetworkDataStream?
        if backpressureLatched,
           queuedBytes < Self.backpressureLowWaterBytes,
           !userSuspended {
            backpressureLatched = false
            if let suspended = backpressureSuspendedRequest,
               suspended === streamRequest,
               backpressureSuspendedGeneration == generation {
                toResume = suspended
            }
            backpressureSuspendedRequest = nil
            backpressureSuspendedGeneration = -1
        }
        backpressureLock.unlock()
        toResume?.resume()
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
                        self.addStreamOperation(generation: generation, byteCount: full.count) {
                            let audioCount = self.processAudio(data: full)
                            self.relativePosition += audioCount
                        }
                        self.addCompletionOperation { [weak self] in
                            guard let self, self.isCurrent(generation) else { return }
                            self.delegate?.endOfFileOccurred(source: self)
                        }
                        self.streamOperationQueue.isSuspended = false
                    } else {
                        self.addStreamOperation(generation: generation, byteCount: initial.count) {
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
        let task = networkingClient.stream(request: urlRequest)
            .responseStream { [weak self] event in
                guard let self = self, self.isCurrent(generation) else { return }
                self.handleResponse(event: event, generation: generation)
            }
        streamRequest = task
        // fix249 面B①：同 generation 内初始数据已把队列
        // 顶过高水位时，新开的流任务直接以 suspend 态
        // 起步（身份登记为被挂任务，排空到低水位以下
        // 由出队路径 resume）；闩挂着但队列已低于低水位
        // 且非用户暂停时清闩正常 resume，不留无出队
        // 事件可解的死闩。
        backpressureLock.lock()
        var startSuspended = false
        if backpressureLatched, isCurrent(generation) {
            if queuedBytes >= Self.backpressureLowWaterBytes {
                backpressureSuspendedRequest = task
                backpressureSuspendedGeneration = generation
                startSuspended = true
            } else if !userSuspended {
                backpressureLatched = false
                backpressureSuspendedRequest = nil
                backpressureSuspendedGeneration = -1
            }
        }
        backpressureLock.unlock()
        if startSuspended {
            // 先 resume 再 suspend：URLSessionTask 以挂起
            // 计数管理启停，未启动任务直接 suspend 后
            // 单次 resume 未必能启动；同线程连发两调用
            // 净效果为已启动后被背压挂住，排空时单次
            // resume 即可续流。
            task.resume()
            task.suspend()
        } else {
            task.resume()
        }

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
                    self.addStreamOperation(generation: generation, byteCount: value.initialData.count) {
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
        addStreamOperation(generation: generation, byteCount: audioData.count) { [weak self] in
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
    private func addStreamOperation(generation: Int, byteCount: Int,
                                    _ block: @escaping () -> Void) {
        // fix249 面B①：入队即记账（超高水位 suspend 网络），
        // 操作执行时出队扣账（回落低水位 resume）。
        noteQueuedBytes(byteCount, generation: generation)
        let operation = BlockOperation { [weak self] in
            guard let self else { return }
            self.noteDequeuedBytes(byteCount, generation: generation)
            guard self.isCurrent(generation) else { return }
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

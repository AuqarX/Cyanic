// CodaChain port for Cyanic — adapted from Coda 0.1.7 (commit 1e8deb6).
// Source: Sources/Coda/Core/Player/Streaming/Support/Network/NetworkingClient.swift
// Port notes: top-level types renamed with the CodaChain prefix so the new
// chain coexists with Cyanic's existing player until integration removes it.
// Original attribution below is preserved verbatim.
//
//
//  Created by Dimitrios Chatzieleftheriou on 26/05/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//

import Foundation

enum CodaChainDataStreamError: Error {
    case unknown
    case sessionDeinit
}

public enum CodaChainNetworkError: LocalizedError, Equatable {
    case failure(Error)
    case serverError
    /// The audio server answered, but with this HTTP status instead of audio.
    case badStatus(Int)
    case missingData
    public static func == (lhs: CodaChainNetworkError, rhs: CodaChainNetworkError) -> Bool {
        switch (lhs, rhs) {
        case (.failure, failure):
            return true
        case (.serverError, .serverError):
            return true
        case let (.badStatus(left), .badStatus(right)):
            return left == right
        case (.missingData, .missingData):
            return true
        default:
            return false
        }
    }

    public var errorDescription: String? {
        switch self {
        case let .failure(error): return error.localizedDescription
        case .serverError: return String(localized: "音频服务器拒绝了请求")
        case let .badStatus(code): return String(localized: "音频服务器拒绝了请求（HTTP \(code)）")
        case .missingData: return String(localized: "音频服务器没有返回数据")
        }
    }
}

protocol CodaChainStreamTaskProvider: AnyObject {
    func dataStream(for request: URLSessionTask) -> CodaChainNetworkDataStream?
}

extension URLSessionConfiguration {
    static var codaChainNetworkingConfiguration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.default
        configuration.networkServiceType = .avStreaming
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.shouldUseExtendedBackgroundIdleMode = true
        return configuration
    }
}

final class CodaChainNetworkingClient {
    let session: URLSession
    weak var delegate: CodaChainNetworkSessionDelegate?
    let networkQueue: DispatchQueue
    private let httpDataSink: ((CodaChainHTTPAudioDataChunk) -> Void)?

    var tasksLock = CodaChainUnfairLock()
    var tasks = CodaChainBiMap<URLSessionTask, CodaChainNetworkDataStream>()

    init(configuration: URLSessionConfiguration = .codaChainNetworkingConfiguration,
         delegate: CodaChainNetworkSessionDelegate = CodaChainNetworkSessionDelegate(),
         networkQueue: DispatchQueue = DispatchQueue(label: "audio.streaming.session.network.queue"),
         httpDataSink: ((CodaChainHTTPAudioDataChunk) -> Void)? = nil)
    {
        self.httpDataSink = httpDataSink
        delegate.httpDataSink = httpDataSink
        let delegateQueue = operationQueue(underlyingQueue: networkQueue)
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: delegateQueue)
        self.session = session
        self.delegate = delegate
        self.networkQueue = networkQueue
        delegate.taskProvider = self
    }

    deinit {
        session.finishTasksAndInvalidate()
    }

    /// Creates a data stream for the given `URLRequest`
    /// - parameter request: A `URLRequest` to be used for the data stream
    func stream(request: URLRequest) -> CodaChainNetworkDataStream {
        let stream = CodaChainNetworkDataStream(id: UUID(), underlyingQueue: networkQueue)
        setupRequest(stream, request: request)
        return stream
    }

    func remove(task: CodaChainNetworkDataStream) {
        tasksLock.withLock {
            if !tasks.isEmpty {
                tasks[task] = nil
            }
        }
    }

    @discardableResult
    func task(request: URLRequest, completion: @escaping (Result<Data, Error>) -> Void) -> URLSessionDataTask {
        let sink = httpDataSink
        let task = session.dataTask(with: request) { data, response, error in
            if let error {
                completion(Result<Data, Error>.failure(error))
                return
            }
            if let data {
                if let sink, let http = response as? HTTPURLResponse,
                   var range = CodaChainHTTPAudioDataRange(response: http), let chunk = range.consume(data) {
                    sink(chunk)
                }
                completion(Result<Data, Error>.success(data))
            }
        }
        task.resume()
        return task
    }

    // MARK: Private

    /// Schedules the given `CodaChainNetworkDataStream` to be performed immediately
    /// - parameter stream: The `CodaChainNetworkDataStream` object to be performed
    /// - parameter request: The `URLRequest` for the `stream`
    private func setupRequest(_ stream: CodaChainNetworkDataStream, request: URLRequest) {
        tasksLock.lock(); defer { tasksLock.unlock() }
        guard !stream.isCancelled else { return }
        let task = stream.task(for: request, using: session)
        tasks[stream] = task
    }
}

// MARK: CodaChainStreamTaskProvider conformance

extension CodaChainNetworkingClient: CodaChainStreamTaskProvider {
    func dataStream(for request: URLSessionTask) -> CodaChainNetworkDataStream? {
        tasksLock.withLock {
            tasks[request] ?? nil
        }
    }

    func sessionTask(for stream: CodaChainNetworkDataStream) -> URLSessionTask? {
        tasksLock.withLock {
            tasks[stream] ?? nil
        }
    }
}

// MARK: Helper

private func operationQueue(underlyingQueue: DispatchQueue) -> OperationQueue {
    let delegateQueue = OperationQueue()
    delegateQueue.qualityOfService = .default
    delegateQueue.maxConcurrentOperationCount = 1
    delegateQueue.underlyingQueue = underlyingQueue
    delegateQueue.name = "com.decimal.session.delegate.queue"
    return delegateQueue
}

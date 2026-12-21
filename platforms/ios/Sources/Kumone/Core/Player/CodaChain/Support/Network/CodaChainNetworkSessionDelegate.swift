// CodaChain port for Cyanic — adapted from Coda 0.1.7 (commit 1e8deb6).
// Source: Sources/Coda/Core/Player/Streaming/Support/Network/NetworkSessionDelegate.swift
// Port notes: top-level types renamed with the CodaChain prefix so the new
// chain coexists with Cyanic's existing player until integration removes it.
// Original attribution below is preserved verbatim.
//
//
//  Created by Dimitrios Chatzieleftheriou on 26/05/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//

import Foundation

final class CodaChainNetworkSessionDelegate: NSObject, URLSessionDataDelegate {
    weak var taskProvider: CodaChainStreamTaskProvider?
    var httpDataSink: ((CodaChainHTTPAudioDataChunk) -> Void)?
    private var cacheRanges: [Int: CodaChainHTTPAudioDataRange] = [:]
    // fix222 面 C：流媒体分桶按任务累计字节，任务
    // 完成时一次 recordNetwork(.streaming)（新 API
    // 已并入旧总计数，逐块 noteNetworkBytes 与响应
    // 时 noteNetworkRequest 一并迁移，不双计）。
    private var streamBytesByTask: [Int: Int64] = [:]

    func stream(for task: URLSessionTask) -> CodaChainNetworkDataStream? {
        // 切歌时 CodaChainNetworkingClient 会先释放，而 finishTasksAndInvalidate 让在途任务继续回调；
        // 此时 taskProvider 已为 nil 属正常情况，直接忽略该回调，不能断言崩溃。
        taskProvider?.dataStream(for: task)
    }

    func urlSession(_: URLSession,
                    dataTask: URLSessionDataTask,
                    didReceive data: Data)
    {
        streamBytesByTask[dataTask.taskIdentifier, default: 0] += Int64(data.count)
        if var range = cacheRanges[dataTask.taskIdentifier] {
            if let chunk = range.consume(data) { httpDataSink?(chunk) }
            cacheRanges[dataTask.taskIdentifier] = range
        }
        guard let stream = stream(for: dataTask) else { return }
        stream.didReceive(data: data,
                          response: dataTask.response as? HTTPURLResponse)
    }

    func urlSession(_: URLSession,
                    task: URLSessionTask,
                    didCompleteWithError error: Error?)
    {
        // fix222 面 C：任务收尾一次记流媒体分桶（请求
        // 数按任务计，与改前响应时记一次请求同口径；
        // 字节由逐块累计）。取消（切歌）记 failed，
        // 与改前 noteNetworkFailure 对取消同记口径一致。
        BatteryUsageStore.shared.recordNetwork(
            bucket: .streaming,
            bytesIn: streamBytesByTask[task.taskIdentifier] ?? 0,
            bytesOut: 0,
            failed: error != nil)
        streamBytesByTask[task.taskIdentifier] = nil
        cacheRanges[task.taskIdentifier] = nil
        guard let stream = stream(for: task) else {
            return
        }
        stream.didComplete(with: error, response: task.response as? HTTPURLResponse)
    }

    func urlSession(_: URLSession,
                    dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void)
    {
        if httpDataSink != nil, let http = response as? HTTPURLResponse {
            cacheRanges[dataTask.taskIdentifier] = CodaChainHTTPAudioDataRange(response: http)
        }
        guard let stream = stream(for: dataTask) else {
            completionHandler(.allow)
            return
        }
        stream.didReceive(response: response as? HTTPURLResponse)
        completionHandler(.allow)
    }
}

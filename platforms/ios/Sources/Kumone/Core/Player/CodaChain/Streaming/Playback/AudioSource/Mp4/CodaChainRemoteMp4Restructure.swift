// CodaChain port for Cyanic — adapted from Coda 0.1.7 (commit 1e8deb6).
// Source: Sources/Coda/Core/Player/Streaming/Playback/Audio Source/Mp4/RemoteMp4Restructure.swift
// Port notes: top-level types renamed with the CodaChain prefix so the new
// chain coexists with Cyanic's existing player until integration removes it.
// Original attribution below is preserved verbatim.
//
//
//  Created by Dimitrios Chatzieleftheriou on 10/03/2024.
//  Copyright © 2020 Decimal. All rights reserved.
//

import Foundation

final class CodaChainRemoteMp4Restructure {
    struct RestructuredData {
        var initialData: Data
        var mdatOffset: Int
    }

    private var audioData: Data

    private var atomOffset: Int = 0
    private var atoms: [CodaChainMP4Atom] = []
    private var ftyp: CodaChainMP4Atom?
    private var foundMoov = false
    private var foundMdat = false

    private var task: CodaChainNetworkDataStream?

    private(set) var dataOptimized: Bool = false

    private var moovAtomSize: Int = 0

    private let url: URL
    private let networking: CodaChainNetworkingClient

    private let mp4Restructure: CodaChainMp4Restructure

    init(url: URL, networking: CodaChainNetworkingClient, restructure: CodaChainMp4Restructure = CodaChainMp4Restructure()) {
        self.url = url
        self.networking = networking
        self.audioData = Data()
        self.mp4Restructure = restructure
    }

    func clear() {
        mp4Restructure.clear()
        audioData = Data()
        task?.cancel()
        task = nil
    }

    /// Adjust the seekOffset of subtracting the moovAtomSize
    /// - Parameter offset: A byte offset
    /// - Returns: An adjusted byte offset
    func seekAdjusted(offset: Int) -> Int {
        mp4Restructure.seekAdjusted(offset: offset)
    }

    ///
    /// Gather audio and parse along the way, if moov atom is found, continue as usual
    /// if mdat is found before moov:
    ///  - Get mdat size and make a byte request Range: bytes=mdatAtomSize- for possible moov atom
    ///  - once the request is complete search for an moov atom and restructure it
    ///  - finally, make a byte request Range: bytes=mdatOffset- to get the mdat
    /// CodaChainAtoms needs to be as following for the AudioFileStreamParse to work
    /// [ftyp][moov][mdat]
    ///
    func optimizeIfNeeded(completion: @escaping (Result<RestructuredData?, Error>) -> Void) {
        task = networking.stream(request: urlForPartialContent(with: url, offset: 0))
            .responseStream { [weak self] event in
                guard let self else { return }
                switch event {
                case .response:
                    break
                case let .stream(.success(response)):
                    guard let data = response.data else {
                        self.audioData = Data()
                        completion(.failure(CodaChainMp4RestructureError.unableToRestructureData))
                        return
                    }
                    self.audioData.append(data)
                    do {
                        let value = try self.mp4Restructure.checkIsOptimized(data: self.audioData)
                        if let value {
                            guard response.response?.statusCode == 206 else {
                                CodaChainStreamingLogger.error("⛔️ mp4 error: no moov before mdat and the stream is not seekable", category: .networking)
                                completion(.failure(CodaChainMp4RestructureError.nonOptimizedMp4AndServerCannotSeek))
                                return
                            }
                            // stop request, fetch moov and restructure
                            self.audioData = Data()
                            self.task?.cancel()
                            self.task = nil
                            self.fetchAndRestructureMoovAtom(offset: value.moovOffset) { result in
                                switch result {
                                case let .success(value):
                                    let data = value.data
                                    let offset = value.offset
                                    self.dataOptimized = true
                                    completion(.success(RestructuredData(initialData: data, mdatOffset: offset)))
                                case let .failure(error):
                                    completion(.failure(CodaChainMp4RestructureError.networkError(error)))
                                }
                            }
                        } else {
                            self.audioData = Data()
                            self.task?.cancel()
                            self.task = nil
                            completion(.success(nil))
                        }
                    } catch {
                        completion(.failure(CodaChainMp4RestructureError.invalidAtomSize))
                    }
                case let .stream(.failure(error)):
                    completion(.failure(CodaChainMp4RestructureError.networkError(error)))
                case .complete:
                    break
                }
            }
        task?.resume()
    }

    func fetchAndRestructureMoovAtom(offset: Int, completion: @escaping (Result<(data: Data, offset: Int), Error>) -> Void) {
        networking.task(request: urlForPartialContent(with: url, offset: offset)) { [weak self] result in
            guard let self else { return }
            switch result {
            case let .success(data):
                do {
                    let (initialData, mdatOffset) = try self.mp4Restructure.restructureMoov(data: data)
                    completion(.success((initialData, mdatOffset)))
                } catch {
                    completion(.failure(error))
                }
            case let .failure(failure):
                completion(.failure(CodaChainMp4RestructureError.networkError(failure)))
            }
        }
    }

    private func urlForPartialContent(with url: URL, offset: Int) -> URLRequest {
        var urlRequest = URLRequest(url: url)
        urlRequest.networkServiceType = .avStreaming
        urlRequest.cachePolicy = .reloadIgnoringLocalCacheData
        urlRequest.timeoutInterval = 60

        urlRequest.addValue("*/*", forHTTPHeaderField: "Accept")
        urlRequest.addValue("identity", forHTTPHeaderField: "Accept-Encoding")
        urlRequest.addValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
        return urlRequest
    }
}

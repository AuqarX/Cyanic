// CodaChain port for Cyanic — adapted from Coda 0.1.7 (commit 1e8deb6).
// Source: Sources/Coda/Core/Player/Streaming/Playback/Audio Entry/AudioEntryProvider.swift
// Port notes: top-level types renamed with the CodaChain prefix so the new
// chain coexists with Cyanic's existing player until integration removes it.
// Original attribution below is preserved verbatim.
//
//
//  Created by Dimitrios Chatzieleftheriou on 11/11/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//

import AVFoundation

protocol CodaChainAudioEntryProviding {
    func provideAudioEntry(url: URL, httpMethod: String?, httpBody: Data?, headers: [String: String]) -> CodaChainAudioEntry
    func provideAudioEntry(url: URL, headers: [String: String]) -> CodaChainAudioEntry
    func provideAudioEntry(url: URL) -> CodaChainAudioEntry
}

final class CodaChainAudioEntryProvider: CodaChainAudioEntryProviding {
    private let networkingClient: CodaChainNetworkingClient
    private let underlyingQueue: DispatchQueue
    private let outputAudioFormat: AVAudioFormat
    /// Cyanic port: encrypted-stream injection, threaded from the
    /// engine settings through `CodaChainAudioPlayer` (nil = plain).
    private let decryptorProvider: (any CodaChainDecryptorProviding)?
    private let userAgent: String

    init(networkingClient: CodaChainNetworkingClient,
         underlyingQueue: DispatchQueue,
         outputAudioFormat: AVAudioFormat,
         decryptorProvider: (any CodaChainDecryptorProviding)? = nil,
         userAgent: String = CodaChainEngineSettings.default.userAgent)
    {
        self.networkingClient = networkingClient
        self.underlyingQueue = underlyingQueue
        self.outputAudioFormat = outputAudioFormat
        self.decryptorProvider = decryptorProvider
        self.userAgent = userAgent
    }

    func provideAudioEntry(url: URL, headers: [String: String]) -> CodaChainAudioEntry {
        let source = self.source(for: url, httpMethod: nil, httpBody: nil, headers: headers)
        return CodaChainAudioEntry(source: source,
                          entryId: CodaChainAudioEntryId(id: url.absoluteString),
                          outputAudioFormat: outputAudioFormat)
    }
    
    func provideAudioEntry(url: URL, httpMethod: String?, httpBody: Data?, headers: [String: String]) -> CodaChainAudioEntry {
        let source = self.source(for: url, httpMethod: httpMethod, httpBody: httpBody, headers: headers)
        return CodaChainAudioEntry(source: source,
                          entryId: CodaChainAudioEntryId(id: url.absoluteString),
                          outputAudioFormat: outputAudioFormat)
    }

    func provideAudioEntry(url: URL) -> CodaChainAudioEntry {
        provideAudioEntry(url: url, headers: [:])
    }
    
    func provideAudioSource(url: URL, httpMethod: String?, httpBody: Data?, headers: [String: String]) -> CodaChainAudioStreamSource {
        CodaChainRemoteAudioSource(networking: networkingClient,
                          url: url,
                          httpMethod: httpMethod,
                          httpBody: httpBody,
                          underlyingQueue: underlyingQueue,
                          httpHeaders: headers,
                          decryptorProvider: decryptorProvider,
                          userAgent: userAgent)
    }

    func provideFileAudioSource(url: URL) -> CodaChainCoreAudioStreamSource {
        CodaChainFileAudioSource(url: url, underlyingQueue: underlyingQueue)
    }

    func source(for url: URL, httpMethod: String?, httpBody: Data?, headers: [String: String]) -> CodaChainCoreAudioStreamSource {
        guard !url.isFileURL else {
            return provideFileAudioSource(url: url)
        }
        return provideAudioSource(url: url, httpMethod: httpMethod, httpBody: httpBody, headers: headers)
    }
}

// CodaChain port for Cyanic — adapted from Coda 0.1.7 (commit 1e8deb6).
// Source: Sources/Coda/Core/Player/Streaming/Support/Extensions/AVAudioUnit+Convenience.swift
// Port notes: top-level types renamed with the CodaChain prefix so the new
// chain coexists with Cyanic's existing player until integration removes it.
// Original attribution below is preserved verbatim.
//
//
//  Created by Dimitrios Chatzieleftheriou on 03/08/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//

import AVFoundation

extension AVAudioUnit {
    /// A convenient method that wraps the `AVAudioUnit.instantiate(with:options:)` method with a `Result` completion block
    ///
    /// Asynchronously creates an instance of an audio unit component, wrapped in an AVAudioUnit.
    ///
    /// - parameter description: An `AudioComponentDescription` object that defines the AudioUnit's description
    /// - parameter completion: A block that will get call once the instantiation of an AVAudioUnit will occur.
    static func createAudioUnit(with description: AudioComponentDescription,
                                completion: @escaping (Result<AVAudioUnit, Error>) -> Void)
    {
        AVAudioUnit.instantiate(with: description, options: .loadOutOfProcess) { audioUnit, error in
            guard let audioUnit = audioUnit else {
                if let error = error {
                    completion(.failure(error))
                    return
                }
                completion(.failure(CodaChainAudioPlayerError.audioSystemError(.playerNotFound)))
                return
            }
            completion(.success(audioUnit))
        }
    }
}

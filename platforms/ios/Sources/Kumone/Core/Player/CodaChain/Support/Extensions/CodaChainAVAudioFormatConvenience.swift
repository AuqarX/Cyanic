// CodaChain port for Cyanic — adapted from Coda 0.1.7 (commit 1e8deb6).
// Source: Sources/Coda/Core/Player/Streaming/Support/Extensions/AVAudioFormat+Convenience.swift
// Port notes: top-level types renamed with the CodaChain prefix so the new
// chain coexists with Cyanic's existing player until integration removes it.
// Original attribution below is preserved verbatim.
//
//
//  Created by Dimitrios Chatzieleftheriou on 06/08/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//

import AVFoundation

public extension AVAudioFormat {
    /// The underlying audio stream description.
    ///
    /// This exposes the `pointee` value of the `UsafePointer<AudioStreamBasicDescription>`
    var basicStreamDescription: AudioStreamBasicDescription {
        return streamDescription.pointee
    }
}

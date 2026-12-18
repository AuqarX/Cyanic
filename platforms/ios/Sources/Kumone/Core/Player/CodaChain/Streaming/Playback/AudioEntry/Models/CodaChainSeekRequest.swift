// CodaChain port for Cyanic — adapted from Coda 0.1.7 (commit 1e8deb6).
// Source: Sources/Coda/Core/Player/Streaming/Playback/Audio Entry/Models/SeekRequest.swift
// Port notes: top-level types renamed with the CodaChain prefix so the new
// chain coexists with Cyanic's existing player until integration removes it.
// Original attribution below is preserved verbatim.
//
//
//  Created by Dimitrios Chatzieleftheriou on 25/10/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//

import Foundation

final class CodaChainSeekRequest {
    let lock = CodaChainUnfairLock()
    var requested: Bool = false
    var version = CodaChainAtomic<Int>(0)
    var time: Double = 0
}

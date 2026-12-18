// CodaChain port for Cyanic — adapted from Coda 0.1.7 (commit 1e8deb6).
// Source: Sources/Coda/Core/Player/Streaming/Playback/Helpers/BufferContext.swift
// Port notes: top-level types renamed with the CodaChain prefix so the new
// chain coexists with Cyanic's existing player until integration removes it.
// Original attribution below is preserved verbatim.
//
//
//  Created by Dimitrios Chatzieleftheriou on 05/08/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//

import Foundation

final class CodaChainBufferContext {
    let sizeInBytes: UInt32
    let totalFrameCount: UInt32

    var frameStartIndex: UInt32 = 0
    var frameUsedCount: UInt32 = 0

    var end: UInt32 {
        (frameStartIndex + frameUsedCount) % totalFrameCount
    }

    init(sizeInBytes: UInt32, totalFrameCount: UInt32) {
        self.sizeInBytes = sizeInBytes
        self.totalFrameCount = totalFrameCount
    }

    func reset() {
        frameStartIndex = 0
        frameUsedCount = 0
    }
}

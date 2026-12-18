// CodaChain port for Cyanic — adapted from Coda 0.1.7 (commit 1e8deb6).
// Source: Sources/Coda/Core/Player/Streaming/Support/Extensions/UnsafeMutablePointer+Helpers.swift
// Port notes: top-level types renamed with the CodaChain prefix so the new
// chain coexists with Cyanic's existing player until integration removes it.
// Original attribution below is preserved verbatim.
//
//
//  Created by Dimitrios Chatzieleftheriou on 29/05/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//

import Foundation

extension UnsafeMutablePointer where Pointee == UInt8 {
    /// Allocates and performs binding to memory of an `UnsafeMutableRawPointer` to `UnsafeMutablePointer<UInt8>`
    static func uint8pointer(of size: Int) -> UnsafeMutablePointer<UInt8> {
        let alignment = MemoryLayout<UInt8>.alignment
        return UnsafeMutableRawPointer
            .allocate(byteCount: size, alignment: alignment)
            .bindMemory(to: UInt8.self, capacity: size)
    }
}

extension UnsafeMutableRawPointer {
    /// Converts an UnsafeMutableRawPointer to the given Object type
    func codaChainObject<Object: AnyObject>(type _: Object.Type) -> Object {
        return Unmanaged<Object>.fromOpaque(self).takeUnretainedValue()
    }

    /// Converts the given object to an UnsafeMutableRawPointer
    static func codaChainPointer<Object: AnyObject>(fromObject object: Object) -> UnsafeMutableRawPointer {
        return Unmanaged<Object>.passUnretained(object).toOpaque()
    }
}

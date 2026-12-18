// CodaChain port for Cyanic — adapted from Coda 0.1.7 (commit 1e8deb6).
// Source: Sources/Coda/Core/Player/Streaming/Support/Helpers/Atomic.swift
// Port notes: top-level types renamed with the CodaChain prefix so the new
// chain coexists with Cyanic's existing player until integration removes it.
// Original attribution below is preserved verbatim.
//
//
//  Created by Dimitrios Chatzieleftheriou on 17/06/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//

import Foundation

final class CodaChainAtomic<Value> {
    private let lock = CodaChainUnfairLock()
    private var _value: Value

    init(_ value: Value) {
        _value = value
    }

    var value: Value { lock.withLock { _value } }

    func write(_ transform: (inout Value) -> Void) {
        lock.withLock { transform(&self._value) }
    }
}

/// The lock makes the box itself safe to share; the value must
/// still be safe to hand across threads.
extension CodaChainAtomic: @unchecked Sendable where Value: Sendable {}

extension CodaChainAtomic: Equatable where Value: Equatable {
    static func == (lhs: CodaChainAtomic, rhs: CodaChainAtomic) -> Bool {
        lhs.value == rhs.value
    }
}

extension CodaChainAtomic: Hashable where Value: Hashable {
    func hash(into hasher: inout Hasher) {
        hasher.combine(value)
    }
}

extension CodaChainAtomic: Comparable where Value: Comparable {
    static func < (lhs: CodaChainAtomic<Value>, rhs: CodaChainAtomic<Value>) -> Bool {
        lhs.value < rhs.value
    }
}

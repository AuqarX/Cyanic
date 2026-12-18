// CodaChain port for Cyanic — adapted from Coda 0.1.7 (commit 1e8deb6).
// Source: Sources/Coda/Core/Player/Streaming/Playback/Parsers/Parser.swift
// Port notes: top-level types renamed with the CodaChain prefix so the new
// chain coexists with Cyanic's existing player until integration removes it.
// Original attribution below is preserved verbatim.
//
//
//  Created by Dimitrios Chatzieleftheriou on 01/06/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//

import Foundation

protocol CodaChainParser {
    associatedtype Input
    associatedtype Output

    func parse(input: Input) -> Output
}

extension CodaChainParser {
    func eraseToAnyParser() -> CodaChainAnyParser<Input, Output> {
        CodaChainAnyParser(self)
    }
}

struct CodaChainAnyParser<Input, Output>: CodaChainParser {
    private let _parse: (Input) -> Output

    init<P: CodaChainParser>(_ parser: P) where P.Input == Input, P.Output == Output {
        _parse = parser.parse(input:)
    }

    func parse(input: Input) -> Output {
        _parse(input)
    }
}

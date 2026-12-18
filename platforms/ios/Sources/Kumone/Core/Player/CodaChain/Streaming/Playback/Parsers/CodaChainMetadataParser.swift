// CodaChain port for Cyanic — adapted from Coda 0.1.7 (commit 1e8deb6).
// Source: Sources/Coda/Core/Player/Streaming/Playback/Parsers/MetadataParser.swift
// Port notes: top-level types renamed with the CodaChain prefix so the new
// chain coexists with Cyanic's existing player until integration removes it.
// Original attribution below is preserved verbatim.
//
//
//  Created by Dimitrios Chatzieleftheriou on 28/05/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//

import Foundation

public enum CodaChainMetadataParsingError: Error, Equatable {
    case unableToParse
    case empty
}

typealias CodaChainMetadataOutput = Result<[String: String], CodaChainMetadataParsingError>

struct CodaChainMetadataParser: CodaChainParser {
    typealias Input = Data
    typealias Output = CodaChainMetadataOutput

    func parse(input: Data) -> CodaChainMetadataOutput {
        guard let string = String(data: input, encoding: .utf8) else { return .failure(.unableToParse) }
        // remove added bytes (zeros) and separate the string on every ';' char
        let pairs = string.trimmingCharacters(in: CharacterSet(charactersIn: "\0")).components(separatedBy: ";")
        let metadata = pairs.reduce(into: [String: String]()) { result, next in
            let split = next.split(
                separator: "=",
                maxSplits: 1,
                omittingEmptySubsequences: true
            )
            .map(String.init)
            if let key = split.first,
               let value = split.last?.replacingOccurrences(of: "'", with: ""), !key.isEmpty
            {
                result[key] = value
            }
        }
        guard !metadata.isEmpty else { return .failure(.empty) }
        return .success(metadata)
    }
}

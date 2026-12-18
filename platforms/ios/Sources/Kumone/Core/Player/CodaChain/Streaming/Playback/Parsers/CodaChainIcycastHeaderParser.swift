// CodaChain port for Cyanic — adapted from Coda 0.1.7 (commit 1e8deb6).
// Source: Sources/Coda/Core/Player/Streaming/Playback/Parsers/IcycastHeaderParser.swift
// Port notes: top-level types renamed with the CodaChain prefix so the new
// chain coexists with Cyanic's existing player until integration removes it.
// Original attribution below is preserved verbatim.
//
//
//  CodaChainIcycastHeaderParser.swift
//  AudioStreaming
//
//  Created by Dimitrios C on 14/02/2021.
//  Copyright © 2021 Decimal. All rights reserved.
//

import Foundation

struct CodaChainIcycastHeaderParser: CodaChainParser {
    func parse(input: Data) -> CodaChainHTTPHeaderParserOutput? {
        guard let icecastValue = String(data: input, encoding: .utf8) else {
            return nil
        }
        let headers = icecastValue.components(separatedBy: CharacterSet(charactersIn: "\r\n"))
        var result = [String: String]()
        for header in headers where !header.isEmpty {
            let values = header.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: true)
            if let key = values.first, let value = values.last {
                result[String(key)] = String(value)
            }
        }
        let metadataStep = Int(result[CodaChainIcyHeaderField.icyMetaint] ?? "") ?? 0
        let contentType = result[CodaChainHeaderField.contentType.lowercased()] ?? "audio/mpeg"
        let typeId = codaChainAudioFileType(mimeType: contentType)

        return CodaChainHTTPHeaderParserOutput(
            fileLength: 0,
            typeId: typeId,
            metadataStep: metadataStep,
            seekable: false
        )
    }
}

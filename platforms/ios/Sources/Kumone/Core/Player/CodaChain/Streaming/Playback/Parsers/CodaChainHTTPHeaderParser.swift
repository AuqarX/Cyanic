// CodaChain port for Cyanic — adapted from Coda 0.1.7 (commit 1e8deb6).
// Source: Sources/Coda/Core/Player/Streaming/Playback/Parsers/HTTPHeaderParser.swift
// Port notes: top-level types renamed with the CodaChain prefix so the new
// chain coexists with Cyanic's existing player until integration removes it.
// Original attribution below is preserved verbatim.
//
//
//  Created by Dimitrios Chatzieleftheriou on 28/05/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//

import AudioToolbox.AudioFile
import Foundation

enum CodaChainHeaderField {
    public static let acceptRanges = "Accept-Ranges"
    public static let contentLength = "Content-Length"
    public static let contentType = "Content-Type"
    public static let contentRange = "Content-Range"
}

enum CodaChainIcyHeaderField {
    public static let icyMetaint = "icy-metaint"
}

struct CodaChainHTTPHeaderParserOutput {
    let fileLength: Int
    let typeId: AudioFileTypeID
    // Metadata Support
    let metadataStep: Int
    let seekable: Bool

    var isMp4: Bool {
        (typeId == kAudioFileMPEG4Type || typeId == kAudioFileM4AType)
    }
}

protocol CodaChainHTTPHeaderParsing: CodaChainParser {
    /// Returns the value for the given field of the headers in the given `HTTPURLResponse`
    ///
    /// - Parameters:
    ///   - field: The header field to be searched
    ///   - response: The `HTTPURLResponse` for the header
    /// - Returns: A `String` if the field exists in the headers otherwise `nil`
    func value(forHTTPHeaderField field: String, in response: HTTPURLResponse) -> String?
}

struct CodaChainHTTPHeaderParser: CodaChainHTTPHeaderParsing {
    typealias Input = HTTPURLResponse
    typealias Output = CodaChainHTTPHeaderParserOutput?

    func parse(input: HTTPURLResponse) -> CodaChainHTTPHeaderParserOutput? {
        guard let headers = input.allHeaderFields as? [String: String], headers.count > 2 else { return nil }

        var typeId: UInt32 = 0
        if let contentType = input.mimeType {
            typeId = codaChainAudioFileType(mimeType: contentType)
        }

        var fileLength = 0
        if input.statusCode == 200 {
            let contentLength = value(forHTTPHeaderField: CodaChainHeaderField.contentLength, in: input)
            if let contentLength = contentLength, let length = Int(contentLength) {
                fileLength = length
            }
        } else if input.statusCode == 206 {
            if let contentLength = value(forHTTPHeaderField: CodaChainHeaderField.contentRange, in: input) {
                let components = contentLength.components(separatedBy: "/")
                if components.count == 2 {
                    if let last = components.last, let length = Int(last) {
                        fileLength = length
                    }
                }
            }
        }

        var metadataStep = 0
        if let icyMetaint = value(forHTTPHeaderField: CodaChainIcyHeaderField.icyMetaint, in: input),
           let intValue = Int(icyMetaint)
        {
            metadataStep = intValue
        }

        return CodaChainHTTPHeaderParserOutput(
            fileLength: fileLength,
            typeId: typeId,
            metadataStep: metadataStep,
            seekable: input.statusCode == 206
        )
    }
}

extension CodaChainParser where Self: CodaChainHTTPHeaderParsing {
    func value(forHTTPHeaderField field: String, in response: HTTPURLResponse) -> String? {
        if #available(iOS 13.0, *) {
            return response.value(forHTTPHeaderField: field)
        } else {
            if let fields = response.allHeaderFields as? [String: String] {
                return valueForCaseInsensitiveKey(field, fields: fields)
            } else {
                return nil
            }
        }
    }

    private func valueForCaseInsensitiveKey(_ key: String, fields: [String: String]) -> String? {
        let keyToBeFound = key.lowercased()
        for (key, value) in fields where key.lowercased() == keyToBeFound {
            return value
        }
        return nil
    }
}

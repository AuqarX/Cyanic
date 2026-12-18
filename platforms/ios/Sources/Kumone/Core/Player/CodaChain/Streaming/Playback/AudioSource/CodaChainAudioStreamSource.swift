// CodaChain port for Cyanic — adapted from Coda 0.1.7 (commit 1e8deb6).
// Source: Sources/Coda/Core/Player/Streaming/Playback/Audio Source/AudioStreamSource.swift
// Port notes: top-level types renamed with the CodaChain prefix so the new
// chain coexists with Cyanic's existing player until integration removes it.
// Original attribution below is preserved verbatim.
//
//
//  Created by Dimitrios Chatzieleftheriou on 27/05/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//

import AudioToolbox
import Foundation

public protocol CodaChainAudioStreamSourceDelegate: AnyObject {
    /// Indicates that there's data available
    func dataAvailable(source: CodaChainCoreAudioStreamSource, data: Data)
    /// Indicates an error occurred
    func errorOccurred(source: CodaChainCoreAudioStreamSource, error: Error)
    /// Indicates end of file has occurred
    func endOfFileOccurred(source: CodaChainCoreAudioStreamSource)
    /// Indicates metadata read from stream
    func metadataReceived(data: [String: String])
}

public protocol CodaChainCoreAudioStreamSource: AnyObject {
    /// An `Int` that represents the position of the audio
    var position: Int { get }
    /// The length of the audio in bytes
    var length: Int { get }

    /// An `CodaChainAudioStreamSourceDelegate` object to listen for events from the source
    var delegate: CodaChainAudioStreamSourceDelegate? { get set }

    /// Closes the underlying stream
    func close()

    /// Suspends the underlying stream
    func suspend()

    /// Resumes the underlying stream
    func resume()

    /// Seeks the stream at the specified offset
    func seek(at offset: Int)

    /// The file type, eg `mp3`, `aac`
    var audioFileHint: AudioFileTypeID { get }

    /// The `DispatchQueue` network object will receive data
    var underlyingQueue: DispatchQueue { get }
}

protocol CodaChainAudioStreamSource: CodaChainCoreAudioStreamSource {
    /// A `CodaChainMetadataStreamSource` object that handles the metadata parsing
    var metadataStreamProcessor: CodaChainMetadataStreamSource { get }
}

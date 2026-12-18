// CodaChain port for Cyanic — adapted from Coda 0.1.7 (commit 1e8deb6).
// Source: Sources/Coda/Core/Player/Streaming/Playback/Helpers/AudioFileType.swift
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

/// mapping from mime types to `AudioFileTypeID`
let codaChainFileTypesFromMimeType: [String: AudioFileTypeID] =
    [
        "audio/mp3": kAudioFileMP3Type,
        "audio/mpg": kAudioFileMP3Type,
        "audio/mpeg": kAudioFileMP3Type,
        "audio/wav": kAudioFileWAVEType,
        "audio/x-wav": kAudioFileWAVEType,
        "audio/vnd.wav": kAudioFileWAVEType,
        "audio/aifc": kAudioFileAIFCType,
        "audio/aiff": kAudioFileAIFFType,
        "audio/x-m4a": kAudioFileM4AType,
        "audio/x-mp4": kAudioFileMPEG4Type,
        "audio/m4a": kAudioFileM4AType,
        "audio/mp4": kAudioFileMPEG4Type,
        "video/mp4": kAudioFileMPEG4Type,
        "audio/caf": kAudioFileCAFType,
        "audio/x-caf": kAudioFileCAFType,
        "audio/aac": kAudioFileAAC_ADTSType,
        "audio/aacp": kAudioFileAAC_ADTSType,
        "audio/ac3": kAudioFileAC3Type,
        "audio/3gp": kAudioFile3GPType,
        "video/3gp": kAudioFile3GPType,
        "audio/3gpp": kAudioFile3GPType,
        "video/3gpp": kAudioFile3GPType,
        "audio/3gp2": kAudioFile3GP2Type,
        "video/3gp2": kAudioFile3GP2Type,
        "audio/flac": kAudioFileFLACType,
        "audio/x-flac": kAudioFileFLACType,
        "audio/x-mpeg": kAudioFileMP3Type,
        "audio/x-mp3": kAudioFileMP3Type,
        "audio/x-aac": kAudioFileAAC_ADTSType,
        "audio/ogg": codaChainOggFileType,
        "application/ogg": codaChainOggFileType,
    ]

/// Method that converts mime type to AudioFileTypeID
/// - parameter mimeType: A `String` of the type to be converted, eg `audio/mp3`
/// - returns: `AudioFileTypeID` or 0 if not found
func codaChainAudioFileType(mimeType: String) -> AudioFileTypeID {
    guard let fileType = codaChainFileTypesFromMimeType[mimeType] else { return 0 }
    return fileType
}

/// Ogg ('Oggf'): the system reads it, but the SDK names no constant for it.
let codaChainOggFileType: AudioFileTypeID = 0x4F67_6766

/// mapping from file extension to `AudioFileTypeID`
let codaChainFileTypesFromFileExtension: [String: AudioFileTypeID] =
    [
        "mp3": kAudioFileMP3Type,
        "wav": kAudioFileWAVEType,
        "aifc": kAudioFileAIFCType,
        "aiff": kAudioFileAIFFType,
        "m4a": kAudioFileM4AType,
        "mp4": kAudioFileMPEG4Type,
        "caf": kAudioFileCAFType,
        "aac": kAudioFileAAC_ADTSType,
        "ac3": kAudioFileAC3Type,
        "3gp": kAudioFile3GPType,
        "flac": kAudioFileFLACType,
        "ogg": codaChainOggFileType,
        "oga": codaChainOggFileType,
        "opus": codaChainOggFileType,
    ]

func codaChainAudioFileType(fileExtension: String) -> AudioFileTypeID {
    guard let fileType = codaChainFileTypesFromFileExtension[fileExtension] else { return 0 }
    return fileType
}

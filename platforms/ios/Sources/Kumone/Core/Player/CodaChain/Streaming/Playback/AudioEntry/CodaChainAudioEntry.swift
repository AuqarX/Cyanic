// CodaChain port for Cyanic — adapted from Coda 0.1.7 (commit 1e8deb6).
// Source: Sources/Coda/Core/Player/Streaming/Playback/Audio Entry/AudioEntry.swift
// Port notes: top-level types renamed with the CodaChain prefix so the new
// chain coexists with Cyanic's existing player until integration removes it.
// Original attribution below is preserved verbatim.
//
//
//  Created by Dimitrios Chatzieleftheriou on 27/05/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//

import AudioToolbox
import AVFoundation

public struct CodaChainAudioEntryId: Equatable {
    var unique = UUID()
    public var id: String
}

class CodaChainAudioEntry {
    private let estimationMinPackets = 2
    private let estimationMinPacketsPreferred = 64

    let lock = CodaChainUnfairLock()

    weak var delegate: CodaChainAudioStreamSourceDelegate?

    let id: CodaChainAudioEntryId

    /// The sample rate from the `audioStreamFormat`
    var sampleRate: Float

    /// The type read from the stream's first bytes, which outranks the
    /// server's Content-Type and the address's extension.
    var sniffedFileHint: AudioFileTypeID?

    var audioFileHint: AudioFileTypeID {
        sniffedFileHint ?? source.audioFileHint
    }

    var length: Int {
        source.length
    }

    var progress: Double {
        lock.lock(); defer { lock.unlock() }
        return seekTime + (Double(framesState.played) / outputAudioFormat.sampleRate)
    }

    var framesPlayed: Int {
        lock.lock(); defer { lock.unlock() }
        return framesState.played
    }

    var audioStreamFormat = AudioStreamBasicDescription()

    /// Hold the seek time, if a seek was requested
    var seekTime: Double

    private(set) var seekRequest: CodaChainSeekRequest
    private(set) var audioStreamState: CodaChainAudioStreamState
    private(set) var framesState: CodaChainEntryFramesState
    private(set) var processedPacketsState: CodaChainProcessedPacketsState

    var packetDuration: Double

    private var averagePacketByteSize: Double {
        let packets = processedPacketsState
        guard !packets.isEmpty else { return 0 }
        return Double(packets.sizeTotal / packets.count)
    }

    private let source: CodaChainCoreAudioStreamSource
    private let outputAudioFormat: AVAudioFormat

    init(source: CodaChainCoreAudioStreamSource, entryId: CodaChainAudioEntryId, outputAudioFormat: AVAudioFormat) {
        self.source = source
        self.outputAudioFormat = outputAudioFormat
        id = entryId

        seekTime = 0.0
        seekRequest = CodaChainSeekRequest()
        processedPacketsState = CodaChainProcessedPacketsState()
        framesState = CodaChainEntryFramesState()
        audioStreamState = CodaChainAudioStreamState()
        sampleRate = 0
        packetDuration = 0
    }

    func close() {
        source.delegate = nil
        source.close()
    }

    func suspend() {
        source.suspend()
    }

    func resume() {
        source.resume()
    }

    func seek(at offset: Int) {
        seekTableLock.withLock {
            // The table is read only from bytes that arrive in order from byte 0.
            if seekTableCollector.isCollecting {
                if offset == 0 { seekTableCollector = CodaChainFLACSeekTableCollector() } else { seekTableCollector.abandon() }
            }
        }
        source.delegate = self
        source.seek(at: offset)
    }

    /// Separate from `lock` so FLAC header parsing on `sourceQueue` never contends
    /// with the CoreAudio real-time render thread.
    private let seekTableLock = CodaChainUnfairLock()
    /// The FLAC seek table read from the start of this entry's stream.
    private var seekTableCollector = CodaChainFLACSeekTableCollector()

    var flacSeekTable: CodaChainFLACSeekTable? {
        seekTableLock.withLock { seekTableCollector.table }
    }

    /// Bytes just delivered by the source, in order.
    func noteStreamBytes(_ data: Data) {
        guard audioFileHint == kAudioFileFLACType else { return }
        seekTableLock.withLock {
            if seekTableCollector.isCollecting { seekTableCollector.append(data) }
        }
    }

    func reset() {
        lock.lock(); defer { lock.unlock() }
        framesState.played = 0
        framesState.queued = 0
        framesState.lastFrameQueued = -1
    }

    func has(same source: CodaChainCoreAudioStreamSource) -> Bool {
        source === self.source
    }

    func calculatedBitrate() -> Double {
        lock.lock(); defer { lock.unlock() }
        let packets = processedPacketsState
        if packetDuration > 0 {
            let packetsCount = packets.count
            if packetsCount > estimationMinPacketsPreferred ||
                (audioStreamFormat.mBytesPerFrame == 0 && packetsCount > estimationMinPackets)
            {
                return averagePacketByteSize / packetDuration * 8
            }
        }
        return (Double(audioStreamFormat.mBytesPerFrame) * audioStreamFormat.mSampleRate) * 8
    }

    func progressInFrames() -> Float {
        lock.lock(); defer { lock.unlock() }
        return (Float(seekTime) * Float(audioStreamFormat.mSampleRate)) + Float(framesState.played)
    }

    func duration(allowEstimate: Bool = true) -> Double {
        lock.lock()
        guard sampleRate > 0 else {
            lock.unlock()
            return 0
        }

        if let table = audioStreamState.packetTableInfo, table.mNumberValidFrames > 0 {
            let duration = Double(table.mNumberValidFrames) / audioStreamFormat.mSampleRate
            lock.unlock()
            return duration
        }
        if let audioDataPacketOffset = audioStreamState.dataPacketOffset {
            let framesPerPacket = UInt64(audioStreamFormat.mFramesPerPacket)
            if audioDataPacketOffset > 0, framesPerPacket > 0 {
                let duration = Double(audioDataPacketOffset * framesPerPacket) / audioStreamFormat.mSampleRate
                lock.unlock()
                return duration
            }
        }
        lock.unlock()
        guard allowEstimate else { return 0 }
        let calculatedBitrate = self.calculatedBitrate()
        if calculatedBitrate < 1.0 || source.length == 0 {
            return 0
        }
        return Double(audioDataLengthBytes()) / (calculatedBitrate / 8)
    }

    func audioDataLengthBytes() -> UInt {
        if let byteCount = audioStreamState.dataByteCount {
            return UInt(byteCount)
        }
        guard source.length > 0 else { return 0 }
        return UInt(source.length) - UInt(audioStreamState.dataOffset)
    }
}

extension CodaChainAudioEntry: CodaChainAudioStreamSourceDelegate {
    func dataAvailable(source: CodaChainCoreAudioStreamSource, data: Data) {
        delegate?.dataAvailable(source: source, data: data)
    }

    func errorOccurred(source: CodaChainCoreAudioStreamSource, error: Error) {
        delegate?.errorOccurred(source: source, error: error)
    }

    func endOfFileOccurred(source: CodaChainCoreAudioStreamSource) {
        delegate?.endOfFileOccurred(source: source)
    }

    func metadataReceived(data: [String: String]) {
        delegate?.metadataReceived(data: data)
    }
}

extension CodaChainAudioEntry: Equatable {
    public static func == (lhs: CodaChainAudioEntry, rhs: CodaChainAudioEntry) -> Bool {
        lhs.id == rhs.id
    }
}

extension CodaChainAudioEntry: CustomDebugStringConvertible {
    public var debugDescription: String {
        "[CodaChainAudioEntry: \(id)]"
    }
}

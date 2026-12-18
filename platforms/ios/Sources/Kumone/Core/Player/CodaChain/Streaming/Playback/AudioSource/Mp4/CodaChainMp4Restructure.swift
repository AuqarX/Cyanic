// CodaChain port for Cyanic — adapted from Coda 0.1.7 (commit 1e8deb6).
// Source: Sources/Coda/Core/Player/Streaming/Playback/Audio Source/Mp4/Mp4Restructure.swift
// Port notes: top-level types renamed with the CodaChain prefix so the new
// chain coexists with Cyanic's existing player until integration removes it.
// Original attribution below is preserved verbatim.
//
//
//  Created by Dimitrios Chatzieleftheriou on 20/03/2024.
//  Copyright © 2020 Decimal. All rights reserved.
//

import Foundation

struct CodaChainMP4Atom: Equatable, CustomDebugStringConvertible {
    let type: Int
    let size: Int
    let offset: Int
    var data: Data?

    var isFreeSpaceAtom: Bool {
        type == CodaChainAtoms.free || type == CodaChainAtoms.skip || type == CodaChainAtoms.wide
    }

    var debugDescription: String {
        "[Atom][size: \(size))][type: \(CodaChainAtoms.integerToFourCC(type) ?? "")][offset: \(offset)]"
    }
}

struct CodaChainMp4OptimizeInfo: Equatable {
    let moovOffset: Int
    let moovSize: Int
}

/// These are some atoms, helpful for audio mp4
enum CodaChainAtoms {
    static var ftyp: Int { fourCcToInt("ftyp") }
    static var moov: Int { fourCcToInt("moov") }
    static var mdat: Int { fourCcToInt("mdat") }
    static var free: Int { fourCcToInt("free") }
    static var skip: Int { fourCcToInt("skip") }
    static var wide: Int { fourCcToInt("wide") }

    static var cmov: Int { fourCcToInt("cmov") }
    static var stco: Int { fourCcToInt("stco") }
    static var co64: Int { fourCcToInt("c064") }

    static var atomPreampleSize: Int = 8

    static func fourCcToInt(_ fourCc: String) -> Int {
        let data = fourCc.data(using: .ascii)!
        return Int(bigEndian: Int(codaChainData: data))
    }

    static func integerToFourCC(_ value: Int) -> String? {
        guard value >= 0, value <= 0xFFFF_FFFF else {
            return nil // Integer value out of range
        }

        var bytes: [UInt8] = []
        bytes.append(UInt8((value >> 24) & 0xFF))
        bytes.append(UInt8((value >> 16) & 0xFF))
        bytes.append(UInt8((value >> 8) & 0xFF))
        bytes.append(UInt8(value & 0xFF))

        let data = Data(bytes)
        return String(data: data, encoding: .ascii)
    }
}

enum CodaChainMp4RestructureError: Error {
    case unableToRestructureData
    case missingMoovData
    case invalidMoovAtom
    case invalidAtomSize
    case invalidAtomType
    case invalidOffset
    case missingMdatAtom
    case missingMoovAtom
    case compressedAtomNotSupported
    case nonOptimizedMp4AndServerCannotSeek
    case networkError(Error)
}

final class CodaChainMp4Restructure {

    private var atomOffset: Int = 0
    private var atoms: [CodaChainMP4Atom] = []
    private var ftyp: CodaChainMP4Atom?
    private var foundMoov = false
    private var foundMdat = false

    private(set) var dataOptimized: Bool = false

    private var moovAtomSize: Int = 0

    func clear() {
        atomOffset = 0
        atoms = []
        ftyp = nil
        foundMdat = false
        foundMoov = false
    }

    /// Adjust the seekOffset of subtracting the moovAtomSize
    /// - Parameter offset: A byte offset
    /// - Returns: An adjusted byte offset
    func seekAdjusted(offset: Int) -> Int {
        offset - moovAtomSize
    }

    func restructureMoov(data: Data) throws -> (initialData: Data, mdatOffset: Int) {
        let (atomData, moovSize) = try doRestructureMoov(data: data)
        moovAtomSize = moovSize
        guard let mdatIndex = atoms.firstIndex(where: { $0.type == CodaChainAtoms.mdat }) else {
            throw CodaChainMp4RestructureError.missingMdatAtom
        }
        let mdatAtom = atoms[mdatIndex]
        let atoms = Array(atoms[..<mdatIndex])
        let dataOfAtomsBefore = atoms.filter { $0.data != nil }.compactMap(\.data)
        let accumulatedInitialData = dataOfAtomsBefore.reduce(into: Data()) { partialResult, data in
            partialResult.append(data)
        }
        let initialData = accumulatedInitialData + atomData
        let mdatOffset: Int
        if let ftyp = ftyp {
            mdatOffset = ftyp.offset + ftyp.size
        } else {
            let freeSpaceAtoms = atoms.filter(\.isFreeSpaceAtom)
            let freeSpaceSize = freeSpaceAtoms.reduce(into: 0) { partialResult, atom in
                partialResult += atom.size
            }
            mdatOffset = mdatAtom.offset - freeSpaceSize
        }
        dataOptimized = true
        return (initialData, mdatOffset)
    }

    /// Returns `nil` if the data is optimized otherwise `CodaChainMp4OptimizeInfo`
    func checkIsOptimized(data: Data) throws -> CodaChainMp4OptimizeInfo? {
        while atomOffset < UInt64(data.count) {
            var atomSize = try Int(getInteger(data: data, offset: atomOffset) as UInt32)
            let atomType = try Int(getInteger(data: data, offset: atomOffset + 4) as UInt32)
            switch atomType {
            case CodaChainAtoms.ftyp:
                let ftypData = data[Int(atomOffset) ..< atomSize]
                let ftyp = CodaChainMP4Atom(type: atomType, size: atomSize, offset: atomOffset, data: ftypData)
                self.ftyp = ftyp
                atoms.append(ftyp)
            case CodaChainAtoms.mdat:
                // ref: https://developer.apple.com/documentation/quicktime-file-format/movie_data_atom
                // This atom can be quite large, and may exceed 2^32 bytes, in which case the size field will be set to 1, 
                // and the header will contain a 64-bit extended size field.
                if atomSize == 1 {
                    atomSize = Int(try getInteger(data: data, offset: atomOffset + 8) as UInt64)
                }
                let mdat = CodaChainMP4Atom(type: atomType, size: atomSize, offset: atomOffset)
                atoms.append(mdat)
                foundMdat = true
            case CodaChainAtoms.moov:
                let moov = CodaChainMP4Atom(type: atomType, size: atomSize, offset: atomOffset)
                atoms.append(moov)
                foundMoov = true
            default:
                let atom = CodaChainMP4Atom(type: atomType, size: atomSize, offset: atomOffset)
                atoms.append(atom)
            }
            if ftyp != nil {
                if foundMoov && !foundMdat {
                    CodaChainStreamingLogger.debug("🕵️ detected an optimized mp4", category: .generic)
                    return nil
                } else if !foundMoov && foundMdat {
                    CodaChainStreamingLogger.debug("🕵️ detected an non-optimized mp4", category: .generic)
                    let possibleMoovOffset = Int(atomOffset) + atomSize
                    return CodaChainMp4OptimizeInfo(moovOffset: possibleMoovOffset, moovSize: atomSize)
                }
            }
            atomOffset += atomSize
        }
        return nil
    }

    /// logic taken from qt-faststart.c over at ffmpeg
    /// https://github.com/FFmpeg/FFmpeg/blob/b47b2c5b912558b639c8542993e1256f9c69e675/tools/qt-faststart.c
    private func doRestructureMoov(data: Data) throws -> (Data, Int) {
        var moovAtomSize: Int = 0
        var moovAtomType: Int = 0
        var originalData = CodaChainByteBuffer(codaChainData: data)
        var offset: Int = 0
        // do search for moov within the new data
        while offset < originalData.length {
            moovAtomSize = Int(try originalData.getInteger() as UInt32)
            moovAtomType = Int(try originalData.getInteger() as UInt32)

            if moovAtomType == CodaChainAtoms.moov {
                break
            }
            offset += moovAtomSize
        }

        // error if we couldn't find an moov type
        guard moovAtomType == CodaChainAtoms.moov else {
            throw CodaChainMp4RestructureError.missingMoovAtom
        }

        originalData.offset = offset
        var moovAtom = CodaChainByteBuffer(size: moovAtomSize)
        let slicedData: Data = try originalData.readBytes(moovAtom.length)
        moovAtom.writeBytes(slicedData)
        moovAtom.rewind()

        if try Int(moovAtom.getInteger(12) as UInt32) == CodaChainAtoms.cmov {
            CodaChainStreamingLogger.debug("Compressed moov atom not supported", category: .generic)
            throw CodaChainMp4RestructureError.compressedAtomNotSupported
        }

        var atomType: Int
        var atomSize: Int

        // crawl through the atom and restructure offsets
        while moovAtom.bytesAvailable >= 8 {
            let atomHead = moovAtom.offset
            atomType = try Int(moovAtom.getInteger(atomHead + 4) as UInt32)

            if !(atomType == CodaChainAtoms.stco || atomType == CodaChainAtoms.co64) {
                moovAtom.offset += 1
                continue
            }

            atomSize = try Int(moovAtom.getInteger(atomHead) as UInt32)
            if atomSize > moovAtom.bytesAvailable {
                CodaChainStreamingLogger.debug("aborting due to a bad size on an atom", category: .generic)
                throw CodaChainMp4RestructureError.unableToRestructureData
            }
            // we need to skip the offset by `12` which come from the bytes of [size/4][type/4][version/1][flags/3]
            // more info https://developer.apple.com/documentation/quicktime-file-format/chunk_offset_atom
            moovAtom.offset = atomHead + 12
            if moovAtom.bytesAvailable < 4 {
                CodaChainStreamingLogger.debug("aborting due to a malformed atom", category: .generic)
                throw CodaChainMp4RestructureError.unableToRestructureData
            }

            // the next integer determines the `Number of entries`
            // https://developer.apple.com/documentation/quicktime-file-format/chunk_offset_atom/number_of_entries
            let numberOfOffsetEntries = try Int(moovAtom.getInteger() as UInt32)
            if atomType == CodaChainAtoms.stco {
                CodaChainStreamingLogger.debug("🏗️ patching stco atom...", category: .generic)
                if moovAtom.bytesAvailable < numberOfOffsetEntries * 4 {
                    CodaChainStreamingLogger.debug("aborting due to bad atom..", category: .generic)
                    throw CodaChainMp4RestructureError.unableToRestructureData
                }

                for _ in 0 ..< numberOfOffsetEntries {
                    let currentOffset = try Int(moovAtom.getInteger(moovAtom.offset) as UInt32)
                    // adjust the offset by adding the size of moov atom
                    let adjustOffset = currentOffset + moovAtomSize

                    if currentOffset < 0, adjustOffset >= 0 {
                        throw CodaChainMp4RestructureError.unableToRestructureData
                    }
                    moovAtom.put(UInt32(adjustOffset).bigEndian)
                }
            } else if atomType == CodaChainAtoms.co64 {
                CodaChainStreamingLogger.debug("🏗️ patching co64 atom...", category: .generic)
                if moovAtom.bytesAvailable < numberOfOffsetEntries * 8 {
                    CodaChainStreamingLogger.debug("aborting due to bad atom..", category: .generic)
                    throw CodaChainMp4RestructureError.unableToRestructureData
                }
                for _ in 0 ..< numberOfOffsetEntries {
                    let currentOffset: Int = try moovAtom.getInteger(moovAtom.offset)
                    // adjust the offset by adding the size of moov atom
                    moovAtom.put(currentOffset + moovAtomSize)
                }
            }
        }
        return (moovAtom.storage, moovAtomSize)
    }

    func getInteger<T: FixedWidthInteger>(data: Data, offset: Int) throws -> T {
        let sizeOfInteger = MemoryLayout<T>.size
        guard sizeOfInteger <= data.count else {
            throw CodaChainByteBuffer.Error.eof
        }
        let _offset = offset + sizeOfInteger
        return T(codaChainData: data[_offset - sizeOfInteger ..< _offset]).bigEndian
    }
}

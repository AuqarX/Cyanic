// CodaChain port for Cyanic — adapted from Coda 0.1.7 (commit 1e8deb6).
// Source: Sources/Coda/Core/Player/ByteRangePlanner.swift
// Port notes: top-level types renamed with the CodaChain prefix so the new
// chain coexists with Cyanic's existing player until integration removes it.
// Original attribution below is preserved verbatim.
//
import Foundation

struct CodaChainByteRangePlanner {
    private var cachedRanges: [Range<Int64>] = []

    init() {}

    mutating func recordCached(_ range: Range<Int64>) {
        cachedRanges = mergedRanges(cachedRanges + [range])
    }

    func isComplete(contentLength: Int64) -> Bool {
        cachedRanges.count == 1
            && cachedRanges[0].lowerBound == 0
            && cachedRanges[0].upperBound == contentLength
    }

    private func mergedRanges(_ ranges: [Range<Int64>]) -> [Range<Int64>] {
        var mergedRanges: [Range<Int64>] = []
        for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) where !range.isEmpty {
            guard let lastRange = mergedRanges.last else {
                mergedRanges.append(range)
                continue
            }
            if range.lowerBound <= lastRange.upperBound {
                mergedRanges[mergedRanges.count - 1] = lastRange.lowerBound..<max(lastRange.upperBound, range.upperBound)
            } else {
                mergedRanges.append(range)
            }
        }
        return mergedRanges
    }
}


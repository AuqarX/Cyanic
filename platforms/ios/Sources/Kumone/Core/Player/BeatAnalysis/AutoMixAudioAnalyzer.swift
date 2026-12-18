// Ported from MeloX/Core/Playback/AutoMix/AutoMixAudioAnalyzer.swift
// (GPL-3.0-only; see ThirdPartyNotices/MeloX.md) with Cyanic adaptations:
// AutoMixAnalysisRequest carries songKey/sourceURL instead of MeloX's
// songID/PlaybackSource, caches key on songKey, the staging directory
// prefix is Cyanic's own, and model loading resolves the SwiftPM-bundled
// BeatNetBDA.mlpackage (compiling and caching it on first use). BeatNet
// model attribution: BeatNet-NOTICE.md beside BeatNetBDA.mlpackage.
@preconcurrency import AVFoundation
import CoreML
import Foundation

nonisolated struct AutoMixAnalysisRequest: Sendable {
    let songKey: String
    let sourceURL: URL
    let duration: TimeInterval
    let isDownloaded: Bool
}

nonisolated struct AutoMixSpectralProfile: Sendable {
    let low: Float
    let mid: Float
    let high: Float
}

/// Krumhansl–Schmuckler key estimate over a chroma
/// window (AutoMix B tier). Tonic is a pitch class
/// (0 = C … 11 = B); confidence is the winning profile
/// correlation clamped to 0...1.
nonisolated struct AutoMixKeyEstimate: Sendable, Equatable {
    let tonic: Int
    let isMinor: Bool
    let confidence: Double
}

nonisolated struct AutoMixTrackAnalysis: Sendable {
    let bpm: Double
    let confidence: Double
    let beats: [TimeInterval]
    let downbeats: [TimeInterval]
    let regionStart: TimeInterval
    let normalizedEnergy: [Float]
    let loudnessDecibels: [Float]
    let lowFrequencyRatios: [Float]
    let midFrequencyRatios: [Float]
    let highFrequencyRatios: [Float]
    let spectralNovelty: [Float]
    let modelBeatActivations: [Float]
    let modelDownbeatActivations: [Float]
    let featureStatistics: BeatNetFeatureStatistics
    let finalAllZeroSegmentCount: Int
    let analyzedSegmentCount: Int
    /// 5 fps chroma, frame-major (frames * 12, C first),
    /// aligned to regionStart at 5 frames per second.
    let chroma: [Float]
    /// Key of the opening window (transition-in side).
    let headKey: AutoMixKeyEstimate?
    /// Key of the closing window (transition-out side).
    let tailKey: AutoMixKeyEstimate?
    /// Phrase boundaries: novelty peaks snapped to
    /// downbeats, absolute media times.
    let phraseBoundaries: [TimeInterval]
    /// First/last audible media times (loudness above
    /// the silence gate); equal when nothing is audible.
    let effectiveStartSeconds: TimeInterval
    let effectiveEndSeconds: TimeInterval
    /// Gated energy-mean loudness over audible frames
    /// (dBFS proxy for integrated loudness); -120 when
    /// nothing is audible.
    let integratedLoudnessDB: Double

    func energy(at absoluteTime: TimeInterval) -> Float {
        value(
            in: normalizedEnergy,
            at: absoluteTime
        )
    }

    func loudness(
        at absoluteTime: TimeInterval
    ) -> Float {
        value(
            in: loudnessDecibels,
            at: absoluteTime,
            fallback: -120
        )
    }

    func spectralProfile(
        at absoluteTime: TimeInterval
    ) -> AutoMixSpectralProfile {
        AutoMixSpectralProfile(
            low:
                value(
                    in: lowFrequencyRatios,
                    at: absoluteTime
                ),
            mid:
                value(
                    in: midFrequencyRatios,
                    at: absoluteTime
                ),
            high:
                value(
                    in: highFrequencyRatios,
                    at: absoluteTime
                )
        )
    }

    func novelty(
        at absoluteTime: TimeInterval
    ) -> Float {
        value(
            in: spectralNovelty,
            at: absoluteTime
        )
    }

    func beatActivation(
        at absoluteTime: TimeInterval
    ) -> Float {
        value(
            in: modelBeatActivations,
            at: absoluteTime
        )
    }

    func downbeatActivation(
        at absoluteTime: TimeInterval
    ) -> Float {
        value(
            in: modelDownbeatActivations,
            at: absoluteTime
        )
    }

    private func value(
        in values: [Float],
        at absoluteTime: TimeInterval,
        fallback: Float = 0
    ) -> Float {
        let relativeTime = absoluteTime - regionStart
        let frame = Int(
            (relativeTime * 50).rounded()
        )
        guard values.indices.contains(frame) else {
            return fallback
        }
        return values[frame]
    }
}

/// B-tier post-processing over merged 50 fps analysis
/// arrays: key estimation, phrase boundaries, audible
/// extent, and gated integrated loudness. Pure and
/// deterministic; runs once per analysis, never on the
/// transition trigger path.
nonisolated enum AutoMixPostProcess {
    /// Frames below this loudness count as silence for
    /// the audible-extent and loudness gates.
    static let silenceGateDB: Float = -55

    struct Result: Sendable {
        let headKey: AutoMixKeyEstimate?
        let tailKey: AutoMixKeyEstimate?
        let phraseBoundaries: [TimeInterval]
        let effectiveStartSeconds: TimeInterval
        let effectiveEndSeconds: TimeInterval
        let integratedLoudnessDB: Double
    }

    /// Downsamples 50 fps chroma (frameCount * 12) to
    /// 5 fps by averaging groups of 10 frames.
    static func downsampleChroma(_ chroma50: [Float]) -> [Float] {
        let frames50 = chroma50.count / 12
        guard frames50 > 0 else { return [] }
        let frames5 = (frames50 + 9) / 10
        var out = [Float](repeating: 0, count: frames5 * 12)
        for frame5 in 0..<frames5 {
            let first = frame5 * 10
            let last = min(first + 10, frames50)
            guard last > first else { continue }
            for frame in first..<last {
                for pitchClass in 0..<12 {
                    out[frame5 * 12 + pitchClass] +=
                        chroma50[frame * 12 + pitchClass]
                }
            }
            let divisor = Float(last - first)
            for pitchClass in 0..<12 {
                out[frame5 * 12 + pitchClass] /= divisor
            }
        }
        return out
    }

    static func process(
        chroma5: [Float],
        loudnessDecibels: [Float],
        spectralNovelty: [Float],
        downbeats: [TimeInterval],
        regionStart: TimeInterval,
        durationSeconds: TimeInterval
    ) -> Result {
        let extent = audibleExtent(
            loudnessDecibels: loudnessDecibels,
            regionStart: regionStart,
            durationSeconds: durationSeconds)
        return Result(
            headKey: keyEstimate(
                chroma5: chroma5, fromSecond: 0,
                toSecond: min(30, durationSeconds)),
            tailKey: keyEstimate(
                chroma5: chroma5,
                fromSecond: max(durationSeconds - 30, 0),
                toSecond: durationSeconds),
            phraseBoundaries: phraseBoundaries(
                spectralNovelty: spectralNovelty,
                downbeats: downbeats,
                regionStart: regionStart),
            effectiveStartSeconds: extent.start,
            effectiveEndSeconds: extent.end,
            integratedLoudnessDB: gatedLoudnessDB(
                loudnessDecibels: loudnessDecibels))
    }

    // MARK: - Key estimation (Krumhansl–Schmuckler)

    private static let majorProfile: [Double] = [
        6.35, 2.23, 3.48, 2.33, 4.38, 4.09,
        2.52, 5.19, 2.39, 3.66, 2.29, 2.88
    ]
    private static let minorProfile: [Double] = [
        6.33, 2.68, 3.52, 5.38, 2.60, 3.53,
        2.54, 4.75, 3.98, 2.69, 3.34, 3.17
    ]

    static func keyEstimate(
        chroma5: [Float],
        fromSecond: TimeInterval,
        toSecond: TimeInterval
    ) -> AutoMixKeyEstimate? {
        let frames = chroma5.count / 12
        guard frames > 0, toSecond > fromSecond else { return nil }
        let first = max(Int((fromSecond * 5).rounded()), 0)
        let last = min(Int((toSecond * 5).rounded()), frames)
        guard last > first else { return nil }
        var mean = [Double](repeating: 0, count: 12)
        var audibleFrames = 0
        for frame in first..<last {
            var sum: Float = 0
            for pitchClass in 0..<12 {
                sum += chroma5[frame * 12 + pitchClass]
            }
            guard sum > 0 else { continue }
            audibleFrames += 1
            for pitchClass in 0..<12 {
                mean[pitchClass] += Double(chroma5[frame * 12 + pitchClass])
            }
        }
        guard audibleFrames >= 10 else { return nil }
        var best: (tonic: Int, isMinor: Bool, correlation: Double)?
        for tonic in 0..<12 {
            for isMinor in [false, true] {
                let profile = isMinor ? minorProfile : majorProfile
                let rotated = (0..<12).map { mean[($0 + tonic) % 12] }
                let correlation = pearson(rotated, profile)
                if best == nil || correlation > best!.correlation {
                    best = (tonic, isMinor, correlation)
                }
            }
        }
        guard let best else { return nil }
        return AutoMixKeyEstimate(
            tonic: best.tonic,
            isMinor: best.isMinor,
            confidence: min(max(best.correlation, 0), 1))
    }

    private static func pearson(_ x: [Double], _ y: [Double]) -> Double {
        guard x.count == y.count, !x.isEmpty else { return 0 }
        let meanX = x.reduce(0, +) / Double(x.count)
        let meanY = y.reduce(0, +) / Double(y.count)
        var numerator = 0.0
        var sumX = 0.0
        var sumY = 0.0
        for index in x.indices {
            let dx = x[index] - meanX
            let dy = y[index] - meanY
            numerator += dx * dy
            sumX += dx * dx
            sumY += dy * dy
        }
        let denominator = sqrt(sumX * sumY)
        guard denominator > 0 else { return 0 }
        return numerator / denominator
    }

    // MARK: - Phrase boundaries

    /// Novelty peaks (local maxima above 60% of the
    /// track's 90th-percentile novelty, at least 4 s
    /// apart) snapped to the nearest downbeat.
    static func phraseBoundaries(
        spectralNovelty: [Float],
        downbeats: [TimeInterval],
        regionStart: TimeInterval
    ) -> [TimeInterval] {
        guard spectralNovelty.count > 100, downbeats.count > 4 else { return [] }
        let sorted = spectralNovelty.sorted()
        let percentile90 = sorted[min(Int(Double(sorted.count - 1) * 0.9), sorted.count - 1)]
        let threshold = max(percentile90 * 0.6, 0.2)
        var peaks: [TimeInterval] = []
        var lastPeakFrame = -200
        for frame in 1..<(spectralNovelty.count - 1) {
            let value = spectralNovelty[frame]
            guard value >= threshold,
                  value >= spectralNovelty[frame - 1],
                  value >= spectralNovelty[frame + 1],
                  frame - lastPeakFrame >= 200 else { continue }
            lastPeakFrame = frame
            peaks.append(regionStart + Double(frame) / 50)
        }
        let sortedDownbeats = downbeats.sorted()
        var boundaries: [TimeInterval] = []
        for peak in peaks {
            if let nearest = sortedDownbeats.min(by: { abs($0 - peak) < abs($1 - peak) }),
               abs(nearest - peak) <= 2,
               boundaries.last != nearest {
                boundaries.append(nearest)
            }
        }
        return boundaries
    }

    // MARK: - Audible extent & loudness

    static func audibleExtent(
        loudnessDecibels: [Float],
        regionStart: TimeInterval,
        durationSeconds: TimeInterval
    ) -> (start: TimeInterval, end: TimeInterval) {
        guard !loudnessDecibels.isEmpty else {
            return (regionStart, regionStart + durationSeconds)
        }
        var first: Int?
        var last: Int?
        for (index, value) in loudnessDecibels.enumerated()
        where value.isFinite && value > silenceGateDB {
            if first == nil { first = index }
            last = index
        }
        guard let first, let last else {
            return (regionStart, regionStart + durationSeconds)
        }
        return (
            regionStart + Double(first) / 50,
            regionStart + Double(last + 1) / 50)
    }

    /// Energy-domain mean over audible frames (dB
    /// averaging would underweight loud passages).
    static func gatedLoudnessDB(loudnessDecibels: [Float]) -> Double {
        var powerSum = 0.0
        var count = 0
        for value in loudnessDecibels
        where value.isFinite && value > silenceGateDB {
            powerSum += pow(10, Double(value) / 10)
            count += 1
        }
        guard count > 0 else { return -120 }
        return 10 * log10(powerSum / Double(count))
    }
}

nonisolated struct BeatNetFeatureStatistics:
    Equatable,
    Sendable
{
    let maximum: Float
    let mean: Float
    let nonzeroValueCount: Int
    let finiteValueCount: Int
    let valueCount: Int

    init(values: [Float]) {
        var maximum: Float = 0
        var sum: Double = 0
        var nonzeroValueCount = 0
        var finiteValueCount = 0

        for value in values where value.isFinite {
            maximum = max(maximum, value)
            sum += Double(value)
            finiteValueCount += 1
            if abs(value) > 0.000_001 {
                nonzeroValueCount += 1
            }
        }

        self.maximum = maximum
        mean =
            finiteValueCount > 0
            ? Float(sum / Double(finiteValueCount))
            : 0
        self.nonzeroValueCount = nonzeroValueCount
        self.finiteValueCount = finiteValueCount
        valueCount = values.count
    }

    init(merging statistics: [Self]) {
        maximum =
            statistics
                .map(\.maximum)
                .max()
                ?? 0
        nonzeroValueCount =
            statistics.reduce(0) {
                $0 + $1.nonzeroValueCount
            }
        finiteValueCount =
            statistics.reduce(0) {
                $0 + $1.finiteValueCount
            }
        valueCount =
            statistics.reduce(0) {
                $0 + $1.valueCount
            }
        let weightedSum =
            statistics.reduce(0.0) {
                $0
                    + Double($1.mean)
                        * Double($1.finiteValueCount)
            }
        mean =
            finiteValueCount > 0
            ? Float(
                weightedSum
                    / Double(finiteValueCount)
            )
            : 0
    }

    /// Rebuilds statistics from persisted values
    /// (AnalysisCacheStore round-trip).
    init(
        maximum: Float,
        mean: Float,
        nonzeroValueCount: Int,
        finiteValueCount: Int,
        valueCount: Int
    ) {
        self.maximum = maximum
        self.mean = mean
        self.nonzeroValueCount = nonzeroValueCount
        self.finiteValueCount = finiteValueCount
        self.valueCount = valueCount
    }
}

nonisolated struct AutoMixPairAnalysis: Sendable {
    let outgoing: AutoMixTrackAnalysis
    let incoming: AutoMixTrackAnalysis
}

nonisolated enum AutoMixAnalysisError: LocalizedError {
    case modelMissing
    case audioTrackMissing
    case readerCouldNotStart
    case readerFailed(Error?)
    case invalidAudioBuffer
    case invalidModelOutput
    case invalidRemoteResponse

    var errorDescription: String? {
        switch self {
        case .modelMissing:
            L10n.string("ui.error.automix.model_missing")
        case .audioTrackMissing:
            L10n.string("ui.error.automix.no_audio_track")
        case .readerCouldNotStart:
            L10n.string("ui.error.automix.analysis_start_failed")
        case .readerFailed(let error):
            error?.localizedDescription
                ?? L10n.string("ui.error.automix.audio_read_failed")
        case .invalidAudioBuffer:
            L10n.string("ui.error.automix.invalid_decoded_audio")
        case .invalidModelOutput:
            L10n.string("ui.error.automix.invalid_result")
        case .invalidRemoteResponse:
            L10n.string("ui.error.automix.download_failed")
        }
    }
}

actor AutoMixAudioAnalyzer {
    private enum Region: Hashable {
        case head
        case tail(durationMilliseconds: Int)
        case window(startMilliseconds: Int)
    }

    private struct CacheKey: Hashable {
        let songKey: String
        let region: Region
        /// Decoded segment length in milliseconds. The same
        /// region decoded under a shorter known duration is
        /// zero-padded by feature extraction, so it must not
        /// share a cache entry with the full-length decode
        /// a later, duration-complete analysis produces.
        let segmentDurationMilliseconds: Int
    }

    private struct FullTrackCacheKey: Hashable {
        let songKey: String
        let durationMilliseconds: Int
    }

    /// LRU bounds: full-track analyses hold per-frame
    /// arrays for the whole song, so a handful of recent
    /// tracks is plenty; segment analyses are one 32-second
    /// window each. Order arrays run least- to
    /// most-recently used and stay in step with the
    /// dictionaries through the helpers below.
    private static let analysisCacheLimit = 64
    private static let fullTrackCacheLimit = 8

    private var cachedAnalyses: [CacheKey: AutoMixTrackAnalysis] = [:]
    private var analysisCacheOrder: [CacheKey] = []
    private var cachedFullTrackAnalyses:
        [FullTrackCacheKey: AutoMixTrackAnalysis] = [:]
    private var fullTrackCacheOrder: [FullTrackCacheKey] = []
    private var stagedSourceURLs: [String: URL] = [:]
    private var stagedSourceOrder: [String] = []
    private var model: MLModel?
    /// Nil when the FFT setup could not be created; analysis
    /// then throws instead of trapping, so a BeatNet setup
    /// failure degrades to no vignette rather than a crash.
    private let featureExtractor: BeatNetFeatureExtractor?
    private let stagingDirectory: URL

    init() {
        featureExtractor = try? BeatNetFeatureExtractor()
        stagingDirectory =
            FileManager.default.temporaryDirectory
                .appending(
                    path:
                        "Cyanic-BeatNet-\(UUID().uuidString)",
                    directoryHint: .isDirectory
                )
        try? FileManager.default.createDirectory(
            at: stagingDirectory,
            withIntermediateDirectories: true
        )
    }

    deinit {
        try? FileManager.default.removeItem(
            at: stagingDirectory
        )
    }

    func analyzePair(
        outgoing: AutoMixAnalysisRequest,
        incoming: AutoMixAnalysisRequest
    ) async throws -> AutoMixPairAnalysis {
        async let outgoingAnalysis =
            analyzeFullTrack(outgoing)
        async let incomingAnalysis =
            analyzeFullTrack(incoming)
        return AutoMixPairAnalysis(
            outgoing: try await outgoingAnalysis,
            incoming: try await incomingAnalysis
        )
    }

    func analyzeFullTrack(
        _ request: AutoMixAnalysisRequest
    ) async throws -> AutoMixTrackAnalysis {
        let duration = max(request.duration, 0)
        let cacheKey = FullTrackCacheKey(
            songKey: request.songKey,
            durationMilliseconds: Int(
                (duration * 1_000).rounded()
            )
        )
        if let cached =
            cachedFullTrackAnalyses[cacheKey] {
            touchFullTrackCacheKey(cacheKey)
            return cached
        }

        // No upfront staging download: decodeSamples already
        // tries decoding straight from the source URL and only
        // stages a full download when direct decoding fails.
        // Staging unconditionally made every analyzed track pay
        // a second whole-file download on top of playback.

        let windowDuration =
            BeatNetFeatureExtractor.windowDuration
        let segmentCount = max(
            Int(
                ceil(
                    max(duration, 0.1)
                        / windowDuration
                )
            ),
            1
        )
        var segments: [AutoMixTrackAnalysis] = []
        segments.reserveCapacity(segmentCount)

        for segmentIndex in 0..<segmentCount {
            try Task.checkCancellation()
            let startTime =
                Double(segmentIndex)
                    * windowDuration
            let region: Region =
                segmentIndex == 0
                ? .head
                : .window(
                    startMilliseconds: Int(
                        (startTime * 1_000)
                            .rounded()
                    )
                )
            segments.append(
                try await analyze(
                    request,
                    region: region
                )
            )
        }

        let analysis = mergeFullTrackSegments(
            segments,
            duration: duration
        )
        storeFullTrackAnalysis(analysis, for: cacheKey)
        return analysis
    }

    func clearCache() {
        cachedAnalyses.removeAll()
        analysisCacheOrder.removeAll()
        cachedFullTrackAnalyses.removeAll()
        fullTrackCacheOrder.removeAll()
        stagedSourceURLs.removeAll()
        stagedSourceOrder.removeAll()
        try? FileManager.default.removeItem(
            at: stagingDirectory
        )
        try? FileManager.default.createDirectory(
            at: stagingDirectory,
            withIntermediateDirectories: true
        )
    }

    private func analyze(
        _ request: AutoMixAnalysisRequest,
        region: Region
    ) async throws -> AutoMixTrackAnalysis {
        let regionStart: TimeInterval
        switch region {
        case .head:
            regionStart = 0
        case .tail:
            regionStart = max(
                request.duration
                    - BeatNetFeatureExtractor.windowDuration,
                0
            )
        case .window(let startMilliseconds):
            regionStart =
                TimeInterval(startMilliseconds)
                    / 1_000
        }
        let segmentDuration = min(
            BeatNetFeatureExtractor.windowDuration,
            max(request.duration - regionStart, 0)
        )
        let cacheKey = CacheKey(
            songKey: request.songKey,
            region: region,
            segmentDurationMilliseconds: Int(
                (segmentDuration * 1_000).rounded()
            )
        )
        if let cached = cachedAnalyses[cacheKey] {
            touchAnalysisCacheKey(cacheKey)
            return cached
        }

        let samples = try await decodeSamples(
            for: request,
            startTime: regionStart,
            duration: segmentDuration
        )
        try Task.checkCancellation()
        guard let featureExtractor else {
            throw AutoMixAnalysisError.invalidModelOutput
        }
        let features = featureExtractor.extract(from: samples)
        let activations = try predict(features.values)
        let analysis = BeatNetTemporalDecoder.decode(
            activations: activations,
            energy: features.normalizedEnergy,
            loudnessDecibels:
                features.loudnessDecibels,
            lowFrequencyRatios:
                features.lowFrequencyRatios,
            midFrequencyRatios:
                features.midFrequencyRatios,
            highFrequencyRatios:
                features.highFrequencyRatios,
            spectralNovelty:
                features.spectralNovelty,
            chroma:
                features.chroma,
            featureStatistics:
                BeatNetFeatureStatistics(
                    values: features.values
                ),
            finalAllZeroSegmentCount:
                outputIsAllZero(activations)
                    ? 1
                    : 0,
            analyzedSegmentCount: 1,
            regionStart: regionStart
        )
        storeAnalysis(analysis, for: cacheKey)
        return analysis
    }

    // MARK: - LRU cache bookkeeping

    private func touchAnalysisCacheKey(_ key: CacheKey) {
        analysisCacheOrder.removeAll { $0 == key }
        analysisCacheOrder.append(key)
    }

    private func storeAnalysis(
        _ analysis: AutoMixTrackAnalysis,
        for key: CacheKey
    ) {
        cachedAnalyses[key] = analysis
        touchAnalysisCacheKey(key)
        while analysisCacheOrder.count > Self.analysisCacheLimit {
            let evicted = analysisCacheOrder.removeFirst()
            cachedAnalyses.removeValue(forKey: evicted)
        }
    }

    private func touchFullTrackCacheKey(
        _ key: FullTrackCacheKey
    ) {
        fullTrackCacheOrder.removeAll { $0 == key }
        fullTrackCacheOrder.append(key)
    }

    private func storeFullTrackAnalysis(
        _ analysis: AutoMixTrackAnalysis,
        for key: FullTrackCacheKey
    ) {
        cachedFullTrackAnalyses[key] = analysis
        touchFullTrackCacheKey(key)
        while fullTrackCacheOrder.count
            > Self.fullTrackCacheLimit {
            let evicted = fullTrackCacheOrder.removeFirst()
            cachedFullTrackAnalyses.removeValue(forKey: evicted)
        }
    }

    private func mergeFullTrackSegments(
        _ segments: [AutoMixTrackAnalysis],
        duration: TimeInterval
    ) -> AutoMixTrackAnalysis {
        let framesPerSecond = 50.0
        let frameCount = max(
            Int(
                ceil(
                    max(duration, 0.02)
                        * framesPerSecond
                )
            ),
            1
        )
        var energy = Array(
            repeating: Float.zero,
            count: frameCount
        )
        var loudnessDecibels = Array(
            repeating: Float(-120),
            count: frameCount
        )
        var lowFrequencyRatios = energy
        var midFrequencyRatios = energy
        var highFrequencyRatios = energy
        var spectralNovelty = energy
        var modelBeatActivations = energy
        var modelDownbeatActivations = energy
        let chromaFrameCount5 = max(Int(ceil(max(duration, 0.2) * 5)), 1)
        var chroma5 = [Float](repeating: 0, count: chromaFrameCount5 * 12)
        var beats: [TimeInterval] = []
        var downbeats: [TimeInterval] = []
        var bpmWeightedSum = 0.0
        var bpmWeight = 0.0
        var confidenceWeightedSum = 0.0
        var confidenceWeight = 0.0

        for segment in segments {
            let startFrame = Int(
                (
                    segment.regionStart
                        * framesPerSecond
                ).rounded()
            )
            copy(
                segment.normalizedEnergy,
                into: &energy,
                at: startFrame
            )
            copy(
                segment.loudnessDecibels,
                into: &loudnessDecibels,
                at: startFrame
            )
            copy(
                segment.lowFrequencyRatios,
                into: &lowFrequencyRatios,
                at: startFrame
            )
            copy(
                segment.midFrequencyRatios,
                into: &midFrequencyRatios,
                at: startFrame
            )
            copy(
                segment.highFrequencyRatios,
                into: &highFrequencyRatios,
                at: startFrame
            )
            copy(
                segment.spectralNovelty,
                into: &spectralNovelty,
                at: startFrame
            )
            copy(
                segment.modelBeatActivations,
                into: &modelBeatActivations,
                at: startFrame
            )
            copy(
                segment.modelDownbeatActivations,
                into: &modelDownbeatActivations,
                at: startFrame
            )
            copy(
                segment.chroma,
                into: &chroma5,
                at: Int((segment.regionStart * 5).rounded()) * 12
            )
            let segmentEnd = min(
                segment.regionStart
                    + BeatNetFeatureExtractor
                        .windowDuration,
                duration
            )
            beats.append(
                contentsOf:
                    segment.beats.filter {
                        $0 >= segment.regionStart
                            && $0 < segmentEnd
                    }
            )
            downbeats.append(
                contentsOf:
                    segment.downbeats.filter {
                        $0 >= segment.regionStart
                            && $0 < segmentEnd
                    }
            )

            let coveredDuration = max(
                segmentEnd - segment.regionStart,
                0
            )
            let confidence =
                min(max(segment.confidence, 0), 1)
            let localBPMWeight =
                coveredDuration
                    * (0.25 + confidence * 0.75)
            bpmWeightedSum +=
                segment.bpm * localBPMWeight
            bpmWeight += localBPMWeight
            confidenceWeightedSum +=
                confidence * coveredDuration
            confidenceWeight += coveredDuration
        }

        let post = AutoMixPostProcess.process(
            chroma5: chroma5,
            loudnessDecibels: loudnessDecibels,
            spectralNovelty: spectralNovelty,
            downbeats: downbeats.sorted(),
            regionStart: 0,
            durationSeconds: duration)
        return AutoMixTrackAnalysis(
            bpm:
                bpmWeight > 0
                ? bpmWeightedSum / bpmWeight
                : segments.first?.bpm ?? 120,
            confidence:
                confidenceWeight > 0
                ? confidenceWeightedSum
                    / confidenceWeight
                : segments.first?.confidence ?? 0,
            beats: beats.sorted(),
            downbeats: downbeats.sorted(),
            regionStart: 0,
            normalizedEnergy: energy,
            loudnessDecibels:
                loudnessDecibels,
            lowFrequencyRatios:
                lowFrequencyRatios,
            midFrequencyRatios:
                midFrequencyRatios,
            highFrequencyRatios:
                highFrequencyRatios,
            spectralNovelty:
                spectralNovelty,
            modelBeatActivations:
                modelBeatActivations,
            modelDownbeatActivations:
                modelDownbeatActivations,
            featureStatistics:
                BeatNetFeatureStatistics(
                    merging:
                        segments.map(
                            \.featureStatistics
                        )
                ),
            finalAllZeroSegmentCount:
                segments.reduce(0) {
                    $0
                        + $1
                            .finalAllZeroSegmentCount
                },
            analyzedSegmentCount:
                segments.reduce(0) {
                    $0 + $1.analyzedSegmentCount
                },
            chroma: chroma5,
            headKey: post.headKey,
            tailKey: post.tailKey,
            phraseBoundaries: post.phraseBoundaries,
            effectiveStartSeconds: post.effectiveStartSeconds,
            effectiveEndSeconds: post.effectiveEndSeconds,
            integratedLoudnessDB: post.integratedLoudnessDB
        )
    }

    private func copy(
        _ source: [Float],
        into destination: inout [Float],
        at startIndex: Int
    ) {
        guard startIndex >= 0,
              startIndex < destination.count else {
            return
        }
        let count = min(
            source.count,
            destination.count - startIndex
        )
        guard count > 0 else {
            return
        }
        destination.replaceSubrange(
            startIndex..<(startIndex + count),
            with: source.prefix(count)
        )
    }

    private func loadModel() throws -> MLModel {
        if let model {
            return model
        }
        let modelURL = try compiledModelURL()
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuOnly
        let loadedModel = try MLModel(
            contentsOf: modelURL,
            configuration: configuration
        )
        model = loadedModel
        return loadedModel
    }

    /// Resolves the bundled BeatNet model to a compiled `.mlmodelc`.
    ///
    /// Prefers an already-compiled model in the resource bundle. The
    /// package ships the `.mlpackage` via SwiftPM `.copy`, so on first
    /// use it is compiled with `MLModel.compileModel(at:)` and cached
    /// under Application Support, keyed by a fingerprint of the package
    /// contents so an updated model never reuses a stale compilation.
    private func compiledModelURL() throws -> URL {
        if let compiledURL = Bundle.module.url(
            forResource: "BeatNetBDA",
            withExtension: "mlmodelc"
        ) {
            return compiledURL
        }
        guard let packageURL = bundledModelPackageURL() else {
            throw AutoMixAnalysisError.modelMissing
        }
        let cacheURL = compiledModelCacheURL(
            forPackageAt: packageURL
        )
        if FileManager.default.fileExists(
            atPath: cacheURL.path
        ) {
            return cacheURL
        }
        let freshlyCompiledURL: URL
        do {
            freshlyCompiledURL = try MLModel.compileModel(
                at: packageURL
            )
        } catch {
            throw AutoMixAnalysisError.modelMissing
        }
        do {
            try FileManager.default.createDirectory(
                at: cacheURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try FileManager.default.moveItem(
                at: freshlyCompiledURL,
                to: cacheURL
            )
        } catch {
            if FileManager.default.fileExists(
                atPath: cacheURL.path
            ) {
                return cacheURL
            }
            return freshlyCompiledURL
        }
        return cacheURL
    }

    private func bundledModelPackageURL() -> URL? {
        if let packageURL = Bundle.module.url(
            forResource: "BeatNetBDA",
            withExtension: "mlpackage"
        ) {
            return packageURL
        }
        guard let resourceURL = Bundle.module.resourceURL else {
            return nil
        }
        let packageURL = resourceURL.appending(
            path: "BeatNetBDA.mlpackage",
            directoryHint: .isDirectory
        )
        return FileManager.default.fileExists(
            atPath: packageURL.path
        ) ? packageURL : nil
    }

    private func compiledModelCacheURL(
        forPackageAt packageURL: URL
    ) -> URL {
        let fileManager = FileManager.default
        let applicationSupportURL = fileManager.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? fileManager.temporaryDirectory
        let fingerprint = Self.modelPackageFingerprint(
            at: packageURL
        )
        return applicationSupportURL
            .appending(
                path: "BeatNetModelCache",
                directoryHint: .isDirectory
            )
            .appending(
                path: fingerprint,
                directoryHint: .isDirectory
            )
            .appending(
                path: "BeatNetBDA.mlmodelc",
                directoryHint: .isDirectory
            )
    }

    /// FNV-1a fingerprint over the package manifest, model spec and
    /// weight size; changes whenever the bundled model changes.
    private static func modelPackageFingerprint(
        at packageURL: URL
    ) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        func mix(_ data: Data) {
            for byte in data {
                hash ^= UInt64(byte)
                hash &*= 0x0000_0100_0000_01b3
            }
        }
        let coreMLURL = packageURL
            .appending(path: "Data", directoryHint: .isDirectory)
            .appending(
                path: "com.apple.CoreML",
                directoryHint: .isDirectory
            )
        if let manifest = try? Data(
            contentsOf: packageURL.appending(
                path: "Manifest.json",
                directoryHint: .notDirectory
            )
        ) {
            mix(manifest)
        }
        if let spec = try? Data(
            contentsOf: coreMLURL.appending(
                path: "model.mlmodel",
                directoryHint: .notDirectory
            )
        ) {
            mix(spec)
        }
        let weightsURL = coreMLURL
            .appending(path: "weights", directoryHint: .isDirectory)
            .appending(
                path: "weight.bin",
                directoryHint: .notDirectory
            )
        let weightsSize = (
            try? FileManager.default.attributesOfItem(
                atPath: weightsURL.path
            )[.size] as? NSNumber
        )?.uint64Value ?? 0
        hash ^= weightsSize
        hash &*= 0x0000_0100_0000_01b3
        return String(hash, radix: 16)
    }

    private func predict(
        _ features: [Float]
    ) throws -> [
        (beat: Float, downbeat: Float)
    ] {
        let expectedCount =
            BeatNetFeatureExtractor.frameCount
                * BeatNetFeatureExtractor.featureCount
        guard features.count == expectedCount else {
            throw AutoMixAnalysisError.invalidModelOutput
        }
        let input = try MLMultiArray(
            shape: [
                1,
                NSNumber(value: BeatNetFeatureExtractor.frameCount),
                NSNumber(value: BeatNetFeatureExtractor.featureCount),
            ],
            dataType: .float32
        )
        let inputPointer = input.dataPointer.bindMemory(
            to: Float.self,
            capacity: expectedCount
        )
        features.withUnsafeBufferPointer { featuresPointer in
            guard let baseAddress = featuresPointer.baseAddress else {
                return
            }
            inputPointer.update(
                from: baseAddress,
                count: expectedCount
            )
        }
        let provider = try MLDictionaryFeatureProvider(
            dictionary: ["features": input]
        )
        return try activations(
            from: loadModel(),
            provider: provider
        )
    }

    private func activations(
        from model: MLModel,
        provider: MLFeatureProvider
    ) throws -> [
        (beat: Float, downbeat: Float)
    ] {
        let prediction = try model.prediction(
            from: provider
        )
        guard let output = prediction.featureValue(
            for: "activations"
        )?.multiArrayValue,
              output.shape.map(\.intValue)
                == [
                    1,
                    BeatNetFeatureExtractor
                        .frameCount,
                    2,
                ] else {
            throw AutoMixAnalysisError.invalidModelOutput
        }
        var activations: [(Float, Float)] = []
        activations.reserveCapacity(
            BeatNetFeatureExtractor.frameCount
        )
        for frame in 0..<BeatNetFeatureExtractor.frameCount {
            let beat = output[
                [
                    0,
                    NSNumber(value: frame),
                    0,
                ]
            ].floatValue
            let downbeat = output[
                [
                    0,
                    NSNumber(value: frame),
                    1,
                ]
            ].floatValue
            activations.append((beat, downbeat))
        }
        return activations
    }

    private func outputIsAllZero(
        _ activations: [
            (beat: Float, downbeat: Float)
        ]
    ) -> Bool {
        !activations.contains { activation in
            (
                activation.beat.isFinite
                    && activation.beat > 0
            )
                || (
                    activation.downbeat.isFinite
                        && activation.downbeat > 0
                )
        }
    }

    private func decodeSamples(
        for request: AutoMixAnalysisRequest,
        startTime: TimeInterval,
        duration: TimeInterval
    ) async throws -> [Float] {
        if let stagedURL =
            stagedSourceURLs[request.songKey],
           FileManager.default.fileExists(
               atPath: stagedURL.path
           ) {
            return try await decodeSamples(
                from: stagedURL,
                startTime: startTime,
                duration: duration
            )
        }

        do {
            return try await decodeSamples(
                from: request.sourceURL,
                startTime: startTime,
                duration: duration
            )
        } catch {
            try Task.checkCancellation()
            guard !request.sourceURL.isFileURL else {
                throw error
            }

            let stagedURL = try await stagedSourceURL(
                for: request
            )
            try Task.checkCancellation()
            return try await decodeSamples(
                from: stagedURL,
                startTime: startTime,
                duration: duration
            )
        }
    }

    private func stagedSourceURL(
        for request: AutoMixAnalysisRequest
    ) async throws -> URL {
        if let cachedURL =
            stagedSourceURLs[request.songKey],
           FileManager.default.fileExists(
               atPath: cachedURL.path
           ) {
            return cachedURL
        }

        let temporaryURL: URL
        let response: URLResponse
        do {
            (temporaryURL, response) =
                try await URLSession.shared.download(
                    from: request.sourceURL
                )
        } catch let error as URLError
            where error.code == .cancelled {
            throw CancellationError()
        }
        try Task.checkCancellation()

        if let httpResponse =
            response as? HTTPURLResponse,
           !(200..<300).contains(
               httpResponse.statusCode
           ) {
            throw AutoMixAnalysisError
                .invalidRemoteResponse
        }

        try FileManager.default.createDirectory(
            at: stagingDirectory,
            withIntermediateDirectories: true
        )
        let safeSongKey = String(
            request.songKey.prefix(64).map { character -> Character in
                character.isLetter || character.isNumber
                    ? character
                    : "-"
            }
        )
        let baseURL = stagingDirectory.appending(
            path:
                "\(safeSongKey)-\(UUID().uuidString)",
            directoryHint: .notDirectory
        )
        let pathExtension =
            request.sourceURL.pathExtension
        let destinationURL = pathExtension.isEmpty
            ? baseURL
            : baseURL.appendingPathExtension(
                pathExtension
            )

        do {
            try FileManager.default.moveItem(
                at: temporaryURL,
                to: destinationURL
            )
            try Task.checkCancellation()
        } catch {
            try? FileManager.default.removeItem(
                at: destinationURL
            )
            throw error
        }

        stagedSourceURLs[request.songKey] =
            destinationURL
        stagedSourceOrder.removeAll {
            $0 == request.songKey
        }
        stagedSourceOrder.append(request.songKey)
        removeExpiredStagedSources()
        return destinationURL
    }

    private func removeExpiredStagedSources() {
        while stagedSourceOrder.count > 3 {
            let songKey =
                stagedSourceOrder.removeFirst()
            guard let url =
                stagedSourceURLs.removeValue(
                    forKey: songKey
                ) else {
                continue
            }
            try? FileManager.default.removeItem(
                at: url
            )
        }
    }

    private func decodeSamples(
        from url: URL,
        startTime: TimeInterval,
        duration: TimeInterval
    ) async throws -> [Float] {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(
            withMediaType: .audio
        )
        guard let track = tracks.first else {
            throw AutoMixAnalysisError.audioTrackMissing
        }
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(
            start: CMTime(
                seconds: max(startTime, 0),
                preferredTimescale: 600
            ),
            duration: CMTime(
                seconds: max(duration, 0.1),
                preferredTimescale: 600
            )
        )
        let output = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey:
                    Double(BeatNetFeatureExtractor.sampleRate),
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ]
        )
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw AutoMixAnalysisError.invalidAudioBuffer
        }
        reader.add(output)
        guard reader.startReading() else {
            throw AutoMixAnalysisError.readerCouldNotStart
        }
        defer {
            if reader.status == .reading {
                reader.cancelReading()
            }
        }

        let maximumSampleCount =
            BeatNetFeatureExtractor.sampleRate
                * Int(BeatNetFeatureExtractor.windowDuration)
        var samples: [Float] = []
        samples.reserveCapacity(maximumSampleCount)
        while reader.status == .reading,
              samples.count < maximumSampleCount {
            try Task.checkCancellation()
            guard let sampleBuffer =
                output.copyNextSampleBuffer() else {
                break
            }
            defer {
                CMSampleBufferInvalidate(sampleBuffer)
            }
            guard let blockBuffer =
                CMSampleBufferGetDataBuffer(sampleBuffer) else {
                continue
            }
            var lengthAtOffset = 0
            var totalLength = 0
            var dataPointer: UnsafeMutablePointer<Int8>?
            let status = CMBlockBufferGetDataPointer(
                blockBuffer,
                atOffset: 0,
                lengthAtOffsetOut: &lengthAtOffset,
                totalLengthOut: &totalLength,
                dataPointerOut: &dataPointer
            )
            guard status == kCMBlockBufferNoErr,
                  let dataPointer else {
                throw AutoMixAnalysisError.invalidAudioBuffer
            }
            let availableCount =
                totalLength / MemoryLayout<Float>.stride
            let remainingCount =
                maximumSampleCount - samples.count
            let count = min(availableCount, remainingCount)
            let floats = UnsafeRawPointer(dataPointer)
                .assumingMemoryBound(to: Float.self)
            samples.append(
                contentsOf: UnsafeBufferPointer(
                    start: floats,
                    count: count
                )
            )
        }
        try Task.checkCancellation()
        if reader.status == .cancelled {
            throw CancellationError()
        }
        if reader.status == .failed {
            throw AutoMixAnalysisError.readerFailed(
                reader.error
            )
        }
        guard !samples.isEmpty else {
            throw AutoMixAnalysisError.invalidAudioBuffer
        }
        return samples
    }
}

nonisolated private enum BeatNetTemporalDecoder {
    private static let framesPerSecond = 50.0

    static func decode(
        activations: [(beat: Float, downbeat: Float)],
        energy: [Float],
        loudnessDecibels: [Float],
        lowFrequencyRatios: [Float],
        midFrequencyRatios: [Float],
        highFrequencyRatios: [Float],
        spectralNovelty: [Float],
        chroma: [Float],
        featureStatistics: BeatNetFeatureStatistics,
        finalAllZeroSegmentCount: Int,
        analyzedSegmentCount: Int,
        regionStart: TimeInterval
    ) -> AutoMixTrackAnalysis {
        let beatActivations = activations.map(\.beat)
        let downbeatActivations = activations.map(\.downbeat)
        let lagRange = 12...55
        let correlationScores = lagRange.map { lag in
            autocorrelation(
                values: beatActivations,
                lag: lag
            )
        }
        var bestLag = lagRange.lowerBound
        var bestScore: Float = -.infinity
        for (offset, score) in correlationScores.enumerated()
        where score > bestScore {
            bestScore = score
            bestLag = lagRange.lowerBound + offset
        }
        bestLag = correctedLag(
            bestLag,
            scores: correlationScores,
            lagRange: lagRange
        )

        let phase = strongestPhase(
            values: beatActivations,
            period: bestLag
        )
        let beatFrames = refinedBeatFrames(
            values: beatActivations,
            phase: phase,
            period: bestLag
        )
        let downbeatPhase = strongestDownbeatPhase(
            values: downbeatActivations,
            beatFrames: beatFrames
        )
        let downbeatFrames = beatFrames.enumerated()
            .compactMap { index, frame in
                index % 4 == downbeatPhase ? frame : nil
            }
        let confidence = confidence(
            beatActivations: beatActivations,
            downbeatActivations: downbeatActivations,
            beatFrames: beatFrames,
            downbeatFrames: downbeatFrames,
            correlationScore: bestScore
        )
        let chroma5 = AutoMixPostProcess.downsampleChroma(chroma)
        let segmentDownbeats = downbeatFrames.map {
            regionStart + Double($0) / framesPerSecond
        }
        let post = AutoMixPostProcess.process(
            chroma5: chroma5,
            loudnessDecibels: loudnessDecibels,
            spectralNovelty: spectralNovelty,
            downbeats: segmentDownbeats,
            regionStart: regionStart,
            durationSeconds: Double(energy.count) / framesPerSecond)
        return AutoMixTrackAnalysis(
            bpm: framesPerSecond * 60 / Double(bestLag),
            confidence: confidence,
            beats: beatFrames.map {
                regionStart + Double($0) / framesPerSecond
            },
            downbeats: downbeatFrames.map {
                regionStart + Double($0) / framesPerSecond
            },
            regionStart: regionStart,
            normalizedEnergy: energy,
            loudnessDecibels:
                loudnessDecibels,
            lowFrequencyRatios:
                lowFrequencyRatios,
            midFrequencyRatios:
                midFrequencyRatios,
            highFrequencyRatios:
                highFrequencyRatios,
            spectralNovelty:
                spectralNovelty,
            modelBeatActivations:
                beatActivations,
            modelDownbeatActivations:
                downbeatActivations,
            featureStatistics:
                featureStatistics,
            finalAllZeroSegmentCount:
                finalAllZeroSegmentCount,
            analyzedSegmentCount:
                analyzedSegmentCount,
            chroma: chroma5,
            headKey: post.headKey,
            tailKey: post.tailKey,
            phraseBoundaries: post.phraseBoundaries,
            effectiveStartSeconds: post.effectiveStartSeconds,
            effectiveEndSeconds: post.effectiveEndSeconds,
            integratedLoudnessDB: post.integratedLoudnessDB
        )
    }

    private static func autocorrelation(
        values: [Float],
        lag: Int
    ) -> Float {
        guard values.count > lag else { return 0 }
        var numerator: Float = 0
        var leftEnergy: Float = 0
        var rightEnergy: Float = 0
        for index in lag..<values.count {
            let left = values[index]
            let right = values[index - lag]
            numerator += left * right
            leftEnergy += left * left
            rightEnergy += right * right
        }
        return numerator
            / max(
                sqrt(leftEnergy * rightEnergy),
                .leastNonzeroMagnitude
            )
    }

    private static func correctedLag(
        _ lag: Int,
        scores: [Float],
        lagRange: ClosedRange<Int>
    ) -> Int {
        let bpm = framesPerSecond * 60 / Double(lag)
        if bpm > 180 {
            let slowerLag = lag * 2
            if lagRange.contains(slowerLag),
               score(
                   for: slowerLag,
                   scores: scores,
                   lagRange: lagRange
               ) >= score(
                   for: lag,
                   scores: scores,
                   lagRange: lagRange
               ) * 0.86 {
                return slowerLag
            }
        } else if bpm < 75 {
            let fasterLag = lag / 2
            if lagRange.contains(fasterLag),
               score(
                   for: fasterLag,
                   scores: scores,
                   lagRange: lagRange
               ) >= score(
                   for: lag,
                   scores: scores,
                   lagRange: lagRange
               ) * 0.9 {
                return fasterLag
            }
        }
        return lag
    }

    private static func score(
        for lag: Int,
        scores: [Float],
        lagRange: ClosedRange<Int>
    ) -> Float {
        scores[lag - lagRange.lowerBound]
    }

    private static func strongestPhase(
        values: [Float],
        period: Int
    ) -> Int {
        var bestPhase = 0
        var bestScore: Float = -.infinity
        for phase in 0..<period {
            var score: Float = 0
            var frame = phase
            while frame < values.count {
                score += values[frame]
                frame += period
            }
            if score > bestScore {
                bestScore = score
                bestPhase = phase
            }
        }
        return bestPhase
    }

    private static func refinedBeatFrames(
        values: [Float],
        phase: Int,
        period: Int
    ) -> [Int] {
        var frames: [Int] = []
        var nominalFrame = phase
        while nominalFrame < values.count {
            let lowerBound = max(nominalFrame - 2, 0)
            let upperBound = min(
                nominalFrame + 2,
                values.count - 1
            )
            let range = lowerBound...upperBound
            if let frame = range.max(
                by: { values[$0] < values[$1] }
            ), frames.last != frame {
                frames.append(frame)
            }
            nominalFrame += period
        }
        return frames
    }

    private static func strongestDownbeatPhase(
        values: [Float],
        beatFrames: [Int]
    ) -> Int {
        guard !beatFrames.isEmpty else { return 0 }
        return (0..<4).max { left, right in
            let leftScore = stride(
                from: left,
                to: beatFrames.count,
                by: 4
            ).reduce(Float.zero) {
                $0 + values[beatFrames[$1]]
            }
            let rightScore = stride(
                from: right,
                to: beatFrames.count,
                by: 4
            ).reduce(Float.zero) {
                $0 + values[beatFrames[$1]]
            }
            return leftScore < rightScore
        } ?? 0
    }

    private static func confidence(
        beatActivations: [Float],
        downbeatActivations: [Float],
        beatFrames: [Int],
        downbeatFrames: [Int],
        correlationScore: Float
    ) -> Double {
        let background = beatActivations.reduce(0, +)
            / Float(max(beatActivations.count, 1))
        let beatMean = beatFrames.reduce(Float.zero) {
            $0 + beatActivations[$1]
        } / Float(max(beatFrames.count, 1))
        let downbeatMean = downbeatFrames.reduce(Float.zero) {
            $0 + downbeatActivations[$1]
        } / Float(max(downbeatFrames.count, 1))
        let contrast = max(
            (beatMean - background)
                / max(1 - background, 0.01),
            0
        )
        let value =
            contrast * 0.5
            + max(correlationScore, 0) * 0.35
            + downbeatMean * 0.15
        return Double(min(max(value, 0), 1))
    }
}

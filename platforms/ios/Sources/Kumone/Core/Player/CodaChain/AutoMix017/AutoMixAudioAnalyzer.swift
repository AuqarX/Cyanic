// SPDX-License-Identifier: GPL-3.0-only
// Ported from Coda 0.1.7 (commit 1e8deb6), Sources/Coda/Core/Player/AutoMix/AutoMixAudioAnalyzer.swift
// Adapted for Cyanic's CodaChain playback chain: playbackKey identity,
// CodaChainEngine facade decks, Cyanic settings keys, build-145 parity
// additions (see AutoMix017ParityNotes in the integration report).
@preconcurrency import AVFoundation
import CoreML
import Foundation

nonisolated struct AutoMix017AnalysisRequest: Sendable {
    /// Cyanic queue identity (`Track.playbackKey`); Coda keyed by Int id.
    let trackKey: String
    /// Served quality level (Cyanic `AudioQuality` raw value) for the
    /// disk-cache precedence ladder; empty when unknown.
    let level: String
    let source: AutoMix017PlaybackSource
    let duration: TimeInterval
    let isDownloaded: Bool
}

nonisolated struct AutoMix017SpectralProfile: Sendable {
    let low: Float
    let mid: Float
    let high: Float
}

nonisolated struct AutoMix017TrackAnalysis: Codable, Sendable {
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
    let featureStatistics: BeatNet017FeatureStatistics
    let finalAllZeroSegmentCount: Int
    let analyzedSegmentCount: Int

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
    ) -> AutoMix017SpectralProfile {
        AutoMix017SpectralProfile(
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

nonisolated struct BeatNet017FeatureStatistics:
    Codable,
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
}

nonisolated struct AutoMix017PairAnalysis: Sendable {
    let outgoing: AutoMix017TrackAnalysis
    let incoming: AutoMix017TrackAnalysis
}

nonisolated enum AutoMix017AnalysisError: LocalizedError {
    case modelMissing
    case audioTrackMissing
    case readerCouldNotStart
    case readerFailed(Error?)
    case invalidAudioBuffer
    case invalidModelOutput
    case invalidRemoteResponse
    /// Heat fix H21: analysis deferred while the
    /// device is thermally throttled or in Low Power
    /// Mode; the planner's fixed-crossfade fallback
    /// covers this track.
    case deferredForEnergyState

    var errorDescription: String? {
        switch self {
        case .deferredForEnergyState:
            String(localized: "设备发热或低电量，歌曲分析已延后。")
        case .modelMissing:
            String(localized: "BeatNet Core ML 模型未包含在应用中。")
        case .audioTrackMissing:
            String(localized: "歌曲没有可分析的音频轨道。")
        case .readerCouldNotStart:
            String(localized: "无法启动歌曲分析。")
        case .readerFailed(let error):
            error?.localizedDescription
                ?? String(localized: "读取歌曲音频失败。")
        case .invalidAudioBuffer:
            String(localized: "歌曲解码结果无法用于分析。")
        case .invalidModelOutput:
            String(localized: "BeatNet 返回了无效结果。")
        case .invalidRemoteResponse:
            String(localized: "无法下载用于 BeatNet 分析的歌曲音频。")
        }
    }
}

actor AutoMix017AudioAnalyzer {
    private enum Region: Hashable {
        case head
        case tail(durationMilliseconds: Int)
        case window(startMilliseconds: Int)
    }

    private struct CacheKey: Hashable {
        let trackKey: String
        let region: Region
    }

    private static let maximumCachedFullTracks = 24
    /// Segment results only stage an in-progress full-track
    /// pass (the merge reads the pass's local array, and a
    /// finished track's segments are dropped below), so this
    /// cap bounds resume-after-cancel reuse, not planning
    /// coverage: 24 segments hold two concurrent pair
    /// analyses of typical-length tracks outright.
    private static let maximumCachedSegments = 24

    private var cachedAnalyses: [CacheKey: AutoMix017TrackAnalysis] = [:]
    private var cachedAnalysisOrder: [CacheKey] = []
    private var cachedFullTrackAnalyses: [String: AutoMix017TrackAnalysis] = [:]
    private var cachedFullTrackOrder: [String] = []
    /// In-flight full-track analyses by trackKey
    /// (heat fix H22): the actor is reentrant across
    /// the disk-load and decode awaits, so concurrent
    /// misses for the same track (pair warm-up vs
    /// single-track consumers) used to each run the
    /// full decode + CoreML pass. One shared task
    /// per track now serves every waiter.
    private var inFlightFullTrackAnalyses:
        [String: (token: UUID, task: Task<AutoMix017TrackAnalysis, Error>)] = [:]
    private var stagedSourceURLs: [String: URL] = [:]
    private var stagedSourceOrder: [String] = []
    private var model: MLModel?
    private var featureExtractor: BeatNet017FeatureExtractor?
    private let stagingDirectory: URL

    init() {
        stagingDirectory =
            FileManager.default.temporaryDirectory
                .appending(
                    path:
                        "coda-beat-analysis-\(UUID().uuidString)",
                    directoryHint: .isDirectory
                )
        try? FileManager.default.createDirectory(
            at: stagingDirectory,
            withIntermediateDirectories: true
        )
    }

    private func loadFeatureExtractor() throws -> BeatNet017FeatureExtractor {
        if let featureExtractor { return featureExtractor }
        let created = try BeatNet017FeatureExtractor()
        featureExtractor = created
        return created
    }

    deinit {
        try? FileManager.default.removeItem(
            at: stagingDirectory
        )
    }

    func analyzePair(
        outgoing: AutoMix017AnalysisRequest,
        incoming: AutoMix017AnalysisRequest
    ) async throws -> AutoMix017PairAnalysis {
        async let outgoingAnalysis =
            analyzeFullTrack(outgoing)
        async let incomingAnalysis =
            analyzeFullTrack(incoming)
        return AutoMix017PairAnalysis(
            outgoing: try await outgoingAnalysis,
            incoming: try await incomingAnalysis
        )
    }

    func analyzeFullTrack(
        _ request: AutoMix017AnalysisRequest
    ) async throws -> AutoMix017TrackAnalysis {
        if let cached = cachedFullTrackAnalyses[request.trackKey] {
            cachedFullTrackOrder.removeAll { $0 == request.trackKey }
            cachedFullTrackOrder.append(request.trackKey)
            return cached
        }
        // H22: join the in-flight analysis for this
        // track instead of starting a second full
        // decode + CoreML pass.
        if let inFlight = inFlightFullTrackAnalyses[request.trackKey] {
            return try await inFlight.task.value
        }
        let token = UUID()
        let task = Task<AutoMix017TrackAnalysis, Error> {
            try await self.performFullTrackAnalysis(request)
        }
        inFlightFullTrackAnalyses[request.trackKey] = (token, task)
        defer {
            if inFlightFullTrackAnalyses[request.trackKey]?.token == token {
                inFlightFullTrackAnalyses[request.trackKey] = nil
            }
        }
        return try await task.value
    }

    private func performFullTrackAnalysis(
        _ request: AutoMix017AnalysisRequest
    ) async throws -> AutoMix017TrackAnalysis {
        let duration = max(request.duration, 0)
        // Cyanic disk cache (AnalysisStore口径: playbackKey-keyed,
        // quality ladder, stale version re-analyzes). A hit skips the
        // decode+BeatNet pass entirely; a miss falls through and the
        // fresh result is persisted below.
        if let stored = await AutoMix017AnalysisDiskStore.shared.loadAnalysis(forTrackKey: request.trackKey) {
            cachedFullTrackAnalyses[request.trackKey] = stored
            cachedFullTrackOrder.removeAll { $0 == request.trackKey }
            cachedFullTrackOrder.append(request.trackKey)
            return stored
        }

        // Heat fix H21: a cache miss under a serious/
        // critical thermal state or Low Power Mode
        // defers the decode + CoreML pass (and the
        // staged download ahead of it); the planner
        // falls back to the fixed crossfade for this
        // track. Cache hits above stay free.
        let processInfo = ProcessInfo.processInfo
        if processInfo.isLowPowerModeEnabled
            || processInfo.thermalState == .serious
            || processInfo.thermalState == .critical {
            throw AutoMix017AnalysisError.deferredForEnergyState
        }

        if !request.source.url.isFileURL {
            _ = try await stagedSourceURL(
                for: request
            )
            try Task.checkCancellation()
        }

        let windowDuration =
            BeatNet017FeatureExtractor.windowDuration
        let segmentCount = max(
            Int(
                ceil(
                    max(duration, 0.1)
                        / windowDuration
                )
            ),
            1
        )
        var segments: [AutoMix017TrackAnalysis] = []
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
        cachedFullTrackAnalyses[request.trackKey] = analysis
        cachedFullTrackOrder.removeAll { $0 == request.trackKey }
        cachedFullTrackOrder.append(request.trackKey)
        await AutoMix017AnalysisDiskStore.shared.storeAnalysis(
            analysis, forTrackKey: request.trackKey, level: request.level)
        while cachedFullTrackOrder.count > Self.maximumCachedFullTracks {
            let evicted = cachedFullTrackOrder.removeFirst()
            cachedFullTrackAnalyses.removeValue(forKey: evicted)
        }
        // Per-segment results are already folded into the full-track analysis.
        cachedAnalyses = cachedAnalyses.filter { $0.key.trackKey != request.trackKey }
        cachedAnalysisOrder.removeAll { $0.trackKey == request.trackKey }
        return analysis
    }

    private func analyze(
        _ request: AutoMix017AnalysisRequest,
        region: Region
    ) async throws -> AutoMix017TrackAnalysis {
        let cacheKey = CacheKey(
            trackKey: request.trackKey,
            region: region
        )
        if let cached = cachedAnalyses[cacheKey] {
            return cached
        }

        let regionStart: TimeInterval
        switch region {
        case .head:
            regionStart = 0
        case .tail:
            regionStart = max(
                request.duration
                    - BeatNet017FeatureExtractor.windowDuration,
                0
            )
        case .window(let startMilliseconds):
            regionStart =
                TimeInterval(startMilliseconds)
                    / 1_000
        }
        let samples = try await decodeSamples(
            for: request,
            startTime: regionStart,
            duration: min(
                BeatNet017FeatureExtractor.windowDuration,
                max(request.duration - regionStart, 0)
            )
        )
        try Task.checkCancellation()
        let features = try loadFeatureExtractor().extract(from: samples)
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
            featureStatistics:
                BeatNet017FeatureStatistics(
                    values: features.values
                ),
            finalAllZeroSegmentCount:
                outputIsAllZero(activations)
                    ? 1
                    : 0,
            analyzedSegmentCount: 1,
            regionStart: regionStart
        )
        cachedAnalyses[cacheKey] = analysis
        cachedAnalysisOrder.removeAll { $0 == cacheKey }
        cachedAnalysisOrder.append(cacheKey)
        while cachedAnalysisOrder.count > Self.maximumCachedSegments {
            let evicted = cachedAnalysisOrder.removeFirst()
            cachedAnalyses.removeValue(forKey: evicted)
        }
        return analysis
    }

    private func mergeFullTrackSegments(
        _ segments: [AutoMix017TrackAnalysis],
        duration: TimeInterval
    ) -> AutoMix017TrackAnalysis {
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
            let segmentEnd = min(
                segment.regionStart
                    + BeatNet017FeatureExtractor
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

        return AutoMix017TrackAnalysis(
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
                BeatNet017FeatureStatistics(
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
                }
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

    /// The compiled BeatNet model.
    ///
    /// Cyanic ships the model two ways: the precompiled
    /// `BeatNetBDA.mlmodelc` under `BeatNet/` in the SwiftPM
    /// resource bundle (Package.swift `.copy`), and the legacy
    /// `BeatNetBDA.mlpackage` at the resource root. The compiled
    /// copy wins; the package is compiled once and cached under
    /// Application Support, keyed by a content fingerprint so an
    /// updated model never reuses a stale compilation (the
    /// resolution the pre-017 analyzer used).
    nonisolated static var bundledModelURL: URL? {
        if let compiled = Bundle.module.url(
            forResource: "BeatNetBDA", withExtension: "mlmodelc", subdirectory: "BeatNet"
        ) ?? Bundle.module.url(forResource: "BeatNetBDA", withExtension: "mlmodelc")
            ?? Bundle.main.url(forResource: "BeatNetBDA", withExtension: "mlmodelc", subdirectory: "BeatNet")
            ?? Bundle.main.url(forResource: "BeatNetBDA", withExtension: "mlmodelc") {
            return compiled
        }
        guard let packageURL = bundledModelPackageURL() else { return nil }
        let cacheURL = compiledModelCacheURL(forPackageAt: packageURL)
        if FileManager.default.fileExists(atPath: cacheURL.path) {
            return cacheURL
        }
        guard let freshlyCompiledURL = try? MLModel.compileModel(at: packageURL) else {
            return nil
        }
        do {
            try FileManager.default.createDirectory(
                at: cacheURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try FileManager.default.moveItem(at: freshlyCompiledURL, to: cacheURL)
            return cacheURL
        } catch {
            return FileManager.default.fileExists(atPath: cacheURL.path)
                ? cacheURL : freshlyCompiledURL
        }
    }

    private nonisolated static func bundledModelPackageURL() -> URL? {
        if let packageURL = Bundle.module.url(
            forResource: "BeatNetBDA", withExtension: "mlpackage"
        ) {
            return packageURL
        }
        guard let resourceURL = Bundle.module.resourceURL else { return nil }
        let packageURL = resourceURL.appending(
            path: "BeatNetBDA.mlpackage", directoryHint: .isDirectory
        )
        return FileManager.default.fileExists(atPath: packageURL.path)
            ? packageURL : nil
    }

    private nonisolated static func compiledModelCacheURL(
        forPackageAt packageURL: URL
    ) -> URL {
        let fileManager = FileManager.default
        let applicationSupportURL = fileManager.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first ?? fileManager.temporaryDirectory
        return applicationSupportURL
            .appending(path: "BeatNetModelCache", directoryHint: .isDirectory)
            .appending(
                path: modelPackageFingerprint(at: packageURL),
                directoryHint: .isDirectory
            )
            .appending(path: "BeatNetBDA.mlmodelc", directoryHint: .isDirectory)
    }

    /// FNV-1a fingerprint over the package manifest, model spec
    /// and weight size; changes whenever the bundled model does.
    private nonisolated static func modelPackageFingerprint(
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
            .appending(path: "com.apple.CoreML", directoryHint: .isDirectory)
        if let manifest = try? Data(
            contentsOf: packageURL.appending(path: "Manifest.json", directoryHint: .notDirectory)
        ) {
            mix(manifest)
        }
        if let spec = try? Data(
            contentsOf: coreMLURL.appending(path: "model.mlmodel", directoryHint: .notDirectory)
        ) {
            mix(spec)
        }
        let weightsURL = coreMLURL
            .appending(path: "weights", directoryHint: .isDirectory)
            .appending(path: "weight.bin", directoryHint: .notDirectory)
        let weightsSize: Int64 = {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: weightsURL.path),
                  let number = attributes[.size] as? NSNumber else { return 0 }
            return number.int64Value
        }()
        mix(Data(String(weightsSize).utf8))
        return String(hash, radix: 16)
    }

    private func loadModel() throws -> MLModel {
        if let model {
            return model
        }
        guard let modelURL = Self.bundledModelURL else {
            throw AutoMix017AnalysisError.modelMissing
        }
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuOnly
        let loadedModel = try MLModel(
            contentsOf: modelURL,
            configuration: configuration
        )
        model = loadedModel
        return loadedModel
    }

    private func predict(
        _ features: [Float]
    ) throws -> [
        (beat: Float, downbeat: Float)
    ] {
        let expectedCount =
            BeatNet017FeatureExtractor.frameCount
                * BeatNet017FeatureExtractor.featureCount
        guard features.count == expectedCount else {
            throw AutoMix017AnalysisError.invalidModelOutput
        }
        let input = try MLMultiArray(
            shape: [
                1,
                NSNumber(value: BeatNet017FeatureExtractor.frameCount),
                NSNumber(value: BeatNet017FeatureExtractor.featureCount),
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
                    BeatNet017FeatureExtractor
                        .frameCount,
                    2,
                ] else {
            throw AutoMix017AnalysisError.invalidModelOutput
        }
        let frameCount = BeatNet017FeatureExtractor.frameCount
        var activations: [(Float, Float)] = []
        activations.reserveCapacity(frameCount)
        let frameStride = output.strides.count >= 2 ? output.strides[1].intValue : 2
        let channelStride = output.strides.count >= 3 ? output.strides[2].intValue : 1
        switch output.dataType {
        case .float32:
            let ptr = output.dataPointer.assumingMemoryBound(to: Float.self)
            for frame in 0..<frameCount {
                let base = frame * frameStride
                activations.append((ptr[base], ptr[base + channelStride]))
            }
        // Intel Macs have no Float16; they read such an output through `default`.
        #if arch(arm64)
        case .float16:
            let ptr = output.dataPointer.assumingMemoryBound(to: Float16.self)
            for frame in 0..<frameCount {
                let base = frame * frameStride
                activations.append((Float(ptr[base]), Float(ptr[base + channelStride])))
            }
        #endif
        case .double:
            let ptr = output.dataPointer.assumingMemoryBound(to: Double.self)
            for frame in 0..<frameCount {
                let base = frame * frameStride
                activations.append((Float(ptr[base]), Float(ptr[base + channelStride])))
            }
        default:
            for frame in 0..<frameCount {
                let beat = output[[0, NSNumber(value: frame), 0]].floatValue
                let downbeat = output[[0, NSNumber(value: frame), 1]].floatValue
                activations.append((beat, downbeat))
            }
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
        for request: AutoMix017AnalysisRequest,
        startTime: TimeInterval,
        duration: TimeInterval
    ) async throws -> [Float] {
        if let stagedURL =
            stagedSourceURLs[request.trackKey],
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
                from: request.source.url,
                startTime: startTime,
                duration: duration
            )
        } catch {
            try Task.checkCancellation()
            guard !request.source.url.isFileURL else {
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
        for request: AutoMix017AnalysisRequest
    ) async throws -> URL {
        if let cachedURL =
            stagedSourceURLs[request.trackKey],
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
                    from: request.source.url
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
            throw AutoMix017AnalysisError
                .invalidRemoteResponse
        }

        try FileManager.default.createDirectory(
            at: stagingDirectory,
            withIntermediateDirectories: true
        )
        let baseURL = stagingDirectory.appending(
            path:
                "\(AutoMix017AnalysisDiskStore.fileStem(forTrackKey: request.trackKey))-\(UUID().uuidString)",
            directoryHint: .notDirectory
        )
        let sourceExtension =
            request.source.url.pathExtension
        let format = request.source.format ?? ""
        let pathExtension = sourceExtension.isEmpty
            ? format
            : sourceExtension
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

        stagedSourceURLs[request.trackKey] =
            destinationURL
        stagedSourceOrder.removeAll {
            $0 == request.trackKey
        }
        stagedSourceOrder.append(request.trackKey)
        removeExpiredStagedSources()
        return destinationURL
    }

    private func removeExpiredStagedSources() {
        while stagedSourceOrder.count > 3 {
            let stagedKey =
                stagedSourceOrder.removeFirst()
            guard let url =
                stagedSourceURLs.removeValue(
                    forKey: stagedKey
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
            throw AutoMix017AnalysisError.audioTrackMissing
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
                    Double(BeatNet017FeatureExtractor.sampleRate),
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ]
        )
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw AutoMix017AnalysisError.invalidAudioBuffer
        }
        reader.add(output)
        guard reader.startReading() else {
            throw AutoMix017AnalysisError.readerCouldNotStart
        }
        defer {
            if reader.status == .reading {
                reader.cancelReading()
            }
        }

        let maximumSampleCount =
            BeatNet017FeatureExtractor.sampleRate
                * Int(BeatNet017FeatureExtractor.windowDuration)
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
                throw AutoMix017AnalysisError.invalidAudioBuffer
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
            throw AutoMix017AnalysisError.readerFailed(
                reader.error
            )
        }
        guard !samples.isEmpty else {
            throw AutoMix017AnalysisError.invalidAudioBuffer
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
        featureStatistics: BeatNet017FeatureStatistics,
        finalAllZeroSegmentCount: Int,
        analyzedSegmentCount: Int,
        regionStart: TimeInterval
    ) -> AutoMix017TrackAnalysis {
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
        return AutoMix017TrackAnalysis(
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
                analyzedSegmentCount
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

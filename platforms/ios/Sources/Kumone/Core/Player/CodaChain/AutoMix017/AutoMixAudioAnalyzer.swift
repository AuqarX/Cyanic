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

/// One analyzed span of a track (fix222 item 11): seam
/// analyses cover the head and tail only, and consumers
/// that average over the whole track (smart-order spectral
/// profile) must restrict themselves to these spans
/// instead of reading the interpolated middle as data.
/// An empty list means full coverage (legacy records and
/// self-check fixtures).
nonisolated struct AutoMix017AnalyzedRange: Codable, Sendable, Equatable {
    let start: TimeInterval
    let end: TimeInterval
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
    /// Spans actually decoded and run through BeatNet
    /// (fix222 item 11). Empty means full coverage.
    var analyzedRanges: [AutoMix017AnalyzedRange] = []

    /// Whether `time` lies inside a decoded span (or the
    /// analysis claims full coverage).
    func covers(_ time: TimeInterval) -> Bool {
        analyzedRanges.isEmpty
            || analyzedRanges.contains { time >= $0.start && time < $0.end }
    }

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
    var errorDescription: String? {
        switch self {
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
    /// coverage: 64 segments hold the in-flight segment results (Coda parity).
    /// analyses of typical-length tracks outright.
    private static let maximumCachedSegments = 64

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
    /// Analyses currently decoding/running BeatNet, for
    /// the battery report's memory-peak context flag
    /// (fix222 item 16): pair analyses overlap, so the
    /// flag follows the count, not a single analysis.
    private var activeAnalysisCount = 0
    private var stagedSourceURLs: [String: URL] = [:]
    private var stagedSourceOrder: [String] = []
    /// fix249 面B③ 分析 asset 复用：同一 trackKey 的
    /// 4 个分析窗（头/尾各两窗）共用一个 AVURLAsset，
    /// 资产属性（轨道/格式/时长）与底层连接只建一次，
    /// 不再每窗新建 asset 重探远程文件。cap 2（pair
    /// 两曲各一），LRU 淘汰；淘汰只断缓存引用，正在
    /// 读取的窗由局部强引用保活。URL 或 headers 变了
    /// （重解析换链/换腿 staged/本地缓存）即换新 asset。
    private struct CachedAnalysisAsset {
        let url: URL
        let headers: [String: String]
        let asset: AVURLAsset
    }
    private static let maximumCachedAssets = 2
    private var cachedAssets: [String: CachedAnalysisAsset] = [:]
    private var cachedAssetOrder: [String] = []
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
        // fix249 面B④：双远程改串行——两路远程直解/
        // staging 并发是流量与解码峰值双叠（且与播放
        // 流抢带宽）；任一本地（本地文件/staged/音乐
        // 缓存已落盘）保持并发，本地解码不占网络、
        // 串行只会拖长 seam 规划。串行序 outgoing 先
        // （其尾窗是 seam 的近端证据），失败语义不变：
        // 任一失败整 pair 失败、规划走既有回退档。
        let outgoingRemote = await isRemoteDecode(outgoing)
        let incomingRemote = await isRemoteDecode(incoming)
        if outgoingRemote, incomingRemote {
            let outgoingAnalysis =
                try await analyzeFullTrack(outgoing)
            try Task.checkCancellation()
            let incomingAnalysis =
                try await analyzeFullTrack(incoming)
            return AutoMix017PairAnalysis(
                outgoing: outgoingAnalysis,
                incoming: incomingAnalysis
            )
        }
        async let outgoingAnalysis =
            analyzeFullTrack(outgoing)
        async let incomingAnalysis =
            analyzeFullTrack(incoming)
        return AutoMix017PairAnalysis(
            outgoing: try await outgoingAnalysis,
            incoming: try await incomingAnalysis
        )
    }

    /// fix249 面B③④：该请求最终是否走远程解码。
    /// 本地文件、已 staged 文件、音乐缓存已落盘
    /// （anyCachedFileURL 命中）都算本地；内存中已有
    /// 全曲分析结果亦不解码，按本地计不拖串行。
    private func isRemoteDecode(
        _ request: AutoMix017AnalysisRequest
    ) async -> Bool {
        if request.source.url.isFileURL { return false }
        if cachedFullTrackAnalyses[request.trackKey] != nil {
            return false
        }
        if let stagedURL = stagedSourceURLs[request.trackKey],
           FileManager.default.fileExists(atPath: stagedURL.path) {
            return false
        }
        if await MusicCacheManager.shared
            .anyCachedFileURL(playbackKey: request.trackKey) != nil {
            return false
        }
        return true
    }

    /// Cache-only analysis lookup (fix223 item X3): the
    /// in-memory full-track cache, then the disk store —
    /// never a decode. The beat timeline (PlayerStore)
    /// asks here first so a track AutoMix already
    /// analyzed (warm-up pair, seam planning) is not
    /// decoded a second time for the flowing-light
    /// vignette; `PlaybackBeatTimeline` consumes the
    /// same beats/downbeats/activations either way.
    /// A disk hit is promoted into the memory cache with
    /// the same cap as the fresh path.
    func cachedAnalysis(
        forTrackKey trackKey: String
    ) async -> AutoMix017TrackAnalysis? {
        if let cached = cachedFullTrackAnalyses[trackKey] {
            cachedFullTrackOrder.removeAll { $0 == trackKey }
            cachedFullTrackOrder.append(trackKey)
            return cached
        }
        guard let stored = await AutoMix017AnalysisDiskStore.shared
            .loadAnalysis(forTrackKey: trackKey) else {
            return nil
        }
        cachedFullTrackAnalyses[trackKey] = stored
        cachedFullTrackOrder.removeAll { $0 == trackKey }
        cachedFullTrackOrder.append(trackKey)
        while cachedFullTrackOrder.count > Self.maximumCachedFullTracks {
            let evicted = cachedFullTrackOrder.removeFirst()
            cachedFullTrackAnalyses.removeValue(forKey: evicted)
        }
        return stored
    }

    func analyzeFullTrack(
        _ request: AutoMix017AnalysisRequest
    ) async throws -> AutoMix017TrackAnalysis {
        // fix223 item X1: keep the disk trim away from
        // the tracks analysis is serving right now.
        await AutoMix017AnalysisDiskStore.shared
            .updateProtectedTrackKeys([request.trackKey])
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
            // Coda alignment fix: enforce the same full-track
            // cap on the disk-hit path as on the fresh path.
            while cachedFullTrackOrder.count > Self.maximumCachedFullTracks {
                let evicted = cachedFullTrackOrder.removeFirst()
                cachedFullTrackAnalyses.removeValue(forKey: evicted)
            }
            return stored
        }

        // Coda 0.1.7 alignment (2026-12-19): no thermal /
        // low-power deferral gate; analysis always runs,
        // as in Coda. The former H21 gate silently routed
        // uncached tracks to the fixed-crossfade fallback.

        // fix204 电池用量：只计磁盘未命中的真分析（解码 +
        // BeatNet），缓存命中不耗 CPU 不计。
        let analysisStartedAt = Date()
        activeAnalysisCount += 1
        BatteryUsageStore.memoryContextFlags.analysisActive = true
        TaskLifecycleLedger.shared.begin("automixAnalysis")
        defer {
            TaskLifecycleLedger.shared.end("automixAnalysis")
            activeAnalysisCount -= 1
            if activeAnalysisCount == 0 {
                BatteryUsageStore.memoryContextFlags.analysisActive = false
            }
        }
        // fix222 item 11: no whole-file staging up front.
        // Head/tail windows decode directly from the
        // remote asset (range reads where the server
        // allows); the staged download remains the
        // fallback inside `extractFeatures` when direct
        // decode fails.

        // Seam coverage (fix222 item 11): the planner only
        // ever reads the outgoing tail and the incoming
        // head (incoming candidates cap at 48 s, outgoing
        // candidates sit in the last transition window),
        // so tracks of 120 s and longer analyze the first
        // and last two 32 s windows (64 s each side,
        // window-aligned to the nominal 60 s) instead of
        // every window. Shorter tracks analyze in full.
        var segments: [AutoMix017TrackAnalysis] = []
        for start in Self.seamWindowStarts(duration: duration) {
            try Task.checkCancellation()
            segments.append(
                try await analyze(
                    request,
                    region: start == 0
                        ? .head
                        : .window(
                            startMilliseconds: Int(
                                (start * 1_000).rounded()
                            )
                        )
                )
            )
        }
        segments.sort { $0.regionStart < $1.regionStart }

        // Head/tail disagreement fallback: a tempo that
        // moves between intro and outro (or a merged
        // confidence under the planner's default floor)
        // means the seam evidence is not representative,
        // so the middle windows run too and the analysis
        // becomes a full one. Bounded to the old cost and
        // expected to be rare.
        if duration >= 120 {
            let stats = Self.weightedStats(
                segments, duration: duration)
            let headStats = Self.weightedStats(
                Array(segments.prefix(2)), duration: duration)
            let tailStats = Self.weightedStats(
                Array(segments.suffix(2)), duration: duration)
            let bpmDisagrees =
                headStats.bpm > 0 && tailStats.bpm > 0
                && abs(headStats.bpm - tailStats.bpm)
                    / max(headStats.bpm, tailStats.bpm) > 0.06
            if bpmDisagrees || stats.confidence < 0.42 {
                // fix241: the fallback rate was invisible
                // (heat audit B3) — count it by trigger
                // in the battery report and name it in
                // the log, so a retest analysis overrun
                // can be attributed instead of guessed.
                BatteryUsageStore.shared.recordAnalysisFullFallback(
                    bpmDisagrees: bpmDisagrees,
                    lowConfidence: stats.confidence < 0.42)
                DiagnosticLogStore.shared.append(
                    level: .info, category: "自动过渡",
                    message: "分析全曲回退",
                    detail: "BPM分歧=\(bpmDisagrees ? "是" : "否")（头 \(String(format: "%.1f", headStats.bpm)) / 尾 \(String(format: "%.1f", tailStats.bpm))）· 合并置信度 \(String(format: "%.2f", stats.confidence))",
                    runCategory: .energy)
                let windowDuration =
                    BeatNet017FeatureExtractor.windowDuration
                let covered = Set(segments.map {
                    Int(($0.regionStart * 1_000).rounded())
                })
                var start = 2 * windowDuration
                while start < duration {
                    try Task.checkCancellation()
                    if !covered.contains(
                        Int((start * 1_000).rounded())) {
                        segments.append(
                            try await analyze(
                                request,
                                region: .window(
                                    startMilliseconds: Int(
                                        (start * 1_000).rounded()
                                    )
                                )
                            )
                        )
                    }
                    start += windowDuration
                }
                segments.sort { $0.regionStart < $1.regionStart }
            }
        }

        let analysis = mergeSegments(
            segments,
            duration: duration
        )
        cachedFullTrackAnalyses[request.trackKey] = analysis
        cachedFullTrackOrder.removeAll { $0 == request.trackKey }
        cachedFullTrackOrder.append(request.trackKey)
        await AutoMix017AnalysisDiskStore.shared.storeAnalysis(
            analysis, forTrackKey: request.trackKey, level: request.level)
        BatteryUsageStore.shared.noteAutoMixAnalysis(
            milliseconds: Int(Date().timeIntervalSince(analysisStartedAt) * 1000))
        while cachedFullTrackOrder.count > Self.maximumCachedFullTracks {
            let evicted = cachedFullTrackOrder.removeFirst()
            cachedFullTrackAnalyses.removeValue(forKey: evicted)
        }
        // Per-segment results are already folded into the full-track analysis.
        cachedAnalyses = cachedAnalyses.filter { $0.key.trackKey != request.trackKey }
        cachedAnalysisOrder.removeAll { $0.trackKey == request.trackKey }
        return analysis
    }

    /// Window starts for seam coverage (fix222 item 11):
    /// every window under 120 s; the first two and last
    /// two 32 s windows at or above it. Tail starts are
    /// aligned to the 50 fps frame grid so merged beat
    /// times keep frame accuracy, and overlapping starts
    /// (120–128 s tracks) are dropped.
    private static func seamWindowStarts(
        duration: TimeInterval
    ) -> [TimeInterval] {
        let window = BeatNet017FeatureExtractor.windowDuration
        func frameAligned(_ time: TimeInterval) -> TimeInterval {
            (time * 50).rounded() / 50
        }
        var starts: [TimeInterval]
        if duration < 120 {
            let count = max(
                Int(ceil(max(duration, 0.1) / window)), 1)
            starts = (0..<count).map { Double($0) * window }
        } else {
            starts = [
                0, window,
                frameAligned(duration - 2 * window),
                frameAligned(duration - window),
            ]
        }
        var result: [TimeInterval] = []
        for start in starts.sorted() {
            if let last = result.last, start < last + window - 0.001 {
                continue
            }
            result.append(start)
        }
        return result
    }

    /// Duration-and-confidence weighted BPM/confidence
    /// over segments, mirroring the merge weighting; used
    /// by the head/tail disagreement fallback.
    private static func weightedStats(
        _ segments: [AutoMix017TrackAnalysis],
        duration: TimeInterval
    ) -> (bpm: Double, confidence: Double) {
        var bpmWeightedSum = 0.0
        var bpmWeight = 0.0
        var confidenceWeightedSum = 0.0
        var confidenceWeight = 0.0
        for segment in segments {
            let segmentEnd = min(
                segment.regionStart
                    + BeatNet017FeatureExtractor.windowDuration,
                duration)
            let covered = max(segmentEnd - segment.regionStart, 0)
            let confidence = min(max(segment.confidence, 0), 1)
            let weight = covered * (0.25 + confidence * 0.75)
            bpmWeightedSum += segment.bpm * weight
            bpmWeight += weight
            confidenceWeightedSum += confidence * covered
            confidenceWeight += covered
        }
        return (
            bpm: bpmWeight > 0 ? bpmWeightedSum / bpmWeight : 0,
            confidence: confidenceWeight > 0
                ? confidenceWeightedSum / confidenceWeight : 0
        )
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
        // fix222 item 13: chunked streaming decode feeds
        // the extractor frame by frame; no whole-window
        // PCM array is materialized.
        let features = try await extractFeatures(
            for: request,
            startTime: regionStart,
            duration: min(
                BeatNet017FeatureExtractor.windowDuration,
                max(request.duration - regionStart, 0)
            )
        )
        try Task.checkCancellation()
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

    private func mergeSegments(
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

        let mergedBPM =
            bpmWeight > 0
            ? bpmWeightedSum / bpmWeight
            : segments.first?.bpm ?? 120
        let analyzedRanges = Self.mergedRanges(
            segments: segments, duration: duration)
        // Seam coverage gap (fix222 item 11): frames
        // between the head and tail spans are interpolated
        // so whole-track readers see plausible levels
        // instead of silence, and a regular beat grid at
        // the merged tempo carries beat indices (phrase
        // alignment) and the beat timeline across the
        // unanalyzed middle. Seam scoring itself only
        // reads inside the analyzed spans: outgoing
        // candidates sit in the tail span, incoming
        // candidates in the head span, and grid beats
        // score on interpolated frames, which carry no
        // boundary novelty, so they lose to real beats.
        if analyzedRanges.count > 1, mergedBPM > 0 {
            Self.fillCoverageGap(
                ranges: analyzedRanges,
                bpm: mergedBPM,
                frameCount: frameCount,
                energy: &energy,
                loudnessDecibels: &loudnessDecibels,
                lowFrequencyRatios: &lowFrequencyRatios,
                midFrequencyRatios: &midFrequencyRatios,
                highFrequencyRatios: &highFrequencyRatios,
                beats: &beats,
                downbeats: &downbeats)
        }

        return AutoMix017TrackAnalysis(
            bpm: mergedBPM,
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
                },
            analyzedRanges: analyzedRanges
        )
    }

    /// Contiguous decoded spans from the segment list.
    private static func mergedRanges(
        segments: [AutoMix017TrackAnalysis],
        duration: TimeInterval
    ) -> [AutoMix017AnalyzedRange] {
        var ranges: [AutoMix017AnalyzedRange] = []
        for segment in segments.sorted(by: { $0.regionStart < $1.regionStart }) {
            let start = segment.regionStart
            let end = min(
                start + BeatNet017FeatureExtractor.windowDuration,
                duration)
            guard end > start else { continue }
            if let last = ranges.last, start <= last.end + 0.001 {
                ranges[ranges.count - 1] = AutoMix017AnalyzedRange(
                    start: last.start, end: max(last.end, end))
            } else {
                ranges.append(AutoMix017AnalyzedRange(
                    start: start, end: end))
            }
        }
        return ranges
    }

    /// Fills the unanalyzed middle of a seam analysis:
    /// linear interpolation for the level/profile frames
    /// and a tempo grid for beats/downbeats anchored on
    /// the head span's last beat and downbeat phase.
    private static func fillCoverageGap(
        ranges: [AutoMix017AnalyzedRange],
        bpm: Double,
        frameCount: Int,
        energy: inout [Float],
        loudnessDecibels: inout [Float],
        lowFrequencyRatios: inout [Float],
        midFrequencyRatios: inout [Float],
        highFrequencyRatios: inout [Float],
        beats: inout [TimeInterval],
        downbeats: inout [TimeInterval]
    ) {
        let framesPerSecond = 50.0
        func interpolate(_ values: inout [Float], from: Int, to: Int) {
            guard from >= 0, to < values.count, to > from + 1 else { return }
            let startValue = values[from]
            let endValue = values[to]
            for frame in (from + 1)..<to {
                let progress = Float(frame - from) / Float(to - from)
                values[frame] = startValue + (endValue - startValue) * progress
            }
        }
        for index in 0..<(ranges.count - 1) {
            let gapStart = ranges[index].end
            let gapEnd = ranges[index + 1].start
            guard gapEnd > gapStart else { continue }
            let fromFrame = min(
                max(Int((gapStart * framesPerSecond).rounded()) - 1, 0),
                frameCount - 1)
            let toFrame = min(
                max(Int((gapEnd * framesPerSecond).rounded()), 0),
                frameCount - 1)
            interpolate(&energy, from: fromFrame, to: toFrame)
            interpolate(&loudnessDecibels, from: fromFrame, to: toFrame)
            interpolate(&lowFrequencyRatios, from: fromFrame, to: toFrame)
            interpolate(&midFrequencyRatios, from: fromFrame, to: toFrame)
            interpolate(&highFrequencyRatios, from: fromFrame, to: toFrame)

            // Beat grid: continue the head span's beat
            // count so phrase indices (beatIndex % 16)
            // stay approximately aligned at the seam.
            let sortedBeats = beats.sorted()
            guard let anchor = sortedBeats.last(where: { $0 < gapStart }),
                  let anchorIndex = sortedBeats.firstIndex(of: anchor)
            else { continue }
            let headDownbeats = downbeats.filter { $0 < gapStart }
            let phase = headDownbeats.last
                .flatMap { sortedBeats.firstIndex(of: $0) }
                .map { $0 % 4 } ?? 0
            let period = 60 / bpm
            var beatIndex = anchorIndex + 1
            var time = anchor + period
            while time < gapEnd - 0.001 {
                beats.append(time)
                if beatIndex % 4 == phase {
                    downbeats.append(time)
                }
                beatIndex += 1
                time += period
            }
        }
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
    /// Cyanic ships the precompiled `BeatNetBDA.mlmodelc` under
    /// `BeatNet/` in the SwiftPM resource bundle (Package.swift
    /// `.copy`). The legacy `BeatNetBDA.mlpackage` fallback was
    /// removed in the IPA slimming pass: it duplicated the same
    /// weights (803,588 bytes) and the compiled copy always ships
    /// alongside, so the runtime-compile path was unreachable in
    /// practice. A missing model still degrades gracefully via
    /// `AutoMix017AnalysisError.modelMissing`.
    nonisolated static var bundledModelURL: URL? {
        Bundle.module.url(
            forResource: "BeatNetBDA", withExtension: "mlmodelc", subdirectory: "BeatNet"
        ) ?? Bundle.module.url(forResource: "BeatNetBDA", withExtension: "mlmodelc")
            ?? Bundle.main.url(forResource: "BeatNetBDA", withExtension: "mlmodelc", subdirectory: "BeatNet")
            ?? Bundle.main.url(forResource: "BeatNetBDA", withExtension: "mlmodelc")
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

    /// Features for one window, decoded in chunks
    /// (fix222 item 13). A staged file answers first;
    /// otherwise the source decodes directly (remote
    /// assets range-read the window where the server
    /// allows) and only a direct-decode failure pays
    /// the whole-file staging download. Remote direct
    /// decode is window-bounded seam traffic and
    /// runs on metered paths (fix247); only the
    /// whole-file staging download stays gated, and
    /// its refusal falls back to the plain fade.
    /// Local and staged files cost no traffic.
    private func extractFeatures(
        for request: AutoMix017AnalysisRequest,
        startTime: TimeInterval,
        duration: TimeInterval
    ) async throws -> BeatNet017Features {
        if let stagedURL =
            stagedSourceURLs[request.trackKey],
           FileManager.default.fileExists(
               atPath: stagedURL.path
           ) {
            return try await extractFeatures(
                from: stagedURL,
                trackKey: request.trackKey,
                headers: [:],
                startTime: startTime,
                duration: duration
            )
        }

        // fix249 面B③ 本地缓存优先：音乐缓存已落盘
        // （播放镜像/预取完成件）时直接本地解码，零
        // 远程流量、也不受 staging 计量门影响。缓存件
        // 解码失败（文件被修剪/损坏）不吞错到底——
        // 落回下方远程直解/staging 既有路径，AutoMix
        // 行为不因缓存件坏掉而降级；取消照常上抛。
        if !request.source.url.isFileURL,
           let cachedURL = await MusicCacheManager.shared
               .anyCachedFileURL(playbackKey: request.trackKey) {
            do {
                return try await extractFeatures(
                    from: cachedURL,
                    trackKey: request.trackKey,
                    headers: [:],
                    startTime: startTime,
                    duration: duration
                )
            } catch {
                try Task.checkCancellation()
            }
        }

        // fix247: the remote direct-decode leg is
        // seam-essential and window-bounded (head/tail
        // ranges), so it runs on metered paths too —
        // gating it (fix241) plus the shared-prefetch
        // resolve gate killed every cellular seam.
        // The whole-file staging download below stays
        // metered-gated; if direct decode fails there,
        // the seam falls back to the plain fade.
        do {
            // fix249 面B②：源 headers 透传到远程 asset
            // （网易/QQ CDN 拒无头请求，此前分析直解
            // 裸连失败后整曲 staging 兜底，白付整曲流量）。
            return try await extractFeatures(
                from: request.source.url,
                trackKey: request.trackKey,
                headers: request.source.headers,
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
            return try await extractFeatures(
                from: stagedURL,
                trackKey: request.trackKey,
                headers: [:],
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

        // fix227 item 1: the analysis staging download
        // is prefetch-class work — on a metered path
        // it does not start, and the request itself
        // refuses expensive and constrained access as
        // the second lock. The transition falls back
        // to the plain fade; playback is not gated.
        if await CodaChainSourceResolver.shared.meteredNow {
            BatteryUsageStore.shared.recordMeteredGateSkip(
                gate: "分析下载")
            throw URLError(.dataNotAllowed)
        }
        var downloadRequest = URLRequest(url: request.source.url)
        downloadRequest.allowsExpensiveNetworkAccess = false
        downloadRequest.allowsConstrainedNetworkAccess = false
        // fix249 面B②：staging 下载同样透传源 headers，
        // 与直解 asset 同口径（拒无头请求的 CDN 不再
        // 让兜底腿也 403）。
        for (field, value) in request.source.headers {
            downloadRequest.setValue(value, forHTTPHeaderField: field)
        }

        let temporaryURL: URL
        let response: URLResponse
        do {
            (temporaryURL, response) =
                try await URLSession.shared.download(
                    for: downloadRequest
                )
        } catch let error as URLError
            where error.code == .cancelled {
            throw CancellationError()
        } catch {
            // fix222: analysis staging downloads count in
            // the analysisDownload bucket (face A API).
            BatteryUsageStore.shared.recordNetwork(
                bucket: .analysisDownload,
                bytesIn: 0, bytesOut: 0, failed: true)
            throw error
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

        let stagedBytes = Int64(
            (try? destinationURL.resourceValues(
                forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        BatteryUsageStore.shared.recordNetwork(
            bucket: .analysisDownload,
            bytesIn: stagedBytes, bytesOut: 0, failed: false)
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

    /// fix249 面B②③：取（或建）该 trackKey 的分析
    /// asset。远程 asset 带源 headers
    /// （字面量 key "AVURLAssetHTTPHeaderFieldsKey"，
    /// SDK 无公开常量，与播放格式探测同口径）；
    /// 本地文件不带。命中同 URL+headers
    /// 直接复用并刷新 LRU 序；cap 2 淘汰最旧。
    private func analysisAsset(
        trackKey: String,
        url: URL,
        headers: [String: String]
    ) -> AVURLAsset {
        if let cached = cachedAssets[trackKey],
           cached.url == url,
           cached.headers == headers {
            cachedAssetOrder.removeAll { $0 == trackKey }
            cachedAssetOrder.append(trackKey)
            return cached.asset
        }
        let options: [String: Any]? =
            !url.isFileURL && !headers.isEmpty
            ? ["AVURLAssetHTTPHeaderFieldsKey": headers]
            : nil
        let asset = AVURLAsset(url: url, options: options)
        cachedAssets[trackKey] = CachedAnalysisAsset(
            url: url, headers: headers, asset: asset)
        cachedAssetOrder.removeAll { $0 == trackKey }
        cachedAssetOrder.append(trackKey)
        while cachedAssetOrder.count > Self.maximumCachedAssets {
            let evicted = cachedAssetOrder.removeFirst()
            cachedAssets.removeValue(forKey: evicted)
        }
        return asset
    }

    /// Streams one window through the feature extractor
    /// (fix222 item 13): each sample buffer's PCM is fed
    /// to the streaming session and released, so peak
    /// PCM residency is one buffer plus one frame window
    /// instead of the whole 32 s window.
    private func extractFeatures(
        from url: URL,
        trackKey: String,
        headers: [String: String],
        startTime: TimeInterval,
        duration: TimeInterval
    ) async throws -> BeatNet017Features {
        // fix241: remote direct-decode traffic counts
        // in the analysisDownload bucket (it was
        // invisible before — heat audit B3). AVURLAsset
        // exposes no transferred-byte count, so bytes
        // are the window estimate from the track's
        // estimated data rate; a CDN without Range
        // support can transfer more than the estimate,
        // never less than the window itself. Local and
        // staged files record nothing.
        var directDecodeCompleted = false
        var estimatedWindowBytes: Int64 = 0
        defer {
            if !url.isFileURL, !Task.isCancelled {
                BatteryUsageStore.shared.recordNetwork(
                    bucket: .analysisDownload,
                    bytesIn: directDecodeCompleted
                        ? estimatedWindowBytes : 0,
                    bytesOut: 0,
                    failed: !directDecodeCompleted)
            }
        }
        let asset = analysisAsset(
            trackKey: trackKey, url: url, headers: headers)
        let tracks = try await asset.loadTracks(
            withMediaType: .audio
        )
        guard let track = tracks.first else {
            throw AutoMix017AnalysisError.audioTrackMissing
        }
        if !url.isFileURL {
            let dataRate = (try? await track.load(
                .estimatedDataRate)) ?? 0
            if dataRate > 0 {
                estimatedWindowBytes = Int64(
                    Double(dataRate) * max(duration, 0) / 8)
            }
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

        let session = try loadFeatureExtractor().makeStreamingSession()
        var receivedSamples = 0
        while reader.status == .reading {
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
            let count = totalLength / MemoryLayout<Float>.stride
            guard count > 0 else { continue }
            receivedSamples += count
            let floats = UnsafeRawPointer(dataPointer)
                .assumingMemoryBound(to: Float.self)
            session.append(UnsafeBufferPointer(
                start: floats, count: count))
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
        guard receivedSamples > 0 else {
            throw AutoMix017AnalysisError.invalidAudioBuffer
        }
        let features = session.finish()
        directDecodeCompleted = true
        return features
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

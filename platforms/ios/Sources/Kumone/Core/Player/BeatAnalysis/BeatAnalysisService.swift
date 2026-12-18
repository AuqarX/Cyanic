import Foundation

/// BeatNet beat analysis for the now-playing flowing-light background.
///
/// Cyanic facade over the ported MeloX `AutoMixAudioAnalyzer`: runs the
/// full-track analysis off the main actor and decodes it into a
/// `PlaybackBeatTimeline` whose `vignettePulse(at:)` drives the
/// rhythmic vignette. Analysis results are cached per song key and
/// duration, so replaying a track reuses its timeline without
/// re-decoding audio. Cancellation propagates from the caller's task
/// into the analyzer, which checks for cancellation between analysis
/// segments and while decoding samples.
actor BeatAnalysisService {
    static let shared = BeatAnalysisService()

    private struct TimelineCacheKey: Hashable {
        let songKey: String
        let durationMilliseconds: Int
    }

    /// LRU bound for decoded timelines; the order array
    /// runs least- to most-recently used.
    private static let timelineCacheLimit = 8

    private let analyzer = AutoMixAudioAnalyzer()
    private var cachedTimelines: [TimelineCacheKey: PlaybackBeatTimeline] = [:]
    private var timelineCacheOrder: [TimelineCacheKey] = []

    /// Analyzes a track and returns its beat timeline.
    ///
    /// Every failure throws, mirroring MeloX's `PlayerStore`, so
    /// callers handle them uniformly by catching and falling back to
    /// no vignette: an unusable analysis throws
    /// `AutoMixAnalysisError.invalidModelOutput`, and a missing or
    /// uncompilable model throws `AutoMixAnalysisError.modelMissing`.
    /// The optional return is part of the shared contract; this
    /// implementation returns a timeline or throws.
    ///
    /// - Parameters:
    ///   - songKey: Stable per-track cache key (for example a
    ///     platform-prefixed track identifier).
    ///   - sourceURL: Playable audio URL; remote URLs are downloaded to
    ///     a staged temporary file before analysis, file URLs are read
    ///     in place.
    ///   - duration: Track duration in seconds; callers should pass
    ///     the known duration so every 32-second segment is analyzed.
    func analyze(
        songKey: String,
        sourceURL: URL,
        duration: TimeInterval
    ) async throws -> PlaybackBeatTimeline? {
        let cacheKey = TimelineCacheKey(
            songKey: songKey,
            durationMilliseconds: Int(
                (max(duration, 0) * 1_000).rounded()
            )
        )
        if let cached = cachedTimelines[cacheKey] {
            touchTimelineCacheKey(cacheKey)
            return cached
        }

        // Disk tier (Coda borrow #7): analyses persist in
        // their own store, decoupled from the audio cache,
        // so a relaunch reuses the timeline without
        // re-decoding. An entry that no longer builds a
        // timeline is dropped and analyzed fresh.
        if let stored = await AnalysisCacheStore.shared.load(
            songKey: songKey,
            durationMilliseconds: cacheKey.durationMilliseconds
        ) {
            if let timeline = PlaybackBeatTimeline(analysis: stored) {
                storeTimeline(timeline, for: cacheKey)
                return timeline
            }
            await AnalysisCacheStore.shared.remove(
                songKey: songKey,
                durationMilliseconds: cacheKey.durationMilliseconds
            )
        }

        guard let analysis = await trackAnalysis(
            songKey: songKey, sourceURL: sourceURL, duration: duration
        ) else {
            // A cancelled analysis must surface as
            // cancellation, not as a decode failure that
            // triggers a whole-track retry (review P1-5).
            try Task.checkCancellation()
            throw AutoMixAnalysisError.invalidModelOutput
        }
        try Task.checkCancellation()
        guard let timeline = PlaybackBeatTimeline(
            analysis: analysis
        ) else {
            throw AutoMixAnalysisError.invalidModelOutput
        }
        storeTimeline(timeline, for: cacheKey)
        return timeline
    }

    /// Full-track analysis for AutoMix transition planning
    /// (Coda borrow #9): same disk tier as the beat
    /// timeline, nil instead of throwing so the planner
    /// can fall back cleanly.
    func analysisForTransition(
        songKey: String,
        sourceURL: URL,
        duration: TimeInterval
    ) async -> AutoMixTrackAnalysis? {
        await trackAnalysis(songKey: songKey, sourceURL: sourceURL, duration: duration)
    }

    /// Disk-tier lookup only (no decode, no download):
    /// lets playback apply the resident loudness gain at
    /// track start when a previous analysis exists.
    func cachedAnalysis(
        songKey: String,
        duration: TimeInterval
    ) async -> AutoMixTrackAnalysis? {
        await AnalysisCacheStore.shared.load(
            songKey: songKey,
            durationMilliseconds: Int((max(duration, 0) * 1_000).rounded()))
    }

    private func trackAnalysis(
        songKey: String,
        sourceURL: URL,
        duration: TimeInterval
    ) async -> AutoMixTrackAnalysis? {
        let durationMilliseconds = Int((max(duration, 0) * 1_000).rounded())
        if let stored = await AnalysisCacheStore.shared.load(
            songKey: songKey,
            durationMilliseconds: durationMilliseconds
        ) {
            return stored
        }
        let request = AutoMixAnalysisRequest(
            songKey: songKey,
            sourceURL: sourceURL,
            duration: duration,
            isDownloaded: sourceURL.isFileURL
        )
        guard let analysis = try? await analyzer.analyzeFullTrack(request) else {
            return nil
        }
        await AnalysisCacheStore.shared.store(
            analysis,
            songKey: songKey,
            durationMilliseconds: durationMilliseconds
        )
        return analysis
    }

    func clearCache() async {
        cachedTimelines.removeAll()
        timelineCacheOrder.removeAll()
        await AnalysisCacheStore.shared.clear()
        await analyzer.clearCache()
    }

    private func touchTimelineCacheKey(
        _ key: TimelineCacheKey
    ) {
        timelineCacheOrder.removeAll { $0 == key }
        timelineCacheOrder.append(key)
    }

    private func storeTimeline(
        _ timeline: PlaybackBeatTimeline,
        for key: TimelineCacheKey
    ) {
        cachedTimelines[key] = timeline
        touchTimelineCacheKey(key)
        while timelineCacheOrder.count
            > Self.timelineCacheLimit {
            let evicted = timelineCacheOrder.removeFirst()
            cachedTimelines.removeValue(forKey: evicted)
        }
    }
}

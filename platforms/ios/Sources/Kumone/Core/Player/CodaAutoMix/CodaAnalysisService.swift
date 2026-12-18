import Foundation

/// Cyanic's analysis front door for the ported Coda AutoMix:
/// `AnalysisStore` first (free), then Coda's `TrackAnalyzer`
/// over a local file. Coda analyzes files only, so a remote
/// source is staged to a temporary download first — the same
/// shape Cyanic's previous analyzer used — and the result is
/// persisted in the store keyed by track alone, upgrading by
/// quality level exactly as Coda's store precedence dictates.
actor CodaAnalysisService {
    static let shared = CodaAnalysisService()

    /// In-flight analyses by track key, so the outgoing and
    /// incoming lookups for one seam never analyze twice.
    private var inFlight: [String: Task<TrackAnalysis?, Never>] = [:]

    /// Session-level negative cache: track keys whose
    /// computed analysis failed the plausibility gate for
    /// a given expected duration (catalogue metadata
    /// overstating the real length). Without it every
    /// prepare tick would re-download and re-analyze.
    private var implausibleKeys: Set<String> = []

    private func implausibleKey(trackKey: String,
                                expectedDuration: TimeInterval?) -> String? {
        guard let expectedDuration, expectedDuration >= 60 else { return nil }
        return "\(trackKey)|\(Int(expectedDuration))"
    }

    /// The analysis for `trackKey`, from the store when present,
    /// otherwise computed from `sourceURL` (a local file is
    /// analyzed in place; a remote URL is staged when
    /// `allowDownload`). Nil when no source is available or the
    /// analysis fails — the planner's no-analysis path is the
    /// caller's fallback, as in Coda.
    func analysis(trackKey: String, sourceURL: URL?,
                  level: String, source: String,
                  allowDownload: Bool,
                  expectedDuration: TimeInterval? = nil) async -> TrackAnalysis? {
        if let stored = await AnalysisStore.shared.loadAnalysis(forTrackKey: trackKey) {
            if Self.plausible(stored, expectedDuration: expectedDuration) {
                return stored
            }
            // A stored record that cannot belong to this
            // track (a trial fragment persisted before the
            // plausibility gate, or a key collision) would
            // otherwise block re-analysis forever: drop it
            // and fall through to a fresh computation.
            await AnalysisStore.shared.removeAnalysis(forTrackKey: trackKey)
        }
        if let existing = inFlight[trackKey] {
            // A joined computation may have run against a
            // trial fragment for the same key; it only counts
            // for this caller when it is plausible for the
            // full track this caller asked about.
            guard let joined = await existing.value,
                  Self.plausible(joined, expectedDuration: expectedDuration) else {
                return nil
            }
            return joined
        }
        if let negativeKey = implausibleKey(
            trackKey: trackKey, expectedDuration: expectedDuration),
           implausibleKeys.contains(negativeKey) {
            return nil
        }
        guard let sourceURL else { return nil }
        if !sourceURL.isFileURL, !allowDownload { return nil }
        let task = Task<TrackAnalysis?, Never> {
            await Self.compute(sourceURL: sourceURL, allowDownload: allowDownload)
        }
        inFlight[trackKey] = task
        let result = await task.value
        inFlight[trackKey] = nil
        // A 30 s trial fragment analyzes as a 30 s track; storing
        // it would poison every later lookup for the full song
        // (the planner's duration gate would gapless forever).
        guard let result, Self.plausible(result, expectedDuration: expectedDuration) else {
            if result != nil,
               let negativeKey = implausibleKey(
                trackKey: trackKey, expectedDuration: expectedDuration) {
                implausibleKeys.insert(negativeKey)
            }
            return nil
        }
        await AnalysisStore.shared.storeAnalysis(
            result, forTrackKey: trackKey, level: level, source: source)
        return result
    }

    /// Whether an analysis can belong to a track of
    /// `expectedDuration`: trial fragments (30 s served for a
    /// full-length catalogue entry) fail this and are neither
    /// stored nor served from the store.
    nonisolated static func plausible(_ analysis: TrackAnalysis,
                                      expectedDuration: TimeInterval?) -> Bool {
        guard let expectedDuration, expectedDuration >= 60 else { return true }
        return analysis.duration >= expectedDuration * 0.6
            && analysis.duration > 35
    }

    /// Store-only lookup (queue-order pool scans, home-gain
    /// restore): never downloads, never analyzes.
    func storedAnalysis(trackKey: String,
                        expectedDuration: TimeInterval? = nil) async -> TrackAnalysis? {
        guard let stored = await AnalysisStore.shared.loadAnalysis(forTrackKey: trackKey) else {
            return nil
        }
        guard Self.plausible(stored, expectedDuration: expectedDuration) else {
            await AnalysisStore.shared.removeAnalysis(forTrackKey: trackKey)
            return nil
        }
        return stored
    }

    /// Drops every stored Coda analysis (storage page).
    func clearAll() async {
        implausibleKeys.removeAll()
        await AnalysisStore.shared.clear()
    }

    func totalUsageBytes() async -> Int64 {
        await AnalysisStore.shared.totalUsageBytes()
    }

    // MARK: - Computation

    private static func compute(sourceURL: URL, allowDownload: Bool) async -> TrackAnalysis? {
        var localURL = sourceURL
        var stagedURL: URL?
        if !sourceURL.isFileURL {
            guard allowDownload,
                  let staged = await stageDownload(sourceURL) else { return nil }
            stagedURL = staged
            localURL = staged
        }
        defer {
            if let stagedURL { try? FileManager.default.removeItem(at: stagedURL) }
        }
        return await Task.detached(priority: .utility) {
            try? TrackAnalyzer.analyze(fileAt: localURL)
        }.value
    }

    /// Downloads `url` to a temporary file for analysis. The
    /// staged copy is deleted by the caller; playback bytes
    /// proper live in the music cache, not here.
    private static func stageDownload(_ url: URL) async -> URL? {
        do {
            let (downloaded, response) = try await URLSession.shared.download(from: url)
            if let http = response as? HTTPURLResponse,
               !(200..<300).contains(http.statusCode) {
                try? FileManager.default.removeItem(at: downloaded)
                return nil
            }
            let ext = url.pathExtension.isEmpty ? "mp3" : url.pathExtension
            let staged = FileManager.default.temporaryDirectory
                .appendingPathComponent("coda-analysis-\(UUID().uuidString).\(ext)")
            try FileManager.default.moveItem(at: downloaded, to: staged)
            return staged
        } catch {
            return nil
        }
    }
}

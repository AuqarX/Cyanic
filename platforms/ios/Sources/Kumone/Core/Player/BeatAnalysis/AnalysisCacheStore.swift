import CryptoKit
import Foundation

/// Persistent store for full-track BeatNet/AutoMix analyses
/// (Coda borrow #7: analysis/audio cache decoupling).
///
/// Analyses live in their own directory with their own size
/// cap and LRU eviction, independent of the music cache:
/// clearing or trimming cached audio never drops an analysis,
/// and clearing analyses never touches audio files. A stored
/// analysis survives relaunch, so replaying a track reuses its
/// beat timeline without re-decoding audio.
actor AnalysisCacheStore {
    static let shared = AnalysisCacheStore()

    static let directoryName = "analysis-cache"

    /// Separate budget from the music cache: a full-track
    /// analysis is a few hundred KB of per-frame arrays, so
    /// 64 MB holds well over a hundred tracks.
    private static let limitBytes: Int64 = 64 * 1024 * 1024
    private static let limitCount = 128
    /// v2 adds the B-tier fields (chroma, keys, phrase
    /// boundaries, audible extent, integrated loudness);
    /// v1 entries lack chroma and are re-analyzed.
    private static let currentVersion = 2

    struct Summary: Sendable {
        let byteCount: Int64
        let count: Int
    }

    private struct StoredAnalysis: Codable {
        let version: Int
        let songKey: String
        let durationMilliseconds: Int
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
        let featureMaximum: Float
        let featureMean: Float
        let featureNonzeroValueCount: Int
        let featureFiniteValueCount: Int
        let featureValueCount: Int
        let finalAllZeroSegmentCount: Int
        let analyzedSegmentCount: Int
        let chroma: [Float]
        let headKeyTonic: Int?
        let headKeyIsMinor: Bool?
        let headKeyConfidence: Double?
        let tailKeyTonic: Int?
        let tailKeyIsMinor: Bool?
        let tailKeyConfidence: Double?
        let phraseBoundaries: [TimeInterval]
        let effectiveStartSeconds: TimeInterval
        let effectiveEndSeconds: TimeInterval
        let integratedLoudnessDB: Double
    }

    private let fileManager = FileManager.default

    nonisolated static var directory: URL {
        let support = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.temporaryDirectory
        return support
            .appendingPathComponent("EchoMusic", isDirectory: true)
            .appendingPathComponent(directoryName, isDirectory: true)
    }

    func load(
        songKey: String,
        durationMilliseconds: Int
    ) -> AutoMixTrackAnalysis? {
        let url = fileURL(songKey: songKey, durationMilliseconds: durationMilliseconds)
        guard let data = try? Data(contentsOf: url),
              let stored = try? JSONDecoder().decode(StoredAnalysis.self, from: data),
              stored.version == Self.currentVersion,
              stored.songKey == songKey,
              stored.durationMilliseconds == durationMilliseconds else {
            return nil
        }
        // LRU touch: a hit makes this the most recent entry.
        try? fileManager.setAttributes(
            [.modificationDate: Date()],
            ofItemAtPath: url.path
        )
        return AutoMixTrackAnalysis(
            bpm: stored.bpm,
            confidence: stored.confidence,
            beats: stored.beats,
            downbeats: stored.downbeats,
            regionStart: stored.regionStart,
            normalizedEnergy: stored.normalizedEnergy,
            loudnessDecibels: stored.loudnessDecibels,
            lowFrequencyRatios: stored.lowFrequencyRatios,
            midFrequencyRatios: stored.midFrequencyRatios,
            highFrequencyRatios: stored.highFrequencyRatios,
            spectralNovelty: stored.spectralNovelty,
            modelBeatActivations: stored.modelBeatActivations,
            modelDownbeatActivations: stored.modelDownbeatActivations,
            featureStatistics: BeatNetFeatureStatistics(
                maximum: stored.featureMaximum,
                mean: stored.featureMean,
                nonzeroValueCount: stored.featureNonzeroValueCount,
                finiteValueCount: stored.featureFiniteValueCount,
                valueCount: stored.featureValueCount
            ),
            finalAllZeroSegmentCount: stored.finalAllZeroSegmentCount,
            analyzedSegmentCount: stored.analyzedSegmentCount,
            chroma: stored.chroma,
            headKey: Self.keyEstimate(
                tonic: stored.headKeyTonic,
                isMinor: stored.headKeyIsMinor,
                confidence: stored.headKeyConfidence),
            tailKey: Self.keyEstimate(
                tonic: stored.tailKeyTonic,
                isMinor: stored.tailKeyIsMinor,
                confidence: stored.tailKeyConfidence),
            phraseBoundaries: stored.phraseBoundaries,
            effectiveStartSeconds: stored.effectiveStartSeconds,
            effectiveEndSeconds: stored.effectiveEndSeconds,
            integratedLoudnessDB: stored.integratedLoudnessDB
        )
    }

    private static func keyEstimate(
        tonic: Int?,
        isMinor: Bool?,
        confidence: Double?
    ) -> AutoMixKeyEstimate? {
        guard let tonic, let isMinor, let confidence else { return nil }
        return AutoMixKeyEstimate(
            tonic: tonic, isMinor: isMinor, confidence: confidence)
    }

    func store(
        _ analysis: AutoMixTrackAnalysis,
        songKey: String,
        durationMilliseconds: Int
    ) {
        let stored = StoredAnalysis(
            version: Self.currentVersion,
            songKey: songKey,
            durationMilliseconds: durationMilliseconds,
            bpm: analysis.bpm,
            confidence: analysis.confidence,
            beats: analysis.beats,
            downbeats: analysis.downbeats,
            regionStart: analysis.regionStart,
            normalizedEnergy: analysis.normalizedEnergy,
            loudnessDecibels: analysis.loudnessDecibels,
            lowFrequencyRatios: analysis.lowFrequencyRatios,
            midFrequencyRatios: analysis.midFrequencyRatios,
            highFrequencyRatios: analysis.highFrequencyRatios,
            spectralNovelty: analysis.spectralNovelty,
            modelBeatActivations: analysis.modelBeatActivations,
            modelDownbeatActivations: analysis.modelDownbeatActivations,
            featureMaximum: analysis.featureStatistics.maximum,
            featureMean: analysis.featureStatistics.mean,
            featureNonzeroValueCount: analysis.featureStatistics.nonzeroValueCount,
            featureFiniteValueCount: analysis.featureStatistics.finiteValueCount,
            featureValueCount: analysis.featureStatistics.valueCount,
            finalAllZeroSegmentCount: analysis.finalAllZeroSegmentCount,
            analyzedSegmentCount: analysis.analyzedSegmentCount,
            chroma: analysis.chroma,
            headKeyTonic: analysis.headKey?.tonic,
            headKeyIsMinor: analysis.headKey?.isMinor,
            headKeyConfidence: analysis.headKey?.confidence,
            tailKeyTonic: analysis.tailKey?.tonic,
            tailKeyIsMinor: analysis.tailKey?.isMinor,
            tailKeyConfidence: analysis.tailKey?.confidence,
            phraseBoundaries: analysis.phraseBoundaries,
            effectiveStartSeconds: analysis.effectiveStartSeconds,
            effectiveEndSeconds: analysis.effectiveEndSeconds,
            integratedLoudnessDB: analysis.integratedLoudnessDB
        )
        guard let data = try? JSONEncoder().encode(stored) else { return }
        try? fileManager.createDirectory(
            at: Self.directory,
            withIntermediateDirectories: true
        )
        let url = fileURL(songKey: songKey, durationMilliseconds: durationMilliseconds)
        try? data.write(to: url, options: [.atomic])
        prune(keeping: url)
    }

    func remove(songKey: String, durationMilliseconds: Int) {
        try? fileManager.removeItem(
            at: fileURL(songKey: songKey, durationMilliseconds: durationMilliseconds)
        )
    }

    func clear() {
        try? fileManager.removeItem(at: Self.directory)
    }

    func summary() -> Summary {
        let entries = entryFiles()
        return Summary(
            byteCount: entries.reduce(Int64.zero) { $0 + $1.size },
            count: entries.count
        )
    }

    // MARK: - Files

    private struct EntryFile {
        let url: URL
        let size: Int64
        let modified: Date
    }

    private func fileURL(songKey: String, durationMilliseconds: Int) -> URL {
        let material = "\(songKey)|\(durationMilliseconds)"
        let digest = SHA256.hash(data: Data(material.utf8))
        let name = digest.map { String(format: "%02x", $0) }.joined()
        return Self.directory.appendingPathComponent("\(name).json")
    }

    private func entryFiles() -> [EntryFile] {
        guard let children = try? fileManager.contentsOfDirectory(
            at: Self.directory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        return children.compactMap { url in
            guard url.pathExtension.lowercased() == "json",
                  let values = try? url.resourceValues(forKeys: [
                      .fileSizeKey, .contentModificationDateKey
                  ]) else { return nil }
            return EntryFile(
                url: url,
                size: Int64(values.fileSize ?? 0),
                modified: values.contentModificationDate ?? .distantPast
            )
        }
    }

    /// Evicts least-recently-used analyses until both the byte
    /// cap and the count cap hold. The just-written entry is
    /// never evicted by its own store.
    private func prune(keeping protected: URL) {
        var entries = entryFiles().sorted { $0.modified < $1.modified }
        var total = entries.reduce(Int64.zero) { $0 + $1.size }
        while total > Self.limitBytes || entries.count > Self.limitCount {
            guard let victim = entries.first(where: { $0.url != protected }) else { break }
            try? fileManager.removeItem(at: victim.url)
            total -= victim.size
            entries.removeAll { $0.url == victim.url }
        }
    }
}

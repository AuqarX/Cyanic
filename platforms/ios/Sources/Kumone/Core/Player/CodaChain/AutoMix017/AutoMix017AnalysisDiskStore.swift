// SPDX-License-Identifier: GPL-3.0-only
// Cyanic analysis-cache adaptation for the Coda 0.1.7 AutoMix port.
//
// Follows the existing Cyanic `AnalysisStore`口径 (CodaAutoMix):
// Application Support, keyed by `Track.playbackKey` (filed under a
// SHA-256 of the key), quality-independent lookup with a
// higher-quality-replaces-lower precedence ladder, and a version
// stamp so stale analyses re-analyze instead of being trusted.
//
// Migration note: the old chain's `TrackAnalysis` records (in
// `EchoMusic/CodaAnalysis`) are a different type from 0.1.7's
// `AutoMix017TrackAnalysis` and are not field-convertible (the old
// type carries key/vocal/stem features BeatNet never computed), so
// 017 records live in their own directory (`CodaAnalysis017`) and
// tracks re-analyze once on first play under the new chain. The old
// directory is left untouched until the integration stage retires
// the old chain, at which point it can be deleted wholesale.

import CryptoKit
import Foundation

actor AutoMix017AnalysisDiskStore {
    static let shared = AutoMix017AnalysisDiskStore()

    /// Bump when the analysis semantics change; older files miss.
    static let currentVersion = 1

    struct Record: Codable, Sendable {
        var version: Int
        var analysis: AutoMix017TrackAnalysis
        /// Served quality level the audio was analyzed at.
        var level: String
    }

    /// Cyanic `AudioQuality` raw values, cheapest first (same ladder
    /// as `AnalysisStore`). Unknown names sort last.
    private static let levelLadder = [
        "standard", "higher", "exhigh", "lossless", "hires",
        "surround", "dolby", "atmos", "master",
    ]

    static func levelRank(_ level: String) -> Int {
        levelLadder.firstIndex(of: level) ?? levelLadder.count
    }

    /// Filesystem-safe stem for a playback key (SHA-256 hex), shared
    /// with the analyzer's staging filenames.
    nonisolated static func fileStem(forTrackKey key: String) -> String {
        SHA256.hash(data: Data(key.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private let directory: URL
    private let decoder = JSONDecoder()
    private let encoder = JSONEncoder()

    private init() {
        let support = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first ?? FileManager.default.temporaryDirectory
        directory = support
            .appendingPathComponent("EchoMusic", isDirectory: true)
            .appendingPathComponent("CodaAnalysis017", isDirectory: true)
        ensureDirectory()
    }

    /// Test seam: an isolated store over a temporary directory.
    init(directory: URL) {
        self.directory = directory
        ensureDirectory()
    }

    // MARK: - Lookup

    /// The analysis for this track at any quality level, or nil on a
    /// miss (absent, unreadable, or stale version).
    func loadAnalysis(forTrackKey key: String) -> AutoMix017TrackAnalysis? {
        record(forTrackKey: key)?.analysis
    }

    /// Every stored analysis for the given tracks — the free half of
    /// the smart-order candidate pool (item ⑨).
    func analyses(forTrackKeys keys: Set<String>) -> [String: AutoMix017TrackAnalysis] {
        guard !keys.isEmpty else { return [:] }
        var found: [String: AutoMix017TrackAnalysis] = [:]
        for key in keys {
            if let record = record(forTrackKey: key) { found[key] = record.analysis }
        }
        return found
    }

    // MARK: - Writing

    /// Persists an analysis, keeping whichever of the two was
    /// computed from better audio. A stale-version file always loses.
    func storeAnalysis(_ analysis: AutoMix017TrackAnalysis,
                       forTrackKey key: String, level: String) {
        if let existing = record(forTrackKey: key),
           Self.levelRank(existing.level) > Self.levelRank(level) {
            return
        }
        let record = Record(version: Self.currentVersion,
                            analysis: analysis, level: level)
        guard let data = try? encoder.encode(record) else { return }
        try? data.write(to: fileURL(forTrackKey: key), options: [.atomic])
    }

    // MARK: - Maintenance

    func totalUsageBytes() -> Int64 {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        return urls.reduce(0) { sum, url in
            sum + Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
    }

    func clearAll() {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil) else { return }
        for url in urls { try? FileManager.default.removeItem(at: url) }
    }

    // MARK: - Internals

    private func record(forTrackKey key: String) -> Record? {
        guard let data = try? Data(contentsOf: fileURL(forTrackKey: key)),
              let record = try? decoder.decode(Record.self, from: data),
              record.version == Self.currentVersion else { return nil }
        return record
    }

    private func fileURL(forTrackKey key: String) -> URL {
        directory.appendingPathComponent("\(Self.fileStem(forTrackKey: key)).json")
    }

    private func ensureDirectory() {
        try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
    }
}

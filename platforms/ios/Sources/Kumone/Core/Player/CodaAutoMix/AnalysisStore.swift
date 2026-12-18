// SPDX-License-Identifier: AGPL-3.0-or-later
// Ported from Coda (https://github.com/GJY1026/Coda, HEAD 6bcc56c)
// AutoMix implementation, adapted for Cyanic's iOS playback pipeline.
// Original file: Sources/Coda/Core/Storage/AnalysisStore.swift
//
// Cyanic adaptation: Coda keys analyses by its integer track ID;
// Cyanic tracks are keyed by `playbackKey` (platform-scoped string),
// so records are filed under a SHA-256 of the playback key and the
// quality ladder follows Cyanic's `AudioQuality` tiers. The store
// semantics are Coda's: quality-independent lookup, higher-quality
// analyses replace lower-quality ones, stale versions re-analyze.

import CryptoKit
import Foundation

/// Persistent, quality-independent home for `TrackAnalysis` (spec §3).
///
/// An analysis is ~17 KB of expensive work, so it deliberately does not live
/// in the audio LRU cache: it sits in **Application Support**, survives the
/// audio being evicted or cleared, and is keyed by track alone.
///
/// Keying by track rather than by playback source matters twice over. A track
/// analyzed at `standard` for queue scoring and later played at `exhigh`
/// would otherwise be analyzed twice, and an exact-key lookup would miss the
/// other level's perfectly good result. Each file records which level and
/// source it was computed from, and a higher-quality analysis replaces a
/// lower-quality one — never the other way round. A caller playing at `hires`
/// is welcome to a `standard` analysis (it is good enough to plan with) and
/// may re-analyze and store, which upgrades the file for everyone after it.
actor AnalysisStore {
    static let shared = AnalysisStore()

    /// One track's analysis plus the provenance the precedence rule needs.
    ///
    /// `TrackAnalysis` is nested rather than flattened so its own `Codable`
    /// keeps working unchanged, and a future field added here cannot collide
    /// with one added there.
    struct Record: Codable, Sendable {
        var analysis: TrackAnalysis
        /// Served quality level the audio was analyzed at, e.g. "exhigh".
        var level: String
        /// Playback source the analysis was computed from, e.g. "netease".
        var source: String
    }

    /// Quality levels cheapest first, in Cyanic's `AudioQuality` raw
    /// values. Unknown names sort last, so a level this build has never
    /// heard of is treated as the best thing on disk rather than silently
    /// preferred against.
    private static let levelLadder = [
        "standard", "higher", "exhigh", "lossless", "hires",
        "surround", "dolby", "atmos", "master",
    ]

    static func levelRank(_ level: String) -> Int {
        levelLadder.firstIndex(of: level) ?? levelLadder.count
    }

    private let directory: URL
    /// One codec pair for the actor's lifetime: every record shares the same
    /// (default) configuration, so per-call instances were pure allocation.
    private let decoder = JSONDecoder()
    private let encoder = JSONEncoder()

    private init() {
        let support = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.temporaryDirectory
        directory = support
            .appendingPathComponent("EchoMusic", isDirectory: true)
            .appendingPathComponent("CodaAnalysis", isDirectory: true)
    }

    /// Test seam: an isolated store over a temporary directory.
    init(directory: URL) {
        self.directory = directory
        ensureDirectory()
    }

    // MARK: - Lookup

    /// The analysis for this track at **any** quality level, or nil on a miss
    /// (absent, unreadable, or written by an older analyzer version).
    func loadAnalysis(forTrackKey key: String) -> TrackAnalysis? {
        record(forTrackKey: key)?.analysis
    }

    /// Every stored analysis for the given tracks.
    ///
    /// This is the free half of the queue-order candidate pool: a track heard
    /// before has an analysis on disk, and asking for it costs no network
    /// call, no download and no analyzer pass.
    func analyses(forTrackKeys keys: Set<String>) -> [String: TrackAnalysis] {
        guard !keys.isEmpty else { return [:] }
        var found: [String: TrackAnalysis] = [:]
        for key in keys {
            if let record = record(forTrackKey: key) { found[key] = record.analysis }
        }
        return found
    }

    // MARK: - Writing

    /// Persists an analysis, keeping whichever of the two was computed from
    /// better audio. A stale-version file on disk always loses.
    func storeAnalysis(_ analysis: TrackAnalysis, forTrackKey key: String,
                       level: String, source: String) {
        write(Record(analysis: analysis, level: level, source: source), forTrackKey: key)
    }

    // MARK: - Maintenance

    /// Total bytes on disk. No limit is enforced: ~17 KB per track means even
    /// a library of thousands costs less than one lossless album.
    func totalUsageBytes() -> Int64 {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        return urls.reduce(0) { sum, url in
            sum + Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
    }

    /// Drops one track's record (self-heal for a stored
    /// analysis that no longer plausibly belongs to it).
    func removeAnalysis(forTrackKey key: String) {
        try? FileManager.default.removeItem(at: recordURL(forTrackKey: key))
    }

    /// Throws away every analysis. Deliberately separate from the audio cache's
    /// clearing: clearing playback bytes must not cost the expensive part.
    func clear() {
        try? FileManager.default.removeItem(at: directory)
        ensureDirectory()
    }

    // MARK: - Storage

    private func recordURL(forTrackKey key: String) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8))
        let name = digest.map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent("\(name).json")
    }

    private func record(forTrackKey key: String) -> Record? {
        guard let data = try? Data(contentsOf: recordURL(forTrackKey: key)),
              let record = try? decoder.decode(Record.self, from: data),
              record.analysis.version == TrackAnalysis.currentVersion else { return nil }
        return record
    }

    /// Just the fields the precedence check reads, so deciding whether to
    /// write does not pay for decoding a ~17 KB `TrackAnalysis` it throws away.
    private struct Head: Decodable {
        struct Analysis: Decodable { var version: Int }
        var analysis: Analysis
        var level: String
    }

    private func head(forTrackKey key: String) -> Head? {
        guard let data = try? Data(contentsOf: recordURL(forTrackKey: key)),
              let head = try? decoder.decode(Head.self, from: data),
              head.analysis.version == TrackAnalysis.currentVersion else { return nil }
        return head
    }

    /// The precedence rule, in one place: a record only lands if nothing
    /// usable is already there from equal-or-better audio.
    private func write(_ record: Record, forTrackKey key: String) {
        if let existing = head(forTrackKey: key),
           Self.levelRank(existing.level) > Self.levelRank(record.level) { return }
        ensureDirectory()
        guard let data = try? encoder.encode(record) else { return }
        try? data.write(to: recordURL(forTrackKey: key), options: .atomic)
    }

    private nonisolated func ensureDirectory() {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
}

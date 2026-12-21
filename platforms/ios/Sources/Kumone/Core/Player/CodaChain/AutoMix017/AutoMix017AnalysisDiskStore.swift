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
// tracks re-analyze once on first play under the new chain. The
// old chain is retired (fix223 item X1): the legacy directory is
// deleted wholesale at startup (see `removeLegacyDirectory`).

import CryptoKit
import Foundation

actor AutoMix017AnalysisDiskStore {
    static let shared = AutoMix017AnalysisDiskStore()

    /// Bump when the analysis semantics change; older files miss.
    /// Version 2 (fix222 item 11): seam coverage — head/tail
    /// spans with `analyzedRanges`; version 1 full-track
    /// records re-analyze once under the cheaper coverage.
    static let currentVersion = 2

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
        // fix223 item X1: startup maintenance — retire the
        // legacy `CodaAnalysis` directory wholesale and trim
        // the 017 store back inside its budget before the
        // session adds to it. Detached at utility priority:
        // directory enumeration must not sit on the first
        // analysis (or the first frame).
        let directory = self.directory
        let legacyDirectory = support
            .appendingPathComponent("EchoMusic", isDirectory: true)
            .appendingPathComponent("CodaAnalysis", isDirectory: true)
        Task.detached(priority: .utility) {
            Self.removeLegacyDirectory(at: legacyDirectory)
            Self.trimToBudget(
                in: directory, protectedStems: [])
        }
    }

    /// Deletes the pre-017 analysis directory (fix223 item
    /// X1). The old chain is retired and its records are not
    /// field-convertible, so nothing reads this directory;
    /// leaving it only inflates storage accounting.
    nonisolated private static func removeLegacyDirectory(at url: URL) {
        try? FileManager.default.removeItem(at: url)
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
        guard let record = record(forTrackKey: key) else { return nil }
        touchFileIfStale(forTrackKey: key)
        return record.analysis
    }

    /// Marks the tracks whose analyses the budget trim must
    /// never evict (fix223 item X1): the playing track and
    /// the prepared next track. The analyzer refreshes this
    /// on every analysis request, so the protected pair
    /// follows playback without a second bookkeeping site.
    func updateProtectedTrackKeys(_ keys: [String]) {
        protectedStems = Set(keys.map { Self.fileStem(forTrackKey: $0) })
    }

    private var protectedStems: Set<String> = []

    /// LRU touch (fix223 item X1): a hit older than a day
    /// refreshes its modification time so the budget trim
    /// evicts genuinely cold analyses, not frequently
    /// replayed ones. Throttled to one metadata write per
    /// file per day, mirroring the image disk cache.
    private func touchFileIfStale(forTrackKey key: String) {
        let url = fileURL(forTrackKey: key)
        guard let modified = (try? url.resourceValues(
            forKeys: [.contentModificationDateKey]))?.contentModificationDate,
            Date().timeIntervalSince(modified) > 86_400 else { return }
        try? FileManager.default.setAttributes(
            [.modificationDate: Date()], ofItemAtPath: url.path)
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
        // fix223 item X1: the just-stored analysis belongs
        // to the track playback is preparing; protect it
        // (and the previously protected pair) from the
        // next trim.
        protectedStems.insert(Self.fileStem(forTrackKey: key))
        if protectedStems.count > 4 {
            protectedStems = [Self.fileStem(forTrackKey: key)]
        }
        storesSinceTrim += 1
        if storesSinceTrim >= 50 {
            storesSinceTrim = 0
            // fix200：容量修剪受数据缓存自动清理开关
            // 门控（关时不自动删），并通知预算复查。
            if DataCacheSettings.autoCleanEnabled {
                trimToBudget()
            }
        }
#if os(iOS)
        CacheMaintenance.noteDataCacheWrite()
#endif
    }

    /// 磁盘容量上限（fix199）：分析按首保存约 17KB，
    /// 此前无上限、只增不减。200MB 约容一万首，
    /// 超限按修改时间淘汰最旧（被淘汰的歌下次播放
    /// 重新分析，分析缓存与歌曲文件解耦）。
    private static let diskBudgetBytes: Int64 = 200 * 1024 * 1024
    private var storesSinceTrim = 0

    func trimToBudget() {
        Self.trimToBudget(in: directory, protectedStems: protectedStems)
    }

    /// Budget trim (fix223 item X1): evicts oldest-first by
    /// modification time (hits touch stale files, so this
    /// is LRU in practice) until the store is back inside
    /// `diskBudgetBytes`. Protected stems — the playing
    /// and next tracks — are never evicted; if only
    /// protected files remain over budget, the trim stops
    /// rather than deleting an analysis playback is about
    /// to read.
    nonisolated private static func trimToBudget(
        in directory: URL, protectedStems: Set<String>
    ) {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]) else { return }
        var entries: [(url: URL, modified: Date, size: Int64)] = []
        var total: Int64 = 0
        for url in urls where url.pathExtension.lowercased() == "json" {
            let values = try? url.resourceValues(
                forKeys: [.contentModificationDateKey, .fileSizeKey])
            let size = Int64(values?.fileSize ?? 0)
            entries.append((url, values?.contentModificationDate ?? .distantPast, size))
            total += size
        }
        guard total > diskBudgetBytes else { return }
        entries.sort { $0.modified < $1.modified }
        for entry in entries {
            if total <= diskBudgetBytes { break }
            let stem = entry.url.deletingPathExtension().lastPathComponent
            if protectedStems.contains(stem) { continue }
            try? fm.removeItem(at: entry.url)
            total -= entry.size
        }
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

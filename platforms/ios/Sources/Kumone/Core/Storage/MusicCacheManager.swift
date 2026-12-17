#if os(iOS)
import AVFoundation
import Foundation
import Network
import UIKit

/// Persistent cache for streamed audio (build131 存储空间改造).
///
/// The playback chain previously kept no on-disk copy of streamed
/// songs: every replay re-resolved and re-downloaded the file.
/// This manager stores progressive audio files (official direct
/// links and LX-resolved direct links) under Application Support
/// keyed by `playbackKey + quality`, so a replay at the same
/// requested tier starts from the local file. HLS playlists and
/// responses whose container cannot be identified are not cached;
/// user downloads live in `DownloadManager` and never enter here.
///
/// Eviction is LRU on `lastPlayedAt`. The entry for the track
/// currently playing is never evicted by a trim.
actor MusicCacheManager {
    static let shared = MusicCacheManager()

    /// Path cost for the cache-download gate: a second full
    /// download of the playing track is only worth its radio
    /// time on an unmetered path (or in the foreground, where
    /// the user can see the trade). Updated by NWPathMonitor.
    private var pathIsExpensive = false
    private var pathIsConstrained = false
    private let pathMonitor = NWPathMonitor()
    private var pathMonitorStarted = false

    private func startPathMonitorIfNeeded() {
        guard !pathMonitorStarted else { return }
        pathMonitorStarted = true
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let expensive = path.isExpensive
            let constrained = path.isConstrained
            Task { await self?.applyPathCost(expensive: expensive, constrained: constrained) }
        }
        pathMonitor.start(queue: DispatchQueue(label: "cyanic.musicCache.path"))
    }

    private func applyPathCost(expensive: Bool, constrained: Bool) {
        pathIsExpensive = expensive
        pathIsConstrained = constrained
    }

    // MARK: - Limit options

    enum LimitOption: String, CaseIterable, Identifiable, Sendable {
        case automatic
        case none
        case m100
        case m200
        case m400
        case m600
        case m800
        case g1
        case g2
        case g4
        case g10
        case g20
        case g40

        var id: String { rawValue }

        var displayName: String {
            switch self {
            case .automatic: return "自动设置"
            case .none: return "不缓存"
            case .m100: return "100M"
            case .m200: return "200M"
            case .m400: return "400M"
            case .m600: return "600M"
            case .m800: return "800M"
            case .g1: return "1G"
            case .g2: return "2G"
            case .g4: return "4G"
            case .g10: return "10G"
            case .g20: return "20G"
            case .g40: return "40G"
            }
        }

        /// Fixed cap in bytes (decimal MB/GB, matching the labels);
        /// nil for the automatic option, whose cap is evaluated
        /// from the volume. `.none` caps at zero: writes stop,
        /// existing entries are kept until the user clears them.
        var fixedBytes: Int64? {
            switch self {
            case .automatic: return nil
            case .none: return 0
            case .m100: return 100_000_000
            case .m200: return 200_000_000
            case .m400: return 400_000_000
            case .m600: return 600_000_000
            case .m800: return 800_000_000
            case .g1: return 1_000_000_000
            case .g2: return 2_000_000_000
            case .g4: return 4_000_000_000
            case .g10: return 10_000_000_000
            case .g20: return 20_000_000_000
            case .g40: return 40_000_000_000
            }
        }
    }

    private static let limitDefaultsKey = "cyanic.musicCache.limit.v1"

    /// Synchronous read of the persisted choice for view
    /// initial state (avoids a first-frame wrong checkmark).
    nonisolated static var storedLimitOption: LimitOption {
        let raw = UserDefaults.standard.string(forKey: limitDefaultsKey)
        return raw.flatMap { LimitOption(rawValue: $0) } ?? .automatic
    }

    var limitOption: LimitOption {
        get {
            let raw = UserDefaults.standard.string(forKey: Self.limitDefaultsKey)
            return raw.flatMap(LimitOption.init(rawValue:)) ?? .automatic
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: Self.limitDefaultsKey)
        }
    }

    /// Automatic cap: one tenth of the volume, never more than
    /// half of the currently available space, capped at 30G and
    /// rounded down to a whole 100M. Returns 0 when the volume
    /// cannot be read, which pauses new writes instead of
    /// guessing a cap.
    static func automaticLimitBytes(volumeTotal: Int64, volumeAvailable: Int64) -> Int64 {
        guard volumeTotal > 0, volumeAvailable > 0 else { return 0 }
        let byTotal = volumeTotal / 10
        let byAvailable = volumeAvailable / 2
        let capped = min(30_000_000_000, min(byTotal, byAvailable))
        return (capped / 100_000_000) * 100_000_000
    }

    /// Effective cap for the stored option, evaluated against the
    /// live volume for `.automatic`.
    func effectiveLimitBytes() -> Int64 {
        if let fixed = limitOption.fixedBytes { return fixed }
        let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        let values = try? home.resourceValues(forKeys: [
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey
        ])
        return Self.automaticLimitBytes(
            volumeTotal: Int64(values?.volumeTotalCapacity ?? 0),
            volumeAvailable: Int64(values?.volumeAvailableCapacityForImportantUsage ?? 0)
        )
    }

    /// Stores the option and immediately trims to the new cap.
    /// Returns the effective cap after the change.
    @discardableResult
    func setLimit(_ option: LimitOption, protectedPlaybackKey: String?) -> Int64 {
        limitOption = option
        trim(protectedPlaybackKey: protectedPlaybackKey)
        return effectiveLimitBytes()
    }

    // MARK: - Entries

    struct Entry: Codable, Sendable, Identifiable {
        let id: String
        let playbackKey: String
        let title: String
        let artist: String
        /// Requested tier the entry answers to (menu-tier raw value).
        let quality: String
        let servedQuality: String?
        let providerLabel: String?
        let sourceLabel: String?
        let platform: String?
        let fileName: String
        let byteCount: Int64
        let durationSeconds: Double
        let createdAt: Date
        var lastPlayedAt: Date
    }

    struct Summary: Sendable {
        let byteCount: Int64
        let songCount: Int
        let entryCount: Int
    }

    struct ClearResult: Sendable {
        let fileCount: Int
        let byteCount: Int64
    }

    private let fileManager = FileManager.default
    private var entries: [String: Entry] = [:]
    private var loaded = false
    private var inFlight: Set<String> = []
    /// Bumped by `clearAll` so a download that finishes after a
    /// clear cannot resurrect entries the user just deleted.
    private var generation = 0

    private nonisolated static var cacheDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("EchoMusic", isDirectory: true)
            .appendingPathComponent("MusicCache", isDirectory: true)
    }

    private nonisolated static var manifestURL: URL {
        cacheDirectory.appendingPathComponent("music-cache.json")
    }

    private static func entryID(playbackKey: String, quality: AudioQuality) -> String {
        "\(playbackKey)|\(quality.menuTier.rawValue)"
    }

    // MARK: - Lookup

    /// Returns a validated cache entry for the track at the
    /// requested tier, or nil. A file that is missing, empty, or
    /// no longer playable is dropped so playback re-resolves
    /// instead of starting from a broken file.
    func entry(for track: Track, requestedQuality: AudioQuality) async -> Entry? {
        ensureLoaded()
        let id = Self.entryID(playbackKey: track.playbackKey, quality: requestedQuality)
        guard let entry = entries[id] else { return nil }
        let url = Self.cacheDirectory.appendingPathComponent(entry.fileName)
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        guard size > 0, Int64(size) == entry.byteCount else {
            remove(entry)
            return nil
        }
        let asset = AVURLAsset(url: url)
        let playable = (try? await asset.load(.isPlayable)) ?? false
        let duration = (try? await asset.load(.duration).seconds) ?? 0
        guard playable, duration > 0, duration.isFinite else {
            remove(entry)
            return nil
        }
        // Re-check after the awaits: a clear or trim may have
        // removed (or replaced) the entry while the asset was
        // loading; only the exact same file may be returned.
        guard entries[id]?.fileName == entry.fileName else { return nil }
        return entry
    }

    /// Any validated cached file for the track, regardless of
    /// tier. Beat analysis uses it as its decode source so a
    /// cached track never pays a second whole-file download.
    func anyCachedFileURL(playbackKey: String) -> URL? {
        ensureLoaded()
        for entry in entries.values where entry.playbackKey == playbackKey {
            let url = Self.cacheDirectory.appendingPathComponent(entry.fileName)
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            if size > 0, Int64(size) == entry.byteCount {
                return url
            }
        }
        return nil
    }

    nonisolated func fileURL(for entry: Entry) -> URL {
        Self.cacheDirectory.appendingPathComponent(entry.fileName)
    }

    func markPlayed(_ entry: Entry) {
        ensureLoaded()
        guard var stored = entries[entry.id] else { return }
        stored.lastPlayedAt = Date()
        entries[entry.id] = stored
        save()
    }

    func summary() -> Summary {
        ensureLoaded()
        let bytes = entries.values.reduce(Int64.zero) { $0 + $1.byteCount }
        let songs = Set(entries.values.map(\.playbackKey)).count
        return Summary(byteCount: bytes, songCount: songs, entryCount: entries.count)
    }

    // MARK: - Writing

    /// Downloads the resolved stream into the cache in the
    /// background. Called after playback has started; failures
    /// are silent (the next replay simply re-resolves). The
    /// entry is keyed by the served tier when it parses, so a
    /// downgraded answer never locks the requested tier to the
    /// lower file.
    func cacheStream(track: Track,
                     requestedQuality: AudioQuality,
                     streamURL: URL,
                     servedQuality: String?,
                     providerLabel: String?,
                     sourceLabel: String?,
                     platform: String?) async {
        ensureLoaded()
        guard !streamURL.isFileURL else { return }
        let limit = effectiveLimitBytes()
        guard limit > 0 else { return }
        let servedTier = servedQuality.flatMap { AudioQuality(lxType: $0) }
        let keyTier = servedTier ?? requestedQuality
        let id = Self.entryID(playbackKey: track.playbackKey, quality: keyTier)
        if let existing = entries[id] {
            markPlayed(existing)
            return
        }
        guard !inFlight.contains(id) else { return }
        inFlight.insert(id)
        defer { inFlight.remove(id) }
        let startGeneration = generation
        // Start path monitoring now so the first path update
        // lands during the buffer-building sleep below,
        // instead of racing the energy gate after it.
        startPathMonitorIfNeeded()

        // Let the streaming player build its buffer first and
        // fetch at low priority, so caching never competes
        // with first-play bandwidth on weak networks.
        try? await Task.sleep(for: .seconds(5))
        guard generation == startGeneration, effectiveLimitBytes() > 0 else { return }
        // Energy gate: the cache fetch is a second full download
        // of the playing track. In Low Power Mode it never runs;
        // on a metered/constrained path it waits for a
        // foreground play instead of doubling the radio time
        // of every background track. A skipped track simply
        // caches on a later unmetered play.
        startPathMonitorIfNeeded()
        if ProcessInfo.processInfo.isLowPowerModeEnabled {
            EnergyDiagnostics.shared.noteCacheDownloadSkipped()
            return
        }
        if pathIsExpensive || pathIsConstrained {
            let inBackground = await MainActor.run {
                UIApplication.shared.applicationState == .background
            }
            if inBackground {
                EnergyDiagnostics.shared.noteCacheDownloadSkipped()
                return
            }
        }
        EnergyDiagnostics.shared.noteCacheDownloadStarted()
        let downloaded: (URL, URLResponse)
        do {
            downloaded = try await Self.downloadLowPriority(from: streamURL)
        } catch {
            return
        }
        let temporaryURL = downloaded.0
        defer { try? fileManager.removeItem(at: temporaryURL) }
        guard generation == startGeneration else { return }
        if let http = downloaded.1 as? HTTPURLResponse,
           !(200..<300).contains(http.statusCode) {
            return
        }
        guard let ext = Self.cacheableExtension(url: streamURL, response: downloaded.1) else {
            return
        }
        let size = (try? temporaryURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        guard size > 0, Int64(size) <= limit else { return }

        try? fileManager.createDirectory(at: Self.cacheDirectory,
                                         withIntermediateDirectories: true)
        let staging = Self.cacheDirectory
            .appendingPathComponent("\(UUID().uuidString).\(ext).part")
        do {
            try fileManager.moveItem(at: temporaryURL, to: staging)
        } catch {
            return
        }
        defer { try? fileManager.removeItem(at: staging) }

        // Validate the staged file before it becomes an entry:
        // playable, positive duration, and not a short preview
        // standing in for the full track.
        let asset = AVURLAsset(url: staging)
        let playable = (try? await asset.load(.isPlayable)) ?? false
        let duration = (try? await asset.load(.duration).seconds) ?? 0
        guard playable, duration > 0, duration.isFinite else { return }
        if track.duration > 45, duration < max(45, track.duration * 0.65) {
            return
        }
        // Re-check against the current cap: the limit may have
        // shrunk while downloading, and the new file must fit
        // it before trim evicts others around it.
        let currentLimit = effectiveLimitBytes()
        guard generation == startGeneration, currentLimit > 0,
              Int64(size) <= currentLimit else { return }

        let fileName = "\(UUID().uuidString).\(ext)"
        let destination = Self.cacheDirectory.appendingPathComponent(fileName)
        do {
            try fileManager.moveItem(at: staging, to: destination)
        } catch {
            return
        }
        let now = Date()
        entries[id] = Entry(
            id: id,
            playbackKey: track.playbackKey,
            title: track.name,
            artist: track.artistNames,
            quality: keyTier.menuTier.rawValue,
            servedQuality: servedQuality,
            providerLabel: providerLabel,
            sourceLabel: sourceLabel,
            platform: platform,
            fileName: fileName,
            byteCount: Int64(size),
            durationSeconds: duration,
            createdAt: now,
            lastPlayedAt: now
        )
        save()
        trim(protectedPlaybackKey: track.playbackKey)
    }

    /// Container gate: HLS playlists and unidentified payloads
    /// are not cached. Extension wins; otherwise the MIME type
    /// decides.
    private static func cacheableExtension(url: URL, response: URLResponse) -> String? {
        let ext = url.pathExtension.lowercased()
        if ["mp3", "m4a", "flac", "aac", "ogg", "opus", "wav", "mp4"].contains(ext) {
            return ext
        }
        if ext == "m3u8" { return nil }
        switch (response.mimeType ?? "").lowercased() {
        case "audio/mpeg", "audio/mp3": return "mp3"
        case "audio/mp4", "audio/x-m4a", "audio/m4a": return "m4a"
        case "audio/flac", "audio/x-flac": return "flac"
        case "audio/aac", "audio/x-aac": return "aac"
        case "audio/ogg": return "ogg"
        case "audio/opus": return "opus"
        case "audio/wav", "audio/x-wav": return "wav"
        default: return nil
        }
    }

    // MARK: - Eviction and clearing

    /// LRU trim to the effective cap. `.none` keeps existing
    /// entries (writes already stop); the protected track (the
    /// one playing now) is never evicted.
    func trim(protectedPlaybackKey: String?) {
        ensureLoaded()
        guard limitOption != .none else { return }
        let limit = effectiveLimitBytes()
        // An automatic estimate of 0 (volume unreadable or
        // nearly full) pauses writes only; it must not evict
        // the existing cache down to nothing.
        guard !(limitOption == .automatic && limit == 0) else { return }
        var total = entries.values.reduce(Int64.zero) { $0 + $1.byteCount }
        guard total > limit else { return }
        let candidates = entries.values
            .filter { $0.playbackKey != protectedPlaybackKey && !inFlight.contains($0.id) }
            .sorted {
                if $0.lastPlayedAt != $1.lastPlayedAt { return $0.lastPlayedAt < $1.lastPlayedAt }
                return $0.createdAt < $1.createdAt
            }
        var removed = false
        for candidate in candidates {
            if total <= limit { break }
            try? fileManager.removeItem(
                at: Self.cacheDirectory.appendingPathComponent(candidate.fileName))
            entries[candidate.id] = nil
            total -= candidate.byteCount
            removed = true
        }
        if removed { save() }
    }

    /// Clears the cache except the currently playing track's
    /// entries: deleting its file mid-playback breaks seeks
    /// and the crossfade tail, which re-read the file URL.
    func clearAll(protectedPlaybackKey: String? = nil) -> ClearResult {
        ensureLoaded()
        generation += 1
        var kept: [String: Entry] = [:]
        var removedFiles = 0
        var removedBytes: Int64 = 0
        for entry in entries.values {
            if let protectedPlaybackKey, entry.playbackKey == protectedPlaybackKey {
                kept[entry.id] = entry
                continue
            }
            try? fileManager.removeItem(
                at: Self.cacheDirectory.appendingPathComponent(entry.fileName))
            removedFiles += 1
            removedBytes += entry.byteCount
        }
        entries = kept
        // Sweep staging leftovers and orphans in the same pass,
        // keeping the manifest and protected files.
        let keptNames = Set(kept.values.map(\.fileName))
        if let contents = try? fileManager.contentsOfDirectory(
            at: Self.cacheDirectory, includingPropertiesForKeys: nil) {
            for file in contents
            where file.lastPathComponent != "music-cache.json"
                && !keptNames.contains(file.lastPathComponent) {
                try? fileManager.removeItem(at: file)
            }
        }
        save()
        return ClearResult(fileCount: removedFiles, byteCount: removedBytes)
    }

    private static func downloadLowPriority(from url: URL) async throws -> (URL, URLResponse) {
        try await withCheckedThrowingContinuation { continuation in
            let task = URLSession.shared.downloadTask(with: url) { location, response, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                guard let location, let response else {
                    continuation.resume(throwing: URLError(.badServerResponse))
                    return
                }
                // The completion handler's file is deleted when
                // it returns; move it somewhere stable first.
                let stable = FileManager.default.temporaryDirectory
                    .appendingPathComponent("music-cache-\(UUID().uuidString)")
                do {
                    try FileManager.default.moveItem(at: location, to: stable)
                    continuation.resume(returning: (stable, response))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
            task.priority = URLSessionTask.lowPriority
            task.resume()
        }
    }

    // MARK: - Persistence

    private func ensureLoaded() {
        guard !loaded else { return }
        loaded = true
        try? fileManager.createDirectory(at: Self.cacheDirectory,
                                         withIntermediateDirectories: true)
        var decoded: [Entry] = []
        if let data = try? Data(contentsOf: Self.manifestURL),
           let stored = try? JSONDecoder().decode([Entry].self, from: data) {
            decoded = stored
        }
        var kept: [String: Entry] = [:]
        var referenced = Set<String>()
        for entry in decoded {
            let url = Self.cacheDirectory.appendingPathComponent(entry.fileName)
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            guard size > 0, Int64(size) == entry.byteCount else {
                try? fileManager.removeItem(at: url)
                continue
            }
            kept[entry.id] = entry
            referenced.insert(entry.fileName)
        }
        entries = kept
        // Orphan sweep: files no entry references (interrupted
        // writes from a previous process) do not count as cache.
        if let contents = try? fileManager.contentsOfDirectory(
            at: Self.cacheDirectory, includingPropertiesForKeys: nil) {
            for file in contents {
                let name = file.lastPathComponent
                if name == "music-cache.json" || referenced.contains(name) { continue }
                try? fileManager.removeItem(at: file)
            }
        }
        if kept.count != decoded.count { save() }
    }

    /// Drops the entry backing a local file URL (playback
    /// failure path: a cached file that fails mid-play is
    /// removed so the next start re-resolves instead of
    /// hitting the same broken file).
    func removeEntry(forFileURL url: URL) {
        ensureLoaded()
        guard url.isFileURL,
              let entry = entries.values.first(where: {
                  Self.cacheDirectory.appendingPathComponent($0.fileName).path == url.path
              }) else { return }
        remove(entry)
    }

    private func remove(_ entry: Entry) {
        try? fileManager.removeItem(
            at: Self.cacheDirectory.appendingPathComponent(entry.fileName))
        // Only drop the index row if it still points at this
        // exact file; a same-id replacement must survive.
        if entries[entry.id]?.fileName == entry.fileName {
            entries[entry.id] = nil
        }
        save()
    }

    private func save() {
        let snapshot = Array(entries.values)
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? data.write(to: Self.manifestURL, options: .atomic)
    }
}
#endif

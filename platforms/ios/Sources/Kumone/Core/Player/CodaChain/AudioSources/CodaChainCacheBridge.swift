#if os(iOS)
import Foundation

// 与 Cyanic `MusicCacheManager` 的对接层：只调用其既有公开 API
// （entry / fileURL / markPlayed / anyCachedFileURL /
// prefetchCachedBytes / prefetchDownload / cacheStream），不改缓存层。
//
// cacheKey 口径（存量缓存可被新链命中的依据）：
// `MusicCacheManager` 的条目 ID 为 `"\(playbackKey)|\(menuTier.rawValue)"`
// （`entryID(playbackKey:quality:)`，私有实现）。新链一律以
// `Track.playbackKey` + 请求档位调用 `entry(for:requestedQuality:)`
// 查询，写入走 `prefetchDownload` / `cacheStream`（内部按实测档位
// 落键），因此旧链写入的条目与新链写入的条目同键互通，无需迁移。
// 本地下载文件经 `DownloadManager.record(for:)` 入列为本地音源，
// 优先级高于缓存。

/// Bridges CodaChain resolution to Cyanic's one byte store
/// (`MusicCacheManager`) and the download library
/// (`DownloadManager`), through their existing public APIs only.
@MainActor
final class CodaChainCacheBridge {
    static let shared = CodaChainCacheBridge()

    private init() {}

    // MARK: - Local sources

    /// Measured tier per cache file (perf fix 1.5): cache
    /// files are immutable (UUID names), so the file-header
    /// tier read runs once per file instead of once per
    /// resolve. Keyed by file name + byte count.
    private var measuredLevels: [String: AudioQuality?] = [:]

    private func measuredLevel(for entry: MusicCacheManager.Entry,
                               url: URL, reported: AudioQuality?) -> AudioQuality? {
        let key = "\(entry.fileName)|\(entry.byteCount)"
        if let cached = measuredLevels[key] { return cached }
        let measured = CodaChainAudioQualityCheck.localLevel(url: url, reported: reported)
        if measuredLevels.count > 1024 { measuredLevels.removeAll() }
        measuredLevels.updateValue(measured, forKey: key)
        return measured
    }

    /// The downloaded file as a local stream, when the track has one.
    func downloadedSource(for track: Track) async -> AudioSourceStream? {
        // record(for:) carries the file-presence cache
        // (perf fix 1.6); a second stat here would defeat it.
        guard let record = DownloadManager.shared.record(for: track) else {
            return nil
        }
        let tier = AudioQuality(lxType: record.quality)
        return AudioSourceStream(
            url: record.fileURL, quality: tier, qualityToken: record.quality,
            title: tier.map { "本地下载 · \(SourceQualityOption.unifiedTitle(quality: $0))" },
            format: record.fileURL.pathExtension.isEmpty ? nil : record.fileURL.pathExtension)
    }

    /// A validated cache entry for the track at the requested tier.
    func cachedEntry(for track: Track, requestedQuality: AudioQuality) async -> MusicCacheManager.Entry? {
        await MusicCacheManager.shared.entry(for: track, requestedQuality: requestedQuality)
    }

    /// The cached file as a local stream, when an entry validates.
    func cachedSource(for track: Track, requestedQuality: AudioQuality) async -> AudioSourceStream? {
        guard let entry = await cachedEntry(for: track, requestedQuality: requestedQuality) else {
            return nil
        }
        let url = MusicCacheManager.shared.fileURL(for: entry)
        let tier = AudioQuality(lxType: entry.servedQuality ?? "")
            ?? AudioQuality(rawValue: entry.quality)
        return AudioSourceStream(
            url: url, quality: tier,
            qualityToken: entry.servedQuality ?? tier?.lxType,
            title: tier.map { "音乐缓存 · \(SourceQualityOption.unifiedTitle(quality: $0))" },
            format: url.pathExtension.isEmpty ? nil : url.pathExtension)
    }

    /// Any cached file for the track regardless of tier (analysis /
    /// segment rendering read the one copy).
    func anyCachedFileURL(for track: Track) async -> URL? {
        await MusicCacheManager.shared.anyCachedFileURL(playbackKey: track.playbackKey)
    }

    // MARK: - Contract mapping

    /// Maps an internal resolution to the contract type, taking a
    /// cache lease when the winner is a cache file and handing
    /// remote winners to the cache's background fill (playback has
    /// started; the fill never competes with first-play bandwidth —
    /// `MusicCacheManager.cacheStream` owns that policy).
    func resolvedSource(from resolved: ResolvedAudioSource, track: Track,
                        requestedQuality: AudioQuality) async -> ResolvedSource {
        var lease: CodaChainCacheLease?
        if resolved.id == .cache,
           let entry = await cachedEntry(for: track, requestedQuality: requestedQuality) {
            lease = CodaChainCacheLease(
                playbackKey: entry.playbackKey, entryID: entry.id,
                fileURL: MusicCacheManager.shared.fileURL(for: entry),
                entry: entry)
            await MusicCacheManager.shared.markPlayed(entry)
        } else if !resolved.url.isFileURL, !resolved.isTrial {
            let streamURL = resolved.url
            let servedQuality = resolved.qualityToken ?? resolved.quality?.lxType
            let sourceLabel = resolved.displayName
            let platform = resolved.pin?.platform ?? resolved.id.platformCode
            Task {
                await MusicCacheManager.shared.cacheStream(
                    track: track, requestedQuality: requestedQuality,
                    streamURL: streamURL, servedQuality: servedQuality,
                    providerLabel: nil, sourceLabel: sourceLabel, platform: platform)
            }
        }
        return ResolvedSource(
            url: resolved.url, headers: resolved.headers,
            quality: resolved.quality, qualityToken: resolved.qualityToken,
            bitrate: resolved.bitrate, format: resolved.format,
            sourceID: resolved.id, isLocal: resolved.isLocal,
            cacheLease: lease, expiresAt: resolved.expiresAt,
            isTrial: resolved.isTrial, pin: resolved.pin)
    }

    /// Releases a lease: the entry's last-played stamp moves to now
    /// so LRU trimming treats it as freshly used. While the lease
    /// is held, integration passes its `playbackKey` as the
    /// protected key to `trim` / `clearAll`.
    func releaseLease(_ lease: CodaChainCacheLease) async {
        await MusicCacheManager.shared.markPlayed(lease.entry)
    }

    // MARK: - Prefetch fill

    /// Byte count of a validated entry at the requested tier (the
    /// prefetcher's window accounting), without the asset probe.
    func prefetchCachedBytes(track: Track, requestedQuality: AudioQuality) async -> Int64? {
        await MusicCacheManager.shared.prefetchCachedBytes(
            track: track, requestedQuality: requestedQuality)
    }

    /// Downloads one resolved stream into the cache for the
    /// prefetcher; returns stored bytes, nil when skipped. Streams
    /// needing custom headers cannot be stored through the existing
    /// API (it takes no headers) and are skipped — they still play
    /// by streaming.
    func prefetchStore(track: Track, requestedQuality: AudioQuality,
                       source: CodaChainPrefetchSource) async throws -> Int64? {
        guard source.headers.isEmpty,
              !CodaChainEncryptedAudio.isEncrypted(source.url),
              !CodaChainEncryptedAudio.looksEncrypted(source.url) else { return nil }
        return try await MusicCacheManager.shared.prefetchDownload(
            track: track, requestedQuality: requestedQuality,
            streamURL: NeteaseCDNHost.preferred(for: source.url),
            servedQuality: source.servedQuality,
            providerLabel: source.providerLabel,
            sourceLabel: source.sourceLabel,
            platform: source.platform)
    }
}
#endif

extension CodaChainCacheBridge {
    /// One local copy of a song, for the picker's local section
    /// and the post-race better-copy check (Coda `LocalCopy`).
    struct LocalCopy {
        let stream: AudioSourceStream
        let isDownload: Bool
        /// Where a cached copy came from (its entry's source label).
        let cachedFrom: String?
        /// The cached copy's tier, corrected by its file.
        let cachedQuality: AudioQuality?
        let entry: MusicCacheManager.Entry?
    }

    /// Every local copy of the song: the download first, then
    /// the best cached copy across stored tiers.
    func localCopies(for track: Track) async -> [LocalCopy] {
        var copies: [LocalCopy] = []
        if let downloaded = await downloadedSource(for: track) {
            copies.append(LocalCopy(
                stream: downloaded, isDownload: true,
                cachedFrom: nil, cachedQuality: nil, entry: nil))
        }
        var bestCached: LocalCopy?
        // One index lookup returns every stored tier (perf
        // fix 1.5); the eight-tier probe loop is gone.
        let cachedEntries = await MusicCacheManager.shared.entries(
            playbackKey: track.playbackKey)
        for entry in cachedEntries {
            let url = MusicCacheManager.shared.fileURL(for: entry)
            let reported = AudioQuality(lxType: entry.servedQuality ?? "")
                ?? AudioQuality(rawValue: entry.quality)
            let measured = measuredLevel(for: entry, url: url, reported: reported)
            let stream = AudioSourceStream(
                url: url, quality: measured,
                qualityToken: entry.servedQuality ?? measured?.lxType,
                format: url.pathExtension.isEmpty ? nil : url.pathExtension)
            let copy = LocalCopy(
                stream: stream, isDownload: false,
                cachedFrom: entry.sourceLabel, cachedQuality: measured,
                entry: entry)
            if let current = bestCached {
                if AudioSourceTiers.rank(measured ?? .standard)
                    > AudioSourceTiers.rank(current.cachedQuality ?? .standard) {
                    bestCached = copy
                }
            } else {
                bestCached = copy
            }
        }
        if let bestCached { copies.append(bestCached) }
        return copies
    }
}

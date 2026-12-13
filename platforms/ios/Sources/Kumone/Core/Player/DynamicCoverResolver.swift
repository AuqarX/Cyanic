#if os(iOS)
import Accelerate
import AVFoundation
import CryptoKit
import MediaPlayer
import OSLog
import UIKit

/// The lock screen's dynamic cover, end to end: a track's real
/// (provider-published) dynamic cover when one exists — NetEase
/// first, then QQ — and a synthetic loop rendered from the static
/// cover when it does not. Lock screen only — in-app artwork never
/// reads this.
///
/// Real-cover flow per track: platform lookup (NetEase dynamic-cover
/// URL / QQ dynamic-cover VIDs) → per-variant cache check → download
/// → probe → reuse-or-export to the variant size → first-frame
/// preview → lease and publish. Definitive "no cover" answers are
/// negative-cached for 7 days in UserDefaults; transport failures
/// are not, so they retry on the next play.
///
/// Synthetic flow: the static cover becomes a seamless 6 s zoom/drift
/// loop per variant, rendered once and cached under a content-derived
/// ID. Real and synthetic files share one cache directory, one lease
/// discipline (trim never deletes a file the system may be showing)
/// and one byte budget. All work runs at utility priority and is
/// cancellable: a track change abandons it without touching the
/// static cover or playback.
@available(iOS 26.0, *)
enum DynamicCoverResolver {
    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Kumone", category: "DynamicCover")
    private static let cache = CoverFileCache()

    /// Lock-screen loops longer than this are truncated; the system
    /// loops the file, so 30 s is plenty for a cover.
    private static let maxDurationSeconds: Double = 30
    private static let negativeTTL: TimeInterval = 7 * 24 * 60 * 60
    /// Cooldown after a downloaded cover fails to materialize
    /// (probe or both export paths): the same bad source is not
    /// retried on every launch/track change for this long, so a
    /// failure can never turn into a retry loop. Transport
    /// failures never set it — they keep the immediate-retry
    /// semantics above. Independent of the 7-day "no cover"
    /// negative cache.
    private static let materializeFailTTL: TimeInterval = 60 * 60
    private static let neteaseMaxBytes: Int64 = 50 * 1024 * 1024
    private static let qqMaxBytes: Int64 = 20 * 1024 * 1024
    /// Total on-disk budget for cover videos (real + synthetic),
    /// enforced alongside the 16-file count cap.
    private static let maxCacheBytes: Int64 = 64 * 1024 * 1024
    /// Synthetic loop identity version: bump when the rendered
    /// framing changes so stale loops get fresh artwork IDs.
    /// Kept at the pre-resolver value: the framing is byte-identical
    /// to the old implementation (same drawFrame, same zoom), so
    /// existing cached loops stay valid instead of re-rendering
    /// every cover once after the upgrade.
    private static let syntheticRenderVersion = "v4-firstframe"
    /// Zoom factor of synthetic frame 0 relative to aspect-fill. The
    /// renderer derives every frame from this value (frame 0 has
    /// phase 0 and drift 0) and the preview renders it too, so the
    /// system's preview-to-video crossfade has no framing jump.
    private static let firstFrameZoom: CGFloat = 1.05

    /// One cache directory for real exports and synthetic loops, so
    /// one trim policy bounds both. The name predates this resolver;
    /// keeping it means previously cached files age out through the
    /// same trim instead of orphaning on disk.
    private static var cacheDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LockScreenArtwork", isDirectory: true)
    }

    /// One lock-screen variant a cover must be produced for, keyed by
    /// the official Now Playing info constant it is published under.
    struct VariantSpec: Sendable {
        let name: String
        let infoKey: String
        let size: CGSize
    }

    private static func variantSpecs(lowResolution: Bool) -> [VariantSpec] {
        lowResolution
            ? [VariantSpec(name: "3x4", infoKey: MPNowPlayingInfoProperty3x4AnimatedArtwork, size: CGSize(width: 480, height: 640)),
               VariantSpec(name: "1x1", infoKey: MPNowPlayingInfoProperty1x1AnimatedArtwork, size: CGSize(width: 720, height: 720))]
            : [VariantSpec(name: "3x4", infoKey: MPNowPlayingInfoProperty3x4AnimatedArtwork, size: CGSize(width: 720, height: 960)),
               VariantSpec(name: "1x1", infoKey: MPNowPlayingInfoProperty1x1AnimatedArtwork, size: CGSize(width: 960, height: 960))]
    }

    /// A finished real-cover variant file plus its first-frame
    /// preview, ready to be leased and published. `artworkID` is the
    /// variant's cache key, so changed cover content naturally gets
    /// a fresh ID.
    struct PreparedVariant: @unchecked Sendable {
        let infoKey: String
        let fileURL: URL
        let artworkID: String
        let preview: UIImage
    }

    /// Eviction never removes files retained by a live artwork or an
    /// in-flight render; full clear still respects live leases.
    static func clearCache() {
        Task { await cache.clear() }
    }

    private static let downloadSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 60
        return URLSession(configuration: configuration)
    }()

    /// Dynamic-cover artworks keyed by the official Now Playing
    /// constants: the track's real provider cover when one could be
    /// prepared, otherwise a synthetic loop rendered from
    /// `fallbackImage`. `usedRealCover` tells the caller which path
    /// produced the result (for diagnostics). Empty only when both
    /// paths fail or the work is cancelled.
    static func artworks(for track: Track, fallbackImage: UIImage,
                         lowResolution: Bool) async -> (artworks: [String: MPMediaItemAnimatedArtwork], usedRealCover: Bool) {
        let box = PreviewBox(image: fallbackImage)
        let variants = await runAtUtilityPriority {
            await prepare(for: track, fallbackPreview: box.image, lowResolution: lowResolution)
        }
        if !variants.isEmpty, !Task.isCancelled {
            let real = await publishArtworks(from: variants)
            if !real.isEmpty { return (real, true) }
        }
        guard !Task.isCancelled else { return ([:], false) }
        let synthetic = await syntheticArtworks(for: fallbackImage, key: track.playbackKey,
                                                lowResolution: lowResolution)
        return (synthetic, false)
    }

    /// Leases finished real-cover files and wraps them as system
    /// artworks under their official keys. The lease is retained by
    /// both handler closures, so cache trim can never delete a cover
    /// the system is currently showing.
    private static func publishArtworks(from variants: [PreparedVariant]) async -> [String: MPMediaItemAnimatedArtwork] {
        var result: [String: MPMediaItemAnimatedArtwork] = [:]
        for variant in variants {
            guard !Task.isCancelled,
                  let lease = await cache.leaseExisting(url: variant.fileURL) else { continue }
            let identifier = variant.artworkID
            // Box the preview: the handlers are @Sendable and
            // UIImage's Sendable conformance is SDK-dependent.
            let preview = PreviewBox(image: variant.preview)
            result[variant.infoKey] = MPMediaItemAnimatedArtwork(
                artworkID: identifier,
                previewImageRequestHandler: { _ in
                    logger.info("System preview request id=\(identifier, privacy: .public) file=\(lease.url.lastPathComponent, privacy: .public)")
                    return preview.image
                },
                videoAssetFileURLRequestHandler: { _ in
                    logger.info("System video request id=\(identifier, privacy: .public)")
                    return lease.url
                }
            )
        }
        logger.info("Real artwork ready variants=\(result.count)")
        return result
    }

    // MARK: - Platform resolution

    private struct VariantSource: Sendable {
        enum Remote: Sendable {
            case url(URL)
            case qqVID(String)
        }
        let spec: VariantSpec
        let cacheKey: String
        let maxBytes: Int64
        let remote: Remote
        /// Human-readable origin for diagnostics ("QQ 竖版VID",
        /// "网易云视频", …).
        let sourceLabel: String
        /// Whether framing may fall back to blurred-extension fill
        /// when aspect-fill would crop away too much of the
        /// subject. QQ sources allow it (their portrait video is
        /// commonly a square cover padded with baked bars, so the
        /// real content is square and a 3:4 crop would cut the
        /// subject's sides); NetEase keeps its legacy center-crop
        /// unless baked bars were detected in its source.
        let extensionFillAllowed: Bool
        /// Second-chance QQ VID for this variant (the other shape)
        /// with its own cache key, tried when the primary VID
        /// cannot be resolved, downloaded or materialized, so one
        /// bad VID never leaves the lock screen without its 3:4
        /// variant. Nil for NetEase (one URL serves both variants).
        let fallbackVID: String?
        let fallbackCacheKey: String?
        let fallbackLabel: String?
    }

    private static func prepare(for track: Track, fallbackPreview: UIImage,
                                lowResolution: Bool) async -> [PreparedVariant] {
        // Mirror Track.playbackKey's source resolution: a missing source
        // marker means the native NetEase catalogue.
        let sourceKey = track.source?.lowercased()
            ?? track.sourceMetadata["source"]?.lowercased() ?? "wy"
        let specs = variantSpecs(lowResolution: lowResolution)
        let sources: [VariantSource]
        switch sourceKey {
        case "wy":
            sources = await neteaseSources(for: track, specs: specs, lowResolution: lowResolution)
        case "tx":
            sources = await qqSources(for: track, specs: specs, lowResolution: lowResolution)
        default:
            return []
        }
        guard !sources.isEmpty, !Task.isCancelled else { return [] }
        return await prepareVariants(sources: sources, trackName: track.name,
                                     fallbackPreview: fallbackPreview,
                                     lowResolution: lowResolution)
    }

    private static func neteaseSources(for track: Track,
                                       specs: [VariantSpec],
                                       lowResolution: Bool) async -> [VariantSource] {
        let songID = Int(track.sourceMetadata["songmid"] ?? "") ?? track.id
        guard songID > 0 else { return [] }
        let negativeKey = "dynamicCover.negative.netease.\(songID)"
        if isNegativeCached(negativeKey) {
            logger.info("NetEase dynamic cover negative-cached song=\(songID)")
            logDiag("网易云真动态封面负缓存命中", detail: "歌曲：\(track.name)（id \(songID)）\n此前已确认无真动态封面（7 天内不重复查询），锁屏用合成动态封面")
            return []
        }
        let url: URL?
        do {
            url = try await NeteaseAPI.songDynamicCover(id: songID)
        } catch {
            logger.info("NetEase dynamic cover lookup failed song=\(songID) error=\(String(describing: error), privacy: .public)")
            logDiag("真动态封面查询失败（网易云）", detail: "歌曲：\(track.name)\n\(error.localizedDescription)", warning: true)
            return []
        }
        guard let url else {
            setNegativeCache(negativeKey)
            logDiag("网易云无真动态封面", detail: "歌曲：\(track.name)（id \(songID)）\n已记 7 天负缓存，锁屏改用合成动态封面")
            return []
        }
        clearNegativeCache(negativeKey)
        // The signed query changes per request; the cache key hashes the
        // stable URL (scheme + host + path) so a re-issued signature for
        // the same cover still hits the cache.
        let pathHash = sha256Hex(Data(stableURLString(url).utf8))
        // v3 keys: v2 cropped baked bars before framing; v3
        // additionally feather-blends the blurred-extension
        // fill boundary, so v2 exports of a barred source would
        // keep their visible seam line; fresh keys re-export
        // every NetEase cover once under the fixed framing.
        return specs.map { spec in
            VariantSource(
                spec: spec,
                cacheKey: "netease-dynamic-v3-\(songID)-\(pathHash)-\(spec.name)-\(lowResolution ? "lo" : "hi")",
                maxBytes: neteaseMaxBytes,
                remote: .url(url),
                sourceLabel: "网易云视频",
                extensionFillAllowed: false,
                fallbackVID: nil,
                fallbackCacheKey: nil,
                fallbackLabel: nil)
        }
    }

    private static func qqSources(for track: Track,
                                  specs: [VariantSpec],
                                  lowResolution: Bool) async -> [VariantSource] {
        let songMid = track.sourceMetadata["songmid"]?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !songMid.isEmpty else {
            logDiag("QQ 真动态封面无法查询", detail: "歌曲：\(track.name)\n曲目缺少 QQ songmid，锁屏用合成动态封面", warning: true)
            return []
        }
        let albumMid = track.sourceMetadata["albumMid"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let knownAlbumMid = (albumMid?.isEmpty == false) ? albumMid : nil

        // v2 keys: the v1 QQ lookup read a response shape the endpoint
        // does not send and failed to unwrap GetMvUrls address arrays,
        // so v1 negative caches and materialize cooldowns recorded
        // false "no cover" verdicts; fresh keys re-resolve every QQ
        // track once under the fixed chain.
        let songNegativeKey = "dynamicCover.negative.qq.song.v2.\(songMid)"
        if isNegativeCached(songNegativeKey) {
            logger.info("QQ dynamic cover negative-cached song=\(songMid, privacy: .public)")
            logDiag("QQ 真动态封面负缓存命中", detail: "歌曲：\(track.name)\n此前已确认无真动态封面（7 天内不重复查询），锁屏用合成动态封面")
            return []
        }
        // The album negative cache only skips the album request; a song
        // can still carry its own cover even when its album has none.
        let includeAlbum = knownAlbumMid.map {
            !isNegativeCached("dynamicCover.negative.qq.album.v2.\($0)")
        } ?? true

        let vids: LXCatalogService.QQDynamicCoverVIDs
        do {
            vids = try await LXCatalogService.qqDynamicCoverVIDs(
                songMid: songMid, songID: track.id, albumMid: knownAlbumMid,
                includeAlbum: includeAlbum)
        } catch {
            logger.info("QQ dynamic cover lookup failed song=\(songMid, privacy: .public) error=\(String(describing: error), privacy: .public)")
            logDiag("真动态封面查询失败（QQ）", detail: "歌曲：\(track.name)\n\(error.localizedDescription)\n未记负缓存，下次播放重试", warning: true)
            return []
        }

        // One published shape still serves both variants; the export
        // frames it to the other aspect (bar crop, then crop-fill or
        // blurred-extension fill — see materialize).
        let portraitVID = vids.portraitVID ?? vids.squareVID
        let squareVID = vids.squareVID ?? vids.portraitVID
        let effectiveAlbumMid = vids.albumMid ?? knownAlbumMid
        guard portraitVID != nil || squareVID != nil else {
            setNegativeCache(songNegativeKey)
            if let effectiveAlbumMid {
                setNegativeCache("dynamicCover.negative.qq.album.v2.\(effectiveAlbumMid)")
            }
            logDiag("QQ 无真动态封面", detail: "歌曲：\(track.name)\n歌曲级 vs 共 \(vids.songVSCount) 条、专辑级\(vids.albumChecked ? "已查" : "未查（负缓存跳过）")，均无动态封面视频\n已记 7 天负缓存，锁屏改用合成动态封面")
            return []
        }
        clearNegativeCache(songNegativeKey)
        if let effectiveAlbumMid {
            clearNegativeCache("dynamicCover.negative.qq.album.v2.\(effectiveAlbumMid)")
        }
        logDiag("QQ 真动态封面已定位", detail: "歌曲：\(track.name)\n竖版视频：\(portraitVID != nil ? "有" : "无")，方版视频：\(squareVID != nil ? "有" : "无")（歌曲级 vs \(vids.songVSCount) 条，专辑级\(vids.albumChecked ? "已查" : "未查")）")
        let owner = sanitized(effectiveAlbumMid ?? songMid)
        // v4 keys: QQ's portrait video is commonly the square cover
        // padded with baked solid bars (verified live 2026-12-13:
        // 天外来物 1080×1440 = 1080×1080 content + 180 px bars).
        // v3 cropped the bars and reframed with blurred-extension
        // fill, but pasted the fitted foreground with a hard edge,
        // so a seam line showed where sharp content met blur
        // (device-verified 2026-12-13). The composite now
        // feather-blends that boundary; fresh keys discard the
        // v3 exports.
        // Each variant also carries the other shape's VID as a
        // fallback so a single unresolvable VID cannot drop the
        // 3:4 variant (which is what makes the lock screen fall
        // back to a letterboxed 1:1).
        func label(for vid: String) -> String {
            vid == vids.portraitVID ? "QQ 竖版VID" : "QQ 方版VID"
        }
        func key(for vid: String, spec: VariantSpec) -> String {
            "qq-dynamic-v4-\(owner)-\(sanitized(vid))-\(spec.name)-\(lowResolution ? "lo" : "hi")"
        }
        return specs.compactMap { spec in
            let primary = spec.name == "3x4" ? portraitVID : squareVID
            let alternate = spec.name == "3x4" ? squareVID : portraitVID
            guard let vid = primary else { return nil }
            let fallback = (alternate != nil && alternate != vid) ? alternate : nil
            return VariantSource(
                spec: spec,
                cacheKey: key(for: vid, spec: spec),
                maxBytes: qqMaxBytes,
                remote: .qqVID(vid),
                sourceLabel: label(for: vid),
                extensionFillAllowed: true,
                fallbackVID: fallback,
                fallbackCacheKey: fallback.map { key(for: $0, spec: spec) },
                fallbackLabel: fallback.map { label(for: $0) })
        }
    }

    // MARK: - Variant preparation

    /// One concrete way to produce a variant: a cache key plus the
    /// remote it is produced from. A QQ variant has two attempts
    /// (its own shape's VID, then the other shape's); NetEase has
    /// one.
    private struct VariantAttempt: Sendable {
        let cacheKey: String
        let remote: VariantSource.Remote
        let label: String
    }

    private static func attempts(for source: VariantSource) -> [VariantAttempt] {
        var list = [VariantAttempt(cacheKey: source.cacheKey,
                                   remote: source.remote,
                                   label: source.sourceLabel)]
        if let fallbackVID = source.fallbackVID,
           let fallbackKey = source.fallbackCacheKey {
            list.append(VariantAttempt(cacheKey: fallbackKey,
                                       remote: .qqVID(fallbackVID),
                                       label: source.fallbackLabel ?? source.sourceLabel))
        }
        return list
    }

    private static func prepareVariants(sources: [VariantSource],
                                        trackName: String,
                                        fallbackPreview: UIImage,
                                        lowResolution: Bool) async -> [PreparedVariant] {
        let fm = FileManager.default
        let directory = cacheDirectory
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        var downloads: [URL: URL] = [:]
        var results: [PreparedVariant] = []

        for source in sources {
            guard !Task.isCancelled else { break }
            var prepared: (fileURL: URL, cacheKey: String, label: String, report: FramingReport?)?
            var lastFailure = "视频处理失败"
            for attempt in attempts(for: source) {
                guard !Task.isCancelled else { break }
                // A source that already downloaded fine but failed
                // to materialize sits out its cooldown: skip
                // straight to the next attempt (or the synthetic
                // fallback) instead of re-running the failing path
                // on every launch and track change.
                if isFailureCooledDown(attempt.cacheKey) {
                    logger.info("Real cover materialize failure cooled down, skipping id=\(attempt.cacheKey, privacy: .public)")
                    lastFailure = "此前视频处理失败，1 小时冷却中"
                    continue
                }
                let fileURL = directory.appendingPathComponent("\(attempt.cacheKey).mp4")
                if await isValidRealVideo(at: fileURL, spec: source.spec) {
                    try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: fileURL.path)
                    logger.info("Real cover cache hit id=\(attempt.cacheKey, privacy: .public)")
                    prepared = (fileURL, attempt.cacheKey, attempt.label, nil)
                    break
                }
                try? fm.removeItem(at: fileURL)
                guard let remote = await remoteURL(for: attempt.remote, maxBytes: source.maxBytes) else {
                    lastFailure = "平台未返回可用视频地址"
                    continue
                }
                let local: URL
                if let existing = downloads[remote] {
                    local = existing
                } else if let downloaded = await download(remote, maxBytes: source.maxBytes) {
                    downloads[remote] = downloaded
                    local = downloaded
                } else {
                    lastFailure = "下载未完成或超过大小上限"
                    continue
                }
                guard let report = await materialize(localSource: local, to: fileURL,
                                                     spec: source.spec,
                                                     lowResolution: lowResolution,
                                                     extensionFillAllowed: source.extensionFillAllowed) else {
                    // Downloaded but unusable (probe failed, both
                    // export paths failed, or the result did not
                    // validate): cool this attempt down so the
                    // failure is not retried on every play.
                    // Download/lookup failures above never reach
                    // here and keep retrying as before.
                    setFailureCooldown(attempt.cacheKey)
                    logger.info("Real cover materialize failed, cooling down id=\(attempt.cacheKey, privacy: .public)")
                    lastFailure = "视频已下载但校验/转码未通过，已冷却 1 小时"
                    continue
                }
                clearFailureCooldown(attempt.cacheKey)
                prepared = (fileURL, attempt.cacheKey, attempt.label, report)
                break
            }
            guard let prepared else {
                guard !Task.isCancelled else { break }
                logDiag("真动态封面变体未生成", detail: "歌曲：\(trackName)（\(source.spec.name)）\n\(lastFailure)，锁屏该变体用合成动态封面，下次播放重试", warning: true)
                continue
            }
            guard let preview = await previewImage(for: prepared.fileURL, spec: source.spec,
                                                   fallback: fallbackPreview) else { continue }
            logVariantPublished(trackName: trackName, spec: source.spec,
                                label: prepared.label, fileURL: prepared.fileURL,
                                report: prepared.report)
            results.append(PreparedVariant(
                infoKey: source.spec.infoKey, fileURL: prepared.fileURL,
                artworkID: prepared.cacheKey, preview: preview))
        }

        for local in downloads.values { try? fm.removeItem(at: local) }
        return results
    }

    /// Records exactly what was published for one variant — source
    /// shape, detected bars, export size and framing mode — so a
    /// diagnostic export can prove the lock screen received a
    /// full-bleed 3:4 (or 1:1) file rather than a barred one.
    private static func logVariantPublished(trackName: String, spec: VariantSpec,
                                            label: String, fileURL: URL,
                                            report: FramingReport?) {
        func sizeText(_ size: CGSize) -> String {
            "\(Int(size.width.rounded()))×\(Int(size.height.rounded()))"
        }
        if let report {
            let bars = report.bars
            let barText = bars.hasBars
                ? "边条：上 \(percent(bars.top)) / 下 \(percent(bars.bottom)) / 左 \(percent(bars.left)) / 右 \(percent(bars.right))，内容 \(sizeText(report.contentSize))"
                : "无边条"
            logDiag("真动态封面变体已发布", detail: "歌曲：\(trackName)（\(spec.name)）\n来源：\(label)，源画幅 \(sizeText(report.sourceSize))\n\(barText)\n导出：\(sizeText(spec.size))，框选：\(report.mode.label)")
        } else {
            logDiag("真动态封面变体已发布", detail: "歌曲：\(trackName)（\(spec.name)）\n来源：\(label)（缓存命中）\n导出：\(sizeText(spec.size))")
        }
    }

    private static func percent(_ fraction: CGFloat) -> String {
        String(format: "%.1f%%", Double(fraction) * 100)
    }

    /// The downloadable URL for one attempt's remote. QQ VIDs
    /// resolve to a URL only here, on a cache miss, so cache hits
    /// cost no extra request; the caller downloads each distinct
    /// URL once and shares it between variants.
    private static func remoteURL(for remote: VariantSource.Remote, maxBytes: Int64) async -> URL? {
        switch remote {
        case .url(let url):
            return url
        case .qqVID(let vid):
            do {
                return try await LXCatalogService.qqDynamicCoverURL(vid: vid, maxBytes: maxBytes)
            } catch {
                logger.info("QQ dynamic cover URL lookup failed vid=\(vid, privacy: .public) error=\(String(describing: error), privacy: .public)")
                return nil
            }
        }
    }

    private static func download(_ url: URL, maxBytes: Int64) async -> URL? {
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148",
                         forHTTPHeaderField: "User-Agent")
        do {
            let (temporaryURL, response) = try await downloadSession.download(for: request)
            let fm = FileManager.default
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode) else {
                try? fm.removeItem(at: temporaryURL)
                return nil
            }
            if http.expectedContentLength > maxBytes {
                try? fm.removeItem(at: temporaryURL)
                logger.info("Real cover download over size cap expected=\(http.expectedContentLength) cap=\(maxBytes)")
                return nil
            }
            let size = Int64((try? temporaryURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            guard size > 0, size <= maxBytes else {
                try? fm.removeItem(at: temporaryURL)
                logger.info("Real cover download rejected size=\(size) cap=\(maxBytes)")
                return nil
            }
            let destination = fm.temporaryDirectory
                .appendingPathComponent("dynamic-cover-\(UUID().uuidString).mp4")
            try fm.moveItem(at: temporaryURL, to: destination)
            return destination
        } catch {
            logger.info("Real cover download failed error=\(String(describing: error), privacy: .public)")
            return nil
        }
    }

    // MARK: - Probe, reuse, export

    private struct Probe {
        let duration: Double
        let naturalSize: CGSize
        let transform: CGAffineTransform
        let displaySize: CGSize
        let frameRate: Float
        let isH264: Bool
        let hasAudio: Bool
    }

    private static func probe(_ url: URL) async -> Probe? {
        let asset = AVURLAsset(url: url)
        do {
            guard try await asset.load(.isPlayable) else { return nil }
            let duration = try await asset.load(.duration).seconds
            guard duration.isFinite, duration > 0 else { return nil }
            guard let track = try await asset.loadTracks(withMediaType: .video).first else { return nil }
            let naturalSize = try await track.load(.naturalSize)
            let transform = try await track.load(.preferredTransform)
            let frameRate = try await track.load(.nominalFrameRate)
            let descriptions = try await track.load(.formatDescriptions)
            let isH264 = descriptions.contains {
                CMFormatDescriptionGetMediaSubType($0) == kCMVideoCodecType_H264
            }
            let oriented = CGRect(origin: .zero, size: naturalSize).applying(transform)
            let displaySize = CGSize(width: abs(oriented.width), height: abs(oriented.height))
            guard displaySize.width > 0, displaySize.height > 0 else { return nil }
            let hasAudio = try await asset.loadTracks(withMediaType: .audio).isEmpty == false
            return Probe(duration: duration, naturalSize: naturalSize, transform: transform,
                         displaySize: displaySize, frameRate: frameRate, isH264: isH264,
                         hasAudio: hasAudio)
        } catch {
            return nil
        }
    }

    /// A cached/exported real cover is usable when it plays, carries a
    /// video track, matches the variant aspect and stays within the
    /// loop duration bound.
    private static func isValidRealVideo(at url: URL,
                                         spec: VariantSpec) async -> Bool {
        guard FileManager.default.fileExists(atPath: url.path),
              let probe = await probe(url) else { return false }
        let targetAspect = spec.size.width / spec.size.height
        let aspect = probe.displaySize.width / probe.displaySize.height
        return abs(aspect - targetAspect) < 0.01 && probe.duration <= maxDurationSeconds + 0.5
    }

    /// How a source's content was framed into a variant.
    private enum FramingMode: Sendable {
        /// Source already matched the variant; copied as-is.
        case directReuse
        /// Aspect-fill center-crop of the (bar-cropped) content.
        case cropFill
        /// Content aspect-fit over a blurred, aspect-filled copy of
        /// itself, so the whole subject survives inside a
        /// full-bleed frame instead of being cropped away.
        case extensionFill

        var label: String {
            switch self {
            case .directReuse: return "源视频直用"
            case .cropFill: return "裁切填充"
            case .extensionFill: return "模糊延展填充（羽化融合）"
            }
        }
    }

    /// Baked letterbox/pillarbox bars found in a source, as
    /// fractions of the display size. Providers pad square covers
    /// into taller frames with solid bars (QQ's portrait video);
    /// publishing those bars makes the lock screen show a band
    /// between flat fills, so they are cropped before framing.
    private struct BarInsets: Sendable {
        var top: CGFloat = 0
        var bottom: CGFloat = 0
        var left: CGFloat = 0
        var right: CGFloat = 0

        var hasBars: Bool { top > 0 || bottom > 0 || left > 0 || right > 0 }

        var contentRect: CGRect {
            CGRect(x: left, y: top,
                   width: max(0, 1 - left - right),
                   height: max(0, 1 - top - bottom))
        }
    }

    /// What materialize did, for diagnostics: source size, bars
    /// removed, resulting content size and framing mode.
    private struct FramingReport: Sendable {
        let sourceSize: CGSize
        let bars: BarInsets
        let contentSize: CGSize
        let mode: FramingMode
    }

    /// Turns a downloaded source into the variant's cache file:
    /// baked bars are detected and cropped first; then direct
    /// reuse when the remaining content already matches the
    /// variant aspect and constraints, otherwise a framed export
    /// (crop-fill, or blurred-extension fill when cropping would
    /// cut away too much of the subject and the source allows
    /// it). Either way the result is validated before it is
    /// published into the cache. Returns the framing report, or
    /// nil on failure.
    private static func materialize(localSource: URL, to destination: URL,
                                    spec: VariantSpec,
                                    lowResolution: Bool,
                                    extensionFillAllowed: Bool) async -> FramingReport? {
        guard let probe = await probe(localSource) else { return nil }
        let bars = await detectBars(url: localSource, duration: probe.duration)
        let contentRect = bars.contentRect
        let contentSize = CGSize(width: probe.displaySize.width * contentRect.width,
                                 height: probe.displaySize.height * contentRect.height)
        guard contentSize.width > 0, contentSize.height > 0 else { return nil }
        let targetAspect = spec.size.width / spec.size.height
        let contentAspect = contentSize.width / contentSize.height
        // Direct reuse additionally requires a silent source: the
        // export paths drop audio, a copied file would keep it.
        // A barred source never reuses — its bars are exactly what
        // must not reach the lock screen.
        let canReuse = !bars.hasBars
            && abs(contentAspect - targetAspect) < 0.001
            && probe.frameRate <= 60
            && probe.duration <= maxDurationSeconds
            && probe.isH264
            && !probe.hasAudio
        let mode: FramingMode
        if canReuse {
            let fm = FileManager.default
            let temporary = temporaryURL(for: destination)
            do {
                try fm.copyItem(at: localSource, to: temporary)
                try publish(temporary: temporary, to: destination)
            } catch {
                try? fm.removeItem(at: temporary)
                return nil
            }
            mode = .directReuse
        } else {
            // Aspect-fill crop loss: the fraction of the content
            // the crop would cut away on one axis. Past ~18% the
            // subject's edges (ears, cover text) go with it, so
            // extension fill takes over where allowed.
            let cropLoss = 1 - min(contentAspect, targetAspect) / max(contentAspect, targetAspect)
            let planned: FramingMode = (cropLoss > 0.18 && (extensionFillAllowed || bars.hasBars))
                ? .extensionFill : .cropFill
            guard let exported = await export(localSource: localSource, probe: probe,
                                              to: destination, spec: spec,
                                              lowResolution: lowResolution,
                                              contentRect: contentRect,
                                              plannedMode: planned) else { return nil }
            mode = exported
        }
        guard await isValidRealVideo(at: destination, spec: spec) else { return nil }
        return FramingReport(sourceSize: probe.displaySize, bars: bars,
                             contentSize: contentSize, mode: mode)
    }

    /// Detects baked solid bars at the frame edges. Three frames
    /// (start, middle, end) are sampled small; a row or column
    /// counts as bar only when it is near-uniform in every sampled
    /// frame, so animated content that merely touches an edge in
    /// one frame is never cropped. Any sampling failure returns
    /// no bars — the legacy framing — rather than guessing.
    private static func detectBars(url: URL, duration: Double) async -> BarInsets {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 270, height: 270)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.1, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.1, preferredTimescale: 600)
        let times = [0.0, duration * 0.5, max(0, duration - 0.15)]
        var frames: [(width: Int, height: Int, rows: [Bool], cols: [Bool],
                      rowMeans: [(r: Double, g: Double, b: Double)],
                      colMeans: [(r: Double, g: Double, b: Double)])] = []
        for seconds in times {
            guard !Task.isCancelled,
                  let image = try? await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image,
                  let sampled = uniformLines(of: image) else {
                return BarInsets()
            }
            frames.append(sampled)
        }
        guard let first = frames.first,
              frames.allSatisfy({ $0.width == first.width && $0.height == first.height }) else {
            return BarInsets()
        }
        // Edge walk: a line extends the bar only while it is
        // uniform in every frame AND its mean color stays within
        // a few counts of the edge line's. The flatness condition
        // separates baked solid bars from artwork that is merely
        // smooth along the edge (a vertical sky gradient is
        // horizontally uniform row by row, but its row means
        // drift, so the walk stops immediately).
        func meanClose(_ a: (r: Double, g: Double, b: Double),
                       _ b: (r: Double, g: Double, b: Double)) -> Bool {
            // Baked bars are one flat color (row means identical);
            // a slow gradient drifts ~0.5 counts per sampled row,
            // so a 1.5-count window stops the walk within ~1% —
            // under the 1.5% axis threshold — while real bars
            // walk their full extent.
            abs(a.r - b.r) <= 1.5 && abs(a.g - b.g) <= 1.5 && abs(a.b - b.b) <= 1.5
        }
        func leading(lines: [[Bool]], means: [(r: Double, g: Double, b: Double)]) -> Int {
            guard let edge = means.first else { return 0 }
            var count = 0
            while count < means.count,
                  lines.allSatisfy({ $0[count] }),
                  meanClose(means[count], edge) { count += 1 }
            return count
        }
        func trailing(lines: [[Bool]], means: [(r: Double, g: Double, b: Double)]) -> Int {
            guard let edge = means.last else { return 0 }
            var count = 0
            while count < means.count,
                  lines.allSatisfy({ $0[$0.count - 1 - count] }),
                  meanClose(means[means.count - 1 - count], edge) { count += 1 }
            return count
        }
        let rowLines = frames.map { $0.rows }
        let colLines = frames.map { $0.cols }
        var insets = BarInsets()
        // An axis only counts when its bars are real padding:
        // at least ~1.5% on a side and under 45% in total, so a
        // cover whose artwork legitimately runs flat to one edge
        // keeps that edge.
        let top = CGFloat(leading(lines: rowLines, means: first.rowMeans)) / CGFloat(first.height)
        let bottom = CGFloat(trailing(lines: rowLines, means: first.rowMeans)) / CGFloat(first.height)
        if top + bottom <= 0.45 {
            if top >= 0.015 { insets.top = top }
            if bottom >= 0.015 { insets.bottom = bottom }
        }
        let left = CGFloat(leading(lines: colLines, means: first.colMeans)) / CGFloat(first.width)
        let right = CGFloat(trailing(lines: colLines, means: first.colMeans)) / CGFloat(first.width)
        if left + right <= 0.45 {
            if left >= 0.015 { insets.left = left }
            if right >= 0.015 { insets.right = right }
        }
        if insets.hasBars {
            logger.info("Real cover bars detected top=\(Double(insets.top)) bottom=\(Double(insets.bottom)) left=\(Double(insets.left)) right=\(Double(insets.right))")
        }
        return insets
    }

    /// Per-row and per-column near-uniformity of one frame,
    /// sampled on a sparse grid, with each line's mean color. A
    /// line is uniform when every channel's standard deviation
    /// along it stays under 2.5 (0–255 scale): baked bars
    /// measure ~0–0.8, real artwork rows measure 4.5 and up even
    /// at soft gradients.
    private static func uniformLines(of image: CGImage) -> (width: Int, height: Int, rows: [Bool], cols: [Bool], rowMeans: [(r: Double, g: Double, b: Double)], colMeans: [(r: Double, g: Double, b: Double)])? {
        let width = image.width, height = image.height
        guard width > 8, height > 8 else { return nil }
        let bytesPerRow = width * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * height)
        let drew = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: bytesPerRow,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            ) else { return false }
            // Flip into image coordinates so buffer row 0 is the
            // image's top row (CGContext's origin is bottom-left;
            // without the flip the top and bottom insets swap).
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: 1, y: -1)
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drew else { return nil }
        func analyze(samples: [(r: Double, g: Double, b: Double)]) -> (uniform: Bool, mean: (r: Double, g: Double, b: Double)) {
            guard samples.count > 4 else { return (false, (0, 0, 0)) }
            var means: [Double] = []
            var uniform = true
            for channel in 0..<3 {
                let values = samples.map { channel == 0 ? $0.r : (channel == 1 ? $0.g : $0.b) }
                let mean = values.reduce(0, +) / Double(values.count)
                means.append(mean)
                let variance = values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(values.count)
                if variance.squareRoot() >= 2.5 { uniform = false }
            }
            return (uniform, (means[0], means[1], means[2]))
        }
        // BGRA byte order (premultipliedFirst + little-endian).
        func pixel(_ x: Int, _ y: Int) -> (r: Double, g: Double, b: Double) {
            let offset = y * bytesPerRow + x * 4
            return (Double(pixels[offset + 2]), Double(pixels[offset + 1]), Double(pixels[offset]))
        }
        let xStep = max(1, width / 90)
        let yStep = max(1, height / 90)
        var rows: [Bool] = []
        var rowMeans: [(r: Double, g: Double, b: Double)] = []
        rows.reserveCapacity(height)
        rowMeans.reserveCapacity(height)
        for y in 0..<height {
            var samples: [(r: Double, g: Double, b: Double)] = []
            var x = 0
            while x < width { samples.append(pixel(x, y)); x += xStep }
            let result = analyze(samples: samples)
            rows.append(result.uniform)
            rowMeans.append(result.mean)
        }
        var cols: [Bool] = []
        var colMeans: [(r: Double, g: Double, b: Double)] = []
        cols.reserveCapacity(width)
        colMeans.reserveCapacity(width)
        for x in 0..<width {
            var samples: [(r: Double, g: Double, b: Double)] = []
            var y = 0
            while y < height { samples.append(pixel(x, y)); y += yStep }
            let result = analyze(samples: samples)
            cols.append(result.uniform)
            colMeans.append(result.mean)
        }
        return (width, height, rows, cols, rowMeans, colMeans)
    }

    /// Framed export dispatcher. Upright sources (the normal case
    /// for provider covers) go through the reader/writer path, which
    /// decodes and encodes with VideoToolbox and keeps working while
    /// the app is backgrounded behind the lock screen — an
    /// `AVVideoComposition` export cannot use the GPU there and would
    /// fail on exactly the auto-next track changes this feature serves.
    /// Rotated sources (non-identity preferred transform) need the
    /// composition path to bake orientation in; it is also the second
    /// chance when the reader path rejects a source. Returns the
    /// framing mode actually used (the composition path always
    /// crop-fills; extension fill needs the CPU path), or nil on
    /// failure.
    private static func export(localSource: URL, probe: Probe, to destination: URL,
                               spec: VariantSpec,
                               lowResolution: Bool,
                               contentRect: CGRect,
                               plannedMode: FramingMode) async -> FramingMode? {
        if probe.transform.isIdentity,
           await exportWithReaderWriter(localSource: localSource, probe: probe,
                                        to: destination, spec: spec,
                                        lowResolution: lowResolution,
                                        contentRect: contentRect,
                                        mode: plannedMode) {
            return plannedMode
        }
        guard !Task.isCancelled else { return nil }
        let composed = await exportWithComposition(localSource: localSource, probe: probe,
                                                   to: destination, spec: spec,
                                                   contentRect: contentRect)
        return composed ? .cropFill : nil
    }

    /// Decode → scale-to-fill → H.264 encode, mirroring the synthetic
    /// renderer's writer settings (3 Mb/s high tier, 1.2 Mb/s low).
    /// Frames above the target rate are dropped by presentation time;
    /// the reader's time range truncates to 30 s; audio is not read.
    /// The reader only decodes: `AVAssetReaderTrackOutput` accepts
    /// pixel-format keys only and throws an uncatchable
    /// NSInvalidArgumentException for scaling keys, so the
    /// aspect-fill crop/scale happens on the CPU (vImage) between
    /// the reader and the writer's pixel-buffer adaptor.
    private static func exportWithReaderWriter(localSource: URL, probe: Probe, to destination: URL,
                                               spec: VariantSpec,
                                               lowResolution: Bool,
                                               contentRect: CGRect,
                                               mode: FramingMode) async -> Bool {
        let asset = AVURLAsset(url: localSource)
        guard let tracks = try? await asset.loadTracks(withMediaType: .video),
              let sourceTrack = tracks.first else {
            return false
        }
        let exportSeconds = min(probe.duration, maxDurationSeconds)
        let timeRange = CMTimeRange(start: .zero,
                                    duration: CMTime(seconds: exportSeconds, preferredTimescale: 600))
        let sourceFPS = probe.frameRate > 0 ? probe.frameRate : 30
        let targetFPS: Int32 = sourceFPS > 60 ? 30 : Int32(min(60, max(1, sourceFPS.rounded())))
        let frameInterval = 1.0 / Double(targetFPS)

        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            return false
        }
        reader.timeRange = timeRange
        let width = Int(spec.size.width), height = Int(spec.size.height)
        // Pixel format only. Size and scaling keys belong to the
        // writer side; handing them to the reader throws
        // NSInvalidArgumentException at init, which Swift error
        // handling cannot catch.
        let output = AVAssetReaderTrackOutput(track: sourceTrack, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        guard reader.canAdd(output) else { return false }
        reader.add(output)

        let temporary = temporaryURL(for: destination)
        let fm = FileManager.default
        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: temporary, fileType: .mp4)
        } catch {
            return false
        }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: lowResolution ? 1_200_000 : 3_000_000,
                AVVideoExpectedSourceFrameRateKey: targetFPS,
            ],
        ])
        // Frames arrive already framed to the variant size (see
        // framedFrame), so the writer consumes pooled pixel
        // buffers exactly like the synthetic renderer does.
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ])
        guard writer.canAdd(input) else { return false }
        writer.add(input)
        guard reader.startReading(), writer.startWriting() else {
            try? fm.removeItem(at: temporary)
            return false
        }

        var started = false
        var writtenFrames = 0
        var firstPTS = CMTime.zero
        var lastKeptSeconds = -Double.greatestFiniteMagnitude
        var lastEndTime = CMTime.zero
        while reader.status == .reading {
            guard !Task.isCancelled else {
                reader.cancelReading()
                writer.cancelWriting()
                try? fm.removeItem(at: temporary)
                return false
            }
            guard let sample = output.copyNextSampleBuffer() else { break }
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            let ptsSeconds = pts.seconds
            guard ptsSeconds.isFinite else { continue }
            if started, ptsSeconds - lastKeptSeconds < frameInterval - 0.001 { continue }
            // Decode output is at the source's natural size; frame
            // it to the variant size on the CPU. A frame that
            // cannot be converted is skipped, exactly like a frame
            // whose timing copy failed before.
            guard let imageBuffer = CMSampleBufferGetImageBuffer(sample),
                  let pool = adaptor.pixelBufferPool,
                  let scaled = Self.framedFrame(from: imageBuffer, targetWidth: width,
                                                targetHeight: height, pool: pool,
                                                contentRect: contentRect,
                                                mode: mode) else { continue }
            if !started {
                // Rebase onto a zero-based timeline so the published
                // file's first frame sits at time zero, where the
                // preview generator looks for it. Anchored on the
                // first frame that actually converts, so a skipped
                // first frame cannot leave a gap at time zero.
                firstPTS = pts
                writer.startSession(atSourceTime: .zero)
                started = true
            }
            // Stall timeout aligned with renderSyntheticVideo: an
            // encoder that stops accepting data without erroring
            // must not spin here until the track changes.
            let waitStarted = Date()
            while !input.isReadyForMoreMediaData {
                guard !Task.isCancelled, writer.status == .writing,
                      Date().timeIntervalSince(waitStarted) < 2 else {
                    reader.cancelReading()
                    writer.cancelWriting()
                    try? fm.removeItem(at: temporary)
                    return false
                }
                try? await Task.sleep(nanoseconds: 4_000_000)
            }
            let rebasedPTS = pts - firstPTS
            guard adaptor.append(scaled, withPresentationTime: rebasedPTS) else {
                reader.cancelReading()
                writer.cancelWriting()
                try? fm.removeItem(at: temporary)
                return false
            }
            writtenFrames += 1
            lastKeptSeconds = ptsSeconds
            let sampleDuration = CMSampleBufferGetDuration(sample)
            lastEndTime = sampleDuration.isNumeric ? rebasedPTS + sampleDuration : rebasedPTS
        }
        guard started, writtenFrames > 0, reader.status == .completed,
              writer.status == .writing, !Task.isCancelled else {
            if writer.status == .writing { writer.cancelWriting() }
            try? fm.removeItem(at: temporary)
            return false
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: lastEndTime)
        await writer.finishWriting()
        guard writer.status == .completed, !Task.isCancelled else {
            try? fm.removeItem(at: temporary)
            return false
        }
        do {
            try publish(temporary: temporary, to: destination)
            logger.info("Real cover reader export done frames=\(writtenFrames) fps=\(targetFPS)")
            return true
        } catch {
            try? fm.removeItem(at: temporary)
            return false
        }
    }

    /// Frames one decoded frame into a pooled target-size buffer:
    /// the bar-cropped content rect is either aspect-fill
    /// center-cropped (`.cropFill` — the ResizeAspectFill
    /// semantics the reader cannot perform) or aspect-fit over a
    /// blurred aspect-fill copy of itself (`.extensionFill`,
    /// feather-blended at the fit boundary so no seam line
    /// shows), so the subject stays whole inside a full-bleed
    /// frame. Runs on
    /// the CPU via vImage, so it stays safe while the app is
    /// backgrounded behind the lock screen (no GPU context
    /// involved). This path only ever sees upright sources (the
    /// dispatcher sends rotated ones to the composition export),
    /// so the buffer's pixel size is the source's display size
    /// and the normalized content rect maps straight onto it.
    /// BGRA is scaled as four 8-bit channels; channel order does
    /// not affect per-channel resampling, and decoded video
    /// frames are opaque.
    private static func framedFrame(from source: CVPixelBuffer, targetWidth: Int,
                                    targetHeight: Int, pool: CVPixelBufferPool,
                                    contentRect: CGRect,
                                    mode: FramingMode) -> CVPixelBuffer? {
        let sourceWidth = CVPixelBufferGetWidth(source)
        let sourceHeight = CVPixelBufferGetHeight(source)
        guard sourceWidth > 0, sourceHeight > 0, targetWidth > 0, targetHeight > 0,
              !CVPixelBufferIsPlanar(source) else { return nil }

        // Content rectangle in source pixels (baked bars excluded).
        let contentX = max(0, min(sourceWidth - 1, Int((contentRect.minX * CGFloat(sourceWidth)).rounded())))
        let contentY = max(0, min(sourceHeight - 1, Int((contentRect.minY * CGFloat(sourceHeight)).rounded())))
        let contentWidth = max(1, min(sourceWidth - contentX, Int((contentRect.width * CGFloat(sourceWidth)).rounded())))
        let contentHeight = max(1, min(sourceHeight - contentY, Int((contentRect.height * CGFloat(sourceHeight)).rounded())))

        var destination: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &destination) == kCVReturnSuccess,
              let destination else { return nil }
        guard CVPixelBufferLockBaseAddress(source, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(source, .readOnly) }
        guard CVPixelBufferLockBaseAddress(destination, []) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(destination, []) }
        guard let sourceBase = CVPixelBufferGetBaseAddress(source),
              let destinationBase = CVPixelBufferGetBaseAddress(destination) else { return nil }
        let sourceRowBytes = CVPixelBufferGetBytesPerRow(source)
        let destinationRowBytes = CVPixelBufferGetBytesPerRow(destination)

        // A view into the source at a pixel rectangle: same row
        // stride, base advanced to the rectangle's origin (4 bytes
        // per BGRA pixel).
        func sourceView(x: Int, y: Int, width: Int, height: Int) -> vImage_Buffer {
            vImage_Buffer(
                data: sourceBase.advanced(by: y * sourceRowBytes + x * 4),
                height: vImagePixelCount(height),
                width: vImagePixelCount(width),
                rowBytes: sourceRowBytes)
        }
        func destinationView() -> vImage_Buffer {
            vImage_Buffer(
                data: destinationBase,
                height: vImagePixelCount(targetHeight),
                width: vImagePixelCount(targetWidth),
                rowBytes: destinationRowBytes)
        }
        // Lanczos resampling to match the quality of the
        // VideoToolbox scaling this replaces.
        func scale(_ from: inout vImage_Buffer, to: inout vImage_Buffer) -> Bool {
            vImageScale_ARGB8888(&from, &to, nil,
                                 vImage_Flags(kvImageHighQualityResampling)) == kvImageNoError
        }

        switch mode {
        case .directReuse:
            return nil // Unreachable: reuse never reaches the exporter.
        case .cropFill:
            // Center-crop rectangle with the target aspect, inside
            // the content: keep the full extent on the axis that
            // is relatively shorter, trim the other symmetrically.
            let contentAspect = Double(contentWidth) / Double(contentHeight)
            let targetAspect = Double(targetWidth) / Double(targetHeight)
            var cropWidth = contentWidth
            var cropHeight = contentHeight
            if contentAspect > targetAspect {
                cropWidth = Int((Double(contentHeight) * targetAspect).rounded())
            } else if contentAspect < targetAspect {
                cropHeight = Int((Double(contentWidth) / targetAspect).rounded())
            }
            cropWidth = max(1, min(contentWidth, cropWidth))
            cropHeight = max(1, min(contentHeight, cropHeight))
            let cropX = contentX + (contentWidth - cropWidth) / 2
            let cropY = contentY + (contentHeight - cropHeight) / 2
            var from = sourceView(x: cropX, y: cropY, width: cropWidth, height: cropHeight)
            var to = destinationView()
            return scale(&from, to: &to) ? destination : nil
        case .extensionFill:
            // Background: the content aspect-filled, blurred by a
            // downscale/upscale round trip (a tiny intermediate
            // scaled back up with Lanczos is a smooth blur without
            // convolution temp buffers).
            let tinyWidth = 18
            let tinyHeight = max(2, Int((Double(tinyWidth) * Double(targetHeight) / Double(targetWidth)).rounded()))
            guard let tiny = makePixelBuffer(width: tinyWidth, height: tinyHeight),
                  CVPixelBufferLockBaseAddress(tiny, []) == kCVReturnSuccess else { return nil }
            var tinyOK = false
            if let tinyBase = CVPixelBufferGetBaseAddress(tiny) {
                var content = sourceView(x: contentX, y: contentY, width: contentWidth, height: contentHeight)
                var tinyView = vImage_Buffer(
                    data: tinyBase,
                    height: vImagePixelCount(tinyHeight),
                    width: vImagePixelCount(tinyWidth),
                    rowBytes: CVPixelBufferGetBytesPerRow(tiny))
                tinyOK = scale(&content, to: &tinyView)
                if tinyOK {
                    var to = destinationView()
                    tinyOK = scale(&tinyView, to: &to)
                }
            }
            CVPixelBufferUnlockBaseAddress(tiny, [])
            guard tinyOK else { return nil }
            // Foreground: the whole content aspect-fit, centered
            // over the blurred background. One axis always spans
            // the full target, so the subject is never shrunk
            // beyond the fit.
            let fitScale = min(Double(targetWidth) / Double(contentWidth),
                               Double(targetHeight) / Double(contentHeight))
            let fitWidth = max(1, Int((Double(contentWidth) * fitScale).rounded()))
            let fitHeight = max(1, Int((Double(contentHeight) * fitScale).rounded()))
            guard let fitted = makePixelBuffer(width: fitWidth, height: fitHeight),
                  CVPixelBufferLockBaseAddress(fitted, []) == kCVReturnSuccess else { return nil }
            var fitOK = false
            if let fittedBase = CVPixelBufferGetBaseAddress(fitted) {
                var content = sourceView(x: contentX, y: contentY, width: contentWidth, height: contentHeight)
                let fittedRowBytes = CVPixelBufferGetBytesPerRow(fitted)
                var fittedView = vImage_Buffer(
                    data: fittedBase,
                    height: vImagePixelCount(fitHeight),
                    width: vImagePixelCount(fitWidth),
                    rowBytes: fittedRowBytes)
                fitOK = scale(&content, to: &fittedView)
                if fitOK {
                    compositeFeatheredForeground(
                        fittedBase: fittedBase, fittedRowBytes: fittedRowBytes,
                        fitWidth: fitWidth, fitHeight: fitHeight,
                        destinationBase: destinationBase,
                        destinationRowBytes: destinationRowBytes,
                        targetWidth: targetWidth, targetHeight: targetHeight)
                }
            }
            CVPixelBufferUnlockBaseAddress(fitted, [])
            return fitOK ? destination : nil
        }
    }

    /// Composites the aspect-fit foreground over the blurred
    /// background already in the destination, feathering the fit
    /// boundary. A hard rectangular paste steps brightness,
    /// color and sharpness at the fit edge — on the lock screen
    /// that step read as a visible seam line across the cover
    /// (verified on device 2026-12-13, QQ 天外来物). Instead,
    /// within a transition band straddling each fit edge the
    /// foreground fades in with a smoothstep ramp: outside the
    /// fit rect the foreground sample is edge-clamped, so the
    /// blend runs from pure background, through the foreground's
    /// edge color, to the untouched foreground, and every
    /// quantity crosses the boundary continuously. The band
    /// geometry derives only from the fit rect, so all frames
    /// of a clip blend identically and the loop cannot flicker;
    /// interior pixels copy verbatim. BGRA: the three color
    /// channels blend, alpha stays opaque (decoded cover frames
    /// are opaque).
    private static func compositeFeatheredForeground(
        fittedBase: UnsafeMutableRawPointer, fittedRowBytes: Int,
        fitWidth: Int, fitHeight: Int,
        destinationBase: UnsafeMutableRawPointer, destinationRowBytes: Int,
        targetWidth: Int, targetHeight: Int
    ) {
        let offsetX = (targetWidth - fitWidth) / 2
        let offsetY = (targetHeight - fitHeight) / 2
        // Feather half-width: ~72 px at the 720-wide tier (a
        // 144 px transition), scaled down with the variant and
        // never wider than the fill band it softens or a third
        // of the fitted extent, so the subject's interior is
        // never blended.
        func featherHalf(fillBand: Int, fitLength: Int) -> Int {
            guard fillBand > 0 else { return 0 }
            let base = max(16, min(72, min(targetWidth, targetHeight) / 10))
            return max(8, min(base, max(fillBand, 8), max(fitLength / 3, 8)))
        }
        // Per-axis foreground weight: 1 deep inside the fit rect,
        // 0 in the fill band, smoothstep across the feather
        // band centered on the fit edge. A zero half-width (the
        // fit spans the target on this axis) is all ones.
        func axisAlpha(length: Int, offset: Int, fitLength: Int, half: Int) -> [Float] {
            guard half > 0 else { return [Float](repeating: 1, count: length) }
            let lastInside = offset + fitLength - 1
            return (0..<length).map { index in
                let depth = min(index - offset, lastInside - index)
                let t = min(1, max(0, (Float(depth) + Float(half)) / Float(2 * half)))
                return t * t * (3 - 2 * t)
            }
        }
        let halfX = featherHalf(fillBand: offsetX, fitLength: fitWidth)
        let halfY = featherHalf(fillBand: offsetY, fitLength: fitHeight)
        let alphaX = axisAlpha(length: targetWidth, offset: offsetX, fitLength: fitWidth, half: halfX)
        let alphaY = axisAlpha(length: targetHeight, offset: offsetY, fitLength: fitHeight, half: halfY)
        for y in 0..<targetHeight {
            let rowAlpha = alphaY[y]
            if rowAlpha <= 0 { continue }
            let sourceY = min(max(y - offsetY, 0), fitHeight - 1)
            let destinationRow = destinationBase.advanced(by: y * destinationRowBytes)
            let sourceRow = fittedBase.advanced(by: sourceY * fittedRowBytes)
            if rowAlpha >= 1, halfX == 0 {
                destinationRow.advanced(by: offsetX * 4)
                    .copyMemory(from: sourceRow, byteCount: fitWidth * 4)
                continue
            }
            let destination = destinationRow.assumingMemoryBound(to: UInt8.self)
            let source = sourceRow.assumingMemoryBound(to: UInt8.self)
            for x in 0..<targetWidth {
                let alpha = rowAlpha * alphaX[x]
                if alpha <= 0 { continue }
                let sourceX = min(max(x - offsetX, 0), fitWidth - 1)
                let di = x * 4
                let si = sourceX * 4
                if alpha >= 1 {
                    destination[di] = source[si]
                    destination[di + 1] = source[si + 1]
                    destination[di + 2] = source[si + 2]
                } else {
                    let inverse = 1 - alpha
                    destination[di] = UInt8(min(255, Float(source[si]) * alpha + Float(destination[di]) * inverse + 0.5))
                    destination[di + 1] = UInt8(min(255, Float(source[si + 1]) * alpha + Float(destination[di + 1]) * inverse + 0.5))
                    destination[di + 2] = UInt8(min(255, Float(source[si + 2]) * alpha + Float(destination[di + 2]) * inverse + 0.5))
                }
                destination[di + 3] = 255
            }
        }
    }

    /// A standalone BGRA pixel buffer for framing intermediates
    /// (the writer pool only vends target-size buffers).
    private static func makePixelBuffer(width: Int, height: Int) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &buffer)
        return status == kCVReturnSuccess ? buffer : nil
    }

    /// Composition export for rotated sources: scale-to-fill into the
    /// variant size with orientation baked in, frame rate capped
    /// (sources above 60 fps come down to 30), duration truncated to
    /// 30 s, audio dropped (a cover loop needs none). Always
    /// crop-fills the bar-cropped content — blurred-extension fill
    /// needs the CPU path's per-frame compositing, and rotated
    /// provider covers are rare enough that bar removal plus
    /// crop-fill is the right trade there.
    private static func exportWithComposition(localSource: URL, probe: Probe, to destination: URL,
                                              spec: VariantSpec,
                                              contentRect: CGRect) async -> Bool {
        let asset = AVURLAsset(url: localSource)
        guard let tracks = try? await asset.loadTracks(withMediaType: .video),
              let sourceTrack = tracks.first else {
            return false
        }
        let exportSeconds = min(probe.duration, maxDurationSeconds)
        let timeRange = CMTimeRange(start: .zero,
                                    duration: CMTime(seconds: exportSeconds, preferredTimescale: 600))

        let compositionAsset = AVMutableComposition()
        guard let compositionTrack = compositionAsset.addMutableTrack(
            withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            return false
        }
        do {
            try compositionTrack.insertTimeRange(timeRange, of: sourceTrack, at: .zero)
        } catch {
            return false
        }
        // The layer instruction applies the full fill transform (source
        // orientation included), so the composition track itself stays
        // unrotated to avoid applying the orientation twice.
        compositionTrack.preferredTransform = .identity

        let sourceFPS = probe.frameRate > 0 ? probe.frameRate : 30
        let fps: Int32 = sourceFPS > 60 ? 30 : Int32(min(60, max(1, sourceFPS.rounded())))
        let videoComposition = AVMutableVideoComposition()
        videoComposition.renderSize = spec.size
        videoComposition.frameDuration = CMTime(value: 1, timescale: fps)
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = timeRange
        let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: compositionTrack)
        layer.setTransform(fillTransform(probe: probe, targetSize: spec.size, contentRect: contentRect), at: .zero)
        instruction.layerInstructions = [layer]
        videoComposition.instructions = [instruction]

        guard let session = AVAssetExportSession(asset: compositionAsset,
                                                 presetName: AVAssetExportPresetHighestQuality) else {
            return false
        }
        let temporary = temporaryURL(for: destination)
        session.outputURL = temporary
        session.outputFileType = .mp4
        session.videoComposition = videoComposition
        session.timeRange = timeRange
        session.shouldOptimizeForNetworkUse = true

        let box = ExportBox(session: session)
        let completed = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                // Cancellation may land before the export starts:
                // resume immediately instead of relying on a
                // completion handler for an export that never
                // began (which would hang the continuation).
                if Task.isCancelled {
                    continuation.resume(returning: false)
                    return
                }
                box.session.exportAsynchronously {
                    continuation.resume(returning: box.session.status == .completed)
                }
            }
        } onCancel: {
            box.session.cancelExport()
        }
        let fm = FileManager.default
        guard completed, !Task.isCancelled else {
            try? fm.removeItem(at: temporary)
            return false
        }
        do {
            try publish(temporary: temporary, to: destination)
            return true
        } catch {
            try? fm.removeItem(at: temporary)
            return false
        }
    }

    /// Scale-to-fill transform from the source's natural pixels into
    /// the target size: apply the track orientation, normalize its
    /// origin, shift the bar-cropped content rect to the origin,
    /// scale by the fill factor, then center.
    private static func fillTransform(probe: Probe, targetSize: CGSize,
                                      contentRect: CGRect) -> CGAffineTransform {
        let oriented = CGRect(origin: .zero, size: probe.naturalSize).applying(probe.transform)
        let displayWidth = abs(oriented.width)
        let displayHeight = abs(oriented.height)
        let contentWidth = displayWidth * contentRect.width
        let contentHeight = displayHeight * contentRect.height
        let scale = max(targetSize.width / contentWidth, targetSize.height / contentHeight)
        let tx = (targetSize.width - contentWidth * scale) / 2
        let ty = (targetSize.height - contentHeight * scale) / 2
        return probe.transform
            .concatenating(CGAffineTransform(translationX: -oriented.origin.x, y: -oriented.origin.y))
            .concatenating(CGAffineTransform(translationX: -contentRect.minX * displayWidth,
                                             y: -contentRect.minY * displayHeight))
            .concatenating(CGAffineTransform(scaleX: scale, y: scale))
            .concatenating(CGAffineTransform(translationX: tx, y: ty))
    }

    // MARK: - Preview

    /// The preview is the published file's own first frame (orientation
    /// applied, aspect-filled to the variant size), so the system's
    /// preview-to-video crossfade has no framing jump. The static cover
    /// is only a fallback for a generator failure.
    private static func previewImage(for fileURL: URL,
                                     spec: VariantSpec,
                                     fallback: UIImage) async -> UIImage? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: fileURL))
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        generator.maximumSize = spec.size
        if let cgImage = try? await generator.image(at: .zero).image {
            return aspectFilled(cgImage: cgImage, size: spec.size)
        }
        // A reused source whose first frame sits slightly after zero
        // can miss the exact-time request; the nearest early frame is
        // still the cover's opening frame.
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)
        if let cgImage = try? await generator.image(at: .zero).image {
            return aspectFilled(cgImage: cgImage, size: spec.size)
        }
        guard let cgImage = fallback.cgImage else { return fallback }
        return aspectFilled(cgImage: cgImage, size: spec.size)
    }

    private static func aspectFilled(cgImage: CGImage, size: CGSize) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            let image = UIImage(cgImage: cgImage)
            let ratio = max(size.width / image.size.width, size.height / image.size.height)
            let drawSize = CGSize(width: image.size.width * ratio, height: image.size.height * ratio)
            image.draw(in: CGRect(x: (size.width - drawSize.width) / 2,
                                  y: (size.height - drawSize.height) / 2,
                                  width: drawSize.width, height: drawSize.height))
        }
    }

    // MARK: - Synthetic fallback

    /// Renders the static cover into seamless zoom/drift loops, one
    /// per variant. The preview image renders frame 0's exact
    /// transform (zoom `firstFrameZoom`, drift 0) through the same
    /// bitmap format the encoder consumes, so the system's
    /// preview-to-video crossfade has no visible jump.
    private static func syntheticArtworks(for image: UIImage, key: String,
                                          lowResolution: Bool) async -> [String: MPMediaItemAnimatedArtwork] {
        guard !Task.isCancelled, let cgImage = uprightCGImage(image),
              let pixels = UIImage(cgImage: cgImage).pngData() else { return [:] }
        // The normalized image content distinguishes a placeholder from its replacement.
        let contentID = sha256Hex(pixels)
        let resourceID = "\(syntheticRenderVersion)-\(sha256Hex(Data(key.utf8)))-\(contentID)-\(lowResolution ? "lo" : "hi")"
        guard !Task.isCancelled else { return [:] }
        let source = RenderSource(image: cgImage)
        let specs = variantSpecs(lowResolution: lowResolution)
        async let first = cache.syntheticVideo(source: source, size: specs[0].size,
                                               identifier: "\(resourceID)-\(specs[0].name)", lowResolution: lowResolution)
        async let second = cache.syntheticVideo(source: source, size: specs[1].size,
                                                identifier: "\(resourceID)-\(specs[1].name)", lowResolution: lowResolution)
        let leases = await [first, second]
        guard !Task.isCancelled else { return [:] }
        var result: [String: MPMediaItemAnimatedArtwork] = [:]
        for (spec, lease) in zip(specs, leases) {
            guard let lease else { continue }
            let identifier = "\(resourceID)-\(spec.name)"
            // Box the preview: the handlers are @Sendable and
            // UIImage's Sendable conformance is SDK-dependent.
            let preview = PreviewBox(image: firstFramePreview(cgImage, size: spec.size))
            result[spec.infoKey] = MPMediaItemAnimatedArtwork(
                artworkID: identifier,
                previewImageRequestHandler: { _ in
                    // Both handlers retain the lease as long as the system retains the artwork.
                    logger.info("System preview request id=\(identifier, privacy: .public) file=\(lease.url.lastPathComponent, privacy: .public)")
                    return preview.image
                },
                videoAssetFileURLRequestHandler: { _ in
                    logger.info("System video request id=\(identifier, privacy: .public)")
                    return lease.url
                }
            )
        }
        logger.info("Synthetic artwork ready variants=\(result.count)")
        return result
    }

    private struct RenderSource: @unchecked Sendable {
        let image: CGImage
    }

    /// Draws one loop frame: aspect-fill scaled by `zoomFactor`,
    /// centered, shifted vertically by `drift`. Both the video
    /// renderer and the preview image go through here so their
    /// framing cannot drift apart.
    private static func drawFrame(into context: CGContext, cgImage: CGImage, size: CGSize,
                                  zoomFactor: CGFloat, drift: CGFloat) {
        let imageWidth = CGFloat(cgImage.width), imageHeight = CGFloat(cgImage.height)
        let fill = max(size.width / imageWidth, size.height / imageHeight)
        let zoom = fill * zoomFactor
        let drawWidth = imageWidth * zoom, drawHeight = imageHeight * zoom
        context.setFillColor(UIColor.black.cgColor)
        context.fill(CGRect(origin: .zero, size: size))
        context.interpolationQuality = .high
        // Preserve the existing correct orientation; do not flip the context.
        context.draw(cgImage, in: CGRect(x: (size.width - drawWidth) / 2,
                                         y: (size.height - drawHeight) / 2 + drift,
                                         width: drawWidth, height: drawHeight))
    }

    /// The preview the system shows before (and between) video
    /// frames. Apple requires it to match the video's first frame,
    /// so it renders frame 0's exact transform. Falls back to a
    /// plain aspect-fill only if the bitmap context cannot be made.
    private static func firstFramePreview(_ cgImage: CGImage, size: CGSize) -> UIImage {
        let width = Int(size.width), height = Int(size.height)
        if let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) {
            drawFrame(into: context, cgImage: cgImage, size: size,
                      zoomFactor: firstFrameZoom, drift: 0)
            if let rendered = context.makeImage() { return UIImage(cgImage: rendered) }
        }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            let image = UIImage(cgImage: cgImage)
            let ratio = max(size.width / image.size.width, size.height / image.size.height) * firstFrameZoom
            let drawSize = CGSize(width: image.size.width * ratio, height: image.size.height * ratio)
            image.draw(in: CGRect(x: (size.width - drawSize.width) / 2, y: (size.height - drawSize.height) / 2,
                                  width: drawSize.width, height: drawSize.height))
        }
    }

    private static func uprightCGImage(_ image: UIImage) -> CGImage? {
        if image.imageOrientation == .up, let cgImage = image.cgImage { return cgImage }
        guard image.size.width > 0, image.size.height > 0 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        return UIGraphicsImageRenderer(size: image.size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: image.size))
        }.cgImage
    }

    private static func validSyntheticVideo(at url: URL, size: CGSize) async -> Bool {
        do {
            let asset = AVURLAsset(url: url)
            guard try await asset.load(.isPlayable) else { return false }
            let duration = try await asset.load(.duration)
            let tracks = try await asset.loadTracks(withMediaType: .video)
            guard let track = tracks.first else { return false }
            let naturalSize = try await track.load(.naturalSize)
            return duration.seconds.isFinite && abs(duration.seconds - 6) < 0.1 && naturalSize == size
        } catch {
            return false
        }
    }

    /// Renders one 6 s / 24 fps loop. Only a completed, validated
    /// video is published (same-volume move), so a cancelled render
    /// never leaves a truncated file in the cache.
    private static func renderSyntheticVideo(source: RenderSource, size: CGSize, identifier: String,
                                             lowResolution: Bool) async -> URL? {
        let fm = FileManager.default
        let url = cacheDirectory.appendingPathComponent("\(identifier).mp4")
        if fm.fileExists(atPath: url.path), await validSyntheticVideo(at: url, size: size) {
            logger.info("Synthetic cache hit id=\(identifier, privacy: .public)")
            return Task.isCancelled ? nil : url
        }
        guard !Task.isCancelled else { return nil }
        let temporaryURL = cacheDirectory.appendingPathComponent("\(identifier)-\(UUID().uuidString).tmp.mp4")
        var completed = false
        defer {
            try? fm.removeItem(at: temporaryURL)
            logger.info("Synthetic render finished id=\(identifier, privacy: .public) complete=\(completed) cancelled=\(Task.isCancelled)")
        }
        do {
            try fm.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
            let writer = try AVAssetWriter(outputURL: temporaryURL, fileType: .mp4)
            defer { if writer.status == .writing { writer.cancelWriting() } }
            let width = Int(size.width), height = Int(size.height)
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: lowResolution ? 1_200_000 : 3_000_000,
                    AVVideoExpectedSourceFrameRateKey: 24
                ]
            ])
            let adaptor = AVAssetWriterInputPixelBufferAdaptor(
                assetWriterInput: input,
                sourcePixelBufferAttributes: [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                    kCVPixelBufferWidthKey as String: width,
                    kCVPixelBufferHeightKey as String: height
                ])
            guard writer.canAdd(input) else { return nil }
            writer.add(input)
            guard writer.startWriting() else { return nil }
            writer.startSession(atSourceTime: .zero)
            let fps: Int32 = 24
            let frames = 144
            let cgImage = source.image
            var writtenFrames = 0
            for index in 0..<frames {
                let waitingSince = ProcessInfo.processInfo.systemUptime
                while !input.isReadyForMoreMediaData {
                    guard !Task.isCancelled, writer.status == .writing,
                          ProcessInfo.processInfo.systemUptime - waitingSince < 2 else { return nil }
                    try await Task.sleep(nanoseconds: 4_000_000)
                }
                guard !Task.isCancelled, writer.status == .writing,
                      let pool = adaptor.pixelBufferPool else { return nil }
                var buffer: CVPixelBuffer?
                guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess,
                      let buffer else { return nil }
                guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { return nil }
                let drewFrame: Bool = {
                    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
                    guard let context = CGContext(
                        data: CVPixelBufferGetBaseAddress(buffer),
                        width: width, height: height, bitsPerComponent: 8,
                        bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                        space: CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
                    ) else { return false }
                    let angle = 2 * Double.pi * Double(index) / Double(frames)
                    let phase = 0.5 - 0.5 * cos(angle)
                    // Frame 0: phase 0, drift 0, zoom firstFrameZoom — the
                    // exact transform firstFramePreview renders. The 5%
                    // overscan exceeds the 2% vertical drift at every phase.
                    let zoomFactor = firstFrameZoom + CGFloat(0.14 * phase)
                    let drift = CGFloat(height) * 0.02 * CGFloat(sin(angle))
                    drawFrame(into: context, cgImage: cgImage, size: size,
                              zoomFactor: zoomFactor, drift: drift)
                    return true
                }()
                guard drewFrame, adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: fps)) else { return nil }
                writtenFrames += 1
            }
            guard writtenFrames == frames, !Task.isCancelled else { return nil }
            input.markAsFinished()
            writer.endSession(atSourceTime: CMTime(value: CMTimeValue(frames), timescale: fps))
            await writer.finishWriting()
            guard writer.status == .completed, !Task.isCancelled else { return nil }
            guard await validSyntheticVideo(at: temporaryURL, size: size), !Task.isCancelled else { return nil }
            try publish(temporary: temporaryURL, to: url)
            completed = true
            return url
        } catch {
            logger.error("Synthetic render failed id=\(identifier, privacy: .public) error=\(String(describing: error), privacy: .public)")
            return nil
        }
    }

    // MARK: - Cache plumbing

    private static func temporaryURL(for destination: URL) -> URL {
        destination.deletingLastPathComponent()
            .appendingPathComponent("\(destination.deletingPathExtension().lastPathComponent)-\(UUID().uuidString).tmp.mp4")
    }

    private static func publish(temporary: URL, to destination: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) {
            _ = try fm.replaceItemAt(destination, withItemAt: temporary)
        } else {
            try fm.moveItem(at: temporary, to: destination)
        }
    }

    private static func stableURLString(_ url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url.absoluteString
        }
        components.query = nil
        components.fragment = nil
        return components.string ?? url.absoluteString
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func sanitized(_ value: String) -> String {
        String(value.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" })
    }

    // MARK: - Negative cache (UserDefaults, 7-day TTL)

    private static func isNegativeCached(_ key: String) -> Bool {
        isTimestampCached(key, ttl: negativeTTL)
    }

    /// Shared timestamp check behind the 7-day "no cover" negative
    /// cache and the shorter materialize-failure cooldown; the
    /// TTLs stay independent so neither changes the other's
    /// semantics.
    private static func isTimestampCached(_ key: String, ttl: TimeInterval) -> Bool {
        let stamp = UserDefaults.standard.double(forKey: key)
        guard stamp > 0 else { return false }
        if Date().timeIntervalSince1970 - stamp < ttl { return true }
        UserDefaults.standard.removeObject(forKey: key)
        return false
    }

    private static func setNegativeCache(_ key: String) {
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: key)
    }

    private static func clearNegativeCache(_ key: String) {
        UserDefaults.standard.removeObject(forKey: key)
    }

    // MARK: - Materialize-failure cooldown (UserDefaults, 1-hour TTL)

    private static func failureCooldownKey(_ cacheKey: String) -> String {
        "dynamicCover.fail.\(cacheKey)"
    }

    private static func isFailureCooledDown(_ cacheKey: String) -> Bool {
        isTimestampCached(failureCooldownKey(cacheKey), ttl: materializeFailTTL)
    }

    private static func setFailureCooldown(_ cacheKey: String) {
        setNegativeCache(failureCooldownKey(cacheKey))
    }

    private static func clearFailureCooldown(_ cacheKey: String) {
        clearNegativeCache(failureCooldownKey(cacheKey))
    }

    // MARK: - File cache (leases + trim)

    /// A lease keeps its file out of trim's reach while an artwork
    /// holds it; releasing the last lease makes the file evictable.
    private final class VideoLease: @unchecked Sendable {
        let url: URL
        init(url: URL) { self.url = url }
        deinit {
            let url = url
            Task { await cache.release(url) }
        }
    }

    /// Owns the cover cache directory: synthetic render flights
    /// (joined, never duplicated), leases for real exports and
    /// rendered loops alike, and LRU trim under a file-count and
    /// byte budget. Files held by a live lease or an in-flight
    /// render are never deleted.
    private actor CoverFileCache {
        private struct Flight {
            let id: UUID
            let task: Task<URL?, Never>
            var waiters: Set<UUID>
        }
        private var flights: [String: Flight] = [:]
        private var retained: [URL: Int] = [:]

        func syntheticVideo(source: RenderSource, size: CGSize, identifier: String,
                            lowResolution: Bool) async -> VideoLease? {
            guard !Task.isCancelled else { return nil }
            let waiter = UUID()
            let flight: Flight
            if var existing = flights[identifier] {
                if existing.task.isCancelled {
                    _ = await existing.task.value
                    if flights[identifier]?.id == existing.id { flights[identifier] = nil }
                    return await syntheticVideo(source: source, size: size, identifier: identifier, lowResolution: lowResolution)
                }
                existing.waiters.insert(waiter)
                flights[identifier] = existing
                flight = existing
                logger.info("Render joined id=\(identifier, privacy: .public)")
            } else {
                let task = Task.detached(priority: .utility) {
                    await renderSyntheticVideo(source: source, size: size, identifier: identifier,
                                               lowResolution: lowResolution)
                }
                flight = Flight(id: UUID(), task: task, waiters: [waiter])
                flights[identifier] = flight
            }
            let url = await withTaskCancellationHandler {
                await flight.task.value
            } onCancel: {
                Task { await self.cancel(identifier: identifier, flightID: flight.id, waiter: waiter) }
            }
            guard var current = flights[identifier], current.id == flight.id,
                  current.waiters.remove(waiter) != nil else { return nil }
            if current.waiters.isEmpty { flights[identifier] = nil }
            else { flights[identifier] = current }
            guard !Task.isCancelled, let url else { return nil }
            retained[url, default: 0] += 1
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
            trim(keeping: 16, maxBytes: maxCacheBytes)
            return VideoLease(url: url)
        }

        private func cancel(identifier: String, flightID: UUID, waiter: UUID) async {
            guard var flight = flights[identifier], flight.id == flightID,
                  flight.waiters.remove(waiter) != nil else { return }
            flights[identifier] = flight
            if flight.waiters.isEmpty {
                flight.task.cancel()
                logger.info("Obsolete render cancelled id=\(identifier, privacy: .public)")
                // Keep the slot protected until its writer has stopped before allowing a retry.
                _ = await flight.task.value
                if flights[identifier]?.id == flightID { flights[identifier] = nil }
            }
        }

        /// Leases a file that already exists in the cache directory
        /// (a real dynamic-cover export) so trim treats it exactly
        /// like a rendered loop: retained while an artwork holds it,
        /// LRU-bounded afterwards.
        func leaseExisting(url: URL) -> VideoLease? {
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            retained[url, default: 0] += 1
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
            trim(keeping: 16, maxBytes: maxCacheBytes)
            return VideoLease(url: url)
        }

        func release(_ url: URL) {
            if let count = retained[url], count > 1 { retained[url] = count - 1 }
            else { retained[url] = nil }
            trim(keeping: 16, maxBytes: maxCacheBytes)
        }

        func clear() { trim(keeping: 0, maxBytes: 0) }

        /// Keeps the newest `keep` unretained files within a total
        /// byte budget, evicting least-recently-used first. Files
        /// held by a live lease or an in-flight render are never
        /// deleted, but their bytes still count against the budget
        /// so the directory stays bounded.
        private func trim(keeping keep: Int, maxBytes: Int64) {
            let fm = FileManager.default
            guard let files = try? fm.contentsOfDirectory(at: cacheDirectory,
                                                          includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]) else { return }
            // Temporary files belong to their renderer and are removed by its defer.
            let finished = files.filter {
                $0.pathExtension == "mp4" && !$0.lastPathComponent.hasSuffix(".tmp.mp4")
            }
            func size(of url: URL) -> Int64 {
                Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            }
            var totalBytes: Int64 = 0
            var eligible: [URL] = []
            for file in finished {
                if retained[file] == nil && flights[file.deletingPathExtension().lastPathComponent] == nil {
                    eligible.append(file)
                } else {
                    totalBytes += size(of: file)
                }
            }
            eligible.sort {
                let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return a > b
            }
            var kept = 0
            for file in eligible {
                let fileSize = size(of: file)
                if kept < keep && totalBytes + fileSize <= maxBytes {
                    kept += 1
                    totalBytes += fileSize
                } else {
                    try? fm.removeItem(at: file)
                }
            }
        }
    }

    // MARK: - Helpers

    private struct PreviewBox: @unchecked Sendable {
        let image: UIImage
    }

    private final class ExportBox: @unchecked Sendable {
        let session: AVAssetExportSession
        init(session: AVAssetExportSession) { self.session = session }
    }

    /// Runs `operation` on a utility-priority detached task while still
    /// forwarding cancellation from the caller's task (a track change
    /// must abandon downloads and exports, not just stop waiting).
    private static func runAtUtilityPriority<T: Sendable>(
        _ operation: @escaping @Sendable () async -> T
    ) async -> T {
        let task = Task.detached(priority: .utility) { await operation() }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private static func logDiag(_ message: String, detail: String, warning: Bool = false) {
        Task { @MainActor in
            DiagnosticLogStore.shared.append(
                level: warning ? .warning : .info,
                category: "动态封面", message: message, detail: detail)
        }
    }
}
#endif

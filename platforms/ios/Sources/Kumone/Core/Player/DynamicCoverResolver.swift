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
        return specs.map { spec in
            VariantSource(
                spec: spec,
                cacheKey: "netease-dynamic-v1-\(songID)-\(pathHash)-\(spec.name)-\(lowResolution ? "lo" : "hi")",
                maxBytes: neteaseMaxBytes,
                remote: .url(url))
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
        // center-crops it to the other aspect.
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
        return specs.compactMap { spec in
            guard let vid = spec.name == "3x4" ? portraitVID : squareVID else { return nil }
            return VariantSource(
                spec: spec,
                cacheKey: "qq-dynamic-v2-\(owner)-\(sanitized(vid))-\(spec.name)-\(lowResolution ? "lo" : "hi")",
                maxBytes: qqMaxBytes,
                remote: .qqVID(vid))
        }
    }

    // MARK: - Variant preparation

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
            // A source that already downloaded fine but failed to
            // materialize sits out its cooldown: skip straight to
            // the synthetic fallback instead of re-running the
            // failing path on every launch and track change.
            if isFailureCooledDown(source.cacheKey) {
                logger.info("Real cover materialize failure cooled down, skipping id=\(source.cacheKey, privacy: .public)")
                logDiag("真动态封面处理冷却中", detail: "歌曲：\(trackName)（\(source.spec.name)）\n此前视频处理失败，1 小时内不重试，锁屏用合成动态封面", warning: true)
                continue
            }
            let fileURL = directory.appendingPathComponent("\(source.cacheKey).mp4")
            if await isValidRealVideo(at: fileURL, spec: source.spec) {
                try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: fileURL.path)
                logger.info("Real cover cache hit id=\(source.cacheKey, privacy: .public)")
            } else {
                try? fm.removeItem(at: fileURL)
                guard let remote = await remoteURL(for: source) else {
                    logDiag("真动态封面视频地址解析失败", detail: "歌曲：\(trackName)（\(source.spec.name)）\n平台未返回可用视频地址，锁屏用合成动态封面，下次播放重试", warning: true)
                    continue
                }
                let local: URL
                if let existing = downloads[remote] {
                    local = existing
                } else if let downloaded = await download(remote, maxBytes: source.maxBytes) {
                    downloads[remote] = downloaded
                    local = downloaded
                } else {
                    logDiag("真动态封面视频下载失败", detail: "歌曲：\(trackName)（\(source.spec.name)）\n下载未完成或超过大小上限，锁屏用合成动态封面，下次播放重试", warning: true)
                    continue
                }
                guard await materialize(localSource: local, to: fileURL, spec: source.spec,
                                        lowResolution: lowResolution) else {
                    // Downloaded but unusable (probe failed, both
                    // export paths failed, or the result did not
                    // validate): cool this source down so the
                    // failure is not retried on every play.
                    // Download/lookup failures above never reach
                    // here and keep retrying as before.
                    setFailureCooldown(source.cacheKey)
                    logger.info("Real cover materialize failed, cooling down id=\(source.cacheKey, privacy: .public)")
                    logDiag("真动态封面视频处理失败", detail: "歌曲：\(trackName)（\(source.spec.name)）\n视频已下载但校验/转码未通过，已冷却 1 小时，锁屏用合成动态封面", warning: true)
                    continue
                }
                clearFailureCooldown(source.cacheKey)
            }
            guard let preview = await previewImage(for: fileURL, spec: source.spec,
                                                   fallback: fallbackPreview) else { continue }
            results.append(PreparedVariant(
                infoKey: source.spec.infoKey, fileURL: fileURL,
                artworkID: source.cacheKey, preview: preview))
        }

        for local in downloads.values { try? fm.removeItem(at: local) }
        return results
    }

    /// The downloadable URL for a variant's source. QQ VIDs resolve to
    /// a URL only here, on a cache miss, so cache hits cost no extra
    /// request; the caller downloads each distinct URL once and shares
    /// it between variants.
    private static func remoteURL(for source: VariantSource) async -> URL? {
        switch source.remote {
        case .url(let url):
            return url
        case .qqVID(let vid):
            do {
                return try await LXCatalogService.qqDynamicCoverURL(vid: vid, maxBytes: source.maxBytes)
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

    /// Turns a downloaded source into the variant's cache file: direct
    /// reuse when the source already matches the variant aspect and
    /// constraints, otherwise a center-crop export. Either way the
    /// result is validated before it is published into the cache.
    private static func materialize(localSource: URL, to destination: URL,
                                    spec: VariantSpec,
                                    lowResolution: Bool) async -> Bool {
        guard let probe = await probe(localSource) else { return false }
        let targetAspect = spec.size.width / spec.size.height
        let sourceAspect = probe.displaySize.width / probe.displaySize.height
        // Direct reuse additionally requires a silent source: the
        // export paths drop audio, a copied file would keep it.
        let canReuse = abs(sourceAspect - targetAspect) < 0.001
            && probe.frameRate <= 60
            && probe.duration <= maxDurationSeconds
            && probe.isH264
            && !probe.hasAudio
        if canReuse {
            let fm = FileManager.default
            let temporary = temporaryURL(for: destination)
            do {
                try fm.copyItem(at: localSource, to: temporary)
                try publish(temporary: temporary, to: destination)
            } catch {
                try? fm.removeItem(at: temporary)
                return false
            }
        } else {
            guard await export(localSource: localSource, probe: probe,
                               to: destination, spec: spec,
                               lowResolution: lowResolution) else { return false }
        }
        return await isValidRealVideo(at: destination, spec: spec)
    }

    /// Center-crop export dispatcher. Upright sources (the normal case
    /// for provider covers) go through the reader/writer path, which
    /// decodes and encodes with VideoToolbox and keeps working while
    /// the app is backgrounded behind the lock screen — an
    /// `AVVideoComposition` export cannot use the GPU there and would
    /// fail on exactly the auto-next track changes this feature serves.
    /// Rotated sources (non-identity preferred transform) need the
    /// composition path to bake orientation in; it is also the second
    /// chance when the reader path rejects a source.
    private static func export(localSource: URL, probe: Probe, to destination: URL,
                               spec: VariantSpec,
                               lowResolution: Bool) async -> Bool {
        if probe.transform.isIdentity,
           await exportWithReaderWriter(localSource: localSource, probe: probe,
                                        to: destination, spec: spec,
                                        lowResolution: lowResolution) {
            return true
        }
        guard !Task.isCancelled else { return false }
        return await exportWithComposition(localSource: localSource, probe: probe,
                                           to: destination, spec: spec)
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
                                               lowResolution: Bool) async -> Bool {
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
        // Frames arrive already cropped/scaled to the variant size
        // (see scaledFrame), so the writer consumes pooled pixel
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
            // Decode output is at the source's natural size; crop
            // and scale it to the variant size on the CPU. A frame
            // that cannot be converted is skipped, exactly like a
            // frame whose timing copy failed before.
            guard let imageBuffer = CMSampleBufferGetImageBuffer(sample),
                  let pool = adaptor.pixelBufferPool,
                  let scaled = Self.scaledFrame(from: imageBuffer, targetWidth: width,
                                                targetHeight: height, pool: pool) else { continue }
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

    /// Aspect-fill center-crop + scale of one decoded frame into a
    /// pooled target-size buffer — the ResizeAspectFill semantics
    /// the reader cannot perform. Runs on the CPU via vImage, so
    /// it stays safe while the app is backgrounded behind the lock
    /// screen (no GPU context involved). This path only ever sees
    /// upright sources (the dispatcher sends rotated ones to the
    /// composition export), so the buffer's pixel size is the
    /// source's display size and the crop rectangle is computed
    /// straight from it. BGRA is scaled as four 8-bit channels;
    /// channel order does not affect per-channel resampling, and
    /// decoded video frames are opaque.
    private static func scaledFrame(from source: CVPixelBuffer, targetWidth: Int,
                                    targetHeight: Int, pool: CVPixelBufferPool) -> CVPixelBuffer? {
        let sourceWidth = CVPixelBufferGetWidth(source)
        let sourceHeight = CVPixelBufferGetHeight(source)
        guard sourceWidth > 0, sourceHeight > 0, targetWidth > 0, targetHeight > 0,
              !CVPixelBufferIsPlanar(source) else { return nil }

        // Center-crop rectangle with the target aspect, in source
        // pixels: keep the full extent on the axis that is
        // relatively shorter, trim the other symmetrically.
        let sourceAspect = Double(sourceWidth) / Double(sourceHeight)
        let targetAspect = Double(targetWidth) / Double(targetHeight)
        var cropWidth = sourceWidth
        var cropHeight = sourceHeight
        if sourceAspect > targetAspect {
            cropWidth = Int((Double(sourceHeight) * targetAspect).rounded())
        } else if sourceAspect < targetAspect {
            cropHeight = Int((Double(sourceWidth) / targetAspect).rounded())
        }
        cropWidth = max(1, min(sourceWidth, cropWidth))
        cropHeight = max(1, min(sourceHeight, cropHeight))
        let cropX = (sourceWidth - cropWidth) / 2
        let cropY = (sourceHeight - cropHeight) / 2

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
        // The crop is a view into the source: same row stride,
        // base advanced to the crop origin (4 bytes per BGRA pixel).
        var sourceView = vImage_Buffer(
            data: sourceBase.advanced(by: cropY * sourceRowBytes + cropX * 4),
            height: vImagePixelCount(cropHeight),
            width: vImagePixelCount(cropWidth),
            rowBytes: sourceRowBytes)
        var destinationView = vImage_Buffer(
            data: destinationBase,
            height: vImagePixelCount(targetHeight),
            width: vImagePixelCount(targetWidth),
            rowBytes: CVPixelBufferGetBytesPerRow(destination))
        // Lanczos resampling to match the quality of the
        // VideoToolbox scaling this replaces.
        let error = vImageScale_ARGB8888(&sourceView, &destinationView, nil,
                                         vImage_Flags(kvImageHighQualityResampling))
        return error == kvImageNoError ? destination : nil
    }

    /// Composition export for rotated sources: scale-to-fill into the
    /// variant size with orientation baked in, frame rate capped
    /// (sources above 60 fps come down to 30), duration truncated to
    /// 30 s, audio dropped (a cover loop needs none).
    private static func exportWithComposition(localSource: URL, probe: Probe, to destination: URL,
                                              spec: VariantSpec) async -> Bool {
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
        layer.setTransform(fillTransform(probe: probe, targetSize: spec.size), at: .zero)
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
    /// origin, scale by the fill factor, then center.
    private static func fillTransform(probe: Probe, targetSize: CGSize) -> CGAffineTransform {
        let oriented = CGRect(origin: .zero, size: probe.naturalSize).applying(probe.transform)
        let displayWidth = abs(oriented.width)
        let displayHeight = abs(oriented.height)
        let scale = max(targetSize.width / displayWidth, targetSize.height / displayHeight)
        let tx = (targetSize.width - displayWidth * scale) / 2
        let ty = (targetSize.height - displayHeight * scale) / 2
        return probe.transform
            .concatenating(CGAffineTransform(translationX: -oriented.origin.x, y: -oriented.origin.y))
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

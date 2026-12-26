#if os(iOS)
import Accelerate
import AVFoundation
import CryptoKit
import MediaPlayer
import OSLog
import UIKit

/// The lock screen's dynamic cover, end to end: a track's real
/// (provider-published) dynamic cover when one exists — QQ
/// Music's official iOS lock-screen dynamic cover for every
/// platform (2026-12-18 ruling; stage 4 removed the NetEase
/// real-cover leg with the built-in NetEase supply) — and a
/// synthetic loop rendered from the static cover when it does
/// not. Lock screen only — in-app artwork never reads this.
///
/// Real-cover flow per track: QQ identity resolution (own QQ
/// track, aggregate alternate, or a strict cross-platform text
/// match against the QQ catalogue) → QQ VID lookup →
/// per-variant cache check → download → probe →
/// reuse-or-export to the variant size → first-frame preview →
/// lease and publish. Definitive "no cover" answers are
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
    /// Cooldown after a downloaded cover fails materialize
    /// validation deterministically (wrong aspect or overlong for
    /// this source+spec): the same bad source is not retried on
    /// every launch/track change for this long, so a failure can
    /// never turn into a retry loop. Transient materialize failures
    /// (probe, export, copy) cool down only briefly
    /// (`materializeTransientTTL`), a cancelled attempt never cools
    /// down at all — being skipped mid-export by a track change is
    /// not a source defect — and transport failures never set
    /// either. Independent of the 7-day "no cover" negative cache.
    private static let materializeFailTTL: TimeInterval = 60 * 60
    /// Short materialize cooldown. Sized against the same-play
    /// recovery chain (F3 retry at 5 s, bounded upgrade attempts
    /// at ~25/95/245 s): the old 10-minute value outlived every
    /// retry, so one transient export failure parked the track
    /// on the fallback cover for the whole play (2026-12-18
    /// 《天外来物》 QQ-priority miss). 60 s still prevents a
    /// burst of duplicate exports inside one resolve.
    private static let materializeTransientTTL: TimeInterval = 60
    /// Daily budget for inconclusive QQ lookups (fix203):
    /// catalogue search failure, candidates all missing
    /// songmid, or a VID lookup that could not check both
    /// levels. The old 15 s cooldown expired before every
    /// F1 retry round (25/70/150 s) and before the next
    /// play, so one track whose QQ leg stayed inconclusive
    /// re-ran the whole lookup on every play all day
    /// (2026-12-21 power audit: cover wall-clock 21.5 % of
    /// background playback). Three attempts per recording
    /// per local day keep same-play recovery (first resolve
    /// plus two F1 rounds) while later plays skip the QQ
    /// leg until tomorrow. Definitive verdicts keep their
    /// own 24 h / 7 d negatives and never consume budget.
    private static let qqInconclusiveDailyLimit = 3
    /// Daily budget for inconclusive NetEase lookups
    /// (fix223 B7): same shape and limit as the QQ
    /// budget. The NetEase leg previously recorded
    /// nothing on a transport failure ("retry next
    /// play"), so a persistently failing dynamic-
    /// cover endpoint re-ran one query per play per
    /// F1 round all day. Definitive "no cover"
    /// answers keep the 7-day negative and never
    /// consume budget.
    private static let neteaseInconclusiveDailyLimit = 3
    /// Download-failure cooldown (fix223 B8): a
    /// real-cover download that fails on every
    /// candidate (transport failure or non-2xx
    /// rejection) parks that remote for ten
    /// minutes instead of re-downloading on every
    /// F1 round (25/70/150 s) and every replay.
    /// Keyed by remote identity, checked before
    /// the download phase; a cached valid file
    /// still wins over the cooldown (phase 1 runs
    /// first and never reaches the download).
    private static let downloadFailureCooldownTTL: TimeInterval = 10 * 60
    /// How long a resolved real-cover source descriptor (QQ
    /// VIDs, NetEase path hash) is trusted for the
    /// zero-network cache fast path. Matches the
    /// negative-cache horizon: providers rarely reissue a
    /// song's cover inside a week, and a stale descriptor
    /// only costs one re-resolve when its files are gone.
    private static let sourceCacheTTL: TimeInterval = 7 * 24 * 60 * 60
    private static let neteaseMaxBytes: Int64 = 50 * 1024 * 1024
    private static let qqMaxBytes: Int64 = 20 * 1024 * 1024
    /// On-disk budgets for cover videos. Real provider covers and
    /// synthetic loops get separate file-count quotas so a run of
    /// synthetic renders can never evict real covers (which cost a
    /// network round trip to rebuild), under one shared byte cap.
    private static let maxRealCacheFiles = 80
    private static let maxSyntheticCacheFiles = 60
    private static let maxCacheBytes: Int64 = 256 * 1024 * 1024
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
    /// same trim instead of orphaning on disk. Resolved once: the
    /// computed form ran a FileManager lookup on every access,
    /// including synchronous main-actor entry points.
    private static let cacheDirectory: URL = FileManager.default
        .urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("LockScreenArtwork", isDirectory: true)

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
        let specName: String
        let fileURL: URL
        let artworkID: String
        let preview: UIImage
        /// Platform the variant's real cover came from ("tx"
        /// QQ — the only real-cover supply since stage 4), so
        /// the background upgrade can tell a QQ shape from a
        /// synthetic one.
        let sourceKey: String
    }

    /// The outcome of one track's dynamic-cover resolution: the
    /// artworks to publish, which variants came from the provider's
    /// real cover (the rest are synthetic), and a per-stage timing
    /// summary for the diagnostic log.
    struct Resolution: @unchecked Sendable {
        let artworks: [String: MPMediaItemAnimatedArtwork]
        let realVariantNames: Set<String>
        /// Subset of `realVariantNames` supplied by QQ's real
        /// cover (every real shape since stage 4; kept distinct
        /// so a delivery still owing a QQ upgrade attempt is
        /// recognizable).
        let qqRealVariantNames: Set<String>
        let timingText: String

        var usedRealCover: Bool { !realVariantNames.isEmpty }
    }

    /// Eviction never removes files retained by a live artwork or an
    /// in-flight render; full clear still respects live leases.
    static func clearCache() {
        Task { await cache.clear() }
    }

    /// Awaitable variant for the storage page, which must
    /// re-measure only after the files are actually gone.
    static func clearCacheAndWait() async {
        await cache.clear()
    }

    private static let downloadSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 60
        return URLSession(configuration: configuration)
    }()

    /// Dynamic-cover artworks keyed by the official Now Playing
    /// constants. Real provider variants win per variant; any
    /// variant the real cover could not produce (no provider cover,
    /// one shape missing, a transient failure) is filled with a
    /// synthetic loop rendered from `fallbackImage`, so the lock
    /// screen always receives both shapes — a missing 3x4 would
    /// keep it out of the immersive presentation entirely. Empty
    /// only when both paths fail or the work is cancelled.
    /// - Parameter cacheOnly: background mode: provider queries,
    ///   downloads and video exports are deferred to the
    ///   foreground, real variants are delivered from cache files
    ///   alone, and the synthetic fallback leases cached loops
    ///   only — a background delivery never starts a render.
    ///   fix193: the 178 device log showed background synthetic
    ///   renders running 406–1001s until the system killed the
    ///   process for CPU overuse; a cache miss now falls to the
    ///   static cover and the foreground return re-delivers
    ///   through the existing upgrade path.
    /// - Parameter deliveredCoveredNames: shapes the lock
    ///   screen already shows (real or synthetic) from an
    ///   earlier delivery of this play. The F1 upgrade chain
    ///   passes them so a re-export round renders synthetic
    ///   loops only for shapes still uncovered — re-rendering
    ///   a delivered synthetic (or one a delivered real shape
    ///   makes unnecessary) every 25/70/150 s round was pure
    ///   background CPU (fix202: 《修炼爱情》 two rounds
    ///   burned 25 s + 16 s of synthesis for a cover that
    ///   never changed).
    static func artworks(for track: Track, fallbackImage: UIImage,
                         lowResolution: Bool, cacheOnly: Bool = false,
                         deferSynthetic: Bool = false,
                         deliveredCoveredNames: Set<String> = []) async -> Resolution {
        ensureStoresLoaded()
        EnergyDiagnostics.shared.noteDynamicCoverResolution()
        let started = Date()
        // fix193: one wall-clock budget per track covering both
        // legs (real resolve/export and synthetic render). Past
        // it, whatever floor/cached variants exist are delivered
        // and the rest falls to the static cover — cover work
        // must never again burn background CPU unbounded.
        let coverDeadline = started.addingTimeInterval(cacheOnly ? 12 : 30)
        let box = PreviewBox(image: fallbackImage)
        let specs = variantSpecs(lowResolution: lowResolution)
        // fix170: the synthetic fill starts alongside the
        // real resolution instead of after it. The fill used
        // to queue behind the full provider chain (match
        // search → VID query → download → export), so a
        // real-cover miss paid both latencies in series
        // before the lock screen moved. Both legs run at
        // utility priority; real variants still win every
        // shape they produce, and a synthetic render the
        // real cover displaces stays in the content-keyed
        // cache for the next play of the same artwork.
        //
        // fix173 能耗：预取（deferSynthetic）在当前曲
        // 播放期运行，并行合成会渲染两条 6 秒循环再被
        // 真封面顶替——纯 CPU/发热。预取改为真动态腿
        // 先行、只对缺失变体串行合成；交付路径保持
        // fix170 并行（首屏时延优先）。
        // fix202: shapes already covered on the lock screen
        // (delivered real or synthetic) need no synthetic
        // render this round; only uncovered shapes render.
        let syntheticSpecs = specs.filter { !deliveredCoveredNames.contains($0.name) }
        let syntheticTask: Task<(artworks: [String: MPMediaItemAnimatedArtwork], ms: Int), Never>? =
            (deferSynthetic || syntheticSpecs.isEmpty) ? nil : Task {
                await runAtUtilityPriority {
                    let fillStart = Date()
                    let filled = await syntheticArtworks(
                        for: box.image, key: track.playbackKey,
                        specs: syntheticSpecs, lowResolution: lowResolution,
                        serializeVariants: cacheOnly,
                        background: cacheOnly, highPriority: true,
                        deadline: min(coverDeadline, fillStart.addingTimeInterval(cacheOnly ? 10 : 25)))
                    return (artworks: filled, ms: Int(Date().timeIntervalSince(fillStart) * 1000))
                }
            }
        let prepared = await runAtUtilityPriority {
            await prepare(for: track, fallbackPreview: box.image,
                          lowResolution: lowResolution, cacheOnly: cacheOnly,
                          deadline: coverDeadline, highPriority: !deferSynthetic)
        }
        var merged: [String: MPMediaItemAnimatedArtwork] = [:]
        var realNames: Set<String> = []
        var qqRealNames: Set<String> = []
        var publishMs = 0
        if !prepared.variants.isEmpty, !Task.isCancelled {
            let publishStart = Date()
            let published = await publishArtworks(from: prepared.variants)
            publishMs = Int(Date().timeIntervalSince(publishStart) * 1000)
            merged = published.artworks
            realNames = published.specNames
            qqRealNames = published.qqSpecNames
        }
        guard !Task.isCancelled else {
            // 非结构化合成任务随父任务取消（fix173）：
            // async let 改 Task 后取消不再自动传播，
            // 显式取消避免切歌后继续渲染。
            syntheticTask?.cancel()
            return Resolution(artworks: [:], realVariantNames: [],
                              qqRealVariantNames: [],
                              timingText: prepared.timingText)
        }
        // Synthetic fill in the background leases cached loops
        // only (see the cacheOnly note above, fix193): a miss
        // falls to the static cover instead of rendering.
        let synthetic: (artworks: [String: MPMediaItemAnimatedArtwork], ms: Int)
        if syntheticSpecs.isEmpty {
            // Every shape is already covered on the lock
            // screen: this round only re-exports real
            // variants (fix202 F1 dedup).
            synthetic = (artworks: [:], ms: 0)
        } else if let syntheticTask {
            synthetic = await withTaskCancellationHandler {
                await syntheticTask.value
            } onCancel: {
                syntheticTask.cancel()
            }
        } else {
            let missingSpecs = syntheticSpecs.filter { merged[$0.infoKey] == nil }
            synthetic = await runAtUtilityPriority {
                let fillStart = Date()
                let filled = await syntheticArtworks(
                    for: box.image, key: track.playbackKey,
                    specs: missingSpecs, lowResolution: lowResolution,
                    serializeVariants: true,
                    background: cacheOnly, highPriority: false,
                    deadline: min(coverDeadline, fillStart.addingTimeInterval(cacheOnly ? 10 : 25)))
                return (artworks: filled, ms: Int(Date().timeIntervalSince(fillStart) * 1000))
            }
        }
        for spec in specs where merged[spec.infoKey] == nil {
            if let artwork = synthetic.artworks[spec.infoKey] {
                merged[spec.infoKey] = artwork
            }
        }
        let totalMs = Int(Date().timeIntervalSince(started) * 1000)
        // 分段耗时（fix173）：真动态解析/下载/导出在
        // prepared.timingText 内，合成腿与发布段单独
        // 计时，预取总耗时可归因到具体腿。
        let retainedNames = deliveredCoveredNames.subtracting(realNames).sorted()
        let retainedNote = retainedNames.isEmpty ? "" : "（已交付封面保留：\(retainedNames.joined(separator: "、"))，补跑跳过重渲染）"
        let timingText = "\(prepared.timingText)，合成 \(synthetic.ms)ms\(retainedNote)，发布 \(publishMs)ms，总耗时 \(totalMs)ms"
        let syntheticNames = specs.filter {
            !realNames.contains($0.name)
                && (merged[$0.infoKey] != nil || deliveredCoveredNames.contains($0.name))
        }.map(\.name)
        BatteryUsageStore.shared.noteCoverDelivery(
            realHit: !realNames.isEmpty,
            syntheticHit: !syntheticNames.isEmpty,
            wallMs: totalMs,
            background: cacheOnly)
        logDiag("动态封面裁决", detail: "歌曲：\(track.name)\n真动态封面变体：\(realNames.isEmpty ? "无" : realNames.sorted().joined(separator: "、"))\n其中 QQ 真动态封面变体：\(qqRealNames.isEmpty ? "无" : qqRealNames.sorted().joined(separator: "、"))\n合成动态封面变体：\(syntheticNames.isEmpty ? "无" : syntheticNames.joined(separator: "、"))\n\(timingText)")
        // 分阶段内存采样（fix170）：与切歌采样对照，
        // 归因封面解析/导出对切歌峰值的贡献。
        DiagnosticLogStore.shared.recordMemorySample(scene: "动态封面交付")
        return Resolution(artworks: merged, realVariantNames: realNames,
                          qqRealVariantNames: qqRealNames, timingText: timingText)
    }

    /// Warms the cover cache for an upcoming track: resolves and
    /// exports its real cover (or renders its synthetic loops) at
    /// utility priority so switching to it delivers instantly. Only
    /// the newest prefetch runs — starting one cancels the previous
    /// — and a prefetch never publishes anything by itself.
    static func prefetch(for track: Track, fallbackImage: UIImage, lowResolution: Bool,
                         cacheOnly: Bool = false, allowSynthetic: Bool = false) {
        ensureStoresLoaded()
        let key = "\(track.playbackKey)|\(lowResolution)|\(allowSynthetic)"
        let box = PreviewBox(image: fallbackImage)
        Task {
            await prefetchCoordinator.start(key: key) {
                let started = Date()
                // Prefetches start as soon as the next track
                // is known (fix170: no artificial delay; the
                // resolve runs at utility priority so it
                // does not stack a full cover generation on
                // the track-change burst, F1). When the app
                // is in the foreground and not in Low Power
                // Mode, allowSynthetic lets the prefetch
                // pre-render the synthetic loop too so a
                // subsequent background switch hits cache.
                let resolution = await artworks(for: track, fallbackImage: box.image,
                                   lowResolution: lowResolution,
                                   cacheOnly: cacheOnly,
                                   deferSynthetic: !allowSynthetic)
                if !Task.isCancelled {
                    let ms = Int(Date().timeIntervalSince(started) * 1000)
                    logDiag("动态封面预取完成", detail: "歌曲：\(track.name)，耗时 \(ms)ms（\(resolution.timingText)），切换时直接交付缓存")
                }
            }
        }
    }

    /// Cancels the in-flight next-track prefetch, if any.
    /// The AutoMix order pick calls this through
    /// NowPlayingManager when it replaces the next track:
    /// cover work for a track that will not play next is
    /// pure waste (fix202: a 26 s synthetic prefetch for
    /// 《Fool For You》 finished 1.3 s before a reorder
    /// replaced it).
    static func cancelPrefetch() {
        Task { await prefetchCoordinator.cancelCurrent() }
    }

    private actor PrefetchCoordinator {
        private var current: (key: String, task: Task<Void, Never>)?

        func start(key: String, work: @escaping @Sendable () async -> Void) {
            if current?.key == key { return }
            current?.task.cancel()
            current = (key, Task { await work() })
        }

        func cancelCurrent() {
            current?.task.cancel()
            current = nil
        }
    }

    private static let prefetchCoordinator = PrefetchCoordinator()

    /// Leases finished real-cover files and wraps them as system
    /// artworks under their official keys. The lease is retained by
    /// both handler closures, so cache trim can never delete a cover
    /// the system is currently showing.
    private static func publishArtworks(from variants: [PreparedVariant]) async -> (artworks: [String: MPMediaItemAnimatedArtwork], specNames: Set<String>, qqSpecNames: Set<String>) {
        var result: [String: MPMediaItemAnimatedArtwork] = [:]
        var specNames: Set<String> = []
        var qqSpecNames: Set<String> = []
        for variant in variants {
            guard !Task.isCancelled else { break }
            guard let lease = await cache.leaseExisting(url: variant.fileURL) else {
                // A prepared file that cannot be leased must not
                // vanish silently: the variant falls back to a
                // synthetic loop, and the log says why.
                logDiag("真动态封面变体发布失败", detail: "变体 \(variant.specName) 文件租约失败，该变体改用合成动态封面", warning: true)
                continue
            }
            specNames.insert(variant.specName)
            if variant.sourceKey == "tx" { qqSpecNames.insert(variant.specName) }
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
        return (result, specNames, qqSpecNames)
    }

    // MARK: - Platform resolution

    private struct VariantSource: Sendable {
        enum Remote: Sendable {
            /// NetEase signed URL plus its song id, so an
            /// expired signature (HTTP 403 on download) can
            /// be re-resolved once instead of failing the
            /// variant.
            case netease(songID: Int, url: URL)
            case qqVID(String)
        }
        let spec: VariantSpec
        let cacheKey: String
        let maxBytes: Int64
        let remote: Remote
        /// Human-readable origin for diagnostics ("QQ 竖版VID", …).
        let sourceLabel: String
        /// Whether framing may fall back to blurred-extension fill
        /// when aspect-fill would crop away too much of the
        /// subject. QQ sources allow it (their portrait video is
        /// commonly a square cover padded with baked bars, so the
        /// real content is square and a 3:4 crop would cut the
        /// subject's sides).
        let extensionFillAllowed: Bool
        /// Second-chance QQ VID for this variant (the other shape)
        /// with its own cache key, tried when the primary VID
        /// cannot be resolved, downloaded or materialized, so one
        /// bad VID never leaves the lock screen without its 3:4
        /// variant.
        let fallbackVID: String?
        let fallbackCacheKey: String?
        let fallbackLabel: String?
    }

    /// One platform identity a real cover can be resolved under.
    /// Fallback chain (2026-12-20 ruling): QQ official real
    /// dynamic cover first, then the NetEase official real
    /// dynamic cover (restored as a cover-only host
    /// capability, same isolation as the QQ endpoints),
    /// then the synthetic loop. Identities: the track's own
    /// QQ identity, the aggregate QQ alternate
    /// (`aggregate.txMid`), a persisted cross-platform text
    /// match against the QQ catalogue, the track's own
    /// NetEase identity, and the aggregate NetEase alternate
    /// (`aggregate.wyId`). Per-shape merging honours this
    /// order (QQ shapes are never displaced by NetEase).
    private struct CoverIdentity {
        let sourceKey: String
        let wySongID: Int?
        let txSongMid: String?
        let txAlbumMid: String?
        /// The QQ numeric song id belonging to `txSongMid`,
        /// when known. Only the track's own QQ identity and a
        /// text match carry one; aggregate alternates pass
        /// nil so the F4 reverse lookup never runs on a
        /// foreign platform's id (P1-1).
        let txSongID: Int?
        let isAlternate: Bool
        /// True when this QQ identity came from the strict
        /// cross-platform text match rather than catalogue IDs.
        let isTextMatched: Bool
        /// Match basis recorded at match time (diagnostics).
        let matchNote: String?

        /// Lower wins per shape: QQ before NetEase.
        var priority: Int { sourceKey == "tx" ? 0 : 1 }
    }

    private static func coverIdentities(for track: Track) -> [CoverIdentity] {
        // Mirror Track.playbackKey's source resolution: a missing source
        // marker means the native NetEase catalogue.
        let sourceKey = track.source?.lowercased()
            ?? track.sourceMetadata["source"]?.lowercased() ?? "wy"
        var txIdentities: [CoverIdentity] = []
        var wyIdentities: [CoverIdentity] = []
        switch sourceKey {
        case "wy":
            let songID = Int(track.sourceMetadata["songmid"] ?? "") ?? track.id
            if songID > 0 {
                wyIdentities.append(CoverIdentity(sourceKey: "wy", wySongID: songID,
                                                  txSongMid: nil, txAlbumMid: nil,
                                                  txSongID: nil,
                                                  isAlternate: false,
                                                  isTextMatched: false, matchNote: nil))
            }
        case "tx":
            let songMid = track.sourceMetadata["songmid"]?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !songMid.isEmpty {
                let albumMid = track.sourceMetadata["albumMid"]?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                txIdentities.append(CoverIdentity(sourceKey: "tx", wySongID: nil,
                                                  txSongMid: songMid,
                                                  txAlbumMid: (albumMid?.isEmpty == false) ? albumMid : nil,
                                                  txSongID: track.id,
                                                  isAlternate: false,
                                                  isTextMatched: false, matchNote: nil))
            }
        default:
            break
        }
        // Aggregate alternates outrank text matching: they are
        // catalogue-verified same-recording IDs from the merge.
        if let txMid = track.sourceMetadata["aggregate.txMid"]?
            .trimmingCharacters(in: .whitespacesAndNewlines), !txMid.isEmpty,
           !txIdentities.contains(where: { $0.txSongMid == txMid }) {
            let albumMid = track.sourceMetadata["aggregate.txAlbumMid"]?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            txIdentities.append(CoverIdentity(sourceKey: "tx", wySongID: nil,
                                              txSongMid: txMid,
                                              txAlbumMid: (albumMid?.isEmpty == false) ? albumMid : nil,
                                              txSongID: nil,
                                              isAlternate: true,
                                              isTextMatched: false, matchNote: nil))
        }
        if txIdentities.isEmpty, let match = cachedQQTextMatch(for: track) {
            txIdentities.append(CoverIdentity(sourceKey: "tx", wySongID: nil,
                                              txSongMid: match.songMid,
                                              txAlbumMid: match.albumMid,
                                              txSongID: match.songID,
                                              isAlternate: true,
                                              isTextMatched: true,
                                              matchNote: match.basis))
        }
        if let wyID = Int(track.sourceMetadata["aggregate.wyId"] ?? ""), wyID > 0,
           !wyIdentities.contains(where: { $0.wySongID == wyID }) {
            wyIdentities.append(CoverIdentity(sourceKey: "wy", wySongID: wyID,
                                              txSongMid: nil, txAlbumMid: nil,
                                              txSongID: nil,
                                              isAlternate: true,
                                              isTextMatched: false, matchNote: nil))
        }
        return txIdentities + wyIdentities
    }

    /// Whether any real-cover identity exists for this track
    /// (own platform, aggregate alternate, persisted QQ text
    /// match) or one could still be found by text matching —
    /// a Kugou/Kuwo/local track with a title and an artist is
    /// matchable against the QQ catalogue, so retries and the
    /// background upgrade must not skip it.
    static func hasRealCoverIdentity(for track: Track) -> Bool {
        !coverIdentities(for: track).isEmpty || qqTextMatchPossible(for: track)
    }

    /// Whether a QQ real cover could still be produced for
    /// this track: a QQ identity exists, or a text match has
    /// not been ruled out yet.
    static func qqRealCoverPossible(for track: Track) -> Bool {
        if coverIdentities(for: track).contains(where: { $0.sourceKey == "tx" }) {
            return true
        }
        return qqTextMatchPossible(for: track) && !qqMatchNegativeCached(for: track)
    }

    /// Whether the QQ side is settled with no real cover:
    /// every QQ identity is negative-cache confirmed, or the
    /// text match was attempted and found nothing (24-hour
    /// negative cache), or the track cannot be text-matched
    /// at all (no usable title/artist).
    static func qqRealCoverConfirmedAbsent(for track: Track) -> Bool {
        let txIdentities = coverIdentities(for: track).filter { $0.sourceKey == "tx" }
        if !txIdentities.isEmpty {
            return txIdentities.allSatisfy { identity in
                guard let songMid = identity.txSongMid else { return false }
                return isNegativeCached("dynamicCover.negative.qq.song.v3.\(songMid)")
                    || isTimestampCached(qqSlotMissKey(songMid), ttl: qqSlotMissTTL)
            }
        }
        if qqMatchNegativeCached(for: track) { return true }
        return !qqTextMatchPossible(for: track)
    }

    /// Whether every identity is negative-cache confirmed to
    /// have no real cover, so background/foreground retries can
    /// skip work that cannot succeed (F6 visibility). The QQ
    /// side must be settled too: a NetEase-confirmed absence
    /// does not settle a track whose QQ text match has not
    /// been attempted yet.
    static func realCoverConfirmedAbsent(for track: Track) -> Bool {
        guard hasRealCoverIdentity(for: track) else { return false }
        guard qqRealCoverConfirmedAbsent(for: track) else { return false }
        return coverIdentities(for: track)
            .filter { $0.sourceKey == "wy" }
            .allSatisfy { identity in
                guard let songID = identity.wySongID else { return false }
                return isNegativeCached("dynamicCover.negative.netease.v2.\(songID)")
            }
    }

    private static func qqSlotMissKey(_ songMid: String) -> String {
        "dynamicCover.negative.qq.songSlot.v1.\(songMid)"
    }

    private static func qqAlbumSlotMissKey(_ albumMid: String) -> String {
        "dynamicCover.negative.qq.albumSlot.v1.\(albumMid)"
    }

    /// QQ "vs non-empty but cover slots 25/10 empty" verdicts
    /// expire in a day instead of a week: QQ may publish the
    /// cover at another index later, and a 7-day verdict hid
    /// it for a week (F6).
    private static let qqSlotMissTTL: TimeInterval = 24 * 60 * 60

    // MARK: - QQ cross-platform text match

    /// A QQ catalogue entry matched to a non-QQ track by song
    /// information alone. Only ever produced under the strict
    /// rules in `evaluateQQCandidate` — title core, primary
    /// artist, version class and one corroboration (album or
    /// duration ±2 s) must all line up, so a wrong recording's
    /// cover is never attached (宁缺毋滥).
    private struct QQTextMatch {
        let songMid: String
        let albumMid: String?
        /// The matched QQ candidate's numeric song id, so the
        /// F4 reverse lookup runs on the QQ id that belongs
        /// to this songmid — never on the source track's
        /// foreign-platform id (P1-1).
        let songID: Int?
        let basis: String
    }

    /// "No confident QQ match" verdicts expire in 24 hours:
    /// the QQ catalogue gains recordings and covers over time,
    /// and a week-long verdict would hide a match that
    /// appeared the next day.
    private static let qqMatchNegativeTTL: TimeInterval = 24 * 60 * 60

    /// Cache identity of one track's match attempt: normalized
    /// title core + version class + artist set + duration, so
    /// the same recording re-listed under another platform ID
    /// reuses the verdict while a different version (Live vs
    /// studio) never shares one.
    private static func qqMatchCacheKey(for track: Track) -> String {
        let artists = artistKeySet(for: track).sorted().joined(separator: ",")
        let tags = versionTags(in: track.name).sorted().joined(separator: "+")
        let seed = "\(coreTitleKey(track.name))|\(tags)|\(artists)|\(albumCoreKey(track.album.name))|\(track.durationMS / 1000)"
        return sha256Hex(Data(seed.utf8))
    }

    private static func qqMatchDescriptorKey(for track: Track) -> String {
        "dynamicCover.qqmatch.v1.\(qqMatchCacheKey(for: track))"
    }

    private static func qqMatchNegativeKey(for track: Track) -> String {
        "dynamicCover.qqmatch.negative.v1.\(qqMatchCacheKey(for: track))"
    }

    private static func cachedQQTextMatch(for track: Track) -> QQTextMatch? {
        guard let descriptor = sourceDescriptor(qqMatchDescriptorKey(for: track)),
              let songMid = descriptor["songMid"] as? String, !songMid.isEmpty else {
            return nil
        }
        let albumMid = descriptor["albumMid"] as? String
        let songID = descriptor["songID"] as? Int
        return QQTextMatch(songMid: songMid,
                           albumMid: (albumMid?.isEmpty == false) ? albumMid : nil,
                           songID: (songID ?? 0) > 0 ? songID : nil,
                           basis: descriptor["basis"] as? String ?? "缓存匹配")
    }

    private static func qqMatchNegativeCached(for track: Track) -> Bool {
        isTimestampCached(qqMatchNegativeKey(for: track), ttl: qqMatchNegativeTTL)
    }

    /// One inconclusive QQ attempt is one ordinal timestamp
    /// entry under today's recording key
    /// (`qqInconclusiveDailyLimit` entries at most), stored
    /// in the bounded timestamp store so the count survives
    /// relaunches and resets with the local calendar day.
    /// The recording key is `qqMatchCacheKey`, shared by the
    /// catalogue-match leg and the VID leg: one budget per
    /// recording, whichever entrance spends it. Ordinal
    /// entries keep the store's value a real timestamp, so
    /// the 7-day prune and the 500-entry cap treat them
    /// like every other entry; yesterday's entries simply
    /// stop matching today's key.
    private static func qqInconclusiveDayKey(for track: Track) -> String {
        let parts = Calendar.current.dateComponents([.year, .month, .day], from: Date())
        let month = parts.month ?? 0
        let dayOfMonth = parts.day ?? 0
        let day = "\(parts.year ?? 0)-\(month < 10 ? "0" : "")\(month)-\(dayOfMonth < 10 ? "0" : "")\(dayOfMonth)"
        return "dynamicCover.inconclusive.day.v1.\(day).\(qqMatchCacheKey(for: track))"
    }

    /// Inconclusive QQ attempts already spent on this
    /// recording today (0...`qqInconclusiveDailyLimit`).
    private static func qqInconclusiveAttemptsToday(for track: Track) -> Int {
        let base = qqInconclusiveDayKey(for: track)
        var count = 0
        for ordinal in 1...qqInconclusiveDailyLimit
        where timestampValue("\(base).\(ordinal)") != nil {
            count += 1
        }
        return count
    }

    /// Records one inconclusive QQ attempt and returns
    /// today's count after recording. The read-modify-write
    /// runs under `storeLock` so parallel legs cannot
    /// overspend the budget; a query already in flight when
    /// the last slot is taken still completes and its
    /// result is used once.
    @discardableResult
    private static func recordQQInconclusiveAttempt(for track: Track) -> Int {
        ensureStoresLoaded()
        let base = qqInconclusiveDayKey(for: track)
        storeLock.lock()
        var count = 0
        var firstFree: Int?
        var recordedAttempt = false
        for ordinal in 1...qqInconclusiveDailyLimit {
            if timestampMemory["\(base).\(ordinal)"] != nil {
                count += 1
            } else if firstFree == nil {
                firstFree = ordinal
            }
        }
        if let slot = firstFree {
            let key = "\(base).\(slot)"
            timestampMemory[key] = Date().timeIntervalSince1970
            timestampTombstones.remove(key)
            pruneTimestampStore(&timestampMemory)
            legacyKeysToDelete.insert(key)
            schedulePersistLocked()
            count += 1
            recordedAttempt = true
        }
        storeLock.unlock()
        if recordedAttempt {
            BatteryUsageStore.shared.noteCoverInconclusiveAttempt(
                used: count, limit: qqInconclusiveDailyLimit)
        }
        return count
    }

    /// NetEase inconclusive budget (fix223 B7):
    /// ordinal timestamp entries under today's
    /// per-song key, the same bounded-store shape
    /// as the QQ budget — survives relaunches,
    /// resets with the local calendar day, and
    /// the read-modify-write runs under
    /// `storeLock` so parallel legs cannot
    /// overspend it.
    private static func neteaseInconclusiveDayKey(songID: Int) -> String {
        let parts = Calendar.current.dateComponents([.year, .month, .day], from: Date())
        let month = parts.month ?? 0
        let dayOfMonth = parts.day ?? 0
        let day = "\(parts.year ?? 0)-\(month < 10 ? "0" : "")\(month)-\(dayOfMonth < 10 ? "0" : "")\(dayOfMonth)"
        return "dynamicCover.inconclusive.netease.day.v1.\(day).\(songID)"
    }

    private static func neteaseInconclusiveAttemptsToday(songID: Int) -> Int {
        let base = neteaseInconclusiveDayKey(songID: songID)
        var count = 0
        for ordinal in 1...neteaseInconclusiveDailyLimit
        where timestampValue("\(base).\(ordinal)") != nil {
            count += 1
        }
        return count
    }

    @discardableResult
    private static func recordNeteaseInconclusiveAttempt(songID: Int) -> Int {
        ensureStoresLoaded()
        let base = neteaseInconclusiveDayKey(songID: songID)
        storeLock.lock()
        var count = 0
        var firstFree: Int?
        for ordinal in 1...neteaseInconclusiveDailyLimit {
            if timestampMemory["\(base).\(ordinal)"] != nil {
                count += 1
            } else if firstFree == nil {
                firstFree = ordinal
            }
        }
        if let slot = firstFree {
            let key = "\(base).\(slot)"
            timestampMemory[key] = Date().timeIntervalSince1970
            timestampTombstones.remove(key)
            pruneTimestampStore(&timestampMemory)
            legacyKeysToDelete.insert(key)
            schedulePersistLocked()
            count += 1
        }
        storeLock.unlock()
        return count
    }

    /// Shared budget-exhausted journal line for both QQ
    /// entrances, so the daily negative-cache hits are
    /// countable in one template.
    private static func logQQInconclusiveBudgetHit(for track: Track, attempts: Int, entrance: String) {
        logDiag("QQ 真动态未确证负缓存命中", detail: "歌曲：\(track.name)\n今日未确证尝试已达 \(attempts)/\(qqInconclusiveDailyLimit) 次（\(entrance)入口拦截，跨播保留、次日重置），今日不再查询 QQ，锁屏走回退链路")
    }

    /// Whether the track carries enough information to search
    /// the QQ catalogue at all: a usable title core and a
    /// primary artist. Tracks without either are never
    /// matched by guesswork.
    private static func qqTextMatchPossible(for track: Track) -> Bool {
        !coreTitleKey(track.name).isEmpty && primaryArtistKey(for: track) != nil
    }

    /// Resolves the track's QQ text match: persisted verdict
    /// first, then one anonymous QQ catalogue search scored
    /// under the strict rules. A completed search with no
    /// confident candidate records the 24-hour negative
    /// verdict; a failed or shape-broken search spends one
    /// inconclusive-budget attempt (`qqInconclusiveDailyLimit`
    /// per recording per day, fix203).
    private static func resolveQQTextMatch(for track: Track) async -> QQTextMatch? {
        if let cached = cachedQQTextMatch(for: track) { return cached }
        guard qqTextMatchPossible(for: track) else { return nil }
        if qqMatchNegativeCached(for: track) {
            logger.info("QQ text match negative-cached track=\(track.name, privacy: .public)")
            return nil
        }
        let attemptsToday = qqInconclusiveAttemptsToday(for: track)
        if attemptsToday >= qqInconclusiveDailyLimit {
            logger.info("QQ text match inconclusive budget spent track=\(track.name, privacy: .public)")
            logQQInconclusiveBudgetHit(for: track, attempts: attemptsToday, entrance: "目录匹配")
            return nil
        }
        let keyword = "\(searchTitle(for: track.name)) \(track.artists.first?.name ?? "")"
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let candidates: [Track]
        do {
            candidates = try await LXCatalogService.search(keyword, platform: .tx, limit: 30)
        } catch is CancellationError {
            return nil
        } catch {
            let used = recordQQInconclusiveAttempt(for: track)
            logDiag("QQ 跨平台匹配查询失败", detail: "歌曲：\(track.name)\nQQ 目录搜索失败：\(error.localizedDescription)\n已记今日未确证尝试 \(used)/\(qqInconclusiveDailyLimit)，达上限后今日不再查询，锁屏暂走回退链路", warning: true)
            return nil
        }
        guard !Task.isCancelled else { return nil }
        var passing: [(candidate: Track, score: Int, durationDiffMS: Int, basis: String)] = []
        var rejectionCounts: [String: Int] = [:]
        for candidate in candidates {
            switch evaluateQQCandidate(candidate, for: track) {
            case .accepted(let score, let durationDiffMS, let basis):
                passing.append((candidate, score, durationDiffMS, basis))
            case .rejected(let reason):
                rejectionCounts[reason, default: 0] += 1
            }
        }
        guard !passing.isEmpty else {
            let tally = rejectionCounts.isEmpty
                ? "QQ 目录无同名候选"
                : rejectionCounts.sorted { $0.value > $1.value }
                    .map { "\($0.key) \($0.value) 首" }.joined(separator: "、")
            // Every candidate rejected for a missing songmid is
            // a metadata-shape failure, not a confident
            // same-recording verdict: the catalogue answered,
            // but no candidate carried the key a match could
            // attach to. A 24-hour negative would hide a match
            // the next healthy response would find, so this
            // spends one inconclusive-budget attempt instead.
            if !candidates.isEmpty,
               rejectionCounts.count == 1,
               rejectionCounts[qqMissingSongMidReason] != nil {
                let used = recordQQInconclusiveAttempt(for: track)
                logDiag("QQ 跨平台匹配未确证", detail: "歌曲：\(track.name)\nQQ 候选 \(candidates.count) 首全部缺 songmid（\(tally)），无法判定同一录音\n只记今日未确证尝试 \(used)/\(qqInconclusiveDailyLimit)、不写 24 小时负缓存，预算内补跑时重试", warning: true)
                return nil
            }
            setTimestampCache(qqMatchNegativeKey(for: track))
            logDiag("QQ 跨平台匹配未命中", detail: "歌曲：\(track.name)\nQQ 候选 \(candidates.count) 首全部未通过严格匹配（\(tally)）\n已记 24 小时负缓存，锁屏改用合成动态封面")
            return nil
        }
        passing.sort {
            if $0.score != $1.score { return $0.score > $1.score }
            return $0.durationDiffMS < $1.durationDiffMS
        }
        let best = passing[0]
        // Two distinct recordings tied on every signal cannot
        // be told apart by song information alone; attaching
        // either cover risks the wrong recording, so the
        // match is abandoned (宁缺毋滥).
        if passing.count > 1 {
            let second = passing[1]
            let bestMid = best.candidate.sourceMetadata["songmid"] ?? ""
            let secondMid = second.candidate.sourceMetadata["songmid"] ?? ""
            if best.score == second.score,
               best.durationDiffMS == second.durationDiffMS,
               bestMid != secondMid {
                setTimestampCache(qqMatchNegativeKey(for: track))
                logDiag("QQ 跨平台匹配放弃（候选并列）", detail: "歌曲：\(track.name)\n两首 QQ 候选歌曲信息完全并列（songmid \(bestMid) / \(secondMid)），无法判定同一录音\n已记 24 小时负缓存，锁屏走回退链路", warning: true)
                return nil
            }
        }
        guard let songMid = best.candidate.sourceMetadata["songmid"]?
            .trimmingCharacters(in: .whitespacesAndNewlines), !songMid.isEmpty else {
            return nil
        }
        let albumMid = best.candidate.sourceMetadata["albumMid"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let match = QQTextMatch(songMid: songMid,
                                albumMid: (albumMid?.isEmpty == false) ? albumMid : nil,
                                songID: Self.qqNumericSongID(from: best.candidate),
                                basis: best.basis)
        var fields: [String: Any] = ["songMid": songMid, "basis": best.basis]
        if let albumMid = match.albumMid { fields["albumMid"] = albumMid }
        if let songID = match.songID { fields["songID"] = songID }
        storeSourceDescriptor(qqMatchDescriptorKey(for: track), fields: fields)
        clearNegativeCache(qqMatchNegativeKey(for: track))
        // Today's inconclusive attempts stay spent: the
        // cached match above short-circuits later searches,
        // and the VID leg keeps its share of the same
        // recording budget.
        logDiag("QQ 跨平台匹配已定位", detail: "歌曲：\(track.name)\n命中 QQ songmid：\(songMid)（\(best.candidate.name) / \(best.candidate.artistNames)）\n匹配依据：\(best.basis)\nQQ 候选 \(candidates.count) 首，通过严格匹配 \(passing.count) 首")
        return match
    }

    /// Real numeric QQ song id of a catalogue candidate
    /// (fix173): plugin tracks carry it in plugin_data
    /// (qqSongId) or metadata songId; `Track.id` is a
    /// bridge FNV hash for plugin tracks and must never
    /// feed the F4 reverse lookup.
    private static func qqNumericSongID(from track: Track) -> Int? {
        if let value = track.sourceMetadata["songId"].flatMap(Int.init), value > 0 {
            return value
        }
        if let value = track.sourceMetadata["qqSongId"].flatMap(Int.init), value > 0 {
            return value
        }
        if let encoded = track.sourceMetadata["plugin_data"],
           let object = (try? JSONSerialization.jsonObject(
               with: Data(encoded.utf8))) as? [String: Any] {
            for key in ["qqSongId", "songId"] {
                if let number = object[key] as? NSNumber, number.intValue > 0 {
                    return number.intValue
                }
                if let string = object[key] as? String,
                   let value = Int(string), value > 0 {
                    return value
                }
            }
        }
        let songMid = track.sourceMetadata["songmid"] ?? ""
        if !songMid.isEmpty, songMid.allSatisfy(\.isNumber) {
            return Int(songMid)
        }
        return nil
    }

    private enum QQMatchVerdict {
        case accepted(score: Int, durationDiffMS: Int, basis: String)
        case rejected(reason: String)
    }

    /// Rejection reason for a candidate carrying no QQ
    /// songmid. Shared between the gate that emits it and
    /// the verdict handling that downgrades an
    /// all-missing-songmid search to the short fail
    /// cooldown, so a rename cannot silently split them.
    private static let qqMissingSongMidReason = "候选缺 songmid"

    /// The strict same-recording test. Every gate must pass:
    /// title core equal (aliases count), version class equal
    /// (Live/翻唱/伴奏/纯音乐/remix never cross-match the
    /// studio original), primary artist equal with a
    /// non-empty artist-set intersection, and at least one
    /// corroboration — album core equal, or durations within
    /// ±2 s. Score ranks corroboration strength (album 2,
    /// duration 1) for the tie-break only; it never rescues
    /// a failed gate.
    private static func evaluateQQCandidate(_ candidate: Track, for track: Track) -> QQMatchVerdict {
        let candidateMid = candidate.sourceMetadata["songmid"]?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !candidateMid.isEmpty else { return .rejected(reason: qqMissingSongMidReason) }
        let sourceCores = titleCoreSet(for: track)
        guard sourceCores.contains(coreTitleKey(candidate.name)) else {
            return .rejected(reason: "歌名核心不一致")
        }
        guard versionTags(in: track.name) == versionTags(in: candidate.name) else {
            return .rejected(reason: "版本类别不一致")
        }
        let sourceArtists = artistKeySet(for: track)
        let candidateArtists = artistKeySet(for: candidate)
        let primaryMatches = primaryArtistKey(for: track) != nil
            && primaryArtistKey(for: track) == primaryArtistKey(for: candidate)
        let setsMatch = !sourceArtists.isEmpty && sourceArtists == candidateArtists
        guard (primaryMatches || setsMatch),
              !sourceArtists.intersection(candidateArtists).isEmpty else {
            return .rejected(reason: "歌手不一致")
        }
        let albumMatch = !albumCoreKey(track.album.name).isEmpty
            && albumCoreKey(track.album.name) == albumCoreKey(candidate.album.name)
        let durationDiffMS = (track.durationMS > 0 && candidate.durationMS > 0)
            ? abs(track.durationMS - candidate.durationMS) : Int.max
        let durationMatch = durationDiffMS <= 2000
        guard albumMatch || durationMatch else {
            return .rejected(reason: "专辑与时长均无佐证")
        }
        // Two different duet line-ups sharing a lead singer
        // are different recordings: when both sides credit
        // two or more artists and the sets differ, duration
        // alone cannot corroborate — the album must agree
        // too (P2-3).
        if sourceArtists.count >= 2, candidateArtists.count >= 2,
           sourceArtists != candidateArtists, !albumMatch {
            return .rejected(reason: "合唱组合不一致")
        }
        var basisParts = ["歌名核心一致", "主唱一致", "版本类别一致"]
        if albumMatch { basisParts.append("专辑一致（\(candidate.album.name)）") }
        if durationMatch {
            basisParts.append("时长差 \(String(format: "%.1f", Double(durationDiffMS) / 1000)) 秒")
        }
        return .accepted(score: (albumMatch ? 2 : 0) + (durationMatch ? 1 : 0),
                         durationDiffMS: durationDiffMS,
                         basis: basisParts.joined(separator: "、"))
    }

    /// Title cores a candidate may equal: the track name plus
    /// its aliases and translated names, all normalized the
    /// same way.
    private static func titleCoreSet(for track: Track) -> Set<String> {
        var cores: Set<String> = [coreTitleKey(track.name)]
        for alias in track.alias + track.transNames {
            let core = coreTitleKey(alias)
            if !core.isEmpty { cores.insert(core) }
        }
        return cores
    }

    /// Normalized comparison key for a title: halfwidth,
    /// case/diacritic folded, bracketed suffixes and feat.
    /// tails removed, letters and digits only. The same key
    /// drives the match cache identity.
    private static func coreTitleKey(_ raw: String) -> String {
        comparisonKey(strippedTitle(raw))
    }

    /// Album comparison key: title rules plus a trailing
    /// "Single"/"EP"/"单曲" release-format segment removed,
    /// since QQ and NetEase disagree on carrying it.
    private static func albumCoreKey(_ raw: String) -> String {
        var title = strippedTitle(raw)
        let lowered = title.lowercased()
        for suffix in [" - single", " single", " - ep", " ep", " - 单曲", " 单曲"] {
            if lowered.hasSuffix(suffix) {
                title = String(title.dropLast(suffix.count))
                break
            }
        }
        return comparisonKey(title)
    }

    /// The searchable form of a title: brackets and feat.
    /// tails removed but the readable text kept.
    private static func searchTitle(for raw: String) -> String {
        let stripped = strippedTitle(raw)
        return stripped.isEmpty ? raw : stripped
    }

    /// Removes bracketed segments, feat./ft. tails and a
    /// trailing dash segment that carries only version words.
    private static func strippedTitle(_ raw: String) -> String {
        var title = halfwidth(raw)
        for marker in ["feat.", "feat ", "ft.", "featuring"] {
            if let range = title.range(of: marker, options: .caseInsensitive) {
                title = String(title[..<range.lowerBound])
                break
            }
        }
        var stripped = ""
        var depth = 0
        for character in title {
            if "([{" .contains(character) || character == "（" || character == "【" {
                depth += 1
                continue
            }
            if ")]}".contains(character) || character == "）" || character == "】" {
                depth = max(0, depth - 1)
                continue
            }
            if depth == 0 { stripped.append(character) }
        }
        title = stripped.trimmingCharacters(in: .whitespacesAndNewlines)
        // A trailing " - Live" style segment (no brackets) is
        // a version label, not part of the song name; the
        // version gate reads it from the raw title instead.
        if let dashRange = title.range(of: " - ", options: .backwards) {
            let tail = String(title[dashRange.upperBound...]).lowercased()
            let versionWords = ["live", "现场", "翻唱", "cover", "伴奏", "纯音乐",
                                "instrumental", "remix", "混音", "version", "ver."]
            if versionWords.contains(where: { tail.contains($0) }) {
                title = String(title[..<dashRange.lowerBound])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return title
    }

    /// Version classes a title declares. Two titles may only
    /// match when their classes are identical, so a Live or
    /// cover recording never inherits the studio original's
    /// cover (and vice versa).
    private static func versionTags(in raw: String) -> Set<String> {
        let folded = halfwidth(raw).lowercased()
        var tags: Set<String> = []
        if containsLatinWord(folded, "live") || folded.contains("现场")
            || folded.contains("演唱会") {
            tags.insert("live")
        }
        if folded.contains("翻唱") || containsLatinWord(folded, "cover") {
            tags.insert("cover")
        }
        if folded.contains("伴奏") || containsLatinWord(folded, "karaoke")
            || folded.contains("卡拉ok") {
            tags.insert("accompaniment")
        }
        if folded.contains("纯音乐") || containsLatinWord(folded, "instrumental")
            || folded.contains("off vocal") || containsLatinWord(folded, "offvocal") {
            tags.insert("instrumental")
        }
        if containsLatinWord(folded, "remix") || folded.contains("混音") {
            tags.insert("remix")
        }
        // Re-recordings are different recordings with their
        // own covers: "晴天（重录版）" must never inherit the
        // studio original's QQ cover, and the bracket strip
        // would otherwise erase the only distinguishing
        // mark (P1-2). A four-digit year before 版
        // ("2024版") counts as the same class.
        if folded.contains("重录") || folded.contains("新录")
            || folded.contains("新版") || folded.contains("re-record")
            || containsLatinWord(folded, "rerecord")
            || containsLatinWord(folded, "rerecording")
            || hasYearVersionSuffix(folded) {
            tags.insert("rerecord")
        }
        return tags
    }

    /// Whether `word` occurs in the folded title as a Latin
    /// word of its own: neighbours must not be ASCII
    /// letters, so "Alive" does not count as live and
    /// "Discover" does not count as cover (P2-2), while a
    /// marker glued to CJK text ("晴天Live版") still counts.
    private static func containsLatinWord(_ folded: String, _ word: String) -> Bool {
        var searchStart = folded.startIndex
        while let range = folded.range(of: word, range: searchStart..<folded.endIndex) {
            let beforeOK = range.lowerBound == folded.startIndex
                || !isASCIILetter(folded[folded.index(before: range.lowerBound)])
            let afterOK = range.upperBound == folded.endIndex
                || !isASCIILetter(folded[range.upperBound])
            if beforeOK && afterOK { return true }
            searchStart = range.upperBound
        }
        return false
    }

    private static func isASCIILetter(_ character: Character) -> Bool {
        guard character.unicodeScalars.count == 1,
              let scalar = character.unicodeScalars.first else { return false }
        return scalar.value < 128 && character.isLetter
    }

    /// Whether the folded title carries a "2024版"-style
    /// year-version marker: four ASCII digits directly
    /// before 版.
    private static func hasYearVersionSuffix(_ folded: String) -> Bool {
        let characters = Array(folded)
        for index in characters.indices where characters[index] == "版" {
            guard index >= 4 else { continue }
            if (1...4).allSatisfy({ characters[index - $0].isNumber }) {
                return true
            }
        }
        return false
    }

    /// Normalized artist keys for a track: every credited
    /// artist, split on collaboration separators, feat.
    /// tails and bracketed annotations removed.
    private static func artistKeySet(for track: Track) -> Set<String> {
        var keys: Set<String> = []
        for artist in track.artists {
            for part in artistParts(artist.name) {
                let key = comparisonKey(part)
                if !key.isEmpty { keys.insert(key) }
            }
        }
        return keys
    }

    private static func primaryArtistKey(for track: Track) -> String? {
        guard let first = track.artists.first,
              let part = artistParts(first.name).first else { return nil }
        let key = comparisonKey(part)
        return key.isEmpty ? nil : key
    }

    private static func artistParts(_ name: String) -> [String] {
        var base = halfwidth(name)
        for marker in ["feat.", "feat ", "ft.", "featuring"] {
            if let range = base.range(of: marker, options: .caseInsensitive) {
                base = String(base[..<range.lowerBound])
                break
            }
        }
        var stripped = ""
        var depth = 0
        for character in base {
            if "([{" .contains(character) || character == "（" || character == "【" {
                depth += 1
                continue
            }
            if ")]}".contains(character) || character == "）" || character == "】" {
                depth = max(0, depth - 1)
                continue
            }
            if depth == 0 { stripped.append(character) }
        }
        return stripped
            .components(separatedBy: CharacterSet(charactersIn: "/、&，,×"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// Folds a string to its comparison form: halfwidth,
    /// case/diacritic insensitive, letters and digits only.
    private static func comparisonKey(_ raw: String) -> String {
        halfwidth(raw)
            .folding(options: [.caseInsensitive, .diacriticInsensitive],
                     locale: Locale(identifier: "en_US"))
            .lowercased()
            .filter { $0.isLetter || $0.isNumber }
    }

    /// Fullwidth ASCII (U+FF01–U+FF5E) to halfwidth and the
    /// ideographic space to a plain space, so 全角/半角 title
    /// variants compare equal.
    private static func halfwidth(_ raw: String) -> String {
        var result = ""
        result.reserveCapacity(raw.count)
        for scalar in raw.unicodeScalars {
            if scalar.value >= 0xFF01, scalar.value <= 0xFF5E,
               let converted = UnicodeScalar(scalar.value - 0xFEE0) {
                result.unicodeScalars.append(converted)
            } else if scalar.value == 0x3000 {
                result.append(" ")
            } else {
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    private static func prepare(for track: Track, fallbackPreview: UIImage,
                                lowResolution: Bool,
                                cacheOnly: Bool = false,
                                deadline: Date, highPriority: Bool) async -> (variants: [PreparedVariant], timingText: String) {
        let specs = variantSpecs(lowResolution: lowResolution)
        let started = Date()
        // fix191: bounded resolution. The 177 log showed a
        // 52.9s resolve tail holding decoded buffers until
        // the delivery memory sample peaked at 991.8MB.
        // Live resolution now runs against a 20s deadline;
        // past it, whatever floor/merged variants exist are
        // delivered and the timing text says 解析超时熔断 so
        // the device log proves the fuse fired.
        // fix193: the per-track cover budget caps it further
        // in the background (12s), and the deadline now
        // reaches inside the export pump instead of only
        // being checked between rounds.
        let resolveDeadline = min(started.addingTimeInterval(20), deadline)
        var identities = coverIdentities(for: track)
        // QQ cross-platform match: a track with no QQ identity
        // (NetEase/Kugou/Kuwo/local without an aggregate
        // alternate) is matched against the QQ catalogue by song
        // information. Network work, so cache-only background
        // deliveries skip it — the bounded background upgrade
        // and the next-track prefetch both re-enter here with
        // cacheOnly false and pick the match up (F1).
        if !cacheOnly, !identities.contains(where: { $0.sourceKey == "tx" }),
           let match = await resolveQQTextMatch(for: track), !Task.isCancelled {
            identities.insert(CoverIdentity(sourceKey: "tx", wySongID: nil,
                                            txSongMid: match.songMid,
                                            txAlbumMid: match.albumMid,
                                            txSongID: match.songID,
                                            isAlternate: true,
                                            isTextMatched: true,
                                            matchNote: match.basis), at: 0)
        }
        guard !identities.isEmpty else {
            let sourceKey = track.source?.lowercased()
                ?? track.sourceMetadata["source"]?.lowercased() ?? "wy"
            logDiag("动态封面判定", detail: "歌曲：\(track.name)，平台 \(sourceKey) 无真封面身份（无自有 QQ/网易云 ID、无聚合备选 ID 且 QQ 跨平台匹配未命中），锁屏用合成动态封面")
            return ([], "平台 \(sourceKey) 无真封面身份且 QQ 匹配未命中")
        }
        // Zero-network fast path per identity: a previously
        // resolved source descriptor names the exact cache
        // files. Variants accumulate into a floor (first
        // identity wins per shape); a full floor short-circuits.
        // Partial hits stay as the floor so live resolution
        // failures still deliver validated cached shapes
        // instead of synthetic loops on both shapes.
        var floorByName: [String: PreparedVariant] = [:]
        var floorSourceByName: [String: String] = [:]
        var floorNotes: [String] = []
        for identity in identities {
            guard !Task.isCancelled else { break }
            guard let cached = cachedVariantItems(for: identity,
                                                  specs: specs, lowResolution: lowResolution) else { continue }
            let prepared = await prepareFromCache(items: cached, trackName: track.name,
                                                  fallbackPreview: fallbackPreview,
                                                  cacheOnly: cacheOnly)
            for variant in prepared where floorByName[variant.specName] == nil {
                floorByName[variant.specName] = variant
                floorSourceByName[variant.specName] = variant.sourceKey
            }
            if identity.isTextMatched, !prepared.isEmpty {
                floorNotes.append("QQ 跨平台匹配缓存命中 \(prepared.count) 个变体")
            } else if identity.isAlternate, !prepared.isEmpty {
                floorNotes.append("聚合备选 \(identity.sourceKey) 缓存命中 \(prepared.count) 个变体（F5 跨查）")
            }
            if floorByName.count == specs.count { break }
        }
        let cachedFloor = specs.compactMap { floorByName[$0.name] }
        // Cache-floor short-circuit: a full floor skips live
        // resolution only when every shape is QQ-sourced —
        // a NetEase-held shape can still be upgraded by a
        // live QQ result (QQ真 → 网易云真 chain), so a
        // mixed floor falls through to live resolution.
        let floorAllQQ = specs.allSatisfy { floorSourceByName[$0.name] == "tx" }
        if cachedFloor.count == specs.count, floorAllQQ {
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            let note = floorNotes.isEmpty ? "" : "，\(floorNotes.joined(separator: "；"))"
            return (cachedFloor, "解析缓存命中（跳过网络查询）\(note)，缓存交付 \(ms)ms")
        }
        // Background cache-only mode stops here: live resolution
        // (provider queries + downloads + exports) is deferred
        // to the bounded background upgrade / foreground return
        // instead of heating the phone behind the lock screen.
        // The synthetic fallback in `artworks` still runs, so a
        // miss here no longer means a static lock screen.
        if cacheOnly {
            if !cachedFloor.isEmpty {
                let ms = Int(Date().timeIntervalSince(started) * 1000)
                // QQ is owed whenever a QQ shape could still
                // be produced — including a track whose text
                // match has not run yet (background deliveries
                // skip it), not only when a QQ identity
                // already exists.
                let qqOwed = !floorAllQQ && qqRealCoverPossible(for: track)
                return (cachedFloor, "解析缓存\(cachedFloor.count == specs.count ? "命中" : "部分命中（\(cachedFloor.count)/\(specs.count)）")，\(qqOwed ? "QQ 真封面待补跑替换" : "缺失变体由合成兜底待补跑")，缓存交付 \(ms)ms")
            }
            return ([], "后台仅缓存模式未命中真封面，合成兜底接管待补跑")
        }
        // Live resolution per identity, primary first. Real
        // variants accumulate across identities: an identity
        // that produces one shape does not stop the next from
        // supplying the missing shape (F2/F5), and one that
        // produces none falls through entirely. Cached floor
        // variants seed the merge and keep any shape no live
        // identity produced.
        var notes: [String] = floorNotes
        var mergedByName: [String: PreparedVariant] = floorByName
        var mergedSourceByName: [String: String] = floorSourceByName
        var liveProduced = false
        var lastOutcomeText = ""
        // fix170: identities resolve concurrently instead of
        // queuing behind each other (each leg is a cover
        // query plus downloads/exports; the NetEase leg
        // runs in the same group, so prefetch and delivery
        // cover both legs). Merge order stays the identity
        // order — QQ identities precede NetEase ones, so a
        // QQ shape always wins over a NetEase shape exactly
        // as the serial loop did — and duplicate identities
        // (same songmid/songID via two routes) collapse to
        // one leg so descriptor writes never race
        // themselves. An identity that cannot improve any
        // shape against the cached floor (every shape
        // missing-or-held-by-a-better priority) is skipped,
        // matching the serial loop's canImprove gate.
        var seenIdentityKeys = Set<String>()
        let liveIdentities = identities.filter { identity in
            let key: String
            switch identity.sourceKey {
            case "tx":
                key = "tx|\(identity.txSongMid ?? "")|\(identity.txAlbumMid ?? "")"
            case "wy":
                guard let songID = identity.wySongID, songID > 0 else { return false }
                key = "wy|\(songID)"
            default:
                return false
            }
            guard seenIdentityKeys.insert(key).inserted else { return false }
            return specs.contains { spec in
                guard let held = floorSourceByName[spec.name] else { return true }
                return (held == "tx" ? 0 : 1) > identity.priority
            }
        }
        // fix202 F1 dedup: an identity whose real cover was
        // already located (source descriptor stored) and
        // whose downloaded source file is still stashed
        // re-exports from the stash instead of re-running
        // the whole cross-platform resolution (QQ text
        // match / VID query / NetEase URL query + download)
        // every upgrade round. The stash exists only while
        // an export is still owed — a successful export
        // deletes it and the cache floor takes over, a bad
        // source deletes it and the live query path resumes.
        var locatedByIndex: [Int: [VariantSource]] = [:]
        for (index, identity) in liveIdentities.enumerated() {
            if let located = locatedSources(for: identity, specs: specs,
                                            lowResolution: lowResolution) {
                locatedByIndex[index] = located
            }
        }
        let identityOutcomes = await withTaskGroup(
            of: (Int, (variants: [PreparedVariant], timingText: String)?).self,
            returning: [Int: (variants: [PreparedVariant], timingText: String)].self
        ) { group in
            for (index, identity) in liveIdentities.enumerated() {
                group.addTask {
                    guard !Task.isCancelled else { return (index, nil) }
                    let sources: [VariantSource]
                    if let located = locatedByIndex[index] {
                        sources = located
                    } else {
                        switch identity.sourceKey {
                        case "wy":
                            sources = await neteaseSources(for: track, specs: specs,
                                                           lowResolution: lowResolution,
                                                           songIDOverride: identity.wySongID)
                        case "tx":
                            sources = await qqSources(for: track, specs: specs,
                                                      lowResolution: lowResolution,
                                                      songMidOverride: identity.txSongMid,
                                                      albumMidOverride: identity.txAlbumMid,
                                                      songIDOverride: identity.txSongID ?? 0)
                        default:
                            sources = []
                        }
                    }
                    guard !sources.isEmpty, !Task.isCancelled, Date() < resolveDeadline else { return (index, nil) }
                    let outcome = await prepareVariants(sources: sources, trackName: track.name,
                                                        fallbackPreview: fallbackPreview,
                                                        lowResolution: lowResolution,
                                                        deadline: resolveDeadline,
                                                        highPriority: highPriority)
                    return (index, outcome)
                }
            }
            var collected: [Int: (variants: [PreparedVariant], timingText: String)] = [:]
            for await (index, outcome) in group {
                if let outcome { collected[index] = outcome }
            }
            return collected
        }
        for (index, identity) in liveIdentities.enumerated() {
            guard !Task.isCancelled else { break }
            guard let outcome = identityOutcomes[index] else { continue }
            lastOutcomeText = outcome.timingText
            if locatedByIndex[index] != nil {
                notes.append("已定位源复用（\(identity.sourceKey)，跳过跨平台解析与下载，只重导出）")
                logDiag("动态封面补跑去重", detail: "歌曲：\(track.name)\n\(identity.sourceKey) 真封面此前已定位且源文件在暂存中，本轮跳过跨平台解析与下载，只重导出真变体")
            }
            var addedNames: [String] = []
            for variant in outcome.variants {
                // A live variant fills a missing shape, and a
                // better-priority live variant replaces a
                // floor shape held by a worse priority (a
                // live QQ shape upgrades a cached NetEase
                // shape; equal priority keeps the first).
                if mergedByName[variant.specName] == nil {
                    mergedByName[variant.specName] = variant
                    mergedSourceByName[variant.specName] = variant.sourceKey
                    addedNames.append(variant.specName)
                } else if let held = mergedSourceByName[variant.specName],
                          (held == "tx" ? 0 : 1) > identity.priority {
                    mergedByName[variant.specName] = variant
                    mergedSourceByName[variant.specName] = variant.sourceKey
                    addedNames.append(variant.specName)
                }
            }
            if !outcome.variants.isEmpty {
                liveProduced = true
                if identity.isTextMatched {
                    notes.append("QQ 跨平台匹配命中真封面（\(identity.matchNote ?? "歌曲信息对齐")）")
                    logDiag("动态封面 QQ 跨平台匹配命中", detail: "歌曲：\(track.name)\n匹配 songmid：\(identity.txSongMid ?? "未知")\n匹配依据：\(identity.matchNote ?? "无")\n供给真变体：\(outcome.variants.map(\.specName).sorted().joined(separator: "、"))")
                } else if identity.isAlternate {
                    notes.append("聚合备选 \(identity.sourceKey) 跨查命中真封面（F5）")
                    logDiag("动态封面聚合跨查命中", detail: "歌曲：\(track.name)\n备选 \(identity.sourceKey) 供给真变体 \(outcome.variants.map(\.specName).sorted().joined(separator: "、"))")
                } else if !addedNames.isEmpty, mergedByName.count < specs.count, identities.count > 1 {
                    notes.append("\(identity.sourceKey) 仅出 \(addedNames.sorted().joined(separator: "、"))，继续备选补形")
                }
            } else {
                notes.append("\(identity.sourceKey) 解析无真变体")
            }
        }
        let resolveMs = Int(Date().timeIntervalSince(started) * 1000)
        let merged = specs.compactMap { mergedByName[$0.name] }
        if liveProduced {
            let note = notes.isEmpty ? "" : "，\(notes.joined(separator: "；"))"
            return (merged, "解析 \(resolveMs)ms\(note)，\(lastOutcomeText)")
        }
        let locatedNote = locatedByIndex.isEmpty ? "" : "，已定位源复用只重导出（\(lastOutcomeText)）"
        if !merged.isEmpty {
            return (merged, "解析 \(resolveMs)ms（无可用真封面源，交付缓存真变体 \(merged.count) 个）\(locatedNote)")
        }
        return ([], "解析 \(resolveMs)ms（无可用真封面源）\(locatedNote)")
    }

    // MARK: - Source descriptor cache

    /// Cache-file identities derived from a stored source
    /// descriptor, or nil when no fresh descriptor exists. The
    /// items carry everything the cache fast path needs: which
    /// file should hold each variant and under what label.
    private static func cachedVariantItems(for identity: CoverIdentity,
                                           specs: [VariantSpec],
                                           lowResolution: Bool) -> [(spec: VariantSpec, cacheKey: String, label: String, sourceKey: String)]? {
        let suffix = lowResolution ? "lo" : "hi"
        switch identity.sourceKey {
        case "wy":
            guard let songID = identity.wySongID, songID > 0,
                  let descriptor = sourceDescriptor("dynamicCover.source.netease.v1.\(songID)"),
                  let pathHash = descriptor["pathHash"] as? String else { return nil }
            return specs.map { spec in
                (spec, "netease-dynamic-v3-\(songID)-\(pathHash)-\(spec.name)-\(suffix)", "网易云官方动态封面", "wy")
            }
        case "tx":
            guard let songMid = identity.txSongMid, !songMid.isEmpty,
                  let descriptor = sourceDescriptor("dynamicCover.source.qq.v1.\(songMid)") else { return nil }
            let portraitVID = descriptor["portrait"] as? String
            let squareVID = descriptor["square"] as? String
            let albumMid = descriptor["albumMid"] as? String
            guard portraitVID != nil || squareVID != nil else { return nil }
            let owner = sanitized(albumMid ?? songMid)
            return specs.compactMap { spec in
                let vid = spec.name == "3x4" ? (portraitVID ?? squareVID) : (squareVID ?? portraitVID)
                guard let vid else { return nil }
                let label = vid == portraitVID ? "QQ 竖版VID" : "QQ 方版VID"
                return (spec, "qq-dynamic-v4-\(owner)-\(sanitized(vid))-\(spec.name)-\(suffix)", label, "tx")
            }
        default:
            return nil
        }
    }

    /// Variant sources rebuilt from a stored source
    /// descriptor, or nil when the identity has no located
    /// source with a stashed download (fix202 F1 dedup).
    /// Mirrors the source construction at the tail of
    /// `neteaseSources` / `qqSources` exactly — same cache
    /// keys, labels and fallback VIDs — so an export-only
    /// round produces byte-identical variants to a full
    /// re-resolution. The stash gate is what makes this
    /// safe: the descriptor alone never suppresses a live
    /// query, only a located source whose export is still
    /// owed (stash present) takes the shortcut.
    private static func locatedSources(for identity: CoverIdentity,
                                       specs: [VariantSpec],
                                       lowResolution: Bool) -> [VariantSource]? {
        let suffix = lowResolution ? "lo" : "hi"
        switch identity.sourceKey {
        case "wy":
            guard let songID = identity.wySongID, songID > 0,
                  let descriptor = sourceDescriptor("dynamicCover.source.netease.v1.\(songID)"),
                  let pathHash = descriptor["pathHash"] as? String,
                  let stable = descriptor["stableURL"] as? String,
                  let url = URL(string: stable),
                  stashExists(neteaseStashURL(pathHash: pathHash)) else { return nil }
            return specs.map { spec in
                VariantSource(
                    spec: spec,
                    cacheKey: "netease-dynamic-v3-\(songID)-\(pathHash)-\(spec.name)-\(suffix)",
                    maxBytes: neteaseMaxBytes,
                    remote: .netease(songID: songID, url: url),
                    sourceLabel: "网易云官方动态封面",
                    extensionFillAllowed: false,
                    fallbackVID: nil,
                    fallbackCacheKey: nil,
                    fallbackLabel: nil)
            }
        case "tx":
            guard let songMid = identity.txSongMid, !songMid.isEmpty,
                  let descriptor = sourceDescriptor("dynamicCover.source.qq.v1.\(songMid)") else { return nil }
            let storedPortrait = descriptor["portrait"] as? String
            let storedSquare = descriptor["square"] as? String
            guard storedPortrait != nil || storedSquare != nil else { return nil }
            let stashed = [storedPortrait, storedSquare].compactMap { $0 }
                .contains { stashExists(qqStashURL(vid: $0)) }
            guard stashed else { return nil }
            let portraitVID = storedPortrait ?? storedSquare
            let squareVID = storedSquare ?? storedPortrait
            let owner = sanitized((descriptor["albumMid"] as? String) ?? songMid)
            func label(for vid: String) -> String {
                vid == storedPortrait ? "QQ 竖版VID" : "QQ 方版VID"
            }
            func key(for vid: String, spec: VariantSpec) -> String {
                "qq-dynamic-v4-\(owner)-\(sanitized(vid))-\(spec.name)-\(suffix)"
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
        default:
            return nil
        }
    }

    // MARK: - Downloaded-source stash (fix202)

    /// Downloaded real-cover source videos kept across
    /// resolve rounds while an export is still owed. The
    /// pre-fix202 shape deleted every download at the end
    /// of `prepareVariants`, so an export timeout made the
    /// next F1 round re-download the same file before
    /// re-exporting it. A stash file lives in its own
    /// subdirectory (outside the cover cache trim's
    /// top-level quotas), is deleted once its variants are
    /// exported or its source proves bad, and is pruned
    /// after an hour / beyond the newest few files.
    private static let sourceStashDirectory: URL = cacheDirectory
        .appendingPathComponent("SourceStash", isDirectory: true)
    private static let sourceStashMaxFiles = 4
    private static let sourceStashTTL: TimeInterval = 3600

    private static func neteaseStashURL(pathHash: String) -> URL {
        sourceStashDirectory.appendingPathComponent("netease-\(pathHash).mp4")
    }

    private static func qqStashURL(vid: String) -> URL {
        sourceStashDirectory.appendingPathComponent("qq-\(sanitized(vid)).mp4")
    }

    private static func stashURL(for attempt: VariantAttempt) -> URL {
        switch attempt.remote {
        case .netease(_, let url):
            return neteaseStashURL(pathHash: sha256Hex(Data(stableURLString(url).utf8)))
        case .qqVID(let vid):
            return qqStashURL(vid: vid)
        }
    }

    private static func stashExists(_ url: URL) -> Bool {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return size > 0
    }

    private static func pruneSourceStash() {
        let fm = FileManager.default
        try? fm.createDirectory(at: sourceStashDirectory,
                                withIntermediateDirectories: true)
        guard let files = try? fm.contentsOfDirectory(
            at: sourceStashDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        let cutoff = Date().addingTimeInterval(-sourceStashTTL)
        var fresh: [(url: URL, modified: Date)] = []
        for file in files where file.pathExtension == "mp4" {
            let modified = (try? file.resourceValues(
                forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if modified < cutoff {
                try? fm.removeItem(at: file)
            } else {
                fresh.append((file, modified))
            }
        }
        fresh.sort { $0.modified > $1.modified }
        for entry in fresh.dropFirst(sourceStashMaxFiles) {
            try? fm.removeItem(at: entry.url)
        }
    }

    // MARK: - Bounded defaults stores (build130, memory-fronted)

    /// Per-song descriptor/timestamp entries used to be
    /// one UserDefaults key per song, accumulating without
    /// bound (expired keys were never deleted, and every
    /// backup snapshot materialised all of them). They now
    /// live in two bounded dictionary stores (500 entries,
    /// oldest evicted on write); legacy per-song keys are
    /// migrated and deleted.
    ///
    /// The stores are memory-fronted (build144 watchdog
    /// kill, 0x8BADF00D): the previous shape ran every
    /// read and write as a UserDefaults round trip under
    /// `storeLock`, so a background prepare holding the
    /// lock across a cfprefsd wait stalled the main
    /// thread's synchronous cover predicates past the
    /// scene-update watchdog. Now the persisted stores
    /// load once on a background serial queue into memory
    /// dictionaries; every read is a memory lookup under
    /// a short lock that never spans IO, and writes update
    /// memory first and persist debounced on the queue.
    /// A read that lands before the first load completes
    /// is a miss (the caller re-resolves, exactly as on a
    /// cold cache) — it never waits.
    private static let descriptorStoreKey = "dynamicCover.store.v2.descriptors"
    private static let timestampStoreKey = "dynamicCover.store.v2.timestamps"
    private static let boundedStoreCap = 500
    private static let storeLock = NSLock()
    private static let storeQueue = DispatchQueue(
        label: "kumone.dynamiccover.store", qos: .utility)
    /// In-memory mirrors of the two persisted stores.
    /// Guarded by `storeLock`; the lock is only ever held
    /// for dictionary access, never across IO.
    private static var descriptorMemory: [String: [String: Any]] = [:]
    private static var timestampMemory: [String: Double] = [:]
    private static var storesLoaded = false
    private static var storeLoadStarted = false
    /// Keys cleared before the first load landed: the load
    /// merge must not resurrect them from disk.
    private static var descriptorTombstones: Set<String> = []
    private static var timestampTombstones: Set<String> = []
    /// Legacy per-song keys to remove from defaults at the
    /// next persist (migrated at load, or superseded by a
    /// memory write).
    private static var legacyKeysToDelete: Set<String> = []
    private static var persistWorkItem: DispatchWorkItem?

    /// Kicks the one-time background store load. Safe from
    /// any thread, including the main actor: it only
    /// enqueues work.
    static func prewarmStores() {
        ensureStoresLoaded()
    }

    private static func ensureStoresLoaded() {
        storeLock.lock()
        let shouldStart = !storesLoaded && !storeLoadStarted
        if shouldStart { storeLoadStarted = true }
        storeLock.unlock()
        guard shouldStart else { return }
        storeQueue.async { loadStoresFromDefaults() }
    }

    /// One-time load on `storeQueue`: reads both persisted
    /// stores, bulk-migrates legacy per-song keys (the
    /// per-read migration the old shape did lazily, with
    /// the same freshness rules), prunes, and merges into
    /// memory. Memory entries written before the load win
    /// over disk; tombstoned keys stay deleted.
    private static func loadStoresFromDefaults() {
        let defaults = UserDefaults.standard
        var loadedDescriptors = defaults.dictionary(forKey: descriptorStoreKey)
            as? [String: [String: Any]] ?? [:]
        var loadedTimestamps = defaults.dictionary(forKey: timestampStoreKey)
            as? [String: Double] ?? [:]
        var deletions: Set<String> = []
        let now = Date().timeIntervalSince1970
        for (key, value) in defaults.dictionaryRepresentation() {
            if key.hasPrefix("dynamicCover.source.")
                || key.hasPrefix("dynamicCover.qqmatch.v1.") {
                // Legacy descriptor key: migrate when still
                // fresh, delete either way (the old read
                // path deleted stale legacy keys too).
                deletions.insert(key)
                guard loadedDescriptors[key] == nil,
                      let legacy = value as? [String: Any],
                      let stamp = legacy["stamp"] as? Double,
                      now - stamp < sourceCacheTTL else { continue }
                loadedDescriptors[key] = legacy
            } else if isLegacyTimestampKey(key),
                      loadedTimestamps[key] == nil,
                      let stamp = (value as? NSNumber)?.doubleValue,
                      stamp > 0 {
                loadedTimestamps[key] = stamp
                deletions.insert(key)
            }
        }
        pruneDescriptorStore(&loadedDescriptors)
        pruneTimestampStore(&loadedTimestamps)
        storeLock.lock()
        for (key, fields) in loadedDescriptors
        where descriptorMemory[key] == nil && !descriptorTombstones.contains(key) {
            descriptorMemory[key] = fields
        }
        for (key, stamp) in loadedTimestamps
        where timestampMemory[key] == nil && !timestampTombstones.contains(key) {
            timestampMemory[key] = stamp
        }
        descriptorTombstones = []
        timestampTombstones = []
        legacyKeysToDelete.formUnion(deletions)
        storesLoaded = true
        let needsPersist = !legacyKeysToDelete.isEmpty
        storeLock.unlock()
        if needsPersist { persistStores() }
    }

    private static func isLegacyTimestampKey(_ key: String) -> Bool {
        key.hasPrefix("dynamicCover.negative.")
            || key.hasPrefix("dynamicCover.inconclusive.")
            || key.hasPrefix("dynamicCover.qqmatch.negative.")
            || key.hasPrefix("dynamicCover.qqmatch.fail.")
            || key.hasPrefix("dynamicCover.fail.")
            || key.hasPrefix("dynamicCover.failShort.")
    }

    /// Debounced persist; call with `storeLock` held. The
    /// snapshot and the UserDefaults writes happen on
    /// `storeQueue`, outside the lock.
    private static func schedulePersistLocked() {
        persistWorkItem?.cancel()
        let item = DispatchWorkItem { persistStores() }
        persistWorkItem = item
        storeQueue.asyncAfter(deadline: .now() + 0.5, execute: item)
    }

    private static func persistStores() {
        storeLock.lock()
        let descriptors = descriptorMemory
        let timestamps = timestampMemory
        let deletions = legacyKeysToDelete
        legacyKeysToDelete = []
        storeLock.unlock()
        let defaults = UserDefaults.standard
        defaults.set(descriptors, forKey: descriptorStoreKey)
        defaults.set(timestamps, forKey: timestampStoreKey)
        for key in deletions {
            defaults.removeObject(forKey: key)
        }
    }

    private static func pruneDescriptorStore(_ store: inout [String: [String: Any]]) {
        let now = Date().timeIntervalSince1970
        store = store.filter { _, fields in
            guard let stamp = fields["stamp"] as? Double else { return false }
            return now - stamp < sourceCacheTTL
        }
        if store.count > boundedStoreCap {
            let oldest = store.sorted {
                ($0.value["stamp"] as? Double ?? 0) < ($1.value["stamp"] as? Double ?? 0)
            }
            for entry in oldest.prefix(store.count - boundedStoreCap) {
                store[entry.key] = nil
            }
        }
    }

    private static func sourceDescriptor(_ key: String) -> [String: Any]? {
        ensureStoresLoaded()
        storeLock.lock()
        defer { storeLock.unlock() }
        guard let stored = descriptorMemory[key] else { return nil }
        guard let stamp = stored["stamp"] as? Double,
              Date().timeIntervalSince1970 - stamp < sourceCacheTTL else {
            descriptorMemory[key] = nil
            schedulePersistLocked()
            return nil
        }
        return stored
    }

    private static func storeSourceDescriptor(_ key: String, fields: [String: Any]) {
        ensureStoresLoaded()
        var stored = fields
        stored["stamp"] = Date().timeIntervalSince1970
        storeLock.lock()
        descriptorMemory[key] = stored
        descriptorTombstones.remove(key)
        pruneDescriptorStore(&descriptorMemory)
        legacyKeysToDelete.insert(key)
        schedulePersistLocked()
        storeLock.unlock()
    }

    private static func clearSourceDescriptor(_ key: String) {
        ensureStoresLoaded()
        storeLock.lock()
        descriptorMemory[key] = nil
        if !storesLoaded { descriptorTombstones.insert(key) }
        legacyKeysToDelete.insert(key)
        schedulePersistLocked()
        storeLock.unlock()
    }

    /// Delivers variants purely from cache files named by a source
    /// descriptor. Returns every variant with a valid file (a
    /// partial list when only some shapes are cached): the caller
    /// decides whether a partial hit may short-circuit — in the
    /// foreground it must not suppress live resolution of the
    /// missing shape, in the background the cached shape is
    /// delivered and the synthetic fallback fills the rest.
    private static func prepareFromCache(items: [(spec: VariantSpec, cacheKey: String, label: String, sourceKey: String)],
                                         trackName: String,
                                         fallbackPreview: UIImage,
                                         cacheOnly: Bool) async -> [PreparedVariant] {
        let directory = cacheDirectory
        let validity = await withTaskGroup(of: (Int, Bool).self, returning: [Int: Bool].self) { group in
            for (index, item) in items.enumerated() {
                let fileURL = directory.appendingPathComponent("\(item.cacheKey).mp4")
                let spec = item.spec
                group.addTask { (index, await isValidRealVideo(at: fileURL, spec: spec)) }
            }
            var map: [Int: Bool] = [:]
            for await (index, valid) in group { map[index] = valid }
            return map
        }
        guard !Task.isCancelled else { return [] }
        var results: [PreparedVariant] = []
        var publishLogs: [(spec: VariantSpec, label: String, fileURL: URL)] = []
        for (index, item) in items.enumerated() where validity[index] == true {
            let fileURL = directory.appendingPathComponent("\(item.cacheKey).mp4")
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: fileURL.path)
            clearFailureCooldown(item.cacheKey)
            // A preview that cannot be produced drops only this
            // variant (synthetic fill covers it), never the whole
            // cached delivery.
            guard let preview = await previewImage(for: fileURL, spec: item.spec,
                                                   fallback: fallbackPreview) else { continue }
            publishLogs.append((item.spec, item.label, fileURL))
            results.append(PreparedVariant(infoKey: item.spec.infoKey, specName: item.spec.name,
                                           fileURL: fileURL, artworkID: item.cacheKey,
                                           preview: preview, sourceKey: item.sourceKey))
        }
        // Log "published" only when this delivery is final (full
        // hit, or background partial delivery). A foreground
        // partial hit falls through to live resolution, which
        // logs its own publications — logging here too would
        // double-report shapes that may never be published.
        if cacheOnly || results.count == items.count {
            for entry in publishLogs {
                logVariantPublished(trackName: trackName, spec: entry.spec,
                                    label: entry.label, fileURL: entry.fileURL, report: nil)
            }
        }
        return results
    }

    /// NetEase real-cover leg (restored fix170): resolves
    /// the official dynamic-cover video through the
    /// cover-only host endpoint. Tri-state discipline
    /// matches the QQ leg — a definitive "no cover" is
    /// negative-cached for 7 days, an inconclusive lookup
    /// failure never is.
    private static func neteaseSources(for track: Track,
                                       specs: [VariantSpec],
                                       lowResolution: Bool,
                                       songIDOverride: Int? = nil) async -> [VariantSource] {
        let songID = songIDOverride ?? Int(track.sourceMetadata["songmid"] ?? "") ?? track.id
        guard songID > 0 else {
            logDiag("网易云真动态封面无法查询", detail: "歌曲：\(track.name)\n无法确定网易云歌曲 id（songmid=\(track.sourceMetadata["songmid"] ?? "无")，track.id=\(track.id)），锁屏用合成动态封面", warning: true)
            return []
        }
        // v2 negative key: the v1 chain collapsed
        // "officially no cover" and "response unparseable"
        // into one nil, so v1 entries include false
        // verdicts recorded from schema drift; fresh keys
        // re-resolve every NetEase track once under the
        // tri-state lookup.
        let negativeKey = "dynamicCover.negative.netease.v2.\(songID)"
        if isNegativeCached(negativeKey) {
            logger.info("NetEase dynamic cover negative-cached song=\(songID)")
            logDiag("网易云真动态封面负缓存命中", detail: "歌曲：\(track.name)（id \(songID)）\n此前已确认无真动态封面（7 天内不重复查询），锁屏用合成动态封面")
            return []
        }
        // fix223 B7: daily inconclusive budget,
        // same口径 as the QQ leg — a failing
        // endpoint gets three attempts per song
        // per day (first resolve plus F1 recovery
        // rounds), then the leg parks until
        // tomorrow instead of querying per play.
        let attemptsToday = neteaseInconclusiveAttemptsToday(songID: songID)
        if attemptsToday >= neteaseInconclusiveDailyLimit {
            logDiag("网易云真动态未确证负缓存命中", detail: "歌曲：\(track.name)（id \(songID)）\n今日未确证尝试已达 \(attemptsToday)/\(neteaseInconclusiveDailyLimit) 次（跨播保留、次日重置），今日不再查询网易云，锁屏走回退链路")
            return []
        }
        let url: URL?
        do {
            url = try await LXCatalogService.neteaseDynamicCoverURL(songID: songID)
        } catch {
            let used = recordNeteaseInconclusiveAttempt(songID: songID)
            logger.info("NetEase dynamic cover lookup failed song=\(songID) error=\(String(describing: error), privacy: .public)")
            logDiag("真动态封面查询失败（网易云）", detail: "歌曲：\(track.name)\n\(error.localizedDescription)\n已记今日未确证尝试 \(used)/\(neteaseInconclusiveDailyLimit)，达上限后今日不再查询，锁屏暂走回退链路", warning: true)
            return []
        }
        guard let url else {
            setNegativeCache(negativeKey)
            clearSourceDescriptor("dynamicCover.source.netease.v1.\(songID)")
            logDiag("网易云无真动态封面", detail: "歌曲：\(track.name)（id \(songID)）\n官方确认无动态封面，已记 7 天负缓存，锁屏改用合成动态封面")
            return []
        }
        clearNegativeCache(negativeKey)
        // The signed query changes per request; the cache
        // key hashes the stable URL (scheme + host + path)
        // so a re-issued signature for the same cover
        // still hits the cache.
        let pathHash = sha256Hex(Data(stableURLString(url).utf8))
        // fix202: the stable (unsigned) URL rides along so a
        // later export-only round can rebuild this source
        // from the descriptor without re-querying; the
        // stashed download makes the unsigned URL itself
        // unnecessary on that path (a vanished stash falls
        // back to the live query next round).
        storeSourceDescriptor("dynamicCover.source.netease.v1.\(songID)",
                              fields: ["pathHash": pathHash,
                                       "stableURL": stableURLString(url)])
        logDiag("网易云真动态封面已定位", detail: "歌曲：\(track.name)（id \(songID)）\n视频主机：\(url.host ?? "未知")，内容标识：\(String(pathHash.prefix(8)))")
        // v3 keys: v2 cropped baked bars before framing;
        // v3 additionally feather-blends the
        // blurred-extension fill boundary, so v2 exports
        // of a barred source would keep their visible
        // seam line; fresh keys re-export every NetEase
        // cover once under the fixed framing.
        return specs.map { spec in
            VariantSource(
                spec: spec,
                cacheKey: "netease-dynamic-v3-\(songID)-\(pathHash)-\(spec.name)-\(lowResolution ? "lo" : "hi")",
                maxBytes: neteaseMaxBytes,
                remote: .netease(songID: songID, url: url),
                sourceLabel: "网易云官方动态封面",
                extensionFillAllowed: false,
                fallbackVID: nil,
                fallbackCacheKey: nil,
                fallbackLabel: nil)
        }
    }

    private static func qqSources(for track: Track,
                                  specs: [VariantSpec],
                                  lowResolution: Bool,
                                  songMidOverride: String? = nil,
                                  albumMidOverride: String? = nil,
                                  songIDOverride: Int? = nil) async -> [VariantSource] {
        let songMid = (songMidOverride ?? track.sourceMetadata["songmid"])?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !songMid.isEmpty else {
            logDiag("QQ 真动态封面无法查询", detail: "歌曲：\(track.name)\n曲目缺少 QQ songmid，锁屏用合成动态封面", warning: true)
            return []
        }
        let albumMid = (albumMidOverride ?? track.sourceMetadata["albumMid"])?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let knownAlbumMid = (albumMid?.isEmpty == false) ? albumMid : nil

        // v3 keys: v1 read a response shape the endpoint does not
        // send; v2 additionally wrote song-level negative caches
        // from album-unchecked lookups (an album-skipped query
        // recorded a definitive "no cover" it had not proven, and
        // refreshed the album entry that caused the skip, so the
        // pair could sustain each other indefinitely). Fresh keys
        // re-resolve every QQ track once under the fixed rules.
        let songNegativeKey = "dynamicCover.negative.qq.song.v3.\(songMid)"
        if isNegativeCached(songNegativeKey) {
            logger.info("QQ dynamic cover negative-cached song=\(songMid, privacy: .public)")
            logDiag("QQ 真动态封面负缓存命中", detail: "歌曲：\(track.name)\n此前已确认无真动态封面（7 天内不重复查询），锁屏用合成动态封面")
            return []
        }
        // Slot-miss verdicts (vs non-empty, cover slots 25/10
        // empty) expire in 24 hours, not 7 days (F6).
        if isTimestampCached(qqSlotMissKey(songMid), ttl: qqSlotMissTTL) {
            logDiag("QQ 真动态封面负缓存命中", detail: "歌曲：\(track.name)\n此前 vs 非空但 25/10 槽位为空（24 小时内不重复查询，F6），锁屏用合成动态封面")
            return []
        }
        // Earlier lookups that could not check both levels
        // spend the recording's daily inconclusive budget
        // (fix203) instead of negative-caching: the album
        // may still carry the cover, but a leg that stays
        // inconclusive stops re-querying after
        // `qqInconclusiveDailyLimit` attempts today.
        let attemptsToday = qqInconclusiveAttemptsToday(for: track)
        if attemptsToday >= qqInconclusiveDailyLimit {
            logQQInconclusiveBudgetHit(for: track, attempts: attemptsToday, entrance: "VID 查询")
            return []
        }
        // The album negative cache only skips the album request; a song
        // can still carry its own cover even when its album has none.
        let includeAlbum = knownAlbumMid.map {
            !isNegativeCached("dynamicCover.negative.qq.album.v3.\($0)")
                && !isTimestampCached(qqAlbumSlotMissKey($0), ttl: qqSlotMissTTL)
        } ?? true

        let vids: LXCatalogService.QQDynamicCoverVIDs
        do {
            // The numeric id handed to the F4 reverse lookup
            // must be the QQ id belonging to this songmid:
            // the track's own QQ id, or the text-matched
            // candidate's. Aggregate alternates pass 0 — a
            // foreign platform's id reverse-looked-up on QQ
            // could locate a different song's album and
            // publish its cover (P1-1). A numeric songmid
            // still reverse-looks-up via Int(songMid) inside
            // qqDynamicCoverVIDs, unaffected by the 0.
            vids = try await LXCatalogService.qqDynamicCoverVIDs(
                songMid: songMid, songID: songIDOverride ?? track.id,
                albumMid: knownAlbumMid,
                includeAlbum: includeAlbum)
        } catch is CancellationError {
            // A cancelled resolve (track skipped, upgrade
            // superseded) is not evidence about the cover:
            // no budget spent, no journal line.
            return []
        } catch {
            logger.info("QQ dynamic cover lookup failed song=\(songMid, privacy: .public) error=\(String(describing: error), privacy: .public)")
            let used = recordQQInconclusiveAttempt(for: track)
            logDiag("真动态封面查询失败（QQ）", detail: "歌曲：\(track.name)\n\(error.localizedDescription)\n已记今日未确证尝试 \(used)/\(qqInconclusiveDailyLimit)，预算内下次播放重试", warning: true)
            return []
        }

        // One published shape still serves both variants; the export
        // frames it to the other aspect (bar crop, then crop-fill or
        // blurred-extension fill — see materialize).
        let portraitVID = vids.portraitVID ?? vids.squareVID
        let squareVID = vids.squareVID ?? vids.portraitVID
        let effectiveAlbumMid = vids.albumMid ?? knownAlbumMid
        guard portraitVID != nil || squareVID != nil else {
            // Only a lookup that actually checked the album level
            // may record the 7-day verdict. An album-skipped lookup
            // proves nothing about album-level covers, so it spends
            // one inconclusive-budget attempt and — critically —
            // does not refresh the album entry that caused the skip.
            if vids.albumChecked && vids.songChecked {
                // vs carries VIDs but neither cover slot (25/10)
                // is among them: a weaker verdict than a truly
                // empty vs, so it expires in 24 hours (F6).
                let slotMiss = !vids.vsNonEmptyIndices.isEmpty
                if slotMiss {
                    setTimestampCache(qqSlotMissKey(songMid))
                } else {
                    setNegativeCache(songNegativeKey)
                }
                if let effectiveAlbumMid {
                    // Slot-miss verdicts expire the album entry
                    // in 24 h too: a 7-day album skip would
                    // keep hiding an album cover published
                    // later while the song level re-checks
                    // daily (P2).
                    if slotMiss {
                        setTimestampCache(qqAlbumSlotMissKey(effectiveAlbumMid))
                    } else {
                        setNegativeCache("dynamicCover.negative.qq.album.v3.\(effectiveAlbumMid)")
                    }
                }
                clearSourceDescriptor("dynamicCover.source.qq.v1.\(songMid)")
                logDiag("QQ 无真动态封面", detail: "歌曲：\(track.name)\n歌曲级 vs 共 \(vids.songVSCount) 条（非空下标 \(vids.vsNonEmptyIndices)），专辑级已查（专辑定位：\(vids.albumMidSource)），均无动态封面视频\n已记 \(slotMiss ? "24 小时负缓存（vs 非空但 25/10 槽位为空，F6）" : "7 天负缓存")，锁屏改用合成动态封面")
            } else {
                let used = recordQQInconclusiveAttempt(for: track)
                logDiag("QQ 真动态封面未确证", detail: "歌曲：\(track.name)\n歌曲级 vs 共 \(vids.songVSCount) 条（非空下标 \(vids.vsNonEmptyIndices)），歌曲级\(vids.songChecked ? "已查" : "未查（详情失败，F4）")、专辑级\(vids.albumChecked ? "已查" : "未查")，不能确证无封面\n只记今日未确证尝试 \(used)/\(qqInconclusiveDailyLimit)、不写负缓存，锁屏暂用回退封面，预算内补跑时重试", warning: true)
            }
            return []
        }
        clearNegativeCache(songNegativeKey)
        clearNegativeCache(qqSlotMissKey(songMid))
        if let effectiveAlbumMid {
            clearNegativeCache("dynamicCover.negative.qq.album.v3.\(effectiveAlbumMid)")
            clearNegativeCache(qqAlbumSlotMissKey(effectiveAlbumMid))
        }
        var descriptor: [String: Any] = [:]
        if let portrait = vids.portraitVID { descriptor["portrait"] = portrait }
        if let square = vids.squareVID { descriptor["square"] = square }
        if let effectiveAlbumMid { descriptor["albumMid"] = effectiveAlbumMid }
        storeSourceDescriptor("dynamicCover.source.qq.v1.\(songMid)", fields: descriptor)
        logDiag("QQ 真动态封面已定位", detail: "歌曲：\(track.name)\n竖版视频：\(vids.portraitSource ?? "无")，方版视频：\(vids.squareSource ?? "无")\nsongmid 来源：\(vids.songMidSource)，歌曲级 vs \(vids.songVSCount) 条（非空下标 \(vids.vsNonEmptyIndices)），专辑级\(vids.albumChecked ? "已查" : "未查")，专辑定位：\(vids.albumMidSource)")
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
    /// (its own shape's VID, then the other shape's).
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

    /// One variant's in-flight preparation state across the
    /// parallel phases.
    private struct VariantWork: Sendable {
        let source: VariantSource
        var attemptIndex = 0
        var prepared: (fileURL: URL, cacheKey: String, label: String, report: FramingReport?)?
        var lastFailure = "视频处理失败"
        var exhausted = false

        var attempt: VariantAttempt? {
            let list = attempts(for: source)
            return attemptIndex < list.count ? list[attemptIndex] : nil
        }
    }

    /// Prepares every variant with the independent stages running
    /// concurrently: cache validation, remote-URL resolution and
    /// downloads overlap across variants, and variants sharing one
    /// downloaded source are probed once and exported from a
    /// single decode (fan-out to both writers). A variant whose
    /// primary attempt fails falls to its fallback attempt in a
    /// second round of the same phases. Cache validity is always
    /// checked before any cooldown, so a valid file is never
    /// blocked by a cooldown recorded against it, and a cancelled
    /// attempt records no cooldown at all.
    private static func prepareVariants(sources: [VariantSource],
                                        trackName: String,
                                        fallbackPreview: UIImage,
                                        lowResolution: Bool,
                                        deadline: Date,
                                        highPriority: Bool) async -> (variants: [PreparedVariant], timingText: String) {
        let fm = FileManager.default
        let directory = cacheDirectory
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        var works = sources.map { VariantWork(source: $0) }
        var downloads: [URL: URL] = [:]
        var downloadMs = 0
        var materializeMs = 0
        var cacheHits = 0
        // fix202 stash bookkeeping: which works consumed
        // which stashed source file, and which stashes
        // proved bad (probe/source-invalid) so the end of
        // the round can keep only stashes whose export is
        // still owed.
        pruneSourceStash()
        var stashHits = 0
        var stashConsumers: [URL: Set<Int>] = [:]
        var stashBadSource: Set<URL> = []
        var temporaryLocals: [URL] = []

        var deadlineTripped = false
        // Two rounds: primary attempts, then fallback attempts for
        // variants still unprepared.
        for round in 0..<2 {
            guard !Task.isCancelled else { break }
            // fix191: deadline fuse between rounds and phases —
            // a tripped fuse keeps already-prepared variants
            // and stops opening new downloads/exports.
            if Date() >= deadline {
                deadlineTripped = true
                break
            }
            let active = works.indices.filter { works[$0].prepared == nil && !works[$0].exhausted }
            guard !active.isEmpty else { break }

            // Phase 1 — cache validity, all variants concurrently.
            // A valid file wins over any cooldown and clears it.
            let validity = await withTaskGroup(of: (Int, Bool).self, returning: [Int: Bool].self) { group in
                for index in active {
                    guard let attempt = works[index].attempt else { continue }
                    let fileURL = directory.appendingPathComponent("\(attempt.cacheKey).mp4")
                    let spec = works[index].source.spec
                    group.addTask { (index, await isValidRealVideo(at: fileURL, spec: spec)) }
                }
                var map: [Int: Bool] = [:]
                for await (index, valid) in group { map[index] = valid }
                return map
            }
            var needsDownload: [Int] = []
            for index in active {
                guard let attempt = works[index].attempt else {
                    works[index].exhausted = true
                    continue
                }
                let fileURL = directory.appendingPathComponent("\(attempt.cacheKey).mp4")
                if validity[index] == true {
                    try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: fileURL.path)
                    clearFailureCooldown(attempt.cacheKey)
                    logger.info("Real cover cache hit id=\(attempt.cacheKey, privacy: .public)")
                    works[index].prepared = (fileURL, attempt.cacheKey, attempt.label, nil)
                    cacheHits += 1
                    continue
                }
                try? fm.removeItem(at: fileURL)
                if let cooldown = failureCooldownRemaining(attempt.cacheKey) {
                    logger.info("Real cover materialize failure cooled down, skipping id=\(attempt.cacheKey, privacy: .public)")
                    works[index].lastFailure = "此前视频处理失败，冷却中（约 \(max(1, cooldown / 60)) 分钟后重试）"
                    works[index].attemptIndex += 1
                    if works[index].attempt == nil { works[index].exhausted = true }
                    continue
                }
                needsDownload.append(index)
            }
            guard !needsDownload.isEmpty, !Task.isCancelled else { continue }

            // Phase 2 — stashed sources first, then remote
            // candidates + downloads (fix202). A work whose
            // source file is already stashed (located and
            // downloaded by an earlier round whose export
            // timed out) skips candidate resolution and the
            // download entirely; fresh downloads move into
            // the stash so the next round can reuse them.
            // Distinct remotes download concurrently;
            // variants sharing one remote (a QQ shape
            // serving both) share the single download.
            let downloadStarted = Date()
            var localByWork: [Int: URL] = [:]
            var stashByWork: [Int: URL] = [:]
            var needsRemote: [Int] = []
            for index in needsDownload {
                guard let attempt = works[index].attempt else { continue }
                let stash = stashURL(for: attempt)
                if stashExists(stash) {
                    localByWork[index] = stash
                    stashByWork[index] = stash
                    stashConsumers[stash, default: []].insert(index)
                    stashHits += 1
                } else {
                    needsRemote.append(index)
                }
            }
            var remoteByWork: [Int: String] = [:]
            var candidatesByRemote: [String: (candidates: [URL], remote: VariantSource.Remote, maxBytes: Int64)] = [:]
            await withTaskGroup(of: (Int, String, [URL]).self) { group in
                for index in needsRemote {
                    guard let attempt = works[index].attempt else { continue }
                    let remote = attempt.remote
                    let maxBytes = works[index].source.maxBytes
                    let remoteKey = remoteIdentity(remote)
                    group.addTask {
                        (index, remoteKey, await remoteCandidates(for: remote, maxBytes: maxBytes))
                    }
                }
                for await (index, remoteKey, candidates) in group {
                    remoteByWork[index] = remoteKey
                    if candidatesByRemote[remoteKey] == nil, let attempt = works[index].attempt {
                        candidatesByRemote[remoteKey] = (candidates, attempt.remote, works[index].source.maxBytes)
                    }
                }
            }
            await withTaskGroup(of: (String, URL?).self) { group in
                for (remoteKey, entry) in candidatesByRemote {
                    if let first = entry.candidates.first, downloads[first] != nil { continue }
                    // fix223 B8: a remote inside its
                    // download-failure cooldown is
                    // not re-downloaded this round;
                    // its works fall through to the
                    // fallback attempt / fallback
                    // cover with the cooldown named.
                    if downloadCooldownRemaining(remoteKey: remoteKey) != nil { continue }
                    let candidates = entry.candidates
                    let remote = entry.remote
                    let maxBytes = entry.maxBytes
                    group.addTask {
                        (remoteKey, await downloadFirstAvailable(candidates: candidates,
                                                                 remote: remote,
                                                                 maxBytes: maxBytes))
                    }
                }
                for await (remoteKey, local) in group {
                    if let local, let first = candidatesByRemote[remoteKey]?.candidates.first {
                        downloads[first] = local
                        clearDownloadCooldown(remoteKey: remoteKey)
                    } else if local == nil,
                              let entry = candidatesByRemote[remoteKey],
                              !entry.candidates.isEmpty,
                              !Task.isCancelled {
                        // Every candidate failed
                        // (transport failure, non-2xx
                        // rejection, or the NetEase
                        // 403 refresh also failing):
                        // park the remote for ten
                        // minutes instead of letting
                        // each F1 round re-download.
                        // A cancelled round records
                        // nothing — being skipped by
                        // a track change is not a
                        // source defect.
                        setDownloadCooldown(remoteKey: remoteKey)
                        logger.info("Real cover download cooled down remote=\(remoteKey, privacy: .public)")
                    }
                }
            }
            for index in needsRemote {
                guard let remoteKey = remoteByWork[index],
                      let first = candidatesByRemote[remoteKey]?.candidates.first,
                      let downloaded = downloads[first],
                      let attempt = works[index].attempt else { continue }
                // Move the fresh download into the stash so
                // a later round re-exports without
                // re-downloading; a failed move keeps the
                // temporary file for this round only.
                let stash = stashURL(for: attempt)
                if downloaded == stash {
                    // A sibling work sharing this remote
                    // already stashed the download.
                    stashByWork[index] = stash
                    stashConsumers[stash, default: []].insert(index)
                } else if stashByWork[index] == nil {
                    try? fm.createDirectory(at: sourceStashDirectory,
                                            withIntermediateDirectories: true)
                    try? fm.removeItem(at: stash)
                    if (try? fm.moveItem(at: downloaded, to: stash)) != nil {
                        downloads[first] = stash
                        stashByWork[index] = stash
                        stashConsumers[stash, default: []].insert(index)
                    } else {
                        temporaryLocals.append(downloaded)
                    }
                }
                localByWork[index] = downloads[first]
            }
            downloadMs += Int(Date().timeIntervalSince(downloadStarted) * 1000)
            if Date() >= deadline {
                deadlineTripped = true
                break
            }

            // Phase 3 — materialize, grouped by source file:
            // one probe and one decode feed every variant built
            // from that file.
            let materializeStarted = Date()
            var groups: [URL: [Int]] = [:]
            for index in needsDownload {
                guard let local = localByWork[index] else {
                    if let remoteKey = remoteByWork[index],
                       let cooldown = downloadCooldownRemaining(remoteKey: remoteKey) {
                        works[index].lastFailure = "真封面下载此前失败，冷却中（约 \(max(1, cooldown / 60)) 分钟后重试）"
                    } else {
                        works[index].lastFailure = candidatesByRemote[remoteByWork[index] ?? ""]?.candidates.isEmpty == false
                            ? "下载未完成或超过大小上限" : "平台未返回可用视频地址"
                    }
                    works[index].attemptIndex += 1
                    if works[index].attempt == nil { works[index].exhausted = true }
                    continue
                }
                groups[local, default: []].append(index)
            }
            let outcomePairs = await withTaskGroup(of: [(Int, MaterializeOutcome)].self, returning: [(Int, MaterializeOutcome)].self) { group in
                for (local, indices) in groups {
                    // Jobs and indices stay in the same order so
                    // outcomes map back onto work items exactly.
                    var jobs: [(spec: VariantSpec, destination: URL, lowResolution: Bool, extensionFillAllowed: Bool)] = []
                    var jobIndices: [Int] = []
                    for index in indices {
                        guard let attempt = works[index].attempt else { continue }
                        jobs.append((works[index].source.spec,
                                     directory.appendingPathComponent("\(attempt.cacheKey).mp4"),
                                     lowResolution,
                                     works[index].source.extensionFillAllowed))
                        jobIndices.append(index)
                    }
                    group.addTask {
                        let grouped = await materializeGroup(localSource: local, jobs: jobs,
                                                             deadline: deadline, highPriority: highPriority)
                        return zip(jobIndices, jobs).map { index, job in
                            (index, grouped[job.spec.name] ?? MaterializeOutcome(report: nil, failure: .exportFailed))
                        }
                    }
                }
                var all: [(Int, MaterializeOutcome)] = []
                for await pairs in group { all.append(contentsOf: pairs) }
                return all
            }
            materializeMs += Int(Date().timeIntervalSince(materializeStarted) * 1000)

            for (index, outcome) in outcomePairs {
                guard let attempt = works[index].attempt else { continue }
                if let report = outcome.report {
                    clearFailureCooldown(attempt.cacheKey)
                    works[index].prepared = (directory.appendingPathComponent("\(attempt.cacheKey).mp4"),
                                             attempt.cacheKey, attempt.label, report)
                    continue
                }
                // Downloaded but unusable. A cancelled attempt is
                // not a source defect and records nothing; only a
                // deterministically invalid source cools down for
                // an hour — probe, export, copy and post-export
                // validation failures are transient and cool
                // down only briefly (F6).
                switch outcome.failure {
                case .fused:
                    // Our own budget fuse, not a source or export
                    // defect: no cooldown, next play retries.
                    BatteryUsageStore.shared.noteCoverCircuitBreak()
                    works[index].lastFailure = "封面处理超时熔断，下次播放重试"
                case .cancelled:
                    works[index].lastFailure = "处理被切歌取消"
                case .sourceInvalid:
                    setFailureCooldown(attempt.cacheKey, long: true)
                    // The stashed source itself is bad:
                    // drop it so no later round re-exports
                    // from it (fix202).
                    stashBadSource.insert(stashURL(for: attempt))
                    works[index].lastFailure = "源视频本身不合格，已冷却 1 小时"
                case .validationFailed:
                    // Post-export validation failure is an
                    // export-side defect, not a bad source:
                    // transient cooldown only (F6).
                    setFailureCooldown(attempt.cacheKey, long: false)
                    works[index].lastFailure = "视频已下载但导出校验未通过，已冷却 1 分钟"
                case .probeFailed:
                    setFailureCooldown(attempt.cacheKey, long: false)
                    // A source that cannot even be probed
                    // will fail the same way from the
                    // stash: drop it and let the next
                    // round re-download (fix202).
                    stashBadSource.insert(stashURL(for: attempt))
                    works[index].lastFailure = "视频已下载但转码未通过，已冷却 1 分钟"
                case .exportFailed, .copyFailed:
                    setFailureCooldown(attempt.cacheKey, long: false)
                    works[index].lastFailure = "视频已下载但转码未通过，已冷却 1 分钟"
                case nil:
                    works[index].lastFailure = "视频处理失败"
                }
                logger.info("Real cover materialize outcome id=\(attempt.cacheKey, privacy: .public) failure=\(String(describing: outcome.failure), privacy: .public)")
                works[index].attemptIndex += 1
                if works[index].attempt == nil { works[index].exhausted = true }
            }
            _ = round
        }

        // Phase 4 — previews concurrently, results in source order.
        var results: [PreparedVariant] = []
        let previewBox = PreviewBox(image: fallbackPreview)
        let previews = await withTaskGroup(of: (Int, PreviewBox?).self, returning: [Int: UIImage].self) { group in
            for (index, work) in works.enumerated() {
                guard let prepared = work.prepared else { continue }
                let fileURL = prepared.fileURL
                let spec = work.source.spec
                group.addTask {
                    let image = await previewImage(for: fileURL, spec: spec, fallback: previewBox.image)
                    return (index, image.map { PreviewBox(image: $0) })
                }
            }
            var map: [Int: UIImage] = [:]
            for await (index, box) in group {
                if let box { map[index] = box.image }
            }
            return map
        }
        for (index, work) in works.enumerated() {
            guard let prepared = work.prepared else {
                if !Task.isCancelled {
                    logDiag("真动态封面变体未生成", detail: "歌曲：\(trackName)（\(work.source.spec.name)）\n\(work.lastFailure)，锁屏该变体改用合成动态封面，下次播放重试", warning: true)
                }
                continue
            }
            guard let preview = previews[index] else { continue }
            logVariantPublished(trackName: trackName, spec: work.source.spec,
                                label: prepared.label, fileURL: prepared.fileURL,
                                report: prepared.report)
            results.append(PreparedVariant(
                infoKey: work.source.spec.infoKey, specName: work.source.spec.name,
                fileURL: prepared.fileURL,
                artworkID: prepared.cacheKey, preview: preview,
                sourceKey: sourceKey(for: work.source.remote)))
        }

        for local in temporaryLocals { try? fm.removeItem(at: local) }
        // Stash lifecycle (fix202): a stash survives only
        // while an export from it is still owed — delete it
        // when every consuming work prepared (the exported
        // variants are cached now) or the source proved
        // bad; keep it across fused/transient export
        // failures and cancellations so the next round
        // re-exports without re-downloading.
        for (stash, consumers) in stashConsumers {
            let allPrepared = consumers.allSatisfy { works[$0].prepared != nil }
            if allPrepared || stashBadSource.contains(stash) {
                try? fm.removeItem(at: stash)
            }
        }
        var timingText = "下载 \(downloadMs)ms，导出 \(materializeMs)ms，缓存命中 \(cacheHits)/\(works.count)"
        if stashHits > 0 {
            timingText += "，源文件复用 \(stashHits)（跳过下载）"
        }
        if deadlineTripped {
            BatteryUsageStore.shared.noteCoverCircuitBreak()
            timingText += "，解析超时熔断（已交付部分结果）"
        }
        return (results, timingText)
    }

    /// Platform key a variant source's real cover belongs to.
    private static func sourceKey(for remote: VariantSource.Remote) -> String {
        switch remote {
        case .netease: return "wy"
        case .qqVID: return "tx"
        }
    }

    /// Stable identity of a remote for download deduplication.
    private static func remoteIdentity(_ remote: VariantSource.Remote) -> String {
        switch remote {
        case .netease(_, let url): return "netease:\(stableURLString(url))"
        case .qqVID(let vid): return "qq:\(vid)"
        }
    }

    /// Downloadable URL candidates for one attempt's remote,
    /// best-first. QQ VIDs resolve only here, on a cache miss, so
    /// cache hits cost no extra request.
    private static func remoteCandidates(for remote: VariantSource.Remote, maxBytes: Int64) async -> [URL] {
        switch remote {
        case .netease(_, let url):
            return [url]
        case .qqVID(let vid):
            do {
                return try await LXCatalogService.qqDynamicCoverURLs(vid: vid, maxBytes: maxBytes)
            } catch {
                logger.info("QQ dynamic cover URL lookup failed vid=\(vid, privacy: .public) error=\(String(describing: error), privacy: .public)")
                return []
            }
        }
    }

    /// Downloads the first candidate that succeeds. A NetEase
    /// 403 means the signed URL expired between resolution
    /// and download: re-resolve it once and try again. QQ
    /// candidates already carry alternate tiers and
    /// addresses, so a refused candidate just moves to the
    /// next one.
    private static func downloadFirstAvailable(candidates: [URL],
                                               remote: VariantSource.Remote,
                                               maxBytes: Int64) async -> URL? {
        for candidate in candidates {
            guard !Task.isCancelled else { return nil }
            let outcome = await download(candidate, maxBytes: maxBytes)
            if let local = outcome.url { return local }
            if outcome.statusCode == 403, case .netease(let songID, _) = remote {
                if let refreshed = try? await LXCatalogService.neteaseDynamicCoverURL(songID: songID),
                   refreshed != candidate {
                    logger.info("NetEase dynamic cover URL refreshed after 403 song=\(songID)")
                    let retry = await download(refreshed, maxBytes: maxBytes)
                    if let local = retry.url { return local }
                }
            }
        }
        return nil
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

    /// Downloads one candidate video. The HTTP status rides along
    /// so callers can tell an expired signature (403, worth one
    /// re-resolve) from other failures, and so the log can name
    /// the status instead of a generic download failure.
    private static func download(_ url: URL, maxBytes: Int64) async -> (url: URL?, statusCode: Int?) {
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148",
                         forHTTPHeaderField: "User-Agent")
        do {
            let (temporaryURL, response) = try await downloadSession.download(for: request)
            let fm = FileManager.default
            let status = (response as? HTTPURLResponse)?.statusCode
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode) else {
                try? fm.removeItem(at: temporaryURL)
                logger.info("Real cover download rejected status=\(status ?? 0) host=\(url.host ?? "?", privacy: .public)")
                return (nil, status)
            }
            if http.expectedContentLength > maxBytes {
                try? fm.removeItem(at: temporaryURL)
                logger.info("Real cover download over size cap expected=\(http.expectedContentLength) cap=\(maxBytes)")
                return (nil, status)
            }
            let size = Int64((try? temporaryURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            guard size > 0, size <= maxBytes else {
                try? fm.removeItem(at: temporaryURL)
                logger.info("Real cover download rejected size=\(size) cap=\(maxBytes)")
                return (nil, status)
            }
            let destination = fm.temporaryDirectory
                .appendingPathComponent("dynamic-cover-\(UUID().uuidString).mp4")
            try fm.moveItem(at: temporaryURL, to: destination)
            return (destination, status)
        } catch {
            logger.info("Real cover download failed error=\(String(describing: error), privacy: .public)")
            return (nil, nil)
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
    /// Why a materialize attempt failed, so cooldown policy and
    /// diagnostics can tell a deterministic bad source apart from
    /// a transient failure or a track-change cancellation.
    enum MaterializeFailure: Sendable {
        /// The per-track cover budget fuse stopped the work:
        /// neither a source defect nor an export defect, so
        /// no failure cooldown is recorded (fix193).
        case fused
        case cancelled
        case probeFailed
        case copyFailed
        case exportFailed
        /// The source itself is deterministically unusable
        /// (probe succeeded but the content rect is empty):
        /// the only failure that earns the 1-hour cooldown.
        case sourceInvalid
        /// Post-export validation failed: an export-side
        /// defect, not proof the source is bad — transient
        /// 10-minute cooldown only (F6).
        case validationFailed
    }

    private struct MaterializeOutcome: Sendable {
        let report: FramingReport?
        let failure: MaterializeFailure?
    }

    /// Materializes every variant built from one downloaded source:
    /// the probe and bar detection run once, direct-reuse variants
    /// copy, and the rest export from a single decode fanned out
    /// to one writer per variant. Outcomes come back keyed by
    /// spec name.
    /// fix191: one export pipeline at a time. Concurrent
    /// materializeGroup runs (two identities × two shapes,
    /// plus prefetch overlapping delivery) each held probe
    /// frames, bar-detection buffers and export readers;
    /// the 177 delivery sample peaked at 991.8MB. Exports
    /// now serialize through this gate — downloads stay
    /// concurrent, only the decode/export stage queues —
    /// so peak resident buffers are one pipeline's worth.
    /// fix193: the gate now also serializes synthetic renders
    /// (previously a separate flight system, so a render and
    /// an export could stack their CPU peaks), and delivery
    /// work queues ahead of prefetch work — a next-track
    /// prefetch must yield the single cover pipeline to the
    /// track actually playing. Held work is never preempted;
    /// every holder is deadline-bounded.
    private actor CoverWorkGate {
        static let shared = CoverWorkGate()
        private var busy = false
        private var waiters: [(id: UUID, highPriority: Bool, continuation: CheckedContinuation<Bool, Never>)] = []
        private var cancelledIDs: Set<UUID> = []

        /// Returns true when the gate is held; false when the
        /// waiting task was cancelled first (the caller then
        /// skips the export instead of queueing forever —
        /// a plain continuation wait would hang the parent
        /// task group on cancellation).
        func acquire(highPriority: Bool = true) async -> Bool {
            if Task.isCancelled { return false }
            if !busy {
                busy = true
                return true
            }
            let id = UUID()
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if highPriority, let index = waiters.firstIndex(where: { !$0.highPriority }) {
                        waiters.insert((id, highPriority, continuation), at: index)
                    } else {
                        waiters.append((id, highPriority, continuation))
                    }
                }
            } onCancel: {
                Task { await self.cancelWaiter(id) }
            }
        }

        private func cancelWaiter(_ id: UUID) {
            if let index = waiters.firstIndex(where: { $0.id == id }) {
                let waiter = waiters.remove(at: index)
                waiter.continuation.resume(returning: false)
            } else {
                cancelledIDs.insert(id)
            }
        }

        func release() {
            while let next = waiters.first {
                waiters.removeFirst()
                if cancelledIDs.remove(next.id) != nil {
                    next.continuation.resume(returning: false)
                    continue
                }
                next.continuation.resume(returning: true)
                return
            }
            busy = false
        }
    }

    private static func materializeGroup(localSource: URL,
                                         jobs: [(spec: VariantSpec, destination: URL, lowResolution: Bool, extensionFillAllowed: Bool)],
                                         deadline: Date, highPriority: Bool) async -> [String: MaterializeOutcome] {
        guard await CoverWorkGate.shared.acquire(highPriority: highPriority) else {
            return Dictionary(uniqueKeysWithValues: jobs.map {
                ($0.spec.name, MaterializeOutcome(report: nil, failure: .cancelled))
            })
        }
        // Time spent queued behind another cover pipeline
        // counts against this track's budget (fix193).
        guard Date() < deadline else {
            await CoverWorkGate.shared.release()
            return Dictionary(uniqueKeysWithValues: jobs.map {
                ($0.spec.name, MaterializeOutcome(report: nil, failure: .fused))
            })
        }
        let outcomes = await materializeGroupLocked(localSource: localSource, jobs: jobs, deadline: deadline)
        await CoverWorkGate.shared.release()
        return outcomes
    }

    private static func materializeGroupLocked(localSource: URL,
                                               jobs: [(spec: VariantSpec, destination: URL, lowResolution: Bool, extensionFillAllowed: Bool)],
                                               deadline: Date) async -> [String: MaterializeOutcome] {
        guard let probe = await probe(localSource) else {
            let failure: MaterializeFailure = Task.isCancelled ? .cancelled : .probeFailed
            return Dictionary(uniqueKeysWithValues: jobs.map { ($0.spec.name, MaterializeOutcome(report: nil, failure: failure)) })
        }
        let bars = await detectBars(url: localSource, duration: probe.duration)
        let contentRect = bars.contentRect
        let contentSize = CGSize(width: probe.displaySize.width * contentRect.width,
                                 height: probe.displaySize.height * contentRect.height)
        guard contentSize.width > 0, contentSize.height > 0 else {
            return Dictionary(uniqueKeysWithValues: jobs.map { ($0.spec.name, MaterializeOutcome(report: nil, failure: .sourceInvalid)) })
        }
        let contentAspect = contentSize.width / contentSize.height

        var outcomes: [String: MaterializeOutcome] = [:]
        var modes: [String: FramingMode] = [:]
        var exportJobs: [(spec: VariantSpec, destination: URL, lowResolution: Bool, mode: FramingMode)] = []
        for job in jobs {
            let targetAspect = job.spec.size.width / job.spec.size.height
            // Direct reuse additionally requires a silent source:
            // the export paths drop audio, a copied file would
            // keep it. A barred source never reuses — its bars are
            // exactly what must not reach the lock screen.
            let canReuse = !bars.hasBars
                && abs(contentAspect - targetAspect) < 0.001
                && probe.frameRate <= 60
                && probe.duration <= maxDurationSeconds
                && probe.isH264
                && !probe.hasAudio
            if canReuse {
                let fm = FileManager.default
                let temporary = temporaryURL(for: job.destination)
                do {
                    try fm.copyItem(at: localSource, to: temporary)
                    try publish(temporary: temporary, to: job.destination)
                    modes[job.spec.name] = .directReuse
                } catch {
                    try? fm.removeItem(at: temporary)
                    outcomes[job.spec.name] = MaterializeOutcome(report: nil, failure: .copyFailed)
                }
            } else {
                // Aspect-fill crop loss: the fraction of the
                // content the crop would cut away on one axis.
                // Past ~18% the subject's edges (ears, cover text)
                // go with it, so extension fill takes over where
                // allowed.
                let cropLoss = 1 - min(contentAspect, targetAspect) / max(contentAspect, targetAspect)
                let planned: FramingMode = (cropLoss > 0.18 && (job.extensionFillAllowed || bars.hasBars))
                    ? .extensionFill : .cropFill
                exportJobs.append((job.spec, job.destination, job.lowResolution, planned))
            }
        }

        if !exportJobs.isEmpty {
            if Date() >= deadline {
                // Probe/bar detection consumed the budget; the
                // direct-reuse copies above already landed,
                // exports fuse instead of starting (fix193).
                for job in exportJobs {
                    outcomes[job.spec.name] = MaterializeOutcome(report: nil, failure: .fused)
                }
            } else {
                let exported = await exportGroup(localSource: localSource, probe: probe,
                                                 jobs: exportJobs, contentRect: contentRect,
                                                 deadline: deadline)
                for job in exportJobs {
                    if let mode = exported[job.spec.name] {
                        modes[job.spec.name] = mode
                    } else {
                        outcomes[job.spec.name] = MaterializeOutcome(
                            report: nil, failure: Task.isCancelled ? .cancelled : (Date() >= deadline ? .fused : .exportFailed))
                    }
                }
            }
        }

        for job in jobs where outcomes[job.spec.name] == nil {
            guard let mode = modes[job.spec.name] else {
                outcomes[job.spec.name] = MaterializeOutcome(report: nil, failure: .exportFailed)
                continue
            }
            if await isValidRealVideo(at: job.destination, spec: job.spec) {
                outcomes[job.spec.name] = MaterializeOutcome(
                    report: FramingReport(sourceSize: probe.displaySize, bars: bars,
                                          contentSize: contentSize, mode: mode),
                    failure: nil)
            } else {
                outcomes[job.spec.name] = MaterializeOutcome(
                    report: nil, failure: Task.isCancelled ? .cancelled : .validationFailed)
            }
        }
        return outcomes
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
    /// Framed export for a group of variants sharing one source.
    /// Upright sources export through one reader decode fanned
    /// out to a writer per variant; any variant that path rejects
    /// (and every rotated source) falls back to the composition
    /// export individually. Returns the framing mode actually
    /// used per spec name.
    private static func exportGroup(localSource: URL, probe: Probe,
                                    jobs: [(spec: VariantSpec, destination: URL, lowResolution: Bool, mode: FramingMode)],
                                    contentRect: CGRect, deadline: Date) async -> [String: FramingMode] {
        var modes: [String: FramingMode] = [:]
        var remaining = jobs
        if probe.transform.isIdentity {
            let succeeded = await exportWithReaderWriter(localSource: localSource, probe: probe,
                                                         outputs: jobs, contentRect: contentRect,
                                                         deadline: deadline)
            remaining = []
            for job in jobs {
                if succeeded.contains(job.spec.name) {
                    modes[job.spec.name] = job.mode
                } else {
                    remaining.append(job)
                }
            }
        }
        for job in remaining {
            // A fused reader export must not fall through into
            // a fresh composition export past the budget.
            guard !Task.isCancelled, Date() < deadline else { break }
            let composed = await exportWithComposition(localSource: localSource, probe: probe,
                                                       to: job.destination, spec: job.spec,
                                                       contentRect: contentRect, deadline: deadline)
            if composed { modes[job.spec.name] = .cropFill }
        }
        return modes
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
    /// One writer pipeline in the fan-out export.
    private final class FanOutWriter {
        let spec: VariantSpec
        let destination: URL
        let temporary: URL
        let mode: FramingMode
        let width: Int
        let height: Int
        let writer: AVAssetWriter
        let input: AVAssetWriterInput
        let adaptor: AVAssetWriterInputPixelBufferAdaptor
        var sessionStarted = false
        var writtenFrames = 0
        var lastEndTime = CMTime.zero
        var failed = false

        init?(spec: VariantSpec, destination: URL, temporary: URL,
              mode: FramingMode, lowResolution: Bool, targetFPS: Int32) {
            self.spec = spec
            self.destination = destination
            self.temporary = temporary
            self.mode = mode
            let width = Int(spec.size.width)
            let height = Int(spec.size.height)
            self.width = width
            self.height = height
            guard let writer = try? AVAssetWriter(outputURL: temporary, fileType: .mp4) else {
                return nil
            }
            self.writer = writer
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: lowResolution ? 1_200_000 : 3_000_000,
                    AVVideoExpectedSourceFrameRateKey: targetFPS,
                ],
            ])
            self.input = input
            // Frames arrive already framed to the variant size (see
            // framedFrame), so the writer consumes pooled pixel
            // buffers exactly like the synthetic renderer does.
            self.adaptor = AVAssetWriterInputPixelBufferAdaptor(
                assetWriterInput: input,
                sourcePixelBufferAttributes: [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                    kCVPixelBufferWidthKey as String: width,
                    kCVPixelBufferHeightKey as String: height,
                ])
            guard writer.canAdd(input) else { return nil }
            writer.add(input)
        }

        func fail() {
            failed = true
            if writer.status == .writing { writer.cancelWriting() }
            try? FileManager.default.removeItem(at: temporary)
        }
    }

    /// Decodes the source once and fans each kept frame out to
    /// every variant writer, framing per variant on the CPU.
    /// Returns the spec names whose files were published. A
    /// writer that stalls or rejects a frame fails alone; the
    /// remaining variants keep exporting from the same decode.
    private static func exportWithReaderWriter(localSource: URL, probe: Probe,
                                               outputs: [(spec: VariantSpec, destination: URL, lowResolution: Bool, mode: FramingMode)],
                                               contentRect: CGRect, deadline: Date) async -> Set<String> {
        let asset = AVURLAsset(url: localSource)
        guard let tracks = try? await asset.loadTracks(withMediaType: .video),
              let sourceTrack = tracks.first else {
            return []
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
            return []
        }
        reader.timeRange = timeRange
        // Pixel format only. Size and scaling keys belong to the
        // writer side; handing them to the reader throws
        // NSInvalidArgumentException at init, which Swift error
        // handling cannot catch.
        let output = AVAssetReaderTrackOutput(track: sourceTrack, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        guard reader.canAdd(output) else { return [] }
        reader.add(output)

        var writers: [FanOutWriter] = []
        for job in outputs {
            if let writer = FanOutWriter(spec: job.spec, destination: job.destination,
                                         temporary: temporaryURL(for: job.destination),
                                         mode: job.mode, lowResolution: job.lowResolution,
                                         targetFPS: targetFPS) {
                writers.append(writer)
            }
        }
        guard !writers.isEmpty, reader.startReading() else {
            for writer in writers { writer.fail() }
            return []
        }
        for writer in writers where !writer.writer.startWriting() {
            writer.fail()
        }
        writers.removeAll { $0.failed }
        guard !writers.isEmpty else {
            reader.cancelReading()
            return []
        }

        var started = false
        var firstPTS = CMTime.zero
        var lastKeptSeconds = -Double.greatestFiniteMagnitude
        var pumpedFrames = 0
        while reader.status == .reading, writers.contains(where: { !$0.failed }) {
            guard !Task.isCancelled else {
                reader.cancelReading()
                for writer in writers { writer.fail() }
                return []
            }
            // fix193: in-pump wall-clock fuse. The deadline used
            // to be checked only between rounds, so one export
            // could decode/encode far past the track budget.
            pumpedFrames += 1
            if pumpedFrames % 30 == 0, Date() >= deadline {
                logger.info("Real cover export fused at frame \(pumpedFrames) (cover budget)")
                reader.cancelReading()
                for writer in writers { writer.fail() }
                return []
            }
            guard let sample = output.copyNextSampleBuffer() else { break }
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            let ptsSeconds = pts.seconds
            guard ptsSeconds.isFinite else { continue }
            if started, ptsSeconds - lastKeptSeconds < frameInterval - 0.001 { continue }
            guard let imageBuffer = CMSampleBufferGetImageBuffer(sample) else { continue }
            // Frame the sample for every live writer first; the
            // session timeline anchors on the first frame that
            // converts for at least one writer, so a skipped first
            // frame cannot leave a gap at time zero.
            // fix193: per-frame autoreleasepool — the framing
            // pass allocates CoreGraphics/vImage temporaries per
            // writer per frame; without a pool inside this tight
            // loop they accumulate to GB scale before the task's
            // pool drains (the 1548.7MB delivery peak).
            let framed: [(FanOutWriter, CVPixelBuffer)] = autoreleasepool {
                var framed: [(FanOutWriter, CVPixelBuffer)] = []
                for writer in writers where !writer.failed {
                    guard let pool = writer.adaptor.pixelBufferPool,
                          let scaled = Self.framedFrame(from: imageBuffer, targetWidth: writer.width,
                                                        targetHeight: writer.height, pool: pool,
                                                        contentRect: contentRect,
                                                        mode: writer.mode) else { continue }
                    framed.append((writer, scaled))
                }
                return framed
            }
            guard !framed.isEmpty else { continue }
            if !started {
                firstPTS = pts
                for writer in writers where !writer.failed {
                    writer.writer.startSession(atSourceTime: .zero)
                    writer.sessionStarted = true
                }
                started = true
            }
            let rebasedPTS = pts - firstPTS
            let sampleDuration = CMSampleBufferGetDuration(sample)
            var appendedAny = false
            for (writer, scaled) in framed {
                // Stall timeout aligned with renderSyntheticVideo:
                // an encoder that stops accepting data without
                // erroring must not spin here until the track
                // changes. A stalled writer fails alone.
                let waitStarted = Date()
                var stalled = false
                while !writer.input.isReadyForMoreMediaData {
                    if Task.isCancelled {
                        reader.cancelReading()
                        for item in writers { item.fail() }
                        return []
                    }
                    guard writer.writer.status == .writing,
                          Date().timeIntervalSince(waitStarted) < 2 else {
                        stalled = true
                        break
                    }
                    try? await Task.sleep(nanoseconds: 4_000_000)
                }
                if stalled || !writer.adaptor.append(scaled, withPresentationTime: rebasedPTS) {
                    writer.fail()
                    continue
                }
                writer.writtenFrames += 1
                writer.lastEndTime = sampleDuration.isNumeric ? rebasedPTS + sampleDuration : rebasedPTS
                appendedAny = true
            }
            if appendedAny { lastKeptSeconds = ptsSeconds }
        }

        var succeeded: Set<String> = []
        let readerCompleted = reader.status == .completed
        for writer in writers {
            guard !writer.failed, started, writer.writtenFrames > 0,
                  readerCompleted, writer.writer.status == .writing,
                  !Task.isCancelled else {
                writer.fail()
                continue
            }
            writer.input.markAsFinished()
            writer.writer.endSession(atSourceTime: writer.lastEndTime)
            await writer.writer.finishWriting()
            guard writer.writer.status == .completed, !Task.isCancelled else {
                writer.fail()
                continue
            }
            do {
                try publish(temporary: writer.temporary, to: writer.destination)
                succeeded.insert(writer.spec.name)
                logger.info("Real cover reader export done variant=\(writer.spec.name, privacy: .public) frames=\(writer.writtenFrames) fps=\(targetFPS)")
            } catch {
                writer.fail()
            }
        }
        return succeeded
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
                                              contentRect: CGRect, deadline: Date) async -> Bool {
        guard Date() < deadline else { return false }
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
        // fix193: wall-clock fuse for the composition export —
        // AVAssetExportSession has no deadline of its own, so
        // a sleeper cancels it when the track budget ends.
        let fuse = Task {
            let remaining = deadline.timeIntervalSinceNow
            if remaining > 0 {
                try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
            }
            if !Task.isCancelled { box.session.cancelExport() }
        }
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
        fuse.cancel()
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
        // fix191: previews render at half spec size. The
        // preview is a first-frame poster (the delivered
        // video carries the motion; the static lock-screen
        // artwork is fed separately at full size), and the
        // full-size decode + renderer pair per variant was
        // part of the 991.8MB delivery peak. Half size
        // quarters each preview buffer.
        let previewSize = CGSize(width: spec.size.width / 2,
                                 height: spec.size.height / 2)
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: fileURL))
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        generator.maximumSize = previewSize
        if let cgImage = try? await generator.image(at: .zero).image {
            return aspectFilled(cgImage: cgImage, size: previewSize)
        }
        // A reused source whose first frame sits slightly after zero
        // can miss the exact-time request; the nearest early frame is
        // still the cover's opening frame.
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)
        if let cgImage = try? await generator.image(at: .zero).image {
            return aspectFilled(cgImage: cgImage, size: previewSize)
        }
        guard let cgImage = fallback.cgImage else { return fallback }
        return aspectFilled(cgImage: cgImage, size: previewSize)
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

    /// fix193: why a synthetic render ended. The retry policy
    /// keys off this: a validation rejection is deterministic
    /// (re-rendering the same frames rejects again — the 178
    /// log burned 406–1001s doing exactly that), a fuse means
    /// the budget is spent, and only a transient writer
    /// failure earns one retry while budget remains.
    private enum SyntheticRenderOutcome: Sendable {
        case published(URL)
        case validationRejected(String)
        case fused
        case cacheMiss
        case cancelled
        case transientFailure
    }

    /// Renders the static cover into seamless zoom/drift loops, one
    /// per variant. The preview image renders frame 0's exact
    /// transform (zoom `firstFrameZoom`, drift 0) through the same
    /// bitmap format the encoder consumes, so the system's
    /// preview-to-video crossfade has no visible jump.
    private static func syntheticArtworks(for image: UIImage, key: String,
                                          specs: [VariantSpec],
                                          lowResolution: Bool,
                                          serializeVariants: Bool = false,
                                          background: Bool, highPriority: Bool,
                                          deadline: Date) async -> [String: MPMediaItemAnimatedArtwork] {
        guard !specs.isEmpty, !Task.isCancelled, let cgImage = uprightCGImage(image) else { return [:] }
        // 内容指纹（fix173 能耗）：原实现每次调用对整张
        // 1500px 封面做 PNG 编码再哈希（数十 ms + 数 MB
        // 瞬态），交付/预取/升级每曲付三次。改为 32×32
        // 缩略像素哈希 + 原始尺寸，指纹语义不变（同图
        // 同指纹、占位图与真图可区分）；指纹算法变更
        // 使旧合成缓存一次性失效重渲染（可再生缓存，
        // 旧文件由 96MB LRU 回收）。
        let contentID = contentFingerprint(of: cgImage)
        // The loop is a pure function of the image content, size
        // and resolution tier — keying by content alone lets
        // every track of the same album reuse one render instead
        // of re-encoding 144 frames per track in the background.
        let resourceID = "\(syntheticRenderVersion)-\(contentID)-\(lowResolution ? "lo" : "hi")"
        guard !Task.isCancelled else { return [:] }
        // fix193: one pre-scaled bitmap per variant (see
        // prescaleSource) feeds both the render and the
        // first-frame preview, so their framing stays matched.
        let renderSources: [String: RenderSource] = Dictionary(uniqueKeysWithValues: specs.map {
            ($0.name, RenderSource(image: prescaleSource(cgImage, size: $0.size)))
        })
        // Render the requested variants concurrently; a variant
        // whose lease comes back nil gets one retry only for a
        // transient failure with budget left, because a missing
        // shape (above all 3x4) keeps the lock screen out of the
        // immersive presentation — but a validation rejection
        // or a spent budget must not re-render (fix193). In the
        // background no render starts at all: cache hits only.
        // Renders serialize through CoverWorkGate either way.
        var leases: [String: VideoLease] = [:]
        var outcomes: [String: SyntheticRenderOutcome] = [:]
        let attempt: @Sendable (VariantSpec) async -> (VideoLease?, SyntheticRenderOutcome) = { spec in
            guard let source = renderSources[spec.name] else { return (nil, .transientFailure) }
            let renderDeadline = min(deadline, Date().addingTimeInterval(background ? 8 : 20))
            return await cache.syntheticVideo(
                source: source,
                size: spec.size, identifier: "\(resourceID)-\(spec.name)",
                lowResolution: lowResolution, deadline: renderDeadline,
                cacheOnly: background, highPriority: highPriority)
        }
        if serializeVariants {
            for spec in specs {
                guard !Task.isCancelled, Date() < deadline else { break }
                let (lease, outcome) = await attempt(spec)
                outcomes[spec.name] = outcome
                if let lease { leases[spec.name] = lease }
            }
        } else {
            await withTaskGroup(of: (String, VideoLease?, SyntheticRenderOutcome).self) { group in
                for spec in specs {
                    group.addTask {
                        let (lease, outcome) = await attempt(spec)
                        return (spec.name, lease, outcome)
                    }
                }
                for await (name, lease, outcome) in group {
                    outcomes[name] = outcome
                    if let lease { leases[name] = lease }
                }
            }
        }
        for spec in specs where leases[spec.name] == nil {
            guard !Task.isCancelled else { break }
            switch outcomes[spec.name] {
            case .validationRejected(let reason):
                logDiag("合成动态封面校验拒绝", detail: "变体 \(spec.name)：\(reason)，确定性失败不重试，锁屏该变体落静态封面", warning: true)
                continue
            case .cacheMiss:
                logger.info("Synthetic background cache miss variant=\(spec.name, privacy: .public), static cover stands")
                continue
            case .cancelled:
                break
            case .fused where Date() >= deadline:
                BatteryUsageStore.shared.noteCoverCircuitBreak()
                logDiag("合成动态封面超时熔断", detail: "变体 \(spec.name) 超出墙钟预算，落静态封面", warning: true)
                continue
            default:
                break
            }
            // Transient failure, or a joined prefetch flight
            // that fused on its own earlier deadline while this
            // delivery still has budget: one retry on this
            // call's deadline.
            guard Date() < deadline else {
                BatteryUsageStore.shared.noteCoverCircuitBreak()
                logDiag("合成动态封面超时熔断", detail: "变体 \(spec.name) 重试前预算已耗尽，落静态封面", warning: true)
                continue
            }
            let (lease, outcome) = await attempt(spec)
            if let lease {
                leases[spec.name] = lease
            } else if case .validationRejected(let reason) = outcome {
                logDiag("合成动态封面校验拒绝", detail: "变体 \(spec.name)：\(reason)，确定性失败不重试，锁屏该变体落静态封面", warning: true)
            } else if case .fused = outcome {
                BatteryUsageStore.shared.noteCoverCircuitBreak()
                logDiag("合成动态封面超时熔断", detail: "变体 \(spec.name) 超出墙钟预算，落静态封面", warning: true)
            } else {
                logDiag("合成动态封面变体未生成", detail: "变体 \(spec.name) 渲染重试后仍失败，锁屏该变体无动态呈现", warning: true)
            }
        }
        guard !Task.isCancelled else { return [:] }
        var result: [String: MPMediaItemAnimatedArtwork] = [:]
        for spec in specs {
            guard let lease = leases[spec.name] else { continue }
            let identifier = "\(resourceID)-\(spec.name)"
            // Box the preview: the handlers are @Sendable and
            // UIImage's Sendable conformance is SDK-dependent.
            let preview = PreviewBox(image: firstFramePreview(renderSources[spec.name]?.image ?? cgImage, size: spec.size))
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

    /// fix193: pre-scales the source once per variant to the
    /// largest bitmap drawFrame will sample (aspect-fill at
    /// max zoom), so 144 frames resample from a near-target
    /// bitmap instead of the full-size cover. drawFrame
    /// derives its fill factor from the image's own
    /// dimensions, so a uniformly scaled source produces
    /// identical geometry; a source already at or below the
    /// needed size is returned untouched (never upscaled).
    private static func prescaleSource(_ cgImage: CGImage, size: CGSize) -> CGImage {
        let maxZoom = firstFrameZoom + 0.14
        let fill = max(size.width / CGFloat(cgImage.width), size.height / CGFloat(cgImage.height))
        let scale = fill * maxZoom
        guard scale < 0.999 else { return cgImage }
        let width = max(1, Int((CGFloat(cgImage.width) * scale).rounded()))
        let height = max(1, Int((CGFloat(cgImage.height) * scale).rounded()))
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return cgImage }
        context.interpolationQuality = .high
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage() ?? cgImage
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

    /// 合成视频校验备忘（fix173 能耗）：同一缓存文件
    /// 在交付/预取/升级路径被反复校验，原实现每次都
    /// 新建 AVURLAsset 并加载 duration/tracks。按
    /// (路径, 文件大小, 修改时间) 备忘校验结果，文件
    /// 未变时直接返回；备忘上限 64 条，超限整表清空。
    /// fix193: validation carries its rejection reason so a
    /// deterministic rejection is logged with the measured
    /// values instead of silently re-rendering. Duration
    /// tolerance widened from ±0.1s to [5.5, 6.5]s: a writer
    /// finishing at 5.9x s was rejected and the whole
    /// 144-frame encode ran again for nothing.
    private struct SyntheticValidation: Sendable {
        let valid: Bool
        let reason: String
    }

    private final class SyntheticValidationMemo: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String: (size: Int64, modified: Date, valid: Bool, reason: String)] = [:]

        func value(for path: String, size: Int64, modified: Date) -> SyntheticValidation? {
            lock.lock()
            defer { lock.unlock() }
            guard let entry = entries[path], entry.size == size,
                  entry.modified == modified else { return nil }
            return SyntheticValidation(valid: entry.valid, reason: entry.reason)
        }

        func store(_ validation: SyntheticValidation, for path: String, size: Int64, modified: Date) {
            lock.lock()
            defer { lock.unlock() }
            if entries.count > 64 { entries.removeAll() }
            entries[path] = (size, modified, validation.valid, validation.reason)
        }
    }

    private static let syntheticValidationMemo = SyntheticValidationMemo()

    private static func validSyntheticVideo(at url: URL, size: CGSize) async -> SyntheticValidation {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let fileSize = Int64(values?.fileSize ?? -1)
        let modified = values?.contentModificationDate ?? .distantPast
        if fileSize >= 0,
           let memoized = syntheticValidationMemo.value(for: url.path, size: fileSize, modified: modified) {
            return memoized
        }
        let result: SyntheticValidation
        do {
            let asset = AVURLAsset(url: url)
            if try await asset.load(.isPlayable) {
                let duration = try await asset.load(.duration)
                let tracks = try await asset.loadTracks(withMediaType: .video)
                if let track = tracks.first {
                    let naturalSize = try await track.load(.naturalSize)
                    if !duration.seconds.isFinite || duration.seconds < 5.5 || duration.seconds > 6.5 {
                        result = SyntheticValidation(valid: false,
                            reason: "时长 \(String(format: "%.2f", duration.seconds))s 不在 [5.5, 6.5]s")
                    } else if naturalSize != size {
                        result = SyntheticValidation(valid: false,
                            reason: "naturalSize \(Int(naturalSize.width))x\(Int(naturalSize.height)) ≠ 期望 \(Int(size.width))x\(Int(size.height))")
                    } else {
                        result = SyntheticValidation(valid: true, reason: "校验通过")
                    }
                } else {
                    result = SyntheticValidation(valid: false, reason: "无视频轨")
                }
            } else {
                result = SyntheticValidation(valid: false, reason: "isPlayable=false")
            }
        } catch {
            result = SyntheticValidation(valid: false, reason: "加载失败：\(error.localizedDescription)")
        }
        if fileSize >= 0 {
            syntheticValidationMemo.store(result, for: url.path, size: fileSize, modified: modified)
        }
        return result
    }

    /// Renders one 6 s / 24 fps loop. Only a completed, validated
    /// video is published (same-volume move), so a cancelled render
    /// never leaves a truncated file in the cache.
    /// fix193: the encode runs inside CoverWorkGate (one cover
    /// CPU pipeline at a time across exports and renders) and
    /// against a wall-clock deadline checked every 8 frames;
    /// time queued on the gate counts against the budget.
    private static func renderSyntheticVideo(source: RenderSource, size: CGSize, identifier: String,
                                             lowResolution: Bool, deadline: Date,
                                             highPriority: Bool) async -> SyntheticRenderOutcome {
        let fm = FileManager.default
        let url = cacheDirectory.appendingPathComponent("\(identifier).mp4")
        if fm.fileExists(atPath: url.path) {
            let validation = await validSyntheticVideo(at: url, size: size)
            if validation.valid {
                logger.info("Synthetic cache hit id=\(identifier, privacy: .public)")
                return Task.isCancelled ? .cancelled : .published(url)
            }
            // An invalid cached file falls through to a fresh
            // render; publish replaces it atomically.
        }
        guard !Task.isCancelled else { return .cancelled }
        guard Date() < deadline else { return .fused }
        guard await CoverWorkGate.shared.acquire(highPriority: highPriority) else { return .cancelled }
        let outcome = await encodeSyntheticVideo(source: source, size: size, identifier: identifier,
                                                 lowResolution: lowResolution, deadline: deadline,
                                                 destination: url)
        await CoverWorkGate.shared.release()
        return outcome
    }

    private static func encodeSyntheticVideo(source: RenderSource, size: CGSize, identifier: String,
                                             lowResolution: Bool, deadline: Date,
                                             destination url: URL) async -> SyntheticRenderOutcome {
        let fm = FileManager.default
        EnergyDiagnostics.shared.noteSyntheticRender()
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
            guard writer.canAdd(input) else { return .transientFailure }
            writer.add(input)
            guard writer.startWriting() else { return .transientFailure }
            writer.startSession(atSourceTime: .zero)
            let fps: Int32 = 24
            let frames = 144
            let cgImage = source.image
            var writtenFrames = 0
            for index in 0..<frames {
                // fix193: wall-clock fuse every 8 frames — the
                // 178 log's 1001s render had no fuse at all.
                if index % 8 == 0, Date() >= deadline {
                    logger.info("Synthetic render fused id=\(identifier, privacy: .public) frame=\(index)")
                    return .fused
                }
                let waitingSince = ProcessInfo.processInfo.systemUptime
                while !input.isReadyForMoreMediaData {
                    guard !Task.isCancelled, writer.status == .writing,
                          ProcessInfo.processInfo.systemUptime - waitingSince < 2 else {
                        return Task.isCancelled ? .cancelled : .transientFailure
                    }
                    try await Task.sleep(nanoseconds: 4_000_000)
                }
                guard !Task.isCancelled, writer.status == .writing,
                      let pool = adaptor.pixelBufferPool else {
                    return Task.isCancelled ? .cancelled : .transientFailure
                }
                var buffer: CVPixelBuffer?
                guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess,
                      let buffer else { return .transientFailure }
                guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { return .transientFailure }
                // Per-frame pool (fix170 memory): 144 frames of
                // CG temporaries otherwise accumulate until the
                // detached task's pool drains at render end.
                let drewFrame: Bool = autoreleasepool {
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
                }
                guard drewFrame, adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: fps)) else { return .transientFailure }
                writtenFrames += 1
            }
            guard writtenFrames == frames, !Task.isCancelled else {
                return Task.isCancelled ? .cancelled : .transientFailure
            }
            input.markAsFinished()
            writer.endSession(atSourceTime: CMTime(value: CMTimeValue(frames), timescale: fps))
            await writer.finishWriting()
            guard writer.status == .completed, !Task.isCancelled else {
                return Task.isCancelled ? .cancelled : .transientFailure
            }
            let validation = await validSyntheticVideo(at: temporaryURL, size: size)
            guard !Task.isCancelled else { return .cancelled }
            guard validation.valid else {
                logger.error("Synthetic render rejected id=\(identifier, privacy: .public) reason=\(validation.reason, privacy: .public)")
                return .validationRejected(validation.reason)
            }
            try publish(temporary: temporaryURL, to: url)
            completed = true
            return .published(url)
        } catch {
            logger.error("Synthetic render failed id=\(identifier, privacy: .public) error=\(String(describing: error), privacy: .public)")
            return .transientFailure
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

    /// 封面内容指纹（fix173）：32×32 缩略像素哈希 +
    /// 原始尺寸。缩略绘制失败时退化为尺寸串（同尺寸
    /// 不同图会撞指纹，但绘制失败极罕见且后果只是
    /// 合成循环复用错图一首，下一曲内容不同即自愈；
    /// 为避免静默错图，失败时拼入当前时间使指纹
    /// 唯一、强制重渲染）。
    private static func contentFingerprint(of cgImage: CGImage) -> String {
        let side = 32
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let drawn: Bool = pixels.withUnsafeMutableBytes { raw in
            guard let context = CGContext(
                data: raw.baseAddress, width: side, height: side,
                bitsPerComponent: 8, bytesPerRow: side * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.interpolationQuality = .low
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard drawn else {
            return sha256Hex(Data("\(cgImage.width)x\(cgImage.height)-\(Date().timeIntervalSince1970)".utf8))
        }
        var data = Data(pixels)
        data.append(Data("\(cgImage.width)x\(cgImage.height)".utf8))
        return sha256Hex(data)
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
        guard let stamp = timestampValue(key) else { return false }
        if Date().timeIntervalSince1970 - stamp < ttl { return true }
        clearNegativeCache(key)
        return false
    }

    /// Bounded timestamp store read: a memory lookup
    /// (legacy per-song keys were bulk-migrated at load).
    /// Returns nil when absent — including before the
    /// first load lands, where a miss simply re-resolves.
    private static func timestampValue(_ key: String) -> Double? {
        ensureStoresLoaded()
        storeLock.lock()
        defer { storeLock.unlock() }
        return timestampMemory[key]
    }

    private static func pruneTimestampStore(_ store: inout [String: Double]) {
        // Every timestamp TTL here is ≤ 7 days; older
        // entries can never hit again.
        let now = Date().timeIntervalSince1970
        store = store.filter { now - $0.value < sourceCacheTTL }
        if store.count > boundedStoreCap {
            let oldest = store.sorted { $0.value < $1.value }
            for entry in oldest.prefix(store.count - boundedStoreCap) {
                store[entry.key] = nil
            }
        }
    }

    private static func setNegativeCache(_ key: String) {
        setTimestampCache(key)
    }

    private static func setTimestampCache(_ key: String) {
        ensureStoresLoaded()
        storeLock.lock()
        timestampMemory[key] = Date().timeIntervalSince1970
        timestampTombstones.remove(key)
        pruneTimestampStore(&timestampMemory)
        legacyKeysToDelete.insert(key)
        schedulePersistLocked()
        storeLock.unlock()
    }

    private static func clearNegativeCache(_ key: String) {
        ensureStoresLoaded()
        storeLock.lock()
        timestampMemory[key] = nil
        if !storesLoaded { timestampTombstones.insert(key) }
        legacyKeysToDelete.insert(key)
        schedulePersistLocked()
        storeLock.unlock()
    }

    // MARK: - Materialize-failure cooldown

    /// Deterministic validation failures cool down for an hour
    /// under `dynamicCover.fail.`; transient probe/export/copy
    /// failures cool down for ten minutes under
    /// `dynamicCover.failShort.`. Two key families keep the TTLs
    /// independent without storing durations.
    private static func failureCooldownKey(_ cacheKey: String) -> String {
        "dynamicCover.fail.\(cacheKey)"
    }

    private static func transientCooldownKey(_ cacheKey: String) -> String {
        "dynamicCover.failShort.\(cacheKey)"
    }

    /// Seconds until this attempt may retry, or nil when it is not
    /// cooled down. Callers check cache validity first: a valid
    /// file is never blocked by a cooldown.
    private static func failureCooldownRemaining(_ cacheKey: String) -> Int? {
        let now = Date().timeIntervalSince1970
        if let longStamp = timestampValue(failureCooldownKey(cacheKey)),
           now - longStamp < materializeFailTTL {
            return Int(materializeFailTTL - (now - longStamp))
        }
        if let shortStamp = timestampValue(transientCooldownKey(cacheKey)),
           now - shortStamp < materializeTransientTTL {
            return Int(materializeTransientTTL - (now - shortStamp))
        }
        return nil
    }

    private static func setFailureCooldown(_ cacheKey: String, long: Bool) {
        setTimestampCache(long ? failureCooldownKey(cacheKey) : transientCooldownKey(cacheKey))
    }

    private static func clearFailureCooldown(_ cacheKey: String) {
        clearNegativeCache(failureCooldownKey(cacheKey))
        clearNegativeCache(transientCooldownKey(cacheKey))
    }

    // MARK: - Download-failure cooldown (fix223 B8)

    /// Cooldown key for one remote's download
    /// failures, hashed from the remote identity
    /// (stable NetEase URL / QQ VID) so the key
    /// stays bounded-store friendly.
    private static func downloadCooldownKey(remoteKey: String) -> String {
        "dynamicCover.downloadFail.v1.\(sha256Hex(Data(remoteKey.utf8)))"
    }

    /// Seconds until this remote may download
    /// again, or nil when it is not cooled down.
    private static func downloadCooldownRemaining(remoteKey: String) -> Int? {
        guard let stamp = timestampValue(downloadCooldownKey(remoteKey: remoteKey))
        else { return nil }
        let elapsed = Date().timeIntervalSince1970 - stamp
        guard elapsed < downloadFailureCooldownTTL else { return nil }
        return Int(downloadFailureCooldownTTL - elapsed)
    }

    private static func setDownloadCooldown(remoteKey: String) {
        setTimestampCache(downloadCooldownKey(remoteKey: remoteKey))
    }

    private static func clearDownloadCooldown(remoteKey: String) {
        clearNegativeCache(downloadCooldownKey(remoteKey: remoteKey))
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
            let task: Task<SyntheticRenderOutcome, Never>
            var waiters: Set<UUID>
        }
        private var flights: [String: Flight] = [:]
        private var retained: [URL: Int] = [:]

        func syntheticVideo(source: RenderSource, size: CGSize, identifier: String,
                            lowResolution: Bool, deadline: Date,
                            cacheOnly: Bool, highPriority: Bool) async -> (lease: VideoLease?, outcome: SyntheticRenderOutcome) {
            guard !Task.isCancelled else { return (nil, .cancelled) }
            // fix193: a background delivery never starts a
            // render — it leases a validated cache file or
            // misses. Joining a render already in flight is
            // free and still allowed.
            if cacheOnly, flights[identifier] == nil {
                let url = cacheDirectory.appendingPathComponent("\(identifier).mp4")
                if FileManager.default.fileExists(atPath: url.path) {
                    let validation = await validSyntheticVideo(at: url, size: size)
                    if validation.valid {
                        retained[url, default: 0] += 1
                        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
                        trim(keeping: 16, maxBytes: maxCacheBytes)
                        return (VideoLease(url: url), .published(url))
                    }
                }
                return (nil, .cacheMiss)
            }
            let waiter = UUID()
            let flight: Flight
            if var existing = flights[identifier] {
                if existing.task.isCancelled {
                    _ = await existing.task.value
                    if flights[identifier]?.id == existing.id { flights[identifier] = nil }
                    return await syntheticVideo(source: source, size: size, identifier: identifier,
                                                lowResolution: lowResolution, deadline: deadline,
                                                cacheOnly: cacheOnly, highPriority: highPriority)
                }
                existing.waiters.insert(waiter)
                flights[identifier] = existing
                flight = existing
                logger.info("Render joined id=\(identifier, privacy: .public)")
            } else {
                let task = Task.detached(priority: .utility) {
                    await renderSyntheticVideo(source: source, size: size, identifier: identifier,
                                               lowResolution: lowResolution, deadline: deadline,
                                               highPriority: highPriority)
                }
                flight = Flight(id: UUID(), task: task, waiters: [waiter])
                flights[identifier] = flight
            }
            let outcome = await withTaskCancellationHandler {
                await flight.task.value
            } onCancel: {
                Task { await self.cancel(identifier: identifier, flightID: flight.id, waiter: waiter) }
            }
            guard var current = flights[identifier], current.id == flight.id,
                  current.waiters.remove(waiter) != nil else { return (nil, .cancelled) }
            if current.waiters.isEmpty { flights[identifier] = nil }
            else { flights[identifier] = current }
            guard !Task.isCancelled else { return (nil, .cancelled) }
            guard case .published(let url) = outcome else { return (nil, outcome) }
            retained[url, default: 0] += 1
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
            trim(keeping: 16, maxBytes: maxCacheBytes)
            return (VideoLease(url: url), outcome)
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

        /// Keeps the newest unretained files within per-class
        /// count quotas and a total byte budget, evicting
        /// least-recently-used first. Real provider covers
        /// (`netease-dynamic-` / `qq-dynamic-` files) and synthetic
        /// loops have separate quotas so neither class can evict
        /// the other into a rebuild; when the byte budget binds,
        /// synthetic files (cheap to re-render) go before real
        /// ones (a network round trip to rebuild). Files held by
        /// a live lease or an in-flight render are never deleted,
        /// but their bytes still count against the budget so the
        /// directory stays bounded. `keep == 0` clears everything
        /// evictable.
        private func trim(keeping keep: Int, maxBytes: Int64) {
            let fm = FileManager.default
            guard let files = try? fm.contentsOfDirectory(at: cacheDirectory,
                                                          includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]) else { return }
            // Temporary files belong to their renderer and are removed by its defer.
            // A killed process never runs that defer, so orphaned
            // temporaries used to accumulate forever (fix199):
            // sweep any whose render is not in flight and that
            // are older than an hour (renders finish in
            // seconds); a full clear takes every non-in-flight
            // temporary. Temporary names are
            // "<identifier>-<UUID>.tmp.mp4".
            let tmpCutoff = Date().addingTimeInterval(-3600)
            for file in files where file.lastPathComponent.hasSuffix(".tmp.mp4") {
                let stem = String(file.lastPathComponent.dropLast(".tmp.mp4".count))
                let identifier = stem.count > 37 ? String(stem.dropLast(37)) : stem
                guard flights[identifier] == nil else { continue }
                let modified = (try? file.resourceValues(
                    forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                if keep == 0 || modified < tmpCutoff {
                    try? fm.removeItem(at: file)
                }
            }
            let finished = files.filter {
                $0.pathExtension == "mp4" && !$0.lastPathComponent.hasSuffix(".tmp.mp4")
            }
            func size(of url: URL) -> Int64 {
                Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            }
            func isReal(_ url: URL) -> Bool {
                let name = url.lastPathComponent
                return name.hasPrefix("netease-dynamic-") || name.hasPrefix("qq-dynamic-")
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
            // First pass: per-class count quotas, newest first.
            var keptReal = 0
            var keptSynthetic = 0
            var survivors: [URL] = []
            for file in eligible {
                if keep == 0 {
                    try? fm.removeItem(at: file)
                    continue
                }
                if isReal(file) {
                    if keptReal < maxRealCacheFiles { keptReal += 1; survivors.append(file) }
                    else { try? fm.removeItem(at: file) }
                } else {
                    if keptSynthetic < maxSyntheticCacheFiles { keptSynthetic += 1; survivors.append(file) }
                    else { try? fm.removeItem(at: file) }
                }
            }
            // Second pass: byte budget, synthetic oldest first.
            var survivorBytes = totalBytes + survivors.reduce(Int64(0)) { $0 + size(of: $1) }
            if survivorBytes > maxBytes {
                let evictionOrder = survivors.sorted { a, b in
                    let aReal = isReal(a), bReal = isReal(b)
                    if aReal != bReal { return !aReal }
                    let aDate = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    let bDate = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    return aDate < bDate
                }
                for file in evictionOrder {
                    guard survivorBytes > maxBytes else { break }
                    survivorBytes -= size(of: file)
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
                category: "动态封面", message: message, detail: detail, runCategory: .background)
        }
    }
}
#endif

import Foundation
import MediaPlayer
import Observation
#if os(iOS)
import UIKit
#endif

/// System Now Playing integration: media keys, Control Center, lock-screen metadata.
@MainActor
final class NowPlayingManager {
    static let shared = NowPlayingManager()

    private weak var player: PlayerService?
    private var artworkTask: Task<Void, Never>?
    private var info: [String: Any] = [:]
    private var baseAlbumTitle = ""
    private var baseTitle = ""
    private var baseArtist = ""
    private var currentLyric = ""
    private var currentTrack: Track?
    /// The full-size cover of the current track, kept so the immersive switch can apply without a download.
    private var fullImage: UIImage?
    private var fullImageKey: String?
    /// 锁屏喂图像素档：系统卡片展开态在 Pro Max 上约
    /// 1320px 宽，取平台可得最高清（网易云 param=1500、
    /// QQ R800 档、ImageCache 1536 解码档）。切歌时取
    /// 一次并走 ImageCache 高档缓存，不逐帧处理。
    private static let lockScreenArtworkPixelSize = 1500

    private var artworkGeneration = UUID()
    /// Dynamic-cover generation deferred by a background cache
    /// miss; completed on the foreground return.
    private var pendingDynamicArtwork: (track: Track, image: UIImage, generation: UUID)?
    /// Bounded background real-cover upgrade (F1/F2): after a
    /// background delivery that fell back to synthetic fill,
    /// one utility-priority re-resolve ~25 s later swaps the
    /// real cover in atomically. Cancelled by any track or
    /// generation change.
    private var backgroundUpgradeTask: Task<Void, Never>?
    /// Pending next-track cover prefetch (fix202): held
    /// back 2 s after each scheduling so an AutoMix
    /// reorder landing inside the window replaces the
    /// target before any cover work starts, instead of
    /// paying a full prefetch for a track that will not
    /// play next.
    private var prefetchDebounceTask: Task<Void, Never>?

    /// Foreground return: generate the dynamic cover a background
    /// handoff had to defer. No-op when nothing is pending, the
    /// track moved on, or a newer artwork generation superseded it.
    func resumePendingDynamicArtwork() {
        // The foreground re-apply supersedes any scheduled
        // background upgrade for the same generation.
        backgroundUpgradeTask?.cancel()
        backgroundUpgradeTask = nil
        guard let pending = pendingDynamicArtwork else { return }
        pendingDynamicArtwork = nil
        guard pending.generation == artworkGeneration,
              currentTrack?.playbackKey == pending.track.playbackKey else { return }
        Task { [weak self] in
            await self?.applyAnimatedArtwork(
                image: pending.image, track: pending.track,
                generation: pending.generation)
        }
    }
    /// Signature of the artwork delivery currently live in `info`
    /// (track + cover switches). A same-track metadata rewrite
    /// whose signature still matches keeps the delivered cover
    /// instead of tearing it down and re-resolving.
    private var deliveredArtworkSignature: String?
    /// Last published animated-key presence, so the key-state log
    /// fires on changes only, not on every progress publish.
    private var lastPublishedKeySignature = ""

    private func artworkSignature(for track: Track) -> String {
        let settings = SettingsManager.shared
        return "\(track.playbackKey)|dyn:\(settings.lockScreenAnimatedArtworkAutoPlay)|lo:\(settings.lockScreenAnimatedArtworkLowResolution)|imm:\(settings.lockScreenImmersiveArtwork)"
    }

    private init() {
        // 锁屏红心与星星同口径：官方喜欢索引优先，本地镜像兜底。
        // #139：两 Store 为 @Observable，旧 combineLatest sink 改
        // withObservationTracking 续订；init 先刷一次等价旧
        // combineLatest 的首发（两发布者订阅即发当前值）。
        refreshLikeState()
        observeFavorites()
        observePlatformSwitch()
    }

    private func observeFavorites() {
        withObservationTracking {
            _ = FavoritesStore.shared.tracks
            _ = CloudFavoriteStore.shared.keys
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.refreshLikeState()
                self.observeFavorites()
            }
        }
    }

    /// 切平台刷新收藏态（第 5 项补充）：收藏判定按当前
    /// 平台取数（播放页星星已随 d8f2af1 修），但切平台
    /// 本身不改收藏存储，observeFavorites 不触发，锁屏/
    /// 控制中心/灵动岛 likeCommand 的 isActive 与小组件
    /// 星星会停在旧平台口径。故单独追踪
    /// homeRecommendationMode/Platform：任一变化即按新
    /// 平台重算 isActive，并经 PlayerService 重发 Live
    /// Activity 与小组件状态（publish 内重算 isFavorite，
    /// 签名含收藏态、变化即硬 flush + reload；两平台
    /// 收藏态相同则签名守卫吞掉、不多刷）。切平台连写
    /// mode + platform 两步：首步消费追踪并排 Task，
    /// 次步同轮完成，Task 执行时读到的已是终态，只
    /// 重发一次。player 为 attach 注入的弱引用，未
    /// attach 时无当前曲系统面、只刷 likeCommand。
    private func observePlatformSwitch() {
        withObservationTracking {
            _ = SettingsManager.shared.homeRecommendationMode
            _ = SettingsManager.shared.homeRecommendationPlatform
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.refreshLikeState()
                #if os(iOS)
                self.player?.refreshSystemLyricSurfaces()
                #endif
                self.observePlatformSwitch()
            }
        }
    }

    /// 当前歌曲的收藏态：与星星/行内红心共用统一判定
    /// （本地意图优先，其次官方镜像/本地收藏）。
    private func likedState(for track: Track) -> Bool {
        TrackFavoriteAction.isLiked(track)
    }

    func attach(to player: PlayerService) {
        self.player = player
        // Warm the dynamic-cover stores on their background
        // queue now, so the synchronous cover predicates on
        // the first track change read memory, not defaults.
        DynamicCoverResolver.prewarmStores()
        let center = MPRemoteCommandCenter.shared()

        center.skipForwardCommand.isEnabled = false
        center.skipBackwardCommand.isEnabled = false
        center.playCommand.addTarget { [weak player] _ in
            guard let player, player.resumeLastPlayback() else {
                return .noActionableNowPlayingItem
            }
            return .success
        }
        center.pauseCommand.addTarget { [weak player] _ in
            guard let player, player.hasCurrentTrack else { return .noActionableNowPlayingItem }
            if player.isPlaying { player.togglePlayPause() }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak player] _ in
            guard let player else { return .noActionableNowPlayingItem }
            if !player.hasCurrentTrack {
                return player.resumeLastPlayback() ? .success : .noActionableNowPlayingItem
            }
            player.togglePlayPause()
            return .success
        }
        center.nextTrackCommand.addTarget { [weak player] _ in
            player?.next()
            return .success
        }
        center.previousTrackCommand.addTarget { [weak player] _ in
            player?.previous()
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak player] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            player?.seek(to: event.positionTime)
            return .success
        }

        center.likeCommand.localizedTitle = "收藏"
        center.likeCommand.addTarget { [weak self] event in
            guard AppSettings.shared.systemFavoriteCommandEnabled,
                  let self, let track = self.currentTrack,
                  let event = event as? MPFeedbackCommandEvent else { return .noActionableNowPlayingItem }
            // MPFeedbackCommandEvent reports whether this request negates the like.
            let target = !event.isNegative
            guard self.likedState(for: track) != target else { return .success }
            // 与星星共用本地优先链路：本地立即生效，官方
            // 同步失败进待同步队列。
            TrackFavoriteAction.setLiked(track, liked: target)
            refreshLikeState()
            return .success
        }
        refreshLikeState()
    }

    /// Reflects the current track's hearted state on the like command.
    func refreshLikeState() {
        let command = MPRemoteCommandCenter.shared().likeCommand
        let enabled = AppSettings.shared.systemFavoriteCommandEnabled
        command.isEnabled = enabled && currentTrack != nil
        command.isActive = enabled ? (currentTrack.map { likedState(for: $0) } ?? false) : false
    }

    func updateMetadata(for track: Track, duration: TimeInterval) {
        // Same-track calls are duration corrections mid-playback:
        // the publish below must keep the real position, not reset
        // the anchor to 0. A genuinely new track starts at 0.
        let sameTrack = currentTrack?.playbackKey == track.playbackKey
        currentTrack = track
        baseAlbumTitle = track.album.name
        baseTitle = track.name
        baseArtist = track.artistNames
        currentLyric = ""
        // A same-track rewrite (duration correction, quality-switch
        // replay, cold-start restore) must not tear down the cover
        // already delivered for this track: carry the static and
        // animated artwork keys over into the rebuilt dictionary,
        // and skip re-resolution entirely when the delivery
        // signature still matches. Rebuilding without them used to
        // strip the dynamic cover and gamble on a re-resolve.
        var preservedArtwork: [String: Any] = [:]
        if sameTrack {
            if let artwork = info[MPMediaItemPropertyArtwork] {
                preservedArtwork[MPMediaItemPropertyArtwork] = artwork
            }
            if #available(iOS 26.0, *) {
                for key in MPNowPlayingInfoCenter.supportedAnimatedArtworkKeys {
                    if let artwork = info[key] { preservedArtwork[key] = artwork }
                }
            }
        } else {
            deliveredArtworkSignature = nil
        }
        info = [
            MPMediaItemPropertyTitle: track.name,
            MPMediaItemPropertyArtist: track.artistNames,
            MPMediaItemPropertyAlbumTitle: track.album.name,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: 0.0,
            MPNowPlayingInfoPropertyPlaybackRate: 1.0,
            // Declare the session as audio so system surfaces treat it as a
            // complete now-playing app (best-effort hardening for #36/#40).
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        for (key, value) in preservedArtwork { info[key] = value }
        applyTitleArtist()
        // 不再对新曲写 elapsed=0：锚点取播放器实时位置
        // （续播时为恢复点、解析中速率 0 不外推），seek
        // 落地后由 reanchor 以引擎落点纠正。此前写 0 让
        // 系统在解析窗口内从 0 外推，锁屏进度与声音脱节。
        publishNowPlayingInfo()
        // fix205：切歌即更新封面淘汰豁免登记（同曲重写
        // 不走 refreshArtworkMode 时下一首也可能已变）。
        refreshProtectedCoverURLs()
        // Restoring metadata must not pretend that a terminated/paused app is
        // already playing. This keeps Apple's default Play affordance visible
        // and lets the next remote Play command resume the saved track.
        MPNowPlayingInfoCenter.default().playbackState = player?.isPlaying == true ? .playing : .paused
        refreshLikeState()

        // Same track, same cover switches, animated keys still
        // live: the delivered cover is already correct — keep it
        // and do not re-resolve. Anything else re-runs the normal
        // artwork pipeline.
        let coverAlreadyDelivered = sameTrack
            && deliveredArtworkSignature == artworkSignature(for: track)
            && info[MPMediaItemPropertyArtwork] != nil
        if !coverAlreadyDelivered {
            refreshArtworkMode()
        }
    }

    /// Rebuilds the artwork object without resetting playback position or
    /// lyric metadata. iOS uses the artwork's bounds and resolution when the
    /// Lock Screen player is expanded, so this is also the live setting hook.
    /// The switch was flipped: re-apply right now from the cached full-size cover (static cover first, the
    /// animated one follows as soon as it is rendered; turning it off clears the animation immediately).
    /// 静态面恒喂全尺寸高清图：沉浸与否只由 animated
    /// 键决定（动态开→动态沉浸，动态关+沉浸开→静态
    /// 沉浸，两关→系统原生卡片），静态图尺寸不参与
    /// 布局判定；原生卡片展开态同样按大图渲染，此前
    /// 两关时降到 256 喂图正是原生卡片封面糊的根因。
    func applyImmersiveSettingNow() {
        guard let track = currentTrack else { return }
        guard let image = fullImage, fullImageKey == track.playbackKey else {
            refreshArtworkMode()
            return
        }
        artworkTask?.cancel()
        backgroundUpgradeTask?.cancel()
        backgroundUpgradeTask = nil
        artworkGeneration = UUID()
        let generation = artworkGeneration
        deliveredArtworkSignature = nil
        info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: Self.artworkBoundsSize(for: image)) { _ in image }
        // Clear the animated keys synchronously on every flip, in
        // both directions: off→on must not keep republishing the
        // frozen static-immersive frame as if it were the dynamic
        // cover, and on→off must not keep a stale loop alive while
        // the async re-apply is in flight. The full-size static
        // face above is already published, so clearing never
        // leaves the lock screen blank.
        if #available(iOS 26.0, *) {
            for key in MPNowPlayingInfoCenter.supportedAnimatedArtworkKeys { info[key] = nil }
        }
        publishNowPlayingInfo()
        artworkTask = Task { [weak self] in
            await self?.applyAnimatedArtwork(image: image, track: track, generation: generation)
        }
    }

    /// boundsSize 用原图实际像素尺寸（解码图 scale 恒
    /// 为 1 时与 image.size 等价，scale 变化时仍报真
    /// 分辨率），系统据此判定封面清晰度档位。
    private static func artworkBoundsSize(for image: UIImage) -> CGSize {
        if let cgImage = image.cgImage, cgImage.width > 0, cgImage.height > 0 {
            return CGSize(width: CGFloat(cgImage.width), height: CGFloat(cgImage.height))
        }
        return image.size
    }

    /// 封面获取专用超时（fix205）：图片 CDN 慢响应时
    /// 不等 URLSession 默认 60 秒，8 秒未达即降级小档
    /// 或磁盘小图（先行发布已保证锁屏不空白）。
    private static let artworkFetchTimeout: TimeInterval = 8
    /// 高清档获取失败后的降级档位（fix205）。
    private static let artworkDowngradePixelSize = 600

    /// Video covers (16:9) are center-cropped so the system
    /// player shows a square cover.
    private static func squareCropped(_ loaded: UIImage) -> UIImage {
        let w = loaded.size.width, h = loaded.size.height
        guard w > 0, h > 0, abs(w - h) / max(w, h) > 0.03, let cg = loaded.cgImage else { return loaded }
        let s = loaded.scale
        let side = min(w, h) * s
        let rect = CGRect(x: (w * s - side) / 2, y: (h * s - side) / 2, width: side, height: side)
        guard let cropped = cg.cropping(to: rect) else { return loaded }
        return UIImage(cgImage: cropped, scale: s, orientation: loaded.imageOrientation)
    }

    /// 静态封面先行发布（fix205）：切歌瞬间先把已有
    /// 的图（同曲全尺寸图/内存任意档/磁盘小图）写进
    /// Now Playing 并发布，锁屏与灵动岛同帧有封面；
    /// 高清档获取完成后由 refreshArtworkMode 原子替换。
    /// 先行图不写 fullImage、不动交付签名，动态/沉浸
    /// 面仍以高清档为源；埋点计数口径不变（封面获取
    /// 完成行只在高清档落定后记一次）。
    private func publishStandInArtwork(_ image: UIImage, track: Track, source: String, started: Date) {
        let cropped = Self.squareCropped(image)
        info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(
            boundsSize: Self.artworkBoundsSize(for: cropped)) { _ in cropped }
        publishNowPlayingInfo()
        DiagnosticLogStore.shared.append(
            level: .info, category: "动态封面",
            message: "静态封面先行发布",
            detail: "歌曲：\(track.name)\n来源：\(source)\n先行耗时：\(String(format: "%.0f", Date().timeIntervalSince(started) * 1000))ms",
            runCategory: .background)
    }

    /// 登记当前曲与下一首的封面为淘汰豁免（fix205）：
    /// 数据缓存 LRU 淘汰与图片层修剪不删这两首的
    /// 封面文件，切歌时封面仍在本地。
    private func refreshProtectedCoverURLs() {
        var urls: [URL] = []
        // picUrl 为字符串：高清档 URL 与原串 URL 都登记，
        // 归一键与旧键两种文件名形态一并覆盖。
        for pic in [currentTrack?.album.picUrl, player?.naturalNextTrack?.album.picUrl] {
            guard let pic else { continue }
            if let resized = pic.resizedImageURL(Self.lockScreenArtworkPixelSize) { urls.append(resized) }
            if let raw = URL(string: pic) { urls.append(raw) }
        }
        ImageCache.shared.setProtectedCoverURLs(urls)
    }

    func refreshArtworkMode() {
        guard let track = currentTrack else { return }
        artworkTask?.cancel()
        backgroundUpgradeTask?.cancel()
        backgroundUpgradeTask = nil
        artworkGeneration = UUID()
        let generation = artworkGeneration
        refreshProtectedCoverURLs()
        // 恒取高清档：静态面与动态/沉浸面共用同一份全
        // 尺寸图，开关翻转不重下，系统原生卡片也不再
        // 喂小图（见 lockScreenArtworkPixelSize）。
        let artworkSize = Self.lockScreenArtworkPixelSize
        let imageStarted = Date()
        // fix205 先行发布（同步段）：同曲全尺寸图优先，
        // 其次内存任意档变体——切歌同帧锁屏即有封面，
        // 不等高清档网络获取（此前整段阻塞，慢响应时
        // 无封面窗口实测达 65.7 秒）。
        let standInPublished: Bool = {
            if let fullImage, fullImageKey == track.playbackKey {
                publishStandInArtwork(fullImage, track: track, source: "同曲全尺寸图", started: imageStarted)
                return true
            }
            if let picURL = track.album.picUrl?.resizedImageURL(artworkSize),
               let variant = ImageCache.shared.cachedImageVariant(for: picURL) {
                publishStandInArtwork(variant, track: track, source: "内存变体", started: imageStarted)
                return true
            }
            return false
        }()
        artworkTask = Task { [weak self] in
            let url: URL?
            if let directURL = track.album.picUrl?.resizedImageURL(artworkSize) {
                url = directURL
            } else {
                url = await Self.fallbackArtworkURL(for: track, size: artworkSize)
            }
            // fix205 先行发布（磁盘段）：内存未命中时读
            // 磁盘已有小图先行发布，不走网络。
            if !standInPublished, let url,
               let diskStandIn = await ImageCache.shared.standInImage(for: url) {
                guard !Task.isCancelled, let self, self.artworkGeneration == generation,
                      self.currentTrack?.playbackKey == track.playbackKey else { return }
                self.publishStandInArtwork(diskStandIn, track: track, source: "磁盘小图", started: imageStarted)
            }
            // 高清档获取带专用超时（fix205）：8 秒未达
            // 降级小档 URL 再试一次，不再同 URL 等满
            // 60 秒默认超时后重试。
            var fetched: UIImage?
            var downgraded = false
            if let url {
                fetched = await ImageCache.shared.image(
                    for: url, maxPixelSize: artworkSize, fetchTimeout: Self.artworkFetchTimeout)
            }
            if fetched == nil, url != nil, !Task.isCancelled {
                if let smallURL = track.album.picUrl?.resizedImageURL(Self.artworkDowngradePixelSize) {
                    fetched = await ImageCache.shared.image(
                        for: smallURL, maxPixelSize: Self.artworkDowngradePixelSize,
                        fetchTimeout: Self.artworkFetchTimeout)
                    downgraded = fetched != nil
                } else if let url {
                    fetched = await ImageCache.shared.image(
                        for: url, maxPixelSize: artworkSize, fetchTimeout: Self.artworkFetchTimeout)
                }
            }
            guard !Task.isCancelled, let self, self.artworkGeneration == generation,
                  self.currentTrack?.playbackKey == track.playbackKey else { return }
            let fedText = fetched.map { image in
                let bounds = Self.artworkBoundsSize(for: image)
                return "\(Int(bounds.width))×\(Int(bounds.height))"
            } ?? "生成占位图"
            let sourceText = fetched == nil ? "生成占位图" : (downgraded ? "降级小档" : "图片缓存/下载")
            DiagnosticLogStore.shared.append(level: .info, category: "动态封面", message: "封面图片获取完成", detail: "歌曲：\(track.name)\n来源：\(sourceText)\n喂图像素：\(fedText)\n图片获取耗时：\(String(format: "%.2f", Date().timeIntervalSince(imageStarted)))s", runCategory: .background)
            let loaded = fetched ?? Self.placeholderArtwork(for: track)
            let image = Self.squareCropped(loaded)
            self.fullImage = image
            self.fullImageKey = track.playbackKey
            // 静态面恒喂全尺寸图，boundsSize 报原图实际
            // 像素；动态/沉浸面随后以同一份图为源渲染。
            let artwork = MPMediaItemArtwork(boundsSize: Self.artworkBoundsSize(for: image)) { _ in image }
            self.info[MPMediaItemPropertyArtwork] = artwork
            self.publishNowPlayingInfo()
            await self.applyAnimatedArtwork(image: image, track: track, generation: generation)
        }
    }

    /// iOS 26 immersive lock-screen cover (looping video behind the controls).
    ///
    /// The animated keys are swapped atomically at publish time,
    /// never cleared up front: clearing first would let any lyric
    /// or progress publish during the resolve window strip the
    /// cover already on the lock screen. A failed or partial
    /// delivery retries once inside the same generation, and a
    /// final failure falls back to the static immersive cover
    /// (when that switch is on) instead of leaving the lock
    /// screen with no immersive presentation at all.
    private func applyAnimatedArtwork(image: UIImage, track: Track, generation: UUID) async {
        guard #available(iOS 26.0, *), !Task.isCancelled,
              artworkGeneration == generation else { return }
        let started = Date()
        let keys = MPNowPlayingInfoCenter.supportedAnimatedArtworkKeys
        let settings = SettingsManager.shared
        // 动态封面只由动态开关控制：单独开启即可生成与挂载，
        // 不再要求沉浸式（静态）开关同时开启。
        guard settings.lockScreenAnimatedArtworkAutoPlay else {
            // 动态关：清掉动态键，沉浸（静态）开关单独决定静态
            // 沉浸封面，与动态封面管线完全独立（见
            // StaticImmersiveArtwork）。
            for key in keys { info[key] = nil }
            await applyStaticImmersiveArtwork(image: image, track: track,
                                              generation: generation, keys: keys)
            return
        }
        // One resolver for the whole dynamic cover: real provider
        // variants first, synthetic loops filling any variant the
        // real cover could not produce. Revalidate generation /
        // track / switches before publishing. In the background
        // the resolver's real-cover path runs cache-only for
        // the immediate delivery (queries, downloads and
        // exports would stack on the track-change burst), the
        // synthetic fallback still leases or renders locally —
        // the lock screen is its only consumer — and a bounded
        // background upgrade re-resolves the real cover ~25 s
        // later (scheduleBackgroundRealCoverUpgrade, F1).
        let appInForeground: Bool = {
            #if os(iOS)
            UIApplication.shared.applicationState == .active
            #else
            true
            #endif
        }()
        // 两阶段交付（fix170，替代 #138 P8 的 1200ms
        // 人工延后）：前台先以缓存口径解析并立即发布
        // （缓存真变体/合成循环，廉价且不抢切歌帧），
        // 随后全量解析（utility 优先级），结果更好
        // 即原子替换。锁屏动态呈现不再等满全量链路
        // （匹配搜索→VID 查询→下载→导出）才出现。
        var resolved: DynamicCoverResolver.Resolution
        if appInForeground {
            let cached = await DynamicCoverResolver.artworks(
                for: track,
                fallbackImage: image,
                lowResolution: settings.lockScreenAnimatedArtworkLowResolution,
                cacheOnly: true
            )
            guard !Task.isCancelled, artworkGeneration == generation,
                  currentTrack?.playbackKey == track.playbackKey,
                  settings.lockScreenAnimatedArtworkAutoPlay else { return }
            if !cached.artworks.isEmpty {
                for key in keys { info[key] = cached.artworks[key] }
                publishNowPlayingInfo()
                DiagnosticLogStore.shared.append(
                    level: .info, category: "动态封面",
                    message: "动态封面已交给系统（缓存先行）",
                    detail: "歌曲：\(track.name)\n真动态封面变体：\(cached.realVariantNames.isEmpty ? "无" : cached.realVariantNames.sorted().joined(separator: "、"))\n阶段耗时：\(cached.timingText)\n全量解析继续，命中真变体即替换", runCategory: .background)
            }
            let full = await DynamicCoverResolver.artworks(
                for: track,
                fallbackImage: image,
                lowResolution: settings.lockScreenAnimatedArtworkLowResolution,
                cacheOnly: false
            )
            // 分量支配判定（fix170 复核）：全量结果须在
            // 真变体数、QQ 真变体数、总变体数三项都不
            // 低于缓存先行结果才替换，避免 QQ 腿瞬时
            // 失败时同曲内把已交付的 QQ 形降级。
            let fullIsBetterOrEqual = !full.artworks.isEmpty
                && full.realVariantNames.count >= cached.realVariantNames.count
                && full.qqRealVariantNames.count >= cached.qqRealVariantNames.count
                && full.artworks.count >= cached.artworks.count
            resolved = fullIsBetterOrEqual ? full : cached
        } else {
            resolved = await DynamicCoverResolver.artworks(
                for: track,
                fallbackImage: image,
                lowResolution: settings.lockScreenAnimatedArtworkLowResolution,
                cacheOnly: true
            )
        }
        let portraitKey = MPNowPlayingInfoProperty3x4AnimatedArtwork
        let needsRetry = resolved.artworks.isEmpty
            || (keys.contains(portraitKey) && resolved.artworks[portraitKey] == nil)
        // 后台不做 1.5 秒后的全量重跑：单次尝试的结果
        // 先交付（缺变体时静态兜底），下次播放再重试。
        if needsRetry, appInForeground, !Task.isCancelled, artworkGeneration == generation,
           currentTrack?.playbackKey == track.playbackKey {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if !Task.isCancelled, artworkGeneration == generation,
               currentTrack?.playbackKey == track.playbackKey,
               settings.lockScreenAnimatedArtworkAutoPlay {
                resolved = await DynamicCoverResolver.artworks(
                    for: track,
                    fallbackImage: image,
                    lowResolution: settings.lockScreenAnimatedArtworkLowResolution
                )
            }
        }
        // F3: synthetic fill makes the structural retry above
        // pass while the real cover is still missing — a
        // transient provider/download/export failure then
        // waited for the next play. When a real identity
        // exists, no real variant landed, and the absence is
        // not negative-cache confirmed, re-resolve once after
        // 5 s and adopt only a strictly better result.
        // QQ-first widens the F3 gate: a NetEase real cover
        // delivered while the QQ attempt failed transiently
        // also earns the 5-second re-resolve, so the QQ shape
        // replaces it in the same play instead of the next.
        let qqMissingRetry = resolved.qqRealVariantNames.count < keys.count
            && DynamicCoverResolver.qqRealCoverPossible(for: track)
            && !DynamicCoverResolver.qqRealCoverConfirmedAbsent(for: track)
        let realMissingRetry = appInForeground
            && (resolved.realVariantNames.isEmpty || qqMissingRetry)
            && !resolved.artworks.isEmpty
            && DynamicCoverResolver.hasRealCoverIdentity(for: track)
            && !DynamicCoverResolver.realCoverConfirmedAbsent(for: track)
        if realMissingRetry, !Task.isCancelled, artworkGeneration == generation,
           currentTrack?.playbackKey == track.playbackKey {
            try? await Task.sleep(for: .seconds(5))
            if !Task.isCancelled, artworkGeneration == generation,
               currentTrack?.playbackKey == track.playbackKey,
               settings.lockScreenAnimatedArtworkAutoPlay {
                let retried = await DynamicCoverResolver.artworks(
                    for: track,
                    fallbackImage: image,
                    lowResolution: settings.lockScreenAnimatedArtworkLowResolution
                )
                let adopted = retried.realVariantNames.count > resolved.realVariantNames.count
                    || retried.qqRealVariantNames.count > resolved.qqRealVariantNames.count
                DiagnosticLogStore.shared.append(
                    level: adopted ? .info : .warning,
                    category: "动态封面",
                    message: adopted ? "前台真封面重试成功（F3）" : "前台真封面重试仍无真变体（F3）",
                    detail: "歌曲：\(track.name)\n重试后真变体：\(retried.realVariantNames.isEmpty ? "无" : retried.realVariantNames.sorted().joined(separator: "、"))，\(adopted ? "已替换合成交付" : "保留合成交付")", runCategory: .background)
                if adopted {
                    resolved = retried
                }
            }
        }
        guard !Task.isCancelled, artworkGeneration == generation,
              currentTrack?.playbackKey == track.playbackKey,
              settings.lockScreenAnimatedArtworkAutoPlay else { return }
        let artworks = resolved.artworks
        // Atomic swap: write the new keys and drop any supported
        // key the resolution did not produce, in the same publish.
        for key in keys { info[key] = artworks[key] }
        let writtenKeys = keys.filter { info[$0] != nil }
        let realText = resolved.realVariantNames.isEmpty ? "无" : resolved.realVariantNames.sorted().joined(separator: "、")
        let syntheticNames = ["3x4", "1x1"].filter { name in
            !resolved.realVariantNames.contains(name)
                && artworks[name == "3x4" ? portraitKey : MPNowPlayingInfoProperty1x1AnimatedArtwork] != nil
        }
        DiagnosticLogStore.shared.append(
            level: artworks.isEmpty ? .warning : .info,
            category: "动态封面",
            message: artworks.isEmpty ? "动态封面未生成" : "动态封面已交给系统",
            detail: [
                "歌曲：\(track.name)",
                "真动态封面变体：\(realText)",
                "合成动态封面变体：\(syntheticNames.isEmpty ? "无" : syntheticNames.joined(separator: "、"))",
                "实际写入的锁屏键：\(writtenKeys.isEmpty ? "无" : writtenKeys.joined(separator: ", "))",
                "阶段耗时：\(resolved.timingText)",
                "生成/缓存总耗时：\(String(format: "%.2f", Date().timeIntervalSince(started)))s",
                "系统支持：\(keys.isEmpty ? "无（当前系统不支持动态封面）" : keys.joined(separator: ", "))",
                "低分辨率：\(settings.lockScreenAnimatedArtworkLowResolution ? "是" : "否")"
            ].joined(separator: "\n"), runCategory: .background)
        if artworks.isEmpty {
            // A background miss is not a failure: remember the
            // track so the foreground return generates its
            // dynamic cover then (resumePendingDynamicArtwork).
            // Re-read the app state: if the user already returned
            // during the resolve, retry once in the foreground
            // instead of parking a pending entry that only the
            // next foreground transition would consume.
            let foregroundNow: Bool = {
                #if os(iOS)
                UIApplication.shared.applicationState == .active
                #else
                true
                #endif
            }()
            if !foregroundNow {
                pendingDynamicArtwork = (track: track, image: image, generation: generation)
                DiagnosticLogStore.shared.append(
                    level: .info, category: "后台治理",
                    message: "动态封面后台未生成，已延后到前台生成",
                    detail: "歌曲：\(track.name)，锁屏先用静态呈现", runCategory: .background)
                // F1: also try once in the background instead
                // of waiting for a foreground return that may
                // never come during lock-screen listening.
                scheduleBackgroundRealCoverUpgrade(track: track, image: image,
                                                   generation: generation,
                                                   deliveredRealNames: [],
                                                   deliveredQQRealNames: [])
            } else if !appInForeground {
                artworkTask = Task { [weak self] in
                    await self?.applyAnimatedArtwork(image: image, track: track, generation: generation)
                }
            }
            // Dynamic generation failed outright or missed the
            // background cache: keep the immersive presentation
            // via the lightweight static immersive cover when
            // its switch is on, or in the background (outside
            // Low Power Mode) so lock-screen playback does not
            // drop to a small square cover.
            if settings.lockScreenImmersiveArtwork
                || (!foregroundNow && !ProcessInfo.processInfo.isLowPowerModeEnabled) {
                await applyStaticImmersiveFallback(image: image, track: track,
                                                   generation: generation, keys: keys)
            } else {
                publishNowPlayingInfo()
            }
            // Keep the prefetch chain alive even when this track
            // could not be delivered: the next track's cover is
            // warmed during this one regardless.
            scheduleNextTrackPrefetch()
            return
        }
        deliveredArtworkSignature = artworkSignature(for: track)
        publishNowPlayingInfo()
        // Re-read the app state at delivery time: a resolve that
        // started in the background may finish after the user
        // returned to the foreground, and the pending decision
        // must follow the state now, not the captured one.
        let foregroundNow: Bool = {
            #if os(iOS)
            UIApplication.shared.applicationState == .active
            #else
            true
            #endif
        }()
        // The real-cover path was deferred (background cache-only
        // resolve) whenever this delivery carries fewer real
        // variants than supported shapes — synthetic fill makes
        // the lock screen whole, but the real shapes still owe
        // an upgrade. In the background that upgrade is pending
        // for the foreground return; if the app already returned
        // during the resolve, re-apply once now (the re-run sees
        // the foreground and resolves for real, so it cannot
        // loop).
        // QQ-first: a delivery whose real shapes came from
        // NetEase (or synthetic fill) still owes a QQ attempt
        // while a QQ cover remains possible and unsettled —
        // the background upgrade is what replaces a NetEase
        // shape with the QQ shape on the lock screen.
        let qqIncomplete = resolved.qqRealVariantNames.count < keys.count
            && DynamicCoverResolver.qqRealCoverPossible(for: track)
            && !DynamicCoverResolver.qqRealCoverConfirmedAbsent(for: track)
        let realIncomplete = resolved.realVariantNames.count < keys.count || qqIncomplete
        if !foregroundNow, writtenKeys.count < keys.count || realIncomplete {
            pendingDynamicArtwork = (track: track, image: image, generation: generation)
            // F1/F2: synthetic fill delivered — schedule one
            // bounded background re-resolve so the real cover
            // replaces it on the lock screen without waiting
            // for the foreground return.
            scheduleBackgroundRealCoverUpgrade(track: track, image: image,
                                               generation: generation,
                                               deliveredRealNames: resolved.realVariantNames,
                                               deliveredQQRealNames: resolved.qqRealVariantNames,
                                               deliveredCoveredNames: resolved.realVariantNames.union(syntheticNames))
        } else if foregroundNow, !appInForeground, realIncomplete {
            artworkTask = Task { [weak self] in
                await self?.applyAnimatedArtwork(image: image, track: track, generation: generation)
            }
        } else if foregroundNow, realIncomplete,
                  !DynamicCoverResolver.realCoverConfirmedAbsent(for: track) {
            // Foreground-started resolve: the F3 retry above
            // already ran, but a transient QQ failure can
            // still be sitting inside its short lookup
            // cooldown at that point. Schedule the bounded
            // upgrade chain so the QQ shape replaces the
            // delivered fallback later in the same play
            // instead of waiting for the next one
            // (2026-12-18 《天外来物》 QQ-priority miss: the
            // foreground path scheduled nothing after F3).
            scheduleBackgroundRealCoverUpgrade(track: track, image: image,
                                               generation: generation,
                                               deliveredRealNames: resolved.realVariantNames,
                                               deliveredQQRealNames: resolved.qqRealVariantNames,
                                               deliveredCoveredNames: resolved.realVariantNames.union(syntheticNames))
        }
        scheduleNextTrackPrefetch()
    }

    /// Bounded real-cover upgrade chain (F1/F2 + QQ-first
    /// replacement). The background delivery above is
    /// cache-only for the real path, so a lock-screen
    /// listener heard whole tracks on synthetic fill even
    /// when a real cover exists; a foreground delivery can
    /// likewise land on the NetEase shape while a transient
    /// QQ failure is still inside its short lookup cooldown.
    /// Up to three utility-priority re-resolves run during
    /// stable playback (~25 s, ~95 s, ~245 s into the play —
    /// spaced past the resolver's 15 s lookup and 60 s
    /// materialize-transient cooldowns), each swapping the
    /// lock-screen keys atomically only when the result
    /// carries strictly more real variants or a shape newly
    /// supplied by QQ. The chain stops early once every
    /// shape is QQ-supplied, and is skipped when the absence
    /// is negative-cache confirmed (F6) or playback is
    /// paused; cancelled by any track/generation change.
    private func scheduleBackgroundRealCoverUpgrade(track: Track, image: UIImage,
                                                    generation: UUID,
                                                    deliveredRealNames: Set<String>,
                                                    deliveredQQRealNames: Set<String>,
                                                    deliveredCoveredNames: Set<String> = [],
                                                    attempt: Int = 1) {
        guard #available(iOS 26.0, *) else { return }
        guard DynamicCoverResolver.hasRealCoverIdentity(for: track) else { return }
        backgroundUpgradeTask?.cancel()
        let failureTag = deliveredRealNames.isEmpty
            ? "F1 后台未命中"
            : (deliveredQQRealNames.isEmpty ? "QQ 替换待补跑" : "F2 部分命中")
        if DynamicCoverResolver.realCoverConfirmedAbsent(for: track) {
            // Confirmed absent: the foreground resume would
            // only re-run into the same negative cache.
            if pendingDynamicArtwork?.generation == generation {
                pendingDynamicArtwork = nil
            }
            DiagnosticLogStore.shared.append(
                level: .info, category: "动态封面",
                message: "后台真封面补跑跳过（F6 负缓存确证）",
                detail: "歌曲：\(track.name)\n负缓存确证无真动态封面，不补跑", runCategory: .background)
            return
        }
        let delays: [Double] = [25, 70, 150]
        let delay = delays[min(max(attempt, 1), delays.count) - 1]
        DiagnosticLogStore.shared.append(
            level: .info, category: "动态封面",
            message: "后台真封面补跑已排程（\(failureTag)，第 \(attempt)/3 次）",
            detail: "歌曲：\(track.name)\n已交付真变体：\(deliveredRealNames.isEmpty ? "无" : deliveredRealNames.sorted().joined(separator: "、"))（其中 QQ：\(deliveredQQRealNames.isEmpty ? "无" : deliveredQQRealNames.sorted().joined(separator: "、"))），\(Int(delay)) 秒后播放稳定时补跑\(deliveredCoveredNames.isEmpty ? "真解析（含 QQ 跨平台匹配）" : "（已交付变体 \(deliveredCoveredNames.sorted().joined(separator: "、")) 保留，只补真变体导出、不重跑合成）")", runCategory: .background)
        backgroundUpgradeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled,
                  self.artworkGeneration == generation,
                  self.currentTrack?.playbackKey == track.playbackKey,
                  SettingsManager.shared.lockScreenAnimatedArtworkAutoPlay else { return }
            guard self.player?.isPlaying == true else {
                DiagnosticLogStore.shared.append(
                    level: .info, category: "动态封面",
                    message: "后台真封面补跑跳过（播放未稳定）",
                    detail: "歌曲：\(track.name)\n补跑时点未在播放，留待前台恢复生成", runCategory: .background)
                // A pause at the fire moment must not kill
                // the chain: hand over to the next attempt
                // so a resume later in the same play still
                // gets its QQ replacement.
                if attempt < 3 {
                    self.scheduleBackgroundRealCoverUpgrade(track: track, image: image,
                                                            generation: generation,
                                                            deliveredRealNames: deliveredRealNames,
                                                            deliveredQQRealNames: deliveredQQRealNames,
                                                            deliveredCoveredNames: deliveredCoveredNames,
                                                            attempt: attempt + 1)
                }
                return
            }
            guard !DynamicCoverResolver.realCoverConfirmedAbsent(for: track) else {
                if self.pendingDynamicArtwork?.generation == generation {
                    self.pendingDynamicArtwork = nil
                }
                DiagnosticLogStore.shared.append(
                    level: .info, category: "动态封面",
                    message: "后台真封面补跑跳过（F6 负缓存确证）",
                    detail: "歌曲：\(track.name)\n补跑时点负缓存已确证无真动态封面", runCategory: .background)
                return
            }
            let upgraded = await DynamicCoverResolver.artworks(
                for: track,
                fallbackImage: image,
                lowResolution: SettingsManager.shared.lockScreenAnimatedArtworkLowResolution,
                cacheOnly: false,
                deliveredCoveredNames: deliveredCoveredNames
            )
            guard !Task.isCancelled,
                  self.artworkGeneration == generation,
                  self.currentTrack?.playbackKey == track.playbackKey,
                  SettingsManager.shared.lockScreenAnimatedArtworkAutoPlay else { return }
            let keys = MPNowPlayingInfoCenter.supportedAnimatedArtworkKeys
            // Any newly-real shape counts as improvement, not
            // just a higher count: a shape swap ({3x4} →
            // {1x1}) still puts a real variant on a key that
            // was synthetic (publish merges per key). A shape
            // newly supplied by QQ also counts: QQ outranks
            // NetEase, so replacing a NetEase shape with the
            // QQ shape is an upgrade even at equal counts.
            let improved = !upgraded.realVariantNames.subtracting(deliveredRealNames).isEmpty
                || !upgraded.qqRealVariantNames.subtracting(deliveredQQRealNames).isEmpty
            var currentRealNames = deliveredRealNames
            var currentQQRealNames = deliveredQQRealNames
            if improved, !upgraded.artworks.isEmpty {
                // Atomic swap: write every produced key in the
                // same publish; keys the upgrade could not
                // produce keep their delivered (synthetic)
                // artwork instead of going blank.
                for key in keys {
                    if let artwork = upgraded.artworks[key] {
                        self.info[key] = artwork
                    }
                }
                self.deliveredArtworkSignature = self.artworkSignature(for: track)
                self.publishNowPlayingInfo()
                currentRealNames = upgraded.realVariantNames
                currentQQRealNames = upgraded.qqRealVariantNames
                DiagnosticLogStore.shared.append(
                    level: .info, category: "动态封面",
                    message: "后台真封面补跑成功，已替换锁屏封面（\(failureTag) 已修复）",
                    detail: "歌曲：\(track.name)\n真变体：\(upgraded.realVariantNames.sorted().joined(separator: "、"))（其中 QQ：\(upgraded.qqRealVariantNames.isEmpty ? "无" : upgraded.qqRealVariantNames.sorted().joined(separator: "、"))）\n阶段耗时：\(upgraded.timingText)", runCategory: .background)
            } else {
                let confirmed = DynamicCoverResolver.realCoverConfirmedAbsent(for: track)
                DiagnosticLogStore.shared.append(
                    level: .warning, category: "动态封面",
                    message: confirmed ? "后台真封面补跑确证无真封面（F6）" : "后台真封面补跑仍无真变体",
                    detail: "歌曲：\(track.name)\n补跑后真变体：\(upgraded.realVariantNames.isEmpty ? "无" : upgraded.realVariantNames.sorted().joined(separator: "、"))，\(confirmed ? "负缓存已确证，保留合成交付" : "瞬时失败，保留合成交付，补跑链后续 attempt 或下次播放重试")\n阶段耗时：\(upgraded.timingText)", runCategory: .background)
            }
            self.scheduleNextTrackPrefetch()
            // Bounded chain: while a QQ shape is still owed
            // (or a real shape is still missing) and the
            // absence is not confirmed, run the next attempt
            // later in the same play. A single one-shot
            // attempt used to lose to any transient failure
            // whose cooldown outlived it.
            let qqStillOwed = currentQQRealNames.count < keys.count
                && DynamicCoverResolver.qqRealCoverPossible(for: track)
                && !DynamicCoverResolver.qqRealCoverConfirmedAbsent(for: track)
            let realStillMissing = currentRealNames.count < keys.count
                && !DynamicCoverResolver.realCoverConfirmedAbsent(for: track)
            if attempt < 3, qqStillOwed || realStillMissing {
                self.scheduleBackgroundRealCoverUpgrade(track: track, image: image,
                                                        generation: generation,
                                                        deliveredRealNames: currentRealNames,
                                                        deliveredQQRealNames: currentQQRealNames,
                                                        deliveredCoveredNames: deliveredCoveredNames.union(currentRealNames),
                                                        attempt: attempt + 1)
            } else if !qqStillOwed, !realStillMissing,
                      self.pendingDynamicArtwork?.generation == generation {
                // Chain settled with every owed shape
                // delivered (or the absence confirmed): the
                // foreground return no longer owes a
                // re-apply. An exhausted chain keeps the
                // pending entry so the return still retries
                // with long-expired cooldowns.
                self.pendingDynamicArtwork = nil
            }
        }
    }

    /// Static immersive delivery used as the dynamic path's
    /// last-resort fallback. Unlike `applyStaticImmersiveArtwork`
    /// (the dynamic-off path) this runs while the dynamic switch
    /// is on, so it does not re-check that switch.
    @available(iOS 26.0, *)
    private func applyStaticImmersiveFallback(image: UIImage, track: Track,
                                              generation: UUID, keys: [String]) async {
        let delivery = await StaticImmersiveArtwork.artworks(
            for: image, trackKey: track.playbackKey, supportedKeys: Set(keys))
        guard !Task.isCancelled, artworkGeneration == generation,
              currentTrack?.playbackKey == track.playbackKey,
              SettingsManager.shared.lockScreenAnimatedArtworkAutoPlay else { return }
        if let delivery {
            for key in keys { info[key] = delivery.artworks[key] }
            DiagnosticLogStore.shared.append(
                level: .warning,
                category: "动态封面",
                message: "动态封面生成失败，临时用静态沉浸封面兜底",
                detail: "歌曲：\(track.name)\n下次播放会重新尝试动态封面", runCategory: .background)
        }
        publishNowPlayingInfo()
    }

    /// The playback order settled (fix222 item 9):
    /// schedule the next track's cover prefetch now.
    /// The settle signal already includes the pick
    /// decision plus fix202's 2 s debounce, so the
    /// prefetch starts without a second debounce wait.
    func noteOrderSettled() {
        scheduleNextTrackPrefetch(settled: true)
    }

    /// Playback stopped (fix222 lifecycle audit):
    /// cancel the next-track cover prefetch instead
    /// of letting it run out its resolve deadline
    /// for a seam that is not coming. The current
    /// track's cover path is untouched, and the
    /// next settle or track change re-schedules.
    func cancelNextTrackPrefetch() {
        prefetchDebounceTask?.cancel()
        prefetchDebounceTask = nil
        DynamicCoverResolver.cancelPrefetch()
    }

    /// The AutoMix order pick replaced the next track
    /// (fix202): cancel any in-flight cover prefetch for
    /// the displaced track and re-schedule against the
    /// new next track. The re-schedule goes through the
    /// same 2 s debounce, so a burst of reorders starts
    /// cover work only once the order settles.
    func noteNextTrackOrderChanged() {
        prefetchDebounceTask?.cancel()
        prefetchDebounceTask = nil
        DynamicCoverResolver.cancelPrefetch()
        DiagnosticLogStore.shared.append(
            level: .info, category: "动态封面",
            message: "智能顺序重排：已取消在飞的下一首封面预取",
            detail: "重排后 2 秒防抖再按新下一首预取，避免为不会播放的曲目合成封面", runCategory: .background)
        scheduleNextTrackPrefetch()
    }

    /// Warms the next track's cover while the current one
    /// plays, so a track change delivers from cache. The
    /// static image warm-up always runs (fix205: it used
    /// to sit behind the dynamic switch, so with the
    /// switch off every track change fetched cold); only
    /// the dynamic-cover resolve stays gated on the
    /// switch. The resolver keeps just the newest
    /// prefetch alive.
    private func scheduleNextTrackPrefetch(settled: Bool = false) {
        guard #available(iOS 26.0, *),
              let next = player?.naturalNextTrack,
              next.playbackKey != currentTrack?.playbackKey else { return }
        // fix222 item 9: cover prefetch waits for the
        // settled order (manual targets exempt, judged
        // by the player). `noteOrderSettled` re-enters
        // here when the signal fires; the current
        // track's own cover path is never gated.
        guard settled || player?.nextTrackPrefetchSettled == true
        else { return }
        refreshProtectedCoverURLs()
        let dynamicEnabled = SettingsManager.shared.lockScreenAnimatedArtworkAutoPlay
        let generation = artworkGeneration
        let nextKey = next.playbackKey
        let lowResolution = SettingsManager.shared.lockScreenAnimatedArtworkLowResolution
        // fix202 防抖：顺序未定稿时不急着开工。每次调度
        // 取消上一笔待发预取并等 2 秒，窗内重排/切歌
        // 都会让待发任务作废；2 秒后下一首仍是同一首
        // 才真正预取。fix170 的「切歌后立即预拉」只延后
        // 2 秒，相对整曲时长与 30 秒封面预算可忽略，
        // 换来重排不再作废整笔合成（实证：26 秒合成
        // 完成 1.3 秒后被重排换掉）。
        prefetchDebounceTask?.cancel()
        TaskLifecycleLedger.shared.begin("coverPrefetch")
        prefetchDebounceTask = Task { [weak self] in
            defer { TaskLifecycleLedger.shared.end("coverPrefetch") }
            // Settled entry already waited out the
            // debounce inside the settle signal.
            if !settled {
                try? await Task.sleep(for: .seconds(2))
            }
            guard let self, !Task.isCancelled,
                  self.artworkGeneration == generation,
                  self.player?.naturalNextTrack?.playbackKey == nextKey,
                  self.currentTrack?.playbackKey != nextKey else { return }
            var fetched: UIImage?
            if let url = next.album.picUrl?.resizedImageURL(Self.lockScreenArtworkPixelSize) {
                fetched = await ImageCache.shared.image(
                    for: url, maxPixelSize: Self.lockScreenArtworkPixelSize,
                    fetchTimeout: Self.artworkFetchTimeout)
            }
            guard !Task.isCancelled,
                  self.artworkGeneration == generation,
                  self.player?.naturalNextTrack?.playbackKey == nextKey else { return }
            // fix205：静态图预热到此完成（动态关时切歌
            // 靠它先行发布）；动态解析段仍挂动态开关。
            guard dynamicEnabled else { return }
            // F1: the prefetch runs the real-cover resolve
            // here (utility priority, generation-cancelled);
            // when in foreground and not in Low Power Mode,
            // also allow pre-rendering the synthetic fallback
            // so a subsequent background switch hits cache.
            let allowSyntheticPrefetch: Bool = {
                guard !ProcessInfo.processInfo.isLowPowerModeEnabled else { return false }
                #if os(iOS)
                return UIApplication.shared.applicationState == .active
                #else
                return true
                #endif
            }()
            DynamicCoverResolver.prefetch(for: next,
                                          fallbackImage: fetched ?? Self.placeholderArtwork(for: next),
                                          lowResolution: lowResolution,
                                          cacheOnly: false,
                                          allowSynthetic: allowSyntheticPrefetch)
        }
    }

    /// Static immersive cover （锁屏沉浸式封面开、动态封面关）.
    /// iOS 26 only enters the full-screen immersive Lock Screen
    /// layout for animated artwork, so the static cover is
    /// delivered as a frozen 3:4 animated artwork (visually
    /// still, layout immersive) by the independent
    /// `StaticImmersiveArtwork` component — the dynamic cover's
    /// resolver, cache and delivery below are not involved.
    /// The square `MPMediaItemArtwork` already published stays
    /// as the static face for surfaces that show it.
    @available(iOS 26.0, *)
    private func applyStaticImmersiveArtwork(image: UIImage, track: Track,
                                             generation: UUID, keys: [String]) async {
        let settings = SettingsManager.shared
        guard settings.lockScreenImmersiveArtwork else {
            // 都关：系统原生卡片（静态面已按全尺寸高清
            // 发布），animated 键已在 applyAnimatedArtwork
            // 入口清除。
            publishNowPlayingInfo()
            return
        }
        let started = Date()
        let delivery = await StaticImmersiveArtwork.artworks(
            for: image, trackKey: track.playbackKey, supportedKeys: Set(keys))
        guard !Task.isCancelled, artworkGeneration == generation,
              currentTrack?.playbackKey == track.playbackKey,
              !settings.lockScreenAnimatedArtworkAutoPlay,
              settings.lockScreenImmersiveArtwork else { return }
        func sizeText(_ size: CGSize) -> String {
            "\(Int(size.width.rounded()))×\(Int(size.height.rounded()))"
        }
        if let delivery {
            for (key, artwork) in delivery.artworks { info[key] = artwork }
            deliveredArtworkSignature = artworkSignature(for: track)
            let variantText = delivery.sizeByVariant.keys.sorted().map { name in
                "\(name) \(sizeText(delivery.sizeByVariant[name] ?? .zero))，框选：\(delivery.framingByVariant[name] ?? "—")"
            }.joined(separator: "；")
            DiagnosticLogStore.shared.append(
                level: .info,
                category: "动态封面",
                message: "静态沉浸封面已交给系统",
                detail: [
                    "歌曲：\(track.name)",
                    "通道：animated artwork 冻结帧（视觉静止，布局沉浸）",
                    "来源：静态图导出",
                    "变体：\(variantText)",
                    "生成/缓存耗时：\(String(format: "%.2f", Date().timeIntervalSince(started)))s",
                    "系统支持：\(keys.isEmpty ? "无（当前系统不支持动态封面）" : keys.joined(separator: ", "))"
                ].joined(separator: "\n"), runCategory: .background)
        } else {
            DiagnosticLogStore.shared.append(
                level: .warning,
                category: "动态封面",
                message: "静态沉浸封面未生成，锁屏只显示静态封面",
                detail: [
                    "歌曲：\(track.name)",
                    "来源：静态图导出失败",
                    "生成/缓存耗时：\(String(format: "%.2f", Date().timeIntervalSince(started)))s",
                    "系统支持：\(keys.isEmpty ? "无（当前系统不支持动态封面）" : keys.joined(separator: ", "))"
                ].joined(separator: "\n"), runCategory: .background)
        }
        publishNowPlayingInfo()
    }

    #if os(iOS)
    /// A generated square cover (track-tinted gradient with the first letter) for songs
    /// without a usable picture. Rendered at the lock-screen feed size so
    /// the generated face is as sharp as a downloaded cover.
    private static func placeholderArtwork(for track: Track) -> UIImage {
        let seed = abs((track.name + track.artistNames).unicodeScalars.reduce(5381) { ($0 &* 33) &+ Int($1.value) })
        let hue = Double(seed % 360) / 360
        let side = CGFloat(lockScreenArtworkPixelSize)
        let size = CGSize(width: side, height: side)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            let colors = [UIColor(hue: hue, saturation: 0.55, brightness: 0.55, alpha: 1).cgColor,
                          UIColor(hue: (hue + 0.12).truncatingRemainder(dividingBy: 1), saturation: 0.65, brightness: 0.25, alpha: 1).cgColor]
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: [0, 1]) {
                context.cgContext.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: size.width, y: size.height), options: [])
            }
            let initial = String(track.name.trimmingCharacters(in: .whitespaces).first ?? "♪")
            let attributes: [NSAttributedString.Key: Any] = [
                .font: AppFont.uiFont(size: side * 0.45, weight: .bold),
                .foregroundColor: UIColor.white.withAlphaComponent(0.85)
            ]
            let text = NSAttributedString(string: initial, attributes: attributes)
            let textSize = text.size()
            text.draw(at: CGPoint(x: (size.width - textSize.width) / 2, y: (size.height - textSize.height) / 2))
        }
    }
    #endif

    #if os(iOS)
    /// The lyric line under the cursor changed. Writes only on a real line
    /// change (same line never rewrites Now Playing info); pausing simply
    /// stops the cursor, so the current line stays put, and resuming lets
    /// the next line change continue the scroll. The line is stored even
    /// while live lyrics are off so flipping the switch mid-song shows the
    /// current line immediately.
    func updateCurrentLyric(_ lyric: String?) {
        let value = lyric?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard value != currentLyric else { return }
        currentLyric = value
        // With system lyrics off the assembled title/artist rows
        // never change per line, so publishing would rewrite the
        // whole Now Playing dictionary every line for nothing.
        // The line is still stored above; flipping the switch
        // republishes through refreshLockScreenMetadata.
        guard AppSettings.shared.systemNowPlayingLyricsEnabled else { return }
        EnergyDiagnostics.shared.noteLyricPublish()
        applyTitleArtist()
        publishNowPlayingInfo()
    }
    #endif

    /// Assembles the title/artist rows shown by the lock screen, Control
    /// Center and the Dynamic Island (all read this one Now Playing info)
    /// with MeloX's `NowPlayingLyricsFormatter`: the title and subtitle
    /// format strings from MeloX's system-lyrics settings render the
    /// current lyric line, song title and artist tokens. With system
    /// lyrics off (or no lyric line yet) the standard two rows show.
    /// Album, duration, elapsed and rate are untouched here.
    private func applyTitleArtist() {
        #if os(iOS)
        let settings = AppSettings.shared
        let metadata = NowPlayingLyricsFormatter.metadata(
            songTitle: baseTitle,
            songArtist: baseArtist,
            currentLyric: currentLyric.isEmpty ? nil : currentLyric,
            settings: NowPlayingLyricsDisplaySettings(
                isEnabled: settings.systemNowPlayingLyricsEnabled,
                titleFormat: settings.systemNowPlayingLyricsTitleFormat,
                subtitleFormat: settings.systemNowPlayingLyricsSubtitleFormat))
        info[MPMediaItemPropertyTitle] = metadata.title
        info[MPMediaItemPropertyArtist] = metadata.subtitle
        #else
        info[MPMediaItemPropertyTitle] = baseTitle
        info[MPMediaItemPropertyArtist] = baseArtist
        #endif
    }

    /// Rewrites the title/artist rows from the current track, lyric line
    /// and settings. Called the moment a lock-screen lyric setting flips
    /// (so the change is visible mid-playback) and when the app returns
    /// to the foreground after suspension (LiveContainer), so the system
    /// surface never keeps a stale line.
    func refreshLockScreenMetadata() {
        guard let track = currentTrack else { return }
        applyTitleArtist()
        publishNowPlayingInfo()
        // Foreground redelivery: if the cover switches expect an
        // animated cover but the keys are missing (an earlier
        // delivery failed transiently, or the system dropped
        // them while suspended), re-run delivery now instead of
        // waiting for the next track change.
        guard #available(iOS 26.0, *) else { return }
        let settings = SettingsManager.shared
        let keys = MPNowPlayingInfoCenter.supportedAnimatedArtworkKeys
        guard !keys.isEmpty else { return }
        let expectsAnimated = settings.lockScreenAnimatedArtworkAutoPlay
            || settings.lockScreenImmersiveArtwork
        guard expectsAnimated else { return }
        let missing = keys.contains { info[$0] == nil }
        guard missing else { return }
        DiagnosticLogStore.shared.append(
            level: .warning, category: "动态封面",
            message: "回前台检测到锁屏封面键缺失，重新交付",
            detail: "歌曲：\(track.name)\n动态开关：\(settings.lockScreenAnimatedArtworkAutoPlay ? "开" : "关")，沉浸开关：\(settings.lockScreenImmersiveArtwork ? "开" : "关")", runCategory: .background)
        applyImmersiveSettingNow()
    }

    /// The Control Center uses Apple's standard title/artist/album fields.
    /// Source and resolved quality belong in the in-app player, not in the
    /// lock-screen metadata requested by Moumusic.
    func updateResolvedQuality(_ quality: String?, for track: Track) {}

    private static func fallbackArtworkURL(for track: Track, size: Int) async -> URL? {
        let query = [track.name, track.artistNames]
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        // Stage 4: the NetEase catalogue search rides the
        // funnel (the NetEase plugin supplies it; without the
        // plugin there is no fallback artwork to find).
        guard let results = try? await LXCatalogService.search(query, platform: .wy, limit: 6),
              let match = results.first(where: { $0.name == track.name }) ?? results.first else { return nil }
        return match.album.picUrl?.resizedImageURL(size)
    }

    /// Last elapsed/rate pair actually written to the system, with the
    /// write time. The system extrapolates elapsed from the rate on
    /// its own, so periodic rewrites are only needed when the rate
    /// changes or the real position drifts from the extrapolation
    /// (seek, stall, rate change mid-flight).
    private var lastElapsedWrite: (elapsed: TimeInterval, rate: Double, at: Date)?

    /// Single publish path for the music Now Playing info. The system
    /// treats the elapsed value in every write as the position *at
    /// write time* and extrapolates from there, so republishing the
    /// dictionary with a stale elapsed (the drift gate in
    /// updateElapsed deliberately leaves old values in `info` while
    /// the system's extrapolation tracks) rewinds the lock-screen /
    /// Dynamic Island / Control Center progress to that stale value
    /// on every republish — observed as the progress restarting at
    /// every lyric line. Refresh the elapsed/rate anchor from the
    /// player's real position immediately before every publish so a
    /// metadata-only update (lyric line, artwork, settings flip)
    /// never moves the progress anchor.
    private func publishNowPlayingInfo(elapsedOverride: TimeInterval? = nil) {
        if let player, currentTrack != nil {
            // 锚点与歌词同源：引擎实时位置 + 真实出声速率。
            // 粗粒度 progress 可滞后真实位置约半秒，不再供给
            // 系统面。
            let rate = player.nowPlayingAnchorRate
            let elapsed = elapsedOverride ?? player.nowPlayingAnchorElapsed
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed
            info[MPNowPlayingInfoPropertyPlaybackRate] = rate
            lastElapsedWrite = (elapsed, rate, Date())
        } else if let elapsedOverride {
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsedOverride
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        logPublishedKeyStateIfChanged()
    }

    /// seek 落地后的无条件重锚：不走 updateElapsed 的漂移
    /// 门，立即以引擎落点重写 elapsed+rate。歌词行未变化
    /// 时普通发布不会纠正锚点，续播/切链的落点必须经
    /// 这里与歌词对齐。
    func reanchor(elapsed: TimeInterval, rate: Double) {
        guard currentTrack != nil else { return }
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed
        info[MPNowPlayingInfoPropertyPlaybackRate] = rate
        applyTitleArtist()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = rate > 0 ? .playing : .paused
        lastElapsedWrite = (elapsed, rate, Date())
    }

    /// Records the animated-key state actually handed to the
    /// system whenever it changes, so a diagnostic export can
    /// prove whether the lock screen held the 3x4 dynamic cover,
    /// only the 1x1, or no animated cover at all — and when that
    /// changed.
    private func logPublishedKeyStateIfChanged() {
        guard #available(iOS 26.0, *) else { return }
        let hasPortrait = info[MPNowPlayingInfoProperty3x4AnimatedArtwork] != nil
        let hasSquare = info[MPNowPlayingInfoProperty1x1AnimatedArtwork] != nil
        let hasStatic = info[MPMediaItemPropertyArtwork] != nil
        let signature = "3x4:\(hasPortrait)|1x1:\(hasSquare)|static:\(hasStatic)"
        guard signature != lastPublishedKeySignature else { return }
        lastPublishedKeySignature = signature
        DiagnosticLogStore.shared.append(
            level: .info, category: "动态封面",
            message: "锁屏封面键状态变化",
            detail: "歌曲：\(currentTrack?.name ?? "无")\n3x4 动态封面：\(hasPortrait ? "有" : "无")，1x1 动态封面：\(hasSquare ? "有" : "无")，静态封面：\(hasStatic ? "有" : "无")", runCategory: .background)
    }

    func updateElapsed(_ elapsed: TimeInterval, rate: Double) {
        if let last = lastElapsedWrite, rate == last.rate {
            let projected = last.elapsed
                + Date().timeIntervalSince(last.at) * last.rate
            if abs(elapsed - projected) <= 1.0 { return }
        }
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed
        info[MPNowPlayingInfoPropertyPlaybackRate] = rate
        // Playback-state writes (play/pause/resume after suspension) carry
        // the current title/artist assembly along, so a resumed session
        // never shows a stale lyric line. The lyric itself only changes
        // through updateCurrentLyric's line-change guard.
        applyTitleArtist()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = rate > 0 ? .playing : .paused
        lastElapsedWrite = (elapsed, rate, Date())
    }

}

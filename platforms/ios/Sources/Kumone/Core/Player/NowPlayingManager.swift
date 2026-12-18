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

    private var artworkGeneration = UUID()
    /// Dynamic-cover generation deferred by a background cache
    /// miss; completed on the foreground return.
    private var pendingDynamicArtwork: (track: Track, image: UIImage, generation: UUID)?

    /// Foreground return: generate the dynamic cover a background
    /// handoff had to defer. No-op when nothing is pending, the
    /// track moved on, or a newer artwork generation superseded it.
    func resumePendingDynamicArtwork() {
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

    /// 当前歌曲的收藏态：与星星/行内红心共用统一判定
    /// （本地意图优先，其次官方镜像/本地收藏）。
    private func likedState(for track: Track) -> Bool {
        TrackFavoriteAction.isLiked(track)
    }

    func attach(to player: PlayerService) {
        self.player = player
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
            guard let self, let track = self.currentTrack,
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
        command.isEnabled = currentTrack != nil
        command.isActive = currentTrack.map { likedState(for: $0) } ?? false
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
    /// 静态底图是否走沉浸大图：沉浸开关与动态开关各管各的——
    /// 动态开时静态面同样是沉浸大图（动态的静态兜底），静态开
    /// 时是静态沉浸；都关才退回系统标准小封面。
    private var wantsImmersiveStaticArtwork: Bool {
        let settings = SettingsManager.shared
        return settings.lockScreenImmersiveArtwork
            || settings.lockScreenAnimatedArtworkAutoPlay
    }

    func applyImmersiveSettingNow() {
        guard let track = currentTrack else { return }
        guard let image = fullImage, fullImageKey == track.playbackKey else {
            refreshArtworkMode()
            return
        }
        artworkTask?.cancel()
        artworkGeneration = UUID()
        let generation = artworkGeneration
        deliveredArtworkSignature = nil
        let shown = wantsImmersiveStaticArtwork ? image : Self.downscaled(image, side: 256)
        info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: shown.size) { _ in shown }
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

    private static func downscaled(_ image: UIImage, side: CGFloat) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { _ in
            image.draw(in: CGRect(x: 0, y: 0, width: side, height: side))
        }
    }

    func refreshArtworkMode() {
        guard let track = currentTrack else { return }
        artworkTask?.cancel()
        artworkGeneration = UUID()
        let generation = artworkGeneration
        // Always fetch the large cover: the "off" look is just a downscaled copy, so flipping the
        // switch never has to wait for a download.
        let artworkSize = 1024
        let imageStarted = Date()
        artworkTask = Task { [weak self] in
            let url: URL?
            if let directURL = track.album.picUrl?.resizedImageURL(artworkSize) {
                url = directURL
            } else {
                url = await Self.fallbackArtworkURL(for: track, size: artworkSize)
            }
            // Forced immersive cover: retry a failed download once, then fall back to a
            // generated cover so every track still gets full-size (and animated) artwork.
            var fetched: UIImage?
            if let url { fetched = await ImageCache.shared.image(for: url) }
            if fetched == nil, url != nil, !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                if let url { fetched = await ImageCache.shared.image(for: url) }
            }
            guard !Task.isCancelled, let self, self.artworkGeneration == generation,
                  self.currentTrack?.playbackKey == track.playbackKey else { return }
            DiagnosticLogStore.shared.append(level: .info, category: "动态封面", message: "封面图片获取完成", detail: "歌曲：\(track.name)\n来源：\(fetched == nil ? "生成占位图" : "图片缓存/下载")\n图片获取耗时：\(String(format: "%.2f", Date().timeIntervalSince(imageStarted)))s")
            let loaded = fetched ?? Self.placeholderArtwork(for: track)
            // Video covers (16:9) are center-cropped so the system player shows a square cover.
            let image: UIImage = {
                let w = loaded.size.width, h = loaded.size.height
                guard w > 0, h > 0, abs(w - h) / max(w, h) > 0.03, let cg = loaded.cgImage else { return loaded }
                let s = loaded.scale
                let side = min(w, h) * s
                let rect = CGRect(x: (w * s - side) / 2, y: (h * s - side) / 2, width: side, height: side)
                guard let cropped = cg.cropping(to: rect) else { return loaded }
                return UIImage(cgImage: cropped, scale: s, orientation: loaded.imageOrientation)
            }()
            self.fullImage = image
            self.fullImageKey = track.playbackKey
            let shown = wantsImmersiveStaticArtwork ? image : Self.downscaled(image, side: 256)
            let artwork = MPMediaItemArtwork(boundsSize: shown.size) { _ in shown }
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
        // the resolver's real-cover path runs cache-only (queries,
        // downloads and exports defer to the foreground instead
        // of heating the phone behind the lock screen), but the
        // synthetic fallback still leases or renders locally —
        // the lock screen is its only consumer, so deferring it
        // left background track changes without a dynamic cover.
        let appInForeground: Bool = {
            #if os(iOS)
            UIApplication.shared.applicationState == .active
            #else
            true
            #endif
        }()
        // 切歌分片（#138 P8）：前台时动态封面合成延
        // 后到出声后分片执行（静态封面已先行发布，
        // 锁屏不空缺），不与切歌帧抢 CPU；后台口径
        // 不变（#135：合成后台照常，锁屏是唯一消费
        // 者）。合成内容、缓存与交付口径不变。
        if appInForeground {
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled, artworkGeneration == generation,
                  currentTrack?.playbackKey == track.playbackKey,
                  settings.lockScreenAnimatedArtworkAutoPlay else { return }
        }
        var resolved = await DynamicCoverResolver.artworks(
            for: track,
            fallbackImage: image,
            lowResolution: settings.lockScreenAnimatedArtworkLowResolution,
            cacheOnly: !appInForeground
        )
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
            ].joined(separator: "\n")
        )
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
                    detail: "歌曲：\(track.name)，锁屏先用静态呈现")
            } else if !appInForeground {
                artworkTask = Task { [weak self] in
                    await self?.applyAnimatedArtwork(image: image, track: track, generation: generation)
                }
            }
            // Dynamic generation failed outright: keep the
            // immersive presentation via the static immersive
            // cover when its switch is on, rather than dropping
            // to the plain static face until the next play.
            if settings.lockScreenImmersiveArtwork {
                await applyStaticImmersiveFallback(image: image, track: track,
                                                   generation: generation, keys: keys)
            } else {
                publishNowPlayingInfo()
            }
            // Keep the prefetch chain alive even when this track
            // could not be delivered: the next track's cover is
            // warmed during this one's last 30 seconds regardless.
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
        let realIncomplete = resolved.realVariantNames.count < keys.count
        if !foregroundNow, writtenKeys.count < keys.count || realIncomplete {
            pendingDynamicArtwork = (track: track, image: image, generation: generation)
        } else if foregroundNow, !appInForeground, realIncomplete {
            artworkTask = Task { [weak self] in
                await self?.applyAnimatedArtwork(image: image, track: track, generation: generation)
            }
        }
        scheduleNextTrackPrefetch()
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
                detail: "歌曲：\(track.name)\n下次播放会重新尝试动态封面")
        }
        publishNowPlayingInfo()
    }

    /// Warms the next track's dynamic cover while the current one
    /// plays, so a track change delivers from cache. Runs only
    /// with the dynamic switch on; the resolver keeps just the
    /// newest prefetch alive.
    private func scheduleNextTrackPrefetch() {
        guard #available(iOS 26.0, *),
              SettingsManager.shared.lockScreenAnimatedArtworkAutoPlay,
              let next = player?.naturalNextTrack,
              next.playbackKey != currentTrack?.playbackKey else { return }
        let generation = artworkGeneration
        let lowResolution = SettingsManager.shared.lockScreenAnimatedArtworkLowResolution
        Task { [weak self] in
            // 后台把下一首预取延后到当前曲目最后 30 秒：
            // 此前切歌后立即全量生成（下载+双变体导出），
            // 与 LX 预解析、歌词拉取叠加成突发热源。延后
            // 后仍在切歌前完成交付，锁屏体验不变。
            #if os(iOS)
            if UIApplication.shared.applicationState == .background,
               let player = self?.player, player.duration > 0 {
                let remaining = player.duration - player.livePlaybackTime
                if remaining > 30 {
                    try? await Task.sleep(for: .seconds(remaining - 30))
                }
            }
            #endif
            guard let self, !Task.isCancelled,
                  self.artworkGeneration == generation else { return }
            var fetched: UIImage?
            if let url = next.album.picUrl?.resizedImageURL(1024) {
                fetched = await ImageCache.shared.image(for: url)
            }
            guard !Task.isCancelled,
                  self.artworkGeneration == generation else { return }
            #if os(iOS)
            let inBackground = UIApplication.shared.applicationState == .background
            #else
            let inBackground = false
            #endif
            DynamicCoverResolver.prefetch(for: next,
                                          fallbackImage: fetched ?? Self.placeholderArtwork(for: next),
                                          lowResolution: lowResolution,
                                          cacheOnly: inBackground)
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
            // 都关：系统标准小封面（静态面已按 256 发布），
            // animated 键已在 applyAnimatedArtwork 入口清除。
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
                ].joined(separator: "\n")
            )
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
                ].joined(separator: "\n")
            )
        }
        publishNowPlayingInfo()
    }

    #if os(iOS)
    /// 沉浸静态或动态任一开启：high-resolution cover for every track;
    /// 都关：small standard cover only.
    private var lockScreenArtworkSize: Int {
        wantsImmersiveStaticArtwork ? 1024 : 256
    }

    /// A generated square cover (track-tinted gradient with the first letter) for songs
    /// without a usable picture.
    private static func placeholderArtwork(for track: Track) -> UIImage {
        let seed = abs((track.name + track.artistNames).unicodeScalars.reduce(5381) { ($0 &* 33) &+ Int($1.value) })
        let hue = Double(seed % 360) / 360
        let size = CGSize(width: 1024, height: 1024)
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
                .font: AppFont.uiFont(size: 460, weight: .bold),
                .foregroundColor: UIColor.white.withAlphaComponent(0.85)
            ]
            let text = NSAttributedString(string: initial, attributes: attributes)
            let textSize = text.size()
            text.draw(at: CGPoint(x: (size.width - textSize.width) / 2, y: (size.height - textSize.height) / 2))
        }
    }
    #else
    private var lockScreenArtworkSize: Int { 1024 }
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
            detail: "歌曲：\(track.name)\n动态开关：\(settings.lockScreenAnimatedArtworkAutoPlay ? "开" : "关")，沉浸开关：\(settings.lockScreenImmersiveArtwork ? "开" : "关")")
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
        guard let result = try? await NeteaseAPI.search(query, type: .songs, limit: 6),
              let match = result.songs?.first(where: { $0.name == track.name }) ?? result.songs?.first else { return nil }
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
            detail: "歌曲：\(currentTrack?.name ?? "无")\n3x4 动态封面：\(hasPortrait ? "有" : "无")，1x1 动态封面：\(hasSquare ? "有" : "无")，静态封面：\(hasStatic ? "有" : "无")")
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

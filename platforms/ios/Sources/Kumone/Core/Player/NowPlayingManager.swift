import Foundation
import MediaPlayer
import Combine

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

    private var favoritesObservation: AnyCancellable?
    private var artworkGeneration = UUID()

    private init() {
        favoritesObservation = FavoritesStore.shared.$tracks.sink { [weak self] tracks in
            guard let self else { return }
            let command = MPRemoteCommandCenter.shared().likeCommand
            command.isActive = self.currentTrack.map { track in
                tracks.contains { $0.playbackKey == track.playbackKey }
            } ?? false
        }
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

        center.likeCommand.localizedTitle = "本地收藏"
        center.likeCommand.addTarget { [weak self] event in
            guard let self, let track = self.currentTrack,
                  let event = event as? MPFeedbackCommandEvent else { return .noActionableNowPlayingItem }
            // MPFeedbackCommandEvent reports whether this request negates the like.
            let target = !event.isNegative
            if FavoritesStore.shared.contains(track) != target {
                FavoritesStore.shared.toggle(track)
            }
            self.refreshLikeState()
            return .success
        }
        refreshLikeState()
    }

    /// Reflects the current track's hearted state on the like command.
    func refreshLikeState() {
        let command = MPRemoteCommandCenter.shared().likeCommand
        command.isEnabled = currentTrack != nil
        command.isActive = currentTrack.map { FavoritesStore.shared.contains($0) } ?? false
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
        applyTitleArtist()
        publishNowPlayingInfo(elapsedOverride: sameTrack ? nil : 0)
        // Restoring metadata must not pretend that a terminated/paused app is
        // already playing. This keeps Apple's default Play affordance visible
        // and lets the next remote Play command resume the saved track.
        MPNowPlayingInfoCenter.default().playbackState = player?.isPlaying == true ? .playing : .paused
        refreshLikeState()

        refreshArtworkMode()
        if let player {
            // Duration corrections keep the real position in the
            // widget snapshot too, not just the system anchor.
            player.publishWidgetSnapshot(elapsed: sameTrack ? player.progress : 0,
                                         duration: duration)
        } else {
            WidgetPlaybackBridge.publish(
                title: track.name,
                artist: track.artistNames,
                playing: false,
                coverURL: track.album.picUrl,
                elapsed: 0,
                duration: duration
            )
        }
        if let pic = track.album.picUrl, let url = pic.resizedImageURL(360) {
            Task { await WidgetPlaybackBridge.storeCover(from: url) }
        } else {
            WidgetPlaybackBridge.publishCover(nil)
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
        let shown = wantsImmersiveStaticArtwork ? image : Self.downscaled(image, side: 256)
        info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: shown.size) { _ in shown }
        // Clear the animated keys synchronously whenever the animated
        // switch is off, so the write below never republishes a stale
        // loop while the async re-apply is still in flight. The
        // animated switch alone gates the animated artwork; the
        // immersive (static) switch no longer blocks it.
        if #available(iOS 26.0, *),
           !SettingsManager.shared.lockScreenAnimatedArtworkAutoPlay {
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
    private func applyAnimatedArtwork(image: UIImage, track: Track, generation: UUID) async {
        guard #available(iOS 26.0, *), !Task.isCancelled,
              artworkGeneration == generation else { return }
        let started = Date()
        let keys = MPNowPlayingInfoCenter.supportedAnimatedArtworkKeys
        for key in keys { info[key] = nil }
        let settings = SettingsManager.shared
        // 动态封面只由动态开关控制：单独开启即可生成与挂载，
        // 不再要求沉浸式（静态）开关同时开启。
        guard settings.lockScreenAnimatedArtworkAutoPlay else {
            // 动态关：沉浸（静态）开关单独决定静态沉浸封面，
            // 与动态封面管线完全独立（见 StaticImmersiveArtwork）。
            await applyStaticImmersiveArtwork(image: image, track: track,
                                              generation: generation, keys: keys)
            return
        }
        // One resolver for the whole dynamic cover: real provider
        // covers first (NetEase, then QQ), synthetic loop from the
        // static cover when a track has none. Revalidate generation /
        // track / switches before publishing.
        let resolved = await DynamicCoverResolver.artworks(
            for: track,
            fallbackImage: image,
            lowResolution: settings.lockScreenAnimatedArtworkLowResolution
        )
        guard !Task.isCancelled, artworkGeneration == generation,
              currentTrack?.playbackKey == track.playbackKey,
              settings.lockScreenAnimatedArtworkAutoPlay else { return }
        let artworks = resolved.artworks
        let artworkSource = resolved.usedRealCover ? "真动态封面（平台发布）" : "合成动态封面（静态图循环）"
        // Publish under the official constants only, and only where the
        // system declares support; DynamicCoverResolver keys its
        // results by these same constants.
        let supported = Set(keys)
        if let artwork = artworks[MPNowPlayingInfoProperty3x4AnimatedArtwork],
           supported.contains(MPNowPlayingInfoProperty3x4AnimatedArtwork) {
            info[MPNowPlayingInfoProperty3x4AnimatedArtwork] = artwork
        }
        if let artwork = artworks[MPNowPlayingInfoProperty1x1AnimatedArtwork],
           supported.contains(MPNowPlayingInfoProperty1x1AnimatedArtwork) {
            info[MPNowPlayingInfoProperty1x1AnimatedArtwork] = artwork
        }
        DiagnosticLogStore.shared.append(
            level: artworks.isEmpty ? .warning : .info,
            category: "动态封面",
            message: artworks.isEmpty ? "动态封面未生成，锁屏只显示静态封面" : "动态封面已交给系统",
            detail: [
                "歌曲：\(track.name)",
                "封面来源：\(artworks.isEmpty ? "无（未生成）" : artworkSource)",
                "生成/缓存耗时：\(String(format: "%.2f", Date().timeIntervalSince(started)))s",
                "系统支持：\(keys.isEmpty ? "无（当前系统不支持动态封面）" : keys.joined(separator: ", "))",
                "已生成：\(artworks.isEmpty ? "无" : artworks.keys.sorted().joined(separator: ", "))",
                "低分辨率：\(settings.lockScreenAnimatedArtworkLowResolution ? "是" : "否")"
            ].joined(separator: "\n")
        )
        publishNowPlayingInfo()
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
                .font: UIFont.systemFont(ofSize: 460, weight: .bold),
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
        guard currentTrack != nil else { return }
        applyTitleArtist()
        publishNowPlayingInfo()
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
            let rate = player.isPlaying ? Double(player.playbackRate) : 0
            let elapsed = elapsedOverride ?? player.progress
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed
            info[MPNowPlayingInfoPropertyPlaybackRate] = rate
            lastElapsedWrite = (elapsed, rate, Date())
        } else if let elapsedOverride {
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsedOverride
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    func updateElapsed(_ elapsed: TimeInterval, rate: Double) {
        // The widget snapshot has its own 5 s gate; run it even when
        // the system write below is skipped as redundant.
        publishWidgetProgress(elapsed, rate: rate)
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

    private var lastWidgetElapsed: TimeInterval = -1
    private var lastWidgetPlaying = false

    /// The widget reads a snapshot, not the live player. Writing every second
    /// would reload the timeline constantly, so only state changes and a few
    /// seconds of progress get through.
    private func publishWidgetProgress(_ elapsed: TimeInterval, rate: Double) {
        guard let player, player.currentTrack != nil else { return }
        let playing = rate > 0
        let jumped = lastWidgetElapsed < 0 || abs(elapsed - lastWidgetElapsed) >= 5
        guard playing != lastWidgetPlaying || jumped else { return }
        lastWidgetElapsed = elapsed
        lastWidgetPlaying = playing
        player.publishWidgetSnapshot(elapsed: elapsed, duration: player.duration)
    }
}

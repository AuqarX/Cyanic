import SwiftUI
#if os(iOS)
import UIKit
#endif

/// 播放页背景层（#139 自 NowPlayingView.swift 机械拆分，行为不变）：
/// 背景组装、封面加载与取色渐变背景。

extension NowPlayingView {

    // MARK: - Backdrop

    #if os(iOS)
    /// 壁纸同步到播放页的有效值，与设置页合并开关的
    /// 读取口径一致：动态壁纸启用时以动态的同步值为
    /// 准，否则以静态壁纸的为准。背景判定走有效值，
    /// 存量数据（动态关同步、静态开同步）下开关显示
    /// 关时静态壁纸也不再同步进来。
    /// internal：NowPlayingView 的舞台生效判定同读此值
    /// （壁纸优先时舞台不生效，#131 背景优先级）。
    var effectiveWallpaperSyncToPlayer: Bool {
        dynamicWallpaper.isEnabled
            ? dynamicWallpaper.syncToPlayer
            : backgroundStore.syncToPlayer
    }
    #endif

    var backdrop: some View {
        // 非嵌入背景优先级（#131）：动态壁纸（同步到播放页）>
        // 静态壁纸（同步到播放页）> MeloX 播放器背景；
        // macOS 保持取色渐变 artworkBackdrop 不变。
        GeometryReader { _ in
            ZStack {
                Color.black
    #if os(iOS)
                if dynamicWallpaper.isEnabled, effectiveWallpaperSyncToPlayer {
                    MoumusicDynamicWallpaperView(
                        kind: dynamicWallpaper.kind,
                        speed: dynamicWallpaper.speed,
                        intensity: dynamicWallpaper.intensity
                    )
                    .overlay(Color.black.opacity(0.18).ignoresSafeArea())
                } else if !dynamicWallpaper.isEnabled, effectiveWallpaperSyncToPlayer, let image = backgroundStore.image(for: colorScheme) {
                    MoumusicWallpaperView(
                        image: image,
                        blurRadius: backgroundStore.blurRadius,
                        dimAmount: 0.32
                    )
                } else {
                    // 壁纸同步关闭时走 MeloX 播放器背景（#131）：
                    // 样式/画质/动态/响应全部由 AppSettings 驱动。
                    MeloXPlayerBackgroundView(
                        artworkImage: artworkImage,
                        artworkKey: artworkPlaybackKey,
                        isBehindLyrics: showLyricsOnMobile,
                        isPlaying: player.isPlaying,
                        seedColors: colors
                    )
                    .equatable()
                }
    #else
                artworkBackdrop
    #endif
            }
        }
        .ignoresSafeArea()
        .gatedAnimation(Theme.Animation.ambient, value: colors)
    }

    var artworkBackdrop: some View {
        ArtworkBackdropView(colors: colors, isPlaying: player.isPlaying)
            .equatable()
    }

    func loadArtwork() async {
        guard let track = player.currentTrack else {
            return
        }
        let playbackKey = track.playbackKey
        // 切歌先同步种子（#112）：新曲封面先以内存缓存
        // （768 或迷你栏 128 变体）立即上图，不再先置空
        // 等异步到达，避免呈现/切歌瞬间占位跳变；无种子
        // 时才置空回退占位。下方异步加载 768 裁方版
        // 到达后替换。
        if artworkPlaybackKey != playbackKey {
            if let seed = Self.seedArtwork() {
                artworkImage = seed.image
                artworkPlaybackKey = seed.key
                colors = seed.colors
            } else {
                artworkImage = nil
                artworkPlaybackKey = nil
                colors = .fallback
            }
        }
        var urlString = track.album.picUrl
        if urlString == nil {
            let query = [track.name, track.artistNames].filter { !$0.isEmpty }.joined(separator: " ")
            if let result = try? await NeteaseAPI.search(query, type: .songs, limit: 6),
               let match = result.songs?.first(where: { $0.name == track.name }) ?? result.songs?.first {
                urlString = match.album.picUrl
            }
        }
        guard let urlString, let url = urlString.resizedImageURL(768) else {
            return
        }
        if let loaded = await ImageCache.shared.image(for: url) {
            guard player.currentTrack?.playbackKey == playbackKey else { return }
            // Wide video covers (e.g. 16:9) are center-cropped to a
            // square so they never overflow the artwork slot.
            let image: PlatformImage = {
                #if os(iOS)
                let w = loaded.size.width, h = loaded.size.height
                guard w > 0, h > 0, abs(w - h) / max(w, h) > 0.03,
                      let cg = loaded.cgImage else { return loaded }
                let s = loaded.scale
                let side = min(w, h) * s
                let rect = CGRect(x: (w * s - side) / 2, y: (h * s - side) / 2, width: side, height: side)
                guard let cropped = cg.cropping(to: rect) else { return loaded }
                return UIImage(cgImage: cropped, scale: s, orientation: loaded.imageOrientation)
                #else
                return loaded
                #endif
            }()
            artworkImage = image
            artworkPlaybackKey = playbackKey
            colors = ArtworkPalette.extract(from: image, cacheKey: urlString)
            // 预热流动光影色板缓存（#139 背景两态
            // 修复）：图片落地即后台提取 3×3 色板，
            // 背景 task 运行时多半已命中缓存，封面态
            // 与歌词态同源同色、无跳变等待。
            Task {
                _ = await FlowingLightPaletteExtractor.shared
                    .palette(for: image.cgImageRef, key: playbackKey)
            }
        }
    }

}

/// macOS 取色渐变背景（#136 Equatable 隔离）：输入
/// 只有取色与播放态，进度/歌词发布不触发重算。
private struct ArtworkBackdropView: View, Equatable {
    let colors: ArtworkColors
    let isPlaying: Bool

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [colors.primary, colors.secondary],
                startPoint: .topLeading, endPoint: .bottomTrailing
            )
            #if os(iOS)
            MoumusicAmbientGlow(
                colors: colors,
                isPlaying: isPlaying
            )
            #endif
            RadialGradient(
                colors: [.white.opacity(0.12), .clear],
                center: .topLeading, startRadius: 0, endRadius: 700
            )
            LinearGradient(
                colors: [.clear, .black.opacity(0.35)],
                startPoint: .top, endPoint: .bottom
            )
        }
    }
}

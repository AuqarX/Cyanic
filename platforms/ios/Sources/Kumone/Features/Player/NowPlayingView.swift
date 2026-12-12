import SwiftUI
#if os(iOS)
import MediaPlayer
import UIKit
#endif

/// Immersive full-window now-playing page: artwork-tinted gradient backdrop,
/// large artwork on the left, big synced lyrics on the right.

struct NowPlayingView: View {
    /// iPad 双栏布局把播放页嵌进右栏常驻显示：只铺底色和唱片架，
    /// 不再占满窗口、不再显示关闭按钮。
    var embedded = false
    /// iPad 双栏里功能栏收起后，右侧播放页占满整窗：半屏与全屏各用一套版式。
    var fillsWindow = false

    private enum ActiveSheet: String, Identifiable {
        case quality
        case comments
        case lyricsOptions
        case downloads
        case addToPlaylist
        case lyricPoster
        case customCover

        var id: String { rawValue }
    }

    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var lyricsCursor = PlayerService.shared.lyricsCursor
    @EnvironmentObject private var settings: SettingsManager
    @ObservedObject private var favorites = FavoritesStore.shared
    #if os(iOS)
    @ObservedObject private var backgroundStore = BackgroundImageStore.shared
    @ObservedObject private var customCovers = CustomSongCoverStore.shared
    private var customCoverView: AnyView? {
        if let entry = customCovers.entry(for: player.currentTrack) {
            return AnyView(CustomCoverMedia(entry: entry))
        }
        return nil
    }
    @ObservedObject private var dynamicWallpaper = DynamicWallpaperStore.shared
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var playerAmbience = PlayerAmbienceStore.shared
    @Environment(\.dismissNowPlayingAction) private var dismissNowPlayingAction
    @Environment(\.nowPlayingMorphProgress) private var morphProgress
    @Environment(\.nowPlayingMorphActive) private var morphActive
    @Environment(\.nowPlayingMorphDragging) private var morphDragging
    #endif

    @State private var artworkImage: PlatformImage?
    @State private var artworkPlaybackKey: String?
    @State private var colors: ArtworkColors = .fallback
    @State private var showLyricsOnMobile = false
    @State private var activeSheet: ActiveSheet?
    @State private var airPlayRequest = 0
    #if os(iOS)
    @ObservedObject private var playerLayout = PlayerLayoutStore.shared
    #endif
    #if os(iOS)
    @State private var showQueueOnMobile = false
    /// 唱片架当前聚焦（滑动选中）的曲目下标：只换标题/歌词，不播放。
    @State private var shelfFocus: Int?
    /// 聚焦到非当前播放曲目时，单独取一份歌词做预览。
    @State private var shelfFocusLyrics: [Int: ParsedLyrics] = [:]
    @State private var shelfFocusLoading: Set<Int> = []
    #endif

    var body: some View {
        GeometryReader { geo in
            let isCompact = geo.size.width < 720
            let phoneLandscape = isPhoneLandscape(size: geo.size)
            ZStack {
                if embedded {
                    #if os(iOS)
                    if settings.nowPlayingMode == .shelf {
                        shelfBackdrop
                    } else {
                        artworkBackdrop
                    }
                    #else
                    artworkBackdrop
                    #endif
                } else {
                    backdrop
                }

                Group {
                    #if os(iOS)
                    // 唱片架按实际容器适配方向，兼容旋转和 iPad 分屏。
                    if settings.nowPlayingMode == .shelf {
                        shelfLandscapeLayout(size: geo.size)
                    } else if phoneLandscape {
                        phoneLandscapeLayout(size: geo.size)
                    } else if embedded && !fillsWindow {
                        padPaneLayout(size: geo.size)
                    } else if isCompact {
                        compactLayout(size: geo.size)
                    } else {
                        wideLayout(size: geo.size)
                    }
                    #else
                    if phoneLandscape {
                        phoneLandscapeLayout(size: geo.size)
                    } else if isCompact {
                        compactLayout(size: geo.size)
                    } else {
                        regularLayout(size: geo.size)
                    }
                    #endif
                }
                // 形变：唱片架/黑胶无 hero 落点，内容在后段整体
                // 淡入；其余模式靠 hero + 控件/歌词各自的淡入。
                .opacity(morphContentOpacity)
            }
            // Pin to the screen width so an intrinsically-wide child can never
            // stretch the ZStack and push the corner overlays off-screen.
            .frame(width: geo.size.width, height: geo.size.height)
            #if os(iOS)
            // 形变拖动期间冻结全部滚动（歌词列、唱片架），收回
            // 手势在形变层按起始位置分流，不再全屏抢拖动。
            .scrollDisabled(morphActive && morphDragging)
            #endif
            .overlay(alignment: .topLeading) {
                if !embedded, showsClassicChrome(isCompact: isCompact) || settings.nowPlayingMode == .shelf {
                    Button {
                        close()
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 36)
                            .background(.white.opacity(0.14), in: Circle())
                    }
                    .buttonStyle(.pressable)
                    .padding(.top, chromeTopPadding)
                    .padding(.leading, 20)
                    .nowPlayingMorphControlsFade()
                }
            }
            .overlay(alignment: .topTrailing) {
                HStack(spacing: 8) {
                    if isCompact, showsClassicChrome(isCompact: isCompact) {
                        Button {
                            withAnimation(AppAnimation.standard) {
                                showLyricsOnMobile.toggle()
                            }
                        } label: {
                            Image(systemName: showLyricsOnMobile ? "music.note" : "quote.bubble")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(showLyricsOnMobile ? Theme.accent : .white)
                                .frame(width: 36, height: 36)
                                .background(.white.opacity(0.14), in: Circle())
                        }
                        .buttonStyle(.pressable)
                    }

                    if !(isCompact && settings.nowPlayingMode == .immersive) {
                        nowPlayingMoreMenu
                    }
                }
                .padding(.top, chromeTopPadding)
                .padding(.trailing, 20)
                .nowPlayingMorphControlsFade()
            }
            #if os(iOS)
            .overlay {
                if settings.nowPlayingMode == .minimal && showQueueOnMobile {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { showQueueOnMobile = false }
                        .accessibilityLabel("关闭播放列表")
                        .accessibilityAddTraits(.isButton)
                }
            }
            // 人声分离推子：只在这个设置打开时出现，贴在播放器右侧。
            // 唱片架模式改用底部的横向推子，这里不再叠加竖版。
            .overlay(alignment: .trailing) {
                if settings.vocalSeparationEnabled, settings.nowPlayingMode != .shelf, !embedded {
                    VocalSeparationControl()
                        .padding(.trailing, 8)
                        .nowPlayingMorphControlsFade()
                }
            }
            #endif
        }
        #if os(macOS)
        // The window toolbar is hidden while this page is up, but SwiftUI keeps
        // reserving its safe area, which pushed the whole immersive layout —
        // close button included — a toolbar's height down from the window top.
        // iOS keeps its safe area: there the inset is the status bar / notch.
        .ignoresSafeArea()
        #else
        .ignoresSafeArea(.container, edges: settings.nowPlayingMode == .shelf ? .horizontal : [])
        #endif
        // 嵌入 iPad 右栏时不强制整窗深色，否则左侧功能栏会跟着一起变暗。
        .preferredColorScheme(embedded ? nil : .dark)
        .task(id: player.currentTrack?.playbackKey) {
            await loadArtwork()
        }
        #if os(iOS)
        .onAppear {
            syncModePresentation()
            updateShelfOrientation()
        }
        .onChange(of: settings.nowPlayingMode) { _ in
            syncModePresentation()
            updateShelfOrientation()
        }
        .onDisappear {
            ShelfOrientation.unlock()
        }
        .onChange(of: player.currentTrack?.id) { _ in
            if settings.nowPlayingMode == .minimal {
                showLyricsOnMobile = false
            }
        }
        .onChange(of: activeSheet) { _ in reportMorphDismissBlock() }
        .onChange(of: showQueueOnMobile) { _ in reportMorphDismissBlock() }
        .onDisappear {
            NowPlayingMorphStore.shared.setPlayerOverlayBlocksDismiss(false)
        }
        #endif
        #if os(macOS)
        .onExitCommand {
            close()
        }
        #endif
        // One item-driven sheet prevents SwiftUI from trying to present
        // several sheets in the same update when the user taps transport,
        // comments and quality controls quickly in succession.
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .quality:
                QualityPickerSheet()
                    .environmentObject(player)
                    .environmentObject(settings)
            case .comments:
                if let track = player.currentTrack {
                    SongCommentsSheet(track: track)
                } else {
                    EmptyView()
                }
            case .lyricsOptions:
                LyricPresentationSheet()
                    .environmentObject(player)
                    .environmentObject(settings)
            case .downloads:
                #if os(iOS)
                if let track = player.currentTrack {
                    DownloadOptionsSheet(tracks: [track])
                } else {
                    EmptyView()
                }
                #else
                EmptyView()
                #endif
            case .addToPlaylist:
                if let track = player.currentTrack {
                    AddToPlaylistSheet(track: track)
                } else {
                    EmptyView()
                }
            case .lyricPoster:
                #if os(iOS)
                if let track = player.currentTrack {
                    LyricPosterSheet(track: track, lyrics: player.lyrics?.lines ?? [], currentTime: player.lyricsCursor.playbackTime)
                } else {
                    EmptyView()
                }
                #else
                EmptyView()
                #endif
            case .customCover:
                #if os(iOS)
                if let track = player.currentTrack {
                    CustomCoverPickerSheet(track: track)
                } else {
                    EmptyView()
                }
                #else
                EmptyView()
                #endif
            }
        }
    }

    private var hasLyricsColumn: Bool {
        if let lyrics = player.lyrics, !lyrics.isEmpty { return true }
        return player.lyrics == nil // still loading — keep layout stable
    }

    /// 形变内容淡入：唱片架整面形变、黑胶转盘在后段淡入
    /// （hero 落到中心圆后交叉淡化）；其余模式恒 1，靠 hero 与
    /// 控件/歌词的分组淡入完成形变。
    private var morphContentOpacity: CGFloat {
        #if os(iOS)
        guard morphActive else { return 1 }
        switch settings.nowPlayingMode {
        case .shelf, .vinyl:
            return NowPlayingMorphMath.smoothstep(
                0.5, 1, NowPlayingMorphMath.clamp(morphProgress)
            )
        default:
            return 1
        }
        #else
        return 1
        #endif
    }

    #if os(iOS)
    /// sheet / 队列 overlay 打开时禁用形变收回手势。
    private func reportMorphDismissBlock() {
        NowPlayingMorphStore.shared.setPlayerOverlayBlocksDismiss(
            activeSheet != nil || showQueueOnMobile
        )
    }
    #endif

    private func close() {
        #if os(iOS)
        if let dismissNowPlayingAction {
            dismissNowPlayingAction()
        } else {
            withAnimation(NowPlayingPresentationMetrics.presentationAnimation) {
                player.showNowPlaying = false
            }
        }
        #else
        player.showNowPlaying = false
        #endif
    }

    private func showsClassicChrome(isCompact: Bool) -> Bool {
        #if os(iOS)
        return !isCompact || settings.nowPlayingMode == .classic
        #else
        return true
        #endif
    }



    // MARK: - Backdrop

    private var backdrop: some View {
        ZStack {
            Color.black
#if os(iOS)
            if dynamicWallpaper.isEnabled, dynamicWallpaper.syncToPlayer {
                MoumusicDynamicWallpaperView(
                    kind: dynamicWallpaper.kind,
                    speed: dynamicWallpaper.speed,
                    intensity: dynamicWallpaper.intensity
                )
                .overlay(Color.black.opacity(0.18).ignoresSafeArea())
            } else if backgroundStore.syncToPlayer, let image = backgroundStore.image(for: colorScheme) {
                MoumusicWallpaperView(
                    image: image,
                    blurRadius: backgroundStore.blurRadius,
                    dimAmount: 0.32
                )
            } else {
                artworkBackdrop
            }
#else
            artworkBackdrop
#endif
        }
        .ignoresSafeArea()
        .animation(.easeInOut(duration: 0.8), value: colors)
    }

    private var artworkBackdrop: some View {
        ZStack {
            LinearGradient(
                colors: [colors.primary, colors.secondary],
                startPoint: .topLeading, endPoint: .bottomTrailing
            )
            #if os(iOS)
            MoumusicAmbientGlow(
                colors: colors,
                isPlaying: player.isPlaying,
                isEnabled: playerAmbience.isEnabled,
                breath: playerAmbience.breath,
                dustMode: playerAmbience.dustMode,
                dustDensity: playerAmbience.dustDensity,
                dustSize: playerAmbience.dustSize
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

    /// 唱片架背景：像网页预览一样，用当前封面做大幅模糊底图，
    /// 再压暗四周，让立着的唱片成为画面主体。
    private var shelfBackdrop: some View {
        // 浅色模式（iPad 常驻播放器）把底色抬到中灰，避免整块近黑与左侧
        // 浅色功能栏形成生硬的明暗断层；深色模式保持原来的沉浸黑。
        #if os(iOS)
        let isLight = colorScheme == .light
        #else
        let isLight = false
        #endif
        return ZStack {
            isLight ? Color(white: 0.34) : Color.black
            if let artworkImage {
                Image(platformImage: artworkImage)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .scaleEffect(1.18)
                    .blur(radius: 64, opaque: true)
                    .opacity(isLight ? 0.5 : 0.9)
            }
            RadialGradient(
                colors: isLight
                    ? [.white.opacity(0.06), .black.opacity(0.20), .black.opacity(0.55)]
                    : [.black.opacity(0.02), .black.opacity(0.42), .black.opacity(0.80)],
                center: .center, startRadius: 40, endRadius: 640
            )
            LinearGradient(
                colors: isLight
                    ? [.black.opacity(0.30), .white.opacity(0.12), .black.opacity(0.50)]
                    : [.black.opacity(0.58), .black.opacity(0.12), .black.opacity(0.90)],
                startPoint: .top, endPoint: .bottom
            )
        }
        .clipped()
        .ignoresSafeArea()
    }

    private func loadArtwork() async {
        artworkImage = nil
        artworkPlaybackKey = nil
        colors = .fallback
        #if os(iOS)
        NowPlayingMorphStore.shared.reportArtworkImage(nil, playbackKey: nil)
        #endif
        guard let track = player.currentTrack else {
            return
        }
        let playbackKey = track.playbackKey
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
            // Video covers (e.g. Bilibili 16:9) are center-cropped to a
            // square so they never overflow the artwork slot.
            let image: UIImage = {
                let w = loaded.size.width, h = loaded.size.height
                guard w > 0, h > 0, abs(w - h) / max(w, h) > 0.03,
                      let cg = loaded.cgImage else { return loaded }
                let s = loaded.scale
                let side = min(w, h) * s
                let rect = CGRect(x: (w * s - side) / 2, y: (h * s - side) / 2, width: side, height: side)
                guard let cropped = cg.cropping(to: rect) else { return loaded }
                return UIImage(cgImage: cropped, scale: s, orientation: loaded.imageOrientation)
            }()
            artworkImage = image
            artworkPlaybackKey = playbackKey
            colors = ArtworkPalette.extract(from: image, cacheKey: urlString)
            #if os(iOS)
            // hero 封面与本体共用同一份 768 图，形变不闪不糊。
            NowPlayingMorphStore.shared.reportArtworkImage(image, playbackKey: playbackKey)
            #endif
        }
    }

    // MARK: - Layouts

    @ViewBuilder
    private func phoneLandscapeLayout(size: CGSize) -> some View {
        // Landscape iPhones have very little vertical space.  Keep the
        // title, content and transport areas bounded instead of allowing a
        // maxHeight spacer to push the controls below the visual centre.
        let headerHeight: CGFloat = 48
        let controlsHeight: CGFloat = 72
        let verticalSpacing: CGFloat = 8
        let contentHeight = max(
            132,
            size.height - headerHeight - controlsHeight - verticalSpacing * 3 - 16
        )
        let artworkSize = min(156, max(108, contentHeight - 18))

        VStack(spacing: verticalSpacing) {
            // All compact modes use this same title position.  It remains
            // stable when lyrics are toggled and when the device rotates.
            landscapeTrackHeader
                .frame(height: headerHeight, alignment: .leading)

            HStack(alignment: .center, spacing: 18) {
                artworkView(size: artworkSize)
                    .frame(maxWidth: .infinity, alignment: .center)

                if hasLyricsColumn {
                    lyricsColumn
                        .frame(maxWidth: .infinity, maxHeight: contentHeight)
                } else {
                    Color.clear
                        .frame(maxWidth: .infinity, maxHeight: contentHeight)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: contentHeight)

            VStack(spacing: 2) {
                NowPlayingScrubber(onShowQuality: { activeSheet = .quality })
                    .padding(.horizontal, 16)
                CompactTransportControls()
                    .frame(maxWidth: 360)
            }
            .frame(height: controlsHeight)
            .nowPlayingMorphControlsFade()
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
    }

    /// 宽屏版式：经典模式沿用双栏，其余模式各用自己的一套排版。
    /// 之前 iPad 上除唱片架外都走同一个 regularLayout，切换模式看不出区别。
    @ViewBuilder
    private func wideLayout(size: CGSize) -> some View {
        #if os(iOS)
        switch settings.nowPlayingMode {
        case .classic:
            regularLayout(size: size)
        case .immersive:
            padSplitLayout(size: size, full: true, style: .immersive)
        case .minimal:
            padMinimalLayout(size: size, full: true)
        case .lyrics, .amll:
            padSplitLayout(size: size, full: true, style: .amll)
        case .vinyl:
            padSplitLayout(size: size, full: true, style: .vinyl)
        case .shelf:
            shelfLandscapeLayout(size: size)
        }
        #else
        regularLayout(size: size)
        #endif
    }

    #if os(iOS)
    /// iPad 双栏右半屏（功能栏还露着）的版式。宽度够就左右分栏，
    /// 太窄才退回竖向排版；不再直接把手机竖屏版式套在 iPad 上。
    @ViewBuilder
    private func padPaneLayout(size: CGSize) -> some View {
        // 横屏（宽大于高）一律走横屏版式；只有竖着且不够宽时才退回竖向排版。
        // 之前按宽度一刀切，iPad 横屏右栏稍窄就把手机竖屏版式硬套上来。
        if size.width > size.height || size.width >= 540 {
            switch settings.nowPlayingMode {
            case .classic:
                regularLayout(size: size)
            case .immersive:
                padSplitLayout(size: size, full: false, style: .immersive)
            case .minimal:
                padMinimalLayout(size: size, full: false)
            case .lyrics, .amll:
                padSplitLayout(size: size, full: false, style: .amll)
            case .vinyl:
                padSplitLayout(size: size, full: false, style: .vinyl)
            case .shelf:
                shelfLandscapeLayout(size: size)
            }
        } else {
            compactLayout(size: size)
        }
    }

    private enum PadSplitStyle {
        case immersive
        case minimal
        case amll
        case vinyl
    }

    /// 每种播放器样式在 iPad 双栏里的比例与装饰开关。
    /// 之前四种样式共用同一套比例，切换后看起来几乎一样。
    private struct PadSplitConfig {
        var artworkFraction: CGFloat
        var artworkCap: CGFloat
        var artworkMin: CGFloat
        var showsVolume: Bool
    }

    private func padSplitConfig(style: PadSplitStyle) -> PadSplitConfig {
        switch style {
        case .immersive:
            // 沉浸：封面尽量大，歌词收窄，底部只留主控制。
            return PadSplitConfig(artworkFraction: 0.52, artworkCap: 430,
                                  artworkMin: 180, showsVolume: false)
        case .minimal:
            // 极简：小封面 + 大字歌词，去掉音量条。
            return PadSplitConfig(artworkFraction: 0.22, artworkCap: 190,
                                  artworkMin: 108, showsVolume: false)
        case .amll:
            // 歌词优先：封面适中，完整歌词栏。
            return PadSplitConfig(artworkFraction: 0.26, artworkCap: 240,
                                  artworkMin: 130, showsVolume: true)
        case .vinyl:
            // 黑胶：唱盘比封面略大，保留音量条。
            return PadSplitConfig(artworkFraction: 0.34, artworkCap: 320,
                                  artworkMin: 150, showsVolume: true)
        }
    }

    /// 宽屏两栏：左边封面/唱片 + 右边歌词，底部一整条控制条。
    /// `full` 为 true 时是隐藏功能栏后的全屏版式（更大的封面与留白）。
    private func padSplitLayout(size: CGSize, full: Bool, style: PadSplitStyle) -> some View {
        let horizontalPadding = full ? max(26, size.width * 0.045) : 20
        let config = padSplitConfig(style: style)
        let artworkLimit = min(size.width * config.artworkFraction,
                               size.height * (full ? 0.56 : 0.50))
        let artworkCap = config.artworkCap * (full ? 1.2 : 1)
        let artworkSize: CGFloat
        switch style {
        case .minimal, .amll:
            artworkSize = max(120, min(340, size.width * 0.32, size.height - 300))
        case .immersive, .vinyl:
            artworkSize = max(config.artworkMin, min(artworkCap, artworkLimit))
        }
        let columnSpacing: CGFloat = full ? 36 : 22
        let controlsWidth: CGFloat = full ? 560 : 420

        return VStack(spacing: full ? 16 : 10) {
            compactTrackMetaView
                .padding(.top, compactTitleTopPadding)
                // 全屏时左上角是关闭/展开按钮、右上角是更多菜单，标题左右都要让开，
                // 否则会压在按钮上。
                .padding(.leading, full ? 72 : horizontalPadding)
                .padding(.trailing, full ? 64 : horizontalPadding)

            HStack(alignment: .center, spacing: columnSpacing) {
                VStack(spacing: 12) {
                    padSplitArtwork(style: style, size: artworkSize)
                }
                .frame(maxWidth: .infinity)

                padSplitLyrics(style: style)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .padding(.horizontal, horizontalPadding)
            .frame(maxHeight: .infinity)

            VStack(spacing: full ? 12 : 8) {
                NowPlayingScrubber(onShowQuality: { activeSheet = .quality })
                CompactTransportControls()
                if config.showsVolume {
                    CompactVolumeControl()
                        .frame(maxWidth: controlsWidth)
                }
            }
            .padding(.horizontal, horizontalPadding + 4)
            .padding(.bottom, full ? 20 : 8)
            .nowPlayingMorphControlsFade()
        }
    }

    /// 简洁模式：小封面挂在标题行，歌词铺满整行，不再像沉浸模式那样
    /// 左右各占一半放一张大封面，两种样式一眼就能分辨。
    private func padMinimalLayout(size: CGSize, full: Bool) -> some View {
        let horizontalPadding = full ? max(30, size.width * 0.05) : 20
        let artSize: CGFloat = full ? 86 : 72
        return VStack(spacing: full ? 18 : 12) {
            HStack(spacing: 14) {
                artworkView(size: artSize)
                compactTrackMetaView
                Spacer(minLength: 0)
            }
            // 全屏时左上角是收起按钮、右上角是更多菜单，抬头要避开。
            .padding(.leading, full ? 64 : horizontalPadding)
            .padding(.trailing, full ? 56 : horizontalPadding)
            .padding(.top, compactTitleTopPadding)

            IOSMinimalLyricsColumn(fontSize: 30, inactiveFontSize: 20) {}
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.horizontal, horizontalPadding + (full ? 26 : 8))
                .nowPlayingMorphLyricsFade()

            VStack(spacing: 10) {
                NowPlayingScrubber(onShowQuality: { activeSheet = .quality })
                CompactTransportControls()
            }
            .padding(.horizontal, horizontalPadding + 4)
            .padding(.bottom, full ? 20 : 8)
            .nowPlayingMorphControlsFade()
        }
    }

    @ViewBuilder
    private func padSplitArtwork(style: PadSplitStyle, size: CGFloat) -> some View {
        switch style {
        case .vinyl:
            VinylTurntableView(
                artworkImage: artworkImage,
                isPlaying: player.isPlaying,
                trackId: player.currentTrack?.id,
                size: size,
                onTap: {
                    withAnimation(AppAnimation.standard) {
                        showLyricsOnMobile = true
                    }
                },
                onNextTrack: player.next,
                onPreviousTrack: player.previous
            )
        default:
            artworkView(size: size)
                .contentShape(Rectangle())
                .onTapGesture {
                    withAnimation(AppAnimation.standard) {
                        showLyricsOnMobile.toggle()
                    }
                }
        }
    }

    @ViewBuilder
    private func padSplitLyrics(style: PadSplitStyle) -> some View {
        switch style {
        case .immersive:
            IOSImmersiveLyricsColumn()
                .nowPlayingMorphLyricsFade()
        case .minimal:
            IOSMinimalLyricsColumn(fontSize: 26, inactiveFontSize: 24) {
                showLyricsOnMobile = false
            }
            .nowPlayingMorphLyricsFade()
        case .amll, .vinyl:
            lyricsColumn
        }
    }
    #endif

    private func regularLayout(size: CGSize) -> some View {
        // Everything below the artwork needs ~300pt; shrink the artwork on
        // short displays (iPhone landscape) instead of clipping it.
        let artworkSize = max(120, min(340, size.width * 0.32, size.height - 300))
        return HStack(spacing: 0) {
            leftColumn(artworkSize: artworkSize)
                .frame(maxWidth: .infinity)
            if hasLyricsColumn {
                lyricsColumn
                    .frame(maxWidth: .infinity)
            }
        }
        .padding(.horizontal, 48)
        .padding(.vertical, size.height < 500 ? 16 : 24)
    }

    @ViewBuilder
    private func compactLayout(size: CGSize) -> some View {
        #if os(iOS)
        switch settings.nowPlayingMode {
        case .classic:
            classicCompactLayout(size: size)
        case .immersive:
            immersiveCompactLayout(size: size)
        case .minimal:
            minimalCompactLayout(size: size)
        case .lyrics, .amll:
            amllCompactLayout(size: size)
        case .vinyl:
            vinylCompactLayout(size: size)
        case .shelf:
            shelfCompactLayout(size: size)
        }
        #else
        classicCompactLayout(size: size)
        #endif
    }

    private func classicCompactLayout(size: CGSize) -> some View {
        let artworkDim = min(size.width - 64, size.height * 0.38, 300)
        return VStack(spacing: 20) {
            compactTrackMetaView
                .padding(.top, compactTitleTopPadding)
                .padding(.leading, 72)
                .padding(.trailing, 120)
            if showLyricsOnMobile {
                // NetEase-style: a small cover on the lyric page returns to the cover page.
                Button {
                    withAnimation(AppAnimation.standard) {
                        showLyricsOnMobile = false
                    }
                } label: {
                    HStack(spacing: 12) {
                        Group {
                            if let customCoverView {
                                customCoverView
                            } else if let artworkImage {
                                Image(platformImage: artworkImage)
                                    .resizable()
                                    .aspectRatio(contentMode: .fill)
                            } else {
                                Color.white.opacity(0.1)
                            }
                        }
                        .frame(width: 52, height: 52)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .opacity(morphArtworkPlaceholder ? 0 : 1)
                        .nowPlayingMorphAnchor(.artwork(cornerRadius: 10, visible: true))
                        Text("点击封面返回")
                            .font(.footnote)
                            .foregroundStyle(.white.opacity(0.65))
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 8)
                .accessibilityLabel("返回封面")
                lyricsColumn
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .transition(.opacity)
            } else {
                VStack(spacing: 20) {
                    artworkView(size: artworkDim)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            withAnimation(AppAnimation.standard) {
                                showLyricsOnMobile = true
                            }
                        }
                    MiniLyricsView {
                        withAnimation(AppAnimation.standard) {
                            showLyricsOnMobile = true
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .transition(.opacity)
            }
            VStack(spacing: 12) {
                NowPlayingScrubber(onShowQuality: { activeSheet = .quality })
                    .padding(.horizontal, 24)
                CompactVolumeControl()
                    .padding(.horizontal, 24)
                CompactTransportControls()
            }
            .padding(.bottom, 12)
            .nowPlayingMorphControlsFade()
        }
    }

    /// AMLL is a player-page presentation, not a second global player mode.
    /// Keep its typography and controls recognisable while sharing the same
    /// real lyric cursor and source timing as the standard lyric layout.
    private func amllCompactLayout(size: CGSize) -> some View {
        VStack(spacing: 14) {
            // AMLL is a lyric rendering style, not a second song title. Use
            // the shared metadata header so the title never jumps between
            // player modes and remove the redundant small mode label.
            compactTrackMetaView
                .padding(.top, compactTitleTopPadding)
                .padding(.leading, topChromeLeadingInset)
                .padding(.trailing, 56)

            lyricsColumn
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.horizontal, 4)

            NowPlayingScrubber(onShowQuality: { activeSheet = .quality })
                .padding(.horizontal, 20)
                .nowPlayingMorphControlsFade()
            CompactVolumeControl()
                .padding(.horizontal, 20)
                .nowPlayingMorphControlsFade()
            CompactTransportControls()
                .padding(.bottom, 12)
                .nowPlayingMorphControlsFade()
        }
        .padding(.horizontal, 16)
    }

    #if os(iOS)
    /// 唱片架聚焦的曲目：滑到哪张就显示哪首，但不自动播放。
    private var shelfFocusTrack: Track? {
        let queue = player.activeQueue
        guard !queue.isEmpty else { return player.currentTrack }
        let index = min(max(shelfFocus ?? player.currentIndex, 0), queue.count - 1)
        return queue[index]
    }

    private var shelfIsPad: Bool {
        #if os(iOS)
        return UIDevice.current.userInterfaceIdiom == .pad
        #else
        return false
        #endif
    }

    /// iPad 全屏时右上角按钮与左侧展开按钮齐平。
    private var chromeTopPadding: CGFloat {
        #if os(iOS)
        if UIDevice.current.userInterfaceIdiom == .pad, fillsWindow { return 26 }
        #endif
        return 20
    }

    /// iPad 全屏（功能栏收起）时左上角浮着展开按钮，标题要往右让开。
    private var topChromeLeadingInset: CGFloat {
        #if os(iOS)
        guard UIDevice.current.userInterfaceIdiom == .pad else { return 0 }
        return (embedded && !fillsWindow) ? 0 : 72
        #else
        return 0
        #endif
    }

    /// 唱片架顶部：歌名/歌手跟随聚焦的唱片（不触发播放）。
    private var shelfTrackHeader: some View {
        let track = shelfFocusTrack
        return VStack(spacing: 3) {
            PlayerTitleRow(
                name: track?.name ?? "",
                vipLevel: track?.vipLevel ?? 0,
                titleSize: shelfIsPad ? 22 : 20,
                centered: true
            )
            PlayerArtistLink(font: .system(size: shelfIsPad ? 15 : 13.5),
                             opacity: 0.65, track: track, centered: true)
        }
        .frame(maxWidth: .infinity)
    }

    private func shelfLandscapeLayout(size: CGSize) -> some View {
        let showsSideLyrics = shelfIsPad && fillsWindow && size.width > size.height
        let sideWidth = showsSideLyrics ? size.width * 0.49 : 0
        return HStack(spacing: 0) {
            shelfMainLayout(size: CGSize(width: size.width - (showsSideLyrics ? sideWidth : 0),
                                         height: size.height),
                            showsSideLyrics: showsSideLyrics)
            // 半屏时不再生成右侧歌词栏：它带逐行 GeometryReader + 模糊，一直挂在
            // 0 宽的位置上会让半屏↔全屏的切换明显掉帧。
            if showsSideLyrics {
                shelfSideLyrics
                    .frame(width: sideWidth, height: size.height)
                    .transition(.asymmetric(
                        insertion: .move(edge: .bottom).combined(with: .opacity),
                        removal: .opacity
                    ))
            }
        }
        .frame(width: size.width, height: size.height)
        .task(id: shelfFocusTrack?.id) {
            await loadShelfFocusLyrics()
        }
    }

    private var shelfSideLyrics: some View {
        let isCurrent = shelfFocusTrack?.id == player.currentTrack?.id
        return Group {
            if isCurrent, let lyrics = player.lyrics, !lyrics.isEmpty {
                AppleMusicLyricsColumn(lyrics: lyrics)
                    .environment(\.nowPlayingLyricsPresented, player.showNowPlaying)
            } else if let track = shelfFocusTrack, let parsed = shelfFocusLyrics[track.id] {
                // Static preview of a non-playing track: same row rendering,
                // no cursor, no seek.
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 16) {
                        if parsed.isEmpty {
                            Text("暂无歌词")
                                .foregroundStyle(settings.lyricsInactiveColor)
                        } else {
                            ForEach(Array(parsed.lines.enumerated()), id: \.offset) { index, line in
                                VStack(alignment: .leading, spacing: 3) {
                                    LyricText(line: line,
                                              size: index == 0 ? playerLayout.lyricsCurrentLineFontSize : playerLayout.lyricsInactiveLineFontSize,
                                              weight: index == 0 ? .semibold : .regular,
                                              color: index == 0 ? settings.lyricsCurrentColor : settings.lyricsInactiveColor)
                                    LyricSupplementalText(line: line, isActive: index == 0)
                                }
                                .opacity(index == 0 ? 1 : 0.55)
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, minHeight: 42, alignment: .leading)
                            }
                        }
                    }
                    .padding(.horizontal, 36)
                    .padding(.vertical, 24)
                }
            } else {
                Text("歌词加载中")
                    .foregroundStyle(settings.lyricsInactiveColor)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .mask {
            LinearGradient(stops: [
                .init(color: .clear, location: 0),
                .init(color: .black, location: 0.12),
                .init(color: .black, location: 0.88),
                .init(color: .clear, location: 1)
            ], startPoint: .top, endPoint: .bottom)
        }
        .background {
            // 右侧歌词单独压一层柔和暗色，避免浅色播放器底色上黑字糊成一片。
            LinearGradient(colors: [.clear, .black.opacity(colorScheme == .light ? 0.24 : 0.14), .clear],
                           startPoint: .top, endPoint: .bottom)
        }
    }

    private func shelfMainLayout(size: CGSize, showsSideLyrics: Bool) -> some View {
        let vocal = settings.vocalSeparationEnabled
        let landscape = showsSideLyrics || size.width > size.height
        let phonePortrait = !shelfIsPad && !landscape
        let controlsHeight: CGFloat = vocal ? (landscape ? 108 : 146) : (landscape ? 86 : 98)
        // 竖屏歌词整体再上移 15pt：加高容器顶部留白（内容顶部对齐），
        // 这样只看歌词上移，下方进度与控制在原位。
        let lyricsHeight: CGFloat = shelfIsPad ? 108 : (landscape ? 69.5 : 99)
        // 全屏时左上角有展开/关闭按钮，标题左右都要避开。
        let headerInset: CGFloat = (embedded && !fillsWindow) ? 28 : 78
        return VStack(spacing: 2) {
            shelfTrackHeader
                .padding(.horizontal, headerInset)
                .padding(.top, 6)
                .offset(y: shelfIsPad ? (fillsWindow ? 20 : 8) : 0)

            RecordShelfView(
                tracks: player.activeQueue,
                currentIndex: player.currentIndex,
                currentArtwork: artworkPlaybackKey == player.currentTrack?.playbackKey ? artworkImage : nil,
                wide: shelfIsPad && fillsWindow,
                landscape: size.width > size.height,
                isPad: shelfIsPad,
                onSelect: player.playQueueIndex,
                onFocus: { index in
                    if shelfFocus != index { shelfFocus = index }
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .mask {
                LinearGradient(stops: [
                    .init(color: shelfIsPad ? .clear : .black, location: 0),
                    .init(color: .black, location: 0.08),
                    .init(color: .black, location: 0.92),
                    .init(color: shelfIsPad ? .clear : .black, location: 1)
                ], startPoint: .leading, endPoint: .trailing)
            }
            .padding(.horizontal, !shelfIsPad && landscape ? -18 : 0)
            .clipped()

            if showsSideLyrics {
                // 歌词已经移到右侧栏，这里只留一点缝给底部控件。
                Color.clear.frame(height: 8)
            } else {
                shelfLyricsPreview(landscape: landscape)
                    .frame(height: lyricsHeight, alignment: .top)
                    .clipped()
                    .padding(.bottom, shelfIsPad ? 17 : (landscape ? 5 : 10))
            }

            VStack(spacing: landscape ? 6 : 10) {
                NowPlayingScrubber(onShowQuality: nil)
                    .padding(.horizontal, 22)

                if vocal && landscape {
                    HStack(spacing: 14) {
                        shelfTransportControls
                        Spacer(minLength: 8)
                        VocalSeparationBar()
                            .frame(maxWidth: 250)
                        Spacer(minLength: 8)
                        shelfQualityButton(compact: false)
                    }
                    .codaLyricsContent()
                    .padding(.horizontal, 24)
                } else {
                    shelfTransportControls
                        .frame(maxWidth: .infinity)
                        .overlay(alignment: .trailing) {
                            shelfQualityButton(compact: phonePortrait)
                        }
                        .padding(.horizontal, phonePortrait ? 0 : 24)
                    if vocal {
                        VocalSeparationBar()
                            .frame(maxWidth: 250)
                    }
                }
            }
            .frame(height: controlsHeight, alignment: .top)
            .nowPlayingMorphControlsFade()
        }
        .padding(.horizontal, 18)
        .padding(.top, 8)
        .padding(.bottom, shelfIsPad ? (fillsWindow ? 26 : 6) : 0)
        .frame(width: size.width, height: size.height, alignment: .top)
        .clipped()
    }

    /// 聚焦到非当前播放曲目时，单独拉一份歌词做预览（只展示，不播放）。
    private func loadShelfFocusLyrics() async {
        guard let track = shelfFocusTrack,
              track.id != player.currentTrack?.id,
              shelfFocusLyrics[track.id] == nil,
              !shelfFocusLoading.contains(track.id) else { return }
        shelfFocusLoading.insert(track.id)
        defer { shelfFocusLoading.remove(track.id) }
        let source = (track.source ?? track.sourceMetadata["source"] ?? "").lowercased()
        var parsed: ParsedLyrics?
        if source.isEmpty || ["wy", "netease", "163"].contains(source),
           let response = try? await NeteaseAPI.lyric(id: track.id) {
            parsed = LyricsParser.parse(response)
        }
        if parsed?.isEmpty != false,
           let native = try? await LXCatalogService.nativeLyrics(for: track) {
            parsed = LyricsParser.parseLX(lyric: native.lyric,
                                          tlyric: native.tlyric,
                                          rlyric: native.rlyric,
                                          lxlyric: native.lxlyric)
        }
        guard !Task.isCancelled, let parsed else { return }
        // Keep the parsed model: the shelf renders it with the same row
        // views as the playing column (static mode), translations included.
        shelfFocusLyrics[track.id] = parsed
    }

    /// 唱片架下方的歌词预览：上一句 / 当前句 / 下一句，跟随聚焦的唱片。
    private func shelfLyricsPreview(landscape: Bool) -> some View {
        let focusTrack = shelfFocusTrack
        let isCurrent = focusTrack?.id == player.currentTrack?.id
        let parsed: ParsedLyrics? = isCurrent ? player.lyrics
            : focusTrack.flatMap { shelfFocusLyrics[$0.id] }
        let lines = parsed?.lines ?? []
        let active = isCurrent ? (lyricsCursor.activeIndex ?? 0) : 0
        let loading = !isCurrent && parsed == nil
        let bigSize: CGFloat = shelfIsPad ? 20 : (landscape ? 15 : 16)
        let activeScale = playerLayout.lyricsCurrentLineFontSize / 30
        let inactiveScale = playerLayout.lyricsInactiveLineFontSize / 30
        let rowHeight: CGFloat = shelfIsPad ? 26 : 21
        return VStack(spacing: shelfIsPad ? 4 : (landscape ? 2.5 : 3)) {
            ForEach(-1...1, id: \.self) { offset in
                let index = active + offset
                let scale = offset == 0 ? activeScale : inactiveScale
                let lineColor = offset == 0 ? settings.lyricsCurrentColor : settings.lyricsInactiveColor
                Group {
                    if lines.indices.contains(index) {
                        let line = lines[index]
                        if isCurrent {
                            LyricMainText(line: line, isActive: offset == 0,
                                          size: bigSize * scale, weight: .semibold,
                                          verbatim: settings.verbatimLyrics,
                                          inactiveOpacity: 0.58, color: lineColor,
                                          alignment: .center)
                        } else {
                            // Static preview row: no cursor, no wipe.
                            LyricText(line: line, size: bigSize * scale,
                                      weight: .semibold, color: lineColor,
                                      alignment: .center)
                        }
                    } else {
                        Text(lines.isEmpty && offset == 0 ? (loading ? "歌词加载中" : "暂无歌词") : " ")
                            .font(.system(size: bigSize * scale))
                            .foregroundStyle(lineColor)
                    }
                }
                    .opacity(offset == 0 ? 1 : 0.58)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .frame(maxWidth: .infinity)
                    .frame(height: rowHeight * scale)
            }
        }
        .padding(.horizontal, shelfIsPad ? 40 : 16)
        .offset(y: shelfIsPad ? 0 : (landscape ? 1.5 : -3.5))
    }

    private var shelfTransportControls: some View {
        HStack(spacing: 20) {
            shelfTransportButton(player.isFMMode ? "trash" : "backward.fill",
                                 size: 22,
                                 action: player.isFMMode ? player.fmTrash : player.previous)
            shelfTransportButton(player.isPlaying ? "pause.fill" : "play.fill",
                                 size: 32,
                                 action: player.togglePlayPause)
            shelfTransportButton("forward.fill", size: 22, action: player.next)
        }
        .fixedSize()
    }

    private func shelfQualityButton(compact: Bool) -> some View {
        Button {
            activeSheet = .quality
        } label: {
            Group {
                if compact {
                    Image(systemName: "waveform")
                        .frame(width: 30, height: 30)
                        .background(.white.opacity(0.10), in: Circle())
                } else {
                    Label(shelfQualityText, systemImage: "waveform")
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(.white.opacity(0.10), in: Capsule())
                }
            }
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.white.opacity(0.82))
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .accessibilityLabel("选择播放音质，当前为\(shelfQualityText)")
    }

    private var shelfQualityText: String {
        if player.servedQualityTrackKey == player.currentTrack?.playbackKey,
           let served = player.servedQuality {
            return AudioQuality.resolvedDisplayName(served)
        }
        return "音质"
    }

    private func shelfTransportButton(_ icon: String, size: CGFloat,
                                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 52, height: 48)
                .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
    }

    private func shelfCompactLayout(size: CGSize) -> some View {
        VStack(spacing: 10) {
            shelfTrackHeader
                .padding(.top, compactTitleTopPadding)
                .padding(.leading, topChromeLeadingInset)
            RecordShelfView(
                tracks: player.activeQueue,
                currentIndex: player.currentIndex,
                currentArtwork: artworkPlaybackKey == player.currentTrack?.playbackKey ? artworkImage : nil,
                wide: shelfIsPad && fillsWindow,
                landscape: size.width > size.height,
                isPad: shelfIsPad,
                onSelect: player.playQueueIndex,
                onFocus: { index in
                    if shelfFocus != index { shelfFocus = index }
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.bottom, 10)
            NowPlayingScrubber(onShowQuality: { activeSheet = .quality })
                .padding(.horizontal, 16)
                .nowPlayingMorphControlsFade()
            CompactTransportControls()
                .padding(.bottom, 12)
                .nowPlayingMorphControlsFade()
        }
        .padding(.horizontal, 12)
    }
    #endif

    private func vinylCompactLayout(size: CGSize) -> some View {
        let artworkDim = min(size.width - 72, size.height * 0.43, 310)
        return VStack(spacing: 16) {
            compactTrackMetaView
                .padding(.top, compactTitleTopPadding)
                .padding(.leading, topChromeLeadingInset)
                .padding(.trailing, 56)
            if showLyricsOnMobile {
                // The full lyric page of the record player: a small record on the left returns to the turntable.
                Button {
                    withAnimation(AppAnimation.standard) {
                        showLyricsOnMobile = false
                    }
                } label: {
                    HStack(spacing: 12) {
                        VinylRecordView(artworkImage: artworkImage, size: 52)
                            .frame(width: 52, height: 52)
                        Text("点击唱片返回")
                            .font(.footnote)
                            .foregroundStyle(.white.opacity(0.65))
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 8)
                .accessibilityLabel("返回唱片")
                lyricsColumn
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .transition(.opacity)
            } else {
                VinylTurntableView(
                    artworkImage: artworkImage,
                    isPlaying: player.isPlaying,
                    trackId: player.currentTrack?.id,
                    size: artworkDim,
                    onTap: {
                        withAnimation(AppAnimation.standard) {
                            showLyricsOnMobile = true
                        }
                    },
                    onNextTrack: player.next,
                    onPreviousTrack: player.previous
                )
                .frame(maxWidth: .infinity)
                .nowPlayingMorphAnchor(.vinyl)
                MiniLyricsView {
                    withAnimation(AppAnimation.standard) {
                        showLyricsOnMobile = true
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            NowPlayingScrubber(onShowQuality: { activeSheet = .quality })
                .padding(.horizontal, 20)
                .nowPlayingMorphControlsFade()
            CompactTransportControls()
                .padding(.bottom, 12)
                .nowPlayingMorphControlsFade()
        }
        .padding(.horizontal, 16)
    }

    #if os(iOS)
    private func immersiveCompactLayout(size: CGSize) -> some View {
        let artworkDimension = min(size.width - 112, size.height * 0.3, 250)
        let showsExpandedArtwork = !showLyricsOnMobile && !showQueueOnMobile

        return VStack(spacing: 0) {
            Color.clear.frame(
                height: NowPlayingPresentationMetrics.immersiveHeaderTopInset
            )

            CompactTrackHeader(showsExpandedArtwork: showsExpandedArtwork)
                .padding(.bottom, 14)

            ZStack {
                immersiveArtworkContent(artworkDimension: artworkDimension)
                    .opacity(showsExpandedArtwork ? 1 : 0)
                    .allowsHitTesting(showsExpandedArtwork)
                    .accessibilityHidden(!showsExpandedArtwork)

                if showQueueOnMobile {
                    CompactQueueContent()
                        .transition(.opacity)
                        .nowPlayingMorphControlsFade()
                } else {
                    IOSImmersiveLyricsColumn()
                        .opacity(showLyricsOnMobile ? 1 : 0)
                        .allowsHitTesting(showLyricsOnMobile)
                        .accessibilityHidden(!showLyricsOnMobile)
                        .nowPlayingMorphLyricsFade()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            immersiveControls
        }
        .frame(width: max(size.width - 64, 0))
        .padding(.horizontal, 32)
        .overlayPreferenceValue(ImmersiveArtworkFramePreferenceKey.self) { frames in
            GeometryReader { proxy in
                if let compactAnchor = frames[.compact],
                   let expandedAnchor = frames[.expanded] {
                    let compactFrame = proxy[compactAnchor]
                    let expandedFrame = proxy[expandedAnchor]
                    let targetFrame = showsExpandedArtwork ? expandedFrame : compactFrame
                    let targetCenterX = showsExpandedArtwork
                        ? size.width / 2
                        : compactFrame.midX

                    immersiveArtworkSurface(isExpanded: showsExpandedArtwork)
                        .frame(width: targetFrame.width, height: targetFrame.height)
                        .position(x: targetCenterX, y: targetFrame.midY)
                        .accessibilityIdentifier("immersiveArtwork")
                }
            }
            .allowsHitTesting(false)
        }
        // hero 封面复用这套锚点系统：展开/紧凑锚点由占位上报，
        // 当前目标由 showsExpandedArtwork 决定。
        .onAppear {
            NowPlayingMorphStore.shared.reportImmersiveShowsExpanded(showsExpandedArtwork)
        }
        .onChange(of: showsExpandedArtwork) { shows in
            NowPlayingMorphStore.shared.reportImmersiveShowsExpanded(shows)
        }
    }

    private var immersiveControls: some View {
        VStack(spacing: 17) {
            NowPlayingScrubber(onShowQuality: { activeSheet = .quality })
            CompactTransportControls()
            CompactVolumeControl()
            CompactSecondaryControls(
                showsLyrics: showLyricsOnMobile,
                showsQueue: showQueueOnMobile,
                onToggleLyrics: toggleImmersiveLyrics,
                onToggleQueue: toggleImmersiveQueue,
                onComments: { activeSheet = .comments }
            )
        }
        .padding(.top, 14)
        .padding(.bottom, 24)
        .accessibilityIdentifier("immersiveControls")
        .nowPlayingMorphControlsFade()
    }

    private func immersiveArtworkContent(artworkDimension: CGFloat) -> some View {
        VStack(spacing: 18) {
            Spacer(minLength: 8)
            Color.clear
                .frame(width: artworkDimension, height: artworkDimension)
                .anchorPreference(
                    key: ImmersiveArtworkFramePreferenceKey.self,
                    value: .bounds
                ) { [.expanded: $0] }
                .nowPlayingMorphAnchor(.immersiveExpanded)
            MiniLyricsView(onOpen: showImmersiveLyrics)
                .frame(maxWidth: .infinity, maxHeight: 96)
            Spacer(minLength: 0)
        }
    }

    private func immersiveArtworkSurface(isExpanded: Bool) -> some View {
        Group {
            if let customCoverView {
                customCoverView
            } else if let artworkImage {
                Image(platformImage: artworkImage)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Rectangle()
                    .fill(.white.opacity(isExpanded ? 0.06 : 0.1))
                    .overlay {
                        Image(systemName: "music.note")
                            .font(.system(size: isExpanded ? 48 : 18, weight: .light))
                            .foregroundStyle(.white.opacity(isExpanded ? 0.3 : 0.45))
                    }
            }
        }
        .clipShape(
            RoundedRectangle(
                cornerRadius: isExpanded ? 18 : 12,
                style: .continuous
            )
        )
        .shadow(
            color: .black.opacity(isExpanded ? 0.45 : 0.22),
            radius: isExpanded ? 36 : 10,
            y: isExpanded ? 18 : 4
        )
        // 形变路径下真实封面由 hero 接管（锚点系统照常驱动
        // hero 落点），本体只留占位几何。
        .opacity(morphArtworkPlaceholder ? 0 : 1)
    }

    private func toggleImmersiveLyrics() {
        withAnimation(ImmersiveArtworkTransition.animation) {
            if showQueueOnMobile {
                showQueueOnMobile = false
                showLyricsOnMobile = true
            } else {
                showLyricsOnMobile.toggle()
            }
        }
    }

    private func showImmersiveLyrics() {
        withAnimation(ImmersiveArtworkTransition.animation) {
            showQueueOnMobile = false
            showLyricsOnMobile = true
        }
    }

    private func toggleImmersiveQueue() {
        withAnimation(ImmersiveArtworkTransition.animation) {
            showQueueOnMobile.toggle()
        }
    }

    private func syncModePresentation() {
        // Only immersive mode owns the floating lyrics/queue overlay state.
        // The other modes render their own dedicated layout below.
        showLyricsOnMobile = settings.nowPlayingMode == .immersive
        showQueueOnMobile = false
    }

    private func updateShelfOrientation() {
        ShelfOrientation.unlock()
    }

    private func minimalCompactLayout(size: CGSize) -> some View {
        let contentWidth = max(size.width - 64, 0)
        let artworkDimension = min(contentWidth, size.height * 0.52, 378)

        return VStack(spacing: 0) {
            // Keep the title in the same top-left position as the other
            // compact modes.  The old metadata-only row appeared only after
            // opening lyrics and was centred, which made rotation/mode
            // changes look like a different player page.
            compactTrackMetaView
                .padding(.top, compactTitleTopPadding)
                .padding(.leading, topChromeLeadingInset)
                .padding(.trailing, 40)

            ZStack(alignment: .top) {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture(perform: toggleMinimalLyrics)

                artworkView(size: artworkDimension)
                    .contentShape(Rectangle())
                    .onTapGesture(perform: toggleMinimalLyrics)
                    .accessibilityIdentifier("immersiveArtwork")
                    .accessibilityLabel("显示歌词")
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { toggleMinimalLyrics() }
                    .opacity(showLyricsOnMobile ? 0 : 1)
                    .allowsHitTesting(!showLyricsOnMobile)

                IOSMinimalLyricsColumn(
                    fontSize: 26,
                    inactiveFontSize: shelfIsPad ? 24 : 16
                ) {
                    showLyricsOnMobile = false
                }
                .opacity(showLyricsOnMobile ? 1 : 0)
                .allowsHitTesting(showLyricsOnMobile)
                .accessibilityHidden(!showLyricsOnMobile)
                .nowPlayingMorphLyricsFade()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .padding(.bottom, 12)

            minimalControls
        }
        .frame(width: contentWidth)
        .padding(.horizontal, 32)
        .padding(.bottom, 12)
        .animation(.easeInOut(duration: 0.22), value: showLyricsOnMobile)
        // 简洁模式歌词展开时封面隐藏，hero 同步淡出。
        .onAppear {
            NowPlayingMorphStore.shared.setArtworkAnchorVisible(!showLyricsOnMobile)
        }
        .onChange(of: showLyricsOnMobile) { shows in
            NowPlayingMorphStore.shared.setArtworkAnchorVisible(!shows)
        }
    }

    private var compactTitleTopPadding: CGFloat {
        #if os(iOS)
        // iPad 全屏时左上角浮着功能栏展开按钮，标题行跟着它一起往下让一点，
        // 之前贴在最顶部会和圆角按钮错位。
        let padExtra: CGFloat = (UIDevice.current.userInterfaceIdiom == .pad && fillsWindow) ? 12 : 0
        return NowPlayingPresentationMetrics.immersiveHeaderTopInset + padExtra
        #else
        return 18
        #endif
    }

    private var minimalControls: some View {
        VStack(spacing: 14) {
            NowPlayingScrubber(onShowQuality: { activeSheet = .quality })
                .padding(.horizontal, 2)
                .padding(.top, 8)
            CompactVolumeControl()
                .padding(.horizontal, 2)
            MinimalTransportControls(
                backdrop: colors,
                showQueue: $showQueueOnMobile
            )
                .padding(.horizontal, 2)
        }
        .accessibilityIdentifier("immersiveControls")
        .nowPlayingMorphControlsFade()
    }

    private func toggleMinimalLyrics() {
        guard showLyricsOnMobile || player.lyrics?.isEmpty == false else { return }
        showLyricsOnMobile.toggle()
    }

    // 旧的全屏 simultaneous 下滑手势已废：它与歌词区下拖真冲突。
    // 收回手势改由形变层按起始位置分流（顶部安全区下滑 /
    // 左边缘侧滑），见 NowPlayingMorphLayer。
    #endif

    // MARK: - Views

    private func sourceName(_ source: String?) -> String {
        LXCatalogPlatform.displayName(for: source)
    }

    private func isPhoneLandscape(size: CGSize) -> Bool {
        #if os(iOS)
        return UIDevice.current.userInterfaceIdiom == .phone
            && size.width > size.height
        #else
        return false
        #endif
    }

    private func artworkView(size: CGFloat) -> some View {
        Group {
            if let customCoverView {
                customCoverView
            } else if let artworkImage {
                Image(platformImage: artworkImage)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Rectangle()
                    .fill(.white.opacity(0.06))
                    .overlay(
                        Image(systemName: "music.note")
                            .font(.system(size: 48, weight: .light))
                            .foregroundStyle(.white.opacity(0.3))
                    )
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .shadow(color: .black.opacity(0.45), radius: 36, y: 18)
        .scaleEffect(player.isPlaying ? 1 : 0.95)
        .animation(AppAnimation.bouncy, value: player.isPlaying)
        #if os(iOS)
        .moumusicPlayerLayout(playerLayout.entry(for: .artwork, mode: settings.nowPlayingMode))
        #endif
        // 形变路径：真实封面由 hero 常驻接管，这里只留同尺寸
        // 占位锚点（点按切歌词等手势照常落在这块占位上）。
        .opacity(morphArtworkPlaceholder ? 0 : 1)
        .nowPlayingMorphAnchor(.artwork(cornerRadius: 18, visible: true))
    }

    private var morphArtworkPlaceholder: Bool {
        #if os(iOS)
        return morphActive
        #else
        return false
        #endif
    }

    private var trackMetaView: some View {
        VStack(alignment: .leading, spacing: 5) {
            PlayerTitleRow(
                name: player.currentTrack?.name ?? "",
                vipLevel: player.currentTrack?.vipLevel ?? 0,
                titleSize: 21,
                centered: false
            )
            PlayerArtistLink(font: .system(size: 13.5), opacity: 0.65, centered: false)
        }
        .frame(maxWidth: 400, alignment: .leading)
        #if os(iOS)
        .moumusicPlayerLayout(playerLayout.entry(for: .metadata, mode: settings.nowPlayingMode))
        #endif
    }

    /// Compact player metadata deliberately omits the source/album helper
    /// line.  The source is still shown in the quality sheet, while the
    /// player keeps one stable large title + artist header in every mode.
    private var compactTrackMetaView: some View {
        let classic = settings.nowPlayingMode == .classic
        return VStack(alignment: classic ? .center : .leading, spacing: 3) {
            PlayerTitleRow(
                name: player.currentTrack?.name ?? "",
                vipLevel: player.currentTrack?.vipLevel ?? 0,
                titleSize: 21,
                centered: classic
            )
            PlayerArtistLink(font: .system(size: 13.5), opacity: 0.65, centered: classic)
        }
        .frame(maxWidth: .infinity, alignment: classic ? .center : .leading)
        #if os(iOS)
        .moumusicPlayerLayout(playerLayout.entry(for: .metadata, mode: settings.nowPlayingMode))
        #endif
    }

    /// The landscape header intentionally contains only the stable song
    /// identity.  Action capsules belong to the transport area; putting them
    /// under the artwork made the title wrap and pushed the controls down.
    private var landscapeTrackHeader: some View {
        VStack(alignment: .leading, spacing: 3) {
            PlayerTitleRow(
                name: player.currentTrack?.name ?? "",
                vipLevel: player.currentTrack?.vipLevel ?? 0,
                titleSize: 20,
                centered: false
            )
            PlayerArtistLink(font: .system(size: 13.5), opacity: 0.65)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Beans-style overflow menu for the non-immersive player layouts.  The
    /// heart is intentionally local so every LX track can be saved without a
    /// provider login; provider account likes remain a separate feature.
    private var nowPlayingMoreMenu: some View {
        Menu {
            if let track = player.currentTrack {
                nowPlayingLibraryActions(track)
                nowPlayingPlaybackActions
                nowPlayingLyricsActions
                nowPlayingUtilityActions(track)
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .background(.white.opacity(0.14), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.pressable)
        .accessibilityLabel("更多播放操作")
        .accessibilityHint("收藏、歌词样式、评论、歌单和下载")
        .background {
            RoutePickerButton(
                diameter: 1, glyphSize: 1, request: airPlayRequest,
                tint: .clear, background: .clear
            )
            .opacity(0.01)
        }
    }

    @ViewBuilder
    private func nowPlayingLibraryActions(_ track: Track) -> some View {
        let liked = favorites.contains(track)
        Button {
            let isLiked = favorites.toggle(track)
            ToastCenter.shared.show(isLiked ? "已加入本地收藏" : "已取消本地收藏")
        } label: {
            Label(liked ? "取消收藏" : "收藏歌曲", systemImage: liked ? "heart.fill" : "heart")
        }

        Button {
            player.addToPlayNext(track)
        } label: {
            Label("下一首播放", systemImage: "text.line.first.and.arrowtriangle.forward")
        }

        Button {
            activeSheet = .addToPlaylist
        } label: {
            Label("加入歌单…", systemImage: "music.note.list")
        }

        Button {
            activeSheet = .comments
        } label: {
            Label("查看评论", systemImage: "text.bubble")
        }

#if os(iOS)
        Button {
            activeSheet = .lyricPoster
        } label: {
            Label("分享歌词海报", systemImage: "text.quote")
        }
        Button {
            activeSheet = .customCover
        } label: {
            Label("自定义封面…", systemImage: "photo")
        }
#endif
    }

    @ViewBuilder
    private var nowPlayingPlaybackActions: some View {
        playerModeMenu
        PlayerPlaybackModeMenu()
        Button {
            airPlayRequest += 1
        } label: {
            Label("AirPlay", systemImage: "airplayaudio")
        }
    }

    /// 在播放页直接切换播放器样式，无需回到设置。
    private var playerModeMenu: some View {
        Menu {
            ForEach(NowPlayingMode.pickerCases) { mode in
                Button {
                    withAnimation(AppAnimation.standard) {
                        settings.nowPlayingMode = mode
                    }
                } label: {
                    if mode == settings.nowPlayingMode {
                        Label(mode.displayName, systemImage: "checkmark")
                    } else {
                        Text(mode.displayName)
                    }
                }
            }
        } label: {
            Label("播放器样式：\(settings.nowPlayingMode.displayName)", systemImage: "rectangle.3.group")
        }
    }

    private var lyricsStyleMenu: some View {
        Menu {
            ForEach(LyricsDisplayStyle.allCases) { style in
                Button {
                    withAnimation(AppAnimation.standard) {
                        settings.lyricsDisplayStyle = style
                    }
                } label: {
                    lyricsStyleRow(style)
                }
            }
        } label: {
            Label("歌词样式：\(settings.lyricsDisplayStyle.displayName)", systemImage: "textformat")
        }
    }

    private func lyricsStyleRow(_ style: LyricsDisplayStyle) -> some View {
        HStack {
            Text(style.displayName)
            if style == settings.lyricsDisplayStyle {
                Image(systemName: "checkmark")
            }
        }
    }

    @ViewBuilder
    private var nowPlayingLyricsActions: some View {
        lyricsStyleMenu
        LyricsSourceMenu()
        Button {
            activeSheet = .lyricsOptions
        } label: {
            Label("歌词设置…", systemImage: "slider.horizontal.3")
        }
        Toggle("逐字歌词", isOn: $settings.verbatimLyrics)
    }

    @ViewBuilder
    private func nowPlayingUtilityActions(_ track: Track) -> some View {
#if os(iOS)
        Button {
            activeSheet = .downloads
        } label: {
            Label("下载歌曲", systemImage: "arrow.down.circle")
        }
#endif
        Button { player.queueSimilarSongs() } label: { Label("播放相似歌曲", systemImage: "wand.and.stars") }
        SleepTimerMenu(player: player)
        Divider()
        Button {
            Platform.copyToPasteboard(
                string: "https://music.163.com/#/song?id=\(track.id)"
            )
            ToastCenter.shared.show(String(localized: "链接已复制"))
        } label: {
            Label("复制链接", systemImage: "link")
        }
    }

    private func leftColumn(artworkSize: CGFloat) -> some View {
        VStack(spacing: 26) {
            artworkView(size: artworkSize)
            trackMetaView

            VStack(spacing: 14) {
                NowPlayingScrubber(onShowQuality: { activeSheet = .quality })
                    .frame(maxWidth: 380)
                controls
            }
            .nowPlayingMorphControlsFade()

        }
        .frame(maxHeight: .infinity, alignment: .center)
        .padding(.trailing, hasLyricsColumn ? 30 : 0)
    }

    private var controls: some View {
        // Keep the bottom row focused on transport. Shuffle, repeat, AirPlay,
        // lyrics and collection actions live in the top-right overflow menu.
        HStack(spacing: 0) {
            if player.isFMMode {
                circleButton(icon: "trash", size: 14) {
                    player.fmTrash()
                }
                .frame(maxWidth: .infinity)
            } else {
                circleButton(icon: "backward.fill", size: 16) {
                    player.previous()
                }
                .frame(maxWidth: .infinity)
            }

            playPauseButton
                .frame(maxWidth: .infinity)

            circleButton(icon: "forward.fill", size: 16) {
                player.next()
            }
            .frame(maxWidth: .infinity)
        }
        #if os(iOS)
        .moumusicPlayerLayout(playerLayout.entry(for: .controls, mode: settings.nowPlayingMode))
        #endif
    }

    private var playPauseButton: some View {
        Button {
            player.togglePlayPause()
        } label: {
            ZStack {
                Circle()
                    .fill(.white)
                    .frame(width: 58, height: 58)
                    .shadow(color: .black.opacity(0.3), radius: 12, y: 4)
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 21, weight: .bold))
                    .foregroundStyle(.black.opacity(0.85))
                    .contentTransition(.opacity)
            }
        }
        .buttonStyle(.pressable)
    }

    private func circleButton(icon: String, size: CGFloat,
                              tint: Color? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: size, weight: .medium))
                .foregroundStyle(tint ?? .white.opacity(0.8))
                .frame(width: 40, height: 40)
                .background(.white.opacity(0.1), in: Circle())
        }
        .buttonStyle(.pressable)
    }

    // MARK: - Lyrics column

    private var lyricsColumn: some View {
        lyricsColumnContent
            .nowPlayingMorphLyricsFade()
    }

    @ViewBuilder
    private var lyricsColumnContent: some View {
        if let lyrics = player.lyrics, !lyrics.isEmpty {
            // Coda's Apple Music column owns scrolling, focus cascade,
            // browsing suppression and tap-to-seek (via seek(toLyricLine:)).
            AppleMusicLyricsColumn(lyrics: lyrics)
                .environment(\.nowPlayingLyricsPresented, player.showNowPlaying)
            .onLongPressGesture(minimumDuration: 0.45) {
                withAnimation(.spring(response: 0.36, dampingFraction: 0.86)) {
                    settings.lyricsDisplayStyle.toggle()
                }
                ToastCenter.shared.show(settings.lyricsDisplayStyle.displayName)
            }
        } else if player.lyrics != nil, player.lyrics?.isInstrumental != true {
            VStack(spacing: 10) {
                Image(systemName: "quote.bubble")
                    .font(.system(size: 32, weight: .light))
                    .foregroundStyle(.white.opacity(0.45))
                Text("暂无歌词")
                    .font(.system(size: 15))
                    .foregroundStyle(.white.opacity(0.65))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if player.lyrics?.isInstrumental == true {
            VStack(spacing: 10) {
                Image(systemName: "music.quarternote.3")
                    .font(.system(size: 36, weight: .light))
                    .foregroundStyle(.white.opacity(0.4))
                Text("纯音乐，请欣赏")
                    .font(.system(size: 15))
                    .foregroundStyle(.white.opacity(0.6))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ProgressView()
                .controlSize(.small)
                .tint(.white)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

}

#if os(iOS)
private extension View {
    /// Applies the user-authored Beans-style component adjustment after the
    /// native layout has calculated its safe-area spacing.
    func moumusicPlayerLayout(_ entry: PlayerLayoutEntry) -> some View {
        offset(x: entry.horizontalOffset, y: entry.verticalOffset)
            .scaleEffect(entry.scale)
            .animation(.spring(response: 0.28, dampingFraction: 0.84), value: entry)
    }
}
#endif

/// Shared secondary lyric rows. Keeping this in one view prevents the full,
/// immersive and compact player modes from drifting apart when the user
/// changes translation or Japanese annotation settings.
struct LyricSupplementalText: View {
    let line: LyricLine
    let isActive: Bool

    @EnvironmentObject private var settings: SettingsManager

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if settings.lyricsAnnotation == .romaji,
               let romaji = line.romaji,
               !romaji.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(romaji)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.white.opacity(isActive ? 0.7 : 0.35))
            }
            if settings.showLyricsTranslation,
               let translation = line.translation,
               !translation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(translation)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(.white.opacity(isActive ? 0.7 : 0.35))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// Player-page lyric controls.  These belong next to the lyrics because the
/// useful choice is per listening session, not a buried global setting.
/// Lyrics-source picker shared by the classic, immersive and minimal
/// overflow menus. The checkmark follows the requested mode
/// (`player.lyricsSource`): with lyrics on screen it only moves once the
/// new source actually delivers, mirroring Coda's menu.
private struct LyricsSourceMenu: View {
    @EnvironmentObject private var player: PlayerService

    private var selectedSourceTitle: String {
        let mode = LyricsSource.saved(for: player.currentTrack?.playbackKey ?? "")
        if mode == .automatic && player.lyricsSourceLoading { return "自动优选中…" }
        guard let source = player.resolvedLyricsSource else { return "" }
        let format = player.lyrics?.isInstrumental == true ? "纯音乐"
            : (player.lyrics?.hasVerbatimTimings == true ? "逐字歌词" : "逐行歌词")
        return "当前：\(source.title) · \(format)"
    }

    var body: some View {
        Menu {
            ForEach(LyricsSource.allCases) { source in
                Button {
                    player.selectLyricsSource(source)
                } label: {
                    if source == player.lyricsSource {
                        Label(source.title, systemImage: "checkmark")
                    } else {
                        Text(source.title)
                    }
                }
            }
            if !selectedSourceTitle.isEmpty {
                Divider()
                Text(selectedSourceTitle)
            }
        } label: {
            Label(player.lyricsSourceLoading ? "歌词来源（加载中…）" : "歌词来源", systemImage: "quote.bubble")
        }
        .disabled(player.currentTrack == nil)
        .accessibilityIdentifier("lyricsSourceMenu")
    }
}

private struct LyricPresentationSheet: View {
    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var settings: SettingsManager
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 16) {
                    glassSection {
                        Text("歌词样式")
                            .font(.headline)

                        ForEach(LyricsDisplayStyle.allCases) { style in
                            Button {
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    settings.lyricsDisplayStyle = style
                                }
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: style == .amll ? "text.quote" : "text.alignleft")
                                        .font(.system(size: 17, weight: .semibold))
                                        .foregroundStyle(style == settings.lyricsDisplayStyle ? Theme.accent : .secondary)
                                        .frame(width: 28)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(style.displayName)
                                            .font(.body.weight(.semibold))
                                        Text(style.explanation)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .multilineTextAlignment(.leading)
                                    }
                                    Spacer(minLength: 8)
                                    if style == settings.lyricsDisplayStyle {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundStyle(Theme.accent)
                                    }
                                }
                                .contentShape(Rectangle())
                                .padding(.vertical, 8)
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    glassSection {
                        Toggle("逐字歌词（仅使用真实时间轴）", isOn: $settings.verbatimLyrics)
                        Toggle("显示歌词翻译", isOn: $settings.showLyricsTranslation)

                        Picker("日文歌词注音", selection: $settings.lyricsAnnotation) {
                            ForEach(LyricsAnnotation.allCases) { annotation in
                                Text(annotation.displayName).tag(annotation)
                            }
                        }

                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text("歌词同步")
                                Spacer()
                                Text(String(format: "%+.2f 秒", settings.lyricsOffset))
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            }
                            Slider(value: $settings.lyricsOffset, in: -2...2, step: 0.05)
                            HStack(spacing: 10) {
                                Button("歌词提前 0.1 秒") {
                                    settings.lyricsOffset = min(2, settings.lyricsOffset + 0.1)
                                }
                                Button("歌词延后 0.1 秒") {
                                    settings.lyricsOffset = max(-2, settings.lyricsOffset - 0.1)
                                }
                                Button("重置") { settings.lyricsOffset = 0 }
                            }
                            .font(.footnote)
                            .buttonStyle(.bordered)
                            Text("正值提前，负值延后。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text("本曲微调")
                                Spacer()
                                Text(String(format: "%+.1f 秒", player.lyricsTimeOffset - settings.lyricsOffset))
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            }
                            HStack(spacing: 10) {
                                Button("提前 0.2 秒") { player.adjustLyricsTiming(by: 2) }
                                Button("延后 0.2 秒") { player.adjustLyricsTiming(by: -2) }
                                Button("还原") { player.setLyricsTiming(steps: 0) }
                            }
                            .font(.footnote)
                            .buttonStyle(.bordered)
                            Text("只对当前歌曲生效，与上方全局偏移叠加。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    glassSection {
                        HStack(spacing: 8) {
                            Label("歌词来源", systemImage: "quote.bubble")
                                .font(.headline)
                            if player.lyricsSourceLoading {
                                ProgressView()
                                    .controlSize(.small)
                                Text("加载中…")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        ForEach(LyricsSource.allCases) { source in
                            Button {
                                player.selectLyricsSource(source)
                            } label: {
                                HStack(spacing: 12) {
                                    Text(source.title)
                                        .font(.body.weight(.semibold))
                                    Spacer(minLength: 8)
                                    if source == player.lyricsSource {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundStyle(Theme.accent)
                                    }
                                }
                                .contentShape(Rectangle())
                                .padding(.vertical, 8)
                            }
                            .buttonStyle(.plain)
                            .disabled(player.currentTrack == nil)
                        }

                        if !lyricsSourceInfo.isEmpty {
                            Text(lyricsSourceInfo)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    glassSection {
                        Label(
                            player.lyrics?.hasVerbatimTimings == true
                                ? "当前歌曲已提供逐字时间轴"
                                : "当前歌曲没有逐字时间轴",
                            systemImage: player.lyrics?.hasVerbatimTimings == true
                                ? "checkmark.circle"
                                : "info.circle"
                        )
                        .foregroundStyle(player.lyrics?.hasVerbatimTimings == true ? .green : .secondary)
                        Text("AMLL 负责显示样式；逐字进度只使用音源真实返回的 YRC/LX 时间轴。没有真实时间轴时不会按字符平均切分，避免歌词越播越错位。网易云没有时会优先回退到 QQ 音乐歌词。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(16)
            }
            .navigationTitle("歌词设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .preferredColorScheme(.dark)
        .presentationDetents([.medium, .large])
        .onChange(of: settings.lyricsOffset) { _ in
            player.refreshLyricsCursor()
        }
    }

    /// "当前：<源> · 逐字/逐行/纯音乐" for the provider that supplied the
    /// displayed lyrics; automatic loads in flight say so instead.
    private var lyricsSourceInfo: String {
        let mode = LyricsSource.saved(for: player.currentTrack?.playbackKey ?? "")
        if mode == .automatic && player.lyricsSourceLoading { return "自动优选中…" }
        guard let source = player.resolvedLyricsSource else { return "" }
        let format = player.lyrics?.isInstrumental == true ? "纯音乐"
            : (player.lyrics?.hasVerbatimTimings == true ? "逐字歌词" : "逐行歌词")
        return "当前：\(source.title) · \(format)"
    }

    @ViewBuilder
    private func glassSection<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12, content: content)
            .padding(16)
            .mouMaterialBackground(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .stroke(.white.opacity(0.16), lineWidth: 1)
            }
    }
}

private struct QualityPickerSheet: View {
    /// Two catalogue tiers can share one label ("320 kbps"): list each label once.
    static func uniqueTiers(_ tiers: [AudioQuality]) -> [AudioQuality] {
        var seen = Set<String>()
        return tiers.filter { seen.insert($0.lxType).inserted }
    }

    @EnvironmentObject private var player: PlayerService
    @Environment(\.dismiss) private var dismiss
    @State private var available: [AudioQuality] = []
    @State private var loading = true

    private var qualityTaskID: String {
        "\(player.currentTrack?.playbackKey ?? "none")|\(player.servedQuality ?? "")"
    }

    private var servedQualityIsDowngraded: Bool {
        guard player.servedQualityTrackKey == player.currentTrack?.playbackKey,
              let served = player.servedQuality,
              let actualRank = AudioQuality.resolvedRank(served),
              let requestedRank = AudioQuality.resolvedRank(player.currentQuality.lxType) else {
            return false
        }
        return actualRank < requestedRank
    }

    private var isNativeNeteaseTrack: Bool {
        let source = (player.currentTrack?.source
            ?? player.currentTrack?.sourceMetadata["source"]
            ?? "").lowercased()
        return source.isEmpty || ["wy", "163", "netease", "neteasecloudmusic", "cloudmusic"].contains(source)
    }

    private var nonVIPNeteaseWarning: String? {
        guard isNativeNeteaseTrack, AccountStore.shared.hasAuthCookie else { return nil }
        guard AccountStore.shared.vipStatusKnown else {
            return "警告：网易云账号 VIP 状态尚未确认，高级音质按非 VIP 安全策略处理。"
        }
        guard !AccountStore.shared.hasActiveVIP else { return nil }
        return "警告：当前网易云账号不是 VIP。"
    }

    private var qualityWarningText: String {
        let requested = player.currentQuality.platformLabel(player.currentTrack?.source)
        let source = player.servedSourceLabel ?? "未知音源"
        let accountWarning = nonVIPNeteaseWarning ?? ""
        guard let served = player.servedQuality else {
            return "\(accountWarning)请求音质：\(requested)。实际音质尚未返回。"
        }
        if AudioQuality.isUnknownResolvedQuality(served) {
            return "\(accountWarning)请求音质：\(requested)；实际音质未知。实际来源：\(source)。音源没有返回可验证的码率或格式字段。"
        }
        let actual = AudioQuality.resolvedDisplayName(served)
        if !servedQualityIsDowngraded {
            if player.servedQualityMeasured {
                return "\(accountWarning)实测：\(actual)。实际来源：\(source)。已核对音频文件本身。"
            }
            return "\(accountWarning)接口实际返回：\(actual)。实际来源：\(source)。这是音源返回的元数据，文件本身无法读取，没有独立检测。"
        }
        return "\(accountWarning)请求音质：\(requested)；接口实际返回：\(actual)，实际来源：\(source)，已自动降级。"
    }

    var body: some View {
        NavigationStack {
            List {
                Section("当前歌曲") {
                    Text(player.currentTrack?.name ?? "未播放歌曲")
                        .lineLimit(2)
                    Text("可用音质会随当前平台和音源变化")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    if player.servedQualityTrackKey == player.currentTrack?.playbackKey,
                       let servedQuality = player.servedQuality,
                       !servedQuality.isEmpty {
                        Label {
                            Text(qualityWarningText)
                                .fixedSize(horizontal: false, vertical: true)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill")
                        }
                        .font(.footnote)
                        .foregroundStyle(
                            AudioQuality.isUnknownResolvedQuality(servedQuality)
                                || servedQualityIsDowngraded ? .orange : .secondary
                        )
                    }
                }

                if !available.isEmpty {
                    Section("选择音质") {
                        ForEach(available) { quality in
                            Button {
                                player.selectQuality(quality)
                                dismiss()
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(quality.platformLabel(player.currentTrack?.source))
                                            .font(.body.weight(.medium))
                                        if quality.isPlatformSpecific {
                                            Text("由当前播放来源实时探测，最终以返回地址为准")
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer()
                                    if player.currentQuality == quality {
                                        Image(systemName: "checkmark")
                                            .foregroundStyle(Theme.accent)
                                    }
                                }
                            }
                            .foregroundStyle(.primary)
                            .frame(minHeight: 44)
                        }
                    }
                } else if !loading {
                    Section("选择音质") {
                        Text("当前播放来源没有返回可用音质，请检查账号状态或音源是否支持该平台。")
                            .foregroundStyle(.secondary)
                    }
                }

                if loading {
                    ProgressView("正在读取音源支持的音质")
                }

                Section {
                    Text("如果选定音质不可用，自动模式会先尝试账号能力，再回退到已启用的第三方音源。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("播放音质")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .task(id: qualityTaskID) {
            let trackKey = player.currentTrack?.playbackKey
            loading = true
            // Playback may have finished resolving this track before the
            // sheet is presented. Show that verified result immediately;
            // network probing below can add other tiers without hiding it.
            available = player.servedQualityTrackKey == trackKey
                ? [player.servedQuality].compactMap { value in
                    guard let value else { return nil }
                    return AudioQuality(lxType: value)
                }
                : []
            let result = await player.availableQualitiesForCurrentTrack()
            guard !Task.isCancelled,
                  player.currentTrack?.playbackKey == trackKey else { return }
            var merged = result
            if player.servedQualityTrackKey == player.currentTrack?.playbackKey,
               let servedQuality = player.servedQuality,
               let actual = AudioQuality(lxType: servedQuality),
               !merged.contains(actual) {
                merged.append(actual)
            }
            available = Self.uniqueTiers(AudioQuality.allCases.filter { merged.contains($0) })
            loading = false
            // Live refresh: the first pass can miss tiers (a source still waking up, a request that failed
            // once). Keep asking a few more times while the sheet is open and add what turns up; the list
            // only ever grows, so rows appear as soon as the next answer arrives.
            for delay in [1_200_000_000, 2_500_000_000, 4_000_000_000] as [UInt64] {
                try? await Task.sleep(nanoseconds: delay)
                guard !Task.isCancelled, player.currentTrack?.playbackKey == trackKey else { return }
                let later = await player.availableQualitiesForCurrentTrack(forceRefresh: true)
                guard !Task.isCancelled, player.currentTrack?.playbackKey == trackKey else { return }
                let grown = Self.uniqueTiers(AudioQuality.allCases.filter { available.contains($0) || later.contains($0) })
                if grown != available { available = grown }
            }
        }
    }
}

#if os(iOS)
private struct IOSImmersiveLyricsColumn: View {
    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var settings: SettingsManager

    var body: some View {
        Group {
            if let lyrics = player.lyrics, !lyrics.isEmpty {
                AppleMusicLyricsColumn(lyrics: lyrics)
                    .environment(\.nowPlayingLyricsPresented, player.showNowPlaying)
                    .onLongPressGesture(minimumDuration: 0.45) {
                        withAnimation(.spring(response: 0.36, dampingFraction: 0.86)) {
                            settings.lyricsDisplayStyle.toggle()
                        }
                        ToastCenter.shared.show(settings.lyricsDisplayStyle.displayName)
            }
            } else if player.lyrics != nil, player.lyrics?.isInstrumental != true {
                VStack(spacing: 10) {
                    Image(systemName: "quote.bubble")
                        .font(.system(size: 32, weight: .light))
                        .foregroundStyle(.white.opacity(0.45))
                    Text("暂无歌词")
                        .font(.system(size: 15))
                        .foregroundStyle(.white.opacity(0.65))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if player.lyrics?.isInstrumental == true {
                VStack(spacing: 10) {
                    Image(systemName: "music.quarternote.3")
                        .font(.system(size: 36, weight: .light))
                        .foregroundStyle(.white.opacity(0.4))
                    Text("纯音乐，请欣赏")
                        .font(.system(size: 15))
                        .foregroundStyle(.white.opacity(0.6))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView()
                    .controlSize(.small)
                    .tint(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .accessibilityIdentifier("syncedLyricsScroll")
    }
}

// MARK: - Compact now-playing sections

private enum ImmersiveArtworkTransition {
    /// A time-based ease-out curve stays fluid at the display's native refresh rate.
    static let animation = Animation.timingCurve(
        0.16,
        1,
        0.3,
        1,
        duration: 0.42
    )
    static let compactArtworkDimension: CGFloat = 62
    static let compactHeaderSpacing: CGFloat = 13
    static let expandedMetadataOffset = -(
        compactArtworkDimension + compactHeaderSpacing
    )
}

private enum ImmersiveArtworkFrame: Hashable {
    case compact
    case expanded
}

private struct ImmersiveArtworkFramePreferenceKey: PreferenceKey {
    static var defaultValue: [ImmersiveArtworkFrame: Anchor<CGRect>] = [:]

    static func reduce(
        value: inout [ImmersiveArtworkFrame: Anchor<CGRect>],
        nextValue: () -> [ImmersiveArtworkFrame: Anchor<CGRect>]
    ) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}

/// Compact action menu shared by the full player and the immersive header.
/// Transport stays visually quiet while shuffle/repeat remain one tap away.
private struct PlayerPlaybackModeMenu: View {
    @EnvironmentObject private var player: PlayerService

    var body: some View {
        Menu {
            Button {
                player.toggleShuffle()
            } label: {
                Label(
                    player.shuffleEnabled ? "关闭随机播放" : "随机播放",
                    systemImage: "shuffle"
                )
            }
            Button {
                player.cycleRepeatMode()
            } label: {
                Label(
                    player.repeatMode == .off ? "开启循环播放" : "切换循环模式",
                    systemImage: player.repeatMode == .one ? "repeat.1" : "repeat"
                )
            }
        } label: {
            Label("播放模式", systemImage: "shuffle")
        }
    }
}

private struct CompactTrackHeader: View {
    private enum ActiveSheet: String, Identifiable {
        case addToPlaylist
        case comments
        case lyricsOptions
        case downloads
        case lyricPoster
        case customCover

        var id: String { rawValue }
    }

    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var settings: SettingsManager
    @ObservedObject private var favorites = FavoritesStore.shared
    @State private var activeSheet: ActiveSheet?

    let showsExpandedArtwork: Bool

    var body: some View {
        HStack(spacing: ImmersiveArtworkTransition.compactHeaderSpacing) {
            Color.clear
                .frame(
                    width: ImmersiveArtworkTransition.compactArtworkDimension,
                    height: ImmersiveArtworkTransition.compactArtworkDimension
                )
                .anchorPreference(
                    key: ImmersiveArtworkFramePreferenceKey.self,
                    value: .bounds
                ) { [.compact: $0] }
                .nowPlayingMorphAnchor(.immersiveCompact)

            VStack(alignment: .leading, spacing: 4) {
                PlayerTitleRow(
                    name: player.currentTrack?.name ?? "",
                    vipLevel: player.currentTrack?.vipLevel ?? 0,
                    titleSize: 17,
                    centered: false
                )
                PlayerArtistLink(font: .subheadline, opacity: 0.62)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .offset(
                x: showsExpandedArtwork
                    ? ImmersiveArtworkTransition.expandedMetadataOffset
                    : 0
            )
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("immersiveTrackMetadata")

            if let track = player.currentTrack {
                Menu {
                    let liked = favorites.contains(track)
                    Button {
                        let isLiked = favorites.toggle(track)
                        ToastCenter.shared.show(isLiked ? "已加入本地收藏" : "已取消本地收藏")
                    } label: {
                        Label(liked ? "取消收藏" : "收藏歌曲", systemImage: liked ? "heart.fill" : "heart")
                    }

                    Button {
                        player.addToPlayNext(track)
                    } label: {
                        Label("下一首播放", systemImage: "text.line.first.and.arrowtriangle.forward")
                    }

                    Button {
                        activeSheet = .addToPlaylist
                    } label: {
                        Label("加入歌单…", systemImage: "music.note.list")
                    }

                    Button {
                        activeSheet = .comments
                    } label: {
                        Label("查看评论", systemImage: "text.bubble")
                    }

#if os(iOS)
                    Button {
                        activeSheet = .lyricPoster
                    } label: {
                        Label("分享歌词海报", systemImage: "text.quote")
                    }
                    Button {
                        activeSheet = .customCover
                    } label: {
                        Label("自定义封面…", systemImage: "photo")
                    }
#endif

                    Menu {
                        ForEach(LyricsDisplayStyle.allCases) { style in
                            Button {
                                withAnimation(AppAnimation.standard) {
                                    settings.lyricsDisplayStyle = style
                                }
                            } label: {
                                HStack {
                                    Text(style.displayName)
                                    if style == settings.lyricsDisplayStyle {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    } label: {
                        Label("歌词样式：\(settings.lyricsDisplayStyle.displayName)", systemImage: "textformat")
                    }

                    LyricsSourceMenu()

            // 沉浸模式也要能直接换播放器样式（唱片架 / 简洁 / 黑胶等）。
            Menu {
                ForEach(NowPlayingMode.pickerCases) { mode in
                    Button {
                        withAnimation(AppAnimation.standard) {
                            settings.nowPlayingMode = mode
                        }
                    } label: {
                        if mode == settings.nowPlayingMode {
                            Label(mode.displayName, systemImage: "checkmark")
                        } else {
                            Text(mode.displayName)
                        }
                    }
                }
            } label: {
                Label("播放器样式", systemImage: "rectangle.3.group")
            }

            PlayerPlaybackModeMenu()

#if os(iOS)
                    Button {
                        activeSheet = .downloads
                    } label: {
                        Label("下载", systemImage: "arrow.down.circle")
                    }
#endif

                    Button {
                        activeSheet = .lyricsOptions
                    } label: {
                        Label("歌词设置", systemImage: "textformat")
                    }

                    Button { player.queueSimilarSongs() } label: { Label("播放相似歌曲", systemImage: "wand.and.stars") }
                SleepTimerMenu(player: player)

                    Divider()

                    Button {
                        Platform.copyToPasteboard(
                            string: "https://music.163.com/#/song?id=\(track.id)"
                        )
                        ToastCenter.shared.show(String(localized: "链接已复制"))
                    } label: {
                        Label("复制链接", systemImage: "link")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 21, weight: .medium))
                        .foregroundStyle(.white.opacity(0.88))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.pressable)
                .accessibilityLabel("更多操作")
                .accessibilityIdentifier("immersiveMoreMenu")
                .nowPlayingMorphControlsFade()
            }
        }
        .accessibilityElement(children: .contain)
        .contentShape(Rectangle())
        .onChange(of: activeSheet) { sheet in
            NowPlayingMorphStore.shared.setHeaderSheetBlocksDismiss(sheet != nil)
        }
        .onDisappear {
            NowPlayingMorphStore.shared.setHeaderSheetBlocksDismiss(false)
        }
        .onLongPressGesture(minimumDuration: 0.45) {
            withAnimation(.spring(response: 0.36, dampingFraction: 0.86)) {
                settings.lyricsDisplayStyle.toggle()
            }
            ToastCenter.shared.show(settings.lyricsDisplayStyle.displayName)
        }
        .accessibilityHint(String(localized: "长按歌曲信息切换歌词样式"))
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .addToPlaylist:
                if let track = player.currentTrack {
                    AddToPlaylistSheet(track: track)
                } else {
                    EmptyView()
                }
            case .lyricPoster:
                #if os(iOS)
                if let track = player.currentTrack {
                    LyricPosterSheet(track: track, lyrics: player.lyrics?.lines ?? [], currentTime: player.lyricsCursor.playbackTime)
                } else {
                    EmptyView()
                }
                #else
                EmptyView()
                #endif
            case .customCover:
                #if os(iOS)
                if let track = player.currentTrack {
                    CustomCoverPickerSheet(track: track)
                } else {
                    EmptyView()
                }
                #else
                EmptyView()
                #endif
            case .comments:
                if let track = player.currentTrack {
                    SongCommentsSheet(track: track)
                } else {
                    EmptyView()
                }
            case .lyricsOptions:
                LyricPresentationSheet()
                    .environmentObject(player)
                    .environmentObject(settings)
            case .downloads:
                #if os(iOS)
                if let track = player.currentTrack {
                    DownloadOptionsSheet(tracks: [track])
                } else {
                    EmptyView()
                }
                #else
                EmptyView()
                #endif
            }
        }
    }
}

private struct CompactTransportControls: View {
    @EnvironmentObject private var player: PlayerService

    var body: some View {
        HStack(spacing: 0) {
            Button(action: player.isFMMode ? player.fmTrash : player.previous) {
                Image(systemName: player.isFMMode ? "trash" : "backward.fill")
                    .font(.system(size: 25, weight: .semibold))
                    .frame(maxWidth: .infinity, minHeight: 58)
            }
            .accessibilityLabel(player.isFMMode ? "不喜欢" : "上一首")

            Button(action: player.togglePlayPause) {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 36, weight: .bold))
                    .contentTransition(.opacity)
                    .frame(maxWidth: .infinity, minHeight: 64)
            }
            .accessibilityLabel(player.isPlaying ? "暂停" : "播放")

            Button(action: player.next) {
                Image(systemName: "forward.fill")
                    .font(.system(size: 25, weight: .semibold))
                    .frame(maxWidth: .infinity, minHeight: 58)
            }
            .accessibilityLabel("下一首")
        }
        .foregroundStyle(.white)
        .buttonStyle(.pressable)
    }
}

private struct CompactVolumeControl: View {
#if os(iOS)
    @EnvironmentObject private var settings: SettingsManager
    @ObservedObject private var playerLayout = PlayerLayoutStore.shared

    var body: some View {
        HStack(spacing: 11) {
            Image(systemName: "speaker.fill")
                .font(.caption2)
            MPSystemVolumeSlider()
                .frame(height: 32)
            Image(systemName: "speaker.wave.3.fill")
                .font(.caption)
        }
        .foregroundStyle(.white.opacity(0.7))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("系统音量")
        .moumusicPlayerLayout(playerLayout.entry(for: .volume, mode: settings.nowPlayingMode))
    }
#else
    @EnvironmentObject private var player: PlayerService
    @State private var isDragging = false

    var body: some View {
        HStack(spacing: 11) {
            Image(systemName: "speaker.fill")
                .font(.caption2)
            // One GeometryReader with the gesture on the ZStack. A nested
            // GeometryReader (the old TranslucentSliderTrack) silently dropped
            // the drag, so the volume slider did nothing (#37).
            GeometryReader { geo in
                let width = geo.size.width
                let fraction = min(max(CGFloat(player.volume), 0), 1)
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.28))
                    Capsule().fill(.white.opacity(0.78))
                        .frame(width: width * fraction)
                }
                .frame(height: isDragging ? 10 : 6)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            isDragging = true
                            updateVolume(at: value.location.x, width: width)
                        }
                        .onEnded { value in
                            updateVolume(at: value.location.x, width: width)
                            isDragging = false
                        }
                )
                .animation(.spring(response: 0.24, dampingFraction: 0.82), value: isDragging)
            }
            .frame(height: 24)
            .accessibilityElement()
            .accessibilityLabel("音量")
            .accessibilityValue("\(Int((player.volume * 100).rounded()))%")
            .accessibilityAdjustableAction(adjustVolume)
            Image(systemName: "speaker.wave.3.fill")
                .font(.caption)
        }
        .foregroundStyle(.white.opacity(0.7))
    }

    private func updateVolume(at location: CGFloat, width: CGFloat) {
        guard width > 0 else { return }
        player.volume = Float(min(max(location / width, 0), 1))
    }

    private func adjustVolume(_ direction: AccessibilityAdjustmentDirection) {
        let step: Float = 0.05
        switch direction {
        case .increment:
            player.volume = min(player.volume + step, 1)
        case .decrement:
            player.volume = max(player.volume - step, 0)
        @unknown default:
            break
        }
    }
#endif
}

#if os(iOS)
/// MPVolumeView keeps its slider near the top of its bounds, so next to the speaker icons the track sat higher
/// than their centre line. Keep the slider spanning the full width and vertically centred.
private final class CenteredVolumeView: MPVolumeView {
    override func layoutSubviews() {
        super.layoutSubviews()
        guard let slider = subviews.compactMap({ $0 as? UISlider }).first else { return }
        var frame = slider.frame
        frame.origin.x = 0
        frame.size.width = bounds.width
        frame.origin.y = ((bounds.height - frame.height) / 2).rounded()
        slider.frame = frame
    }
}

private struct MPSystemVolumeSlider: UIViewRepresentable {
    func makeUIView(context: Context) -> MPVolumeView {
        let view = CenteredVolumeView(frame: .zero)
        view.showsRouteButton = false
        view.showsVolumeSlider = true
        view.tintColor = .white
        if let slider = view.subviews.compactMap({ $0 as? UISlider }).first {
            slider.minimumTrackTintColor = .white
            slider.maximumTrackTintColor = UIColor.white.withAlphaComponent(0.28)
            slider.accessibilityLabel = "系统音量"
        }
        return view
    }

    func updateUIView(_ uiView: MPVolumeView, context: Context) {}
}
#endif

private struct CompactSecondaryControls: View {
    let showsLyrics: Bool
    let showsQueue: Bool
    let onToggleLyrics: () -> Void
    let onToggleQueue: () -> Void
    var onComments: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 0) {
            secondaryButton(
                icon: showsLyrics && !showsQueue ? "quote.bubble.fill" : "quote.bubble",
                label: showsLyrics ? "显示封面" : "显示歌词",
                isActive: showsLyrics && !showsQueue
            ) { onToggleLyrics() }

            if let onComments {
                secondaryButton(icon: "text.bubble", label: "评论") { onComments() }
            }

            RoutePickerButton(diameter: 44, glyphSize: 17)
                .frame(maxWidth: .infinity)

            secondaryButton(
                icon: "list.bullet",
                label: showsQueue ? "关闭播放队列" : "显示播放队列",
                isActive: showsQueue
            ) { onToggleQueue() }
        }
    }

    private func secondaryButton(
        icon: String,
        label: String,
        isActive: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(isActive ? Theme.accent : .white.opacity(0.72))
                .frame(width: 44, height: 44)
                .background(.white.opacity(0.08), in: Circle())
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.pressable)
        .accessibilityLabel(label)
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }
}

private struct CompactQueueContent: View {
    @EnvironmentObject private var player: PlayerService
    @State private var queueAnchor = UUID()
    /// 点“定位当前”后短暂点亮当前歌曲那一行，避免滚过去了却看不出是它。
    @State private var locatesCurrent = false
    @State private var locateHighlightTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack(spacing: 10) {
                modeButton(
                    icon: "arrow.right",
                    label: "顺序播放",
                    isActive: !player.shuffleEnabled && player.repeatMode == .off,
                    action: enableSequentialPlayback
                )
                modeButton(
                    icon: "shuffle",
                    label: player.shuffleEnabled ? "关闭随机播放" : "随机播放",
                    isActive: player.shuffleEnabled,
                    action: player.toggleShuffle
                )
                modeButton(
                    icon: "repeat",
                    label: "列表循环",
                    isActive: player.repeatMode == .all
                ) {
                    player.repeatMode = player.repeatMode == .all ? .off : .all
                }
                modeButton(
                    icon: "repeat.1",
                    label: "单曲循环",
                    isActive: player.repeatMode == .one
                ) {
                    player.repeatMode = player.repeatMode == .one ? .off : .one
                }
            }

            HStack(alignment: .firstTextBaseline) {
                Text("继续播放")
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.white)
                Spacer()
                Button {
                    withAnimation(.easeInOut(duration: 0.3)) {
                        queueAnchor = UUID()
                    }
                    flashCurrentRow()
                } label: {
                    Label("定位当前", systemImage: "scope")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.8))
                }
                .buttonStyle(.plain)
                Text("\(player.upcomingTracks.count) 首")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.46))
            }

            if player.upcomingTracks.isEmpty && player.currentTrack == nil {
                VStack(spacing: 8) {
                    Image(systemName: "list.bullet")
                        .font(.system(size: 28, weight: .light))
                    Text("播放队列是空的")
                        .font(.subheadline.weight(.semibold))
                }
                .foregroundStyle(.white.opacity(0.5))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    List {
                        if let current = player.currentTrack {
                            CompactQueueRow(track: current, isCurrent: true)
                                .id("queue-current")
                                .padding(.vertical, 3)
                                // 直接画在行内容上：listRowBackground 在 List 里
                                // 不一定跟随状态刷新，之前点了“定位当前”看不到高亮。
                                .background {
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .fill(Theme.accent.opacity(locatesCurrent ? 0.20 : 0))
                                        .overlay {
                                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                                .strokeBorder(Theme.accent.opacity(locatesCurrent ? 0.70 : 0),
                                                              lineWidth: 1.2)
                                        }
                                        .padding(.horizontal, 6)
                                }
                                .modifier(QueueRowChrome())
                        }
                        ForEach(Array(player.upcomingTracks.enumerated()), id: \.element.playbackKey) { _, track in
                            CompactQueueRow(track: track)
                                .id(track.playbackKey)
                                .modifier(QueueRowChrome())
                                // 自带拖拽预览是纯黑无边缘的快照，换成圆角描边的浮动卡片。
                                .onDrag {
                                    NSItemProvider(object: track.playbackKey as NSString)
                                } preview: {
                                    QueueDragPreview(track: track)
                                }
                                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                    Button(role: .destructive) {
                                        player.removeFromUpcoming(track)
                                    } label: {
                                        Label("移除", systemImage: "trash")
                                    }
                                }
                                .contextMenu {
                                    Button(role: .destructive) {
                                        player.removeFromUpcoming(track)
                                    } label: {
                                        Label("从队列移除", systemImage: "trash")
                                    }
                                }
                        }
                        // 长按拖动即可调整接下来的播放顺序。
                        .onMove { player.moveUpcoming(fromOffsets: $0, toOffset: $1) }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .scrollIndicators(.hidden)
                    .mask(
                        LinearGradient(
                            colors: [.black, .black, .clear],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .onChange(of: queueAnchor) { _ in
                        withAnimation(.easeInOut(duration: 0.3)) {
                            proxy.scrollTo("queue-current", anchor: .center)
                        }
                    }
                }
            }
        }
        .padding(.top, 6)
    }

    private func flashCurrentRow() {
        locateHighlightTask?.cancel()
        withAnimation(.easeOut(duration: 0.18)) { locatesCurrent = true }
        locateHighlightTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_400_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.45)) { locatesCurrent = false }
        }
    }

    private func modeButton(
        icon: String,
        label: String,
        isActive: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(isActive ? Color.black.opacity(0.76) : .white.opacity(0.76))
                .frame(maxWidth: .infinity, minHeight: 42)
                .background(
                    isActive ? AnyShapeStyle(.white.opacity(0.66)) : AnyShapeStyle(.white.opacity(0.1)),
                    in: Capsule()
                )
        }
        .buttonStyle(.pressable)
        .accessibilityLabel(label)
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }

    private func enableSequentialPlayback() {
        if player.shuffleEnabled {
            player.toggleShuffle()
        }
        player.repeatMode = .off
    }
}

private struct CompactQueueRow: View {
    let track: Track
    var isCurrent: Bool = false

    @EnvironmentObject private var player: PlayerService

    var body: some View {
        Button {
            guard !isCurrent else { return }
            player.jumpTo(track)
        } label: {
            HStack(spacing: 11) {
                CachedAsyncImage(url: track.album.picUrl?.resizedImageURL(120), animated: false)
                    .frame(width: 46, height: 46)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        Text(track.name)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(isCurrent ? Theme.accent : .white.opacity(0.9))
                            .lineLimit(1)
                        if track.isVIP { VIPBadge(level: track.vipLevel) }
                    }
                    Text(track.artistNames)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.48))
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                if isCurrent {
                    PlayingIndicator(animating: player.isPlaying)
                } else {
                    Text(Formatters.duration(track.duration))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.36))
                }
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(track.name)，\(track.artistNames)")
    }
}

/// List 里的队列行：去掉默认背景、分隔线与左右缩进，贴合播放页的深色浮层。
private struct QueueRowChrome: ViewModifier {
    func body(content: Content) -> some View {
        content
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets(top: 2, leading: 0, bottom: 2, trailing: 0))
    }
}

/// 长按拖动队列歌曲时的浮起预览：圆角、描边、投影，而不是系统的纯黑快照。
private struct QueueDragPreview: View {
    let track: Track

    var body: some View {
        HStack(spacing: 11) {
            CachedAsyncImage(url: track.album.picUrl?.resizedImageURL(120), animated: false)
                .frame(width: 46, height: 46)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

            VStack(alignment: .leading, spacing: 3) {
                Text(track.name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Text(track.artistNames)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.6))
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(width: 320)
        .background {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(LinearGradient(colors: [Color(white: 0.24), Color(white: 0.15)],
                                     startPoint: .top, endPoint: .bottom))
                .overlay {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.8)
                }
                .shadow(color: .black.opacity(0.38), radius: 14, y: 7)
        }
        .environment(\.colorScheme, .dark)
    }
}



private struct IOSMinimalLyricsColumn: View {
    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var settings: SettingsManager

    // Kept for call-site compatibility; Coda's column sizes type from its
    // width, so these no longer drive the rendering.
    var fontSize: CGFloat = 26
    var inactiveFontSize: CGFloat = 26
    let onClose: () -> Void

    var body: some View {
        // The minimal column's center-line selection (drag to a guide line,
        // then tap the selected row to seek) has no counterpart in Coda's
        // column and is retired: browsing follows Coda's scroll behaviour
        // and every row seeks directly on tap.
        Group {
            if let lyrics = player.lyrics, !lyrics.isEmpty {
                AppleMusicLyricsColumn(lyrics: lyrics)
                    .environment(\.nowPlayingLyricsPresented, player.showNowPlaying)
            } else if player.lyrics != nil, player.lyrics?.isInstrumental != true {
                VStack(spacing: 10) {
                    Image(systemName: "quote.bubble")
                        .font(.system(size: 32, weight: .light))
                        .foregroundStyle(.white.opacity(0.45))
                    Text("暂无歌词")
                        .font(.system(size: 15))
                        .foregroundStyle(.white.opacity(0.65))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if player.lyrics?.isInstrumental == true {
                VStack(spacing: 10) {
                    Image(systemName: "music.quarternote.3")
                        .font(.system(size: 36, weight: .light))
                        .foregroundStyle(.white.opacity(0.4))
                    Text("纯音乐，请欣赏")
                        .font(.system(size: 15))
                        .foregroundStyle(.white.opacity(0.6))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView()
                    .controlSize(.small)
                    .tint(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background {
            // Tap on empty space still closes the minimal lyrics page;
            // row taps seek and scroll gestures browse, as before.
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture(perform: onClose)
        }
        .onLongPressGesture(minimumDuration: 0.45) {
            withAnimation(.spring(response: 0.36, dampingFraction: 0.86)) {
                settings.lyricsDisplayStyle.toggle()
            }
            ToastCenter.shared.show(settings.lyricsDisplayStyle.displayName)
        }
        .accessibilityIdentifier("syncedLyricsScroll")
    }
}


// MARK: - Minimal track info row

private struct MinimalTrackInfoRow: View {
    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var settings: SettingsManager
    @ObservedObject private var favorites = FavoritesStore.shared
    @State private var showAddToPlaylist = false
    @State private var showComments = false
    @State private var showLyricsOptions = false
#if os(iOS)
    @State private var showDownloads = false
#endif
    @State private var airPlayRequest = 0
    var metadataOnly = false
    var actionsOnly = false

    var body: some View {
        Group {
            if metadataOnly {
                metadata(alignment: .center, textAlignment: .center)
                    .padding(.horizontal, 48)
            } else if actionsOnly {
                if let track = player.currentTrack {
                    HStack {
                        Spacer()
                        moreMenu(for: track)
                    }
                }
            } else {
                HStack(spacing: 8) {
                    metadata(alignment: .leading, textAlignment: .leading)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if let track = player.currentTrack {
                        moreMenu(for: track)
                    }
                }
            }
        }
        .sheet(isPresented: $showAddToPlaylist) {
            if let track = player.currentTrack {
                AddToPlaylistSheet(track: track)
            }
        }
        .sheet(isPresented: $showComments) {
            if let track = player.currentTrack {
                SongCommentsSheet(track: track)
            }
        }
        .sheet(isPresented: $showLyricsOptions) {
            LyricPresentationSheet()
                .environmentObject(player)
                .environmentObject(settings)
        }
#if os(iOS)
        .sheet(isPresented: $showDownloads) {
            if let track = player.currentTrack {
                DownloadOptionsSheet(tracks: [track])
            }
        }
        .onChange(of: showAddToPlaylist) { _ in reportInfoRowSheetBlock() }
        .onChange(of: showComments) { _ in reportInfoRowSheetBlock() }
        .onChange(of: showLyricsOptions) { _ in reportInfoRowSheetBlock() }
        .onChange(of: showDownloads) { _ in reportInfoRowSheetBlock() }
        .onDisappear {
            NowPlayingMorphStore.shared.setInfoRowSheetBlocksDismiss(false)
        }
#endif
    }

    #if os(iOS)
    private func reportInfoRowSheetBlock() {
        NowPlayingMorphStore.shared.setInfoRowSheetBlocksDismiss(
            showAddToPlaylist || showComments || showLyricsOptions || showDownloads
        )
    }
    #endif

    private func metadata(
        alignment: HorizontalAlignment,
        textAlignment: TextAlignment
    ) -> some View {
        VStack(alignment: alignment, spacing: 4) {
            PlayerTitleRow(
                name: player.currentTrack?.name ?? "",
                vipLevel: player.currentTrack?.vipLevel ?? 0,
                titleSize: 17,
                centered: textAlignment == .center
            )
            PlayerArtistLink(font: .footnote, opacity: 0.62, centered: textAlignment == .center)
        }
        .multilineTextAlignment(textAlignment)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("immersiveTrackMetadata")
    }

    private func moreMenu(for track: Track) -> some View {
        Menu {
            let liked = favorites.contains(track)
            Button {
                let isLiked = favorites.toggle(track)
                ToastCenter.shared.show(isLiked ? "已加入本地收藏" : "已取消本地收藏")
            } label: {
                Label(liked ? "取消收藏" : "收藏歌曲", systemImage: liked ? "heart.fill" : "heart")
            }

            Button {
                airPlayRequest += 1
            } label: {
                Label("AirPlay", systemImage: "airplayaudio")
            }

            Button {
                player.addToPlayNext(track)
            } label: {
                Label("下一首播放", systemImage: "text.line.first.and.arrowtriangle.forward")
            }

            Button {
                showAddToPlaylist = true
            } label: {
                Label("加入歌单…", systemImage: "music.note.list")
            }

            Button {
                showComments = true
            } label: {
                Label("查看评论", systemImage: "text.bubble")
            }

            PlayerPlaybackModeMenu()

            Menu {
                ForEach(LyricsDisplayStyle.allCases) { style in
                    Button {
                        withAnimation(AppAnimation.standard) {
                            settings.lyricsDisplayStyle = style
                        }
                    } label: {
                        HStack {
                            Text(style.displayName)
                            if style == settings.lyricsDisplayStyle {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                Label("歌词样式", systemImage: "textformat")
            }

            LyricsSourceMenu()

            Button {
                showLyricsOptions = true
            } label: {
                Label("歌词设置…", systemImage: "slider.horizontal.3")
            }

#if os(iOS)
            Button {
                showDownloads = true
            } label: {
                Label("下载歌曲", systemImage: "arrow.down.circle")
            }
#endif

            Menu {
                ForEach([0.5, 0.75, 1.0, 1.25, 1.5, 2.0], id: \.self) { rate in
                    Button {
                        player.playbackRate = Float(rate)
                    } label: {
                        HStack {
                            Text("\(rate)×")
                            if abs(Double(player.playbackRate) - rate) < 0.01 {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                Label("播放速度", systemImage: "speedometer")
            }

            Button { player.queueSimilarSongs() } label: { Label("播放相似歌曲", systemImage: "wand.and.stars") }
                SleepTimerMenu(player: player)

            Divider()

            Button {
                Platform.copyToPasteboard(
                    string: "https://music.163.com/#/song?id=\(track.id)"
                )
                ToastCenter.shared.show(String(localized: "链接已复制"))
            } label: {
                Label("复制链接", systemImage: "link")
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(.white.opacity(0.88))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
        .accessibilityLabel("更多操作")
        .accessibilityIdentifier("immersiveMoreMenu")
        .background {
            RoutePickerButton(
                diameter: 1, glyphSize: 1, request: airPlayRequest,
                tint: .clear, background: .clear
            )
            .opacity(0.01)
        }
    }
}

private struct MinimalTransportControls: View {
    @EnvironmentObject private var player: PlayerService
    let backdrop: ArtworkColors
    @Binding var showQueue: Bool

    var body: some View {
        HStack(spacing: 0) {
            Button {
                showQueue = true
            } label: {
                Image(systemName: "list.bullet")
                    .font(.system(size: 20, weight: .semibold))
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            }
            .accessibilityLabel("播放列表")
            .accessibilityIdentifier("immersivePlaylistButton")
                .frame(maxWidth: .infinity)

            Button(action: player.isFMMode ? player.fmTrash : player.previous) {
                Image(systemName: player.isFMMode ? "trash" : "backward.fill")
                    .font(.system(size: 25, weight: .semibold))
                    .frame(maxWidth: .infinity, minHeight: 58)
            }
            .accessibilityLabel(player.isFMMode ? "不喜欢" : "上一首")

            Button(action: player.togglePlayPause) {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 38, weight: .bold))
                    .contentTransition(.opacity)
                    .frame(maxWidth: .infinity, minHeight: 64)
            }
            .accessibilityLabel(player.isPlaying ? "暂停" : "播放")

            Button(action: player.next) {
                Image(systemName: "forward.fill")
                    .font(.system(size: 25, weight: .semibold))
                    .frame(maxWidth: .infinity, minHeight: 58)
            }
            .accessibilityLabel("下一首")
        }
        .foregroundStyle(.white)
        .buttonStyle(.pressable)
        .sheet(isPresented: $showQueue) {
            queueSheet
        }
    }

    @ViewBuilder
    private var queueSheet: some View {
        if #available(iOS 16.4, *) {
            MinimalQueueSheet(backdrop: backdrop)
                .presentationDetents([.fraction(0.5)])
                .presentationBackgroundInteraction(.enabled)
        } else {
            MinimalQueueSheet(backdrop: backdrop)
                .presentationDetents([.fraction(0.5)])
        }
    }

}

private struct MinimalQueueSheet: View {
    @EnvironmentObject private var player: PlayerService
    let backdrop: ArtworkColors

    var body: some View {
        NavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 2) {
                    if let current = player.currentTrack {
                        MinimalQueueSectionLabel("正在播放")
                        MinimalQueueRow(track: current, isCurrent: true)

                        if !player.upcomingTracks.isEmpty {
                            MinimalQueueSectionLabel("即将播放")
                                .padding(.top, 10)
                            ForEach(
                                Array(player.upcomingTracks.prefix(100).enumerated()),
                                id: \.offset
                            ) { _, track in
                                MinimalQueueRow(track: track, isCurrent: false)
                            }
                        }
                    } else {
                        VStack(spacing: 8) {
                            Image(systemName: "list.bullet")
                                .font(.system(size: 28, weight: .light))
                            Text("播放队列是空的")
                                .font(.subheadline.weight(.semibold))
                        }
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 240)
                    }
                }
                .padding(10)
            }
            .navigationTitle("播放列表")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Text("\(player.upcomingTracks.count + (player.hasCurrentTrack ? 1 : 0)) 首")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .background(queueBackdrop)
    }

    private var queueBackdrop: some View {
        ZStack {
            LinearGradient(
                colors: [backdrop.primary, backdrop.secondary],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Color.black.opacity(0.45)
        }
        .ignoresSafeArea()
    }
}

private struct MinimalQueueSectionLabel: View {
    let text: LocalizedStringKey

    init(_ text: LocalizedStringKey) {
        self.text = text
    }

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
    }
}

private struct MinimalQueueRow: View {
    let track: Track
    let isCurrent: Bool

    @EnvironmentObject private var player: PlayerService

    var body: some View {
        Button {
            guard !isCurrent else { return }
            player.jumpTo(track)
        } label: {
            HStack(spacing: 10) {
                CachedAsyncImage(url: track.album.picUrl?.resizedImageURL(96), animated: false)
                    .frame(width: 36, height: 36)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(track.name)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(isCurrent ? Theme.accent : .primary)
                            .lineLimit(1)
                        if track.isVIP { VIPBadge(level: track.vipLevel) }
                    }
                    Text(track.artistNames)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 0)

                if isCurrent {
                    PlayingIndicator(animating: player.isPlaying)
                } else {
                    Text(Formatters.duration(track.duration))
                        .font(.system(size: 10.5).monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

#endif


// MARK: - Scrubber (white-on-dark variant)

struct NowPlayingScrubber: View {
    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var clock = PlayerService.shared.clock
    #if os(iOS)
    @EnvironmentObject private var settings: SettingsManager
    @ObservedObject private var playerLayout = PlayerLayoutStore.shared
    #endif
    let onShowQuality: (() -> Void)?

    @State private var isHovering = false
    @State private var isDragging = false
    @State private var dragProgress: Double = 0

    init(onShowQuality: (() -> Void)? = nil) {
        self.onShowQuality = onShowQuality
    }

    private var fraction: Double {
        guard player.duration > 0 else { return 0 }
        let value = isDragging ? dragProgress : clock.progress
        return min(max(value / player.duration, 0), 1)
    }

    /// 显示的已播放时间同时受总时长约束。
    private var elapsedDisplay: TimeInterval {
        let value = isDragging ? dragProgress : clock.progress
        return player.duration > 0 ? min(value, player.duration) : value
    }

    var body: some View {
        VStack(spacing: 5) {
            GeometryReader { geo in
                let width = geo.size.width
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(.white.opacity(0.25))
                        .frame(height: 4)
                    Capsule()
                        .fill(.white)
                        .frame(width: max(4, width * fraction), height: 4)
                    Circle()
                        .fill(.white)
                        .frame(width: thumbDiameter, height: thumbDiameter)
                        .shadow(color: .black.opacity(0.3), radius: 2, y: 1)
                        .offset(x: width * fraction - thumbDiameter / 2)
                        .opacity(isHovering || isDragging ? 1 : 0)
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard player.duration > 0 else { return }
                            isDragging = true
                            player.isScrubbing = true
                            dragProgress = min(max(value.location.x / width, 0), 1) * player.duration
                            player.updateScrubPreview(dragProgress)
                        }
                        .onEnded { _ in
                            isDragging = false
                            player.seek(to: dragProgress)
                        }
                )
            }
            .frame(height: 14)
            .onHover { hovering in
                withAnimation(AppAnimation.quick) { isHovering = hovering }
            }
            .onDisappear {
                // 拖动中途视图被移除时 onEnded 不会来：按松手处理，
                // 否则 isScrubbing 残留会冻结歌词时钟。
                if isDragging {
                    isDragging = false
                    player.seek(to: dragProgress)
                }
            }

            HStack(alignment: .center, spacing: 8) {
                // 已播放时间永远不超过总时长（音源长度和曲库元数据不一致时，
                // 播放器的真实位置可能先一步超过元数据时长）。
                Text(Formatters.duration(elapsedDisplay))
                    .lineLimit(1)
                Spacer()
                if let onShowQuality {
                    Button(action: onShowQuality) {
                        Label(qualityDisplayName, systemImage: "waveform")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.78))
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("选择播放音质，当前为\(qualityDisplayName)")
                }
                Spacer()
                Text(Formatters.duration(player.duration))
            }
            .font(.system(size: 10.5).monospacedDigit())
            .foregroundStyle(.white.opacity(0.55))
        }
        #if os(iOS)
        .moumusicPlayerLayout(playerLayout.entry(for: .progress, mode: settings.nowPlayingMode))
        #endif
    }

    private var thumbDiameter: CGFloat {
        isDragging ? 13 : (isHovering ? 11 : 9)
    }

    private var qualityDisplayName: String {
        // A resolver finishes asynchronously.  Do not let a late result from
        // the previous track leak into the compact player while the new URL
        // is still being resolved.
        if player.servedQualityTrackKey == player.currentTrack?.playbackKey,
           let served = player.servedQuality {
            return AudioQuality.resolvedDisplayName(served)
        }
        return "检测中"
    }
}

#if os(iOS)
/// 人声分离推子（竖版）：居中为原声，向上推偏人声，向下推偏伴奏。
struct VocalSeparationControl: View {
    @ObservedObject private var equalizer = MoumusicEqualizer.shared
    @State private var isDragging = false

    private var steps: Int { equalizer.vocalSteps }
    private var maximum: Int { MoumusicEqualizer.vocalStepMaximum }

    private var stageName: String {
        if steps > 0 { return "人声 +\(steps)" }
        if steps < 0 { return "伴奏 -\(abs(steps))" }
        return "原声"
    }

    var body: some View {
        VStack(spacing: 7) {
            Text("人声")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.white.opacity(0.68))

            GeometryReader { geo in
                let height = geo.size.height
                let span = max(height - 24, 1)
                ZStack {
                    // 凹槽
                    Capsule()
                        .fill(Color.black.opacity(0.30))
                        .frame(width: 8)
                    Capsule()
                        .fill(Color.white.opacity(0.10))
                        .frame(width: 6)

                    // 刻度：中间那道最长最亮
                    ForEach(-maximum...maximum, id: \.self) { tick in
                        Capsule()
                            .fill(tick == 0 ? Color.white.opacity(0.78) : Color.white.opacity(0.26))
                            .frame(width: tick == 0 ? 16 : 8, height: tick == 0 ? 2 : 1.5)
                            .offset(y: -CGFloat(tick) / CGFloat(maximum) * span / 2)
                    }

                    // 从中点向当前档位的填充
                    Capsule()
                        .fill(Theme.accent)
                        .frame(width: 6,
                               height: abs(CGFloat(steps)) / CGFloat(maximum) * span / 2)
                        .offset(y: -CGFloat(steps) / CGFloat(maximum) * span / 4)
                        .opacity(steps == 0 ? 0 : 1)

                    Circle()
                        .fill(Color.white.opacity(0.45))
                        .frame(width: 4, height: 4)

                    // 滑块：白底 + 红色描边
                    Circle()
                        .fill(
                            LinearGradient(colors: [.white, Color(white: 0.86)],
                                           startPoint: .top, endPoint: .bottom)
                        )
                        .overlay {
                            Circle().strokeBorder(Theme.accent, lineWidth: 2.5)
                        }
                        .frame(width: isDragging ? 24 : 20, height: isDragging ? 24 : 20)
                        .shadow(color: .black.opacity(0.35), radius: 5, y: 2)
                        .offset(y: -CGFloat(steps) / CGFloat(maximum) * span / 2)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            isDragging = true
                            let offset = value.location.y - height / 2
                            apply(Int((-offset / (span / 2) * CGFloat(maximum)).rounded()))
                        }
                        .onEnded { _ in isDragging = false }
                )
                .animation(.spring(response: 0.28, dampingFraction: 0.78), value: steps)
            }
            .frame(width: 40, height: 168)

            Text("伴奏")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.white.opacity(0.68))

            Text(stageName)
                .font(.system(size: 9, weight: .bold, design: .rounded))
                .foregroundStyle(Theme.accent)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .frame(minWidth: 48)
                .background(Theme.accent.opacity(0.16), in: Capsule())
        }
        .padding(.vertical, 14)
        .padding(.horizontal, 9)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(.white.opacity(0.14), lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.28), radius: 14, y: 6)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("人声分离")
        .accessibilityValue(stageName)
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: apply(steps + 1)
            case .decrement: apply(steps - 1)
            @unknown default: break
            }
        }
    }

    private func apply(_ value: Int) {
        let clamped = min(maximum, max(-maximum, value))
        guard clamped != equalizer.vocalSteps else { return }
        let wasNeutral = equalizer.vocalSteps == 0
        Haptics.tick()
        equalizer.setVocalSteps(clamped)
        // 第一次离开原声时，如果当前流没有音频 tap（无损等），按 320k 重新解析一次。
        if wasNeutral, clamped != 0, !AudioSpectrum.shared.isLive {
            PlayerService.shared.restartCurrentForAudioProcessing()
        }
    }
}

/// 人声分离推子（横版）：放在唱片架横屏的播放控制与音质之间。
struct VocalSeparationBar: View {
    @ObservedObject private var equalizer = MoumusicEqualizer.shared
    @State private var isDragging = false

    private var steps: Int { equalizer.vocalSteps }
    private var maximum: Int { MoumusicEqualizer.vocalStepMaximum }

    private var stageText: String {
        if steps > 0 { return "人声 +\(steps)" }
        if steps < 0 { return "伴奏 -\(abs(steps))" }
        return "原声"
    }

    var body: some View {
        HStack(spacing: 8) {
            Text("伴奏")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.white.opacity(0.62))

            GeometryReader { geo in
                let width = geo.size.width
                let span = max(width - 22, 1)
                ZStack {
                    Capsule()
                        .fill(Color.black.opacity(0.28))
                        .frame(height: 8)
                    Capsule()
                        .fill(Color.white.opacity(0.10))
                        .frame(height: 6)

                    ForEach(-maximum...maximum, id: \.self) { tick in
                        Capsule()
                            .fill(tick == 0 ? Color.white.opacity(0.78) : Color.white.opacity(0.26))
                            .frame(width: tick == 0 ? 2 : 1.5, height: tick == 0 ? 16 : 8)
                            .offset(x: CGFloat(tick) / CGFloat(maximum) * span / 2)
                    }

                    Capsule()
                        .fill(Theme.accent)
                        .frame(width: abs(CGFloat(steps)) / CGFloat(maximum) * span / 2, height: 6)
                        .offset(x: CGFloat(steps) / CGFloat(maximum) * span / 4)
                        .opacity(steps == 0 ? 0 : 1)

                    Circle()
                        .fill(Color.white)
                        .overlay { Circle().strokeBorder(Theme.accent, lineWidth: 2.5) }
                        .frame(width: isDragging ? 22 : 18, height: isDragging ? 22 : 18)
                        .shadow(color: .black.opacity(0.30), radius: 4, y: 1)
                        .offset(x: CGFloat(steps) / CGFloat(maximum) * span / 2)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            isDragging = true
                            let offset = value.location.x - width / 2
                            apply(Int((offset / (span / 2) * CGFloat(maximum)).rounded()))
                        }
                        .onEnded { _ in isDragging = false }
                )
                .animation(.spring(response: 0.28, dampingFraction: 0.78), value: steps)
            }
            .frame(height: 30)

            Text("人声")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.white.opacity(0.62))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.white.opacity(0.10), in: Capsule())
        .overlay { Capsule().strokeBorder(.white.opacity(0.12), lineWidth: 1) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("人声分离")
        .accessibilityValue(stageText)
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: apply(steps + 1)
            case .decrement: apply(steps - 1)
            @unknown default: break
            }
        }
    }

    private func apply(_ value: Int) {
        let clamped = min(maximum, max(-maximum, value))
        guard clamped != equalizer.vocalSteps else { return }
        let wasNeutral = equalizer.vocalSteps == 0
        Haptics.tick()
        equalizer.setVocalSteps(clamped)
        // 第一次离开原声时，如果当前流没有音频 tap（无损等），按 320k 重新解析一次。
        if wasNeutral, clamped != 0, !AudioSpectrum.shared.isLive {
            PlayerService.shared.restartCurrentForAudioProcessing()
        }
    }
}
#endif

// MARK: - Mini lyrics (compact now-playing)

/// Three synced lyric lines (previous / current / next) filling the gap
/// between the track meta and the transport controls on compact layouts.
/// Tapping opens the full lyrics page.
struct MiniLyricsView: View {
    let onOpen: () -> Void

    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var settings: SettingsManager
    @ObservedObject private var lyricsCursor = PlayerService.shared.lyricsCursor
    #if os(iOS)
    @ObservedObject private var playerLayout = PlayerLayoutStore.shared
    #endif

    private var lines: (previous: LyricLine?, current: LyricLine?, next: LyricLine?) {
        guard let lyrics = player.lyrics, !lyrics.isEmpty else { return (nil, nil, nil) }
        guard let index = lyricsCursor.activeIndex else {
            return (nil, nil, lyrics.lines.first)
        }
        let all = lyrics.lines
        return (
            index > 0 ? all[index - 1] : nil,
            all[index],
            index + 1 < all.count ? all[index + 1] : nil
        )
    }

    var body: some View {
        let (previous, current, next) = lines
        Group {
            if current != nil || next != nil {
                VStack(spacing: 12) {
                    line(previous, emphasized: false)
                    line(current, emphasized: true)
                    line(next, emphasized: false)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .onTapGesture(perform: onOpen)
                .onLongPressGesture(minimumDuration: 0.45) {
                    withAnimation(.spring(response: 0.36, dampingFraction: 0.86)) {
                        settings.lyricsDisplayStyle.toggle()
                    }
                    ToastCenter.shared.show(settings.lyricsDisplayStyle.displayName)
                }
                .animation(.spring(response: 0.4, dampingFraction: 0.85), value: current?.id)
            } else {
                Color.clear
            }
        }
        .nowPlayingMorphLyricsFade()
    }

    /// The old renderer scaled its 30pt base by the layout store's lyric
    /// sizes; keep that so the layout editor still drives the mini rows.
    private func layoutScale(emphasized: Bool) -> CGFloat {
        #if os(iOS)
        (emphasized ? playerLayout.lyricsCurrentLineFontSize
                    : playerLayout.lyricsInactiveLineFontSize) / 30
        #else
        1
        #endif
    }

    @ViewBuilder
    private func line(_ line: LyricLine?, emphasized: Bool) -> some View {
        Group {
            if let line, !line.text.isEmpty {
                // The compact player used to render plain Text here, so long
                // pressing to switch Apple Music/AMLL style only changed the
                // full lyrics page. Reuse the same renderer in every player
                // surface.
                LyricMainText(
                    line: line,
                    isActive: emphasized,
                    size: (emphasized ? 17 : 14) * layoutScale(emphasized: emphasized),
                    weight: emphasized ? .bold : .medium,
                    verbatim: settings.verbatimLyrics,
                    inactiveOpacity: 0.45,
                    alignment: .center
                )
            } else {
                Text(" ")
                    .font(.system(size: emphasized ? 17 : 14,
                                  weight: emphasized ? .bold : .medium))
                    .foregroundStyle(.white.opacity(emphasized ? 1 : 0.45))
            }
        }
        .font(.system(size: emphasized ? 17 : 14,
                      weight: emphasized ? .bold : .medium))
        .foregroundStyle(.white.opacity(emphasized ? 1 : 0.45))
        .lineLimit(1)
        .multilineTextAlignment(.center)
        .padding(.horizontal, 28)
        .id(line?.id)
        .transition(.opacity.combined(with: .move(edge: .bottom)))
    }
}

/// Title plus VIP badge. The badge is pinned after the name and never scrolls.
/// A VIP song gives the marquee a narrower lane so the badge stays visible.
private struct PlayerTitleRow: View {
    let name: String
    let vipLevel: Int
    let titleSize: CGFloat
    var centered = false

    @Environment(\.nowPlayingMorphProgress) private var morphProgress
    @Environment(\.nowPlayingMorphActive) private var morphActive

    private var isVIP: Bool { vipLevel > 0 }

    /// 形变末段与 hero 标题交叉淡化：真实标题行（含 VIP 徽章
    /// 与跑马灯）在 0.9→1 接管，hero 在 0.92→1 退场。
    private var morphTitleOpacity: CGFloat {
        guard morphActive else { return 1 }
        return NowPlayingMorphMath.smoothstep(
            0.9, 1, NowPlayingMorphMath.clamp(morphProgress)
        )
    }

    var body: some View {
        // 短歌名只占文字宽度，VIP 跟在字后面。拉成整行会把徽章顶到右侧按钮旁。
        // 长歌名仍占满剩余宽度并滚动，徽章固定在行尾。
        // 居中模式下左侧留一个等宽占位，让文字本身居中，VIP 只跟在文字后面，不参与居中。
        Group {
            if #available(iOS 16.0, *) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        if centered, isVIP { VIPBadge(level: vipLevel).hidden() }
                        Text(name)
                            .font(.system(size: titleSize, weight: .bold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                        if isVIP { VIPBadge(level: vipLevel) }
                    }
                    HStack(spacing: 6) {
                        if centered, isVIP {
                            VIPBadge(level: vipLevel)
                                .hidden()
                                .layoutPriority(1)
                        }
                        PlayerMarqueeText(
                            name,
                            font: .system(size: titleSize, weight: .bold),
                            color: .white,
                            centered: false,
                            uiFont: .boldSystemFont(ofSize: titleSize),
                            fillsWidth: true
                        )
                        .layoutPriority(0)
                        if isVIP {
                            VIPBadge(level: vipLevel)
                                .layoutPriority(1)
                        }
                    }
                }
            } else {
                // iOS 15 没有 ViewThatFits：固定用可滚动的歌名行。
                HStack(spacing: 6) {
                    if centered, isVIP { VIPBadge(level: vipLevel).hidden() }
                    PlayerMarqueeText(
                        name,
                        font: .system(size: titleSize, weight: .bold),
                        color: .white,
                        centered: false,
                        uiFont: .boldSystemFont(ofSize: titleSize),
                        fillsWidth: true
                    )
                    if isVIP { VIPBadge(level: vipLevel) }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: centered ? .center : .leading)
        .clipped()
        .opacity(morphTitleOpacity)
        .nowPlayingMorphAnchor(.title(fontSize: titleSize, centered: centered))
    }
}

/// The artist line of the player: one tap opens the artist page (a menu when there are several).
private struct PlayerMarqueeText: View {
    let text: String
    let font: Font
    let color: Color
    var centered = false
    var uiFont: UIFont = .boldSystemFont(ofSize: 21)
    /// Title rows keep the VIP badge beside the name instead of the row edge.
    var fillsWidth = true
    @State private var scrollStartedAt = Date()

    init(
        _ text: String,
        font: Font,
        color: Color,
        centered: Bool = false,
        uiFont: UIFont = .boldSystemFont(ofSize: 21),
        fillsWidth: Bool = true
    ) {
        self.text = text
        self.font = font
        self.color = color
        self.centered = centered
        self.uiFont = uiFont
        self.fillsWidth = fillsWidth
    }

    var body: some View {
        let needed = Self.measuredWidth(text, font: uiFont)
        // 不占满行时按文字宽度排，避免 GeometryReader 被压窄后把短文本当成溢出。
        if !fillsWidth {
            marqueeLabel
                .frame(width: needed, alignment: .leading)
                .frame(height: ceil(uiFont.lineHeight))
        } else {
            GeometryReader { geo in
                let width = max(geo.size.width, 1)
                let overflows = needed > width + 2
                ZStack(alignment: .leading) {
                    if overflows {
                        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
                            let gap = max(72, width * 0.5)
                            let travel = needed + gap
                            let duration = max(4.0, Double(travel) / 32)
                            let phase = max(0, timeline.date.timeIntervalSince(scrollStartedAt))
                                .truncatingRemainder(dividingBy: duration + 1.5)
                            let shift = CGFloat(max(0, phase - 1.5) / duration) * travel
                            HStack(spacing: gap) {
                                marqueeLabel
                                marqueeLabel
                            }
                            .offset(x: -shift)
                        }
                    } else {
                        marqueeLabel
                            .frame(width: width, alignment: centered ? .center : .leading)
                    }
                }
                .frame(width: width, height: geo.size.height, alignment: .leading)
                .clipped()
                .onAppear { scrollStartedAt = Date() }
                .onChange(of: text) { _ in scrollStartedAt = Date() }
                .onChange(of: width) { _ in scrollStartedAt = Date() }
            }
            .frame(maxWidth: .infinity)
            .frame(height: ceil(uiFont.lineHeight))
        }
    }

    private static func measuredWidth(_ text: String, font: UIFont) -> CGFloat {
        max(ceil((text as NSString).size(withAttributes: [.font: font]).width), 1)
    }

    private var marqueeLabel: some View {
        Text(text)
            .font(font)
            .foregroundStyle(color)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
    }
}

struct PlayerArtistLink: View {
    @EnvironmentObject private var player: PlayerService
    @Environment(\.nowPlayingMorphProgress) private var morphProgress
    @Environment(\.nowPlayingMorphActive) private var morphActive
    let font: Font
    let opacity: Double
    /// 指定歌手行对应的曲目；不传时用当前播放曲目。
    var track: Track? = nil
    var centered = false

    /// 形变中歌手行在 0.45→0.85 进场（迷你第二行先退场）。
    private var morphArtistOpacity: CGFloat {
        guard morphActive else { return 1 }
        return NowPlayingMorphMath.smoothstep(
            0.45, 0.85, NowPlayingMorphMath.clamp(morphProgress)
        )
    }

    var body: some View {
        artistLinkContent
            .opacity(morphArtistOpacity)
            .allowsHitTesting(!morphActive || morphProgress > 0.85)
    }

    @ViewBuilder
    private var artistLinkContent: some View {
        if let track = track ?? player.currentTrack, !track.artists.isEmpty {
            let label = PlayerMarqueeText(
                track.artistNames,
                font: font,
                color: .white.opacity(opacity),
                centered: centered,
                uiFont: centered ? .systemFont(ofSize: 13.5) : .systemFont(ofSize: 15)
            )
            if track.artists.count == 1 {
                Button { player.openArtist(track.artists[0], for: track) } label: { label }
                    .buttonStyle(.plain)
                    .accessibilityHint("打开歌手页")
            } else {
                Menu {
                    ForEach(track.artists) { artist in
                        Button(artist.name) { player.openArtist(artist, for: track) }
                    }
                } label: { label }
                .accessibilityHint("选择歌手并打开歌手页")
            }
        } else {
            Text("")
        }
    }
}

#if os(iOS)
/// 唱片架模式的横屏锁定。请求失败时（设备不支持/系统受限）保持原样，
/// 布局本身仍然按横屏排版，不会退回竖版唱片架。
@MainActor
enum ShelfOrientation {
    static func lockLandscape() {
        // iPad 的双栏布局需要跟随设备自由旋转，不做方向锁。
        guard UIDevice.current.userInterfaceIdiom == .phone else { return }
        guard #available(iOS 16.0, *) else { return }
        guard let scene = activeScene else { return }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscape)) { _ in }
    }

    static func unlock() {
        guard UIDevice.current.userInterfaceIdiom == .phone else { return }
        guard #available(iOS 16.0, *) else { return }
        guard let scene = activeScene else { return }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: .allButUpsideDown)) { _ in }
    }

    private static var activeScene: UIWindowScene? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
    }
}
#endif

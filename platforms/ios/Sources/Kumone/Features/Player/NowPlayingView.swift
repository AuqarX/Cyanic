import SwiftUI
#if os(iOS)
import MediaPlayer
import UIKit
#endif

/// Full-window now-playing page with three styles: Apple Music/AMLL
/// (official Apple Music layout over a blurred-artwork backdrop),
/// vinyl turntable, and record shelf.

struct NowPlayingView: View {
    /// iPad 双栏布局把播放页嵌进右栏常驻显示：只铺底色和唱片架，
    /// 不再占满窗口、不再显示关闭按钮。
    var embedded = false
    /// iPad 双栏里功能栏收起后，右侧播放页占满整窗：半屏与全屏各用一套版式。
    var fillsWindow = false

    private enum ActiveSheet: String, Identifiable {
        case comments
        case lyricsOptions
        case downloads
        case addToPlaylist
        case lyricPoster
        case customCover

        var id: String { rawValue }
    }

    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var settings: SettingsManager
    @Environment(\.scenePhase) private var scenePhase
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
    @Environment(\.dismissNowPlayingAction) private var dismissNowPlayingAction
    #endif

    @State private var artworkImage: PlatformImage?
    @State private var artworkPlaybackKey: String?
    @State private var colors: ArtworkColors = .fallback
    /// zoom 形变期间沉浸背景的淡入进度（0=纯系统玻璃、
    /// 1=完整封面色背景）：出现时动画到 1、收回触发时
    /// 动画回 0；与几何高度因子相乘（见
    /// backdropMorphOpacity），交互式下滑收回时背景随
    /// 卡片收缩同步退回玻璃（#90 第 4 项）。
    @State private var morphBackdropFade: Double = 0
    /// 呈现内容全局高度占全高比例（形变几何因子）：zoom
    /// 形变以变换缩放呈现内容时全局框高随之变化，据此
    /// 驱动背景/控件的形变进度；几何不反映变换时恒为 1，
    /// 退回纯时间动画，不回退旧观感。
    @State private var morphHeightRatio: CGFloat = 1
    @State private var morphFullHeight: CGFloat = 0
    @State private var showLyricsOnMobile = false
    @State private var activeSheet: ActiveSheet?
    /// 歌手页呈现（iPhone 全屏播放页内）：点歌手名时在播放页
    /// 之上盖一层歌手页，播放页不收起，返回即回到播放页。
    @State private var artistPresentation: PlayerArtistPresentation?
    @State private var airPlayRequest = 0
    #if os(iOS)
    @ObservedObject private var playerLayout = PlayerLayoutStore.shared
    #endif
    @State private var showQueueOnMobile = false
    /// 底部控件簇自动收起：播放中无操作约 4 秒后渐隐收起，
    /// 歌词区扩展占满；任意点按/拖动恢复。暂停、弹窗、菜单、
    /// 拖动进度期间不收起。仅 iOS 非嵌入（iPad 双栏常驻）时生效
    /// （状态跨平台声明，macOS 上恒为不收起）。
    @State private var controlsHidden = false
    /// 队列/歌词开合时歌名行（含星星与 •••）的连续形变命名空间。
    @Namespace private var headerMorphNamespace
    /// 唱片模式唱盘→头部小唱片的形变命名空间。
    @Namespace private var vinylMorphNamespace
    /// 头部小唱片的旋转状态：与唱盘同速续转，形变不跳角。
    @State private var vinylHeaderRotation = RecordRotationState()
    /// 封顶下沉计算用的实测高度（封面组/唱盘组/控件簇/标题行）：
    /// 控件收起后其高度偏好消失，合并时保留最后一次实测值。
    @State private var playerMeasuredHeights: [PlayerHeightSlot: CGFloat] = [:]
    @State private var lastControlsInteraction = Date()
    @State private var controlsAutoHideTask: Task<Void, Never>?
    @State private var moreMenuOpen = false
    /// Apple Music 头部自带菜单的弹窗（歌词设置等）打开期间同样不收起。
    @State private var headerSheetOpen = false
    #if os(iOS)
    /// 唱片架当前聚焦（滑动选中）的曲目下标：只换标题/歌词，不播放。
    @State private var shelfFocus: Int?
    /// 聚焦到非当前播放曲目时，单独取一份歌词做预览。
    @State private var shelfFocusLyrics: [Int: [LyricLine]] = [:]
    @State private var shelfFocusLoading: Set<Int> = []
    #endif

    var body: some View {
        GeometryReader { geo in
            let isCompact = geo.size.width < 720
            let phoneLandscape = isPhoneLandscape(size: geo.size)
            ZStack {
                // 玻璃形变面（#91 真全屏）：fullScreenCover 无
                // 系统玻璃，形变面由内容自带——沉浸背景淡入
                // 前先以玻璃材质承接 zoom 形变（背景页透出），
                // 背景落定后本层退场。嵌入常驻不呈现形变，
                // 不挂本层。
                if !embedded, backdropMorphOpacity < 0.999 {
                    Rectangle()
                        .fill(.ultraThinMaterial)
                        .ignoresSafeArea()
                        .opacity(1 - backdropMorphOpacity)
                }
                Group {
                    if embedded {
                        #if os(iOS)
                        if settings.nowPlayingMode == .shelf {
                            shelfBackdrop
                        } else if settings.nowPlayingMode == .immersive {
                            appleMusicBackdrop
                        } else {
                            artworkBackdrop
                        }
                        #else
                        artworkBackdrop
                        #endif
                    } else {
                        backdrop
                    }
                }
                // 沉浸背景随 zoom 形变淡入：形变早期透出系统
                // 玻璃与下层页面（官方同款），落定后完整封面
                // 色；收回时反向退回玻璃。嵌入常驻恒为 1。
                .opacity(backdropMorphOpacity)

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
            // Pin to the screen width so an intrinsically-wide child can never
            // stretch the ZStack and push the corner overlays off-screen.
            .frame(width: geo.size.width, height: geo.size.height)
            // 形变几何因子：呈现内容全局框高随 zoom 变换缩放
            // 时据此驱动背景/控件进度（交互收回同步退玻璃）；
            // 几何不反映变换时比例恒 1、只走时间动画。
            .onGeometryChange(for: CGFloat.self, of: { $0.frame(in: .global).height }) { newHeight in
                guard newHeight > 0 else { return }
                morphFullHeight = max(morphFullHeight, newHeight)
                morphHeightRatio = morphFullHeight > 0 ? newHeight / morphFullHeight : 1
            }
            #if os(iOS)
            // 控件自动收起的交互感知：点按恢复控件并重置计时，
            // simultaneous 与按钮共存不抢手势；拖动类交互由各
            // 控件自身感知（进度拖动走 isScrubbing 阻断收起、
            // 歌词滚动走 onInterfaceInteraction）。整页不再挂
            // DragGesture，避免与系统 zoom 下滑收回的拖拽竞争、
            // 拖慢收回起手。收起状态下歌词行点按 seek 由歌词
            // 层按 isInterfaceHidden 自行拦截（只恢复不 seek）。
            .simultaneousGesture(
                TapGesture().onEnded { noteControlsInteraction() }
            )
            #endif
            // 下滑收回走系统 zoom 交互收回：歌词滚动与收回的
            // 仲裁由 presentationContentInteraction(.resizes)
            // 协调（歌词滚到顶继续下拉才收回），本页不自绘
            // 收回手势；左边缘收回走呈现层的边缘手势触发
            // 系统 zoom 反向收回（见 NowPlayingPresentation）。
            .overlay(alignment: .topLeading) {
                if !embedded, showsCloseChrome(isCompact: isCompact) || settings.nowPlayingMode == .shelf {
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
                }
            }
            .overlay(alignment: .topTrailing) {
                HStack(spacing: 8) {
                    #if os(iOS)
                    // Apple Music/AMLL 与唱片样式不放右上悬浮窗按钮：两者底部
                    // 功能行中部已有画中画按钮，右上再叠一个会重复。
                    if settings.nowPlayingMode != .immersive, settings.nowPlayingMode != .vinyl,
                       !player.lyricsStore.lyrics.isEmpty {
                        Button {
                            player.floatingLyricsController.toggle()
                        } label: {
                            Image(systemName: player.floatingLyricsController.isActive ? "pip.exit" : "pip.enter")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(player.floatingLyricsController.isActive ? Theme.accent : .white)
                                .frame(width: 36, height: 36)
                                .background(.white.opacity(0.14), in: Circle())
                        }
                        .buttonStyle(.pressable)
                        .accessibilityLabel("悬浮歌词")
                    }
                    #endif

                    if !(isCompact && settings.nowPlayingMode == .immersive) {
                        TrackFavoriteStarButton(
                            controlsHidden: controlsHidden,
                            onControlsInteraction: { noteControlsInteraction() },
                            showsBackground: moreMenuShowsBackground
                        )
                        nowPlayingMoreMenu
                    }
                }
                .padding(.top, chromeTopPadding)
                .padding(.trailing, 20)
            }
            #if os(iOS)
            .modifier(FloatingLyricsAlertModifier(player: player))
            // 人声分离推子：只在这个设置打开时出现，贴在播放器右侧。
            // 唱片架模式改用底部的横向推子，这里不再叠加竖版。
            .overlay(alignment: .trailing) {
                if settings.vocalSeparationEnabled, settings.nowPlayingMode != .shelf, !embedded {
                    VocalSeparationControl()
                        .padding(.trailing, 8)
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
            lastControlsInteraction = Date()
            startControlsAutoHideLoop()
            // 沉浸背景随 zoom 形变淡入（与系统形变时长同量级）。
            withAnimation(.easeOut(duration: 0.5)) {
                morphBackdropFade = 1
            }
        }
        .onChange(of: player.showNowPlaying) { _, show in
            // 点按/边缘/程序化收回在收回起步即退背景；
            // 交互式下滑收回由几何因子同步退玻璃。
            if !show {
                withAnimation(.easeIn(duration: 0.3)) {
                    morphBackdropFade = 0
                }
            }
        }
        .onChange(of: settings.nowPlayingMode) { _ in
            syncModePresentation()
            updateShelfOrientation()
            noteControlsInteraction()
        }
        .onChange(of: player.currentTrack?.playbackKey) { _ in
            // 切歌后控件短暂显示，再按计时收起。
            noteControlsInteraction()
        }
        .onDisappear {
            ShelfOrientation.unlock()
            controlsAutoHideTask?.cancel()
            controlsAutoHideTask = nil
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
                    LyricPosterSheet(track: track, lyrics: player.lyricsStore.lyrics, currentTime: player.karaokeTime)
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
        #if os(iOS)
        // 歌手名点按走播放页内呈现：歌手页盖在播放页之上，
        // 不收起播放页（showNowPlaying 不动），返回即回到播
        // 放页、播放不中断。iPad 双栏嵌入形态不注入，歌手
        // 名回退到 openArtist 的 tab 栈 push 语义。
        .environment(\.openPlayerArtistAction, embedded ? nil : openArtistInPlayer)
        .fullScreenCover(item: $artistPresentation) { presentation in
            playerArtistCover(for: presentation.destination)
        }
        #endif
    }

    /// 歌手名点按（播放页内）：按当前曲平台解析歌手页路由
    /// 后在本页之上呈现；不可跳转（无歌手名/平台不支持）
    /// 时无动作，绝不收起播放页。
    private func openArtistInPlayer(_ artist: ArtistRef, for track: Track) {
        guard let destination = player.artistDestination(for: artist, track: track) else { return }
        noteControlsInteraction()
        artistPresentation = PlayerArtistPresentation(destination: destination)
    }

    #if os(iOS)
    /// 播放页之上盖的歌手页：自带导航栈（专辑/相似歌手等
    /// 下级页在栈内 push，栈根返回即关掉这一层回到播放
    /// 页）。顶栏锚定与 tab 栈同口径：栈外量状态栏 inset
    /// 注入，抵消隐藏导航栏后多出的 inset。
    private func playerArtistCover(for destination: Destination) -> some View {
        GeometryReader { proxy in
            NavigationStack {
                playerArtistRoot(for: destination)
                    .appDestinations()
                    .background(FullScreenPopGestureInstaller())
                    .containerBackground(Color.black, for: .navigation)
            }
            .environment(\.detailTopBarInset, proxy.safeAreaInsets.top)
        }
        .background { Color.black.ignoresSafeArea() }
        .overlay(alignment: .top) {
            PlayerArtistToastOverlay()
        }
        .environmentObject(player)
        .environmentObject(settings)
    }

    @ViewBuilder
    private func playerArtistRoot(for destination: Destination) -> some View {
        switch destination {
        case .artist(let id):
            ArtistDetailView(artistID: id)
        case .lxArtist(let source, let name, let avatarURL, let artistID):
            LXArtistDetailView(source: source, artistName: name, avatarURL: avatarURL,
                               artistID: artistID)
        default:
            EmptyView()
        }
    }
    #endif

    private var hasLyricsColumn: Bool {
        if !player.lyricsStore.lyrics.isEmpty { return true }
        return player.lyricsStore.isLoading // still loading — keep layout stable
    }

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

    /// 左上关闭按钮：宽屏（iPad）显示；手机宽度靠顶部拖动条
    /// 点按与下滑/侧滑收回，唱片架手机版另行显示（见 body）。
    private func showsCloseChrome(isCompact: Bool) -> Bool {
        #if os(iOS)
        return !isCompact
        #else
        return true
        #endif
    }



    // MARK: - Backdrop

    /// 沉浸背景形变不透明度：时间淡入 × 几何因子。几何
    /// 因子在框高比例 ≤0.45 时为 0（纯玻璃）、≥0.95 时
    /// 为 1（完整封面色），中间线性过渡；几何不反映
    /// zoom 变换时比例恒 1、因子恒 1，只剩时间淡入。
    private var backdropMorphOpacity: Double {
        guard !embedded else { return 1 }
        let ratio = Double(morphHeightRatio)
        let geometryFactor = ratio > 0.985
            ? 1
            : min(1, max(0, (ratio - 0.45) / 0.5))
        return morphBackdropFade * geometryFactor
    }

    /// 底部控件簇形变不透明度：背景进度过半后才淡入，
    /// 与官方「封面先长大、控件后淡入」一致；收回时
    /// 控件先于背景退场。
    private var morphControlsOpacity: Double {
        guard !embedded else { return 1 }
        return min(1, max(0, (backdropMorphOpacity - 0.45) / 0.55))
    }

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
            } else if settings.nowPlayingMode == .immersive {
                appleMusicBackdrop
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
                isPlaying: player.isPlaying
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

    /// Apple Music/AMLL 背景：封面大幅模糊延展铺满整页
    /// （官方同款氛围），再压纵向暗渐变保证文字可读；
    /// 无封面时回退到取色渐变。
    private var appleMusicBackdrop: some View {
        #if os(iOS)
        let isLight = colorScheme == .light
        #else
        let isLight = false
        #endif
        return ZStack {
            isLight ? Color(white: 0.30) : Color.black
            if let artworkImage {
                Image(platformImage: artworkImage)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .scaleEffect(1.25)
                    .saturation(1.25)
                    .blur(radius: 60, opaque: true)
                    .drawingGroup()
                    .opacity(isLight ? 0.55 : 0.95)
            } else {
                LinearGradient(
                    colors: [colors.primary, colors.secondary],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                )
            }
            LinearGradient(
                colors: [.black.opacity(0.10), .black.opacity(0.22), .black.opacity(0.45)],
                startPoint: .top, endPoint: .bottom
            )
        }
        .clipped()
        .ignoresSafeArea()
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
                    // Rasterize the static blur once per artwork
                    // instead of re-filtering the full-screen layer
                    // on every compositing pass.
                    .drawingGroup()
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
        }
    }

    // MARK: - Layouts

    @ViewBuilder
    private func phoneLandscapeLayout(size: CGSize) -> some View {
        // Landscape iPhones have very little vertical space.  Keep the
        // title, content and transport areas bounded instead of allowing a
        // maxHeight spacer to push the controls below the visual centre.
        let headerHeight: CGFloat = 48
        // 控件收起时高度归零，内容区随之扩展占满。
        let controlsHeight: CGFloat = controlsHidden ? 0 : 92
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

            autoHideControls {
                VStack(spacing: 2) {
                    NowPlayingScrubber(onShowQuality: {})
                        .padding(.horizontal, 16)
                    CompactTransportControls()
                        .frame(maxWidth: 360)
                }
                .frame(height: controlsHeight)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
    }

    /// 宽屏版式：Apple Music/AMLL 与唱片模式走双栏（左封面/
    /// 唱盘、右歌词），唱片架走货架版式。
    @ViewBuilder
    private func wideLayout(size: CGSize) -> some View {
        #if os(iOS)
        switch settings.nowPlayingMode {
        case .immersive:
            padSplitLayout(size: size, full: true, style: .appleMusic)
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
            case .immersive:
                padSplitLayout(size: size, full: false, style: .appleMusic)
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
        case appleMusic
        case vinyl
    }

    /// 每种播放器样式在 iPad 双栏里的比例与装饰开关。
    private struct PadSplitConfig {
        var artworkFraction: CGFloat
        var artworkCap: CGFloat
        var artworkMin: CGFloat
        var showsVolume: Bool
    }

    private func padSplitConfig(style: PadSplitStyle) -> PadSplitConfig {
        switch style {
        case .appleMusic:
            // Apple Music/AMLL：大封面 + 完整歌词栏，底部含音量条。
            return PadSplitConfig(artworkFraction: 0.42, artworkCap: 380,
                                  artworkMin: 180, showsVolume: true)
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
        let artworkSize = max(config.artworkMin, min(artworkCap, artworkLimit))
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

            autoHideControls {
                VStack(spacing: full ? 18 : 12) {
                    NowPlayingScrubber(onShowQuality: {})
                    CompactTransportControls()
                    if config.showsVolume {
                        CompactVolumeControl(onInteraction: { noteControlsInteraction() })
                            .frame(maxWidth: controlsWidth)
                    }
                }
                .padding(.horizontal, horizontalPadding + 4)
                .padding(.bottom, full ? 24 : 12)
            }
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
                    if controlsHidden {
                        noteControlsInteraction()
                        return
                    }
                    withAnimation(AppAnimation.standard) {
                        showLyricsOnMobile = true
                    }
                },
                onNextTrack: player.next,
                onPreviousTrack: player.previous
            )
        case .appleMusic:
            artworkView(size: size)
                .contentShape(Rectangle())
                .onTapGesture {
                    if controlsHidden {
                        noteControlsInteraction()
                        return
                    }
                    withAnimation(AppAnimation.standard) {
                        showLyricsOnMobile.toggle()
                    }
                }
        }
    }

    @ViewBuilder
    private func padSplitLyrics(style: PadSplitStyle) -> some View {
        switch style {
        case .appleMusic:
            IOSImmersiveLyricsColumn(
                isInterfaceHidden: controlsHidden,
                onInterfaceInteraction: { noteControlsInteraction() }
            )
        case .vinyl:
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
        case .immersive:
            appleMusicCompactLayout(size: size)
        case .vinyl:
            vinylCompactLayout(size: size)
        case .shelf:
            shelfCompactLayout(size: size)
        }
        #else
        regularLayout(size: size)
        #endif
    }

    // MARK: - 底部控件自动收起

    /// 任意用户交互（点按、拖动、滚动歌词、切歌）都走这里：
    /// 控件已收起时先恢复，并重置收起计时。
    private func noteControlsInteraction() {
        lastControlsInteraction = Date()
        if controlsHidden {
            withAnimation(controlsHideAnimation) { controlsHidden = false }
        }
        // 自动隐藏环是事件驱动的：交互后重启计时，
        // 否则环可能正处在隐藏后的长睡里。
        startControlsAutoHideLoop()
    }

    private var controlsHideAnimation: Animation {
        #if os(iOS)
        UIAccessibility.isReduceMotionEnabled
            ? .easeInOut(duration: 0.05)
            : .easeInOut(duration: 0.4)
        #else
        .easeInOut(duration: 0.4)
        #endif
    }

    /// 收起被阻断的情形：暂停、弹窗/菜单打开、拖动进度中、
    /// iPad 双栏嵌入、VoiceOver 开启。阻断期间控件保持可见，
    /// 且计时持续重置，解除阻断后重新等满约 4 秒才收起。
    private var controlsAutoHideBlocked: Bool {
        if embedded || !player.isPlaying || activeSheet != nil
            || artistPresentation != nil
            || showQueueOnMobile || moreMenuOpen || headerSheetOpen
            || player.isScrubbing {
            return true
        }
        #if os(iOS)
        if UIAccessibility.isVoiceOverRunning { return true }
        #endif
        return false
    }

    private func startControlsAutoHideLoop() {
        #if os(iOS)
        controlsAutoHideTask?.cancel()
        // 事件驱动而非 250 ms 轮询：睡到隐藏期限再判定；
        // 隐藏后长睡，交互时 noteControlsInteraction 重启
        // 本环。播放页呈现在后台时不再 4 Hz 空转唤醒。
        controlsAutoHideTask = Task { @MainActor in
            while !Task.isCancelled {
                // 后台不判定隐藏（页面不可见）：长睡等回前台，
                // 回前台后按交互时间重新判定。
                if scenePhase != .active {
                    try? await Task.sleep(for: .seconds(5))
                    continue
                }
                if controlsAutoHideBlocked {
                    lastControlsInteraction = Date()
                    if controlsHidden {
                        withAnimation(controlsHideAnimation) { controlsHidden = false }
                    }
                    try? await Task.sleep(for: .milliseconds(500))
                    continue
                }
                let remaining = 4 - Date().timeIntervalSince(lastControlsInteraction)
                if remaining > 0 {
                    try? await Task.sleep(for: .seconds(remaining))
                    continue
                }
                if !controlsHidden {
                    withAnimation(controlsHideAnimation) { controlsHidden = true }
                }
                try? await Task.sleep(for: .seconds(30))
            }
        }
        #endif
    }

    /// 底部控件簇的统一收起包装：收起时整簇渐隐并轻微下移
    /// 离开布局，上方歌词/封面区随之平滑扩展；恢复时反向。
    @ViewBuilder
    private func autoHideControls<Content: View>(
        @ViewBuilder content: () -> Content
    ) -> some View {
        if !controlsHidden {
            content()
                // zoom 形变期间控件后淡入（官方同款时序）；
                // 与自动收起的 transition 叠乘、互不冲突。
                .opacity(morphControlsOpacity)
                .transition(.opacity.combined(with: .move(edge: .bottom)))
        }
    }

    /// 实测高度（无实测时用估算兜底：首帧控件可见、4 秒后才收起，
    /// 收起前必有实测值，估算只覆盖极端首帧）。
    private func measuredHeight(_ slot: PlayerHeightSlot, fallback: CGFloat) -> CGFloat {
        playerMeasuredHeights[slot] ?? fallback
    }

    /// 封顶下沉的顶部留白：控件可见时返回原布局的顶部留白；
    /// 控件收起后，封面组（封面+歌名/歌手/•••）只下沉到组
    /// 中心位于屏高 57% 处（中间偏下），不再被无上限的弹性
    /// 留白推到贴底。钳制保证：不高于可见时位置（只下沉不
    /// 上浮）、组底不越出屏底（标题完整可见）。恢复显示时
    /// 随 controlsHidden 的动画平滑回到原位。
    private func sinkCappedTopSpace(
        screenHeight: CGFloat,
        fixedTop: CGFloat,
        groupHeight: CGFloat,
        shownTopSpace: CGFloat
    ) -> CGFloat {
        guard controlsHidden else { return shownTopSpace }
        let target = screenHeight * 0.57 - groupHeight / 2 - fixedTop
        let maxTop = max(shownTopSpace, screenHeight - fixedTop - groupHeight)
        return min(max(target, shownTopSpace), maxTop)
    }

    /// 把实测高度上报到 playerMeasuredHeights 的修饰。
    private func measureHeight(_ slot: PlayerHeightSlot) -> some ViewModifier {
        PlayerHeightMeasureModifier(slot: slot)
    }

    /// 接收各槽位实测高度并合并（消失的槽位保留旧值）。
    private func absorbMeasuredHeights(_ values: [PlayerHeightSlot: CGFloat]) {
        for (slot, height) in values where height > 0 {
            playerMeasuredHeights[slot] = height
        }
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

    /// 唱片架队列按钮：官方高亮（打开=白圆+深图标），
    /// 悬浮在控件簇上方右端，不挤动底部控件。
    private var shelfQueueButton: some View {
        Button {
            noteControlsInteraction()
            withAnimation(ImmersiveArtworkTransition.animation) {
                showQueueOnMobile.toggle()
            }
        } label: {
            Image(systemName: "list.bullet")
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(showQueueOnMobile ? Color.black.opacity(0.85) : .white.opacity(0.85))
                .frame(width: 36, height: 36)
                .background(showQueueOnMobile ? Color.white : Color.white.opacity(0.14), in: Circle())
                .overlay(alignment: .topTrailing) {
                    if let badgeSymbol = QueueModeBadge.symbol(player: player) {
                        QueueModeBadge(symbol: badgeSymbol, showsQueue: showQueueOnMobile)
                            .offset(x: 13, y: -9)
                    }
                }
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
        .accessibilityLabel(showQueueOnMobile ? "关闭播放队列" : "显示播放队列")
        .accessibilityAddTraits(showQueueOnMobile ? .isSelected : [])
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
            if isCurrent {
                MeloXLyricsHost(
                    player: player,
                    presentation: .landscape,
                    isInterfaceHidden: controlsHidden,
                    onInterfaceInteraction: { noteControlsInteraction() }
                )
                .overlay(alignment: .bottomLeading) {
                    LyricsTranslationToggleButton()
                        .padding(.leading, 16)
                        .padding(.bottom, 16)
                }
            } else if let track = shelfFocusTrack, let lines = shelfFocusLyrics[track.id] {
                // Static preview of a non-playing track: plain rows, no seek.
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 16) {
                        if lines.isEmpty {
                            Text("暂无歌词")
                                .foregroundStyle(.white.opacity(0.45))
                        } else {
                            ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(line.text)
                                        .font(.system(
                                            size: index == 0 ? playerLayout.lyricsCurrentLineFontSize : playerLayout.lyricsInactiveLineFontSize,
                                            weight: index == 0 ? .semibold : .regular))
                                        .foregroundStyle(index == 0 ? .white : .white.opacity(0.55))
                                    if let translation = line.translation,
                                       !translation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                        Text(translation)
                                            .font(.system(size: 15, weight: .medium))
                                            .foregroundStyle(.white.opacity(index == 0 ? 0.7 : 0.35))
                                    }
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
                    .foregroundStyle(.white.opacity(0.45))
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
        let controlsHeight: CGFloat = vocal ? (landscape ? 124 : 168) : (landscape ? 104 : 118)
        // 竖屏歌词整体再上移 15pt：加高容器顶部留白（内容顶部对齐），
        // 这样只看歌词上移，下方进度与控制在原位。
        let lyricsHeight: CGFloat = shelfIsPad ? 108 : (landscape ? 76 : 99)
        // 全屏时左上角有展开/关闭按钮，标题左右都要避开。
        let headerInset: CGFloat = (embedded && !fillsWindow) ? 28 : 78
        return VStack(spacing: 2) {
            shelfTrackHeader
                .padding(.leading, showQueueOnMobile ? 84 : headerInset)
                .padding(.trailing, max(headerInset, 116))
                .padding(.top, 6)
                .offset(y: shelfIsPad ? (fillsWindow ? 20 : 8) : 0)

            // 队列开合形变：同一 SCNView 连续收缩/放大，
            // 打开时整架缩到头部小封面位（居中封面随之落位），
            // 不重建 3D 场景、无双影。
            RecordShelfView(
                tracks: player.activeQueue,
                currentIndex: player.currentIndex,
                currentArtwork: artworkPlaybackKey == player.currentTrack?.playbackKey ? artworkImage : nil,
                wide: shelfIsPad && fillsWindow,
                landscape: size.width > size.height,
                isPad: shelfIsPad,
                centerCoverScale: player.isPlaying ? 1 : 0.733,
                onSelect: player.playQueueIndex,
                onFocus: { index in
                    if shelfFocus != index { shelfFocus = index }
                }
            )
            .frame(
                width: showQueueOnMobile ? 56 : nil,
                height: showQueueOnMobile ? 56 : nil
            )
            .frame(
                maxWidth: .infinity,
                maxHeight: showQueueOnMobile ? 8 : .infinity,
                alignment: showQueueOnMobile ? .topLeading : .center
            )
            .offset(y: showQueueOnMobile ? -56 : 0)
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
            .allowsHitTesting(!showQueueOnMobile)

            if showQueueOnMobile {
                CompactQueueContent()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.horizontal, 16)
                    .transition(.asymmetric(
                        insertion: .opacity
                            .combined(with: .offset(y: 14))
                            .animation(.spring(response: 0.38, dampingFraction: 0.9).delay(0.06)),
                        removal: .opacity.animation(.easeOut(duration: 0.16))
                    ))
            } else if showsSideLyrics {
                // 歌词已经移到右侧栏，这里只留一点缝给底部控件。
                Color.clear.frame(height: 8)
            } else {
                shelfLyricsPreview(landscape: landscape)
                    .frame(height: lyricsHeight, alignment: .top)
                    .clipped()
                    .padding(.bottom, shelfIsPad ? 17 : (landscape ? 5 : 10))
            }

            autoHideControls {
            VStack(spacing: landscape ? 10 : 14) {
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
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 8)
        .padding(.bottom, shelfIsPad ? (fillsWindow ? 26 : 6) : 0)
        .frame(width: size.width, height: size.height, alignment: .top)
        .clipped()
        .overlay(alignment: .bottomTrailing) {
            shelfQueueButton
                .padding(.trailing, 18)
                .padding(.bottom, controlsHeight + 12)
        }
    }

    /// 聚焦到非当前播放曲目时，单独拉一份歌词做预览（只展示，不播放）。
    /// Goes through MeloX's source race first, then Echo's platform supply.
    private func loadShelfFocusLyrics() async {
        guard let track = shelfFocusTrack,
              track.id != player.currentTrack?.id,
              shelfFocusLyrics[track.id] == nil,
              !shelfFocusLoading.contains(track.id) else { return }
        shelfFocusLoading.insert(track.id)
        defer { shelfFocusLoading.remove(track.id) }
        let sourceKey = (track.source ?? track.sourceMetadata["source"] ?? "").lowercased()
        var neteaseID: Int? = ["wy", "netease", "163", ""].contains(sourceKey) ? track.id : nil
        if neteaseID == nil {
            neteaseID = try? await NeteaseAPI.matchingSong(for: track, requireDuration: false)?.id
        }
        var lines = (try? await player.lyricsStore.fetch(for: Song(track: track, neteaseID: neteaseID))) ?? []
        if lines.isEmpty {
            lines = await EchoPlatformLyricsFallback.lines(for: track)
        }
        guard !Task.isCancelled else { return }
        shelfFocusLyrics[track.id] = lines
    }

    /// 唱片架下方的歌词预览：上一句 / 当前句 / 下一句，跟随聚焦的唱片。
    private func shelfLyricsPreview(landscape: Bool) -> some View {
        let focusTrack = shelfFocusTrack
        let isCurrent = focusTrack?.id == player.currentTrack?.id
        let lines: [LyricLine] = isCurrent ? player.lyricsStore.lyrics
            : (focusTrack.flatMap { shelfFocusLyrics[$0.id] } ?? [])
        let active = isCurrent
            ? (player.currentLyricLine.flatMap { current in lines.firstIndex { $0.id == current.id } } ?? 0)
            : 0
        let loading = !isCurrent && focusTrack != nil && shelfFocusLyrics[focusTrack!.id] == nil
        // 与 MiniLyricsView 同口径放大：默认设置下竖屏当前行 20pt、
        // 预览行约 13pt（旧值 16/约 11，预览行偏小）。
        let bigSize: CGFloat = shelfIsPad ? 24 : (landscape ? 18 : 20)
        let activeScale = playerLayout.lyricsCurrentLineFontSize / 30
        let inactiveScale = playerLayout.lyricsInactiveLineFontSize / 30
        let rowHeight: CGFloat = shelfIsPad ? 31 : 25
        return VStack(spacing: shelfIsPad ? 5 : (landscape ? 3 : 4)) {
            ForEach(-1...1, id: \.self) { offset in
                let index = active + offset
                let scale = offset == 0 ? activeScale : inactiveScale
                Group {
                    if lines.indices.contains(index) {
                        Text(lines[index].text)
                            .font(.system(size: bigSize * scale, weight: .semibold))
                            .foregroundStyle(.white)
                    } else {
                        Text(lines.isEmpty && offset == 0 ? (loading ? "歌词加载中" : "暂无歌词") : " ")
                            .font(.system(size: bigSize * scale))
                            .foregroundStyle(.white.opacity(0.45))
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
        HStack(spacing: 28) {
            shelfTransportButton(player.isFMMode ? "trash" : "backward.fill",
                                 size: 28,
                                 action: player.isFMMode ? player.fmTrash : player.previous)
            shelfTransportButton(player.isPlaying ? "pause.fill" : "play.fill",
                                 size: 40,
                                 action: player.togglePlayPause)
            shelfTransportButton("forward.fill", size: 28, action: player.next)
        }
        .fixedSize()
    }

    private func shelfQualityButton(compact: Bool) -> some View {
        QualityPreferenceMenu(appliesToCurrentTrack: true) {
            Group {
                if compact {
                    if #available(iOS 26.0, macOS 26.0, *) {
                        Image(systemName: "waveform")
                            .frame(width: 30, height: 30)
                            .glassEffect(.regular.interactive(), in: Circle())
                    } else {
                        Image(systemName: "waveform")
                            .frame(width: 30, height: 30)
                            .artistGlass(interactive: true, in: Circle())
                            .overlay(Circle().strokeBorder(.white.opacity(0.18), lineWidth: 0.8))
                    }
                } else {
                    if #available(iOS 26.0, macOS 26.0, *) {
                        Label(shelfQualityText, systemImage: "waveform")
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .glassEffect(.regular.interactive(), in: Capsule())
                    } else {
                        Label(shelfQualityText, systemImage: "waveform")
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .artistGlass(interactive: true, in: Capsule())
                            .overlay(Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 0.8))
                    }
                }
            }
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.white.opacity(0.82))
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .fixedSize()
        .accessibilityLabel("选择播放音质，当前为\(shelfQualityText)")
    }

    private var shelfQualityText: String {
        // Single source of truth in PlayerService: the served tier
        // actually playing (normalized), or 检测中 while resolving.
        // The menu checkmark separately shows the user's selection.
        player.servedQualityBadgeText
    }

    private func shelfTransportButton(_ icon: String, size: CGFloat,
                                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 64, height: 58)
                .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
    }

    private func shelfCompactLayout(size: CGSize) -> some View {
        VStack(spacing: 14) {
            shelfTrackHeader
                .padding(.top, compactTitleTopPadding)
                .padding(.leading, showQueueOnMobile ? 84 : topChromeLeadingInset)
                .padding(.trailing, 100)
            RecordShelfView(
                tracks: player.activeQueue,
                currentIndex: player.currentIndex,
                currentArtwork: artworkPlaybackKey == player.currentTrack?.playbackKey ? artworkImage : nil,
                wide: shelfIsPad && fillsWindow,
                landscape: size.width > size.height,
                isPad: shelfIsPad,
                centerCoverScale: player.isPlaying ? 1 : 0.733,
                onSelect: player.playQueueIndex,
                onFocus: { index in
                    if shelfFocus != index { shelfFocus = index }
                }
            )
            .frame(
                width: showQueueOnMobile ? 56 : nil,
                height: showQueueOnMobile ? 56 : nil
            )
            .frame(
                maxWidth: .infinity,
                maxHeight: showQueueOnMobile ? 8 : .infinity,
                alignment: showQueueOnMobile ? .topLeading : .center
            )
            .offset(y: showQueueOnMobile ? -64 : 0)
            .padding(.bottom, 10)
            .allowsHitTesting(!showQueueOnMobile)
            if showQueueOnMobile {
                CompactQueueContent()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .transition(.asymmetric(
                        insertion: .opacity
                            .combined(with: .offset(y: 14))
                            .animation(.spring(response: 0.38, dampingFraction: 0.9).delay(0.06)),
                        removal: .opacity.animation(.easeOut(duration: 0.16))
                    ))
            }
            autoHideControls {
                VStack(spacing: 18) {
                    NowPlayingScrubber(onShowQuality: {})
                        .padding(.horizontal, 16)
                    CompactTransportControls()
                }
                .padding(.bottom, 20)
            }
        }
        .padding(.horizontal, 12)
        .overlay(alignment: .bottomTrailing) {
            shelfQueueButton
                .padding(.trailing, 12)
                .padding(.bottom, 132)
        }
    }
    #endif

    /// 唱片模式（参考视频布局）：唱盘居中，歌名/歌手在唱盘
    /// 下方居左，底部与 Apple Music 样式同一控件簇（进度条、
    /// 裸字形播放控件、音量条+AirPlay、功能行）。点唱盘或
    /// 功能行歌词按钮进歌词页，歌词页点小唱片或歌词按钮
    /// 返回；队列按钮切换队列页。唱片本体保留。
    private func vinylCompactLayout(size: CGSize) -> some View {
        // 底部控件簇比旧版多音量条与功能行，唱盘尺寸系数
        // 相应收一档，小屏也不溢出。
        let artworkDim = min(size.width - 72, size.height * 0.36, 290)
        // 间距显式化（原 VStack spacing 10 三段）：歌手
        // 行距收紧 1pt 后，歌手→控件簇一段补 1pt 到
        // 11（歌手→轨道 = 11 + 轨道顶距 7 = 18pt，参
        // 考图 16–18），其余两段保持 10；下沉封顶的高
        // 度账随之由 30 改 31，音质胶囊绝对位置不变。
        return VStack(spacing: 0) {
            // 顶部让开关闭/••• 悬浮 chrome。
            Color.clear.frame(height: compactTitleTopPadding)
            Color.clear.frame(height: 10)

            if showLyricsOnMobile {
                // The full lyric page of the record player: a small record on the left returns to the turntable.
                Button {
                    if controlsHidden {
                        noteControlsInteraction()
                        return
                    }
                    withAnimation(AppAnimation.standard) {
                        showLyricsOnMobile = false
                    }
                } label: {
                    HStack(spacing: 12) {
                        VinylRecordView(artworkImage: artworkImage, size: 52)
                            .frame(width: 52, height: 52)
                            .matchedGeometryEffect(id: "vinylArtwork", in: vinylMorphNamespace)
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
            } else if showQueueOnMobile {
                VStack(spacing: 12) {
                    HStack(spacing: 12) {
                        TimelineView(.animation(paused: !player.isPlaying || scenePhase != .active)) { timeline in
                            VinylRecordView(artworkImage: artworkImage, size: 52)
                                .rotationEffect(.degrees(vinylHeaderRotation.currentAngle(at: timeline.date)))
                        }
                        .frame(width: 52, height: 52)
                        .matchedGeometryEffect(id: "vinylArtwork", in: vinylMorphNamespace)
                        vinylHeaderMetaView
                            .matchedGeometryEffect(id: "vinylMeta", in: vinylMorphNamespace, properties: .position)
                        Spacer(minLength: 0)
                    }
                    CompactQueueContent()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .transition(.asymmetric(
                            insertion: .opacity
                                .combined(with: .offset(y: 14))
                                .animation(.spring(response: 0.38, dampingFraction: 0.9).delay(0.06)),
                            removal: .opacity.animation(.easeOut(duration: 0.16))
                        ))
                }
            } else {
                // 唱盘顶部留白按实测高度计算：控件可见时唱盘
                // 在上方区域居中（与原双 Spacer 均分一致）；
                // 控件收起后唱盘+标题组只下沉到中间偏下
                // （组中心约屏高 57%），标题不贴底。
                let turntableHeight = measuredHeight(.vinylTurntable, fallback: artworkDim)
                let metaHeight = measuredHeight(.vinylMeta, fallback: 48)
                let vinylControlsHeight = measuredHeight(.vinylControls, fallback: 270)
                let groupHeight = turntableHeight + 10 + metaHeight
                let branchShownHeight = size.height - compactTitleTopPadding
                    - metaHeight - vinylControlsHeight - 31
                let shownTopSpace = max(0, (branchShownHeight - turntableHeight) / 2)
                let topSpace = sinkCappedTopSpace(
                    screenHeight: size.height,
                    fixedTop: compactTitleTopPadding + 10,
                    groupHeight: groupHeight,
                    shownTopSpace: shownTopSpace
                )
                VStack(spacing: 0) {
                    Color.clear.frame(height: topSpace)
                    VinylTurntableView(
                        artworkImage: artworkImage,
                        isPlaying: player.isPlaying,
                        trackId: player.currentTrack?.id,
                        size: artworkDim,
                        onTap: {
                            if controlsHidden {
                                noteControlsInteraction()
                                return
                            }
                            withAnimation(AppAnimation.standard) {
                                showLyricsOnMobile = true
                            }
                        },
                        onNextTrack: player.next,
                        onPreviousTrack: player.previous
                    )
                    .frame(maxWidth: .infinity)
                    .scaleEffect(player.isPlaying ? 1 : 0.733)
                    .animation(.spring(response: 0.45, dampingFraction: 0.78), value: player.isPlaying)
                    .matchedGeometryEffect(id: "vinylArtwork", in: vinylMorphNamespace)
                    .modifier(measureHeight(.vinylTurntable))
                    Spacer(minLength: 0)
                }
            }

            Color.clear.frame(height: 10)
            if showQueueOnMobile {
                Color.clear
                    .frame(height: measuredHeight(.vinylMeta, fallback: 48))
            } else {
                compactTrackMetaView
                    .matchedGeometryEffect(id: "vinylMeta", in: vinylMorphNamespace, properties: .position)
                    .modifier(measureHeight(.vinylMeta))
            }

            Color.clear.frame(height: 11)
            autoHideControls {
                VStack(spacing: 14) {
                    NowPlayingScrubber(onShowQuality: {})
                    CompactTransportControls()
                    CompactVolumeControl(onInteraction: { noteControlsInteraction() })
                    CompactSecondaryControls(
                        showsLyrics: showLyricsOnMobile,
                        showsQueue: showQueueOnMobile,
                        onToggleLyrics: toggleVinylLyrics,
                        onToggleQueue: toggleVinylQueue,
                        onComments: { activeSheet = .comments }
                    )
                }
                .padding(.bottom, 20)
                .modifier(measureHeight(.vinylControls))
            }
        }
        .padding(.horizontal, 16)
        .onPreferenceChange(PlayerHeightPreferenceKey.self) { values in
            absorbMeasuredHeights(values)
        }
        .onChange(of: player.isPlaying) { _, playing in
            if playing {
                vinylHeaderRotation.start()
            } else {
                vinylHeaderRotation.stop()
            }
        }
        .onChange(of: player.currentTrack?.playbackKey) { _ in
            vinylHeaderRotation.reset()
            if player.isPlaying { vinylHeaderRotation.start() }
        }
        .onAppear {
            if player.isPlaying { vinylHeaderRotation.start() }
        }
    }

    private func toggleVinylLyrics() {
        withAnimation(ImmersiveArtworkTransition.animation) {
            if showQueueOnMobile {
                showQueueOnMobile = false
                showLyricsOnMobile = true
            } else {
                showLyricsOnMobile.toggle()
            }
        }
    }

    /// 队列头部歌名行：与底部 meta 同内容、字号略小，
    /// matchedGeometry 与底部 meta 连续移动。
    private var vinylHeaderMetaView: some View {
        VStack(alignment: .leading, spacing: 2) {
            PlayerTitleRow(
                name: player.currentTrack?.name ?? "",
                vipLevel: player.currentTrack?.vipLevel ?? 0,
                titleSize: 18,
                centered: false,
                marquee: false
            )
            PlayerArtistLink(font: .system(size: 15), opacity: 0.6, centered: false)
        }
        .contentShape(Rectangle())
    }

    private func toggleVinylQueue() {
        withAnimation(ImmersiveArtworkTransition.animation) {
            showQueueOnMobile.toggle()
        }
    }

    #if os(iOS)
    /// Apple Music/AMLL 样式（原沉浸模式）：按官方 Apple Music
    /// 播放页排布——大封面居中，歌名/歌手居左、••• 在歌名行
    /// 右侧，进度条（已播/剩余小字，音质在进度行中部），播放
    /// 控件居中，音量条，底部功能行（歌词、评论、AirPlay、
    /// 队列）。点封面或底部歌词按钮进入现有歌词视图，歌词态
    /// 封面缩到歌名行左侧（官方同款形变），点小封面返回大
    /// 封面。背景为封面模糊延展（见 appleMusicBackdrop）。
    /// 下滑/左边缘侧滑收回、控件静置自动收起、点歌手名进
    /// 歌手页均沿用原机制。
    private func appleMusicCompactLayout(size: CGSize) -> some View {
        let contentWidth = max(size.width - 48, 0)
        // 官方量测：播放态封面宽 = 屏宽×0.853（440pt 屏 375pt），
        // 暂停态为其 0.733 倍绕中心缩放；屏高不足时按
        // 「封面底边→歌名块顶边 42pt」等比收（歌名以下锚定）。
        let topInsetForArtwork = NowPlayingPresentationMetrics.immersiveHeaderTopInset
        let controlsHeightForArtwork = measuredHeight(.appleMusicControls, fallback: 270)
        let heightCap = size.height - topInsetForArtwork - controlsHeightForArtwork - 88
        let artworkDimension = max(120, min(size.width * 0.853, heightCap))
        let showsExpandedArtwork = !showLyricsOnMobile && !showQueueOnMobile

        return VStack(spacing: 0) {
            Color.clear.frame(
                height: NowPlayingPresentationMetrics.immersiveHeaderTopInset
            )

            Group {
                if showsExpandedArtwork {
                    // 官方同款紧凑组：弹性留白全部放在封面上方，
                    // 封面→歌名/歌手→进度条→时间贴紧成组，不再
                    // 在歌名与进度条之间留大片空白。顶部留白改为
                    // 按实测高度计算：控件收起后封面组只下沉到
                    // 中间偏下（组中心约屏高 57%），不再贴底。
                    let topInset = NowPlayingPresentationMetrics.immersiveHeaderTopInset
                    let groupHeight = measuredHeight(
                        .appleMusicGroup,
                        fallback: artworkDimension + 18 + 62
                    )
                    let controlsHeight = measuredHeight(.appleMusicControls, fallback: 270)
                    let shownTopSpace = max(
                        8,
                        size.height - topInset - controlsHeight - groupHeight
                    )
                    let topSpace = sinkCappedTopSpace(
                        screenHeight: size.height,
                        fixedTop: topInset,
                        groupHeight: groupHeight,
                        shownTopSpace: shownTopSpace
                    )
                    VStack(spacing: 0) {
                        Color.clear.frame(height: topSpace)
                        VStack(spacing: 0) {
                            Color.clear
                                .frame(width: artworkDimension, height: artworkDimension)
                                .anchorPreference(
                                    key: ImmersiveArtworkFramePreferenceKey.self,
                                    value: .bounds
                                ) { [.expanded: $0] }
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    if controlsHidden {
                                        noteControlsInteraction()
                                    } else {
                                        showAppleMusicLyrics()
                                    }
                                }
                                .accessibilityLabel("显示歌词")
                                .accessibilityAddTraits(.isButton)

                            CompactTrackHeader(
                                showsExpandedArtwork: true,
                                menuOpen: $moreMenuOpen,
                                sheetOpen: $headerSheetOpen,
                                controlsHidden: controlsHidden,
                                onControlsInteraction: { noteControlsInteraction() },
                                morphNamespace: headerMorphNamespace
                            )
                            .contentShape(Rectangle())
                            .padding(.top, 18)
                        }
                        .modifier(measureHeight(.appleMusicGroup))
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    VStack(spacing: 12) {
                        CompactTrackHeader(
                            showsExpandedArtwork: false,
                            menuOpen: $moreMenuOpen,
                            sheetOpen: $headerSheetOpen,
                            controlsHidden: controlsHidden,
                            onControlsInteraction: { noteControlsInteraction() },
                            morphNamespace: headerMorphNamespace,
                            onArtworkTap: {
                                if controlsHidden {
                                    noteControlsInteraction()
                                } else {
                                    showAppleMusicArtwork()
                                }
                            }
                        )
                        .contentShape(Rectangle())

                        // 展开锚点在歌词/队列态也要挂载（高度为零、
                        // 不可见）：封面形变靠它与小封面锚点两帧
                        // 定位，缺了它封面层会整帧消失。
                        Color.clear
                            .frame(width: artworkDimension, height: 0)
                            .anchorPreference(
                                key: ImmersiveArtworkFramePreferenceKey.self,
                                value: .bounds
                            ) { [.expanded: $0] }
                            .accessibilityHidden(true)

                        if showQueueOnMobile {
                            CompactQueueContent()
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .transition(.asymmetric(
                                    insertion: .opacity
                                        .combined(with: .offset(y: 14))
                                        .animation(.spring(response: 0.38, dampingFraction: 0.9).delay(0.06)),
                                    removal: .opacity.animation(.easeOut(duration: 0.16))
                                ))
                        } else {
                            IOSImmersiveLyricsColumn(
                                isInterfaceHidden: controlsHidden,
                                onInterfaceInteraction: { noteControlsInteraction() }
                            )
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }

            autoHideControls {
                appleMusicControls
            }
        }
        .frame(width: contentWidth)
        .padding(.horizontal, 24)
        .onPreferenceChange(PlayerHeightPreferenceKey.self) { values in
            absorbMeasuredHeights(values)
        }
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
    }

    /// 底部控件簇（官方顺序）：进度条、播放控件、音量条、
    /// 功能行（歌词、评论、AirPlay、队列）。
    private var appleMusicControls: some View {
        VStack(spacing: 14) {
            NowPlayingScrubber(onShowQuality: {})
            CompactTransportControls()
            CompactVolumeControl(onInteraction: { noteControlsInteraction() })
            CompactSecondaryControls(
                showsLyrics: showLyricsOnMobile,
                showsQueue: showQueueOnMobile,
                onToggleLyrics: toggleAppleMusicLyrics,
                onToggleQueue: toggleAppleMusicQueue,
                onComments: { activeSheet = .comments }
            )
        }
        // 顶距保持 10：歌手→轨道 = 10 + 轨道顶距 7 =
        // 17pt（参考图 16–18），收紧全靠轨道在命中框内
        // 上移，簇高不变，音质胶囊绝对位置不变。
        .padding(.top, 10)
        .padding(.bottom, 20)
        .modifier(measureHeight(.appleMusicControls))
        .accessibilityIdentifier("immersiveControls")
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
                cornerRadius: isExpanded ? 12 : 8,
                style: .continuous
            )
        )
        .shadow(
            color: .black.opacity(shadowOpacity(isExpanded: isExpanded)),
            radius: shadowRadius(isExpanded: isExpanded),
            y: shadowOffsetY(isExpanded: isExpanded)
        )
        // 官方量测：暂停/播放宽比 0.733，绕封面中心缩放
        // （布局帧不变，歌名与控件两态同位）；弹簧
        // response 0.45 / damping 0.78，放大带一次过冲。
        // 尺寸状态与队列形变（帧插值）正交叠乘，形变中
        // 点播放/暂停只改缩放目标、不跳变。
        .scaleEffect(isExpanded && !player.isPlaying ? 0.733 : 1)
        .animation(.spring(response: 0.45, dampingFraction: 0.78), value: player.isPlaying)
        .animation(ImmersiveArtworkTransition.animation, value: isExpanded)
    }

    private func shadowOpacity(isExpanded: Bool) -> Double {
        guard isExpanded else { return 0.22 }
        return player.isPlaying ? 0.38 : 0.28
    }

    private func shadowRadius(isExpanded: Bool) -> CGFloat {
        guard isExpanded else { return 10 }
        return player.isPlaying ? 30 : 20
    }

    private func shadowOffsetY(isExpanded: Bool) -> CGFloat {
        guard isExpanded else { return 4 }
        return player.isPlaying ? 14 : 9
    }

    private func toggleAppleMusicLyrics() {
        withAnimation(ImmersiveArtworkTransition.animation) {
            if showQueueOnMobile {
                showQueueOnMobile = false
                showLyricsOnMobile = true
            } else {
                showLyricsOnMobile.toggle()
            }
        }
    }

    private func showAppleMusicLyrics() {
        withAnimation(ImmersiveArtworkTransition.animation) {
            showQueueOnMobile = false
            showLyricsOnMobile = true
        }
    }

    private func showAppleMusicArtwork() {
        withAnimation(ImmersiveArtworkTransition.animation) {
            showQueueOnMobile = false
            showLyricsOnMobile = false
        }
    }

    private func toggleAppleMusicQueue() {
        withAnimation(ImmersiveArtworkTransition.animation) {
            showQueueOnMobile.toggle()
        }
    }

    private func syncModePresentation() {
        // 切换样式后回到封面页：Apple Music/AMLL 默认显示大
        // 封面（官方同款），歌词与队列由底部功能行进入；唱片
        // 模式同样从唱盘页开始。
        showLyricsOnMobile = false
        showQueueOnMobile = false
    }


    private func updateShelfOrientation() {
        ShelfOrientation.unlock()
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
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .shadow(color: .black.opacity(0.35), radius: 28, y: 12)
        // 与沉浸封面同口径：播放全尺寸、暂停约 0.78 倍。
        .scaleEffect(player.isPlaying ? 1 : 0.78)
        .animation(AppAnimation.bouncy, value: player.isPlaying)
        #if os(iOS)
        .moumusicPlayerLayout(playerLayout.entry(for: .artwork, mode: settings.nowPlayingMode))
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
        VStack(alignment: .leading, spacing: 2) {
            PlayerTitleRow(
                name: player.currentTrack?.name ?? "",
                vipLevel: player.currentTrack?.vipLevel ?? 0,
                titleSize: 21,
                centered: false
            )
            PlayerArtistLink(font: .system(size: 13.5), opacity: 0.65, centered: false)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // contentShape 让标题/歌手旁边的空白也算头部区域。
        .contentShape(Rectangle())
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
        .contentShape(Rectangle())
    }

    /// Beans-style overflow menu for the non-immersive player layouts.  The
    /// heart is intentionally local so every LX track can be saved without a
    /// provider login; provider account likes remain a separate feature.
    /// 唱片模式与唱片架的右上 ••• 只显示三个点、不带背景
    /// 圆底；其余情形保留圆底保证可读性。命中区不变。
    private var moreMenuShowsBackground: Bool {
        #if os(iOS)
        return settings.nowPlayingMode != .vinyl && settings.nowPlayingMode != .shelf
        #else
        return true
        #endif
    }

    private var nowPlayingMoreMenu: some View {
        Menu {
            Group {
                if let track = player.currentTrack {
                    nowPlayingLibraryActions(track)
                    nowPlayingPlaybackActions
                    nowPlayingLyricsActions
                    nowPlayingUtilityActions(track)
                }
            }
            // 菜单展开期间不自动收起控件；关闭后重新计时。
            .onAppear { moreMenuOpen = true }
            .onDisappear {
                moreMenuOpen = false
                lastControlsInteraction = Date()
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .background {
                    Circle()
                        .fill(.white.opacity(moreMenuShowsBackground ? 0.14 : 0))
                        .frame(width: 33, height: 33)
                }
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
        let liked = TrackFavoriteAction.isLiked(track)
        Button {
            TrackFavoriteAction.toggle(track)
        } label: {
            Label(liked ? "取消收藏" : "收藏歌曲", systemImage: liked ? "star.fill" : "star")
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
        MeloXLyricsStyleMenu()
    }

    @ViewBuilder
    private var nowPlayingLyricsActions: some View {
        lyricsStyleMenu
        MeloXLyricsSourceMenu()
        Button {
            activeSheet = .lyricsOptions
        } label: {
            Label("歌词设置…", systemImage: "slider.horizontal.3")
        }
        #if os(iOS)
        FloatingLyricsMenuToggle()
        #endif
        Toggle("逐字歌词", isOn: Binding(
            get: { AppSettings.shared.lyricsWordByWord },
            set: { AppSettings.shared.lyricsWordByWord = $0 }))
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
        TrackShareMenuItems(track: track)
    }

    private func leftColumn(artworkSize: CGFloat) -> some View {
        VStack(spacing: 26) {
            artworkView(size: artworkSize)
            trackMetaView

            autoHideControls {
                VStack(spacing: 18) {
                    NowPlayingScrubber(onShowQuality: {})
                        .frame(maxWidth: 440)
                    controls
                }
            }

        }
        .frame(maxHeight: .infinity, alignment: .center)
        .padding(.trailing, hasLyricsColumn ? 30 : 0)
    }

    private var controls: some View {
        // Keep the bottom row focused on transport. Shuffle, repeat, AirPlay,
        // lyrics and collection actions live in the top-right overflow menu.
        HStack(spacing: 0) {
            if player.isFMMode {
                circleButton(icon: "trash", size: 18) {
                    player.fmTrash()
                }
                .frame(maxWidth: .infinity)
            } else {
                circleButton(icon: "backward.fill", size: 20) {
                    player.previous()
                }
                .frame(maxWidth: .infinity)
            }

            playPauseButton
                .frame(maxWidth: .infinity)

            circleButton(icon: "forward.fill", size: 20) {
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
                    .frame(width: 68, height: 68)
                    .shadow(color: .black.opacity(0.3), radius: 12, y: 4)
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 25, weight: .bold))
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
        // MeloX's lyric page owns scrolling, focus cascade, browsing and
        // tap-to-seek; Echo only hosts it.
        MeloXLyricsHost(
            player: player,
            presentation: .portrait,
            isInterfaceHidden: controlsHidden,
            onInterfaceInteraction: { noteControlsInteraction() }
        )
            .onLongPressGesture(minimumDuration: 0.45) {
                if controlsHidden {
                    noteControlsInteraction()
                    return
                }
                withAnimation(.spring(response: 0.36, dampingFraction: 0.86)) {
                    AppSettings.shared.lyricsStyle = AppSettings.shared.lyricsStyle.next
                }
                ToastCenter.shared.show(AppSettings.shared.lyricsStyle.title)
            }
            .overlay(alignment: .bottomLeading) {
                LyricsTranslationToggleButton()
                    .padding(.leading, 4)
                    .padding(.bottom, 12)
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

/// Player-page lyric settings: MeloX's own settings hub (style, word
/// timing, translation, annotation, offset, colors, layout, source),
/// replacing the retired Coda presentation sheet.
private struct LyricPresentationSheet: View {
    @EnvironmentObject private var player: PlayerService
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            LyricsSettingsView()
                .navigationTitle("歌词设置")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { dismiss() }
                    }
                }
        }
        // 环境挂在 NavigationStack 本身上（与设置总览 SettingsSheetView
        // 一致）：之前挂在根内容 LyricsSettingsView 上，push 出的二级页
        // 读不到 @Observable 环境，首次访问即触发 SwiftUI 运行时 fatal
        // 闪退（#47/#48 歌词设置点任意一项即崩）。App 根另有一份注入
        // 兜底，这里保留显式注入让 sheet 自带完整环境。
        .environment(AppSettings.shared)
        .environment(player.meloPlayerStore)
        #if os(iOS)
        .environment(player.lyricsNotificationController)
        .environment(player.floatingLyricsController)
        #endif
        .preferredColorScheme(.dark)
        .presentationDetents([.medium, .large])
    }
}

#if os(iOS)
/// 播放器「更多」菜单里的悬浮窗歌词开关：与播放页右上 PiP 按钮共用
/// 同一个 FloatingLyricsController 与 isActive 状态，两处永远同步；
/// 开启失败（不支持/无歌曲/暂不可用）走控制器既有 errorMessage，
/// 由播放页根部的 FloatingLyricsAlertModifier 弹窗提示。
private struct FloatingLyricsMenuToggle: View {
    @EnvironmentObject private var player: PlayerService

    var body: some View {
        Toggle(isOn: Binding(
            get: { player.floatingLyricsController.isActive },
            set: { _ in player.floatingLyricsController.toggle() }
        )) {
            Label("悬浮窗歌词", systemImage: "pip.enter")
        }
    }
}
#endif

/// 沉浸歌词左下翻译开关（Apple Music 式）：仅当前歌词带
/// 翻译行时出现，绑定 MeloX 既有翻译状态（与歌词设置页
/// 双向同步、跨歌保留）。沉浸态常驻，不随控件渐隐消失。
private struct LyricsTranslationToggleButton: View {
    @EnvironmentObject private var player: PlayerService

    var body: some View {
        if player.lyricsStore.lyrics.contains(where: \.hasTranslation) {
            let enabled = AppSettings.shared.lyricsTranslationEnabled
            Button {
                AppSettings.shared.lyricsTranslationEnabled.toggle()
            } label: {
                // 容器与 ••• 同直径 33pt（命中区外层补足）。
                // 开启翻译：实心白字形；关闭：空心白字形。
                Group {
                    if #available(iOS 26.0, macOS 26.0, *) {
                        translateGlyph(enabled: enabled)
                            .frame(width: 33, height: 33)
                            .glassEffect(.regular.interactive(), in: Circle())
                    } else {
                        translateGlyph(enabled: enabled)
                            .frame(width: 33, height: 33)
                            .artistGlass(interactive: true, in: Circle())
                    }
                }
                .frame(width: 44, height: 44)
                .contentShape(Circle())
            }
            .buttonStyle(.pressable)
            // 遮蔽歌词列祖先长按（切换歌词样式），长按按钮不误触发。
            .onLongPressGesture(minimumDuration: 0.45) {}
            .accessibilityLabel(enabled ? "隐藏歌词翻译" : "显示歌词翻译")
            .accessibilityAddTraits(enabled ? .isSelected : [])
            .accessibilityIdentifier("lyricsTranslationToggle")
        }
    }

    @ViewBuilder
    private func translateGlyph(enabled: Bool) -> some View {
        if enabled {
            TranslateFilledGlyph()
        } else {
            Image(systemName: "translate")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.white)
        }
    }
}

/// 翻译实心字形：SF Symbols 的 translate 无 fill 变体，
/// 自绘双气泡填充 + A/文字形镂空（destinationOut），
/// 与空心版同一轮廓。开启翻译时显示。
private struct TranslateFilledGlyph: View {
    var body: some View {
        ZStack {
            TranslateBubbleShape()
                .fill(.white)
                .frame(width: 15, height: 12)
                .offset(x: -4.5, y: -4)
            TranslateBubbleShape()
                .fill(.white)
                .frame(width: 16, height: 13)
                .offset(x: 4, y: 3.5)
            Text("A")
                .font(.system(size: 8, weight: .bold))
                .offset(x: -4.5, y: -4.5)
                .blendMode(.destinationOut)
            Text("文")
                .font(.system(size: 8, weight: .bold))
                .offset(x: 4, y: 3)
                .blendMode(.destinationOut)
        }
        .compositingGroup()
        .frame(width: 24, height: 20)
    }
}

/// 带尾巴的气泡轮廓（圆角矩形 + 左下小尾）。
private struct TranslateBubbleShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let body = CGRect(
            x: rect.minX, y: rect.minY,
            width: rect.width, height: rect.height * 0.82
        )
        path.addRoundedRect(in: body, cornerSize: CGSize(width: 3.5, height: 3.5))
        path.move(to: CGPoint(x: rect.minX + rect.width * 0.18, y: body.maxY - 1))
        path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.18, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.42, y: body.maxY - 1))
        path.closeSubpath()
        return path
    }
}

#if os(iOS)
private struct IOSImmersiveLyricsColumn: View {
    @EnvironmentObject private var player: PlayerService

    var isInterfaceHidden = false
    var onInterfaceInteraction: (() -> Void)? = nil

    var body: some View {
        MeloXLyricsHost(
            player: player,
            presentation: .portrait,
            isInterfaceHidden: isInterfaceHidden,
            onInterfaceInteraction: onInterfaceInteraction
        )
            .onLongPressGesture(minimumDuration: 0.45) {
                if isInterfaceHidden {
                    onInterfaceInteraction?()
                    return
                }
                withAnimation(.spring(response: 0.36, dampingFraction: 0.86)) {
                    AppSettings.shared.lyricsStyle = AppSettings.shared.lyricsStyle.next
                }
                ToastCenter.shared.show(AppSettings.shared.lyricsStyle.title)
            }
            .accessibilityIdentifier("syncedLyricsScroll")
            .overlay(alignment: .bottomLeading) {
                LyricsTranslationToggleButton()
                    .padding(.leading, 4)
                    .padding(.bottom, 12)
            }
    }
}

// MARK: - Compact now-playing sections

private enum ImmersiveArtworkTransition {
    /// A time-based ease-out curve stays fluid at the display's native refresh rate.
    static let animation = Animation.spring(response: 0.38, dampingFraction: 0.88)
    static let compactArtworkDimension: CGFloat = 62
    static let compactHeaderSpacing: CGFloat = 13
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

/// 封顶下沉计算要实测的高度槽位。
private enum PlayerHeightSlot: Hashable {
    case appleMusicGroup
    case appleMusicControls
    case vinylTurntable
    case vinylMeta
    case vinylControls
}

private struct PlayerHeightPreferenceKey: PreferenceKey {
    static var defaultValue: [PlayerHeightSlot: CGFloat] = [:]

    static func reduce(
        value: inout [PlayerHeightSlot: CGFloat],
        nextValue: () -> [PlayerHeightSlot: CGFloat]
    ) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}

/// 把视图自身高度上报为 PlayerHeightPreferenceKey 的修饰。
private struct PlayerHeightMeasureModifier: ViewModifier {
    let slot: PlayerHeightSlot

    func body(content: Content) -> some View {
        content.background(
            GeometryReader { proxy in
                Color.clear.preference(
                    key: PlayerHeightPreferenceKey.self,
                    value: [slot: proxy.size.height]
                )
            }
        )
    }
}

/// 曲目收藏的共享状态与切换逻辑：星星按钮与各处 ••• 菜单
/// 共用。本地优先：点按先更新本地收藏并即时显示，随后
/// 异步官方同步（写→回读验证）；同步失败保留本地意图并
/// 进待同步队列，Toast 说明真实原因。显示状态 = 本地
/// 明确意图优先，其次官方镜像。
@MainActor
enum TrackFavoriteAction {
    static func isLiked(_ track: Track) -> Bool {
        if let intent = PendingFavoriteSyncStore.shared.intent(for: track) {
            return intent
        }
        if let official = OfficialCollectionsService.trackLikedState(track) {
            return official || FavoritesStore.shared.contains(track)
        }
        return FavoritesStore.shared.contains(track)
    }

    static func toggle(_ track: Track) {
        setLiked(track, liked: !isLiked(track))
    }

    static func setLiked(_ track: Track, liked target: Bool) {
        // 本地意图立即落盘，星星/红心立刻跟随，不等官方。
        FavoritesStore.shared.setTrack(track, liked: target)
        guard let platform = OfficialCollectionsService.trackPlatform(track) else {
            ToastCenter.shared.show(target ? "已收藏" : "已取消收藏")
            return
        }
        PendingFavoriteSyncStore.shared.record(track, liked: target, platform: platform)
        guard OfficialCollectionsService.isLoggedIn(platform) else {
            ToastCenter.shared.show(target ? "已收藏" : "已取消收藏")
            return
        }
        Task { @MainActor in
            let (ok, reason) = await PendingFavoriteSyncStore.shared.syncNow(
                kind: "track", source: platform.rawValue, providerID: track.playbackKey)
            if ok {
                ToastCenter.shared.show(target ? "已收藏" : "已取消收藏")
            } else {
                ToastCenter.shared.show(target
                    ? "已收藏，官方同步失败（\(reason ?? "请稍后重试")）"
                    : "已取消收藏，官方同步失败（\(reason ?? "请稍后重试")）")
            }
        }
    }
}

/// 收藏星星按钮（Apple Music 式）：••• 左侧的独立圆钮，
/// 容器与 ••• 对齐。控件收起时点按只恢复控件不误触发。
private struct TrackFavoriteStarButton: View {
    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var favorites = FavoritesStore.shared
    @ObservedObject private var account = AccountStore.shared
    @ObservedObject private var cloudFavorites = CloudFavoriteStore.shared
    @ObservedObject private var pendingSync = PendingFavoriteSyncStore.shared
    @State private var isToggling = false

    var controlsHidden: Bool = false
    var onControlsInteraction: (() -> Void)? = nil
    /// 与 ••• 同款玻璃圆（沉浸头部）或暗色圆底（右上悬浮区）。
    var glassStyle: Bool = false
    var showsBackground: Bool = true

    var body: some View {
        if let track = player.currentTrack, !controlsHidden {
            let liked = TrackFavoriteAction.isLiked(track)
            Button {
                if controlsHidden {
                    onControlsInteraction?()
                    return
                }
                onControlsInteraction?()
                guard !isToggling else { return }
                isToggling = true
                TrackFavoriteAction.toggle(track)
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(600))
                    isToggling = false
                }
            } label: {
                Group {
                    if glassStyle {
                        if #available(iOS 26.0, macOS 26.0, *) {
                            starGlyph(liked: liked)
                                .glassEffect(.regular.interactive(), in: Circle())
                        } else {
                            starGlyph(liked: liked)
                                .artistGlass(interactive: true, in: Circle())
                        }
                    } else {
                        starGlyph(liked: liked)
                            .background {
                                Circle()
                                    .fill(.white.opacity(showsBackground ? 0.14 : 0))
                                    .frame(width: 33, height: 33)
                            }
                    }
                }
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.pressable)
            .accessibilityLabel(liked ? "取消收藏" : "收藏歌曲")
            .accessibilityAddTraits(liked ? .isSelected : [])
            .accessibilityIdentifier("trackFavoriteStar")
            .transition(.opacity)
            // 官方喜欢索引未回读过的平台，切歌时补回读一次，
            // 星星随后按官方状态亮/灭（回读失败保持本地镜像）。
            .task(id: track.playbackKey) {
                guard let platform = OfficialCollectionsService.trackPlatform(track),
                      platform != .wy,
                      OfficialCollectionsService.isLoggedIn(platform),
                      !CloudFavoriteStore.shared.hasLoaded(platform) else { return }
                try? await CloudFavoriteStore.shared.refreshPlatform(platform)
            }
        }
    }

    private func starGlyph(liked: Bool) -> some View {
        // 与 ••• 同直径（官方量测两圆均 99px=33pt），
        // 星形字形 65×62px≈21.7×20.7pt。已收藏实心白、
        // 未收藏空心白。
        Image(systemName: liked ? "star.fill" : "star")
            .font(.system(size: 20, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 33, height: 33)
            .contentShape(Circle())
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
                    repeatMenuTitle,
                    systemImage: player.repeatMode == .one ? "repeat.1" : "repeat"
                )
            }
            Button {
                player.toggleAutoPlay()
            } label: {
                Label(
                    player.autoPlayEnabled ? "关闭自动续播" : "自动续播",
                    systemImage: "infinity"
                )
            }
            .disabled(!player.autoPlayAvailable)
            Button {
                player.toggleCrossfade()
            } label: {
                Label(
                    player.crossfadeEnabled ? "关闭自动过渡" : "自动过渡",
                    systemImage: "arrow.left.and.right"
                )
            }
        } label: {
            Label("播放模式", systemImage: "shuffle")
        }
    }

    private var repeatMenuTitle: String {
        switch player.repeatMode {
        case .off: return "循环：关（点按开启列表循环）"
        case .all: return "循环：列表循环（点按切换单曲循环）"
        case .one: return "循环：单曲循环（点按关闭）"
        }
    }
}

/// 歌名行在「大封面下方」与「队列/歌词头部」两态间的连续
/// 形变：同一行视图按 matchedGeometry 插值位置，不交叉淡入。
private struct HeaderMorphModifier: ViewModifier {
    let namespace: Namespace.ID?

    func body(content: Content) -> some View {
        if let namespace {
            content.matchedGeometryEffect(
                id: "trackHeader", in: namespace, properties: .position
            )
        } else {
            content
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
    /// 与播放页共享：菜单/弹窗打开期间暂停底部控件自动收起。
    var menuOpen: Binding<Bool>? = nil
    var sheetOpen: Binding<Bool>? = nil
    /// 控件收起时星星点按只恢复控件（与封面点按同口径）。
    var controlsHidden: Bool = false
    var onControlsInteraction: (() -> Void)? = nil
    /// 大封面态与队列/歌词态之间歌名行的连续形变命名空间。
    var morphNamespace: Namespace.ID? = nil
    /// 歌词/队列态点小封面返回大封面页（官方同款）；大封面
    /// 态小封面槽被歌名行盖住，不传即不响应。
    var onArtworkTap: (() -> Void)? = nil

    var body: some View {
        // 文本列宽精确计算：内容宽 −（星星框 44 + 间距 13 +
        // ••• 框 44 + 星星-••• 间距 5）−（紧凑态封面槽
        // 62 + 间距 13）。展开态封面槽宽收为 0 把宽度还给
        // 文本列（此前靠 offset 视觉左移、布局仍预留槽宽，
        // 文本道被压窄 75pt 且跑马灯在窄道内滚动）。按钮
        // 位置两态不变（星星/••• 圆心距 49pt 与官方一致）。
        GeometryReader { geo in
            let textWidth = max(
                geo.size.width - 106
                    - (showsExpandedArtwork
                        ? 0
                        : ImmersiveArtworkTransition.compactArtworkDimension
                            + ImmersiveArtworkTransition.compactHeaderSpacing),
                60
            )
            HStack(spacing: 0) {
                Color.clear
                    .frame(
                        width: showsExpandedArtwork
                            ? 0
                            : ImmersiveArtworkTransition.compactArtworkDimension,
                        height: ImmersiveArtworkTransition.compactArtworkDimension
                    )
                    .anchorPreference(
                        key: ImmersiveArtworkFramePreferenceKey.self,
                        value: .bounds
                    ) { [.compact: $0] }
                    .contentShape(Rectangle())
                    .onTapGesture { onArtworkTap?() }

                Color.clear.frame(
                    width: showsExpandedArtwork
                        ? 0
                        : ImmersiveArtworkTransition.compactHeaderSpacing,
                    height: 1
                )

                // 歌名/歌手行距按参考图收紧（4→2）；文本列
                // 硬性截断，文字不越出列外、不与按钮重叠。
                VStack(alignment: .leading, spacing: 2) {
                    PlayerTitleRow(
                        name: player.currentTrack?.name ?? "",
                        vipLevel: player.currentTrack?.vipLevel ?? 0,
                        titleSize: showsExpandedArtwork ? 20 : 18,
                        centered: false,
                        marquee: showsExpandedArtwork
                    )
                    PlayerArtistLink(
                        font: .system(size: showsExpandedArtwork ? 17 : 15),
                        opacity: 0.6
                    )
                }
                .frame(width: textWidth, alignment: .leading)
                .clipped()
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("immersiveTrackMetadata")

                Color.clear.frame(width: 13, height: 1)

            if let track = player.currentTrack {
                TrackFavoriteStarButton(
                    controlsHidden: controlsHidden,
                    onControlsInteraction: onControlsInteraction,
                    glassStyle: true
                )
                Color.clear.frame(width: 5, height: 1)
                Menu {
                    Group {
                    let liked = TrackFavoriteAction.isLiked(track)
                    Button {
                        TrackFavoriteAction.toggle(track)
                    } label: {
                        Label(liked ? "取消收藏" : "收藏歌曲", systemImage: liked ? "star.fill" : "star")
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

                    MeloXLyricsStyleMenu()

                    MeloXLyricsSourceMenu()
            // Apple Music/AMLL 样式也要能直接换播放器样式（唱片模式 / 唱片架）。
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

                    #if os(iOS)
                    FloatingLyricsMenuToggle()
                    #endif

                    Button { player.queueSimilarSongs() } label: { Label("播放相似歌曲", systemImage: "wand.and.stars") }
                SleepTimerMenu(player: player)

                    Divider()

                    TrackShareMenuItems(track: track)
                    }
                    .onAppear { menuOpen?.wrappedValue = true }
                    .onDisappear { menuOpen?.wrappedValue = false }
                } label: {
                    // 官方同款：••• 在液态玻璃圆内（命中区
                    // 仍 44pt）。
                    Group {
                        if #available(iOS 26.0, macOS 26.0, *) {
                            Image(systemName: "ellipsis")
                                .font(.system(size: 20, weight: .medium))
                                .foregroundStyle(.white.opacity(0.88))
                                .frame(width: 33, height: 33)
                                .glassEffect(.regular.interactive(), in: Circle())
                        } else {
                            Image(systemName: "ellipsis")
                                .font(.system(size: 20, weight: .medium))
                                .foregroundStyle(.white.opacity(0.88))
                                .frame(width: 33, height: 33)
                                .artistGlass(interactive: true, in: Circle())
                        }
                    }
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.pressable)
                .accessibilityLabel("更多操作")
                .accessibilityIdentifier("immersiveMoreMenu")
            }
            }
            .animation(ImmersiveArtworkTransition.animation, value: showsExpandedArtwork)
        }
        .frame(height: ImmersiveArtworkTransition.compactArtworkDimension)
        .modifier(HeaderMorphModifier(namespace: morphNamespace))
        .accessibilityElement(children: .contain)
        .contentShape(Rectangle())
        .onLongPressGesture(minimumDuration: 0.45) {
            withAnimation(.spring(response: 0.36, dampingFraction: 0.86)) {
                AppSettings.shared.lyricsStyle = AppSettings.shared.lyricsStyle.next
            }
            ToastCenter.shared.show(AppSettings.shared.lyricsStyle.title)
        }
        .accessibilityHint(String(localized: "长按歌曲信息切换歌词样式"))
        .onChange(of: activeSheet) { _, sheet in
            sheetOpen?.wrappedValue = sheet != nil
        }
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
                    LyricPosterSheet(track: track, lyrics: player.lyricsStore.lyrics, currentTime: player.karaokeTime)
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
        // 官方同款：三键居中成簇（间距 48），上一首/下
        // 一首字形 34、播放字形 54。
        HStack(spacing: 48) {
            Button(action: player.isFMMode ? player.fmTrash : player.previous) {
                Image(systemName: player.isFMMode ? "trash" : "backward.fill")
                    .font(.system(size: 34, weight: .semibold))
                    .frame(width: 56, height: 64)
            }
            .accessibilityLabel(player.isFMMode ? "不喜欢" : "上一首")

            Button(action: player.togglePlayPause) {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 54, weight: .bold))
                    .contentTransition(.opacity)
                    .frame(width: 72, height: 72)
            }
            .accessibilityLabel(player.isPlaying ? "暂停" : "播放")

            Button(action: player.next) {
                Image(systemName: "forward.fill")
                    .font(.system(size: 34, weight: .semibold))
                    .frame(width: 56, height: 64)
            }
            .accessibilityLabel("下一首")
        }
        .frame(maxWidth: .infinity)
        .foregroundStyle(.white)
        .buttonStyle(.pressable)
    }
}

private struct CompactVolumeControl: View {
    /// 音量拖动也算用户交互：回调播放页重置控件收起计时。
    var onInteraction: (() -> Void)? = nil

#if os(iOS)
    @EnvironmentObject private var settings: SettingsManager
    @ObservedObject private var playerLayout = PlayerLayoutStore.shared

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: "speaker.fill")
                .font(.system(size: 12))
            MPSystemVolumeSlider(onInteraction: onInteraction)
                .frame(height: 40)
            Image(systemName: "speaker.wave.3.fill")
                .font(.system(size: 15))
            // 官方同款：AirPlay 在音量行右端。
            RoutePickerButton(diameter: 44, glyphSize: 20)
        }
        .foregroundStyle(.white.opacity(0.65))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("系统音量")
        .moumusicPlayerLayout(playerLayout.entry(for: .volume, mode: settings.nowPlayingMode))
    }
#else
    @EnvironmentObject private var player: PlayerService
    @State private var isDragging = false

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: "speaker.fill")
                .font(.system(size: 13))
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
                .frame(height: isDragging ? 13 : 8)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            isDragging = true
                            onInteraction?()
                            updateVolume(at: value.location.x, width: width)
                        }
                        .onEnded { value in
                            updateVolume(at: value.location.x, width: width)
                            isDragging = false
                        }
                )
                .animation(.spring(response: 0.24, dampingFraction: 0.82), value: isDragging)
            }
            .frame(height: 32)
            .accessibilityElement()
            .accessibilityLabel("音量")
            .accessibilityValue("\(Int((player.volume * 100).rounded()))%")
            .accessibilityAdjustableAction(adjustVolume)
            Image(systemName: "speaker.wave.3.fill")
                .font(.system(size: 16))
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
    var onInteraction: (() -> Void)? = nil

    final class Coordinator: NSObject {
        var onInteraction: (() -> Void)?
        @objc func sliderTouched() { onInteraction?() }
    }

    func makeCoordinator() -> Coordinator {
        let coordinator = Coordinator()
        coordinator.onInteraction = onInteraction
        return coordinator
    }

    func makeUIView(context: Context) -> MPVolumeView {
        let view = CenteredVolumeView(frame: .zero)
        view.showsRouteButton = false
        view.showsVolumeSlider = true
        view.tintColor = .white
        if let slider = view.subviews.compactMap({ $0 as? UISlider }).first {
            slider.minimumTrackTintColor = .white
            slider.maximumTrackTintColor = UIColor.white.withAlphaComponent(0.28)
            slider.accessibilityLabel = "系统音量"
            slider.addTarget(
                context.coordinator,
                action: #selector(Coordinator.sliderTouched),
                for: [.touchDown, .valueChanged]
            )
        }
        return view
    }

    func updateUIView(_ uiView: MPVolumeView, context: Context) {
        context.coordinator.onInteraction = onInteraction
    }
}
#endif

/// 底部功能行（参考视频布局）：左歌词/评论、中画中画、
/// 右队列（随机开启时右上角叠随机徽标）。全部裸字形、
/// 无圆形/玻璃底，只显示主体；激活态点亮主题色。
/// AirPlay 已移音量行右端。
private struct CompactSecondaryControls: View {
    @EnvironmentObject private var player: PlayerService

    let showsLyrics: Bool
    let showsQueue: Bool
    let onToggleLyrics: () -> Void
    let onToggleQueue: () -> Void
    var onComments: (() -> Void)? = nil

    var body: some View {
        // 官方同款：四键等宽均布整行。
        HStack(spacing: 0) {
            secondaryButton(
                icon: showsLyrics && !showsQueue ? "quote.bubble.fill" : "quote.bubble",
                label: showsLyrics ? "显示封面" : "显示歌词",
                isActive: showsLyrics && !showsQueue
            ) { onToggleLyrics() }

            if let onComments {
                secondaryButton(icon: "text.bubble", label: "评论") { onComments() }
            }

            #if os(iOS)
            secondaryButton(
                icon: player.floatingLyricsController.isActive ? "pip.exit" : "pip.enter",
                label: "悬浮歌词",
                isActive: player.floatingLyricsController.isActive
            ) { player.floatingLyricsController.toggle() }
            #endif

            Button(action: onToggleQueue) {
                Image(systemName: "list.bullet")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(showsQueue ? Color.black.opacity(0.85) : .white.opacity(0.65))
                    .frame(width: 36, height: 36)
                    .background(showsQueue ? Color.white : Color.clear, in: Circle())
                    // 模式徽标紧贴队列图标右上角（官方同款）：
                    // 参考图量测徽标直径≈图标宽的 0.80 倍、
                    // 圆心位于图标右上角外侧（右 0.45 图标宽、
                    // 上 0.54 图标高）。徽标挂在图标本体上定位；
                    // 此前挂在整格 maxWidth 容器右上角，导致
                    // 徽标漂移到格子右缘（图2/图3 残影根因）。
                    .overlay(alignment: .topTrailing) {
                        if let badgeSymbol {
                            queueModeBadge(symbol: badgeSymbol)
                                .offset(x: 13, y: -9)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.pressable)
            .accessibilityLabel(showsQueue ? "关闭播放队列" : "显示播放队列")
            .accessibilityAddTraits(showsQueue ? .isSelected : [])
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
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(isActive ? Theme.accent : .white.opacity(0.65))
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
        .accessibilityLabel(label)
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }

    private var badgeSymbol: String? {
        QueueModeBadge.symbol(player: player)
    }

    private func queueModeBadge(symbol: String) -> some View {
        QueueModeBadge(symbol: symbol, showsQueue: showsQueue)
    }
}

/// 队列按钮模式徽标：白色实心圆 + 深色字形，紧贴队列
/// 图标右上角。字形优先级：随机 > 循环（单曲 repeat.1）
/// > 自动续播；全关无徽标；自动过渡不进徽标。队列打开
/// 态按钮本体为白圆时加一圈浅描边区分徽标边缘。
private struct QueueModeBadge: View {
    let symbol: String
    var showsQueue: Bool = false

    static func symbol(player: PlayerService) -> String? {
        if player.shuffleEnabled { return "shuffle" }
        switch player.repeatMode {
        case .one: return "repeat.1"
        case .all: return "repeat"
        case .off: break
        }
        if player.autoPlayEnabled { return "infinity" }
        return nil
    }

    var body: some View {
        ZStack {
            Circle()
                .fill(.white)
            if showsQueue {
                Circle()
                    .strokeBorder(.black.opacity(0.14), lineWidth: 0.5)
            }
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.black.opacity(0.85))
        }
        .frame(width: 18, height: 18)
        .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
        .allowsHitTesting(false)
    }
}

/// 播放模式切换后的官方同款说明横幅数据。
private struct ModeBanner: Equatable {
    enum Kind: Equatable {
        case shuffle, repeatAll, repeatOne, autoPlay, transition
    }

    let kind: Kind
    let title: String
    let subtitle: String
}

private struct CompactQueueContent: View {
    @EnvironmentObject private var player: PlayerService

    @State private var modeBanner: ModeBanner?
    @State private var bannerDismissTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            // Apple Music 四胶囊：随机 / 循环 / 自动续播 / 自动过渡。
            // 量测（图1，3px/pt）：胶囊高 114px=38pt、间距
            // 40px≈13pt、圆角为半高、图标字形高约 19pt；
            // 胶囊宽随内容区等分（官方 251px≈84pt、边距
            // 98px≈32.7pt，Cyanic 头部边距 24pt，故宽等分
            // 约 88pt、两端与头部封面对齐）。
            HStack(spacing: 13) {
                modeButton(
                    label: player.shuffleEnabled ? "关闭随机播放" : "随机播放",
                    isActive: player.shuffleEnabled,
                    action: toggleShuffleWithBanner
                ) {
                    Image(systemName: "shuffle")
                }
                modeButton(
                    label: repeatLabel,
                    isActive: player.repeatMode != .off,
                    action: cycleRepeatWithBanner
                ) {
                    Image(systemName: player.repeatMode == .one ? "repeat.1" : "repeat")
                }
                modeButton(
                    label: player.autoPlayEnabled ? "关闭自动续播" : "自动续播",
                    isActive: player.autoPlayEnabled,
                    isEnabled: player.autoPlayAvailable,
                    action: toggleAutoPlayWithBanner
                ) {
                    Image(systemName: "infinity")
                }
                modeButton(
                    label: player.crossfadeEnabled ? "关闭自动过渡" : "自动过渡",
                    isActive: player.crossfadeEnabled,
                    action: toggleTransitionWithBanner
                ) {
                    AutoTransitionGlyph(height: 17, onLight: player.crossfadeEnabled)
                }
            }

            HStack(alignment: .firstTextBaseline) {
                Text("继续播放")
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.white)
                Spacer()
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
                                .modifier(QueueRowChrome())
                        }
                        ForEach(player.upcomingEntries) { entry in
                            CompactQueueRow(track: entry.track, position: entry.position)
                                .id(entry.position)
                                .modifier(QueueRowChrome())
                                // 自带拖拽预览是纯黑无边缘的快照，换成圆角描边的浮动卡片。
                                .onDrag {
                                    NSItemProvider(object: entry.track.playbackKey as NSString)
                                } preview: {
                                    QueueDragPreview(track: entry.track)
                                }
                                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                    Button(role: .destructive) {
                                        player.removeUpcoming(atPosition: entry.position)
                                    } label: {
                                        Label("移除", systemImage: "trash")
                                    }
                                }
                                .contextMenu {
                                    Button(role: .destructive) {
                                        player.removeUpcoming(atPosition: entry.position)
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
                    // 打开队列时一次性定位到当前行（官方行为），
                    // 不再保留手动「定位当前」控件。
                    .onAppear {
                        proxy.scrollTo("queue-current", anchor: .top)
                    }
                }
            }
        }
        .padding(.top, 6)
        // 模式说明横幅：覆盖在胶囊行下方的列表上方，不挤压
        // 布局；队列关闭时本视图消失、横幅随之消失。
        .overlay(alignment: .top) {
            if let modeBanner {
                modeBannerView(modeBanner)
                    .padding(.top, 54)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.38, dampingFraction: 0.86), value: modeBanner)
        .onDisappear {
            bannerDismissTask?.cancel()
            bannerDismissTask = nil
        }
    }

    private var repeatLabel: String {
        switch player.repeatMode {
        case .off: return "开启列表循环"
        case .all: return "切换为单曲循环"
        case .one: return "关闭循环播放"
        }
    }

    private func modeButton<Glyph: View>(
        label: String,
        isActive: Bool,
        isEnabled: Bool = true,
        action: @escaping () -> Void,
        @ViewBuilder glyph: () -> Glyph
    ) -> some View {
        Button(action: action) {
            glyph()
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(
                    isActive
                        ? Color.black.opacity(0.85)
                        : .white.opacity(isEnabled ? 1 : 0.30)
                )
                .frame(maxWidth: .infinity, minHeight: 38)
                .background(
                    isActive ? AnyShapeStyle(.white.opacity(0.96)) : AnyShapeStyle(.white.opacity(0.14)),
                    in: Capsule()
                )
        }
        .buttonStyle(.pressable)
        .disabled(!isEnabled)
        .accessibilityLabel(label)
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }

    // MARK: - 模式切换与说明横幅

    private func toggleShuffleWithBanner() {
        player.toggleShuffle()
        showModeBanner(player.shuffleEnabled
            ? ModeBanner(kind: .shuffle, title: "随机播放已打开", subtitle: "歌曲将以随机顺序播放。")
            : ModeBanner(kind: .shuffle, title: "随机播放已关闭", subtitle: "歌曲将按顺序播放。"))
    }

    private func cycleRepeatWithBanner() {
        player.cycleRepeatMode()
        switch player.repeatMode {
        case .all:
            showModeBanner(ModeBanner(kind: .repeatAll, title: "循环播放已打开", subtitle: "播放列表将循环播放。"))
        case .one:
            showModeBanner(ModeBanner(kind: .repeatOne, title: "单曲循环已打开", subtitle: "当前歌曲将重复播放。"))
        case .off:
            showModeBanner(ModeBanner(kind: .repeatAll, title: "循环播放已关闭", subtitle: "播放列表播完后将停止播放。"))
        }
    }

    private func toggleAutoPlayWithBanner() {
        // 续播不可用时按钮已置灰禁用，不弹横幅。
        guard player.autoPlayAvailable else { return }
        player.toggleAutoPlay()
        showModeBanner(player.autoPlayEnabled
            ? ModeBanner(kind: .autoPlay, title: "自动续播已打开", subtitle: "播放列表结束后将继续播放相似歌曲。")
            : ModeBanner(kind: .autoPlay, title: "自动续播已关闭", subtitle: "播放列表结束后将停止播放。"))
    }

    private func toggleTransitionWithBanner() {
        player.toggleCrossfade()
        showModeBanner(player.crossfadeEnabled
            ? ModeBanner(kind: .transition, title: "自动过渡已打开", subtitle: "歌曲将无缝过渡至下一首。")
            : ModeBanner(kind: .transition, title: "自动过渡已关闭", subtitle: "歌曲之间将直接切换。"))
    }

    private func showModeBanner(_ banner: ModeBanner) {
        bannerDismissTask?.cancel()
        withAnimation(.spring(response: 0.38, dampingFraction: 0.86)) {
            modeBanner = banner
        }
        bannerDismissTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(3.5))
            guard !Task.isCancelled else { return }
            withAnimation(.spring(response: 0.38, dampingFraction: 0.86)) {
                modeBanner = nil
            }
        }
    }

    private func dismissModeBanner() {
        bannerDismissTask?.cancel()
        bannerDismissTask = nil
        withAnimation(.spring(response: 0.38, dampingFraction: 0.86)) {
            modeBanner = nil
        }
    }

    /// 官方同款横幅（图1量测，3px/pt）：高 226px≈75pt、
    /// 大圆角约 30pt、深色近黑底；左侧模式图标高约 27pt；
    /// 标题字形高 56px≈19pt semibold、副标题约 15pt 灰色；
    /// 右上 × 关闭钮。
    private func modeBannerView(_ banner: ModeBanner) -> some View {
        HStack(spacing: 14) {
            modeBannerIcon(banner.kind)

            VStack(alignment: .leading, spacing: 3) {
                Text(banner.title)
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(.white)
                Text(banner.subtitle)
                    .font(.system(size: 15))
                    .foregroundStyle(.white.opacity(0.55))
            }

            Spacer(minLength: 8)

            Button(action: dismissModeBanner) {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.6))
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.pressable)
            .accessibilityLabel("关闭提示")
        }
        .padding(.leading, 20)
        .padding(.trailing, 10)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, minHeight: 75, alignment: .leading)
        .background(
            Color.black.opacity(0.88),
            in: RoundedRectangle(cornerRadius: 30, style: .continuous)
        )
        .shadow(color: .black.opacity(0.35), radius: 16, y: 6)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private func modeBannerIcon(_ kind: ModeBanner.Kind) -> some View {
        switch kind {
        case .shuffle:
            Image(systemName: "shuffle")
                .font(.system(size: 26, weight: .semibold))
                .foregroundStyle(.white)
        case .repeatAll:
            Image(systemName: "repeat")
                .font(.system(size: 26, weight: .semibold))
                .foregroundStyle(.white)
        case .repeatOne:
            Image(systemName: "repeat.1")
                .font(.system(size: 26, weight: .semibold))
                .foregroundStyle(.white)
        case .autoPlay:
            Image(systemName: "infinity")
                .font(.system(size: 26, weight: .semibold))
                .foregroundStyle(.white)
        case .transition:
            AutoTransitionGlyph(height: 27, onLight: false)
        }
    }
}

/// 自动过渡字形（Apple Music 官方）：两个横向重叠的圆，
/// 左圆描边、右圆实心带中心孔。SF Symbols 无同款符号，
/// 用 Path 自绘；onLight 为白底胶囊上的深色版，onDark
/// 为深色胶囊/横幅上的白色版。量测（图1，3px/pt）：
/// 字形 83×49px≈27.7×16.3pt，圆径 16.3pt、圆心距
/// 11.4pt、描边 2.3pt、中心孔径为圆径的 0.36 倍。
private struct AutoTransitionGlyph: View {
    var height: CGFloat = 17
    var onLight: Bool = false

    var body: some View {
        Canvas { context, size in
            let d = size.height
            let r = d / 2
            let centerDistance = d * 0.70
            let leftCenter = CGPoint(x: r, y: r)
            let rightCenter = CGPoint(x: r + centerDistance, y: r)
            let ringColor: Color = onLight ? .black.opacity(0.35) : .white.opacity(0.55)
            let fillColor: Color = onLight ? .black.opacity(0.82) : .white

            let ringLineWidth = d * 0.14
            var ring = Path()
            ring.addEllipse(in: CGRect(
                x: leftCenter.x - r + ringLineWidth / 2,
                y: leftCenter.y - r + ringLineWidth / 2,
                width: d - ringLineWidth, height: d - ringLineWidth
            ))
            context.stroke(
                ring,
                with: .color(ringColor),
                style: StrokeStyle(lineWidth: ringLineWidth)
            )

            var disc = Path()
            disc.addEllipse(in: CGRect(
                x: rightCenter.x - r, y: rightCenter.y - r,
                width: d, height: d
            ))
            let holeR = r * 0.36
            disc.addEllipse(in: CGRect(
                x: rightCenter.x - holeR, y: rightCenter.y - holeR,
                width: holeR * 2, height: holeR * 2
            ))
            context.fill(disc, with: .color(fillColor), style: FillStyle(eoFill: true))
        }
        .frame(width: height * 1.70, height: height)
    }
}

private struct CompactQueueRow: View {
    let track: Track
    var isCurrent: Bool = false
    /// 生效序位置（待播行点播用）；当前行无位置。
    var position: Int? = nil

    @EnvironmentObject private var player: PlayerService

    var body: some View {
        Button {
            guard !isCurrent, let position else { return }
            player.jumpToQueuePosition(position)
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

    /// 右端剩余时间（灵动岛 Live Activity 同款）：负号 +
    /// 分:秒，随播放实时递减，拖动时跟随拖动位置。
    private var remainingDisplay: String {
        guard player.duration > 0 else {
            return Formatters.duration(player.duration)
        }
        return "-" + Formatters.duration(max(player.duration - elapsedDisplay, 0))
    }

    var body: some View {
        VStack(spacing: 6) {
            GeometryReader { geo in
                let width = geo.size.width
                // 轨道中心上移到命中框内 10pt 处（原居中
                // 16）：歌手名→轨道距离按参考图收紧（顶距
                // 10 + 轨道顶 7 = 17pt），命中框高度与块
                // 总高不变，下方胶囊与控件不动。拖动拇指
                // 24pt 时顶边溢出命中框 2pt，GeometryReader
                // 不裁剪、距歌手名仍有 15pt，不遮挡文字。
                ZStack(alignment: .topLeading) {
                    Capsule()
                        .fill(.white.opacity(0.25))
                        .frame(height: trackHeight)
                        .padding(.top, 10 - trackHeight / 2)
                    Capsule()
                        .fill(.white)
                        .frame(width: max(trackHeight, width * fraction), height: trackHeight)
                        .padding(.top, 10 - trackHeight / 2)
                    Circle()
                        .fill(.white)
                        .frame(width: thumbDiameter, height: thumbDiameter)
                        .shadow(color: .black.opacity(0.3), radius: 2, y: 1)
                        .offset(x: width * fraction - thumbDiameter / 2,
                                y: 10 - thumbDiameter / 2)
                        .opacity(isHovering || isDragging ? 1 : 0)
                }
                .frame(maxHeight: .infinity, alignment: .top)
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
            .frame(height: 32)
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

            // 时间与音质胶囊解耦（#91）：胶囊行保持原布局
            // 原位（行高 44、中心在块顶下 60pt），时间单独
            // 成行贴到轨道下方（轨道底 13 + 15pt = 块顶下
            // 28pt）。ZStack 自然高度与改前一致（胶囊 44 /
            // 无胶囊 15），块总高不变，胶囊与下方控件的
            // 相对关系不被带动。
            ZStack(alignment: .top) {
            HStack(alignment: .center, spacing: 8) {
                Spacer()
                if onShowQuality != nil {
                    // 音质选择走系统原生菜单（液态玻璃胀开），
                    // 不再弹 sheet；选中后当前歌曲按新档位重新取流。
                    QualityPreferenceMenu(appliesToCurrentTrack: true) {
                        Group {
                            if #available(iOS 26.0, macOS 26.0, *) {
                                Label(qualityDisplayName, systemImage: "waveform")
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .glassEffect(.regular.interactive(), in: Capsule())
                            } else {
                                Label(qualityDisplayName, systemImage: "waveform")
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .artistGlass(interactive: true, in: Capsule())
                                    .overlay(Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 0.8))
                            }
                        }
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.78))
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .accessibilityLabel("选择播放音质，当前为\(qualityDisplayName)")
                }
                Spacer()
            }
            // 时间行：左已播放（永远不超过总时长，音源长度
            // 与曲库元数据不一致时真实位置可能先超过元数据
            // 时长）、右剩余。上移 10pt 使文字顶落在块顶下
            // 28pt（轨道底下 15pt）；不拦截触摸，进度拖动
            // 区不受影响。
            HStack(alignment: .center, spacing: 8) {
                Text(Formatters.duration(elapsedDisplay))
                    .lineLimit(1)
                Spacer()
                Text(remainingDisplay)
            }
            .offset(y: -10)
            .allowsHitTesting(false)
            }
            .font(.system(size: 12).monospacedDigit())
            .foregroundStyle(.white.opacity(0.6))
        }
        #if os(iOS)
        .moumusicPlayerLayout(playerLayout.entry(for: .progress, mode: settings.nowPlayingMode))
        #endif
    }

    /// 进度条加粗（#88）：静置 6pt，拖动时 9pt 跟手；拇指
    /// 与命中区（32pt 高）同步放大，拖动不丢手。
    private var trackHeight: CGFloat { isDragging ? 9 : 6 }

    private var thumbDiameter: CGFloat {
        isDragging ? 24 : (isHovering ? 18 : 16)
    }

    private var qualityDisplayName: String {
        // Single source of truth in PlayerService: the served tier
        // actually playing (normalized), or 检测中 while resolving.
        // PlayerService guards the track key internally, so a late
        // result from the previous track cannot leak in here.
        player.servedQualityBadgeText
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
        // 第一次离开原声时切到引擎链，让处理立即生效。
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
        // 第一次离开原声时切到引擎链，让处理立即生效。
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
    #if os(iOS)
    @ObservedObject private var playerLayout = PlayerLayoutStore.shared
    #endif

    private var lines: (previous: LyricLine?, current: LyricLine?, next: LyricLine?) {
        let all = player.lyricsStore.lyrics
        guard !all.isEmpty else { return (nil, nil, nil) }
        guard let current = player.currentLyricLine,
              let index = all.firstIndex(where: { $0.id == current.id }) else {
            return (nil, nil, all.first)
        }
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
                        AppSettings.shared.lyricsStyle = AppSettings.shared.lyricsStyle.next
                    }
                    ToastCenter.shared.show(AppSettings.shared.lyricsStyle.title)
                }
                .animation(.spring(response: 0.4, dampingFraction: 0.85), value: current?.id)
            } else {
                Color.clear
            }
        }

    }

    /// The layout editor still drives the mini rows' size via the layout
    /// store's lyric sizes (30 pt base). Base sizes are 21/18 so the
    /// default settings render 21 pt current / 12 pt preview — the old
    /// 17/14 bases put preview lines at ~9 pt, too small to read.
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
        let size = (emphasized ? 21 : 18) * layoutScale(emphasized: emphasized)
        Group {
            if let line, !line.text.isEmpty {
                Text(line.text)
                    .font(.system(size: size,
                                  weight: emphasized ? .bold : .medium))
                    .foregroundStyle(.white.opacity(emphasized ? 1 : 0.45))
            } else {
                Text(" ")
                    .font(.system(size: size,
                                  weight: emphasized ? .bold : .medium))
                    .foregroundStyle(.white.opacity(emphasized ? 1 : 0.45))
            }
        }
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
    /// 队列/歌词头部小歌名不跑马灯（截断）；大封面态长歌名滚动。
    var marquee = true

    private var isVIP: Bool { vipLevel > 0 }

    var body: some View {
        // 短歌名只占文字宽度，VIP 跟在字后面。拉成整行会把徽章顶到右侧按钮旁。
        // 长歌名仍占满剩余宽度并滚动，徽章固定在行尾。
        // 居中模式下左侧留一个等宽占位，让文字本身居中，VIP 只跟在文字后面，不参与居中。
        Group {
            if !marquee {
                HStack(spacing: 6) {
                    Text(name)
                        .font(.system(size: titleSize, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .truncationMode(.tail)
                    if isVIP { VIPBadge(level: vipLevel) }
                }
            } else if #available(iOS 16.0, *) {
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
    }
}

/// The artist line of the player: one tap opens the artist page (a menu when there are several).
private struct PlayerMarqueeText: View {
    let text: String
    let font: Font
    let color: Color
    var centered = false
    var uiFont: PlatformFont = .boldSystemFont(ofSize: 21)
    /// Title rows keep the VIP badge beside the name instead of the row edge.
    var fillsWidth = true
    @State private var scrollStartedAt = Date()
    @EnvironmentObject private var player: PlayerService
    @Environment(\.scenePhase) private var scenePhase

    init(
        _ text: String,
        font: Font,
        color: Color,
        centered: Bool = false,
        uiFont: PlatformFont = .boldSystemFont(ofSize: 21),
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
                // 先缩小字号尽量一屏显示全（下限 0.85 倍）；
                // 缩到下限仍放不下才跑马灯。
                let fitScale = width / needed
                if fitScale >= 0.85 {
                    Text(text)
                        .font(font)
                        .foregroundStyle(color)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .frame(width: width, alignment: centered ? .center : .leading)
                } else {
                    // 跑马灯只在文本列内往返：起始完整显示开头
                    // 停顿 1.5 秒 → 左滚到末尾完整可见 → 停顿
                    // 1.5 秒 → 回到起始。走系统原生帧率，退到
                    // 后台停表。
                    let scaledNeeded = needed * 0.85
                    let distance = max(scaledNeeded - width, 1)
                    TimelineView(.animation(minimumInterval: nil,
                                            paused: scenePhase != .active)) { timeline in
                        let scrollDuration = max(1.2, Double(distance) / 32)
                        let cycle = 1.5 + scrollDuration + 1.5
                        let phase = max(0, timeline.date.timeIntervalSince(scrollStartedAt))
                            .truncatingRemainder(dividingBy: cycle)
                        let shift: CGFloat = phase < 1.5
                            ? 0
                            : phase < 1.5 + scrollDuration
                                ? CGFloat((phase - 1.5) / scrollDuration) * distance
                                : distance
                        let fade = min(12 / width, 0.2)
                        Text(text)
                            .font(scaledFont)
                            .foregroundStyle(color)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .frame(width: width, alignment: .leading)
                            .offset(x: -shift)
                            .clipped()
                            .mask {
                                LinearGradient(
                                    stops: [
                                        .init(color: .clear, location: 0),
                                        .init(color: .black, location: shift > 1 ? fade : 0),
                                        .init(color: .black, location: shift < distance - 1 ? 1 - fade : 1),
                                        .init(color: .clear, location: 1)
                                    ],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                            }
                    }
                    .frame(width: width, height: geo.size.height, alignment: .leading)
                    .clipped()
                    .onChange(of: width) { _ in scrollStartedAt = Date() }
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: ceil(uiFont.lineHeight))
            .onAppear { scrollStartedAt = Date() }
            .onChange(of: text) { _ in scrollStartedAt = Date() }
        }
    }

    private static func measuredWidth(_ text: String, font: PlatformFont) -> CGFloat {
        max(ceil((text as NSString).size(withAttributes: [.font: font]).width), 1)
    }

    /// 跑马灯用 0.85 倍字号（与静态缩小下限一致）。
    private var scaledFont: Font {
        #if os(iOS)
        let isBold = uiFont.fontDescriptor.symbolicTraits.contains(.traitBold)
        #else
        let isBold = uiFont.fontDescriptor.symbolicTraits.contains(.bold)
        #endif
        return .system(size: uiFont.pointSize * 0.85, weight: isBold ? .bold : .regular)
    }

    private var marqueeLabel: some View {
        Text(text)
            .font(font)
            .foregroundStyle(color)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
    }
}

/// 播放页内打开歌手页的动作：由 NowPlayingView 注入，歌手
/// 页盖在播放页之上呈现、播放页不收起。未注入时（iPad 双
/// 栏嵌入、macOS）回退到 PlayerService.openArtist 的 tab
/// 栈 push 语义。
private struct OpenPlayerArtistActionKey: EnvironmentKey {
    static let defaultValue: ((ArtistRef, Track) -> Void)? = nil
}

extension EnvironmentValues {
    var openPlayerArtistAction: ((ArtistRef, Track) -> Void)? {
        get { self[OpenPlayerArtistActionKey.self] }
        set { self[OpenPlayerArtistActionKey.self] = newValue }
    }
}

/// 播放页内歌手页呈现的载体（fullScreenCover item）。
private struct PlayerArtistPresentation: Identifiable {
    let destination: Destination
    var id: Destination { destination }
}

#if os(iOS)
/// 歌手页盖在播放页之上时，主窗口与播放页的 toast 层都在
/// 下层看不见；这一层把 toast 带到歌手页之上（与主窗口同
/// 款样式），关注歌手等动作的反馈不丢。
private struct PlayerArtistToastOverlay: View {
    @ObservedObject private var toasts = ToastCenter.shared

    var body: some View {
        if let toast = toasts.current {
            ToastView(toast: toast)
                .padding(.top, 8)
                .padding(.horizontal, 56)
                .allowsHitTesting(false)
                .transition(.move(edge: .top).combined(with: .opacity))
        }
    }
}
#endif

struct PlayerArtistLink: View {
    @EnvironmentObject private var player: PlayerService
    @Environment(\.openPlayerArtistAction) private var openPlayerArtistAction
    let font: Font
    let opacity: Double
    /// 指定歌手行对应的曲目；不传时用当前播放曲目。
    var track: Track? = nil
    var centered = false

    private func open(_ artist: ArtistRef, for track: Track) {
        if let openPlayerArtistAction {
            openPlayerArtistAction(artist, track)
        } else {
            player.openArtist(artist, for: track)
        }
    }

    var body: some View {
        if let track = track ?? player.currentTrack, !track.artists.isEmpty {
            // contentShape 把整行歌手名都算作点按区（跑马灯文
            // 字本身只有字形命中），点按优先于头部下滑收回：
            // 点按触发按钮、下滑拖动取消点按并走系统收回。
            // 歌手名不跑马灯：先缩小字号尽量显示全，放不下
            // 尾部省略号截断，左端永不切字。
            let label = Text(track.artistNames)
                .font(font)
                .foregroundStyle(.white.opacity(opacity))
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: centered ? .center : .leading)
                .contentShape(Rectangle())
            if track.artists.count == 1 {
                Button { open(track.artists[0], for: track) } label: { label }
                    .buttonStyle(.plain)
                    .accessibilityHint("打开歌手页")
            } else {
                Menu {
                    ForEach(track.artists) { artist in
                        Button(artist.name) { open(artist, for: track) }
                    }
                } label: { label }
                .accessibilityHint("选择歌手并打开歌手页")
            }
        } else {
            // 无歌手信息（本地曲等）：不可点、无动作，也不误
            // 收起播放页。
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

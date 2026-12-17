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

    @MainActor
    init(embedded: Bool = false, fillsWindow: Bool = false) {
        self.embedded = embedded
        self.fillsWindow = fillsWindow
        // 封面同步种子（#112）：zoom 呈现首帧即带真封面
        // 与取色。旧路径首帧为占位矩形+渐变背景，768
        // 变体异步到达后封面在形变中途跳入（实测团块
        // 帧 3-5 帧、封面于终值 71-89% 处单帧跳入）。
        // 种子优先 768 内存缓存、其次迷你栏已缓存的
        // 128 变体（点按展开时必然在内存）；随后
        // loadArtwork 异步升级 768 裁方版。
        let seed = Self.seedArtwork()
        _artworkImage = State(initialValue: seed?.image)
        _artworkPlaybackKey = State(initialValue: seed?.key)
        _colors = State(initialValue: seed?.colors ?? .fallback)
    }

    /// 当前曲目的同步封面种子：内存缓存命中才返回，
    /// 不触发磁盘/网络。取色走 ArtworkPalette 缓存
    /// （cacheKey 与 loadArtwork 同口径：原始 picUrl）。
    @MainActor
    private static func seedArtwork() -> (image: PlatformImage, key: String, colors: ArtworkColors)? {
        guard let track = PlayerService.shared.currentTrack,
              let picUrl = track.album.picUrl else {
            return nil
        }
        let image = picUrl.resizedImageURL(768).flatMap { ImageCache.shared.cachedImage(for: $0) }
            ?? picUrl.resizedImageURL(128).flatMap { ImageCache.shared.cachedImage(for: $0) }
        guard let image else { return nil }
        return (image, track.playbackKey, ArtworkPalette.extract(from: image, cacheKey: picUrl))
    }

    private enum ActiveSheet: String, Identifiable {
        case comments
        case lyricsOptions
        case downloads
        case addToPlaylist
        case lyricPoster
        case customCover

        var id: String { rawValue }
    }

    /// 重拍分析任务标识（#131，MeloX NowPlayingBeatAnalysisTaskID
    /// 口径）：曲目/就绪/启用任一变化即重跑分析任务。
    private struct BeatAnalysisTaskID: Equatable {
        let songKey: String?
        let isPlaybackReady: Bool
        let isEnabled: Bool
        /// Analysis is foreground-only; folding the scene
        /// phase in re-runs the task on return from the
        /// background so a background-skipped or
        /// background-cancelled analysis still lands.
        /// `.inactive` stays in the same identity so a
        /// transient Control Center pull does not cancel
        /// an in-flight analysis.
        let isInBackground: Bool
    }

    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var settings: SettingsManager
    /// 播放器外观设置（背景样式/常亮/暂停缩小，#131）走 MeloX
    /// AppSettings 环境（根已注入），设置页改档即时生效。
    @Environment(AppSettings.self) private var appSettings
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
    @Environment(\.displayScale) private var displayScale
    #endif

    @State private var artworkImage: PlatformImage?
    @State private var artworkPlaybackKey: String?
    @State private var colors: ArtworkColors = .fallback
    /// 沉浸背景恒不透明（#104 对齐 Apple Music 官方
    /// 模型）：官方卡背景第一帧即不透明模糊渐变，底下
    /// 页面从不透出。#111 起呈现走 MeloX 的系统 zoom
    /// （fullScreenCover + navigationTransition(.zoom)），
    /// 背景仍恒不透明。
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
                // 背景恒不透明（#104）：旧玻璃形变层
                // （ultraThinMaterial 承接层）已删——展开
                // 时它让底下页面透出播放页（重影期），收
                // 回时涨满成霜卡洗淡迷你栏（#102）。官方
                // 卡背景第一帧即不透明，此处背景直接铺满
                // 不透明，无承接层、无淡入。
                Group {
                    if embedded {
                        #if os(iOS)
                        if settings.nowPlayingMode == .shelf {
                            shelfBackdrop(size: geo.size)
                        } else {
                            MeloXPlayerBackgroundView(
                                artworkImage: artworkImage,
                                artworkKey: artworkPlaybackKey,
                                isBehindLyrics: showLyricsOnMobile
                            )
                        }
                        #else
                        artworkBackdrop
                        #endif
                    } else {
                        backdrop
                    }
                }
                // 沉浸背景恒不透明（#104）：呈现第一帧即
                // 完整封面色，zoom 形变中底下页面不透
                // 出；嵌入常驻同口径。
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
            }
            // Pin to the screen width so an intrinsically-wide child can never
            // stretch the ZStack and push the corner overlays off-screen.
            .frame(width: geo.size.width, height: geo.size.height)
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
            // 下滑收回走系统 zoom 呈现的 .resizes 交互
            // （#111 MeloX 机制），本页不自绘收回手势；左
            // 边缘收回走呈现层的边缘手势（见
            // NowPlayingPresentation）。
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
        .keepsScreenAwake(keepsPlayerScreenAwake)
        .task(id: player.currentTrack?.playbackKey) {
            await loadArtwork()
        }
        .task(id: beatAnalysisTaskID) {
            await loadBeatTimeline()
        }
        #if os(iOS)
        .onAppear {
            syncModePresentation()
            updateShelfOrientation()
            lastControlsInteraction = Date()
            startControlsAutoHideLoop()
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
        .onChange(of: scenePhase) { phase in
            // 后台直接停环（不再 5 秒醒来空转）；回前台
            // 按一次交互重启，控件先露面再计时收起。
            if phase == .active {
                noteControlsInteraction()
            } else {
                controlsAutoHideTask?.cancel()
                controlsAutoHideTask = nil
            }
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
        // 队列菜单前往专辑/艺人：openDestinationInPlayer 自带
        // 嵌入回退（tab 栈 push），两平台无条件注入。
        .environment(\.openPlayerDestinationAction, openDestinationInPlayer)
    }

    /// 歌手名点按（播放页内）：按当前曲平台解析歌手页路由
    /// 后在本页之上呈现；不可跳转（无歌手名/平台不支持）
    /// 时无动作，绝不收起播放页。
    private func openArtistInPlayer(_ artist: ArtistRef, for track: Track) {
        guard let destination = player.artistDestination(for: artist, track: track) else { return }
        noteControlsInteraction()
        artistPresentation = PlayerArtistPresentation(destination: destination)
    }

    /// 队列菜单前往专辑/艺人：与歌手名点按同口径——
    /// iPhone 全屏播放页内在播放页之上呈现详情栈；
    /// iPad 嵌入/macOS 回退 tab 栈 push。
    private func openDestinationInPlayer(_ destination: Destination) {
        #if os(iOS)
        if !embedded {
            noteControlsInteraction()
            artistPresentation = PlayerArtistPresentation(destination: destination)
            return
        }
        #endif
        player.openDestination(destination)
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
        case .album(let id):
            AlbumDetailView(albumID: id)
        case .lxAlbum(let source, let id, let name, let artistName, let coverURL):
            LXAlbumDetailView(source: source, albumID: id, albumName: name,
                              artistName: artistName, coverURL: coverURL)
        case .playlist(let id):
            PlaylistDetailView(playlistID: id)
        case .toplist(let id):
            PlaylistDetailView(playlistID: id, isToplist: true)
        case .lxPlaylist(let source, let id):
            LXPlaylistDetailView(source: source, playlistID: id)
        default:
            EmptyView()
        }
    }
    #endif

    private var hasLyricsColumn: Bool {
        if !player.lyricsStore.lyrics.isEmpty { return true }
        return player.lyricsStore.isLoading // still loading — keep layout stable
    }

    /// 屏幕常亮（#131）：按 AppSettings 的 PlayerScreenAwakeMode
    /// 决定本页当前是否阻止自动锁屏，经 ScreenAwakeCoordinator
    /// 汇总（不可见/非活跃时自动释放）。
    @MainActor
    private var keepsPlayerScreenAwake: Bool {
        switch appSettings.playerScreenAwakeMode {
        case .disabled:
            false
        case .player:
            true
        case .lyrics:
            showLyricsOnMobile
        case .hiddenLyricsInterface:
            showLyricsOnMobile && controlsHidden
        }
    }

    @MainActor
    private var beatAnalysisTaskID: BeatAnalysisTaskID {
        BeatAnalysisTaskID(
            songKey: player.currentTrack?.playbackKey,
            isPlaybackReady: !player.isBuffering,
            isEnabled: appSettings.playerBackgroundStyle == .flowingLight
                && appSettings.playerBackgroundBeatEffectsEnabled,
            isInBackground: scenePhase == .background
        )
    }

    @MainActor
    private func loadBeatTimeline() async {
        let taskID = beatAnalysisTaskID
        guard taskID.isEnabled else {
            player.meloPlayerStore.clearCurrentSongBeatAnalysis()
            return
        }
        guard !taskID.isInBackground else { return }
        guard taskID.isPlaybackReady, taskID.songKey != nil else {
            return
        }
        await player.meloPlayerStore.analyzeCurrentSongBeats()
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

    #if os(iOS)
    /// 壁纸同步到播放页的有效值，与设置页合并开关的
    /// 读取口径一致：动态壁纸启用时以动态的同步值为
    /// 准，否则以静态壁纸的为准。背景判定走有效值，
    /// 存量数据（动态关同步、静态开同步）下开关显示
    /// 关时静态壁纸也不再同步进来。
    private var effectiveWallpaperSyncToPlayer: Bool {
        dynamicWallpaper.isEnabled
            ? dynamicWallpaper.syncToPlayer
            : backgroundStore.syncToPlayer
    }
    #endif

    private var backdrop: some View {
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
                        isBehindLyrics: showLyricsOnMobile
                    )
                }
    #else
                artworkBackdrop
    #endif
            }
        }
        .ignoresSafeArea()
        .animation(.easeInOut(duration: 0.8), value: colors)
    }

    /// 封面模糊层（#112 降采样，MeloX
    /// NowPlayingBackground 同法）：在最长边 360px 的
    /// 小尺寸上做 blur 并 drawingGroup 栅格化，再放大
    /// 到目标尺寸。模糊结果视觉等价，栅格成本降至约
    /// 1/20，zoom 形变中不再逐帧重滤全屏图层。
    @ViewBuilder
    private func blurredArtworkLayer(
        image: PlatformImage,
        size: CGSize,
        blurRadius: CGFloat,
        saturation: CGFloat,
        scale: CGFloat
    ) -> some View {
        #if os(iOS)
        let pixelScale = max(displayScale, 1)
        #else
        let pixelScale: CGFloat = 2
        #endif
        let longestPixelEdge = max(size.width * pixelScale, size.height * pixelScale, 1)
        let downscale = min(360 / longestPixelEdge, 1)
        let renderWidth = max((size.width * downscale).rounded(.up), 1)
        let renderHeight = max((size.height * downscale).rounded(.up), 1)

        let layer = Image(platformImage: image)
            .resizable()
            .aspectRatio(contentMode: .fill)
            .frame(width: renderWidth, height: renderHeight)
            .clipped()
            .scaleEffect(scale)
            .saturation(saturation)
            .blur(radius: blurRadius * downscale, opaque: true)
            .frame(width: renderWidth, height: renderHeight)
            .clipped()

        if downscale < 0.999 {
            layer
                .drawingGroup(opaque: true)
                .scaleEffect(
                    x: size.width / renderWidth,
                    y: size.height / renderHeight
                )
                .frame(width: size.width, height: size.height)
        } else {
            layer
        }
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

    /// 唱片架背景：像网页预览一样，用当前封面做大幅模糊底图，
    /// 再压暗四周，让立着的唱片成为画面主体。
    private func shelfBackdrop(size: CGSize) -> some View {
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
                // 降采样栅格化（#112）：静态模糊只栅格化
                // 一次且在小尺寸上完成，不再逐帧重滤全屏
                // 图层。
                blurredArtworkLayer(
                    image: artworkImage,
                    size: size,
                    blurRadius: 64,
                    saturation: 1,
                    scale: 1.18
                )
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
        controlsAutoHideTask = nil
        // 后台不启动本环：scenePhase 回到 active 时由
        // onChange 重启，省去后台每 5 秒醒来空转的唤醒。
        guard scenePhase == .active else { return }
        // 事件驱动而非 250 ms 轮询：睡到隐藏期限再判定；
        // 隐藏后长睡，交互时 noteControlsInteraction 重启
        // 本环。
        controlsAutoHideTask = Task { @MainActor in
            while !Task.isCancelled {
                if scenePhase != .active {
                    controlsAutoHideTask = nil
                    return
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
                // 与自动收起的 transition 叠乘、互不冲突。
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
            PlayerArtistLink(font: AppFont.font(size: shelfIsPad ? 15 : 13.5),
                             opacity: 0.65,
                             uiFont: AppFont.uiFont(size: shelfIsPad ? 15 : 13.5),
                             track: track, centered: true)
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
                            ForEach(Array(lines.enumerated()), id: \.element.id) { index, line in
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(line.text)
                                        .font(AppFont.font(
                                            size: index == 0 ? playerLayout.lyricsCurrentLineFontSize : playerLayout.lyricsInactiveLineFontSize,
                                            weight: index == 0 ? .semibold : .regular))
                                        .foregroundStyle(index == 0 ? .white : .white.opacity(0.55))
                                    if let translation = line.translation,
                                       !translation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                        Text(translation)
                                            .font(AppFont.font(size: 15, weight: .medium))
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
                centerCoverScale: player.isPlaying || !appSettings.shrinksPausedArtwork ? 1 : 0.733,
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
                            .font(AppFont.font(size: bigSize * scale, weight: .semibold))
                            .foregroundStyle(.white)
                    } else {
                        Text(lines.isEmpty && offset == 0 ? (loading ? "歌词加载中" : "暂无歌词") : " ")
                            .font(AppFont.font(size: bigSize * scale))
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
            .font(AppFont.font(size: 12, weight: .semibold))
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
                centerCoverScale: player.isPlaying || !appSettings.shrinksPausedArtwork ? 1 : 0.733,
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
                            .font(AppFont.font(.footnote))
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
                    // 唱盘本体（zoom 形变由系统以迷你栏
                    // 封面为源缩放本页，唱盘随页呈现）。
                    .frame(maxWidth: .infinity)
                    .scaleEffect(player.isPlaying || !appSettings.shrinksPausedArtwork ? 1 : 0.733)
                    .animation(.spring(response: 0.45, dampingFraction: 0.78), value: player.isPlaying)
                    .animation(.spring(response: 0.45, dampingFraction: 0.78), value: appSettings.shrinksPausedArtwork)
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
                centered: false
            )
            PlayerArtistLink(font: AppFont.font(size: 15), opacity: 0.6,
                             uiFont: AppFont.uiFont(size: 15), centered: false)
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
    /// 封面。背景为 MeloX 播放器背景（见 MeloXPlayerBackgroundView）。
    /// 下滑/左边缘侧滑收回、控件静置自动收起、点歌手名进
    /// 歌手页均沿用原机制。
    private func appleMusicCompactLayout(size: CGSize) -> some View {
        let contentWidth = max(size.width - 48, 0)
        // 官方量测：播放态封面宽 = 屏宽×0.853（440pt 屏 375pt），
        // 暂停态为其 0.733 倍绕中心缩放（暂停缩小关闭时不缩，
        // #131）；屏高不足时按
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
                        // 沉浸封面（zoom 形变源为迷你栏
                        // 封面，系统缩放本页呈现）。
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
        .scaleEffect(isExpanded && !player.isPlaying && appSettings.shrinksPausedArtwork ? 0.733 : 1)
        .animation(.spring(response: 0.45, dampingFraction: 0.78), value: player.isPlaying)
        .animation(.spring(response: 0.45, dampingFraction: 0.78), value: appSettings.shrinksPausedArtwork)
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
        // 与沉浸封面同口径：播放全尺寸、暂停约 0.78 倍
        // （暂停缩小关闭时保持全尺寸，#131）。
        .scaleEffect(player.isPlaying || !appSettings.shrinksPausedArtwork ? 1 : 0.78)
        .animation(AppAnimation.bouncy, value: player.isPlaying)
        .animation(AppAnimation.bouncy, value: appSettings.shrinksPausedArtwork)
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
            PlayerArtistLink(font: AppFont.font(size: 13.5), opacity: 0.65,
                             uiFont: AppFont.uiFont(size: 13.5), centered: false)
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
            PlayerArtistLink(font: AppFont.font(size: 13.5), opacity: 0.65,
                             uiFont: AppFont.uiFont(size: 13.5), centered: false)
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
            PlayerArtistLink(font: AppFont.font(size: 13.5), opacity: 0.65,
                             uiFont: AppFont.uiFont(size: 13.5))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    /// Beans-style overflow menu for the non-immersive player layouts.  The
    /// heart is intentionally local so every LX track can be saved without a
    /// provider login; provider account likes remain a separate feature.
    /// 右上星星与 ••• 圆底按样式区分（用户 2026-12-15
    /// 20:11 基准截图）：Apple Music/AMLL 样式为圆形
    /// 按钮（44pt 圆底）；唱片模式与唱片架为裸图标
    /// （无圆底）。命中区三样式恒 44pt。
    private var moreMenuShowsBackground: Bool {
        settings.nowPlayingMode == .immersive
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
            // 与星星同组件同直径（44pt 圆）。
            PlayerCircleGlyph(glass: false,
                              fillOpacity: moreMenuShowsBackground ? 0.14 : 0) {
                Image(systemName: "ellipsis")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
            }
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
                FeedbackCenter.shared.show(AppSettings.shared.lyricsStyle.title, kind: .info)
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
                // 与 ••• 同组件同直径（44pt 视觉圆）。字形为
                // 用户基准图提取的模板图（图5：左气泡描边+A、
                // 右气泡实心+文镂空；描边版右气泡改描边+文
                // 描边），字形宽占圆径 0.72（图5 量测），
                // 画布内占比 0.86，故图框 37pt。
                PlayerCircleGlyph {
                    Image(enabled ? "TranslateGlyphFilled" : "TranslateGlyphOutline")
                        .resizable()
                        .scaledToFit()
                        .foregroundStyle(.white)
                        .frame(width: 37, height: 37)
                }
            }
            .buttonStyle(.pressable)
            // 遮蔽歌词列祖先长按（切换歌词样式），长按按钮不误触发。
            .onLongPressGesture(minimumDuration: 0.45) {}
            .accessibilityLabel(enabled ? "隐藏歌词翻译" : "显示歌词翻译")
            .accessibilityAddTraits(enabled ? .isSelected : [])
            .accessibilityIdentifier("lyricsTranslationToggle")
        }
    }

}

/// 播放页圆钮共享组件：视觉圆直径恒 44pt（与命中区一致），
/// 星星 / ••• / 翻译共用同一组件，保证同尺寸同材质
///（#97 真机量测：旧实现星星圆 33pt、••• 玻璃圆实际
/// 渲染 44pt，两圆不等大）。
private struct PlayerCircleGlyph<Content: View>: View {
    /// true 走液态玻璃圆；false 走白色低透明圆底。
    var glass: Bool = true
    var fillOpacity: Double = 0.14
    @ViewBuilder var content: Content

    var body: some View {
        ZStack {
            if glass {
                if #available(iOS 26.0, macOS 26.0, *) {
                    Color.clear
                        .frame(width: 44, height: 44)
                        .glassEffect(.regular.interactive(), in: Circle())
                } else {
                    Color.clear
                        .frame(width: 44, height: 44)
                        .artistGlass(interactive: true, in: Circle())
                }
            } else {
                Circle()
                    .fill(.white.opacity(fillOpacity))
                    .frame(width: 44, height: 44)
            }
            content
        }
        .frame(width: 44, height: 44)
        .contentShape(Circle())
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
                FeedbackCenter.shared.show(AppSettings.shared.lyricsStyle.title, kind: .info)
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
/// 进待同步队列，反馈条说明真实原因。显示状态 = 本地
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
            FeedbackCenter.shared.show(target ? "已收藏" : "已取消收藏", kind: .success)
            return
        }
        PendingFavoriteSyncStore.shared.record(track, liked: target, platform: platform)
        guard OfficialCollectionsService.isLoggedIn(platform) else {
            FeedbackCenter.shared.show(target ? "已收藏" : "已取消收藏", kind: .success)
            return
        }
        Task { @MainActor in
            let (ok, reason) = await PendingFavoriteSyncStore.shared.syncNow(
                kind: "track", source: platform.rawValue, providerID: track.playbackKey)
            if ok {
                FeedbackCenter.shared.show(target ? "已收藏" : "已取消收藏", kind: .success)
            } else {
                FeedbackCenter.shared.show(target
                    ? "已收藏，官方同步失败（\(reason ?? "请稍后重试")）"
                    : "已取消收藏，官方同步失败（\(reason ?? "请稍后重试")）", kind: .failure)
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

    var onControlsInteraction: (() -> Void)? = nil
    /// 与 ••• 同款玻璃圆（沉浸头部）或暗色圆底（右上悬浮区）。
    var glassStyle: Bool = false
    var showsBackground: Bool = true

    var body: some View {
        // 收藏按钮不参与无操作渐隐（#97 用户要求）：控件
        // 渐隐后星星始终可见可点，点按直接收藏/取消并
        // 顺带重置渐隐计时。
        if let track = player.currentTrack {
            let liked = TrackFavoriteAction.isLiked(track)
            Button {
                onControlsInteraction?()
                guard !isToggling else { return }
                isToggling = true
                TrackFavoriteAction.toggle(track)
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(600))
                    isToggling = false
                }
            } label: {
                PlayerCircleGlyph(glass: glassStyle,
                                  fillOpacity: showsBackground ? 0.14 : 0) {
                    starGlyph(liked: liked)
                }
            }
            .buttonStyle(.pressable)
            .accessibilityLabel(liked ? "取消收藏" : "收藏歌曲")
            .accessibilityAddTraits(liked ? .isSelected : [])
            .accessibilityIdentifier("trackFavoriteStar")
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
        // 圆由 PlayerCircleGlyph 统一 44pt；星形字形 20pt。
        // 已收藏实心白、未收藏空心白。
        Image(systemName: liked ? "star.fill" : "star")
            .font(.system(size: 20, weight: .semibold))
            .foregroundStyle(.white)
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
                        centered: false
                    )
                    PlayerArtistLink(
                        font: AppFont.font(size: showsExpandedArtwork ? 17 : 15),
                        opacity: 0.6,
                        uiFont: AppFont.uiFont(size: showsExpandedArtwork ? 17 : 15)
                    )
                }
                .frame(width: textWidth, alignment: .leading)
                .clipped()
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("immersiveTrackMetadata")

                Color.clear.frame(width: 13, height: 1)

            if let track = player.currentTrack {
                TrackFavoriteStarButton(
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
                    // 与星星同组件同直径（44pt 液态玻璃圆）。
                    PlayerCircleGlyph {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 20, weight: .medium))
                            .foregroundStyle(.white.opacity(0.88))
                    }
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
            FeedbackCenter.shared.show(AppSettings.shared.lyricsStyle.title, kind: .info)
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
        // 行高钉死 44（与 AirPlay 圆钮直径一致，即改前
        // HStack 的实际高度，静止位置不变）：音量行高度
        // 不再随 MPVolumeView 的内在尺寸协商浮动，控件簇
        // 实测高度在播放/暂停、队列开合、控件收起/恢复
        // 各状态下恒定，封面缩放动画与实测高度反馈环都
        // 牵动不到音量条的位置与几何。
        .frame(height: 44)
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
/// than their centre line. Pin the slider to the full bounds on every layout pass: a UISlider centres its
/// track and thumb vertically inside its own bounds, so a full-bounds slider puts the track centre exactly
/// on this view's centre line — the same line the speaker icons and the AirPlay button are centred on.
/// The previous version only centred the slider's own (system-chosen) height and only looked for the slider
/// among direct subviews; when the slider was not a direct subview (iOS 26 MPVolumeView internals) the
/// centring silently did nothing and the track stayed at MPVolumeView's top placement, 11pt above the icons
/// (measured on device, 2026-12-17). Play/pause toggles surfaced it because they re-render the player page
/// and cycle the controls cluster, and MPVolumeView re-lays its slider out for route/volume state changes.
private final class CenteredVolumeView: MPVolumeView {
    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0,
              let slider = Self.volumeSlider(in: self),
              let sliderSuperview = slider.superview else { return }
        // Convert this view's bounds into the slider's superview
        // coordinates so the pin stays correct whether the slider
        // is a direct subview or nested in an internal container.
        let target = sliderSuperview.convert(bounds, from: self)
        if slider.frame != target {
            slider.frame = target
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        // MPVolumeView re-lays its slider out when it enters a
        // window and when the audio route changes; force one
        // more layout pass so the full-bounds pin is re-applied
        // after any such internal rearrangement.
        setNeedsLayout()
    }

    /// Finds the volume slider anywhere in the subtree. The
    /// slider's depth inside MPVolumeView is not a public
    /// contract and changed across system versions, so a
    /// direct-subview lookup is not reliable.
    static func volumeSlider(in view: UIView) -> UISlider? {
        for subview in view.subviews {
            if let slider = subview as? UISlider {
                return slider
            }
            if let slider = volumeSlider(in: subview) {
                return slider
            }
        }
        return nil
    }
}

private struct MPSystemVolumeSlider: UIViewRepresentable {
    var onInteraction: (() -> Void)? = nil

    final class Coordinator: NSObject {
        var onInteraction: (() -> Void)?
        /// Identity of the slider instance already styled and
        /// wired, so styling is applied exactly once per slider
        /// even when MPVolumeView builds its slider lazily or
        /// replaces it after a route change.
        var styledSliderID: ObjectIdentifier?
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
        styleSliderIfNeeded(in: view, coordinator: context.coordinator)
        return view
    }

    func updateUIView(_ uiView: MPVolumeView, context: Context) {
        context.coordinator.onInteraction = onInteraction
        // The slider may only appear (or be replaced) after the
        // view enters a window or the route changes; re-check
        // on every SwiftUI update so styling and the touch
        // target are never silently missing.
        styleSliderIfNeeded(in: uiView, coordinator: context.coordinator)
        // Re-assert the layout pass that pins the slider to the
        // full bounds, so no internal MPVolumeView rearrangement
        // between updates can leave the track off-centre.
        uiView.setNeedsLayout()
    }

    /// Pins the representable's size to SwiftUI's proposal
    /// (height 40 from the caller's frame) instead of letting
    /// MPVolumeView's intrinsic size — which varies with its
    /// internal route/slider state — negotiate the height.
    /// With a constant bounds height the slider's track and
    /// thumb geometry are identical in every player state.
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: MPVolumeView, context: Context) -> CGSize? {
        var width: CGFloat = 120
        if let proposedWidth = proposal.width, proposedWidth.isFinite {
            width = proposedWidth
        } else if uiView.intrinsicContentSize.width > 0 {
            width = uiView.intrinsicContentSize.width
        }
        var height: CGFloat = 40
        if let proposedHeight = proposal.height, proposedHeight.isFinite {
            height = proposedHeight
        }
        return CGSize(width: width, height: height)
    }

    private func styleSliderIfNeeded(in view: MPVolumeView, coordinator: Coordinator) {
        guard let slider = CenteredVolumeView.volumeSlider(in: view) else { return }
        let sliderID = ObjectIdentifier(slider)
        guard coordinator.styledSliderID != sliderID else { return }
        coordinator.styledSliderID = sliderID
        slider.minimumTrackTintColor = .white
        slider.maximumTrackTintColor = UIColor.white.withAlphaComponent(0.28)
        slider.accessibilityLabel = "系统音量"
        slider.addTarget(
            coordinator,
            action: #selector(Coordinator.sliderTouched),
            for: [.touchDown, .valueChanged]
        )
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
        .accessibilityLabel(Text(verbatim: label))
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
    @Environment(\.openPlayerDestinationAction) private var openDestinationAction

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
                    .font(AppFont.font(.title3, weight: .bold))
                    .foregroundStyle(.white)
                Spacer()
                Text("\(player.queueEntries.count) 首")
                    .font(AppFont.font(.caption).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.46))
            }

            if player.queueEntries.isEmpty && player.currentTrack == nil {
                VStack(spacing: 8) {
                    Image(systemName: "list.bullet")
                        .font(.system(size: 28, weight: .light))
                    Text("播放队列是空的")
                        .font(AppFont.font(.subheadline, weight: .semibold))
                }
                .foregroundStyle(.white.opacity(0.5))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    // 完整队列渲染（#125 不限量）：已播段在
                    // 当前行上方，可向上翻看；打开时一次性
                    // 定位当前行，之后自由滚动不回弹锁定；
                    // 切歌不强制拉回（用户翻看中不打扰）。
                    List {
                        ForEach(player.queueEntries) { entry in
                            queueRow(entry: entry)
                        }
                        // 长按拖动调整待播段顺序（已播段不可拖）。
                        .onMove { player.moveQueueEntries(fromOffsets: $0, toOffset: $1) }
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

    /// 队列单行（#125 全量队列）：当前行固定 id 供打开时
    /// 一次性定位；已播行可点跳、无移除钮；待播行可拖
    /// 排序与左滑移除。行构建独立成函数，避免 List 内容
    /// 闭包内条件分支与修饰符链叠加加重类型推断负担。
    @ViewBuilder
    private func queueRow(entry: QueueEntry) -> some View {
        if entry.position == player.currentIndex {
            CompactQueueRow(track: entry.track, isCurrent: true,
                            onNavigate: openDestinationAction)
                .id("queue-current")
                .padding(.vertical, 3)
                .modifier(QueueRowChrome())
        } else {
            CompactQueueRow(track: entry.track, position: entry.position,
                            onNavigate: openDestinationAction)
                .id(entry.position)
                .modifier(QueueRowChrome())
                // 自带拖拽预览是纯黑无边缘的快照，换成圆角描边的浮动卡片。
                .onDrag {
                    NSItemProvider(object: entry.track.playbackKey as NSString)
                } preview: {
                    QueueDragPreview(track: entry.track)
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                    if entry.position > player.currentIndex {
                        Button(role: .destructive) {
                            player.removeUpcoming(atPosition: entry.position)
                        } label: {
                            Label("移除", systemImage: "trash")
                        }
                    }
                }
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
                .font(AppFont.font(size: 20, weight: .semibold))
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
        .accessibilityLabel(Text(verbatim: label))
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
                    .font(AppFont.font(size: 19, weight: .semibold))
                    .foregroundStyle(.white)
                Text(banner.subtitle)
                    .font(AppFont.font(size: 15))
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
    /// 菜单前往专辑/艺人：播放页内无导航栈，回调宿主
    /// 在播放页之上呈现详情（与歌手名点按同口径）。
    var onNavigate: ((Destination) -> Void)? = nil

    @EnvironmentObject private var player: PlayerService

    /// 「下一首播放」走移动语义（#135）：待播行把该
    /// 出现位置提到下一首；当前行（无位置）、已播行
    /// 与已经是下一首的行隐藏该项。位置在菜单呈现
    /// 时现读，moveToPlayNext 执行时再守卫一次。
    private var playNextAction: TrackPlayNextAction {
        guard let position, position > player.currentIndex + 1 else {
            return .hidden
        }
        return .move(position: position)
    }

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
                            .font(AppFont.font(.subheadline, weight: .semibold))
                            .foregroundStyle(isCurrent ? Theme.accent : .white.opacity(0.9))
                            .lineLimit(1)
                        if track.isVIP { VIPBadge(level: track.vipLevel) }
                    }
                    Text(track.artistNames)
                        .font(AppFont.font(.caption))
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
        .trackContextMenu(track: track, playNextAction: playNextAction,
                          onNavigate: onNavigate) {
            if let position {
                Button(role: .destructive) {
                    player.removeUpcoming(atPosition: position)
                } label: {
                    Label("从队列移除", systemImage: "trash")
                }
            }
        }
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
                    .font(AppFont.font(.subheadline, weight: .semibold))
                    .lineLimit(1)
                Text(track.artistNames)
                    .font(AppFont.font(.caption))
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
                        .font(AppFont.font(size: 12, weight: .semibold))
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
            .font(AppFont.font(size: 12).monospacedDigit())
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
                .font(AppFont.font(size: 9, weight: .semibold))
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
                .font(AppFont.font(size: 9, weight: .semibold))
                .foregroundStyle(.white.opacity(0.68))

            Text(stageName)
                .font(AppFont.font(size: 9, weight: .bold, design: .rounded))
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
        .accessibilityValue(Text(verbatim: stageName))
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
                .font(AppFont.font(size: 9, weight: .semibold))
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
                .font(AppFont.font(size: 9, weight: .semibold))
                .foregroundStyle(.white.opacity(0.62))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.white.opacity(0.10), in: Capsule())
        .overlay { Capsule().strokeBorder(.white.opacity(0.12), lineWidth: 1) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("人声分离")
        .accessibilityValue(Text(verbatim: stageText))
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
                    FeedbackCenter.shared.show(AppSettings.shared.lyricsStyle.title, kind: .info)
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
                    .font(AppFont.font(size: size,
                                  weight: emphasized ? .bold : .medium))
                    .foregroundStyle(.white.opacity(emphasized ? 1 : 0.45))
            } else {
                Text(" ")
                    .font(AppFont.font(size: size,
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
/// 长歌名溢出即跑马灯（#106：字号恒定、不缩字号、不截断），
/// 文本列限宽不变（不压星星与 •••）。
private struct PlayerTitleRow: View {
    let name: String
    let vipLevel: Int
    let titleSize: CGFloat
    var centered = false

    @EnvironmentObject private var player: PlayerService

    private var isVIP: Bool { vipLevel > 0 }

    var body: some View {
        // 短歌名只占文字宽度，VIP 跟在字后面。拉成整行会把徽章顶到右侧按钮旁。
        // 长歌名仍占满剩余宽度并滚动，徽章固定在行尾。
        // 居中模式下左侧留一个等宽占位，让文字本身居中，VIP 只跟在文字后面，不参与居中。
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                if centered, isVIP { VIPBadge(level: vipLevel).hidden() }
                Text(name)
                    .font(AppFont.font(size: titleSize, weight: .bold))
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
                LoopMarqueeText(
                    text: name,
                    font: AppFont.font(size: titleSize, weight: .bold),
                    uiFont: AppFont.uiFont(size: titleSize, weight: .bold),
                    color: .white,
                    frozen: false,
                    resetToken: player.currentTrack?.playbackKey
                )
                .layoutPriority(0)
                if isVIP {
                    VIPBadge(level: vipLevel)
                        .layoutPriority(1)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: centered ? .center : .leading)
        .clipped()
    }
}

/// 播放页内打开歌手页的动作：由 NowPlayingView 注入，歌手
/// 页盖在播放页之上呈现、播放页不收起。未注入时（iPad 双
/// 栏嵌入、macOS）回退到 PlayerService.openArtist 的 tab
/// 栈 push 语义。
private struct OpenPlayerArtistActionKey: EnvironmentKey {
    static let defaultValue: ((ArtistRef, Track) -> Void)? = nil
}

private struct OpenPlayerDestinationActionKey: EnvironmentKey {
    static let defaultValue: ((Destination) -> Void)? = nil
}

extension EnvironmentValues {
    var openPlayerArtistAction: ((ArtistRef, Track) -> Void)? {
        get { self[OpenPlayerArtistActionKey.self] }
        set { self[OpenPlayerArtistActionKey.self] = newValue }
    }

    /// 队列菜单前往专辑/艺人的呈现动作：由 NowPlayingView
    /// 注入（播放页内盖详情栈 / 嵌入回退 tab 栈），
    /// CompactQueueContent 等子视图经环境读取。
    var openPlayerDestinationAction: ((Destination) -> Void)? {
        get { self[OpenPlayerDestinationActionKey.self] }
        set { self[OpenPlayerDestinationActionKey.self] = newValue }
    }
}

/// 播放页内歌手页呈现的载体（fullScreenCover item）。
private struct PlayerArtistPresentation: Identifiable {
    let destination: Destination
    var id: Destination { destination }
}

struct PlayerArtistLink: View {
    @EnvironmentObject private var player: PlayerService
    @Environment(\.openPlayerArtistAction) private var openPlayerArtistAction
    let font: Font
    let opacity: Double
    /// 跑马灯量测字体（与 font 同字号）。
    var uiFont: PlatformFont = AppFont.uiFont(size: 15)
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
            // 点按触发按钮、下滑拖动取消点按并走形变收回。
            // 长歌手名溢出跑马灯（#106：字号恒定、不缩字
            // 号、不省略号截断）。
            let label = LoopMarqueeText(
                text: track.artistNames,
                font: font,
                uiFont: uiFont,
                color: .white.opacity(opacity),
                centered: centered,
                frozen: false,
                resetToken: track.playbackKey
            )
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

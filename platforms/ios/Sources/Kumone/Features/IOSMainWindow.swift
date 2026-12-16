import SwiftUI
#if os(iOS)
import UIKit
#endif

#if os(iOS)
public struct IOSMainWindow: View {
    @StateObject private var player = PlayerService.shared
    @StateObject private var account = AccountStore.shared
    @StateObject private var settings = SettingsManager.shared
    @StateObject private var qqMusic = QQMusicSessionStore.shared
    @StateObject private var kugou = KugouSessionStore.shared
    @StateObject private var qishui = QishuiSessionStore.shared
    @StateObject private var feedback = FeedbackCenter.shared
    @AppStorage("moumusic.tabBarMinimize") private var tabBarMinimizes = true
    @AppStorage(AppAppearanceKeys.floatingEffects) private var floatingEffects = false
    @ObservedObject private var backgroundStore = BackgroundImageStore.shared
    /// 「我的」页沉浸背景明暗（与页面前景同源信号）：
    /// 迷你栏在 TabView 层不在页面环境子树内，靠它在
    /// 我的 tab + 沉浸开时同步翻转墨色（#125）。
    @ObservedObject private var profileBackdrop = ProfileBackdropLightState.shared
    @ObservedObject private var dynamicWallpaper = DynamicWallpaperStore.shared
    /// 本机收藏的歌单：iPad 侧栏也要和手机歌单页一样能直接进入。
    @ObservedObject private var favorites = FavoritesStore.shared
    @ObservedObject private var localPlaylists = LocalPlaylistStore.shared
    /// 当前平台（非网易云）的账号歌单，侧栏随平台切换。
    @State private var padPlatformPlaylists: [PadPlaylistItem] = []
    /// 播放页系统 zoom 形变命名空间：迷你栏封面为
    /// matchedTransitionSource，播放页以 fullScreenCover
    /// + navigationTransition(.zoom) 自封面缩放呈现。
    @Namespace private var playerTransitionNamespace
    private let playerTransitionID = "now-playing"
    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    /// The app's intended scheme, read on this ancestor so the search-active
    /// tab environment can't invert it (#31).
    private var resolvedColorScheme: ColorScheme {
        settings.appearance.colorScheme ?? systemColorScheme
    }

    @State private var selectedTab: IOSTab = .home
    /// iPad 双栏：右侧默认常驻唱片架，点左侧功能项才换成对应页面。
    @State private var padShelfActive = true
    /// 左侧功能栏折叠后完全隐藏，播放页占满整窗（可随时展开）。
    @AppStorage("moumusic.padSidebarCollapsed") private var padSidebarCollapsed = false
    /// 「搜索」是独立小球：选中即弹出全屏搜索，再退回上一个功能页
    @State private var showSearch = false
    @State private var lastPrimaryTab: IOSTab = .home
    @State private var homePath = NavigationPath()
    @State private var explorePath = NavigationPath()
    @State private var searchPath = NavigationPath()
    /// 搜索内点播武装：搜索 tab 内（含结果页与其详情页）
    /// 用户主动点播后置真，迷你栏才在搜索页出现；未武装
    /// 时搜索页底部只有系统搜索条。离开搜索 tab 即解除，
    /// 下次进搜索重新等点播武装（#117 搜索条口径）。
    @State private var searchPlaybackArmed = false
    @State private var playlistsPath = NavigationPath()
    @State private var profilePath = NavigationPath()
    @State private var settingsPath = NavigationPath()
    /// 设置改走底部浮出 sheet（MeloX 形态），不再切到设置 tab 页。
    @State private var showSettingsSheet = false
    /// 冷启动预热只跑一次（承接原启动协调器的 didStart 守卫）。
    @State private var didWarmUp = false

    public init() {}

    public var body: some View {
        presentationRoot
            .environmentObject(player)
            .environmentObject(account)
            .environmentObject(settings)
            .environmentObject(qqMusic)
            .environmentObject(kugou)
            .environmentObject(feedback)
            // MeloX 歌词体系的 @Observable 环境在 App 根注入一份（镜像
            // MeloX 在 App 根注入 AppSettings 的做法）：任何 sheet、
            // fullScreenCover、push 出的二级页都能读到，不再依赖各
            // 呈现点逐个补注入——漏一处就是 SwiftUI 环境缺失闪退。
            .environment(AppSettings.shared)
            .environment(player.meloPlayerStore)
            .environment(player.lyricsNotificationController)
            .environment(player.floatingLyricsController)
            .tint(Theme.accent)
            .overlay {
                if floatingEffects { FloatingEffectOverlay().allowsHitTesting(false) }
            }
            .preferredColorScheme(settings.appearance.colorScheme)
            .modifier(EchoCustomFontModifier())
            .animation(reduceMotion ? nil : AppAnimation.smooth, value: settings.appearance)
            // Login is exposed on a separate account page. It is metadata
            // synchronisation only; audio URLs still come exclusively from LX.
            .environment(\.openLogin, {
                padShelfActive = false
                selectedTab = .profile
                profilePath = NavigationPath()
                profilePath.append(Destination.accountSync)
            })
            .environment(\.openProfile, {
                padShelfActive = false
                selectedTab = .profile
                profilePath = NavigationPath()
            })
            .task {
                AppFontStore.shared
                AppDataBackupManager.shared.startAutomaticBackup()
                ListeningStatsStore.shared.attach(player)
                HighRefreshController.shared.apply()
                MetricKitDiagnostics.shared.start()
                warmUpAfterFirstFrame()
                Task { await CloudFavoriteStore.shared.refreshIfNeeded() }
                #if DEBUG
                await DebugHarness.runIfRequested()
                #endif
                // 冷启动自动续播由 PlayerService 在续播恢复
                // 落定后按唯一开关触发（#90 合并口径）：此处
                // 一次性检查与后台恢复竞态，恢复未落定时
                // currentTrack 仍为空、检查必然落空，故删除。
            }
            .onChange(of: selectedTab) { newTab in
                Haptics.tap()
                CrashCatcher.mark("选中 tab \(String(describing: selectedTab))")
                // 离开搜索 tab 解除点播武装：下次进搜索页
                // 底部先只有搜索条，点播后再出现迷你栏。
                if newTab != .search {
                    searchPlaybackArmed = false
                }
            }
            // 搜索内点播武装：用户主动点播（自动切歌不递增
            // token）且当前在搜索 tab 时武装，迷你栏随即在
            // 搜索页出现；其余 tab 不受武装影响、恒显示。
            .onChange(of: player.userPlayBeganToken) { _ in
                if selectedTab == .search {
                    searchPlaybackArmed = true
                }
            }
            .task(id: padPlaylistKey) {
                await loadPadPlatformPlaylists()
            }
            // MeloX floating lyrics: the PiP source layer lives at the app
            // root (96x32, hit-testing off); the controller's monitor task
            // keeps the floating window in sync, and a restoration request
            // (tapping the PiP window) reopens the player.
            .background(alignment: .topLeading) {
                FloatingLyricsPictureInPictureSource(controller: player.floatingLyricsController)
                    .frame(width: 96, height: 32)
                    .allowsHitTesting(false)
            }
            .task {
                await player.floatingLyricsController.monitor()
            }
            .onChange(of: player.floatingLyricsController.restorationRequestID) { _ in
                player.showNowPlaying = true
                player.floatingLyricsController.completeRestoration(success: true)
            }
            .onChange(of: player.pendingDestination) { destination in
                guard let destination else { return }
                padShelfActive = false
                push(destination)
                player.pendingDestination = nil
            }
            .onChange(of: scenePhase) { phase in
                if phase != .active {
                    player.savePlaybackProgress()
                    return
                }
                Task { @MainActor in
                    await account.refreshForOpen()
                    await MusicSessionRefreshCoordinator.shared.refreshIfNeeded()
                    await CloudFavoriteStore.shared.refreshIfNeeded()
                }
            }
            .sheet(isPresented: $showSettingsSheet) {
                SettingsSheetView()
            }
            .task { QualitySupport.normalizeSelection() }
            // 灵动岛播放进度环（#123）：挂主界面根层、四 tab
            // 之上；播放页全屏呈现时隐藏（播放页有自己的进度
            // 条），设置 sheet 与搜索全屏等模态由系统呈现层盖
            // 住根层 overlay、天然不出现。无当前歌曲或时长未知
            // （直播类）时整环隐藏，不编进度。overlay 排在
            // toast 之前：短时反馈条绘制在常驻环之上。
            .overlay(alignment: .top) {
                dynamicIslandRingOverlay
            }
            .overlay(alignment: .top) {
                if !player.showNowPlaying && !showSearch {
                    toastOverlay
                }
            }
            // The duration-based spring overload is iOS 17+. Use the
            // response/damping form so the iOS 16 deployment can compile and
            // retain the same toast motion.
            .animation(.spring(response: 0.3, dampingFraction: 0.8), value: feedback.current)
    }

    /// 冷启动预热：主界面首帧出现后在根视图的 task 里异步执行，
    /// 不再有闪屏门控，冷启动直接渲染主界面。原启动协调器的
    /// 初始化全部保留——播放器运行时（音频会话等）同步启动，
    /// 账号会话恢复、会话刷新、首页预加载、音源
    /// 检查与搜索默认词预热各自在独立的后台任务里跑，彼此
    /// 独立、失败互不影响，与原预加载任务一一对应。原协调器
    /// 的在线探活只服务于闪屏文案，随闪屏一并删除；服务器
    private func warmUpAfterFirstFrame() {
        guard !didWarmUp else { return }
        didWarmUp = true

        player.startRuntime()

        let account = self.account
        let settings = self.settings

        Task { @MainActor in
            await account.bootstrap()
        }

        Task { @MainActor in
            await MusicSessionRefreshCoordinator.shared.refreshIfNeeded()
        }

        Task { @MainActor in
            await HomeViewModel.shared.load(
                loggedIn: account.isLoggedIn,
                mode: settings.homeRecommendationMode,
                platform: settings.homeRecommendationPlatform,
                qishuiSessionRevision: 0
            )
        }

        Task { @MainActor in
            _ = await LXUserAPIService.shared.checkSelectedSource()
        }

        Task { @MainActor in
            _ = try? await NeteaseAPI.searchDefaultKeyword()
        }
    }

    @ViewBuilder
    private var presentationRoot: some View {
        if UIDevice.current.userInterfaceIdiom == .phone {
            phoneStyleRoot
        } else {
            padRoot
        }
    }

    /// 手机版式的根视图：底部功能栏 + 迷你播放器 + 全屏播放页。
    /// iPad 竖屏也用这一套，和手机保持一致。
    @ViewBuilder
    private var phoneStyleRoot: some View {
        zoomNowPlayingRoot
    }

    /// iPad：竖屏同手机；横屏才切到左侧功能栏 + 常驻播放页的双栏版式。
    @ViewBuilder
    private var padRoot: some View {
        GeometryReader { geo in
            if geo.size.height > geo.size.width {
                phoneStyleRoot
            } else if geo.size.width < 720 {
                // Slide Over / 窄分屏放不下两栏，退回单栏并在需要时全屏弹出播放页。
                // 与手机同走 zoom 呈现（#111）。
                zoomNowPlayingRoot
            } else {
                padSplitRoot
            }
        }
    }

    private var padSplitRoot: some View {
        HStack(spacing: padSidebarCollapsed ? 0 : 14) {
            if !padSidebarCollapsed {
                padSidebar
                    .frame(width: 232)
                    .transition(.move(edge: .leading).combined(with: .opacity))
            }

            padContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                // 收起功能栏后不再套圆角卡片，播放页真正铺满整窗。
                .background(padSidebarCollapsed ? Color.clear : PadSidebarPalette.panel,
                            in: RoundedRectangle(cornerRadius: padSidebarCollapsed ? 0 : 26,
                                                 style: .continuous))
                .clipShape(RoundedRectangle(cornerRadius: padSidebarCollapsed ? 0 : 26,
                                            style: .continuous))
        }
        .padding(.horizontal, padSidebarCollapsed ? 0 : 16)
        .padding(.vertical, padSidebarCollapsed ? 0 : 16)
        .ignoresSafeArea(.container, edges: padSidebarCollapsed ? .all : [])
        .background(PadSidebarPalette.window.ignoresSafeArea())
        // iPad 双栏下也监听 openSearch / openLibrary 通知
        // （原只挂在 tabInterface）；openSearch 会切到搜索页
        // 并收起唱片架，与侧栏搜索项一致。
        .background { openSearchRequest }
        .background { openLibraryRequest }
        .overlay(alignment: .topLeading) {
            if padSidebarCollapsed {
                padSidebarToggle
                    // 全屏时窗口忽略安全区，按钮要避开设在左上角的状态栏时间，
                    // 并抬高层级，避免唱片架的手势抢走点击。
                    .padding(.leading, 18)
                    .padding(.top, 26)
                    .zIndex(10)
            }
        }
        // iPad 不盖全屏播放页：任何「打开正在播放」都回到右侧常驻唱片架。
        .onChange(of: player.showNowPlaying) { show in
            guard show else { return }
            padShelfActive = true
            player.showNowPlaying = false
        }
        .animation(.easeInOut(duration: 0.28), value: padShelfActive)
        // 收起功能栏即进入全屏唱片区，宽度与版式一起做动画。
        .animation(padLayoutAnimation, value: padSidebarCollapsed)
        .fullScreenCover(isPresented: $showSearch) {
            searchPresentation(inline: false)
        }
    }

    @ViewBuilder
    private var padContent: some View {
        if padShelfActive {
            NowPlayingView(embedded: true,
                           fillsWindow: padSidebarCollapsed)
                .environmentObject(player)
                .environmentObject(account)
                .environmentObject(settings)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            selectedPage
        }
    }

    private func searchPresentation(inline: Bool) -> some View {
        tabStack(.search) {
            SearchView(query: "", onClose: inline ? closeSearch : nil,
                       showsCloseButton: !inline)
        }
        .overlay(alignment: .top) {
            toastOverlay
        }
        .animation(.spring(response: 0.3, dampingFraction: 0.8), value: feedback.current)
    }

    @ViewBuilder
    private var toastOverlay: some View {
        FeedbackBannerOverlay()
    }

    /// 灵动岛播放进度环（#123）：几何按安全区推导（见
    /// DynamicIslandRingLayout），环不拦截触摸；播放页呈现、
    /// 无当前歌曲、时长未知时不挂载。环内只观察 PlaybackClock，
    /// tick 不牵连整页重绘。
    @ViewBuilder
    private var dynamicIslandRingOverlay: some View {
        if player.currentTrack != nil, player.duration > 0, !player.showNowPlaying {
            // GeometryReader 不加 ignoresSafeArea：加了之后
            // safeAreaInsets 归零、灵动岛判定失效。改为读
            // insets 后用安全区相对坐标定位（环中心在安全区
            // 上方时 y 为负，SwiftUI 不裁剪、照常绘制）。
            GeometryReader { geo in
                dynamicIslandRing(geo: geo)
            }
            // 播放页 zoom 形变两端环淡入淡出，不硬切。
            .animation(.easeInOut(duration: 0.25), value: player.showNowPlaying)
        }
    }

    @ViewBuilder
    private func dynamicIslandRing(geo: GeometryProxy) -> some View {
        if let layout = DynamicIslandRingLayout.resolve(
            safeAreaTop: geo.safeAreaInsets.top,
            screenSize: CGSize(
                width: geo.size.width + geo.safeAreaInsets.leading + geo.safeAreaInsets.trailing,
                height: geo.size.height + geo.safeAreaInsets.top + geo.safeAreaInsets.bottom),
            pixelScale: UIScreen.main.scale,
            nativeWidth: UIScreen.main.nativeBounds.width,
            isPhone: UIDevice.current.userInterfaceIdiom == .phone) {
            DynamicIslandProgressRing(layout: layout,
                                      duration: player.duration)
                // 切歌换 identity：新歌进度从头画，不从上一首
                // 的进度倒扫回来。
                .id(player.currentTrack?.playbackKey)
                .transition(.opacity)
                .position(x: geo.size.width / 2,
                          y: layout.centerY - geo.safeAreaInsets.top)
        }
    }

    private var padLayoutAnimation: Animation {
        // 0.62s 的整页尺寸动画会让 Metal 唱片架连续几十帧重排，肉眼可见掉帧；
        // 缩短到 0.42s 并保持同一条缓动曲线，观感仍然连贯。
        .timingCurve(0.22, 0.8, 0.3, 1, duration: 0.42)
    }

    private var padHomePlatform: LXCatalogPlatform {
        settings.homeRecommendationMode == .netease ? .wy : settings.homeRecommendationPlatform
    }

    private var padAvatarURL: URL? {
        let avatar: String?
        switch padHomePlatform {
        case .wy: avatar = account.isLoggedIn ? account.profile?.avatarUrl : nil
        case .tx: avatar = qqMusic.isLoggedIn ? qqMusic.avatarURL : nil
        case .kg: avatar = kugou.isLoggedIn ? kugou.avatarURL : nil
        case .sd: avatar = qishui.isLoggedIn ? qishui.avatarURL : nil
        default: avatar = nil
        }
        return avatar?.resizedImageURL(160)
    }

    private var padAvatarPlaceholder: some View {
        Image(systemName: "person.fill")
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(PadSidebarPalette.primaryText.opacity(0.85))
            .frame(width: 30, height: 30)
            .background(PadSidebarPalette.circle, in: Circle())
    }

    private var padSidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                // 当前平台裸图标：不套圆底，primaryText 即
                // Color.primary，深浅随 App 内切换同步变化。
                PlatformGlyph(platform: padHomePlatform, size: 24)
                    .foregroundStyle(PadSidebarPalette.primaryText)
                    .frame(width: 32, height: 32)
                    .accessibilityLabel(padHomePlatform.displayName)

                Spacer(minLength: 0)

                Button {
                    Haptics.tap()
                    padShelfActive = false
                    selectedTab = .profile
                    profilePath = NavigationPath()
                } label: {
                    if let url = padAvatarURL {
                        CachedAsyncImage(url: url) {
                            padAvatarPlaceholder
                        }
                        .frame(width: 30, height: 30)
                        .clipShape(Circle())
                    } else {
                        padAvatarPlaceholder
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("我的")
            }
            .padding(.horizontal, 2)
            .frame(height: 52)
            .padding(.bottom, 12)

            padSidebarCard
        }
    }

    private var padSidebarCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("音乐")
                    .font(AppFont.font(size: 26, weight: .bold))
                    .foregroundStyle(PadSidebarPalette.primaryText)
                Spacer(minLength: 0)
                padSidebarToggle
            }
            .padding(.horizontal, 18)
            .padding(.top, 22)
            .padding(.bottom, 12)

            // 中间功能项与歌单可能超出屏幕高度，允许单独滚动。
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(barItems) { item in
                        padNavItem(title: item.title, icon: item.icon,
                                   active: !padShelfActive && selectedTab == item.tab) {
                            selectedTab = item.tab
                            padShelfActive = false
                        }
                    }

                    padNavItem(title: "搜索", icon: "magnifyingglass", active: showSearch) {
                        showSearch = true
                    }

                    Rectangle()
                        .fill(PadSidebarPalette.separator)
                        .frame(height: 0.5)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 12)

                    padSidebarSection("收藏") {
                        padSidebarLink(title: "我的收藏", icon: "heart.text.square",
                                       active: false) {
                            // 本地收藏并入资料库：切到资料库 tab
                            // 并通知其切到歌单分段，不再单独 push
                            // .collections。通知延一拍发，等资料库
                            // 页挂载订阅后再送达，首访不丢。
                            selectedTab = .playlists
                            padShelfActive = false
                            DispatchQueue.main.async {
                                NotificationCenter.default.post(
                                    name: .echoOpenLibrary,
                                    object: nil,
                                    userInfo: ["segment": "playlists"])
                            }
                        }
                        Text("\(favorites.tracks.count) 首歌曲 · \(favoritePlaylists.count) 个收藏歌单")
                            .font(AppFont.font(.caption2))
                            .foregroundStyle(PadSidebarPalette.secondaryText)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 22)
                            .padding(.bottom, 6)
                    }

                    padSidebarSection("歌单") {
                        padSidebarLink(title: "所有歌单", icon: "music.note.list",
                                       active: !padShelfActive && selectedTab == .playlists && playlistsPath.isEmpty) {
                            selectedTab = .playlists
                            padShelfActive = false
                            // Return from a previously opened detail instead of restoring
                            // that NavigationStack when the section root is selected again.
                            playlistsPath = NavigationPath()
                        }
                        padSidebarLink(title: "我喜欢的音乐", icon: "heart.fill",
                                       active: false) {
                            openPadPlaylist(PadPlaylistItem(id: "local-liked", name: "我喜欢的音乐",
                                                           destination: .likedSongs))
                        }
                        ForEach(localPlaylists.playlists) { playlist in
                            padSidebarLink(title: playlist.name, icon: "music.note",
                                           active: false) {
                                openPadPlaylist(PadPlaylistItem(id: playlist.id.uuidString, name: playlist.name,
                                                               destination: .localPlaylist(playlist.id)))
                            }
                        }
                        if sidebarPlaylists.isEmpty {
                            Text("暂无已同步歌单")
                                .font(AppFont.font(size: 12.5))
                                .foregroundStyle(PadSidebarPalette.secondaryText)
                                .padding(.horizontal, 22)
                                .padding(.vertical, 4)
                        } else {
                            ForEach(sidebarPlaylists) { playlist in
                                padSidebarLink(title: playlist.name, icon: "music.note",
                                               active: false) {
                                    openPadPlaylist(playlist)
                                }
                            }
                        }
                        if !favoritePlaylists.isEmpty {
                            Text("收藏的歌单")
                                .font(AppFont.font(size: 11, weight: .semibold))
                                .foregroundStyle(PadSidebarPalette.secondaryText)
                                .padding(.horizontal, 22)
                                .padding(.top, 10)
                                .padding(.bottom, 2)
                            ForEach(favoritePlaylists) { item in
                                padSidebarLink(title: item.name, icon: "bookmark",
                                               active: false) {
                                    openFavoritePlaylist(item)
                                }
                            }
                        }
                    }

                    padSidebarSection("播放列表") {
                        padSidebarLink(title: "最近播放", icon: "clock.arrow.circlepath",
                                       active: false) {
                            padShelfActive = false
                            selectedTab = .profile
                            profilePath = NavigationPath()
                            profilePath.append(Destination.recents)
                        }
                    }
                }
            }

            VStack(spacing: 6) {
                padNavItem(title: "设置", icon: "gearshape",
                           active: showSettingsSheet) {
                    showSettingsSheet = true
                }
                // iPad 分栏没有底部 dock，侧栏这条迷你播放器就是
                // 迷你条本体：有当前歌曲时常驻显示。
                if player.hasCurrentTrack {
                    // 侧栏宽 232，用系统原生迷你栏（封面+歌
                    // 名歌手+播放/下一首；侧栏不在 accessory
                    // 内、placement 为 nil，恒展开布局）。
                    // 双栏下播放页常驻右栏，点按即回到唱片
                    // 架；双栏不走 zoom 呈现，封面源登记
                    // 无害。
                    MiniPlayerBar(
                        artworkTransitionID: playerTransitionID,
                        artworkTransitionNamespace: playerTransitionNamespace,
                        onExpand: { padShelfActive = true }
                    )
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                }
            }
            .padding(.bottom, 12)
            .animation(.spring(response: 0.38, dampingFraction: 0.9),
                       value: player.hasCurrentTrack)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(PadSidebarPalette.panel,
                    in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
    }

    /// 歌单栏里最多展示的已同步歌单数，再多就去「所有歌单」看。
    private var sidebarPlaylists: [PadPlaylistItem] {
        if padHomePlatform == .wy {
            return (account.createdPlaylists + account.subscribedPlaylists).prefix(5).map {
                PadPlaylistItem(id: "wy-\($0.id)", name: $0.name, destination: .playlist($0.id))
            }
        }
        return padPlatformPlaylists.filter { $0.id.hasPrefix("\(padHomePlatform.rawValue)-") }
    }

    /// 切换平台时侧栏歌单也要跟着换，不能一直显示网易云的列表。
    private var padPlaylistKey: String {
        switch padHomePlatform {
        case .wy: return "wy-\(account.createdPlaylists.count)-\(account.subscribedPlaylists.count)"
        case .tx: return "tx-\(qqMusic.isLoggedIn)-\(qqMusic.sessionRevision)"
        case .kg: return "kg-\(kugou.isLoggedIn)-\(kugou.sessionRevision)"
        case .sd: return "sd-\(qishui.isLoggedIn)-\(qishui.sessionRevision)"
        default: return "none"
        }
    }

    private func loadPadPlatformPlaylists() async {
        switch padHomePlatform {
        case .tx:
            guard qqMusic.isLoggedIn, let cookie = qqMusic.cookie,
                  let lists = try? await QQMusicAPI.shared.userPlaylists(cookie: cookie) else {
                guard !Task.isCancelled else { return }
                padPlatformPlaylists = []
                return
            }
            guard !Task.isCancelled else { return }
            padPlatformPlaylists = lists.prefix(5).map {
                PadPlaylistItem(id: "tx-\($0.id)", name: $0.name,
                                destination: .lxPlaylist(source: .tx, id: $0.id))
            }
        case .kg:
            guard kugou.isLoggedIn,
                  let cookie = await kugou.cookieWithDevice(),
                  let lists = try? await KugouAPI.shared.userPlaylists(cookie: cookie) else {
                guard !Task.isCancelled else { return }
                padPlatformPlaylists = []
                return
            }
            guard !Task.isCancelled else { return }
            padPlatformPlaylists = lists.prefix(5).map {
                PadPlaylistItem(id: "kg-\($0.id)", name: $0.name,
                                destination: .lxPlaylist(source: .kg, id: $0.id))
            }
        case .sd:
            guard qishui.isLoggedIn, let credential = qishui.credential,
                  let lists = try? await QishuiCatalogService.myPlaylists(credential: credential) else {
                guard !Task.isCancelled else { return }
                padPlatformPlaylists = []
                return
            }
            guard !Task.isCancelled else { return }
            padPlatformPlaylists = lists.prefix(5).map {
                PadPlaylistItem(id: "sd-\($0.id)", name: $0.name,
                                destination: .lxPlaylist(source: .sd, id: $0.id))
            }
        default:
            guard !Task.isCancelled else { return }
            padPlatformPlaylists = []
        }
    }

    private func openPadPlaylist(_ item: PadPlaylistItem) {
        padShelfActive = false
        selectedTab = .playlists
        playlistsPath = NavigationPath()
        DispatchQueue.main.async {
            playlistsPath.append(item.destination)
        }
    }

    private struct PadPlaylistItem: Identifiable {
        let id: String
        let name: String
        let destination: Destination
    }

    /// 本机收藏的歌单，与手机歌单页的「收藏的歌单」是同一份数据。
    private var favoritePlaylists: [FavoriteCollection] {
        favorites.items.filter { $0.kind == .playlist }
    }

    private func favoritePlaylistDestination(_ item: FavoriteCollection) -> Destination? {
        let source = item.source.lowercased()
        if ["wy", "163", "netease", "neteasecloudmusic", "cloudmusic"].contains(source),
           let id = Int(item.providerID) {
            return .playlist(id)
        }
        switch source {
        case "kg", "kugou": return .lxPlaylist(source: .kg, id: item.providerID)
        case "tx", "qq", "qqmusic", "qq-music": return .lxPlaylist(source: .tx, id: item.providerID)
        case "sd", "soda", "qishui": return .lxPlaylist(source: .sd, id: item.providerID)
        default: return nil
        }
    }

    private func openFavoritePlaylist(_ item: FavoriteCollection) {
        guard let destination = favoritePlaylistDestination(item) else { return }
        padShelfActive = false
        selectedTab = .playlists
        playlistsPath = NavigationPath()
        DispatchQueue.main.async {
            playlistsPath.append(destination)
        }
    }

    private var padSidebarToggle: some View {
        Button {
            Haptics.tap()
            withAnimation(padLayoutAnimation) {
                padSidebarCollapsed.toggle()
            }
        } label: {
            Image(systemName: padSidebarCollapsed ? "chevron.right" : "chevron.left")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(PadSidebarPalette.handleIcon)
                .frame(width: 28, height: 28)
                .background(PadSidebarPalette.handle,
                            in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(.white.opacity(0.08), lineWidth: 1)
                        .allowsHitTesting(false)
                }
                .shadow(color: .black.opacity(0.45), radius: 9, y: 6)
                .frame(width: 52, height: 52)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(padSidebarCollapsed ? "展开功能栏" : "隐藏功能栏")
    }

    private func padSidebarSection<Content: View>(
        _ title: String,
        @ViewBuilder _ content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Text(title)
                    .font(AppFont.font(size: 12.5, weight: .semibold))
                    .foregroundStyle(PadSidebarPalette.secondaryText)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(PadSidebarPalette.secondaryText.opacity(0.7))
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 4)

            content()
        }
        .padding(.bottom, 10)
    }

    private func padNavItem(title: String, icon: String, active: Bool,
                            action: @escaping () -> Void) -> some View {
        Button {
            Haptics.tap()
            action()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 22)
                Text(title)
                    .font(AppFont.font(size: 15, weight: .semibold))
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .foregroundStyle(active ? PadSidebarPalette.accent
                                    : PadSidebarPalette.primaryText.opacity(0.78))
            .padding(.horizontal, 12)
            .frame(height: 40)
            .background {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(active ? PadSidebarPalette.accentFill : Color.clear)
            }
            .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 8)
        .accessibilityLabel(title)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private func padSidebarLink(title: String, icon: String, active: Bool,
                                action: @escaping () -> Void) -> some View {
        Button {
            Haptics.tap()
            action()
        } label: {
            HStack(spacing: 9) {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 18)
                Text(title)
                    .font(AppFont.font(size: 13.5))
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .foregroundStyle(active ? PadSidebarPalette.accent
                                    : PadSidebarPalette.primaryText.opacity(0.66))
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(active ? PadSidebarPalette.accentFill : Color.clear)
            }
            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 10)
        .accessibilityLabel(title)
    }

    @ViewBuilder
    private var zoomNowPlayingRoot: some View {
        // 展开/收回走 iOS 系统 zoom 呈现：迷你栏封面
        // 为 matchedTransitionSource，播放页以
        // fullScreenCover + navigationTransition(.zoom)
        // 自封面缩放长成全屏，.resizes 提供下滑跟手收
        // 回；背景透明让 zoom 形变透出下层页面。播放
        // 页真全屏、隐藏状态栏（#103 布局基准口径）。
        // iPad 双栏嵌入不经此呈现（常驻唱片架）。
        appContent
            .fullScreenCover(isPresented: $player.showNowPlaying) {
                nowPlayingPresentation()
                    .presentationBackground(.clear)
                    .presentationContentInteraction(.resizes)
                    .navigationTransition(
                        .zoom(
                            sourceID: playerTransitionID,
                            in: playerTransitionNamespace
                        )
                    )
                    .statusBarHidden(true)
            }
    }

    @ViewBuilder
    private var appContent: some View {
        // Keep every iOS form factor on the same source-only surface. The
        // old split view still contains the desktop/provider navigation and
        // would reintroduce those entry points on iPad.
        // The wallpaper is installed as each navigation stack's container
        // background (see `tabStack`), so it never takes part in hit testing or
        // layout and the pages scroll exactly as they do without a wallpaper.
        tabInterface
            .background(Color(uiColor: .systemBackground).ignoresSafeArea())
        .animation(AppAnimation.smooth, value: backgroundStore.image != nil)
    }

    @ViewBuilder
    private var wallpaperLayer: some View {
        if dynamicWallpaper.isEnabled, dynamicWallpaper.syncToApp {
            MoumusicDynamicWallpaperView(
                kind: dynamicWallpaper.kind,
                speed: dynamicWallpaper.speed,
                intensity: dynamicWallpaper.intensity
            )
            .overlay(Color.black.opacity(0.08).ignoresSafeArea())
        } else if backgroundStore.syncToApp, let image = backgroundStore.image(for: resolvedColorScheme) {
            MoumusicWallpaperView(
                image: image,
                blurRadius: backgroundStore.blurRadius,
                dimAmount: 0.16
            )
        } else {
            Color(uiColor: .systemBackground)
        }
    }

    private func nowPlayingPresentation() -> some View {
        IOSNowPlayingPresentation(
            isPresented: $player.showNowPlaying,
            mode: settings.nowPlayingMode,
            onGestureLog: { detail in
                logWindowBarEvent("播放页手势", detail: detail)
            }
        ) {
            ZStack {
                NowPlayingView()
                    .environmentObject(player)
                    .environmentObject(account)
                    .environmentObject(settings)

                // Playback failures used to be visible only from the main
                // window. Keep them visible above the song, lyrics, and
                // immersive now-playing pages as well.
                if feedback.current != nil {
                    FeedbackBannerOverlay()
                        .padding(.top, 4)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        .zIndex(1000)
                }
            }
            .animation(.spring(response: 0.28, dampingFraction: 0.86), value: feedback.current)
        }
    }

    @ViewBuilder
    private var tabInterface: some View {
        // 底栏走 iOS 26 系统原生 TabView（用户 2026-12-13 选定
        // 「原生·搜索球形变」）：搜索是独立搜索球，点开后底栏
        // 液态玻璃形变为底部搜索条；迷你播放器挂 tabViewBottomAccessory；
        // 下滚收缩由 tabBarMinimizeBehavior 接管。部署目标
        // iOS 26.0，这套 API 恒可用，不再保留自定义 dock。
        iOS26TabInterface
        .background { openSearchRequest }
        .background { openLibraryRequest }
    }

    /// TabView 选中绑定：重复点已选中的 tab 时回根（系统底栏
    /// 不保证替我们 pop）；切到非搜索 tab 时记下它，供搜索页
    /// 返回按钮与系统取消搜索后回到打开搜索前的页面。
    private var tabSelection: Binding<IOSTab> {
        Binding(
            get: { selectedTab },
            set: { newValue in
                if newValue == selectedTab {
                    popToRoot(newValue)
                } else {
                    if newValue != .search { lastPrimaryTab = newValue }
                    selectedTab = newValue
                }
            }
        )
    }

    /// 迷你栏/accessory 诊断：类别「迷你栏」，设置-诊断
    /// 日志可导出。状态串当前隔离域拼好，落盘只捕获
    /// String。
    private func logWindowBarEvent(_ message: String, detail: String? = nil) {
        let state = "showing=\(player.showNowPlaying) tab=\(String(describing: selectedTab))"
        let fullDetail = detail.map { "\($0) | \(state)" } ?? state
        Task { @MainActor in
            DiagnosticLogStore.shared.append(
                level: .info, category: "迷你栏",
                message: message, detail: fullDetail)
        }
    }

    /// 系统底栏 + 滚动收缩（设置里的「滚动时收起底栏」
    /// 开关控制）。迷你播放器挂 TabView 层的系统
    /// tabViewBottomAccessory：有当前歌曲才挂 accessory
    /// 修饰符。底栏与迷你栏在全部 tab 的任意深度页面
    /// 常驻显示（#117），唯一例外是搜索 tab：未在搜索
    /// 内点播武装前 accessory 不启用，搜索页底部只有
    /// 系统搜索条；武装后迷你栏出现。容器上不挂任何
    /// 显隐动画，落位帧由系统容器几何直接决定。
    @available(iOS 26.0, *)
    private var iOS26TabInterface: some View {
        tabViewWithMiniPlayer
    }

    /// 迷你栏 accessory 当前是否启用：非搜索 tab 恒启用；
    /// 搜索 tab 仅点播武装后启用。
    private var miniPlayerAccessoryEnabled: Bool {
        selectedTab != .search || searchPlaybackArmed
    }

    @available(iOS 26.0, *)
    @ViewBuilder
    private var tabViewWithMiniPlayer: some View {
        if player.hasCurrentTrack {
            if #available(iOS 26.1, *) {
                tabs
                    .tabViewBottomAccessory(
                        isEnabled: miniPlayerAccessoryEnabled
                    ) {
                        miniPlayerBar
                    }
            } else {
                tabs
                    .tabViewBottomAccessory {
                        if miniPlayerAccessoryEnabled {
                            miniPlayerBar
                        }
                    }
            }
        } else {
            tabs
        }
    }

    @available(iOS 26.0, *)
    private var tabs: some View {
        iOS26TabView
            .tabBarMinimizeBehavior(tabBarMinimizes ? .onScrollDown : .never)
    }

    /// 我的 tab + 沉浸背景开启时，迷你栏实际背景就是
    /// 当前曲封面：墨色与玻璃外观跟随封面明暗（与
    /// 我的页前景同一信号、同一阈值），亮封面翻深色
    /// 字、暗封面白字（#125）；其余情况保持 App 外观。
    private var profileBackdropActive: Bool {
        selectedTab == .profile && settings.profileImmersiveBackground
    }

    private var miniPlayerColorScheme: ColorScheme {
        profileBackdropActive
            ? (profileBackdrop.isLight ? .light : .dark)
            : resolvedColorScheme
    }

    private var miniPlayerInk: Color {
        profileBackdropActive
            ? (profileBackdrop.isLight ? .black : .white)
            : .primary
    }

    @ViewBuilder
    private var miniPlayerBar: some View {
        // 栏体为系统原生迷你栏（见
        // Features/Player/MiniPlayerBar.swift）。accessory
        // 在 TabView 子树内，会吃到 TabView 的底栏蓝
        // tint 与系统外观；迷你栏恢复品牌强调色与 App
        // 内外观，我的页沉浸时改随封面明暗（#125）。
        MiniPlayerBar(
            artworkTransitionID: playerTransitionID,
            artworkTransitionNamespace: playerTransitionNamespace,
            ink: miniPlayerInk
        ) {
            player.showNowPlaying = true
        }
        .environment(\.colorScheme, miniPlayerColorScheme)
        .tint(Theme.accent)
        .animation(.easeInOut(duration: 0.35), value: miniPlayerInk)
        .animation(.easeInOut(duration: 0.35), value: miniPlayerColorScheme)
    }

    @available(iOS 26.0, *)
    private var iOS26TabView: some View {
        TabView(selection: tabSelection) {
            Tab("推荐", systemImage: "house", value: .home) {
                tabStack(.home) {
                    HomeView()
                }
            }

            Tab("发现", systemImage: "dot.radiowaves.left.and.right", value: .explore) {
                tabStack(.explore) {
                    DiscoverView()
                }
            }

            // 资料库图标与 Apple Music 同款 SF Symbol：实心
            // 圆角方块 + 镂空八分音符 + 上方两条堆叠线，
            // 选中蓝、未选中灰由 tab tint 决定。
            Tab("资料库", systemImage: "music.note.square.stack.fill", value: .playlists) {
                tabStack(.playlists) {
                    LibraryView()
                }
            }

            Tab("我的", systemImage: "person.crop.circle", value: .profile) {
                tabStack(.profile) { MyProfileView() }
            }

            // 搜索球（系统搜索角色）：点开后平级进入搜索根
            // 页，底栏液态玻璃形变为底部搜索条并按系统行为
            // 弹键盘；搜索页返回走系统搜索取消/切 tab。
            Tab("搜索", systemImage: "magnifyingglass", value: .search, role: .search) {
                tabStack(.search) {
                    SearchView(query: "", onClose: closeSearch)
                }
            }
        }
        // 底栏选中色对齐 Apple Music 蓝；只作用于底栏，
        // 页面内 tint 在 tabStack 里恢复 Theme.accent，
        // 迷你播放器 accessory 在 miniPlayerBar 里同样恢复。
        .tint(.blue)
    }

    /// 搜索横条（独立视图）请求打开全站搜索的通知入口。
    private var openSearchRequest: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onReceive(NotificationCenter.default.publisher(for: .echoOpenSearch)) { _ in
                openSearch()
            }
    }

    /// 资料库入口（「我的」页小球 / iPad 侧栏本地收藏）请求
    /// 打开资料库 tab 的通知入口：切到资料库并收起唱片架；
    /// 分段选择由 LibraryView 读 userInfo["segment"] 处理。
    private var openLibraryRequest: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onReceive(NotificationCenter.default.publisher(for: .echoOpenLibrary)) { _ in
                selectedTab = .playlists
                padShelfActive = false
            }
    }

    private func openSearch() {
        if selectedTab != .search {
            lastPrimaryTab = selectedTab
        }
        padShelfActive = false
        // 选中搜索 tab：系统搜索球随之形变为底部搜索条。
        // 查询清空由 SearchView 监听同一通知完成。
        selectedTab = .search
    }

    private func closeSearch() {
        // 回到打开搜索前的主 tab，并把搜索栈清回根，下次打开
        // 搜索是干净的搜索页。
        let target = lastPrimaryTab
        withAnimation(.easeInOut(duration: 0.24)) {
            selectedTab = target
        }
        popToRoot(.search)
    }

    @ViewBuilder
    private var selectedPage: some View {
        switch selectedTab {
        case .home: homePage
        case .explore: explorePage
        case .search: tabStack(.search) { SearchView(query: "") }
        case .playlists: playlistsPage
        case .profile: profilePage
        case .settings: settingsPage
        }
    }

    @ViewBuilder
    private var homePage: some View {
        tabStack(.home) {
            HomeView()
        }
    }

    @ViewBuilder
    private var explorePage: some View {
        tabStack(.explore) {
            DiscoverView()
        }
    }

    @ViewBuilder
    private var playlistsPage: some View {
        tabStack(.playlists) {
            LibraryView()
        }
    }

    @ViewBuilder
    private var profilePage: some View {
        tabStack(.profile) { MyProfileView() }
    }

    @ViewBuilder
    private var settingsPage: some View {
        tabStack(.settings) { SettingsView() }
    }

    private func push(_ destination: Destination) {
        switch selectedTab {
        case .home: homePath.append(destination)
        case .explore: explorePath.append(destination)
        case .search: searchPath.append(destination)
        case .playlists: playlistsPath.append(destination)
        case .profile: profilePath.append(destination)
        case .settings: settingsPath.append(destination)
        }
    }

    private func popToRoot(_ tab: IOSTab) {
        switch tab {
        case .home: homePath = NavigationPath()
        case .explore: explorePath = NavigationPath()
        case .search: searchPath = NavigationPath()
        case .playlists: playlistsPath = NavigationPath()
        case .profile: profilePath = NavigationPath()
        case .settings: settingsPath = NavigationPath()
        }
    }

    @ViewBuilder
    private func tabStack<Content: View>(
        _ tab: IOSTab,
        // GeometryReader 的闭包是逃逸的，content 被它捕获，
        // 必须标 @escaping（与 NavigationStack 自己的 root
        // 参数同理）；不标会报 escaping closure captures
        // non-escaping parameter（#54 编译错误）。
        @ViewBuilder _ content: @escaping () -> Content
    ) -> some View {
        // 在导航栈外层量状态栏 inset 并注入栈内：详情页隐藏
        // 导航栏后，栈内安全区顶仍带着导航栏的 44pt（系统
        // TabView 迁移后实测），顶栏锚这个外层值才落在状态
        // 栏下方的正常行位。外层 GeometryReader 的安全区只含
        // 状态栏（与底栏的底部 inset），不含导航栏贡献。
        GeometryReader { proxy in
            NavigationStack(path: binding(for: tab)) {
                content()
                    .appDestinations()
                    .background(FullScreenPopGestureInstaller())
                    .containerBackground(for: .navigation) {
                        wallpaperLayer
                            .ignoresSafeArea()
                            .allowsHitTesting(false)
                    }
                    // 底栏选中色走系统蓝（TabView .tint(.blue)），
                    // 页面内控件（含 push 的详情页）恢复品牌
                    // 强调色，不被底栏蓝覆盖。
                    .tint(Theme.accent)
            }
            .environment(\.detailTopBarInset, proxy.safeAreaInsets.top)
        }
        // 导航栏背景走系统默认：顶部透明、滚动时系统毛玻璃，
        // 大标题折叠后的小标题由系统放在导航栏行，天然避开灵动岛。
        .modifier(SoftScrollEdgeModifier())
        // 底栏与迷你播放器在全部 tab 的任意深度页面常驻
        // 显示（#117）：不在栈根或 push 页上做任何 tabBar
        // 隐藏，系统底栏与 accessory 由 TabView 层统一呈现。
        .background(Color.clear)
    }

    private func binding(for tab: IOSTab) -> Binding<NavigationPath> {
        switch tab {
        case .home: return $homePath
        case .explore: return $explorePath
        case .search: return $searchPath
        case .playlists: return $playlistsPath
        case .profile: return $profilePath
        case .settings: return $settingsPath
        }
    }
}

enum IOSTab: Hashable {
    case home, explore, search, playlists, profile, settings
}

private enum PadSidebarPalette {
    static let window = Color(uiColor: .systemGroupedBackground)
    static let panel = Color(uiColor: .secondarySystemGroupedBackground)
    static var accent: Color { Theme.accent }
    static var accentFill: Color { Theme.accent.opacity(0.14) }
    static let primaryText = Color.primary
    static let secondaryText = Color.secondary
    static let circle = Color(uiColor: .tertiarySystemFill)
    static let handle = Color(uiColor: .secondarySystemBackground)
    static let handleIcon = Color.secondary
    static let separator = Color(uiColor: .separator)
}

/// iPad 侧栏功能项（手机底栏已换系统 TabView，tab 定义在
/// iOS26TabView 里；这里只服务 iPad 左侧功能栏）。
struct BarItem: Identifiable {
    let tab: IOSTab
    let title: String
    let icon: String
    var id: IOSTab { tab }
}

extension IOSMainWindow {
    static let tabItems: [BarItem] = [
        .init(tab: .home, title: "推荐", icon: "house"),
        .init(tab: .explore, title: "发现", icon: "dot.radiowaves.left.and.right"),
        .init(tab: .playlists, title: "资料库", icon: "music.note.square.stack.fill"),
        .init(tab: .profile, title: "我的", icon: "person.crop.circle"),
    ]

    private var barItems: [BarItem] {
        Self.tabItems
    }
}

extension Notification.Name {
    /// 底栏搜索横条 → 请求主窗口打开全站搜索。
    static let echoOpenSearch = Notification.Name("echo.openSearch")
}

/// Replaces the hard scroll-edge line with a soft blur that fades out.
private struct SoftScrollEdgeModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.scrollEdgeEffectStyle(.soft, for: .top)
        } else {
            content
        }
    }
}

#endif

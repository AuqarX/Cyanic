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
    @StateObject private var bilibili = BilibiliSessionStore.shared
    @StateObject private var qishui = QishuiSessionStore.shared
    @StateObject private var toasts = ToastCenter.shared
    @StateObject private var startup = IOSStartupCoordinator.shared
    @ObservedObject private var deviceReporter = DeviceReporter.shared
    @StateObject private var dockVisibility = BottomDockVisibilityStore.shared
    @StateObject private var workoutChrome = WorkoutChrome.shared
    @AppStorage("moumusic.tabBarMinimize") private var tabBarMinimizes = true
    @AppStorage(AppAppearanceKeys.floatingEffects) private var floatingEffects = false
    @ObservedObject private var backgroundStore = BackgroundImageStore.shared
    @ObservedObject private var dynamicWallpaper = DynamicWallpaperStore.shared
    /// 本机收藏的歌单：iPad 侧栏也要和手机歌单页一样能直接进入。
    @ObservedObject private var favorites = FavoritesStore.shared
    @ObservedObject private var localPlaylists = LocalPlaylistStore.shared
    /// 当前平台（非网易云）的账号歌单，侧栏随平台切换。
    @State private var padPlatformPlaylists: [PadPlaylistItem] = []
    @Namespace private var nowPlayingTransition
    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    /// The app's intended scheme, read on this ancestor so the search-active
    /// tab environment can't invert it (#31).
    private var resolvedColorScheme: ColorScheme {
        settings.appearance.colorScheme ?? systemColorScheme
    }

    @State private var selectedTab: IOSTab = .home
    /// 搜索 tab 自绘底部搜索条的文本与焦点（状态归主窗口
    /// 持有，搜索页镜像读写）。系统 searchable 已移除：
    /// 底部形变与激活聚焦在系统呈现里是同一过程、无法
    /// 组合出「形变但不弹键盘」，改自绘条后形变与键盘
    /// 时机全由搜索页掌控。
    @State private var searchQuery = ""
    @FocusState private var searchFocused: Bool
    /// 进入搜索 tab 的代次：每次切入递增，驱动搜索页自绘
    /// 条入场形变；延迟清栈以它做守卫，快速进出时旧代次
    /// 的收尾不误伤新一轮。
    @State private var searchEntryGeneration = 0
    /// iPad 双栏：右侧默认常驻唱片架，点左侧功能项才换成对应页面。
    @State private var padShelfActive = true
    /// 左侧功能栏折叠后完全隐藏，播放页占满整窗（可随时展开）。
    @AppStorage("moumusic.padSidebarCollapsed") private var padSidebarCollapsed = false
    @AppStorage("moumusic.home.bilibiliActive") private var bilibiliActive = false
    @AppStorage("moumusic.home.bilibiliSurface") private var bilibiliSurface = "videos"
    /// 「搜索」是独立小球：选中即弹出全屏搜索，再退回上一个功能页
    @State private var showSearch = false
    @State private var lastPrimaryTab: IOSTab = .home
    @State private var homePath = NavigationPath()
    @State private var explorePath = NavigationPath()
    @State private var searchPath = NavigationPath()
    @State private var playlistsPath = NavigationPath()
    @State private var profilePath = NavigationPath()
    @State private var settingsPath = NavigationPath()
    /// 设置改走底部浮出 sheet（MeloX 形态），不再切到设置 tab 页。
    @State private var showSettingsSheet = false

    public init() {}

    public var body: some View {
        presentationRoot
            .environmentObject(player)
            .environmentObject(account)
            .environmentObject(settings)
            .environmentObject(qqMusic)
            .environmentObject(kugou)
            .environmentObject(bilibili)
            .environmentObject(toasts)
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
                // 整栈替换：原详情链已不存在（legacy 链接的进入
                // 深度可能为 0，栈深观察清不掉，直接清）。
                dockVisibility.clearPlaylistChain(for: .profile)
            })
            .environment(\.openProfile, {
                padShelfActive = false
                selectedTab = .profile
                profilePath = NavigationPath()
                dockVisibility.clearPlaylistChain(for: .profile)
            })
            .task {
                AppFontStore.shared
                AppDataBackupManager.shared.startAutomaticBackup()
                ListeningStatsStore.shared.attach(player)
                HighRefreshController.shared.apply()
                MetricKitDiagnostics.shared.start()
                DeviceReporter.shared.start()
                await RemoteControlStore.shared.refreshIfNeeded()
                await startup.start(
                    player: player,
                    account: account,
                    settings: settings
                )
                Task { await CloudFavoriteStore.shared.refreshIfNeeded() }
                #if DEBUG
                await DebugHarness.runIfRequested()
                #endif
                if UserDefaults.standard.bool(forKey: "moumusic.autoPlayLast"), player.currentTrack != nil, !player.isPlaying {
                    player.togglePlayPause()
                }

            }
            .onChange(of: selectedTab) { newTab in
                Haptics.tap()
                CrashCatcher.mark("选中 tab \(String(describing: selectedTab))")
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
            // 歌单详情链：详情页 onAppear 递增 token 时捕获当前
            // tab 与栈深（此时 path 已包含详情页；legacy 链接
            // 不改 path，捕获到的就是它所在的层级深度）。
            .onChange(of: dockVisibility.playlistEntryToken) { _ in
                dockVisibility.activatePlaylistChain(
                    tab: selectedTab,
                    depth: pathCount(for: selectedTab)
                )
            }
            // 详情页消失：栈深仍高于进入深度说明被 value 下级页
            // 盖住，保持隐藏；栈深不高于进入深度说明已退出链
            // （legacy 链接 pop 不改 path，靠这里清除）。延迟到
            // 转场结束后判定：取消侧滑返回时详情页会重新出现
            // （entry token 变化），那时不清除，避免底栏闪一下。
            // value pop 已由下面的栈深观察即时清除，不受延迟影响。
            .onChange(of: dockVisibility.playlistExitToken) { _ in
                let tabAtExit = selectedTab
                let entryTokenAtExit = dockVisibility.playlistEntryToken
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    guard dockVisibility.playlistEntryToken == entryTokenAtExit else { return }
                    if let entryDepth = dockVisibility.playlistChainDepth(for: tabAtExit),
                       pathCount(for: tabAtExit) <= entryDepth {
                        dockVisibility.clearPlaylistChain(for: tabAtExit)
                    }
                }
            }
            // 任一 tab 栈深退到进入深度以下即退出该 tab 的详情
            // 链（popToRoot 把 path 置空也走这里）；逐 tab 判断，
            // 后台 tab 的栈变化不影响当前 tab。
            .onChange(of: pathCounts) { counts in
                for (tab, count) in zip(Self.allTabs, counts) {
                    if let entryDepth = dockVisibility.playlistChainDepth(for: tab),
                       count < entryDepth {
                        dockVisibility.clearPlaylistChain(for: tab)
                    }
                }
            }
            .onChange(of: bilibiliActive) { active in
                guard active, settings.bilibiliMode != .disabled else { return }
                if selectedTab == .explore || selectedTab == .playlists {
                    bilibiliSurface = "videos"
                    selectedTab = .home
                }
            }
            .onChange(of: bilibiliSurface) { value in
                guard bilibiliActive, settings.bilibiliMode != .disabled else { return }
                switch value {
                case "live": selectedTab = .explore
                case "dynamic": selectedTab = .playlists
                default: selectedTab = .home
                }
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
            .onOpenURL { url in
                guard url.scheme?.lowercased() == "moumusic" else { return }
                let host = url.host?.lowercased() ?? ""
                EchoWidgetCommands.handle(url)
                if host != "toggle" {
                    player.showNowPlaying = true
                }
            }
            .alert("当前设备已被禁止使用 Echo Music。", isPresented: .constant(deviceReporter.isBlocked)) {
                Button("退出应用", role: .destructive) { exit(0) }
            } message: {
                Text("如有疑问请通过反馈联系开发者。")
            }
            .sheet(isPresented: $showSettingsSheet) {
                SettingsSheetView()
            }
            .task { QualitySupport.normalizeSelection() }
            .overlay(alignment: .top) {
                if !player.showNowPlaying && !showSearch {
                    toastOverlay
                }
            }
            // The duration-based spring overload is iOS 17+. Use the
            // response/damping form so the iOS 16 deployment can compile and
            // retain the same toast motion.
            .animation(.spring(response: 0.3, dampingFraction: 0.8), value: toasts.current)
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
        if #available(iOS 18.0, *) {
            zoomNowPlayingRoot
        } else {
            legacyPresentationRoot
        }
    }

    /// iPad：竖屏同手机；横屏才切到左侧功能栏 + 常驻播放页的双栏版式。
    @ViewBuilder
    private var padRoot: some View {
        GeometryReader { geo in
            if geo.size.height > geo.size.width {
                phoneStyleRoot
            } else if geo.size.width < 720 {
                // Slide Over / 窄分屏放不下两栏，退回单栏并在需要时全屏弹出播放页。
                appContent
                    .fullScreenCover(isPresented: $player.showNowPlaying) {
                        systemNowPlayingPresentation
                    }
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
        // iPad 双栏下推荐/发现页的搜索入口条也走 openSearch
        // 通知（监听原只挂在 tabInterface）；openSearch 会
        // 切到搜索页并收起唱片架，与侧栏搜索项一致。
        .background { openSearchRequest }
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
            SearchView(query: "", onClose: inline ? closeSearch : nil, fieldMode: .drawer)
        }
        .overlay(alignment: .top) {
            toastOverlay
        }
        .animation(.spring(response: 0.3, dampingFraction: 0.8), value: toasts.current)
    }

    @ViewBuilder
    private var toastOverlay: some View {
        if let toast = toasts.current {
            ToastView(toast: toast)
                .transition(.move(edge: .top).combined(with: .opacity))
                .padding(.top, 8)
                .padding(.horizontal, 56)
                .allowsHitTesting(false)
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
        if bilibiliChrome {
            avatar = bilibili.isLoggedIn ? bilibili.avatarURL : nil
        } else {
            switch padHomePlatform {
            case .wy: avatar = account.isLoggedIn ? account.profile?.avatarUrl : nil
            case .tx: avatar = qqMusic.isLoggedIn ? qqMusic.avatarURL : nil
            case .kg: avatar = kugou.isLoggedIn ? kugou.avatarURL : nil
            case .sd: avatar = qishui.isLoggedIn ? qishui.avatarURL : nil
            default: avatar = nil
            }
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
                Group {
                    if bilibiliChrome {
                        BrandIconView(name: "BrandBilibili", contentMode: .fill)
                    } else {
                        PlatformGlyph(platform: padHomePlatform, contentMode: .fill)
                    }
                }
                .frame(width: 32, height: 32)
                .clipShape(Circle())
                .accessibilityLabel(bilibiliChrome ? "哔哩哔哩" : padHomePlatform.displayName)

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
                    .font(.system(size: 26, weight: .bold))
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

                    padSidebarSection("本地收藏") {
                        padSidebarLink(title: "本地收藏", icon: "heart.text.square",
                                       active: false) {
                            openPadPlaylist(PadPlaylistItem(id: "local-favorites", name: "本地收藏",
                                                           destination: .collections))
                        }
                        Text("\(favorites.tracks.count) 首歌曲 · \(favoritePlaylists.count) 个收藏歌单")
                            .font(.caption2)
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
                                .font(.system(size: 12.5))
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
                                .font(.system(size: 11, weight: .semibold))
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
                            dockVisibility.clearPlaylistChain(for: .profile)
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
                // 迷你条本体：歌单详情链/设置隐藏期间同样收起。
                if player.hasCurrentTrack && !dockVisibility.dockHidden(for: selectedTab) {
                    IOSMiniPlayerBar(presentation: .collapsed)
                        .padding(.horizontal, 8)
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                }
            }
            .padding(.bottom, 12)
            .animation(.spring(response: 0.38, dampingFraction: 0.9),
                       value: dockVisibility.dockHidden(for: selectedTab))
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
        case "kw", "kuwo": return .lxPlaylist(source: .kw, id: item.providerID)
        case "kg", "kugou": return .lxPlaylist(source: .kg, id: item.providerID)
        case "tx", "qq", "qqmusic", "qq-music": return .lxPlaylist(source: .tx, id: item.providerID)
        case "mg", "migu": return .lxPlaylist(source: .mg, id: item.providerID)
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

    private func openPlaylist(_ id: Int) {
        padShelfActive = false
        selectedTab = .playlists
        // 切 tab 的同一帧里 NavigationStack 还在重建，立刻 append 会被吞掉，
        // 等下一帧栈就位后再推入歌单页，点击才能马上切过去。
        playlistsPath = NavigationPath()
        DispatchQueue.main.async {
            playlistsPath.append(Destination.playlist(id))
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
                    .font(.system(size: 12.5, weight: .semibold))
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
                    .font(.system(size: 15, weight: .semibold))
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
                    .font(.system(size: 13.5))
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

    @available(iOS 18.0, *)
    @ViewBuilder
    private var zoomNowPlayingRoot: some View {
        // 手机走系统 sheet：原生下滑收回（detent 拖拽物理）+
        // presentationContentInteraction(.scrolls) 的歌词滚动
        // 协调 + 内嵌 NavigationStack 的原生左边缘返回，zoom
        // 转场与迷你播放器配对（打开/收回同一路径）。sheet
        // 根页本身没有系统边缘收回（边缘返回只存在于导航栈
        // push 形态），故 sheet 内嵌一层栈：播放页为栈内
        // push 页，边缘滑动走系统 interactive pop，pop 完
        // 再关 sheet（根页透明，关 sheet 不可见）。
        // iPad 竖屏保持 fullScreenCover：regular 宽度下 sheet
        // 是居中卡片、不是全屏，换 sheet 会让 iPad 播放页缩
        // 成卡片；双栏嵌入形态不经此呈现。
        if UIDevice.current.userInterfaceIdiom == .phone {
            appContent
                .sheet(isPresented: $player.showNowPlaying) {
                    phoneNowPlayingSheet
                }
        } else {
            appContent
                .fullScreenCover(isPresented: $player.showNowPlaying) {
                    systemNowPlayingPresentation
                        .navigationTransition(
                            .zoom(
                                sourceID: NowPlayingTransitionID.surface,
                                in: nowPlayingTransition
                            )
                        )
                }
        }
    }

    /// 手机播放页 sheet：单 .large detent（横屏系统自动适配
    /// 全屏、detent 不生效）；原生拖动条；歌词滚动优先、滚
    /// 到顶继续下拉才收回（.scrolls 协调，拖动条恒可收回）。
    @available(iOS 18.0, *)
    private var phoneNowPlayingSheet: some View {
        NowPlayingSheetRoot(isPresented: $player.showNowPlaying) {
            systemNowPlayingPresentation
        }
        .navigationTransition(
            .zoom(
                sourceID: NowPlayingTransitionID.surface,
                in: nowPlayingTransition
            )
        )
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .presentationContentInteraction(.scrolls)
    }

    @ViewBuilder
    private var systemNowPlayingPresentation: some View {
        if #available(iOS 16.4, *) {
            nowPlayingPresentation(
                usesSystemInteractiveDismissal: true,
                dismissAnimation: nil
            )
            .presentationBackground(.clear)
        } else {
            nowPlayingPresentation(
                usesSystemInteractiveDismissal: true,
                dismissAnimation: nil
            )
        }
    }

    private var legacyPresentationRoot: some View {
        ZStack {
            appContent

            if player.showNowPlaying {
                // Present full-screen with a bottom slide-up. A previous version
                // used `matchedGeometryEffect(.frame, isSource: false)` here to
                // zoom out of the mini player, but that copies the *source*
                // (mini-bar) frame onto this view — shrinking the whole
                // now-playing page to bar size, so on iOS 16/17 nothing
                // full-screen appeared (#28). The slide-up matches the
                // pull-down-to-dismiss gesture; iOS 18+ still gets the zoom.
                nowPlayingPresentation(
                    usesSystemInteractiveDismissal: false,
                    dismissAnimation: NowPlayingPresentationMetrics.presentationAnimation
                )
                .transition(.move(edge: .bottom))
                .zIndex(1)
            }
        }
        .animation(NowPlayingPresentationMetrics.presentationAnimation, value: player.showNowPlaying)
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

    private func nowPlayingPresentation(
        usesSystemInteractiveDismissal: Bool,
        dismissAnimation: Animation?
    ) -> some View {
        IOSNowPlayingPresentation(
            isPresented: $player.showNowPlaying,
            mode: settings.nowPlayingMode,
            usesSystemInteractiveDismissal: usesSystemInteractiveDismissal,
            dismissAnimation: dismissAnimation
        ) {
            ZStack {
                NowPlayingView()
                    .environmentObject(player)
                    .environmentObject(account)
                    .environmentObject(settings)

                // Playback failures used to be visible only from the main
                // window. Keep them visible above the song, lyrics, and
                // immersive now-playing pages as well.
                if let toast = toasts.current {
                    PlaybackToastOverlay(toast: toast)
                        .padding(.horizontal, 16)
                        .padding(.top, 12)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        .zIndex(1000)
                        .allowsHitTesting(false)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(.spring(response: 0.28, dampingFraction: 0.86), value: toasts.current)
        }
    }

    @ViewBuilder
    private var tabInterface: some View {
        // 底栏走 iOS 26 系统原生 TabView：搜索是独立搜索球，
        // 点开后系统底栏隐藏、搜索页自绘玻璃条形变入场；
        // 迷你播放器挂 tabViewBottomAccessory；
        // 下滚收缩由 tabBarMinimizeBehavior 接管。部署目标
        // iOS 26.0，这套 API 恒可用，不再保留自定义 dock。
        iOS26TabInterface
        .background { openSearchRequest }
    }

    /// TabView 选中绑定：重复点已选中的 tab 时回根（系统底栏
    /// 不保证替我们 pop）；切到非搜索 tab 时记下它，供搜索页
    /// 返回按钮回到打开搜索前的页面。
    private var tabSelection: Binding<IOSTab> {
        Binding(
            get: { selectedTab },
            set: { newValue in
                if newValue == selectedTab {
                    // 搜索 tab 同值重选（详情态点搜索球）不回
                    // 根：保留当前搜索栈，清栈会砸在形变中间帧。
                    if newValue != .search { popToRoot(newValue) }
                } else {
                    if newValue != .search { lastPrimaryTab = newValue }
                    // 切入搜索 tab：代次递增触发自绘条入场形变
                    // （右下小球胀开成底部搜索条）；不聚焦、
                    // 键盘不弹，用户点搜索条才聚焦。同值重选
                    // .search 不走这里，不重复形变。
                    if newValue == .search { searchEntryGeneration += 1 }
                    selectedTab = newValue
                }
            }
        )
    }

    /// 迷你播放器 accessory 是否显示：无当前歌曲、锻炼模式、
    /// 设置/歌单详情链隐藏期间不出现；搜索呈现期间（搜索
    /// tab 且停在搜索根页：自绘搜索条展开、键盘弹起或收起都算）
    /// 也不出现，底部只留自绘搜索条贴在键盘上方；从搜索
    /// push 进详情页后恢复（歌单详情链仍按自己的规则隐藏）。
    /// accessory 只有 TabView 层一份，门控按当前选中 tab 算。
    private var miniPlayerAccessoryActive: Bool {
        player.hasCurrentTrack
            && !workoutChrome.active
            && !dockVisibility.dockHidden(for: selectedTab)
            && !(selectedTab == .search && searchPath.isEmpty)
    }

    /// 系统底栏 + 滚动收缩（设置里的「滚动时收起底栏」开关控制）。
    /// 迷你播放器挂 TabView 层的 tabViewBottomAccessory：官方
    /// 文档的挂法就是链在 TabView 本身上，挂进各 tab 内容里
    /// 系统不认、真机完全不显示（#52 实测）。
    @available(iOS 26.0, *)
    private var iOS26TabInterface: some View {
        iOS26TabView
            // 搜索不再挂 TabView 层系统 searchable：系统呈现
            // 里底栏形变与激活聚焦是同一过程，「形变但不弹
            // 键盘」无法组合，焦点辞退与系统聚焦竞态、真机
            // 失效且打断形变（#56 实证）。搜索 tab 改自绘
            // 底部玻璃搜索条（SearchView .tabBar 形态），
            // 系统底栏在搜索根页隐藏（tabStack 接力），入场
            // 形变、键盘时机、取消行为全由自绘条掌控；其余
            // tab 顶部也不再有系统搜索框。
            .tabBarMinimizeBehavior(tabBarMinimizes ? .onScrollDown : .never)
            .modifier(MiniPlayerAccessoryGate(
                isActive: miniPlayerAccessoryActive,
                transitionNamespace: nowPlayingTransition,
                colorScheme: resolvedColorScheme
            ))
            .animation(Animation.spring(response: 0.38, dampingFraction: 0.9),
                       value: miniPlayerAccessoryActive)
            .animation(AppAnimation.standard, value: player.hasCurrentTrack)
            // 搜索结果 push 进详情时主动收键盘，底栏与迷你
            // 播放器的恢复衔接不打架。
            .onChange(of: searchPath.count) { count in
                if count > 0 { searchFocused = false }
            }
    }

    @available(iOS 26.0, *)
    private var iOS26TabView: some View {
        TabView(selection: tabSelection) {
            Tab(bilibiliChrome ? "视频" : "推荐", systemImage: bilibiliChrome ? "play.rectangle" : "house", value: .home) {
                tabStack(.home) {
                    if bilibiliChrome {
                        BilibiliContentView(locked: .videos, showsPlatformSwitcher: true)
                    } else {
                        HomeView()
                    }
                }
            }

            Tab(bilibiliChrome ? "直播" : "发现", systemImage: bilibiliChrome ? "dot.radiowaves.left.and.right" : "safari", value: .explore) {
                tabStack(.explore) {
                    if bilibiliChrome {
                        BilibiliContentView(locked: .live, showsPlatformSwitcher: true)
                    } else {
                        DiscoverView()
                    }
                }
            }

            Tab(bilibiliChrome ? "动态" : "歌单", systemImage: bilibiliChrome ? "bolt.horizontal.circle" : "music.note.list", value: .playlists) {
                tabStack(.playlists) {
                    if bilibiliChrome {
                        BilibiliContentView(locked: .dynamic, showsPlatformSwitcher: true)
                    } else {
                        LocalPlaylistsView()
                    }
                }
            }

            Tab("我的", systemImage: "person.crop.circle", value: .profile) {
                tabStack(.profile) { MyProfileView() }
            }

            // 搜索球（系统搜索角色，只取其独立小球外观）：点
            // 开切到搜索 tab，系统底栏隐藏，搜索页自绘底部
            // 玻璃搜索条从右下小球胀开形变入场，不自动弹键
            // 盘，点搜索条才聚焦；左上角返回先缩回小球再走
            // closeSearch 回到打开搜索前的 tab。
            Tab("搜索", systemImage: "magnifyingglass", value: .search, role: .search) {
                tabStack(.search) {
                    SearchView(query: "", onClose: closeSearch, fieldMode: .tabBar,
                               externalText: $searchQuery,
                               externalFocused: $searchFocused,
                               entryGeneration: searchEntryGeneration,
                               isAtRoot: searchPath.isEmpty)
                }
            }
        }
    }

    /// 搜索横条（独立视图）请求打开全站搜索的通知入口。
    private var openSearchRequest: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onReceive(NotificationCenter.default.publisher(for: .echoOpenSearch)) { _ in
                openSearch()
            }
    }

    private func openSearch() {
        // 先清查询与搜索栈（此时搜索页不可见，无闪烁），再
        // 切 tab 并递增代次触发自绘条入场形变；不聚焦，键
        // 盘只在用户点搜索条时弹起。
        searchQuery = ""
        SearchDockStore.shared.query = ""
        popToRoot(.search)
        if selectedTab != .search { lastPrimaryTab = selectedTab }
        padShelfActive = false
        searchEntryGeneration += 1
        selectedTab = .search
    }

    private func closeSearch() {
        // 搜索页已把自绘条缩回小球（约 0.3s）才回调到这
        // 里；切回打开搜索前的主 tab。清栈延后到切 tab 动
        // 画结束，避免搜索页还可见时内容闪空，并带代次守
        // 卫：期间若重新进入搜索（代次已递增），旧收尾直
        // 接放弃，不清新一轮的栈。自绘模式没有系统搜索呈
        // 现，不再有呈现结束的切回接力。
        searchFocused = false
        selectedTab = lastPrimaryTab
        let generation = searchEntryGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
            guard generation == searchEntryGeneration else { return }
            popToRoot(.search)
        }
    }

    @ViewBuilder
    private var selectedPage: some View {
        switch selectedTab {
        case .home: homePage
        case .explore: explorePage
        case .search: tabStack(.search) { SearchView(query: "", fieldMode: .drawer) }
        case .playlists: playlistsPage
        case .profile: profilePage
        case .settings: settingsPage
        }
    }

    @ViewBuilder
    private var homePage: some View {
        tabStack(.home) {
            if bilibiliChrome {
                BilibiliContentView(locked: .videos, showsPlatformSwitcher: true)
            } else {
                HomeView()
            }
        }
    }

    @ViewBuilder
    private var explorePage: some View {
        tabStack(.explore) {
            if bilibiliChrome {
                BilibiliContentView(locked: .live, showsPlatformSwitcher: true)
            } else {
                DiscoverView()
            }
        }
    }

    @ViewBuilder
    private var playlistsPage: some View {
        tabStack(.playlists) {
            if bilibiliChrome {
                BilibiliContentView(locked: .dynamic, showsPlatformSwitcher: true)
            } else {
                LocalPlaylistsView()
            }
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

    /// 全部 tab（顺序与 `pathCounts` 一一对应）。
    private static let allTabs: [IOSTab] = [
        .home, .explore, .search, .playlists, .profile, .settings,
    ]

    private func pathCount(for tab: IOSTab) -> Int {
        switch tab {
        case .home: return homePath.count
        case .explore: return explorePath.count
        case .search: return searchPath.count
        case .playlists: return playlistsPath.count
        case .profile: return profilePath.count
        case .settings: return settingsPath.count
        }
    }

    /// 六个 tab 当前栈深快照，供 onChange 观察退栈（NavigationPath
    /// 内容不可读，只能看 count）。
    private var pathCounts: [Int] {
        Self.allTabs.map { pathCount(for: $0) }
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
        // 回根即退出该 tab 的歌单详情链（legacy 链接的进入深度
        // 可能为 0，单靠栈深观察清不掉，这里直接清）。
        dockVisibility.clearPlaylistChain(for: tab)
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
            }
            .environment(\.detailTopBarInset, proxy.safeAreaInsets.top)
        }
        // 导航栏背景走系统默认：顶部透明、滚动时系统毛玻璃，
        // 大标题折叠后的小标题由系统放在导航栏行，天然避开灵动岛。
        .modifier(SoftScrollEdgeModifier())
        // 设置页 / 歌单详情链期间整组隐藏系统底栏（accessory
        // 迷你播放器随底栏一起隐藏，且 accessory 内容另有
        // isActive 门控兜底）；push 的下级页由 appDestinations
        // 里的同名修饰符接力，保证整条链都不露底栏。搜索
        // tab 根页同样隐藏系统底栏：底部只留自绘搜索条，
        // 离开搜索走左上返回；push 进详情后栈非空、底栏
        // 恢复（echoDockHidden 不含此条件，下级页接力不
        // 会误藏）。
        .toolbar(dockVisibility.dockHidden(for: tab) || workoutChrome.active
                 || (tab == .search && searchPath.isEmpty)
                 ? .hidden : .automatic,
                 for: .tabBar)
        .background(Color.clear)
        // 把该 tab 的底栏隐藏状态注入栈内页面（含 push 的详情页）：
        // appDestinations 据此给下级页接力隐藏系统底栏。主窗口
        // 观察 dockVisibility，状态变化时这里重算、环境随之更新。
        .environment(\.echoDockHidden,
                     dockVisibility.dockHidden(for: tab) || workoutChrome.active)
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
        .init(tab: .explore, title: "发现", icon: "safari"),
        .init(tab: .playlists, title: "歌单", icon: "music.note.list"),
        .init(tab: .profile, title: "我的", icon: "person.crop.circle"),
    ]

    private var bilibiliChrome: Bool { bilibiliActive && settings.bilibiliMode != .disabled }

    private var barItems: [BarItem] {
        guard bilibiliChrome else { return Self.tabItems }
        return [
            .init(tab: .home, title: "视频", icon: "play.rectangle"),
            .init(tab: .explore, title: "直播", icon: "dot.radiowaves.left.and.right"),
            .init(tab: .playlists, title: "动态", icon: "bolt.horizontal.circle"),
            .init(tab: .profile, title: "我的", icon: "person.crop.circle"),
        ]
    }
}

private enum NowPlayingTransitionID {
    static let surface = "now-playing-surface"
}

/// 设置页是否在前台：进设置页整组底栏隐藏，退出恢复。设置页是
/// 从「我的」push 进去的（selectedTab 不变），所以由设置页出现/
/// 我的页回到根部来置位复位；设置的子页面不复位，整个设置栈
/// 都隐藏。主窗口再按 selectedTab 把关，程序化切 tab 不会把
/// 隐藏状态带到别的页面。
extension Notification.Name {
    /// 底栏搜索横条 → 请求主窗口打开全站搜索。
    static let echoOpenSearch = Notification.Name("echo.openSearch")
}

final class BottomDockVisibilityStore: ObservableObject {
    static let shared = BottomDockVisibilityStore()

    @Published private(set) var settingsActive = false

    /// 歌单详情链：tab -> 进入深度（进入时该 tab 导航栈的
    /// path.count）。详情页出现时主窗口捕获当前 tab 与深度激活，
    /// 该 tab 栈深退到进入深度以下（或详情页退出且未被下级页
    /// 盖住）时清除。按 tab 分开记：程序化切 tab 后在别的 tab
    /// 进详情页也能各自隐藏，切回原 tab 仍在链内继续隐藏。
    @Published private(set) var playlistChainDepths: [IOSTab: Int] = [:]
    /// 详情页出现请求计数：详情页 onAppear 只递增，主窗口收到后
    /// 捕获 selectedTab 与该 tab 当前栈深激活链。
    @Published private(set) var playlistEntryToken = 0
    /// 详情页消失计数：详情页 onDisappear 递增。消失既可能是被
    /// 下级页盖住（栈深高于进入深度，保持隐藏），也可能是退出
    /// 链（legacy NavigationLink 不改 path，靠主窗口结合栈深
    /// 判断后清除）。
    @Published private(set) var playlistExitToken = 0

    func setSettingsActive(_ active: Bool) {
        if settingsActive != active { settingsActive = active }
    }

    func requestPlaylistChainEntry() {
        playlistEntryToken += 1
    }

    func reportPlaylistEntryDisappeared() {
        playlistExitToken += 1
    }

    func activatePlaylistChain(tab: IOSTab, depth: Int) {
        if let existing = playlistChainDepths[tab] {
            // 同 tab 已在链内不重复激活；只允许把进入深度下修：
            // 连推多级后退回详情页时，详情页再次出现捕获到的
            // 深度可能比首次捕获浅，下修后退回该详情页不会
            // 误清链。
            if depth < existing { playlistChainDepths[tab] = depth }
            return
        }
        playlistChainDepths[tab] = depth
    }

    func clearPlaylistChain(for tab: IOSTab) {
        if playlistChainDepths[tab] != nil { playlistChainDepths[tab] = nil }
    }

    func clearPlaylistChain() {
        if !playlistChainDepths.isEmpty { playlistChainDepths = [:] }
    }

    func playlistChainDepth(for tab: IOSTab) -> Int? {
        playlistChainDepths[tab]
    }

    /// 某 tab 当前是否整组隐藏底栏 + 迷你播放器：设置规则
    /// （settingsActive 且 tab 为「我的」/设置）与歌单详情链
    /// 规则（该 tab 在链内）任一成立即隐藏。
    func dockHidden(for tab: IOSTab) -> Bool {
        if settingsActive && (tab == .profile || tab == .settings) { return true }
        return playlistChainDepths[tab] != nil
    }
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

// MARK: - Mini player bar for iOS

/// 把迷你播放器挂到 TabView 的 bottom accessory 上。显隐分
/// 两路：iOS 26.1+ 用 isEnabled 变体（系统负责出现/消失的
/// 形变，且空内容不会留一个空玻璃胶囊）；iOS 26.0 没有该
/// 变体，用基础版 + 条件内容（26.0 上空内容会整体塌陷）。
/// 部署目标 26.0，所以必须按可用性分流，不能直接用
/// isEnabled。
@available(iOS 26.0, *)
private struct MiniPlayerAccessoryGate: ViewModifier {
    let isActive: Bool
    let transitionNamespace: Namespace.ID
    let colorScheme: ColorScheme

    func body(content: Content) -> some View {
        if #available(iOS 26.1, *) {
            content.tabViewBottomAccessory(isEnabled: isActive) { bar }
        } else {
            content.tabViewBottomAccessory {
                if isActive { bar }
            }
        }
    }

    private var bar: some View {
        IOSMiniPlayerBar(presentation: .bottomAccessory)
            .nowPlayingTransitionSource(in: transitionNamespace)
            .environment(\.colorScheme, colorScheme)
    }
}

extension View {
    @ViewBuilder
    func nowPlayingTransitionSource(in namespace: Namespace.ID) -> some View {
        if #available(iOS 18.0, *) {
            matchedTransitionSource(
                id: NowPlayingTransitionID.surface,
                in: namespace
            )
        } else {
            // Pre-18 presents full-screen with a slide transition (see
            // legacyPresentationRoot); no matched-geometry pairing needed.
            self
        }
    }
}

/// Renders the complete draggable mini-player capsule, including its glass surface.
struct IOSMiniPlayerBar: View {
    enum Presentation {
        case bottomAccessory
        case inlineAccessory
        case legacyOverlay
        case collapsed
        var isInline: Bool { self == .inlineAccessory }
        /// 折叠态：最精简的迷你播放器（封面 + 歌名 + 播放/暂停）
        var isCompact: Bool { self == .collapsed }
        var drawsBackground: Bool { self == .legacyOverlay || self == .collapsed }
        /// 一条写死的高度，保证底栏换形态时这一行的总高不变。
        var fixedHeight: CGFloat? {
            switch self {
            case .legacyOverlay: return 52
            case .collapsed: return 44
            case .bottomAccessory, .inlineAccessory: return nil
            }
        }
    }

    @EnvironmentObject private var player: PlayerService
    /// 系统 accessory 当前形态：底栏展开时 accessory 在底栏
    /// 上方（expanded），底栏收缩时收进行内（inline）。只在
    /// accessory 呈现下有意义，其余呈现读到的是默认值。
    @Environment(\.tabViewBottomAccessoryPlacement) private var accessoryPlacement
    @AppStorage("moumusic.miniPlayerSwipeTracks") private var swipeTracksEnabled = true
    let presentation: Presentation

    /// accessory 态的显式高度：内容是 GeometryReader，没有
    /// 固有高度，accessory 容器按内容理想尺寸定高时会塌陷
    /// 或跳变，所以这里钉死——展开态 52、行内态 44。
    private var accessoryHeight: CGFloat {
        accessoryPlacement == .inline ? 44 : 52
    }

    /// 行内窄形态（accessory 收进底栏行）：收起下一首、控件
    /// 取窄宽，与旧 inlineAccessory 呈现同一套压缩规则。
    /// 封面/字号/间距等指标一律由它驱动：accessory 行内态
    /// presentation 是 .bottomAccessory，只看 presentation
    /// 会漏掉行内压缩（#55 真机反馈：44 高胶囊里仍用展开
    /// 态指标，挤且不居中）。
    private var isInlinePlacement: Bool {
        presentation.isInline || accessoryPlacement == .inline
    }

    /// 是否 accessory 呈现（高度由 accessoryHeight 钉死）：
    /// 只有这条路径改垂直居中与内边距，collapsed/
    /// legacyOverlay 保持原布局不动。
    private var isAccessoryPresentation: Bool {
        presentation == .bottomAccessory || presentation == .inlineAccessory
    }

    /// 摘要区与播放控件的高度：accessory 呈现下与胶囊同高
    /// （44/52），内容在胶囊里垂直居中；其余呈现保持 44。
    private var summaryHeight: CGFloat {
        isAccessoryPresentation ? accessoryHeight : 44
    }

    /// 内容内边距：accessory 呈现下垂直 padding 为 0（高度
    /// 已由 frame 钉死，再留 padding 会让固定高按钮溢出
    /// 错位）；水平方向展开态 leading 12、行内态 leading
    /// 10（窄胶囊里不贴边），trailing 均为 6。其余呈现
    /// 保持原 lerp 数值（morph 恒 0，即 12/6/4）。
    private var contentLeadingPadding: CGFloat {
        if isAccessoryPresentation { return isInlinePlacement ? 10 : 12 }
        return lerp(12, 9)
    }

    private var contentTrailingPadding: CGFloat {
        if isAccessoryPresentation { return 6 }
        return lerp(6, 3)
    }

    private var contentVerticalPadding: CGFloat {
        isAccessoryPresentation ? 0 : 4
    }
    /// 旧自定义 dock 的下沉形变进度已随系统底栏迁移移除；
    /// morph 恒为 0（浮动态布局），lerp 退化为取浮动态数值，
    /// accessory 收成行内窄形态时靠宽度门控收起下一首。
    private var morph: CGFloat { 0 }

    private func lerp(_ from: CGFloat, _ to: CGFloat) -> CGFloat {
        from + (to - from) * morph
    }
    /// 整胶囊拖移切歌的跟手位移：玻璃胶囊（玻璃 + 封面 +
    /// 文字 + 控件）作为一个整体左右移动，松手过阈值整颗滑出
    /// 再装着新歌从另一侧滑入；不够阈值弹簧滑回原位。
    @State private var capsuleOffset: CGFloat = 0
    /// 切歌滑出/滑入进行中：期间忽略新拖动与控件点按，避免
    /// 排位错乱。
    @State private var isCommittingDrag = false
    /// 胶囊实测宽度（内容区 + 水平内边距），切歌阈值与滑出
    /// 距离按它算；浮动态整宽与下沉态窄胶囊各按自身宽度走。
    @State private var capsuleWidth: CGFloat = 0
    /// 切歌序列代次：视图消失或新一轮切歌时递增，迟到的
    /// 异步回调凭它失效，不会把已复位的状态再改乱。
    @State private var commitGeneration = 0
    private enum DragAxis { case horizontal, vertical }
    @State private var dragAxis: DragAxis?
    /// 本次拖动中途被外部切歌（自动下一首）打断：余下手势
    /// 不再驱动胶囊，等松手统一复位。
    @State private var ignoreCurrentDrag = false
    @GestureState private var isDragging = false

    var body: some View {
        playerBarSurface
            // 整颗胶囊跟手移动：offset 作用在玻璃表面整体上，
            // 封面、文字、控件随胶囊一起走，不是胶囊内内容移动。
            .offset(x: capsuleOffset)
            .contentShape(Rectangle())
            // A recognized drag cancels the summary/control buttons' taps.
            .highPriorityGesture(expandGesture)
            .onChange(of: isDragging) { active in
                if !active {
                    dragAxis = nil
                    ignoreCurrentDrag = false
                    if !isCommittingDrag {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.9)) {
                            capsuleOffset = 0
                        }
                    }
                }
            }
            // 自动切歌/外部切歌：不做滑出滑入，胶囊直接换内容、
            // 排位复位；自己提交的切歌由滑出/滑入序列接管。
            .onChange(of: player.currentTrack?.playbackKey) { _ in
                guard !isCommittingDrag else { return }
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    capsuleOffset = 0
                }
                if isDragging {
                    ignoreCurrentDrag = true
                }
            }
            .onDisappear {
                commitGeneration += 1
                isCommittingDrag = false
                dragAxis = nil
                ignoreCurrentDrag = false
                capsuleOffset = 0
            }
    }

    @ViewBuilder
    private var playerBarSurface: some View {
        if presentation.drawsBackground {
            content
                .frame(height: presentation.fixedHeight)
                .liquidGlass(in: Capsule())
                // iOS 26 原生玻璃自带边缘高光，不叠自绘描边；
                // 旧系统材质留一圈细边分清边界。
                .overlay {
                    if #unavailable(iOS 26.0) {
                        Capsule()
                            .strokeBorder(.white.opacity(0.16), lineWidth: 0.5)
                    }
                }
                .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
        } else {
            content
                .frame(height: accessoryHeight)
        }
    }

    /// 是否有上一首可切：顺序播放认队列前一条，列表循环时
    /// 首条绕回末条；随机播放的上一首走播放历史、无法预判，
    /// 直接交给 previous() 决定（滑出后以实际切到的歌为准）。
    private var canGoPrevious: Bool {
        if player.shuffleEnabled { return true }
        let queue = player.activeQueue
        guard !queue.isEmpty else { return false }
        let index = player.currentIndex
        if queue.indices.contains(index - 1) { return true }
        return player.repeatMode == .all && index == 0 && queue.count > 1
    }

    /// 是否有下一首可切：随机播放认待播队列（next() 的实际
    /// 去向），顺序播放认队列下一条，列表循环时末条绕回首条。
    private var canGoNext: Bool {
        if player.shuffleEnabled { return !player.upcomingTracks.isEmpty }
        let queue = player.activeQueue
        guard !queue.isEmpty else { return false }
        let index = player.currentIndex
        if queue.indices.contains(index + 1) { return true }
        return player.repeatMode == .all && index == queue.count - 1 && queue.count > 1
    }

    /// 横滑拖移切歌开关：「横滑切歌」设置开且非 FM 模式。
    private var swipeDragEnabled: Bool {
        swipeTracksEnabled && !player.isFMMode
    }

    /// 原始拖动位移换算成胶囊实际位移：有邻条的方向 1:1
    /// 跟手，没有邻条的方向橡皮筋阻尼（只跟手一部分、越拖
    /// 越沉），松手滑回、不切歌。阻尼在写入时就套上，松手
    /// 弹簧回位从实际位置连续滑回，不跳变。
    private func dampedCapsuleOffset(for translation: CGFloat) -> CGFloat {
        if translation > 0, !canGoPrevious { return rubberBanded(translation) }
        if translation < 0, !canGoNext { return -rubberBanded(-translation) }
        return translation
    }

    private func rubberBanded(_ distance: CGFloat) -> CGFloat {
        let limit: CGFloat = 100
        let scaled = distance * 0.35
        return limit * scaled / (limit + scaled)
    }

    /// 胶囊水平内边距合计：实测宽度加上它才是整颗胶囊的宽。
    /// 与 content 实际用的 padding 同源，行内/展开切换时
    /// capsuleWidth 测量保持准确。
    private var horizontalPadding: CGFloat {
        contentLeadingPadding + contentTrailingPadding
    }

    private var content: some View {
        GeometryReader { geo in
            HStack(spacing: 0) {
                summaryButton

                Color.clear.frame(width: 2, height: 1)

                Button(action: player.togglePlayPause) {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 15, weight: .bold))
                        // 下沉时图标等比缩到约 13.5pt；用 transform
                        // 而不是逐帧改字号，避免形变期重排。
                        .scaleEffect(lerp(1, 0.9))
                        .foregroundStyle(.primary)
                        .frame(width: controlWidth, height: summaryHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.pressable)
                .accessibilityLabel(player.isPlaying ? "暂停" : "播放")

                if !isInlinePlacement && !presentation.isCompact && geo.size.width >= 220 {
                    // 下一首不整颗消失：宽度随形变连续收窄到 0 并裁剪，
                    // 容器变窄时它被挤出去，而不是中途淡出换布局。
                    // 宽度里含原来它与暂停键之间的 2pt 间距。
                    Button(action: player.next) {
                        Image(systemName: "forward.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 38, height: summaryHeight)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.pressable)
                    .accessibilityLabel("下一首")
                    .accessibilityHidden(morph > 0.5)
                    .frame(width: 40 * (1 - morph), height: summaryHeight, alignment: .trailing)
                    .clipped()
                    .opacity(1 - morph)
                    .allowsHitTesting(morph < 0.5)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onAppear { capsuleWidth = geo.size.width + horizontalPadding }
            .onChange(of: geo.size.width) { capsuleWidth = $0 + horizontalPadding }
        }
        .padding(.leading, contentLeadingPadding)
        .padding(.trailing, contentTrailingPadding)
        .padding(.vertical, contentVerticalPadding)
        .frame(maxWidth: .infinity)
        // 切歌滑出/滑入期间控件不响应点按，落定后恢复；
        // 外层拖动手势不受影响（仍可识别但被提交状态挡住）。
        .allowsHitTesting(!isCommittingDrag)
    }

    /// 胶囊左侧的歌曲摘要（封面 + 歌名/第二行，第二行实时
    /// 显示当前歌词行、无歌词时回退歌手名），整块可点进
    /// 播放页。整胶囊拖移时随胶囊一起移动，胶囊内不再
    /// 分页预览邻条。
    private var summaryButton: some View {
        Button(action: showNowPlaying) {
            // accessory 呈现下封面与文字块在胶囊里垂直居中
            // （.center + 下方 VStack 的 .leading）；其余呈现
            // 保持原顶对齐，视觉不变。
            HStack(alignment: isAccessoryPresentation ? .center : .top,
                   spacing: lerp(8, 6)) {
                CachedAsyncImage(url: player.currentTrack?.album.picUrl?.resizedImageURL(128))
                    .frame(width: artworkSize, height: artworkSize)
                    .clipShape(coverShape)
                    .shadow(color: .black.opacity(0.15), radius: 4, y: 1)

                VStack(alignment: .leading, spacing: metadataSpacing) {
                    MiniMarqueeLine(
                        text: player.currentTrack?.name ?? "",
                        font: titleFont,
                        color: .primary,
                        uiFont: titleUIFont
                    )
                    MiniMarqueeLine(
                        text: miniPlayerSecondLine,
                        font: artistFont,
                        color: .secondary,
                        uiFont: artistUIFont
                    )
                }
                .frame(maxWidth: .infinity,
                       alignment: isAccessoryPresentation ? .leading : .topLeading)
            }
            .contentShape(Rectangle())
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity)
        .frame(height: summaryHeight)
        .accessibilityLabel(nowPlayingAccessibilityLabel)
        .accessibilityHint("打开正在播放")
        .accessibilityAction(named: Text("上一首")) { slideToTrack(goNext: false) }
        .accessibilityAction(named: Text("下一首")) { slideToTrack(goNext: true) }
    }

    private var controlWidth: CGFloat {
        if presentation.isCompact { return 40 }
        if isInlinePlacement { return 36 }
        return lerp(38, 30)
    }

    /// 迷你播放器第二行：实时显示 MeloX 引擎的当前歌词行，无歌词或
    /// 当前行为空时回退歌手名。currentLyricText 是 @Published，
    /// 行推进时立即刷新。
    private var miniPlayerSecondLine: String {
        if let text = player.currentLyricText?.trimmingCharacters(in: .whitespacesAndNewlines),
           !text.isEmpty {
            return text
        }
        return player.currentTrack?.artistNames ?? ""
    }

    /// Collapsed, inline and docked covers stay circular; the floating bar keeps the rounded square.
    /// dock 形变时圆角随进度连续长大到正圆，不瞬间换形状。
    private var coverShape: AnyShape {
        return presentation.isCompact || isInlinePlacement
            ? AnyShape(Circle())
            : AnyShape(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
    }

    private var artworkSize: CGFloat {
        if presentation.isCompact { return 26 }
        if isInlinePlacement { return 28 }
        return lerp(36, 30)
    }

    // 字号不随形变插值：逐帧改字号会让两行文字（含跑马灯测量）
    // 每帧重排，是收缩动画卡顿的来源之一；下沉后胶囊高 52pt，
    // 浮动态字号放得下，固定字号观感也更稳。
    private var titleUIFont: UIFont {
        .systemFont(ofSize: presentation.isCompact ? 12
                    : (isInlinePlacement ? 12 : 13.5),
                    weight: .semibold)
    }

    private var artistUIFont: UIFont {
        .systemFont(ofSize: presentation.isCompact ? 9
                    : (isInlinePlacement ? 9.5 : 10.5))
    }

    private var titleFont: Font {
        Font(titleUIFont)
    }

    private var artistFont: Font {
        Font(artistUIFont)
    }

    private var metadataSpacing: CGFloat {
        if presentation.isCompact { return 12 }
        if isInlinePlacement { return 2 }
        return 3
    }

    private var nowPlayingAccessibilityLabel: String {
        let title = player.currentTrack?.name ?? String(localized: "正在播放")
        guard let artist = player.currentTrack?.artistNames, !artist.isEmpty else {
            return title
        }
        return "\(title)，\(artist)"
    }

    private var expandGesture: some Gesture {
        DragGesture(minimumDistance: 8)
            .updating($isDragging) { _, active, _ in
                active = true
            }
            .onChanged { value in
                guard !ignoreCurrentDrag else { return }
                let dx = value.translation.width
                let dy = value.translation.height
                // Lock intent once; a horizontal swipe must never become an
                // upward expansion when the finger curves before release.
                if dragAxis == nil {
                    dragAxis = abs(dx) >= abs(dy) ? .horizontal : .vertical
                }
                guard dragAxis == .horizontal, swipeDragEnabled,
                      !isCommittingDrag else { return }
                capsuleOffset = dampedCapsuleOffset(for: dx)
            }
            .onEnded { value in
                let dx = value.translation.width
                let dy = value.translation.height
                let axis = dragAxis ?? (abs(dx) >= abs(dy) ? .horizontal : .vertical)
                defer { dragAxis = nil }
                if ignoreCurrentDrag {
                    ignoreCurrentDrag = false
                    return
                }
                if axis == .horizontal {
                    if swipeDragEnabled, !isCommittingDrag {
                        commitCapsuleDrag(
                            translation: dx,
                            predicted: value.predictedEndTranslation.width
                        )
                    }
                    return
                }
                if capsuleOffset != 0 {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.9)) {
                        capsuleOffset = 0
                    }
                }
                // 下滑不再收起底栏：系统底栏的收缩由滚动驱动
                // （tabBarMinimizeBehavior），下滑迷你播放器
                // 无动作；上滑仍打开播放页。
                guard NowPlayingPresentationMetrics.shouldExpandFromMiniPlayer(
                    translation: dy,
                    predictedTranslation: value.predictedEndTranslation.height
                ) else { return }
                showNowPlaying()
            }
    }

    /// 整胶囊切歌判定：位移足够（胶囊宽的四分之一）或带
    /// 速度（预测位移过半宽且同向）且该方向有邻条，才提交
    /// 切歌；否则弹簧滑回原位。判定用原始位移，阻尼只影响
    /// 跟手观感，不影响阈值。
    private func commitCapsuleDrag(translation: CGFloat, predicted: CGFloat) {
        let width = max(capsuleWidth, 1)
        let direction = translation != 0 ? translation : predicted
        let goNext = direction < 0
        let hasNeighbor = goNext ? canGoNext : canGoPrevious
        let passedDistance = abs(translation) >= max(width * 0.25, 48)
        let passedFling = abs(predicted) >= max(width * 0.5, 140)
            && (predicted < 0) == goNext

        guard hasNeighbor, passedDistance || passedFling else {
            springBackToRest()
            return
        }
        slideToTrack(goNext: goNext)
    }

    private func springBackToRest() {
        withAnimation(.spring(response: 0.35, dampingFraction: 0.9)) {
            capsuleOffset = 0
        }
    }

    /// 整颗胶囊滑出 -> 切歌 -> 新胶囊从另一侧滑入落定。
    /// 滑出与滑入同方向（左滑切下一首：旧胶囊向左滑出、
    /// 新胶囊从右侧向左滑入），衔接连续；换内容全程在
    /// 屏外完成，落定瞬间不闪。
    private func slideToTrack(goNext: Bool) {
        let hasNeighbor = goNext ? canGoNext : canGoPrevious
        guard swipeDragEnabled, !isCommittingDrag, hasNeighbor else { return }
        isCommittingDrag = true
        commitGeneration += 1
        let generation = commitGeneration
        Haptics.tap()

        // 滑出距离：胶囊自身宽度再加一段行程，整颗离开
        // dock 行（浮动态即滑出屏幕）；新胶囊从对侧同距离
        // 滑入，浮动态整宽与下沉态窄胶囊各按自身宽度走。
        let exitDistance = max(capsuleWidth, 1) + 88
        let exitOffset = goNext ? -exitDistance : exitDistance
        withAnimation(.easeIn(duration: 0.2)) {
            capsuleOffset = exitOffset
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.21) {
            guard generation == commitGeneration else { return }
            if goNext {
                player.next()
            } else {
                player.previous()
            }
            // 胶囊在屏外换内容并瞬移到对侧，再弹簧滑入落定。
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                capsuleOffset = -exitOffset
            }
            withAnimation(.spring(response: 0.4, dampingFraction: 0.9)) {
                capsuleOffset = 0
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) {
                guard generation == commitGeneration else { return }
                isCommittingDrag = false
            }
        }
    }

    private func showNowPlaying() {
        if #available(iOS 18.0, *) {
            player.showNowPlaying = true
        } else {
            withAnimation(NowPlayingPresentationMetrics.presentationAnimation) {
                player.showNowPlaying = true
            }
        }
    }
}

private struct PlaybackToastOverlay: View {
    let toast: Toast

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.body.weight(.semibold))
                .foregroundStyle(Theme.accent)

            Text(toast.message)
                .font(.body.weight(.semibold))
                .foregroundStyle(.primary)
                .multilineTextAlignment(.leading)
                .lineLimit(4)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
        .frame(maxWidth: 440, alignment: .leading)
        .mouMaterialBackground(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(.white.opacity(0.18), lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.22), radius: 18, y: 8)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(toast.message))
    }
}

// The previous account/library surface contained the NetEase login and
// provider playlist actions. It is intentionally not part of the iOS target.
#if false
// MARK: - Removed iOS provider library

struct IOSLibraryView: View {
    @Binding var showLogin: Bool
    @EnvironmentObject private var account: AccountStore
    @StateObject private var lxStore = LXSourceStore.shared
    @State private var showSourceManager = false
    @State private var showNewPlaylist = false
    @State private var newPlaylistName = ""

    var body: some View {
        List {
            Section {
                NavigationLink(value: Destination.localPlaylists) {
                    Label("本地歌单", systemImage: "music.note.list")
                }
            } header: {
                Text("歌单")
            } footer: {
                Text("本地歌单不需要登录，可导入其他音乐软件的歌单，也可以在歌曲页面添加歌曲。")
            }

            Section {
                Button {
                    showSourceManager = true
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "waveform.badge.plus")
                            .font(.system(size: 24, weight: .semibold))
                            .foregroundStyle(Theme.accent)
                            .frame(width: 36, height: 36)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: "LX 音源")
                                .font(.headline)
                            Text(verbatim: lxStore.selectedSource.map { "已启用：\($0.name)" } ?? "未启用音源，可在这里导入")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
                .buttonStyle(.plain)

                Button {
                    showSourceManager = true
                } label: {
                    HStack {
                        Image(systemName: "square.and.arrow.down")
                        Text(verbatim: "管理 / 导入 LX 音源")
                    }
                }
            } header: {
                Text(verbatim: "音源设置")
            } footer: {
                        Text(verbatim: "账号音源会优先提供完整音频；没有可用账号音频时，歌曲才会按这里启用的 LX User API 顺序回退。")
            }

            // Profile / Login header
            Section {
                if let profile = account.profile {
                    HStack(spacing: 14) {
                        CachedAsyncImage(url: profile.avatarUrl?.resizedImageURL(128))
                            .frame(width: 52, height: 52)
                            .clipShape(Circle())
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(profile.nickname)
                                    .font(.headline)
                                if profile.vipType > 0 {
                                    VIPBadge()
                                }
                            }
                            if let sig = profile.signature, !sig.isEmpty {
                                Text(sig)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                } else {
                    Button {
                        showLogin = true
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "person.crop.circle.badge.plus")
                                .font(.system(size: 32))
                                .foregroundStyle(Theme.accent)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("登录网易云音乐")
                                    .font(.headline)
                                    .foregroundStyle(.primary)
                                Text("同步我喜欢的音乐、歌单与每日推荐")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 6)
                    }
                }
            }

            if account.hasAuthCookie {
                Section("网易云音乐账号") {
                    if let liked = account.likedSongsPlaylist {
                        NavigationLink(value: Destination.playlist(liked.id)) {
                            Label("我喜欢的音乐", systemImage: "heart.fill")
                                .foregroundStyle(Theme.accent)
                        }
                    }
                    NavigationLink(value: Destination.daily) {
                        Label("每日推荐", systemImage: "calendar")
                    }
                    NavigationLink(value: Destination.recents) {
                        Label("最近播放", systemImage: "clock.fill")
                    }
                    NavigationLink(value: Destination.collections) {
                        Label("我的收藏", systemImage: "star.fill")
                    }
                    NavigationLink(value: Destination.cloud) {
                        Label("音乐云盘", systemImage: "icloud.fill")
                    }
                }

                if !account.createdPlaylists.isEmpty {
                    Section {
                        ForEach(account.createdPlaylists) { playlist in
                            NavigationLink(value: Destination.playlist(playlist.id)) {
                                HStack(spacing: 10) {
                                    CachedAsyncImage(url: playlist.coverURL?.resizedImageURL(80), animated: false)
                                        .frame(width: 32, height: 32)
                                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(playlist.name)
                                            .font(.system(size: 14))
                                            .lineLimit(1)
                                        Text("\(playlist.trackCount) 首")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    } header: {
                        HStack {
                            Text("创建的歌单")
                            Spacer()
                            Button {
                                showNewPlaylist = true
                            } label: {
                                Image(systemName: "plus")
                                    .font(.system(size: 13, weight: .semibold))
                            }
                        }
                    }
                }

                if !account.subscribedPlaylists.isEmpty {
                    Section("收藏的歌单") {
                        ForEach(account.subscribedPlaylists) { playlist in
                            NavigationLink(value: Destination.playlist(playlist.id)) {
                                HStack(spacing: 10) {
                                    CachedAsyncImage(url: playlist.coverURL?.resizedImageURL(80), animated: false)
                                        .frame(width: 32, height: 32)
                                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(playlist.name)
                                            .font(.system(size: 14))
                                            .lineLimit(1)
                                        Text("\(playlist.trackCount) 首")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("我的")
        .sheet(isPresented: $showSourceManager) {
            NavigationStack {
                LXSourceManagerView()
                    .background(FullScreenPopGestureInstaller())
            }
        }
        .alert("新建歌单", isPresented: $showNewPlaylist) {
            TextField("歌单名称", text: $newPlaylistName)
            Button("创建") {
                let name = newPlaylistName.trimmingCharacters(in: .whitespaces)
                newPlaylistName = ""
                guard !name.isEmpty else { return }
                Task {
                    do {
                        try await NeteaseAPI.createPlaylist(name: name, isPrivate: false)
                        await account.refreshLibrary()
                        ToastCenter.shared.show(String(localized: "歌单已创建"))
                    } catch {
                        ToastCenter.shared.show(error.localizedDescription)
                    }
                }
            }
            Button("取消", role: .cancel) { newPlaylistName = "" }
        }
    }
}
#endif
#endif

private struct MiniMarqueeLine: View {
    let text: String
    let font: Font
    let color: Color
    let uiFont: UIFont
    @EnvironmentObject private var player: PlayerService
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let needed = (text as NSString).size(withAttributes: [.font: uiFont]).width
            ZStack(alignment: .leading) {
                if needed > width + 2 {
                    // 走系统原生帧率（nil = 每 vsync、ProMotion
                    // 自适应）；暂停播放或退到后台时停表，静态
                    // 界面不持续提交帧。
                    TimelineView(.animation(minimumInterval: nil,
                                            paused: !player.isPlaying || scenePhase != .active)) { timeline in
                        let gap = max(18, width * 0.28)
                        let travel = needed + gap
                        let duration = max(4.8, Double(travel) / 24)
                        let phase = timeline.date.timeIntervalSinceReferenceDate
                            .truncatingRemainder(dividingBy: duration)
                        let shift = CGFloat(phase / duration) * travel
                        HStack(spacing: gap) {
                            label
                            label
                        }
                        .offset(x: -shift)
                    }
                } else {
                    label
                        .frame(width: width, alignment: .leading)
                }
            }
            .frame(width: width, height: geo.size.height, alignment: .leading)
            .clipped()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: ceil(uiFont.lineHeight))
    }

    private var label: some View {
        Text(text)
            .font(font)
            .foregroundStyle(color)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
    }
}

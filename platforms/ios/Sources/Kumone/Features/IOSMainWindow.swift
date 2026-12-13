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
    @StateObject private var bottomCollapse = BottomBarCollapseStore.shared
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
    /// 用过一次的 tab 就留在层级里（切回来不重建），没点开过的绝不预构建。
    @State private var visitedTabs: Set<IOSTab> = [.home]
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
                visitedTabs.insert(newTab)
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
            SearchView(query: "", onClose: inline ? closeSearch : nil)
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
    private var zoomNowPlayingRoot: some View {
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
        // 底栏固定走下面这套自定义 dock：搜索球要能长成搜索框、迷你播放器要能
        // 沉到 tab 那一行里，系统 TabView 的底栏做不了这种收放，所以各版本统一。
        customTabInterface
        .background { openSearchRequest }
        .onChange(of: selectedTab) { newValue in
            if newValue == .search {
                // 全站搜索：留在同级搜索页上（pagesLayer 里的 page(.search)，
                // 带保活），底栏进搜索态（搜索框形态）。发现页不再
                // 有自己的半屏搜索，所有 tab 统一走全站搜索。
                showSearch = true
            } else {
                lastPrimaryTab = newValue
                if showSearch { showSearch = false }
            }
        }
    }

    /// Keep the mini player's surface independent of the system tab bar.
    @available(iOS 26.0, *)
    private var iOS26TabInterface: some View {
        iOS26TabView
            .tabBarMinimizeBehavior(tabBarMinimizes ? .onScrollDown : .never)
            .animation(AppAnimation.standard, value: player.hasCurrentTrack)
    }

    @available(iOS 26.0, *)
    private func iOS26PlayerTab<Content: View>(
        _ tab: IOSTab,
        @ViewBuilder content: () -> Content
    ) -> some View {
        tabStack(tab, content)
            .modifier(MiniPlayerAccessoryModifier(
                // 与自定义 dock 同一门控：设置/歌单详情链隐藏
                // 期间系统 accessory 迷你条也不出现。
                isActive: player.hasCurrentTrack && selectedTab == tab
                    && !dockVisibility.dockHidden(for: tab),
                isExploreTab: tab == .explore,
                hidesPlayer: workoutChrome.active,
                transitionNamespace: nowPlayingTransition,
                colorScheme: resolvedColorScheme
            ))
    }

    @available(iOS 26.0, *)
    private var iOS26TabView: some View {
        TabView(selection: $selectedTab) {
            Tab(bilibiliChrome ? "视频" : "推荐", systemImage: bilibiliChrome ? "play.rectangle" : "house", value: .home) {
                iOS26PlayerTab(.home) {
                    if bilibiliChrome {
                        BilibiliContentView(locked: .videos, showsPlatformSwitcher: true)
                    } else {
                        HomeView()
                    }
                }
            }

            Tab(bilibiliChrome ? "直播" : "发现", systemImage: bilibiliChrome ? "dot.radiowaves.left.and.right" : "safari", value: .explore) {
                iOS26PlayerTab(.explore) {
                    if bilibiliChrome {
                        BilibiliContentView(locked: .live, showsPlatformSwitcher: true)
                    } else {
                        DiscoverView()
                    }
                }
            }

            Tab(bilibiliChrome ? "动态" : "歌单", systemImage: bilibiliChrome ? "bolt.horizontal.circle" : "music.note.list", value: .playlists) {
                iOS26PlayerTab(.playlists) {
                    if bilibiliChrome {
                        BilibiliContentView(locked: .dynamic, showsPlatformSwitcher: true)
                    } else {
                        LocalPlaylistsView()
                    }
                }
            }

            Tab("我的", systemImage: "person.crop.circle", value: .profile) {
                iOS26PlayerTab(.profile) { MyProfileView() }
            }

            // 搜索小球：全站搜索（发现页与其它 tab 一致）。
            Tab("搜索", systemImage: "magnifyingglass", value: .search, role: .search) {
                Color.clear
            }
        }
        .toolbarBackground(.hidden, for: .tabBar)
        .background(Color.clear)
    }

    private var customTabInterface: some View {
        ZStack(alignment: .bottom) {
            // 页面按需构建、构建过的保活：切 tab 回来滚动位置还在，
            // 又不会在启动时把五个页面树一起拉起来。
            pagesLayer

            // 搜索页是同级页面（page(.search)），不再叠在页面上面：
            // 叠加的 NavigationStack 在真机上没正常呈现，点搜索球后
            // 底栏进了搜索态、搜索页却出不来。底栏始终在最上。
            bottomDock
                .zIndex(2)
        }
        .animation(.easeInOut(duration: 0.24), value: showSearch)
        .animation(AppAnimation.standard, value: player.hasCurrentTrack)
    }

    /// 每个用过一次的页面留一份，切回来不重建。
    @ViewBuilder
    private var pagesLayer: some View {
        ZStack {
            if visitedTabs.contains(.home) {
                page(.home) { homePage }
            }
            if visitedTabs.contains(.explore) {
                page(.explore) { explorePage }
            }
            if visitedTabs.contains(.playlists) {
                page(.playlists) { playlistsPage }
            }
            if visitedTabs.contains(.profile) {
                page(.profile) { profilePage }
            }
            if visitedTabs.contains(.settings) {
                page(.settings) { settingsPage }
            }
            if visitedTabs.contains(.search) {
                // 搜索页是同级页面：左上角返回走 onClose 回到之前的 tab；
                // onClose 非空时搜索页不再叠系统搜索框，输入框只在底栏上。
                page(.search) { tabStack(.search) { SearchView(query: "", onClose: closeSearch) } }
            }
        }
    }

    /// 底栏 + 迷你播放器：搜索球展开、迷你播放器下沉都在这一套里。
    /// 进设置页（从「我的」push 进去，含设置的子页面）或进歌单
    /// 详情链（歌单详情页及其下级页面）整组底栏滑出隐藏，退出
    /// 恢复；隐藏按 tab 判断，其他 tab 照常显示。保持挂载只做
    /// 位移 + 透明度过渡，不重建 dock，回来不闪烁、状态不丢。
    /// EchoBottomDock 内部的迷你播放器与底栏同属这一棵视图，
    /// 随整组 offset/opacity 一起隐藏。
    @ViewBuilder
    private var bottomDock: some View {
        if workoutChrome.active {
            EmptyView()
        } else {
            let dockHidden = dockVisibility.dockHidden(for: selectedTab)
            EchoBottomDock(
                items: barItems,
                selection: $selectedTab,
                representativeTab: (showSearch || selectedTab == .search)
                    ? lastPrimaryTab : selectedTab,
                searching: $showSearch,
                transitionNamespace: nowPlayingTransition,
                onReselect: { tab in popToRoot(tab) },
                onSearchTap: { openSearch() },
                onCloseSearch: { closeSearch() }
            )
            .offset(y: dockHidden ? 150 : 0)
            .opacity(dockHidden ? 0 : 1)
            .allowsHitTesting(!dockHidden)
            .accessibilityHidden(dockHidden)
            .animation(.spring(response: 0.38, dampingFraction: 0.9), value: dockHidden)
            // dock 隐藏时全屏返回手势不再排除底部区域（设置页
            // 里没有迷你播放器要保护，返回手势全屏有效）。
            .onAppear { BottomDockFrameStore.shared.isVisible = !dockHidden }
            .onChange(of: dockHidden) { BottomDockFrameStore.shared.isVisible = !$0 }
            .onDisappear { BottomDockFrameStore.shared.isVisible = false }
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
        SearchDockStore.shared.query = ""
        lastPrimaryTab = selectedTab
        // 切到同级搜索页（pagesLayer 里的 page(.search)，带保活）；
        // onChange(of: selectedTab) 会把底栏切进搜索态。
        selectedTab = .search
    }

    private func closeSearch() {
        // 回到打开搜索前的主 tab；onChange 会把底栏退出搜索态。
        let target = lastPrimaryTab
        withAnimation(.easeInOut(duration: 0.24)) {
            showSearch = false
            selectedTab = target
        }
        popToRoot(.search)
    }

    /// 折叠后的当前页小球（点击展开底栏）
    private var collapsedTabBall: some View {
        Button {
            Haptics.tap()
            bottomCollapse.expandByUser()
        } label: {
            Image(systemName: currentTabIcon)
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(Theme.accent)
                .frame(width: 52, height: 52)
                .compatGlass(interactive: true, in: Circle())
                .clipShape(Circle())
                .compositingGroup()
                .overlay { Circle().strokeBorder(.white.opacity(0.16), lineWidth: 0.5) }
                .shadow(color: .black.opacity(0.10), radius: 8, y: 3)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(currentTabTitle)
    }

    /// 独立悬浮搜索小球（与胶囊底栏分离）
    private func searchBall(size: CGFloat, routeExploreWhenCollapsed: Bool = false) -> some View {
        Button {
            Haptics.tap()
            showSearch = true
        } label: {
            Image(systemName: "magnifyingglass")
                .font(.system(size: size > 52 ? 20 : 18, weight: .semibold))
                .foregroundStyle(Theme.accent)
                .frame(width: size, height: size)
                .compatGlass(interactive: true, in: Circle())
                .contentShape(Circle())
                .overlay { Circle().strokeBorder(.white.opacity(0.16), lineWidth: 0.5) }
                .shadow(color: .black.opacity(0.10), radius: 8, y: 3)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("搜索")
    }

    /// On Explore the collapsed search ball grows into a wide query affordance.
    private var exploreExpandedSearchBar: some View {
        Button {
            Haptics.tap()
            openSearch()
        } label: {
            HStack(spacing: 9) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 17, weight: .semibold))
                Text("搜索歌曲、歌单或歌手")
                    .font(.system(size: 14, weight: .medium))
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 18)
            .frame(maxWidth: .infinity)
            .frame(height: 52)
            .compatGlass(interactive: true, in: Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 0.5))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("搜索音乐")
    }

    private var currentTabIcon: String {
        barItems.first { $0.tab == selectedTab }?.icon ?? "house"
    }

    private var currentTabTitle: String {
        barItems.first { $0.tab == selectedTab }?.title ?? "推荐"
    }

    private var isBarCollapsed: Bool {
        tabBarMinimizes && bottomCollapse.isCollapsed
    }

    private var isExploreSearchDock: Bool {
        isBarCollapsed && selectedTab == .explore && !bilibiliChrome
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
        @ViewBuilder _ content: () -> Content
    ) -> some View {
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
        // 导航栏背景走系统默认：顶部透明、滚动时系统毛玻璃，
        // 大标题折叠后的小标题由系统放在导航栏行，天然避开灵动岛。
        .modifier(SoftScrollEdgeModifier())
        .background(Color.clear)
        // 把该 tab 的底栏隐藏状态注入栈内页面（含 push 的详情页）：
        // PlayerClearanceSpacer 据此回收尾部留白。主窗口观察
        // dockVisibility，状态变化时这里重算、环境随之更新。
        .environment(\.echoDockHidden, dockVisibility.dockHidden(for: tab))
    }

    @ViewBuilder
    private func page<Content: View>(
        _ tab: IOSTab,
        @ViewBuilder _ content: () -> Content
    ) -> some View {
        content()
            .opacity(selectedTab == tab ? 1 : 0)
            .allowsHitTesting(selectedTab == tab)
            .zIndex(selectedTab == tab ? 1 : 0)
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

extension IOSMainWindow {
    static let tabItems: [GlassTabBar.Item] = [
        .init(tab: .home, title: "推荐", icon: "house"),
        .init(tab: .explore, title: "发现", icon: "safari"),
        .init(tab: .playlists, title: "歌单", icon: "music.note.list"),
        .init(tab: .profile, title: "我的", icon: "person.crop.circle"),
    ]

    private var bilibiliChrome: Bool { bilibiliActive && settings.bilibiliMode != .disabled }

    private var barItems: [GlassTabBar.Item] {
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

// MARK: - 底栏折叠追踪

enum BeansScrollCollapse {
    static let coordinateSpace = "beans.bottomBarScroll"
    /// 内容确实滑下去一截的判定线（精选搜索走哪套界面看这个）。
    static let triggerOffset: CGFloat = 14
    /// 往下滚过这条线就触发收缩（弹簧形变，不再跟手 scrub：
    /// scrub 时每帧改 @Published 进度，整棵 dock 树跟着滚动一起
    /// 重渲染，多层玻璃同帧改尺寸，真机上明显卡顿；阈值触发的
    /// 弹簧和搜索展开同一条动画路径，那个手感是丝滑的）。
    static let collapseThreshold: CGFloat = 56
    /// 回到顶部判定：偏移落到这条线以内才展开，往回滚不展开。
    static let topEpsilon: CGFloat = 1
}

/// 底栏收缩状态。`collapseProgress`（0 展开、1 收起）只由弹簧
/// 动画驱动：往下滚过阈值收起，往回滚保持收起，滚回顶部才展开
/// （和 Apple Music 一致）。滚动过程中不写任何 @Published，
/// dock 不参与滚动帧渲染，收缩动画走和搜索展开相同的弹簧路径。
/// `isCollapsed` 是落定状态，给搜索路由等布尔判断用。
final class BottomBarCollapseStore: ObservableObject {
    static let shared = BottomBarCollapseStore()

    @Published private(set) var isCollapsed = false
    /// 连续收缩进度 0...1，底栏所有 frame 由它插值；只在弹簧
    /// 动画里变化，滚动本身不直接写它。
    @Published private(set) var collapseProgress: CGFloat = 0
    /// 内容确实滑过一截。手动展开底栏时它仍为真，用来判断精选搜索小球该走哪套界面。
    @Published private(set) var hasScrolledDown = false
    /// 用户点小球手动展开后先保持展开；同一页面再往下滚过一段
    /// 行程（从展开时的偏移再往下 collapseThreshold）才重新收起。
    private var userExpanded = false
    private var expandAnchorOffset: CGFloat = 0
    /// 上一次上报偏移的滚动源和它的偏移：换页面/进详情时按新源
    /// 的绝对偏移同步状态，避免把两个页面的偏移差误判成滚动。
    private var lastSource: UUID?
    private var lastOffset: CGFloat?
    /// 迷你播放器拖移期间的三态锁定：滚动上报只记位置、
    /// 不触发收缩/展开形变，避免胶囊跟手时底栏同时形变打架；
    /// 用户显式展开/收起（点圆按钮、下滑胶囊）不受锁定影响。
    private(set) var isMorphLocked = false

    func setMorphLocked(_ locked: Bool) {
        if isMorphLocked != locked { isMorphLocked = locked }
    }

    func update(offset: CGFloat, source: UUID? = nil) {
        guard offset.isFinite else { return }
        let down = offset > BeansScrollCollapse.triggerOffset
        if hasScrolledDown != down { hasScrolledDown = down }

        if isMorphLocked {
            // 拖移期间只同步滚动位置，解锁后按最新位置判定，
            // 不补触发一次形变。
            if let source { lastSource = source }
            lastOffset = offset
            return
        }

        let sourceChanged = source != nil && source != lastSource
        if sourceChanged || lastOffset == nil {
            // 换了滚动源（切 tab、进/出详情页）：按新源的绝对位置
            // 同步落定状态，弹簧过渡。已滑下去的页面保持收起，
            // 在顶部的页面展开。
            lastSource = source
            lastOffset = offset
            expandAnchorOffset = offset
            if offset <= BeansScrollCollapse.topEpsilon {
                userExpanded = false
                animateProgress(to: 0)
            } else if down && !userExpanded {
                animateProgress(to: 1)
            }
            return
        }
        lastOffset = offset

        // 回到顶部（含下拉过冲）才展开；往回滚的中间过程不展开。
        if offset <= BeansScrollCollapse.topEpsilon {
            userExpanded = false
            animateProgress(to: 0)
            return
        }
        guard !isCollapsed else { return }
        if userExpanded {
            // 手动展开后同一页面再往下滚过一段行程，重新收起。
            if offset > expandAnchorOffset + BeansScrollCollapse.collapseThreshold {
                userExpanded = false
                animateProgress(to: 1)
            }
        } else if offset > BeansScrollCollapse.collapseThreshold {
            animateProgress(to: 1)
        }
    }

    func expandByUser() {
        // 显式用户操作优先于拖移锁定。
        isMorphLocked = false
        userExpanded = true
        expandAnchorOffset = lastOffset ?? 0
        animateProgress(to: 0)
    }

    /// 下滑迷你播放器：直接收起底栏。之后滚回顶部或点圆按钮展开。
    func collapseByUser() {
        // 显式用户操作优先于拖移锁定。
        isMorphLocked = false
        userExpanded = false
        animateProgress(to: 1)
    }

    private func animateProgress(to target: CGFloat) {
        let collapsed = target >= 0.5
        guard target != collapseProgress || collapsed != isCollapsed else { return }
        withAnimation(.spring(response: 0.45, dampingFraction: 0.9)) {
            collapseProgress = target
            isCollapsed = collapsed
        }
    }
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

/// 放在各页 ScrollView 内容上，读取滚动偏移并驱动底栏折叠。
/// iOS 18 起改用 `onScrollGeometryChange`（见 `BeansScrollCollapseScrollModifier`），
/// 因为 LazyVStack 的 background 几何在滚动中并不可靠，精选页会永远停在展开态。
struct BeansScrollCollapseTracker: ViewModifier {
    @State private var sourceID = UUID()

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content
        } else {
            content.background {
                GeometryReader { proxy in
                    let minY = proxy.frame(in: .named(BeansScrollCollapse.coordinateSpace)).minY
                    Color.clear
                        .onAppear {
                            BottomBarCollapseStore.shared.update(offset: -minY, source: sourceID)
                        }
                        .onChange(of: minY) { value in
                            BottomBarCollapseStore.shared.update(offset: -value, source: sourceID)
                        }
                }
            }
        }
    }
}

/// 挂在 ScrollView 本身，用系统滚动几何驱动底栏折叠（iOS 18+）：
/// 只上报绝对偏移，收起/展开由阈值和是否回到顶部决定。
struct BeansScrollCollapseScrollModifier: ViewModifier {
    @State private var sourceID = UUID()

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content
                .onScrollGeometryChange(for: CGFloat.self) { geometry in
                    geometry.contentOffset.y + geometry.contentInsets.top
                } action: { _, offset in
                    BottomBarCollapseStore.shared.update(offset: offset, source: sourceID)
                }
        } else {
            content
        }
    }
}

/// 放在 ScrollView 内容的最顶上（一行就够）：用全局坐标读出内容被推上去多少，
/// 再交给 `BottomBarCollapseStore` 决定底栏要不要下沉。
/// 详情页这类滚动容器不用改结构、也不用 coordinateSpace，插一行就能接上。
struct BottomDockScrollProbe: ViewModifier {
    @State private var originY: CGFloat?
    @State private var sourceID = UUID()

    func body(content: Content) -> some View {
        content.background {
            GeometryReader { proxy in
                let y = proxy.frame(in: .global).minY
                Color.clear
                    .onAppear {
                        if originY == nil { originY = y }
                    }
                    .onChange(of: y) { newValue in
                        let base = originY ?? newValue
                        if originY == nil { originY = newValue }
                        BottomBarCollapseStore.shared.update(
                            offset: base - newValue,
                            source: sourceID
                        )
                    }
            }
        }
    }
}

extension View {
    /// 详情页一行接入：放在 ScrollView 内容最上面即可随滚动驱动底栏。
    func bottomDockScrollProbe() -> some View {
        modifier(BottomDockScrollProbe())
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

@available(iOS 26.0, *)
private struct MiniPlayerAccessoryModifier: ViewModifier {
    let isActive: Bool
    let isExploreTab: Bool
    let hidesPlayer: Bool
    let transitionNamespace: Namespace.ID
    let colorScheme: ColorScheme
    @ObservedObject private var bottomCollapse = BottomBarCollapseStore.shared
    @AppStorage("moumusic.tabBarMinimize") private var tabBarMinimizes = true

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if isActive && !hidesPlayer {
                    // Explore keeps the full transport visible while its
                    // search control expands; other tabs use the compact dock.
                    let collapsed = tabBarMinimizes && bottomCollapse.isCollapsed
                    if collapsed && isExploreTab {
                        // 精选页滑下去后：完整播放器 + 展开的搜索横条，
                        // 与旧系统折叠态的底部 dock 保持同一套观感。
                        VStack(spacing: 8) {
                            IOSMiniPlayerBar(presentation: .legacyOverlay)
                                .nowPlayingTransitionSource(in: transitionNamespace)
                                .environment(\.colorScheme, colorScheme)
                            ExploreSearchPill()
                                .environment(\.colorScheme, colorScheme)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                    } else {
                        IOSMiniPlayerBar(presentation: collapsed ? .collapsed : .legacyOverlay)
                            .nowPlayingTransitionSource(in: transitionNamespace)
                            .environment(\.colorScheme, colorScheme)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .transition(.opacity.combined(with: .move(edge: .bottom)))
                    }
                }
            }
            // 迷你条出现/消失（切歌、进出歌单详情链等）与自定义
            // dock 同一条弹簧，safeAreaInset 高度随之平滑收放。
            .animation(.spring(response: 0.38, dampingFraction: 0.9), value: isActive)
    }
}

/// iOS 26 发现页收起后的搜索横条。点击打开全站搜索。
private struct ExploreSearchPill: View {
    var body: some View {
        Button {
            Haptics.tap()
            NotificationCenter.default.post(name: .echoOpenSearch, object: nil)
        } label: {
            HStack(spacing: 9) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 17, weight: .semibold))
                Text("搜索歌曲、歌单或歌手")
                    .font(.system(size: 14, weight: .medium))
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 18)
            .frame(maxWidth: .infinity)
            .frame(height: 48)
            .compatGlass(interactive: true, in: Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 0.5))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("搜索音乐")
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
        /// 下沉态：跟底栏 tab 排在同一行里的窄胶囊（封面 + 歌名 + 暂停）。
        /// 参考视频里下沉态没有下一首；左右滑照样切歌。
        case docked

        var isInline: Bool { self == .inlineAccessory }
        /// 折叠态：最精简的迷你播放器（封面 + 歌名 + 播放/暂停）
        var isCompact: Bool { self == .collapsed }
        var isDocked: Bool { self == .docked }
        var drawsBackground: Bool { self == .legacyOverlay || self == .collapsed || self == .docked }
        /// 一条写死的高度，保证底栏换形态时这一行的总高不变。
        var fixedHeight: CGFloat? {
            switch self {
            case .legacyOverlay: return 52
            case .docked: return 52
            case .collapsed: return 44
            case .bottomAccessory, .inlineAccessory: return nil
            }
        }
    }

    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var bottomCollapse = BottomBarCollapseStore.shared
    @AppStorage("moumusic.miniPlayerSwipeTracks") private var swipeTracksEnabled = true
    let presentation: Presentation
    /// 底栏 dock 形变进度：0 是浮在底栏上方的整宽条，1 是落进
    /// 底栏行的窄胶囊。非空时内部布局（高度、封面尺寸/圆角、
    /// 下一首按钮宽度）随进度连续插值，同一个视图实例从头
    /// 到尾，内容不换一套、不淡出；为空时沿用 presentation 的
    /// 固定形态（系统 accessory 等旧路径）。
    var dockMorphProgress: CGFloat? = nil

    private var morph: CGFloat {
        min(max(dockMorphProgress ?? (presentation.isDocked ? 1 : 0), 0), 1)
    }

    private func lerp(_ from: CGFloat, _ to: CGFloat) -> CGFloat {
        from + (to - from) * morph
    }
    /// 整胶囊拖移切歌的跟手位移：玻璃胶囊（玻璃 + 封面 +
    /// 文字 + 控件）作为一个整体左右移动，松手过阈值整颗滑出
    /// 再装着新歌从另一侧滑入；不够阈值弹簧滑回原位。
    @State private var capsuleOffset: CGFloat = 0
    /// 切歌滑出/滑入进行中：期间忽略新拖动与控件点按，避免
    /// 排位错乱；底栏三态同时锁定，落定后解锁。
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
                        bottomCollapse.setMorphLocked(false)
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
                } else {
                    bottomCollapse.setMorphLocked(false)
                }
            }
            .onDisappear {
                commitGeneration += 1
                isCommittingDrag = false
                dragAxis = nil
                ignoreCurrentDrag = false
                capsuleOffset = 0
                bottomCollapse.setMorphLocked(false)
            }
    }

    @ViewBuilder
    private var playerBarSurface: some View {
        if presentation.drawsBackground {
            content
                // dock 形变时浮动态与下沉态同为 52pt 高，
                // 下沉后和 52pt 圆按钮/搜索球同高同线。
                .frame(height: dockMorphProgress != nil
                       ? 52
                       : presentation.fixedHeight)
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
    private var horizontalPadding: CGFloat {
        lerp(12, 9) + lerp(6, 3)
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
                        .frame(width: controlWidth, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.pressable)
                .accessibilityLabel(player.isPlaying ? "暂停" : "播放")

                if !presentation.isInline && !presentation.isCompact {
                    // 下一首不整颗消失：宽度随形变连续收窄到 0 并裁剪，
                    // 容器变窄时它被挤出去，而不是中途淡出换布局。
                    // 宽度里含原来它与暂停键之间的 2pt 间距。
                    Button(action: player.next) {
                        Image(systemName: "forward.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 38, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.pressable)
                    .accessibilityLabel("下一首")
                    .accessibilityHidden(morph > 0.5)
                    .frame(width: 40 * (1 - morph), height: 44, alignment: .trailing)
                    .clipped()
                    .opacity(1 - morph)
                    .allowsHitTesting(morph < 0.5)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onAppear { capsuleWidth = geo.size.width + horizontalPadding }
            .onChange(of: geo.size.width) { capsuleWidth = $0 + horizontalPadding }
        }
        .padding(.leading, lerp(12, 9))
        .padding(.trailing, lerp(6, 3))
        .padding(.vertical, 4)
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
            HStack(alignment: .top, spacing: lerp(8, 6)) {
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
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .contentShape(Rectangle())
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity)
        .frame(height: 44)
        .accessibilityLabel(nowPlayingAccessibilityLabel)
        .accessibilityHint("打开正在播放")
        .accessibilityAction(named: Text("上一首")) { slideToTrack(goNext: false) }
        .accessibilityAction(named: Text("下一首")) { slideToTrack(goNext: true) }
    }

    private var controlWidth: CGFloat {
        if presentation.isInline || presentation.isCompact { return 40 }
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
        if dockMorphProgress != nil {
            return AnyShape(RoundedRectangle(
                cornerRadius: lerp(Theme.Radius.small, 15),
                style: .continuous
            ))
        }
        return presentation.isCompact || presentation.isInline || presentation.isDocked
            ? AnyShape(Circle())
            : AnyShape(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
    }

    private var artworkSize: CGFloat {
        if presentation.isInline { return 28 }
        if presentation.isCompact { return 26 }
        return lerp(36, 30)
    }

    // 字号不随形变插值：逐帧改字号会让两行文字（含跑马灯测量）
    // 每帧重排，是收缩动画卡顿的来源之一；下沉后胶囊高 52pt，
    // 浮动态字号放得下，固定字号观感也更稳。
    private var titleUIFont: UIFont {
        .systemFont(ofSize: presentation.isInline ? 10
                    : (presentation.isCompact ? 12 : 13.5),
                    weight: .semibold)
    }

    private var artistUIFont: UIFont {
        .systemFont(ofSize: presentation.isInline ? 8
                    : (presentation.isCompact ? 9 : 10.5))
    }

    private var titleFont: Font {
        Font(titleUIFont)
    }

    private var artistFont: Font {
        Font(artistUIFont)
    }

    private var metadataSpacing: CGFloat {
        if presentation.isInline { return 6 }
        if presentation.isCompact { return 12 }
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
                    // 拖动期间锁定底栏三态：滚动不再触发下沉/展开
                    // 形变，胶囊跟手与底栏形变不打架。
                    bottomCollapse.setMorphLocked(true)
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
                    bottomCollapse.setMorphLocked(false)
                    return
                }
                if axis == .horizontal {
                    if swipeDragEnabled, !isCommittingDrag {
                        commitCapsuleDrag(
                            translation: dx,
                            predicted: value.predictedEndTranslation.width
                        )
                    } else if !isCommittingDrag {
                        bottomCollapse.setMorphLocked(false)
                    }
                    return
                }
                // 纵向手势先解锁三态，下滑收起/上滑展开照常触发。
                bottomCollapse.setMorphLocked(false)
                if capsuleOffset != 0 {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.9)) {
                        capsuleOffset = 0
                    }
                }
                // 下滑迷你播放器收起底栏：精选页会同时把搜索小球展开成横条。
                if dy > 26, !bottomCollapse.isCollapsed {
                    Haptics.tap()
                    bottomCollapse.collapseByUser()
                    return
                }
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
        bottomCollapse.setMorphLocked(false)
        withAnimation(.spring(response: 0.35, dampingFraction: 0.9)) {
            capsuleOffset = 0
        }
    }

    /// 整颗胶囊滑出 -> 切歌 -> 新胶囊从另一侧滑入落定。
    /// 滑出与滑入同方向（左滑切下一首：旧胶囊向左滑出、
    /// 新胶囊从右侧向左滑入），衔接连续；换内容全程在
    /// 屏外完成，落定瞬间不闪。全程锁定底栏三态，落定解锁。
    private func slideToTrack(goNext: Bool) {
        let hasNeighbor = goNext ? canGoNext : canGoPrevious
        guard swipeDragEnabled, !isCommittingDrag, hasNeighbor else { return }
        isCommittingDrag = true
        commitGeneration += 1
        let generation = commitGeneration
        bottomCollapse.setMorphLocked(true)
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
                bottomCollapse.setMorphLocked(false)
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

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let needed = (text as NSString).size(withAttributes: [.font: uiFont]).width
            ZStack(alignment: .leading) {
                if needed > width + 2 {
                    TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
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

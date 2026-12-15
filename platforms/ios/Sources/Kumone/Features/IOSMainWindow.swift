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
    @ObservedObject private var deviceReporter = DeviceReporter.shared
    @StateObject private var dockVisibility = BottomDockVisibilityStore.shared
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
    /// 播放页呈现期间（含收回动画）保持迷你栏挂载：zoom 源
    /// 登记在栏内封面上（#101），收回动画中途源被卸载
    /// 会让封面形变失效回退默认转场。showNowPlaying 变
    /// false 后延迟 0.7 秒再释放，覆盖收回动画时长。
    @State private var keepMiniPlayerMounted = false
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
    /// 搜索内点播武装：本次播放由搜索结果页或搜索内详情页
    /// 点播开始时置真，搜索页才出现迷你播放器且点播后
    /// 直接展开播放页；其他 tab 点播即清零（#94）。
    @State private var searchPlaybackArmed = false
    /// 搜索栈 pop 回根后的底栏保持隐藏窗口：pop 开始时
    /// 栈深立即归零，若同步放行底栏，系统会先呈现普通
    /// 底栏、待搜索呈现就绪后再形变为搜索条（#93 真机
    /// 底栏闪现数秒）；保持隐藏到搜索呈现就绪后再放行，
    /// 底栏直接以搜索条形态出现。
    @State private var searchTabBarHold = false
    @State private var searchHoldToken = 0
    @State private var searchOpenToken = 0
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
            // zoom 源存活守卫：呈现与收回动画期间迷你栏必须留在
            // 层级里（见 keepMiniPlayerMounted 注释）。
            // #103：守卫到期不再无条件翻状态——到期只在
            // 「释放会改变 accessory 显隐结果」时才释放，
            // 否则保留（结果相同、守卫无害），等结果相关
            // 变化（tab/武装/底栏隐藏/曲目）时由下方
            // onChange 释放。避免落位窗口内多一次状态
            // 翻转引发容器重估（#102 下一首键 +0.9s 单步
            // 翻转嫌疑：守卫 700ms 到期与翻转时刻对齐）。
            .onChange(of: player.showNowPlaying) { show in
                if show {
                    keepMiniPlayerMounted = true
                    logWindowBarEvent("挂载守卫置位")
                } else {
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(700))
                        if !player.showNowPlaying {
                            releaseMountGuardIfOutcomeChanged()
                            if keepMiniPlayerMounted {
                                logWindowBarEvent("挂载守卫到期保留")
                            }
                        }
                    }
                }
            }
            // 守卫延迟释放：无守卫结果变化时，若释放会改变
            // 显隐结果则释放（此时翻转与 genuine 显隐变化
            // 同步发生，系统形变收起栏体，非落位窗口）。
            .onChange(of: miniPlayerAccessoryActiveWithoutGuard) { _, _ in
                releaseMountGuardIfOutcomeChanged()
            }
            // accessory 显隐翻转留证（#103，与栏体出现/
            // 消失、守卫事件同类「迷你栏」日志对齐判读）。
            .onChange(of: miniPlayerAccessoryActive) { _, active in
                logWindowBarEvent("accessory 显隐翻转", detail: "active=\(active)")
            }
            // 搜索内点播：用户点播令牌递增且当前在搜索 tab
            // 时武装迷你栏（先挂载登记封面 zoom 源），随即
            // 展开播放页走封面源形变；收回落位到搜索页内
            // 的迷你栏。
            // 其他 tab 点播清零武装，搜索页不出现迷你栏。
            // 自动切歌不递增令牌，不会重复展开。
            .onChange(of: player.userPlayBeganToken) { _ in
                if selectedTab == .search {
                    searchPlaybackArmed = true
                    searchOpenToken += 1
                    let token = searchOpenToken
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(60))
                        guard token == searchOpenToken,
                              searchPlaybackArmed,
                              selectedTab == .search else { return }
                        player.showNowPlaying = true
                    }
                } else {
                    searchPlaybackArmed = false
                }
            }
            // 搜索栈深变化：push 后保持底栏隐藏；pop 回根后
            // 继续保持隐藏一小段时间，等系统搜索呈现就绪
            // 再放行，避免普通底栏先闪现再形变为搜索条。
            .onChange(of: searchPath.count) { count in
                searchHoldToken += 1
                if count > 0 {
                    searchTabBarHold = true
                } else {
                    let token = searchHoldToken
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(700))
                        if token == searchHoldToken {
                            searchTabBarHold = false
                        }
                    }
                }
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
            .alert("当前设备已被禁止使用 Cyanic。", isPresented: .constant(deviceReporter.isBlocked)) {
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
            .animation(.spring(response: 0.3, dampingFraction: 0.8), value: feedback.current)
    }

    /// 冷启动预热：主界面首帧出现后在根视图的 task 里异步执行，
    /// 不再有闪屏门控，冷启动直接渲染主界面。原启动协调器的
    /// 初始化全部保留——播放器运行时（音频会话等）同步启动，
    /// 服务器连接、账号会话恢复、会话刷新、首页预加载、音源
    /// 检查与搜索默认词预热各自在独立的后台任务里跑，彼此
    /// 独立、失败互不影响，与原预加载任务一一对应。原协调器
    /// 的在线探活只服务于闪屏文案，随闪屏一并删除；服务器
    /// 连接本身（MoumusicServerStore.start）保留。
    private func warmUpAfterFirstFrame() {
        guard !didWarmUp else { return }
        didWarmUp = true

        player.startRuntime()

        let account = self.account
        let settings = self.settings

        Task { @MainActor in
            _ = await MoumusicServerStore.shared.start()
        }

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
                // 与手机同走 zoom：源是 appContent 内的迷你栏，
                // 无源时系统自动回退默认呈现转场。
                appContent
                    .fullScreenCover(isPresented: $player.showNowPlaying) {
                        if #available(iOS 18.0, *) {
                            systemNowPlayingPresentation
                                .navigationTransition(
                                    .zoom(
                                        sourceID: NowPlayingTransitionID.surface,
                                        in: nowPlayingTransition
                                    )
                                )
                                .presentationContentInteraction(.scrolls)
                                .presentationBackground(.clear)
                                .statusBarHidden(true)
                        } else {
                            systemNowPlayingPresentation
                                .presentationBackground(.clear)
                                .statusBarHidden(true)
                        }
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
                    // 侧栏宽 232，用系统原生迷你栏（封面+歌名
                    // 歌手+播放/下一首）。双栏下播放页常驻右
                    // 栏，点按即回到唱片架；此处登记的 zoom 源
                    // 无目标承接（双栏不盖全屏播放页），无害。
                    MiniPlayerBar(
                        transitionID: NowPlayingTransitionID.surface,
                        transitionNamespace: nowPlayingTransition,
                        onExpand: { padShelfActive = true },
                        // 侧栏容器天然窄，恒展开布局（#100，
                        // 见 MiniPlayerBar.forceExpandedLayout）。
                        forceExpandedLayout: true
                    )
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
        // 展开/收回走系统 zoom 整栏源形变（#104 对齐
        // Apple Music 官方卡片缩放模型；#91 改回真全屏）：
        // fullScreenCover + navigationTransition(.zoom)，
        // matchedTransitionSource 登记在迷你栏根视图最外
        // 层（MiniPlayerBar 栏体末尾），系统以整栏帧为源
        // 框缩放播放卡——封面在卡内等比例连续缩放、收回
        // 时卡缩回栏框、栏内容被揭开即全在（官方逐帧对
        // 照）。#101 封面源已撤销：封面独立长大、收回时
        // 封面悬停大尺寸再 snap，与官方轨迹不符。整栏源
        // 此前失败的两个通道已关闭：快照状态不一致（#103
        // 内容恒定化）、backdrop 霜层洗淡（#102/#104 背景
        // 双向恒不透明）。命名空间 nowPlayingTransition 在
        // 本 View 层声明、源与目标共用同一实例与 ID
        // （NowPlayingTransitionID.surface，全软件唯一）；
        // 目标转场挂呈现根，三样式封面随卡同帧形变（队
        // 列内封面形变是播放页内部锚点机制，与本转场无
        // 关）。#90 的 sheet 顶部留黑边且状态栏可见，不是
        // 真全屏；fullScreenCover 下 presentationBackground
        // 透明，播放页背景自带恒不透明沉浸背景（#104：
        // 无玻璃承接层、无淡入重影期，底下页面与底栏在
        // 形变中不透出），落定后真全屏且状态栏隐藏。下
        // 滑收回走系统交互式 zoom（跟手拖拽驱动同一转场
        // 进度、卡片收缩回栏框、松手按速度/位置完成或回
        // 弹），顶部拖动条点按与左边缘手势经 dismiss()
        // 走 zoom 反向收回。
        // presentationContentInteraction(.scrolls)：内容区
        // 竖滑优先滚内容（队列/歌词），收回靠手柄、左边缘
        // 与顶边过滚，拖拽
        // 优先收回呈现，歌词滚动与收回的仲裁由系统处理
        // （歌词滚到顶继续下拉才收回）。目标转场直接挂在
        // 内容根上，不经环境值中转、不被条件修饰符包裹。
        // iPad 双栏嵌入与窄分屏全屏盖层不经此呈现。
        appContent
            .fullScreenCover(isPresented: $player.showNowPlaying) {
                systemNowPlayingPresentation
                    .navigationTransition(
                        .zoom(
                            sourceID: NowPlayingTransitionID.surface,
                            in: nowPlayingTransition
                        )
                    )
                    .presentationContentInteraction(.scrolls)
                    .presentationBackground(.clear)
                    .statusBarHidden(true)
            }
    }

    @ViewBuilder
    private var systemNowPlayingPresentation: some View {
        nowPlayingPresentation(
            usesSystemInteractiveDismissal: true,
            dismissAnimation: nil
        )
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

    /// 迷你播放器 accessory 是否显示：无当前歌曲、
    /// 设置/歌单详情链隐藏期间不出现。搜索 tab 内仅当
    /// 本次播放由搜索内点播开始（searchPlaybackArmed）
    /// 时出现——点播后展开播放页、收回落位到它；其余
    /// 情况搜索页不出现迷你栏，底部恒为搜索条形态。
    /// accessory 只有 TabView 层一份，门控按当前选中 tab 算。
    private var miniPlayerAccessoryActive: Bool {
        // 播放页呈现/收回动画期间强制保持挂载，保住 zoom 源；
        // 此时栏在播放页之下不可见，不影响各页隐藏口径。
        if keepMiniPlayerMounted { return player.hasCurrentTrack }
        return miniPlayerAccessoryActiveWithoutGuard
    }

    /// 无挂载守卫时的 accessory 显隐结果（#103 拆出，
    /// 供守卫释放判定与延迟释放 onChange 共用，口径
    /// 与拆分前 miniPlayerAccessoryActive 完全一致）。
    private var miniPlayerAccessoryActiveWithoutGuard: Bool {
        if selectedTab == .search {
            return player.hasCurrentTrack && searchPlaybackArmed
        }
        return player.hasCurrentTrack
            && !dockVisibility.dockHidden(for: selectedTab)
    }

    /// 守卫释放（#103）：仅当释放会改变显隐结果时才
    /// 翻 keepMiniPlayerMounted。结果不变时保留守卫
    /// （守卫下结果恒为 hasCurrentTrack，与无守卫结果
    /// 相等即无害），落位窗口内零状态翻转、同一实例
    /// 同一容器；结果相关变化发生时由 onChange 调用
    /// 本函数释放，翻转与 genuine 显隐变化同步。
    private func releaseMountGuardIfOutcomeChanged() {
        guard keepMiniPlayerMounted, !player.showNowPlaying else { return }
        if miniPlayerAccessoryActiveWithoutGuard != player.hasCurrentTrack {
            keepMiniPlayerMounted = false
            logWindowBarEvent("挂载守卫释放")
        }
    }

    /// 迷你栏实例/守卫诊断（#103）：类别「迷你栏」，
    /// 与 MiniPlayerBar 的栏体出现/消失、收回探针同
    /// 日志流，时间戳对齐判读落位窗口事件序。状态串
    /// 当前隔离域拼好，落盘只捕获 String（同
    /// MiniPlayerBar.logBarEvent 口径）。
    private func logWindowBarEvent(_ message: String, detail: String? = nil) {
        let state = "active=\(miniPlayerAccessoryActive) guard=\(keepMiniPlayerMounted) showing=\(player.showNowPlaying) tab=\(String(describing: selectedTab))"
        let fullDetail = detail.map { "\($0) | \(state)" } ?? state
        Task { @MainActor in
            DiagnosticLogStore.shared.append(
                level: .info, category: "迷你栏",
                message: message, detail: fullDetail)
        }
    }

    /// 某 tab 的系统底栏是否整组隐藏。搜索栈：pop 保持
    /// 窗口内恒隐藏；武装状态（搜索内点播后）放行底栏，
    /// 使迷你栏 accessory 能挂载并成为播放页 zoom 源/
    /// 收回落位点（底栏在搜索 tab 下以搜索条形态呈现）；
    /// 未武装时搜索栈任意深度隐藏，详情页不露底栏。
    private func dockChromeHidden(for tab: IOSTab) -> Bool {
        if tab == .search {
            // 武装且在详情深度：放行底栏供迷你栏挂载；
            // pop 回根的保持窗口优先于武装放行。
            if searchPlaybackArmed && !searchPath.isEmpty { return false }
            if searchTabBarHold { return true }
            if searchPlaybackArmed { return false }
            return dockVisibility.dockHidden(for: tab) || !searchPath.isEmpty
        }
        return dockVisibility.dockHidden(for: tab)
    }

    /// 系统底栏 + 滚动收缩（设置里的「滚动时收起底栏」开关控制）。
    /// 迷你播放器挂 TabView 层的 tabViewBottomAccessory：官方
    /// 文档的挂法就是链在 TabView 本身上，挂进各 tab 内容里
    /// 系统不认、真机完全不显示（#52 实测）。
    @available(iOS 26.0, *)
    private var iOS26TabInterface: some View {
        iOS26TabView
            .tabBarMinimizeBehavior(tabBarMinimizes ? .onScrollDown : .never)
            .modifier(MiniPlayerAccessoryGate(
                isActive: miniPlayerAccessoryActive,
                transitionNamespace: nowPlayingTransition,
                colorScheme: resolvedColorScheme,
                restoreSettled: player.launchRestoreSettled
            ))
            .animation(Animation.spring(response: 0.38, dampingFraction: 0.9),
                       value: miniPlayerAccessoryActive)
            .animation(AppAnimation.standard, value: player.hasCurrentTrack)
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
        // 迷你播放器 accessory 在 MiniPlayerAccessoryGate
        // 里同样恢复。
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
        // 设置页 / 歌单详情链期间整组隐藏系统底栏（accessory
        // 迷你播放器随底栏一起隐藏，且 accessory 内容另有
        // isActive 门控兜底）；push 的下级页由 appDestinations
        // 里的同名修饰符接力，保证整条链都不露底栏。
        .toolbar(dockChromeHidden(for: tab) ? .hidden : .automatic,
                 for: .tabBar)
        .background(Color.clear)
        // 把该 tab 的底栏隐藏状态注入栈内页面（含 push 的详情页）：
        // appDestinations 据此给下级页接力隐藏系统底栏。主窗口
        // 观察 dockVisibility，状态变化时这里重算、环境随之更新。
        // 搜索栈口径见 dockChromeHidden：未武装时任意深度
        // 隐藏且 pop 后保持隐藏到搜索呈现就绪，底栏直接以
        // 搜索条形态回来，不先闪现普通底栏。
        .environment(\.echoDockHidden, dockChromeHidden(for: tab))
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

// MARK: - Mini player accessory gate (bar body: Features/Player/MiniPlayerBar)

/// 把迷你播放器挂到 TabView 的 bottom accessory 上。显隐分
/// 两路：iOS 26.1+ 用 isEnabled 变体（系统负责出现/消失的
/// 形变，且空内容不会留一个空玻璃胶囊）；iOS 26.0 没有该
/// 变体，用基础版 + 条件内容（26.0 上空内容会整体塌陷）。
/// 部署目标 26.0，所以必须按可用性分流，不能直接用
/// isEnabled。
@available(iOS 26.0, *)
private struct MiniPlayerAccessoryGate: ViewModifier {
    @EnvironmentObject private var player: PlayerService
    let isActive: Bool
    let transitionNamespace: Namespace.ID
    let colorScheme: ColorScheme
    /// 冷启动续播恢复落定标记：落定瞬间重建栏体一次，
    /// 强制系统 accessory 重新呈现——首帧以无歌状态
    /// 挂载（isEnabled=false）后迟到翻转偶发不出现，
    /// 同步快照已让常态首帧即有歌，此重建覆盖首次
    /// 升级无快照的迟到恢复（#90 第 7 项）。
    let restoreSettled: Bool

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
        // 栏体为系统原生迷你栏（见
        // Features/Player/MiniPlayerBar.swift）：zoom 源登记
        // 在栏内封面上（#101），点按时封面形变展开为全屏
        // 播放页、下滑收回时页面收缩回封面；栏体布局判定
        // 只依容器宽（见 MiniPlayerBar.isInline），
        // expanded/inline 两态源 ID 一致。挂载层走本 Gate 的 isEnabled 分流
        // 与 miniPlayerAccessoryActive 门控（含呈现期间的
        // 源存活守卫）。宽度对齐：栏体根视图
        // frame(maxWidth: .infinity) 填满系统给 accessory
        // 的提议宽度，expanded 态下系统提议宽度即下方底栏
        // 胶囊宽度，故迷你栏左右端与底栏左右端对齐；
        // inline 态宽度由系统按内容定，不在此列。
        MiniPlayerBar(
            transitionID: NowPlayingTransitionID.surface,
            transitionNamespace: transitionNamespace,
            onExpand: { player.showNowPlaying = true }
        )
        .id(restoreSettled)
        .environment(\.colorScheme, colorScheme)
        // accessory 在 TabView 子树内，会吃到 TabView 的
        // 底栏蓝 tint；迷你播放器恢复品牌强调色保持原样。
        .tint(Theme.accent)
    }
}



#endif

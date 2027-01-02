import Combine
import Observation
import SwiftUI
#if os(iOS)
import UIKit
#endif

#if os(iOS)
public struct IOSMainWindow: View {
    // 根视图直读 @Observable 的 PlayerService（#139
    // 批 4）：按读追踪，根 body 只读切歌/时长/呈现/
    // 待导航等低频属性，progress（约
    // 2Hz）与歌词高亮等未读属性变化不触发根 body
    // 重算（TabView 结构+环 overlay 不陪跑）；队列
    // 与最近播放变化同样不触发根重算。
    // PlayerService 本体仍经 environment 注入子页，
    // 动作与稳定对象引用走计算属性直达单例。
    /// 根外观镜像（#138 P7）：根 body 只读外观与
    /// 「我的页沉浸背景」开关，经去重镜像订阅，
    /// SettingsManager 其余设置变化不再触发根
    /// body 重算。账号、QQ、反馈、壁纸、背景明暗、
    /// 收藏与本地歌单的观察已下沉到真正读取的
    /// 子视图（PadSidebarView、RootWallpaperLayer、
    /// MiniPlayerAccessoryView）；根只保留结构级
    /// 依赖（播放直读、外观镜像）与
    /// environment 注入（单例直达，不观察）。
    private var appearanceMirror = RootAppearanceMirror.shared
    private var player: PlayerService { PlayerService.shared }
    @AppStorage("moumusic.tabBarMinimize") private var tabBarMinimizes = true
    @AppStorage(AppAppearanceKeys.floatingEffects) private var floatingEffects = false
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
        appearanceMirror.appearance.colorScheme ?? systemColorScheme
    }

    /// 播放页呈现绑定：读直读 @Observable 的
    /// PlayerService（按读追踪），写回同一事实源。
    private var showNowPlayingBinding: Binding<Bool> {
        Binding(
            get: { player.showNowPlaying },
            set: { PlayerService.shared.showNowPlaying = $0 }
        )
    }

    /// 呈现绑定的追踪锚点（#139 批 4）：Binding 的 get
    /// 本身不登记 @Observable 追踪，presentationRoot
    /// body 显式读一次 showNowPlaying，保证其翻转时
    /// 根 body 重算并重读绑定（不依赖环 overlay 等
    /// 同伴读数兜底，删环也不会静默失效）。
    private var showNowPlayingAnchor: Bool { player.showNowPlaying }

    @State private var selectedTab: IOSTab = .home
    /// tab 切换过渡（fix184 C 版，用户 2026-12-20
    /// 22:24 改定）：淡化 + 方向微移，240ms——
    /// 进入页自方向侧小位移淡入落位（向右切自
    /// 右侧、向左切自左侧，方向按 tab 视觉顺序），
    /// 离开页快照淡出的同时反向小位移，曲线
    /// easeOutCubic（timingCurve 0.33/1/0.68/1，
    /// 与 C 版预览同曲线，位移量换算见
    /// tabIncomingDrift）。实现口径：有快照时快照
    /// 叠在进入页之上 1→0 淡出并微移、进入页
    /// 保持不透明只做位移变换——合成结果与双向
    /// 淡化 + 对向微移等价（A·(1−e)+B·e，位移
    /// 各按自身轨迹），且免整页组透明度的离屏
    /// 合成（fix176 掉帧根因之一）；位移只作用
    /// 于栈内层，每 tab 打底与共享背板不随位移、
    /// 始终铺满，位移露边只露同源背板（fix180）。
    /// 无快照宿主（iPad 双栏经 requestTab 的路
    /// 径）时进入页自身淡入 + 微移；iPad 侧栏直写
    /// selectedTab 的既有路径不走过渡（fix176
    /// 同此，非本次范围）。保留 fix176 性能治理：点选瞬
    /// 间截离开页快照（单纹理）、同帧提交选中；
    /// 过渡期经 TabTransitionGate 暂停图片预取
    /// 与进度发布放宽、玻璃面降级材质（见 Theme
    /// 的 tabTransitionActive）；底栏与迷你栏不
    /// 参与过渡（系统 TabView 层）；滚动位置与
    /// 页面状态由 TabView 原生保留；进入页过渡
    /// 期保持命中、快照叠层不拦截，首触不被吞；
    /// 减动效时直接切换。
    @State private var activeIncomingTab: IOSTab?
    @State private var incomingOpacity: Double = 1
    @State private var incomingOffsetX: CGFloat = 0
    @State private var transitionInFlight = false
    @State private var outgoingSnapshot: UIView?
    @State private var outgoingSnapshotFrame: CGRect = .zero
    // 快照只淡化不位移（fix186）：快照里烤入的
    // 壁纸与常驻背板像素对齐，淡化全程壁纸视觉
    // 静止；方向微移只由进入页内容层承担。
    @State private var snapshotOpacity: Double = 1
    @State private var tabTransitionTask: Task<Void, Never>?
    @State private var snapshotRegistry = TabSnapshotRegistry()
    @State private var lastPrimaryTab: IOSTab = .home
    @State private var homePath = NavigationPath()
    @State private var explorePath = NavigationPath()
    @State private var searchPath = NavigationPath()
    @State private var playlistsPath = NavigationPath()
    @State private var profilePath = NavigationPath()
    @State private var settingsPath = NavigationPath()
    @State private var sidebarPaths: [IOSTab: NavigationPath] = [:]
    /// 设置改走底部浮出 sheet（MeloX 形态），不再切到设置 tab 页。
    @State private var showSettingsSheet = false
    /// 插件管理直达 sheet（阶段4）：无插件空态的
    /// 「去插件管理」经 openPluginManager 环境动作
    /// 打开此 sheet。设置页的 SettingsPage 为文件
    /// 私有类型、SettingsSheetView 导航栈无 path
    /// 绑定，主窗口无法以 path 预推插件页，故以同
    /// 形态 sheet 直接承载设置二级页同款
    /// PluginManagerView（设置「插件」页即此视图）。
    @State private var showPluginManagerSheet = false
    /// 冷启动预热只跑一次（承接原启动协调器的 didStart 守卫）。
    @State private var didWarmUp = false
    /// 悬浮歌词 PiP 源层延后到首帧后挂载（fix166 冷
    /// 启动）：源层不可见（96x32、关命中），首帧前挂载
    /// 只增加首帧布局与 display layer 挂接成本；挂载
    /// 时机不影响悬浮歌词功能（monitor 任务照常运行，
    /// 源层在首帧后约一帧内补挂）。
    @State private var floatingLyricsSourceReady = false
    /// 首帧壳门（2027-01-02 scene-create 看门狗 .ips
    /// 465）：首个 scene 提交只出系统底色壳，完整根图
    /// （TabView 全 tab + 迷你栏 Menu 等深嵌套泛型）
    /// 在壳提交后的下一轮 runloop 再挂。原首帧
    /// _firstCommitBlock 内 Menu.body 触发 opaque type
    /// metadata 深解码 + dyld 协议一致性全扫描，iPad
    /// 19.52 秒超限被看门狗杀（无 jetsam、无自有帧）。
    @State private var rootContentReady = false
    /// 屏幕常亮协调器（#131）：根视图 @State 持有单例式实例再
    /// 注入环境，视图重建不丢常亮请求集合。
    @State private var screenAwakeCoordinator = ScreenAwakeCoordinator()

    public init() {}

    public var body: some View {
        rootContent
            .scrollIndicators(.hidden)
            .environment(player)
            .environment(AccountStore.shared)
            .environment(SettingsManager.shared)
            .environment(QQMusicSessionStore.shared)
            .environment(FeedbackCenter.shared)
            // MeloX 歌词体系的 @Observable 环境在 App 根注入一份（镜像
            // MeloX 在 App 根注入 AppSettings 的做法）：任何 sheet、
            // fullScreenCover、push 出的二级页都能读到，不再依赖各
            // 呈现点逐个补注入——漏一处就是 SwiftUI 环境缺失闪退。
            .environment(AppSettings.shared)
            .environment(screenAwakeCoordinator)
            .environment(player.meloPlayerStore)
            .environment(player.lyricsNotificationController)
            .environment(player.floatingLyricsController)
            .tint(AppAccent.blue.color)
            .overlay {
                if floatingEffects { FloatingEffectOverlay().allowsHitTesting(false) }
            }
            .preferredColorScheme(appearanceMirror.appearance.colorScheme)
            .modifier(EchoCustomFontModifier())
            .modifier(PluginInterfaceHost())
            .animation(reduceMotion ? nil : AppAnimation.smooth, value: appearanceMirror.appearance)
            // Login is exposed on a separate account page. It is metadata
            // synchronisation only; audio URLs still come exclusively from LX.
            .environment(\.openLogin, {
                requestTab(.profile)
                profilePath = NavigationPath()
                profilePath.append(Destination.accountSync)
            })
            .environment(\.openProfile, {
                requestTab(.profile)
                profilePath = NavigationPath()
            })
            .environment(\.openPluginManager, {
                showPluginManagerSheet = true
            })
            .task {
                // 冷启动错峰（#137 P6 + fix166）：.task 在
                // 首帧布局同窗启动，同步前缀只做档位排队，
                // 不做任何重活——字体注册由根修饰符
                // EchoCustomFontModifier 在首帧渲染前触达
                // AppFontStore 完成（首帧文字必需，保留）；
                // 听歌统计订阅与播放器运行时激活移入
                // startWarmUpTiers 的首帧后任务（订阅在
                // 续播自动起播前落定，不错过起播事件）。
                // 档位明细见 startWarmUpTiers。
                startWarmUpTiers()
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
                // 长时采样标注当前 tab（build130）。
                DiagnosticLogStore.shared.currentTabName = String(describing: newTab)
            }
            // MeloX floating lyrics: the PiP source layer lives at the app
            // root (96x32, hit-testing off); the controller's monitor task
            // keeps the floating window in sync, and a restoration request
            // (tapping the PiP window) reopens the player.
            .background(alignment: .topLeading) {
                if floatingLyricsSourceReady {
                    FloatingLyricsPictureInPictureSource(controller: player.floatingLyricsController)
                        .frame(width: 96, height: 32)
                        .allowsHitTesting(false)
                }
            }
            .task {
                await player.floatingLyricsController.monitor()
            }
            .task {
                // PiP 源层首帧后补挂（见 floatingLyricsSourceReady）。
                await StartupTiming.waitForFirstFrame()
                floatingLyricsSourceReady = true
            }
            .onChange(of: player.floatingLyricsController.restorationRequestID) { _ in
                player.showNowPlaying = true
                player.floatingLyricsController.completeRestoration(success: true)
            }
            .onChange(of: player.pendingDestination) { destination in
                guard let destination else { return }
                push(destination)
                player.pendingDestination = nil
            }
            .onChange(of: scenePhase) { phase in
                if phase != .active {
                    player.savePlaybackProgress()
                    // Sheet 析构崩溃防护（build-262 .ips）：
                    // Scene 销毁时 SheetBridge 析构连带
                    // UIKit assertion 访问已释放 unowned
                    // 对象 abort。转入 background 即主动
                    // 收起全部呈现并置空根绑定，不让
                    // 呈现状态活到 scene teardown。
                    // inactive 不收（控制中心/Face ID 等
                    // 短暂失活误关 sheet），background
                    // 必在 scene 销毁之前到达。
                    if phase == .background {
                        CrashCatcher.mark("存活确认（转后台）")
                        showSettingsSheet = false
                        showPluginManagerSheet = false
                        player.showNowPlaying = false
                        PresentationTeardownGuard.dismissAllPresented()
                    }
                    return
                }
                Task { @MainActor in
                    await AccountStore.shared.refreshForOpen()
                    await MusicSessionRefreshCoordinator.shared.refreshIfNeeded()
                    await CloudFavoriteStore.shared.refreshIfNeeded()
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIScene.didDisconnectNotification)) { _ in
                showSettingsSheet = false
                showPluginManagerSheet = false
                player.showNowPlaying = false
                PresentationTeardownGuard.dismissAllPresented()
            }
            .sheet(isPresented: $showSettingsSheet) {
                SettingsSheetView()
                    .scrollIndicators(.hidden)
            }
            .sheet(isPresented: $showPluginManagerSheet) {
                NavigationStack {
                    PluginManagerView()
                        .appDestinations()
                        .toolbar {
                            ToolbarItem(placement: .topBarLeading) {
                                Button {
                                    showPluginManagerSheet = false
                                } label: {
                                    Image(systemName: "xmark")
                                }
                                .accessibilityLabel("关闭插件管理")
                            }
                        }
                }
                .scrollIndicators(.hidden)
                .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
                .presentationDetents([.large])
                .presentationCornerRadius(32)
                .presentationDragIndicator(.hidden)
            }
            // 灵动岛播放进度环（#123）：挂主界面根层、四 tab
            // 之上；播放页全屏呈现时隐藏（播放页有自己的进度
            // 条），设置 sheet 与搜索全屏等模态由系统呈现层盖
            // 住根层 overlay、天然不出现。无当前歌曲或时长未知
            // （直播类）时整环隐藏，不编进度。操作反馈条
            // 已改挂窗口级最上层（FeedbackWindowController），
            // 绘制在常驻环之上且覆盖 sheet 与全屏呈现。
            .overlay(alignment: .top) {
                dynamicIslandRingOverlay
            }
            // iPad 迷你栏歌词/队列右侧抽屉（2027-01-02
            // 定版）：右侧滑出、无压暗背景（不铺 dimming
            // 层、抽屉外区域照常可点）、底边停在迷你栏
            // 上方不挡栏、系统液态玻璃材质。关闭走面板
            // ✕、迷你栏同键再点或右滑抽屉。
            .overlay(alignment: .bottomTrailing) {
                if let drawer = player.miniUtilityDrawer {
                    // AnyView 切断抽屉深嵌套泛型向根图传播
                    // （build-270 点歌词键崩，MetricKit 全
                    // 系统帧）；固定高度见 miniUtilityDrawer。
                    AnyView(miniUtilityDrawer(drawer))
                        // overlay 内容不继承链上 .environment
                        // 注入（.ips 476 EnvironmentValues 断言
                        // 根因），抽屉子树在此显式补齐。
                        .environment(player)
                        .environment(AppSettings.shared)
                        .environment(SettingsManager.shared)
                        .environment(AccountStore.shared)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
    }

    @ViewBuilder
    private func miniUtilityDrawer(_ drawer: RightPanel) -> some View {
        Group {
            switch drawer {
            case .lyrics:
                // .ips 476 定案：EnvironmentValues 断言崩。
                // LyricsPanel 用 @Environment(PlayerService.self)，
                // 而抽屉 overlay 挂在 .environment(player) 修饰
                // 链之后，overlay 内容是兄弟子树、拿不到注入，
                // 点开即 assertionFailure。QueuePanel 用
                // PlayerService.shared 故不崩。修法见 overlay
                // 处补注入，抽屉恢复。
                LyricsPanel(panelWidth: 420, drawerMode: true) {
                    withAnimation(.spring(response: 0.38, dampingFraction: 0.86)) {
                        player.miniUtilityDrawer = nil
                    }
                }
            case .queue:
                QueuePanel(panelWidth: 420, onClose: {
                    withAnimation(.spring(response: 0.38, dampingFraction: 0.86)) {
                        player.miniUtilityDrawer = nil
                    }
                }, drawerGlass: true)
            }
        }
        .frame(width: 420, height: 640)
        .shadow(color: .black.opacity(0.18), radius: 24, x: -6, y: 8)
        .padding(.trailing, 16)
        // 迷你栏上方：底距 96 高于迷你栏顶边，不挡栏。
        .padding(.bottom, 96)
    }

    /// 冷启动错峰（#137 P6）：原启动 6 项 + warmUp
    /// 五路并发改为分档启动，功能可用性时序语义
    /// 不变（每项仍在冷启动窗口内完成，只是先后
    /// 错开，互不抢主线程与连接池）：
    /// - 0 档（首帧必需，同步先行）：仅 AppFontStore
    ///   字体注册（经根修饰符在首帧渲染前完成，
    ///   首帧文字必需）与 PlayerService init 内的
    ///   单曲续播快照（迷你栏首帧在场）。听歌统计
    ///   订阅、播放器运行时激活（音频会话/引擎
    ///   接线/远程命令）与 PiP 源层挂载移首帧后
    ///   （fix166：原同步段占锚点→首帧约 400ms）。
    /// - 1 档（首帧后立即）：账号会话恢复；首页
    ///   加载延后 200ms（会话恢复先行，登录态更
    ///   新，首页磁盘快照已先行上屏不闪骨架）；
    ///   120Hz 强制刷新 300ms（首帧按默认刷新率
    ///   呈现，强制链接随后接管）；音质选择归一
    ///   400ms（用户改音质前必落地）。
    /// - 2 档（空闲延后）：会话刷新 800ms、云端
    ///   收藏同步 1000ms、LX 音源检查与自动备份
    ///   1200ms（备份内部仍先等本地库解码再判
    ///   恢复，顺序不变）、MetricKit 订阅
    ///   1800ms（诊断交付不依赖启动瞬间）。
    /// 各任务彼此独立、失败互不影响，与原预加载
    /// 任务一一对应。原协调器的在线探活只服务于
    /// 闪屏文案，随闪屏一并删除。
    private func startWarmUpTiers() {
        guard !didWarmUp else { return }
        didWarmUp = true

        // 启动降载档（2027-01-02 冷启动闪退）：低内存
        // 设备（3GB iPad 档位低，启动几秒即内存警告）
        // 或上次运行启动 25 秒内无存活确认就结束时，
        // 2 档非必需任务整体延后到首屏峰值之后，避免
        // 会话刷新/收藏同步/备份编码/缓存清扫与插件、
        // 账号、首页加载叠峰被 jetsam 杀掉。高档且上次
        // 正常结束时延时与原口径逐项一致。
        let degradedStartup = DeviceMemoryTier.current == .low
            || CrashCatcher.previousRunEndedEarly
        if degradedStartup {
            DiagnosticLogStore.shared.append(
                level: .info, category: "启动耗时",
                message: "启动降载档：非必需启动任务延后",
                detail: "内存档位 \(DeviceMemoryTier.current.label) · 上次启动早期结束 \(CrashCatcher.previousRunEndedEarly)",
                runCategory: .system, importance: .important)
            CrashCatcher.mark("启动降载档")
        }
        // 存活确认：活满 30 秒写面包屑，下次启动不误判
        // 早期死亡。
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(30))
            CrashCatcher.mark("存活确认（30秒）")
        }

        // 0 档（fix166）：播放器运行时激活与听歌统计
        // 订阅移首帧后——startRuntime 同步前缀只启动
        // 续播后台解码并排队激活（见 PlayerService）；
        // 订阅先于激活落定，续播自动起播事件不丢失。
        // PiP 源层同窗补挂。
        Task { @MainActor in
            await StartupTiming.waitForFirstFrame()
            ListeningStatsStore.shared.attach(player)
            player.startRuntime()
        }

        let account = AccountStore.shared

        Task { @MainActor in
            // 首帧先出：JSContext 构建与会话恢复链不与首帧
            // 布局抢主线程；首页快照已在 init 上屏，串行化
            // 不推迟可见内容。Plugin host first (Coda
            // startup order): enabled plugins register their
            // platforms before the account bootstrap reads
            // platform state; the account bridge installs
            // its arrival hook before bootstrap, which
            // triggers arrivals synchronously while plugins
            // start.
            await StartupTiming.waitForFirstFrame()
            PluginAccountBridge.shared.install()
            await PluginManager.shared.bootstrap()
            StartupTiming.markPluginReady()
            // fix241 冷启动未起播不起 LX 宿主（原 fix168
            // 随插件就绪立即预热）：日志实证冷启动首分钟
            // JS 爆发、没播也在烧。预热改由首次起播/
            // 进入队列面（PlayerService.refreshLXPreResolves）
            // 与解析入口（CodaChainSourceResolver）触发，
            // 首播解析路径有界重试兜底。
            // AccountStore.bootstrap 非幂等（完成即清
            // task）：HomeView 的双门可能已先行完成，
            // 此处守卫防冷启动内重复全量恢复。
            if !account.isBootstrapped {
                await account.bootstrap()
            }
            StartupTiming.markAccountReady()
            // 插件与账号都落定后再触发首页加载：登录态与
            // 插件路由一次到位，不再跑「内置轮 + 插件轮」
            // 两轮（键翻转触发的第二轮曾与会话恢复链抢
            // 同一条 JS 队列）。account.isLoggedIn 在
            // bootstrap 后读取，首轮即为最终键。
            // 推荐页双平台分区（wy/tx 各一个模型）：预载只喂对应模型
            // 自己的请求键与登录门，不再把全局 homeRecommendationPlatform
            // 塞进 HomeViewModel.shared（那已是网易云分区专用模型），
            // 避免把 QQ 的请求/快照串到网易云分区。
            let loggedIn = account.isLoggedIn
            let qqLoggedIn = QQMusicSessionStore.shared.isLoggedIn
            let wyHome = HomeViewModel.forPlatform(.wy)
            let txHome = HomeViewModel.forPlatform(.tx)
            // 与推荐页可见平台同口径：网易云已登录，或两侧都没登录时兜底加载网易云。
            let preloadWY = loggedIn || !qqLoggedIn
            if preloadWY, qqLoggedIn {
                async let wyLoad: Void = wyHome.load(
                    loggedIn: loggedIn, mode: .netease, platform: .wy)
                async let txLoad: Void = txHome.load(
                    loggedIn: loggedIn, mode: .lx, platform: .tx)
                _ = await (wyLoad, txLoad)
            } else if preloadWY {
                await wyHome.load(loggedIn: loggedIn, mode: .netease, platform: .wy)
            } else if qqLoggedIn {
                await txHome.load(loggedIn: loggedIn, mode: .lx, platform: .tx)
            }
        }

        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            HighRefreshController.shared.apply()
        }

        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(400))
            QualitySupport.normalizeSelection()
        }

        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(degradedStartup ? 8000 : 800))
            await MusicSessionRefreshCoordinator.shared.refreshIfNeeded()
        }

        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(degradedStartup ? 12000 : 1000))
            await CloudFavoriteStore.shared.refreshIfNeeded()
        }

        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(degradedStartup ? 20000 : 1200))
            AppDataBackupManager.shared.startAutomaticBackup()
        }

        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(degradedStartup ? 15000 : 1800))
            MetricKitDiagnostics.shared.start()
        }

        // 缓存维护档（fix199）：启动清扫回收死进程残留
        // （tmp 暂存、封面渲染临时文件、解密暂存、过期
        // 歌词/抓取结果）并复查音乐缓存上限；全程
        // utility 分离任务，不与首帧及续播恢复抢资源。
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(degradedStartup ? 30000 : 2500))
            await CacheMaintenance.runLaunchSweep()
        }

        // 电池用量归因（fix204）：与缓存维护同档启动，
        // 计数器只记数不记内容，启动不与首帧抢资源。
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(degradedStartup ? 10000 : 2500))
            BatteryUsageStore.shared.start()
        }
    }

    /// 首帧壳与完整根图二选一：壳只含底色，scene-create
    /// 首提交不求值任何 Menu/Tab 内容类型；壳 onAppear
    /// 后双 async 确保首提交已落屏再换完整图，换图提交
    /// 不再受 scene-create 19.52 秒线约束。完整图经
    /// AnyView 切断根层 opaque type 链，metadata 解码
    /// 不再自根一路递归到各 tab 深层泛型。
    @ViewBuilder
    private var rootContent: some View {
        if rootContentReady {
            AnyView(presentationRoot)
        } else {
            Color(uiColor: .systemBackground)
                .ignoresSafeArea()
                .onAppear {
                    DispatchQueue.main.async {
                        DispatchQueue.main.async {
                            CrashCatcher.mark("首帧壳已提交，挂完整根图")
                            rootContentReady = true
                        }
                    }
                }
        }
    }

    @ViewBuilder
    private var presentationRoot: some View {
        // 追踪锚点：读一次 showNowPlaying 登记依赖
        // （见 showNowPlayingAnchor 注释）。
        let _ = showNowPlayingAnchor
        // iPhone 与 iPad 统一走系统 TabView（iPad 配合
        // .sidebarAdaptable 呈现顶部悬浮胶囊 + 可折叠侧栏）
        // + 全宽悬浮迷你栏 + 全屏 zoom 播放页。
        zoomNowPlayingRoot
    }

    /// 灵动岛播放进度环（#123）：几何按安全区推导（见
    /// DynamicIslandRingLayout），环不拦截触摸；播放页呈现、
    /// 无当前歌曲、时长未知时不挂载。环内只观察 PlaybackClock，
    /// tick 不牵连整页重绘；显隐再叠一层播放状态门控（环内
    /// 读 clock.isPlaying，只在正在播放时显示，暂停隐藏）。
    @ViewBuilder
    private var dynamicIslandRingOverlay: some View {
        if AppSettings.shared.islandRingEnabled, player.currentTrack != nil, player.duration > 0, !player.showNowPlaying {
            // GeometryReader 不加 ignoresSafeArea：加了之后
            // safeAreaInsets 归零、灵动岛判定失效。改为读
            // insets 后用安全区相对坐标定位（环中心在安全区
            // 上方时 y 为负，SwiftUI 不裁剪、照常绘制）。
            GeometryReader { geo in
                dynamicIslandRing(geo: geo)
            }
            // 播放页 zoom 形变两端环淡入淡出，不硬切。
            .animation(Theme.Animation.standard, value: player.showNowPlaying)
        }
    }

    @ViewBuilder
    private func dynamicIslandRing(geo: GeometryProxy) -> some View {
        let appSettings = AppSettings.shared
        if let layout = DynamicIslandRingLayout.resolve(
            safeAreaTop: geo.safeAreaInsets.top,
            screenSize: CGSize(
                width: geo.size.width + geo.safeAreaInsets.leading + geo.safeAreaInsets.trailing,
                height: geo.size.height + geo.safeAreaInsets.top + geo.safeAreaInsets.bottom),
            pixelScale: UIScreen.main.scale,
            nativeWidth: UIScreen.main.nativeBounds.width,
            isPhone: UIDevice.current.userInterfaceIdiom == .phone,
            customEnabled: appSettings.islandRingCustomEnabled,
            customWidth: appSettings.islandRingWidth,
            customHeight: appSettings.islandRingHeight,
            customLineWidth: appSettings.islandRingLineWidth,
            offsetX: appSettings.islandRingOffsetX,
            offsetY: appSettings.islandRingOffsetY) {
            DynamicIslandProgressRing(layout: layout,
                                      duration: player.duration)
                // 切歌换 identity：新歌进度从头画，不从上一首
                // 的进度倒扫回来。
                .id(player.currentTrack?.playbackKey)
                .transition(.opacity)
                .position(x: geo.size.width / 2 + layout.centerXOffset,
                          y: layout.centerY - geo.safeAreaInsets.top)
        }
    }

    @ViewBuilder
    private var zoomNowPlayingRoot: some View {
        // 展开/收回走 iOS 系统 zoom 呈现：迷你栏封面
        // 为 matchedTransitionSource，播放页以
        // fullScreenCover + navigationTransition(.zoom)
        // 自封面缩放长成全屏，.resizes 提供下滑跟手收
        // 回；背景透明让 zoom 形变透出下层页面。播放
        // 页真全屏、隐藏状态栏（#103 布局基准口径）。
        // iPad 双栏嵌入不经此呈现（常驻播放页）。
        appContent
            .fullScreenCover(isPresented: showNowPlayingBinding) {
                nowPlayingPresentation()
                    .scrollIndicators(.hidden)
                    .presentationBackground(.clear)
                    .navigationTransition(
                        .zoom(
                            sourceID: playerTransitionID,
                            in: playerTransitionNamespace
                        )
                    )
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
    }

    private func nowPlayingPresentation() -> some View {
        IOSNowPlayingPresentation(
            isPresented: showNowPlayingBinding,
            onGestureLog: { detail in
                logWindowBarEvent("播放页手势", detail: detail)
            }
        ) {
            // 操作反馈条由窗口级反馈窗口呈现（覆盖播放页
            // 与其内歌手页），播放页内不再自带 toast 层。
            NowPlayingView()
                .environment(player)
                .environment(AccountStore.shared)
                .environment(SettingsManager.shared)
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
        // 过渡不透明打底（fix180）：与各 tab 导航容器
        // 背景同源的统一背板全屏垫在 TabView 之下，
        // 淡化微移期间进入页位移露边、页面透明
        // 区与快照微移露边只露这层同源背板，
        // 不露窗体底色，深浅两模式都不闪白/闪跳。
        .background {
            AppWallpaperBackdropView(resolvedColorScheme: resolvedColorScheme)
        }
        .background { TabSnapshotHostAnchor(registry: snapshotRegistry) }
        .overlay(alignment: .topLeading) { outgoingSnapshotOverlay }
        .environment(\.tabTransitionActive, transitionInFlight)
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
                    // 过渡在途时点当前 tab：淡到终点
                    // 收尾停在当前页，不回根；无过渡时
                    // 照常回根。
                    if transitionInFlight {
                        finishTabTransition(settle: true)
                    } else {
                        popToRoot(newValue)
                    }
                } else {
                    requestTab(newValue)
                }
            }
        )
    }

    /// C 版过渡参数（与预览 C 段对照）：时长
    /// 240ms、easeOutCubic；位移量按预览画布
    /// 宽 620px 对应屏宽 440pt 换算——进入页
    /// 起始位移 22px→16pt（取整 pt，偏差 <3%），
    /// 方向按 tab 视觉顺序（tabTransitionOrderIndex）。
    /// 离开页快照只淡化不位移（fix186）：壁纸背板
    /// 固定不动，方向感由进入页内容层微移承担。
    private var tabIncomingDrift: CGFloat { 16 }
    private var tabTransitionAnimation: Animation {
        .timingCurve(0.33, 1.0, 0.68, 1.0, duration: 0.24)
    }

    /// tab 视觉顺序（底栏自左向右）：搜索球在最
    /// 右；设置无底栏项（走 sheet），序号仅作
    /// 程序化切换的方向兜底。序号大者为右。
    private func tabTransitionOrderIndex(_ tab: IOSTab) -> Int {
        switch tab {
        case .home: return 0
        case .explore: return 1
        case .playlists: return 2
        case .profile: return 3
        case .search: return 4
        case .settings: return 5
        default: return 2
        }
    }

    private func tabOpacity(for tab: IOSTab) -> Double {
        if tab == activeIncomingTab { return incomingOpacity }
        return 1
    }

    private func tabOffsetX(for tab: IOSTab) -> CGFloat {
        if tab == activeIncomingTab { return incomingOffsetX }
        return 0
    }

    /// 切 tab 请求（底栏点选与程序化切换共用，
    /// fix184 C 版淡化 + 方向微移）：点选瞬间截
    /// 取离开页快照、同帧提交选中；进入页内容
    /// 层自方向侧位移淡入落位，快照只原地淡出
    /// （fix186：快照位移会带着烤入的壁纸一起
    /// 动，改只淡化——壁纸与常驻背板像素对齐，
    /// 淡化全程壁纸静止；进入页壁纸层经反向
    /// 抵消位移同样静止，见 tabStack）。有快照
    /// 时进入页保持不透明、由快照淡出揭示，合成
    /// 等价双向淡化；无快照时进入页自身淡入 +
    /// 微移。快速连点时取消在途段并以当前显示
    /// 页重新截快照。减动效或同 tab 时不走过渡
    /// （同 tab 由调用方回根/收尾）。
    private func requestTab(_ newValue: IOSTab) {
        if newValue == selectedTab {
            // 程序化切回当前 tab 且过渡在途：淡到
            // 终点收尾停在当前页（与底栏点回同处理）。
            if transitionInFlight {
                finishTabTransition(settle: true)
            }
            return
        }
        if newValue != .search { lastPrimaryTab = newValue }
        tabTransitionTask?.cancel()
        guard !reduceMotion else {
            finishTabTransition()
            selectedTab = newValue
            return
        }
        let from = selectedTab
        // 先截离开页快照再提交选中：快照为单纹理，
        // 淡出与微移只走合成层变换，不再让离开页
        // 整页参与逐帧合成。无叠层宿主（iPad 双栏）
        // 时快照为 nil，进入页自身淡入 + 微移。快速连点
        // 时旧叠层由 registry 在截取瞬间同步隐藏
        // （复核建议：只置状态为 nil 时 SwiftUI 更新
        // 未必已落到 UIKit 层，旧快照会被摄入新
        // 快照），截完恢复、随即被新快照换入。
        let hasSnapshot: Bool
        if let captured = snapshotRegistry.snapshot(for: from) {
            outgoingSnapshot = captured.view
            outgoingSnapshotFrame = captured.frame
            snapshotOpacity = 1
            hasSnapshot = true
        } else {
            outgoingSnapshot = nil
            hasSnapshot = false
        }
        // 方向按 tab 视觉顺序：向右切（目标序号
        // 大）进入页内容自右侧微移入；向左切镜像。
        // 快照不位移（fix186），方向只作用于进入页。
        let direction: CGFloat = tabTransitionOrderIndex(newValue) > tabTransitionOrderIndex(from) ? 1 : -1
        // 门控只在过渡真正起止时各记一次（复核
        // 建议）：快速连点不重复 begin，收尾只
        // end 一次，计数配平。
        if !transitionInFlight {
            TabTransitionGate.shared.begin()
        }
        transitionInFlight = true
        activeIncomingTab = newValue
        incomingOffsetX = direction * tabIncomingDrift
        // 有快照时进入页保持不透明（快照淡出揭示
        // 即双向淡化，免整页组透明度离屏合成）；
        // 无快照时进入页自身淡入（起始 0.001 而非
        // 0，保首帧命中不被透明度吞掉）。
        incomingOpacity = hasSnapshot ? 1 : 0.001
        selectedTab = newValue
        withAnimation(tabTransitionAnimation) {
            incomingOffsetX = 0
            incomingOpacity = 1
            snapshotOpacity = 0
        }
        tabTransitionTask = Task { @MainActor in
            // 240ms 动画后留 40ms 落定余量再撤快照。
            try? await Task.sleep(for: .milliseconds(280))
            guard !Task.isCancelled else { return }
            finishTabTransition()
        }
    }

    /// 过渡收尾：撤快照、位移与不透明度归位、
    /// 释放过渡门控（图片预取与进度发布恢复）。
    /// 自然结束（settle=false）时动画已在终点，
    /// 直接落定；被同 tab 点选打断（settle=true）
    /// 时先同曲线淡移至终点再撤快照，避免快照与
    /// 进入页同帧跳变。
    private func finishTabTransition(settle: Bool = false) {
        tabTransitionTask?.cancel()
        tabTransitionTask = nil
        guard settle, transitionInFlight, !reduceMotion else {
            clearTabTransitionState()
            return
        }
        withAnimation(tabTransitionAnimation) {
            incomingOffsetX = 0
            incomingOpacity = 1
            snapshotOpacity = 0
        }
        tabTransitionTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(280))
            guard !Task.isCancelled else { return }
            clearTabTransitionState()
        }
    }

    private func clearTabTransitionState() {
        tabTransitionTask?.cancel()
        tabTransitionTask = nil
        outgoingSnapshot = nil
        snapshotOpacity = 1
        incomingOffsetX = 0
        incomingOpacity = 1
        activeIncomingTab = nil
        // 与 requestTab 的 begin 配对（复核建议）：
        // 只有真正结束一段在途过渡才 end。
        if transitionInFlight {
            TabTransitionGate.shared.end()
        }
        transitionInFlight = false
    }

    /// 离开页快照叠层：与离开页栈同框、原地
    /// 淡出覆盖进入页（fix186 只淡化不位移，
    /// 快照里的壁纸与常驻背板对齐静止）；不拦
    /// 截命中——过渡期点按与滑动直接落进入页
    /// （复核建议：进入页不再关命中，首触不被
    /// 过渡窗口吞掉）。
    @ViewBuilder
    private var outgoingSnapshotOverlay: some View {
        if let snapshot = outgoingSnapshot {
            TabSnapshotView(snapshot: snapshot, registry: snapshotRegistry)
                .frame(width: outgoingSnapshotFrame.width,
                       height: outgoingSnapshotFrame.height)
                .offset(x: outgoingSnapshotFrame.minX,
                        y: outgoingSnapshotFrame.minY)
                .opacity(snapshotOpacity)
                .allowsHitTesting(false)
        }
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
                message: message, detail: fullDetail, runCategory: .interface)
        }
    }

    /// 系统底栏 + 滚动收缩（设置里的「滚动时收起底栏」
    /// 开关控制）。迷你播放器挂 TabView 层的系统
    /// tabViewBottomAccessory：无条件挂载，全部 tab
    /// （含搜索 tab）的任意深度页面常驻显示（#117），
    /// 未播歌时同样常驻空态迷你栏（用户 2026-12-29
    /// 拍板全局常驻）。容器上不挂任何显隐动画，落位帧
    /// 由系统容器几何直接决定。
    @available(iOS 26.0, *)
    private var iOS26TabInterface: some View {
        tabViewWithMiniPlayer
    }

    @available(iOS 26.0, *)
    @ViewBuilder
    private var tabViewWithMiniPlayer: some View {
        if UIDevice.current.userInterfaceIdiom == .pad {
            tabs
        } else {
            tabs
                .tabViewBottomAccessory {
                    miniPlayerBar()
                }
        }
    }

    @available(iOS 26.0, *)
    private var tabs: some View {
        iOS26TabView
            .tabBarMinimizeBehavior(tabBarMinimizes ? .onScrollDown : .never)
    }

    @ViewBuilder
    private func miniPlayerBar(padGlassCapsule: Bool = false) -> some View {
        // 墨色信号观察下沉到 accessory 子视图
        // （#138 P7）：详情/我的沉浸明暗变化只重算
        // 迷你栏，不再触发根 body 重算。
        MiniPlayerAccessoryView(
            selectedTab: selectedTab,
            resolvedColorScheme: resolvedColorScheme,
            transitionNamespace: playerTransitionNamespace,
            transitionID: playerTransitionID,
            padGlassCapsule: padGlassCapsule
        ) {
            // 兜底：空态不展开播放页（空态栏无展开入口，
            // 不登记 zoom 源；无曲目时不设 showNowPlaying）。
            guard player.hasCurrentTrack else { return }
            player.showNowPlaying = true
        }
    }

    @available(iOS 26.0, *)
    @ViewBuilder
    private var iOS26TabView: some View {
        if UIDevice.current.userInterfaceIdiom == .pad {
            padTabView
        } else {
            phoneTabView
        }
    }

    @available(iOS 26.0, *)
    private var phoneTabView: some View {
        TabView(selection: tabSelection) {
            coreTabs
        }
        .tint(.blue)
    }

    @available(iOS 26.0, *)
    private var padTabView: some View {
        TabView(selection: tabSelection) {
            coreTabs
            padLibrarySection
            padPlaylistsSection
        }
        .tint(.blue)
        .tabViewStyle(.sidebarAdaptable)
        .tabViewSidebarBottomBar {
            PadSidebarAccountFooter {
                requestTab(.profile)
                profilePath = NavigationPath()
            }
        }
    }

    @available(iOS 26.0, *)
    @TabContentBuilder<IOSTab>
    private var padLibrarySection: some TabContent<IOSTab> {
        TabSection("资料库") {
            Tab("歌手", systemImage: "music.mic", value: IOSTab.libraryArtists) {
                tabStack(.libraryArtists) {
                    LibraryView(initialSegment: .artists)
                }
            }
            Tab("专辑", systemImage: "square.stack", value: IOSTab.libraryAlbums) {
                tabStack(.libraryAlbums) {
                    LibraryView(initialSegment: .albums)
                }
            }
            Tab("歌单", systemImage: "music.note.list", value: IOSTab.libraryPlaylists) {
                tabStack(.libraryPlaylists) {
                    LibraryView(initialSegment: .playlists)
                }
            }
            Tab("已下载", systemImage: "arrow.down.circle", value: IOSTab.libraryDownloads) {
                tabStack(.libraryDownloads) {
                    LibraryView(initialSegment: .downloads)
                }
            }
            Tab("最近播放", systemImage: "clock", value: IOSTab.recents) {
                tabStack(.recents) {
                    RecentsView()
                }
            }
        }
        .tabPlacement(.sidebarOnly)
    }

    @available(iOS 26.0, *)
    @TabContentBuilder<IOSTab>
    private var padPlaylistsSection: some TabContent<IOSTab> {
        TabSection("播放列表") {
            Tab("我喜欢的音乐", systemImage: "heart.fill", value: IOSTab.likedSongs) {
                tabStack(.likedSongs) {
                    LikedSongsView()
                }
            }
            ForEach(LocalPlaylistStore.shared.playlists) { playlist in
                Tab(playlist.name, systemImage: "music.note.list",
                    value: IOSTab.localPlaylist(playlist.id)) {
                    tabStack(.localPlaylist(playlist.id)) {
                        LocalPlaylistDetailView(playlistID: playlist.id)
                    }
                }
            }
            ForEach(AccountStore.shared.createdPlaylists) { playlist in
                Tab(playlist.name, systemImage: "music.note.list",
                    value: IOSTab.neteasePlaylist(playlist.id)) {
                    tabStack(.neteasePlaylist(playlist.id)) {
                        PlaylistDetailView(playlistID: playlist.id)
                    }
                }
            }
            ForEach(AccountStore.shared.subscribedPlaylists) { playlist in
                Tab(playlist.name, systemImage: "music.note.list",
                    value: IOSTab.neteasePlaylist(playlist.id)) {
                    tabStack(.neteasePlaylist(playlist.id)) {
                        PlaylistDetailView(playlistID: playlist.id)
                    }
                }
            }
        }
        .tabPlacement(.sidebarOnly)
    }

    @available(iOS 26.0, *)
    @TabContentBuilder<IOSTab>
    private var coreTabs: some TabContent<IOSTab> {
        Tab("首页", systemImage: "house", value: .home) {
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

    /// 搜索横条（独立视图）请求打开全站搜索的通知入口。
    private var openSearchRequest: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onReceive(NotificationCenter.default.publisher(for: .echoOpenSearch)) { _ in
                openSearch()
            }
    }

    /// 资料库入口（「我的」页小球 / iPad 侧栏本地收藏）请求
    /// 打开资料库 tab 的通知入口：切到资料库并收起常驻播放页；
    /// 分段选择由 LibraryView 读 userInfo["segment"] 处理。
    private var openLibraryRequest: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onReceive(NotificationCenter.default.publisher(for: .echoOpenLibrary)) { _ in
                requestTab(.playlists)
            }
    }

    private func openSearch() {
        if selectedTab != .search {
            lastPrimaryTab = selectedTab
        }
        // 选中搜索 tab：系统搜索球随之形变为底部搜索条。
        // 查询清空由 SearchView 监听同一通知完成。
        // 经 requestTab 走同一套切换过渡（C 版淡化
        // + 方向微移，搜索球在最右、进入页自右
        // 侧微移入）。
        requestTab(.search)
    }

    private func closeSearch() {
        // 回到打开搜索前的主 tab，并把搜索栈清回根，下次打开
        // 搜索是干净的搜索页。切回经 requestTab 走
        // C 版过渡（目标在搜索左侧、进入页自左
        // 侧微移入）。
        let target = lastPrimaryTab
        requestTab(target)
        popToRoot(.search)
    }

    private func push(_ destination: Destination) {
        switch selectedTab {
        case .home: homePath.append(destination)
        case .explore: explorePath.append(destination)
        case .search: searchPath.append(destination)
        case .playlists: playlistsPath.append(destination)
        case .profile: profilePath.append(destination)
        case .settings: settingsPath.append(destination)
        default: sidebarPaths[selectedTab, default: NavigationPath()].append(destination)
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
        default: sidebarPaths[tab] = NavigationPath()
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
                // 非首屏 tab 懒建（scene-create 看门狗修）：
                // 未选中过的 tab 只出占位，不调用 content
                // 闭包、不求值其页面/Menu 类型；首次选中
                // 同帧激活并常驻（状态保留口径不变）。
                // 首页恒激活。深链先切 tab 再 append
                // destination，激活与 path 同帧落定。
                DeferredTabContent(isActive: tab == .home || selectedTab == tab) {
                    content()
                }
                    .appDestinations()
                    .background(FullScreenPopGestureInstaller())
                    .containerBackground(for: .navigation) {
                        // 壁纸背板抵消位移（fix186）：整栈
                        // 微移时容器壁纸反向等量位移，
                        // 屏幕上纹丝不动；露边带由栈外
                        // 同源静态背板补齐（同图同框）。
                        RootWallpaperLayer(resolvedColorScheme: resolvedColorScheme)
                            .ignoresSafeArea()
                            .allowsHitTesting(false)
                            .offset(x: -tabOffsetX(for: tab))
                    }
                    // 底栏选中色走系统蓝（TabView .tint(.blue)），
                    // 页面内控件（含 push 的详情页）恢复品牌
                    // 强调色，不被底栏蓝覆盖。
                    .tint(Theme.accent)
            }
            // 各 tab 滚动内容底部留白（2026-12-31）：
            // 迷你栏常驻悬浮（iPad overlay / iPhone
            // accessory），滑到底最后一行不被迷你栏
            // 遮挡。只加 scrollContent 边距，不缩
            // 非滚动布局，迷你栏常驻口径不变。
            .contentMargins(
                .bottom,
                UIDevice.current.userInterfaceIdiom == .pad ? 88 : 72,
                for: .scrollContent)
            .environment(\.detailTopBarInset, proxy.safeAreaInsets.top)
            // 背板抵消位移注入栈内（fix186）：页面级
            // 壁纸/封面渐变背板（「我的」页、搜索页）
            // 据此反向抵消整栈微移，背板静止、内容
            // 照常过渡；非进入页恒 0。
            .environment(\.tabBackdropCounterOffsetX, -tabOffsetX(for: tab))
            // 快照锚点：登记本栈的 UIKit 宿主视图，
            // 切 tab 时据此截取离开页快照（fix176）。
            .background { TabSnapshotAnchor(tab: tab, registry: snapshotRegistry) }
            // tab 切换过渡（fix184 C 版）：进入页整栈
            // （根页+已 push 详情页）自方向侧位移
            // 淡入落位（渲染变换，合成成本只剩图层
            // 变换与玻璃背板，玻璃另经 tabTransitionActive
            // 降级材质）；壁纸背板层不跟随位移
            // （fix186：容器壁纸与页面级背板反向抵消
            // 位移、快照只淡化，壁纸全程静止）；有
            // 快照时进入页保持不透明、由快照叠层淡
            // 出揭示（等价双向淡化），无快照时进入
            // 页自身淡入。不重建视图、不触发重拉、
            // 滚动位置保留；过渡期进入页保持命中
            // （复核建议：关命中会吞掉切换后首触），
            // 快照叠层本身不拦截；底栏与迷你栏在
            // TabView 层不受影响。
            .opacity(tabOpacity(for: tab))
            .offset(x: tabOffsetX(for: tab))
        }
        // 导航栏背景走系统默认：顶部透明、滚动时系统毛玻璃，
        // 大标题折叠后的小标题由系统放在导航栏行，天然避开灵动岛。
        .modifier(SoftScrollEdgeModifier())
        // 底栏与迷你播放器在全部 tab 的任意深度页面常驻
        // 显示（#117）：不在栈根或 push 页上做任何 tabBar
        // 隐藏，系统底栏与 accessory 由 TabView 层统一呈现。
        // 每 tab 自带未位移打底（fix180 复核 L1）：位移
        // 作用在栈内层，本层背景不随位移，过渡中段快照
        // 与进入页边缘之间的露边带只露同源背板，与
        // TabView 宿主是否透明无关。
        .background {
            AppWallpaperBackdropView(resolvedColorScheme: resolvedColorScheme)
        }
        .overlay(alignment: .bottom) {
            if UIDevice.current.userInterfaceIdiom == .pad {
                // 系统原生液态玻璃胶囊（glassEffect）：
                // iPad 无 tabViewBottomAccessory，底栏
                // 迷你栏以 overlay 形态挂系统玻璃胶囊，
                // 栏内不自绘任何底。胶囊在 accessory
                // 子视图内施加（padGlassCapsule），使
                // 详情明暗 colorScheme 注入能套在
                // glassEffect 外层、系统玻璃自己适配。
                // 未播歌时同样常驻空态迷你栏（2026-12-29）。
                miniPlayerBar(padGlassCapsule: true)
                    // 键盘弹出时迷你栏留底部原位被键盘盖住，
                    // 不随键盘安全区上移（2026-12-29 用户令）。
                    .ignoresSafeArea(.keyboard, edges: .bottom)
            }
        }
    }

    private func binding(for tab: IOSTab) -> Binding<NavigationPath> {
        switch tab {
        case .home: return $homePath
        case .explore: return $explorePath
        case .search: return $searchPath
        case .playlists: return $playlistsPath
        case .profile: return $profilePath
        case .settings: return $settingsPath
        default:
            return Binding(
                get: { sidebarPaths[tab] ?? NavigationPath() },
                set: { sidebarPaths[tab] = $0 }
            )
        }
    }
}

/// iPad 侧栏歌单条目（根导航与侧栏共用）。
private struct PadPlaylistItem: Identifiable {
    let id: String
    let name: String
    let destination: Destination
}

/// iPad 侧栏折叠钮（侧栏内与全屏悬浮共用）。
private struct PadSidebarToggleButton: View {
    @Binding var collapsed: Bool
    let animation: Animation

    var body: some View {
        Button {
            Haptics.tap()
            withAnimation(animation) {
                collapsed.toggle()
            }
        } label: {
            Image(systemName: collapsed ? "chevron.right" : "chevron.left")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(PadSidebarPalette.handleIcon)
                .frame(width: 28, height: 28)
                .background(PadSidebarPalette.handle,
                            in: RoundedRectangle(cornerRadius: Theme.Radius.thumb, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: Theme.Radius.thumb, style: .continuous)
                        .strokeBorder(.white.opacity(0.08), lineWidth: 1)
                        .allowsHitTesting(false)
                }
                .shadow(color: .black.opacity(0.45), radius: 9, y: 6)
                .frame(width: 52, height: 52)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(collapsed ? "展开功能栏" : "隐藏功能栏")
    }
}

/// iPad 侧栏（#138 P7 观察下沉）：账号头像、平台
/// 歌单、收藏计数与本地歌单只在本视图读取，观察
/// 随之收进本视图，根 body 不再因账号/收藏/本地
/// 歌单变化重算。导航动作经绑定与回调回根执行，
/// 呈现与交互口径不变。
private struct PadSidebarView: View {
    @Binding var selectedTab: IOSTab
    @Binding var padPlayerActive: Bool
    @Binding var padSidebarCollapsed: Bool
    @Binding var showSearch: Bool
    @Binding var showSettingsSheet: Bool
    @Binding var playlistsPath: NavigationPath
    @Binding var profilePath: NavigationPath
    let transitionNamespace: Namespace.ID
    let transitionID: String
    let layoutAnimation: Animation
    let onOpenPlaylist: (PadPlaylistItem) -> Void
    let onOpenFavorite: (FavoriteCollection) -> Void

    private var account = AccountStore.shared
    private var settings = SettingsManager.shared
    private var qqMusic = QQMusicSessionStore.shared
    private var favorites = FavoritesStore.shared
    private var localPlaylists = LocalPlaylistStore.shared
    /// 当前平台（非网易云）的账号歌单，侧栏随平台切换。
    @State private var padPlatformPlaylists: [PadPlaylistItem] = []

    private var padHomePlatform: LXCatalogPlatform {
        settings.homeRecommendationMode == .netease ? .wy : settings.homeRecommendationPlatform
    }

    private var padAvatarURL: URL? {
        let avatar: String?
        switch padHomePlatform {
        case .wy: avatar = account.isLoggedIn ? account.profile?.avatarUrl : nil
        case .tx: avatar = qqMusic.isLoggedIn ? qqMusic.avatarURL : nil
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

    /// 本机收藏的歌单，与手机歌单页的「收藏的歌单」是同一份数据。
    private var favoritePlaylists: [FavoriteCollection] {
        favorites.items.filter { $0.kind == .playlist }
    }

    init(
        selectedTab: Binding<IOSTab>,
        padPlayerActive: Binding<Bool>,
        padSidebarCollapsed: Binding<Bool>,
        showSearch: Binding<Bool>,
        showSettingsSheet: Binding<Bool>,
        playlistsPath: Binding<NavigationPath>,
        profilePath: Binding<NavigationPath>,
        transitionNamespace: Namespace.ID,
        transitionID: String,
        layoutAnimation: Animation,
        onOpenPlaylist: @escaping (PadPlaylistItem) -> Void,
        onOpenFavorite: @escaping (FavoriteCollection) -> Void
    ) {
        self._selectedTab = selectedTab
        self._padPlayerActive = padPlayerActive
        self._padSidebarCollapsed = padSidebarCollapsed
        self._showSearch = showSearch
        self._showSettingsSheet = showSettingsSheet
        self._playlistsPath = playlistsPath
        self._profilePath = profilePath
        self.transitionNamespace = transitionNamespace
        self.transitionID = transitionID
        self.layoutAnimation = layoutAnimation
        self.onOpenPlaylist = onOpenPlaylist
        self.onOpenFavorite = onOpenFavorite
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.none) {
            HStack(spacing: Theme.Spacing.lg) {
                // 当前平台裸图标：不套圆底，primaryText 即
                // Color.primary，深浅随 App 内切换同步变化。
                PlatformGlyph(platform: padHomePlatform, size: 24)
                    .foregroundStyle(PadSidebarPalette.primaryText)
                    .frame(width: 32, height: 32)
                    .accessibilityLabel(padHomePlatform.displayName)

                Spacer(minLength: Theme.Spacing.none)

                Button {
                    Haptics.tap()
                    padPlayerActive = false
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
            .padding(.horizontal, Theme.Spacing.micro)
            .frame(height: 52)
            .padding(.bottom, Theme.Spacing.xl)

            padSidebarCard
        }
        .task(id: padPlaylistKey) {
            await loadPadPlatformPlaylists()
        }
    }

    private var padSidebarCard: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.none) {
            HStack {
                Text("音乐")
                    .font(AppFont.font(size: 26, weight: .bold))
                    .foregroundStyle(PadSidebarPalette.primaryText)
                Spacer(minLength: Theme.Spacing.none)
                PadSidebarToggleButton(collapsed: $padSidebarCollapsed, animation: layoutAnimation)
            }
            .padding(.horizontal, Theme.Spacing.page)
            .padding(.top, Theme.Spacing.section)
            .padding(.bottom, Theme.Spacing.xl)

            // 中间功能项与歌单可能超出屏幕高度，允许单独滚动。
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: Theme.Spacing.none) {
                    ForEach(IOSMainWindow.tabItems) { item in
                        padNavItem(title: item.title, icon: item.icon,
                                   active: !padPlayerActive && selectedTab == item.tab) {
                            selectedTab = item.tab
                            padPlayerActive = false
                        }
                    }

                    padNavItem(title: "搜索", icon: "magnifyingglass", active: showSearch) {
                        showSearch = true
                    }

                    Rectangle()
                        .fill(PadSidebarPalette.separator)
                        .frame(height: 0.5)
                        .padding(.horizontal, Theme.Spacing.page)
                        .padding(.vertical, Theme.Spacing.xl)

                    padSidebarSection("收藏") {
                        padSidebarLink(title: "我的收藏", icon: "heart.text.square",
                                       active: false) {
                            // 本地收藏并入资料库：切到资料库 tab
                            // 并通知其切到歌单分段，不再单独 push
                            // .collections。通知延一拍发，等资料库
                            // 页挂载订阅后再送达，首访不丢。
                            selectedTab = .playlists
                            padPlayerActive = false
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
                            .padding(.horizontal, Theme.Spacing.section)
                            .padding(.bottom, Theme.Spacing.sm)
                    }

                    padSidebarSection("歌单") {
                        padSidebarLink(title: "所有歌单", icon: "music.note.list",
                                       active: !padPlayerActive && selectedTab == .playlists && playlistsPath.isEmpty) {
                            selectedTab = .playlists
                            padPlayerActive = false
                            // Return from a previously opened detail instead of restoring
                            // that NavigationStack when the section root is selected again.
                            playlistsPath = NavigationPath()
                        }
                        padSidebarLink(title: "我喜欢的音乐", icon: "heart.fill",
                                       active: false) {
                            onOpenPlaylist(PadPlaylistItem(id: "local-liked", name: "我喜欢的音乐",
                                                           destination: .likedSongs))
                        }
                        ForEach(localPlaylists.playlists) { playlist in
                            padSidebarLink(title: playlist.name, icon: "music.note",
                                           active: false) {
                                onOpenPlaylist(PadPlaylistItem(id: playlist.id.uuidString, name: playlist.name,
                                                               destination: .localPlaylist(playlist.id)))
                            }
                        }
                        if sidebarPlaylists.isEmpty {
                            Text("暂无已同步歌单")
                                .font(AppFont.font(size: 12.5))
                                .foregroundStyle(PadSidebarPalette.secondaryText)
                                .padding(.horizontal, Theme.Spacing.section)
                                .padding(.vertical, Theme.Spacing.xs)
                        } else {
                            ForEach(sidebarPlaylists) { playlist in
                                padSidebarLink(title: playlist.name, icon: "music.note",
                                               active: false) {
                                    onOpenPlaylist(playlist)
                                }
                            }
                        }
                        if !favoritePlaylists.isEmpty {
                            Text("收藏的歌单")
                                .font(AppFont.font(size: 11, weight: .semibold))
                                .foregroundStyle(PadSidebarPalette.secondaryText)
                                .padding(.horizontal, Theme.Spacing.section)
                                .padding(.top, Theme.Spacing.lg)
                                .padding(.bottom, Theme.Spacing.micro)
                            ForEach(favoritePlaylists) { item in
                                padSidebarLink(title: item.name, icon: "bookmark",
                                               active: false) {
                                    onOpenFavorite(item)
                                }
                            }
                        }
                    }

                    padSidebarSection("播放列表") {
                        padSidebarLink(title: "最近播放", icon: "clock.arrow.circlepath",
                                       active: false) {
                            padPlayerActive = false
                            selectedTab = .profile
                            profilePath = NavigationPath()
                            profilePath.append(Destination.recents)
                        }
                    }
                }
            }

            VStack(spacing: Theme.Spacing.sm) {
                padNavItem(title: "设置", icon: "gearshape",
                           active: showSettingsSheet) {
                    showSettingsSheet = true
                }
                // iPad 分栏没有底部 dock，侧栏这条迷你播放器就是
                // 迷你条本体：与底栏同口径常驻显示，未播歌时
                // 也显示空态迷你栏（2026-12-29）。
                // 侧栏宽 232，用系统原生迷你栏（封面+歌
                // 名歌手+播放/下一首；侧栏不在 accessory
                // 内、placement 为 nil，恒展开布局）。
                // 双栏下播放页常驻右栏，点按即回到播放
                // 页；双栏不走 zoom 呈现，封面源登记
                // 无害。
                MiniPlayerBar(
                    artworkTransitionID: transitionID,
                    artworkTransitionNamespace: transitionNamespace,
                    onExpand: { padPlayerActive = true }
                )
            }
            .padding(.bottom, Theme.Spacing.xl)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(PadSidebarPalette.panel,
                    in: RoundedRectangle(cornerRadius: Theme.Radius.sheet, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.sheet, style: .continuous))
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
        default: return "none"
        }
    }

    private func loadPadPlatformPlaylists() async {
        switch padHomePlatform {
        case .tx:
            guard qqMusic.isLoggedIn,
                  let lists = try? await OfficialCollectionsService.accountPlaylists(platform: .tx) else {
                guard !Task.isCancelled else { return }
                padPlatformPlaylists = []
                return
            }
            guard !Task.isCancelled else { return }
            padPlatformPlaylists = lists.prefix(5).map {
                PadPlaylistItem(id: "tx-\($0.id)", name: $0.name,
                                destination: .lxPlaylist(source: .tx, id: $0.id))
            }
        default:
            guard !Task.isCancelled else { return }
            padPlatformPlaylists = []
        }
    }

    private func padSidebarSection<Content: View>(
        _ title: String,
        @ViewBuilder _ content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
            HStack(spacing: Theme.Spacing.xs) {
                Text(title)
                    .font(AppFont.font(size: 12.5, weight: .semibold))
                    .foregroundStyle(PadSidebarPalette.secondaryText)
                Spacer(minLength: Theme.Spacing.none)
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(PadSidebarPalette.secondaryText.opacity(0.7))
            }
            .padding(.horizontal, Theme.Spacing.page)
            .padding(.bottom, Theme.Spacing.xs)

            content()
        }
        .padding(.bottom, Theme.Spacing.lg)
    }

    private func padNavItem(title: String, icon: String, active: Bool,
                            action: @escaping () -> Void) -> some View {
        Button {
            Haptics.tap()
            action()
        } label: {
            HStack(spacing: Theme.Spacing.xl) {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 22)
                Text(title)
                    .font(AppFont.font(size: 15, weight: .semibold))
                    .lineLimit(1)
                Spacer(minLength: Theme.Spacing.none)
            }
            .foregroundStyle(active ? PadSidebarPalette.accent
                                    : PadSidebarPalette.primaryText.opacity(0.78))
            .padding(.horizontal, Theme.Spacing.xl)
            .frame(height: 40)
            .background {
                RoundedRectangle(cornerRadius: Theme.Radius.thumb, style: .continuous)
                    .fill(active ? PadSidebarPalette.accentFill : Color.clear)
            }
            .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.thumb, style: .continuous))
        }
        .buttonStyle(.plain)
        .padding(.horizontal, Theme.Spacing.md)
        .accessibilityLabel(title)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private func padSidebarLink(title: String, icon: String, active: Bool,
                                action: @escaping () -> Void) -> some View {
        Button {
            Haptics.tap()
            action()
        } label: {
            HStack(spacing: Theme.Spacing.lg) {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 18)
                Text(title)
                    .font(AppFont.font(size: 13.5))
                    .lineLimit(1)
                Spacer(minLength: Theme.Spacing.none)
            }
            .foregroundStyle(active ? PadSidebarPalette.accent
                                    : PadSidebarPalette.primaryText.opacity(0.66))
            .padding(.horizontal, Theme.Spacing.lg)
            .frame(height: 30)
            .background {
                RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous)
                    .fill(active ? PadSidebarPalette.accentFill : Color.clear)
            }
            .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))
        }
        .buttonStyle(.plain)
        .padding(.horizontal, Theme.Spacing.lg)
        .accessibilityLabel(title)
    }

}

/// 根外观镜像（#138 P7）：只镜像根 body 真正读
/// 的两项设置（外观、「我的页沉浸背景」开关），
/// 经发布者去重订阅——SettingsManager 其余数十
/// 项设置变化不再触发根 body 重算。主题切换
/// 语义不变：外观变化经镜像在同一主线程
/// 序内到达根，主题切换呈现不变。
@MainActor
@Observable
final class RootAppearanceMirror {
    static let shared = RootAppearanceMirror()

    private(set) var appearance: AppAppearance
    private(set) var profileImmersiveBackground: Bool
    /// 强调色镜像（#139 批 2）：根 tint 读本值注册
    /// 追踪，强调色切换经镜像到达根并重渲染，
    /// 等价旧 objectWillChange.send() 的全量刷新。
    private(set) var accentRawValue: String

    private init() {
        let settings = SettingsManager.shared
        appearance = settings.appearance
        profileImmersiveBackground = settings.profileImmersiveBackground
        accentRawValue = settings.accentRawValue
        observeSettings()
    }

    /// SettingsManager 为 @Observable（#139）：旧两路
    /// $publisher sink 改 withObservationTracking
    /// 续订，赋值前全等守卫等价 removeDuplicates。
    private func observeSettings() {
        withObservationTracking {
            let settings = SettingsManager.shared
            _ = settings.appearance
            _ = settings.profileImmersiveBackground
            _ = settings.accentRawValue
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let settings = SettingsManager.shared
                if self.appearance != settings.appearance {
                    self.appearance = settings.appearance
                }
                if self.profileImmersiveBackground != settings.profileImmersiveBackground {
                    self.profileImmersiveBackground = settings.profileImmersiveBackground
                }
                if self.accentRawValue != settings.accentRawValue {
                    self.accentRawValue = settings.accentRawValue
                }
                self.observeSettings()
            }
        }
    }
}

/// 根壁纸层（#138 P7 观察下沉）：静态壁纸只在
/// 本层读取，观察收进本视图；壁纸切换动画
/// 随层内状态驱动（原根 appContent 的同值动画
/// 迁入本层，呈现不变）。
private struct RootWallpaperLayer: View {
    let resolvedColorScheme: ColorScheme

    init(resolvedColorScheme: ColorScheme) {
        self.resolvedColorScheme = resolvedColorScheme
    }

    var body: some View {
        // 统一背板（fix180）：深色模式壁纸叠深色压罩，
        // 与 tab 过渡打底、「我的」页壁纸对齐背景同源
        // 同呈现，四 tab 明暗同口径。
        AppWallpaperBackdropView(resolvedColorScheme: resolvedColorScheme)
    }
}

/// 迷你栏 accessory（#138 P7 观察下沉）：详情页
/// 沉浸明暗、报告页背景明暗、「我的」页沉浸明暗
/// 与沉浸开关只在本视图读取，墨色翻转只重算迷你
/// 栏。判定优先级（G6）：当前可见详情页沉浸明暗
/// 最优先，其次报告页取色背景明暗（2026-12-19
/// 迷你栏适配，报告页 push 详情时详情信号在上），
/// 再回落「我的」tab 沉浸背景，最后回落 App 外观。
private struct MiniPlayerAccessoryView: View {
    let selectedTab: IOSTab
    let resolvedColorScheme: ColorScheme
    let transitionNamespace: Namespace.ID
    let transitionID: String
    /// iPad overlay 形态：系统玻璃胶囊在本视图内
    /// 施加，详情明暗注入套其外层（见 body）。
    /// iPhone accessory 由系统容器供胶囊，恒 false。
    let padGlassCapsule: Bool
    let onExpand: () -> Void

    /// 当前可见详情页沉浸背景明暗（G6）：详情页在
    /// TabView accessory 之外发布，迷你栏读栈顶
    /// 信号同步墨色。信号定义与发布见
    /// ArtistDetailStyle 的 DetailBackdropLightState。
    private var detailBackdrop = DetailBackdropLightState.shared
    /// 听歌报告页取色背景明暗（2026-12-19）：报告页
    /// 在 accessory 之外发布其背景底部区域明度，迷你
    /// 栏在报告页可见时按报告页实际背景翻转墨色与
    /// 玻璃外观，不再回落「我的」页封面信号。信号
    /// 定义与发布见 ListeningReportPage 的
    /// ReportBackdropLightState。
    private var reportBackdrop = ReportBackdropLightState.shared
    /// 「我的」页沉浸背景明暗（与页面前景同源信号）：
    /// 迷你栏在 TabView 层不在页面环境子树内，靠它
    /// 在我的 tab + 沉浸开时同步翻转墨色（#125）。
    private var profileBackdrop = ProfileBackdropLightState.shared
    private var appearanceMirror = RootAppearanceMirror.shared

    /// 我的 tab + 沉浸背景开启时，迷你栏实际背景
    /// 就是当前曲封面：墨色与玻璃外观跟随封面明暗
    /// （与我的页前景同一信号、同一阈值），亮封面
    /// 翻深色字、暗封面白字（#125）；其余情况保持
    /// App 外观。
    private var profileBackdropActive: Bool {
        selectedTab == .profile && appearanceMirror.profileImmersiveBackground
    }

    /// 「我的」页背板实际明暗（fix180）：沉浸背景开
    /// 时背板明暗与 App 模式同族——深色恒深色背板、
    /// 浅色恒浅色背板（壁纸对齐或封面压暗/提亮），
    /// 迷你栏同口径判定，不读封面原始明暗信号，
    /// 过渡瞬间不残留异族墨色。
    private var profileBackdropIsLight: Bool {
        profileBackdropActive && resolvedColorScheme == .light
    }

    private var miniPlayerColorScheme: ColorScheme {
        if let detailIsLight = detailBackdrop.topIsLight {
            return detailIsLight ? .light : .dark
        }
        if let reportIsLight = reportBackdrop.topIsLight {
            return reportIsLight ? .light : .dark
        }
        return profileBackdropActive
            ? (profileBackdropIsLight ? .light : .dark)
            : resolvedColorScheme
    }

    private var miniPlayerInk: Color {
        if let detailIsLight = detailBackdrop.topIsLight {
            return detailIsLight ? .black : .white
        }
        if let reportIsLight = reportBackdrop.topIsLight {
            return reportIsLight ? .black : .white
        }
        return profileBackdropActive
            ? (profileBackdropIsLight ? .black : .white)
            : .primary
    }

    init(
        selectedTab: IOSTab,
        resolvedColorScheme: ColorScheme,
        transitionNamespace: Namespace.ID,
        transitionID: String,
        padGlassCapsule: Bool = false,
        onExpand: @escaping () -> Void
    ) {
        self.selectedTab = selectedTab
        self.resolvedColorScheme = resolvedColorScheme
        self.transitionNamespace = transitionNamespace
        self.transitionID = transitionID
        self.padGlassCapsule = padGlassCapsule
        self.onExpand = onExpand
    }

    @ViewBuilder
    private var bar: some View {
        MiniPlayerBar(
            artworkTransitionID: transitionID,
            artworkTransitionNamespace: transitionNamespace,
            ink: miniPlayerInk
        ) {
            onExpand()
        }
    }

    var body: some View {
        // 栏体为系统原生迷你栏（见
        // Features/Player/MiniPlayerBar.swift）。
        // accessory 在 TabView 子树内，会吃到
        // TabView 的底栏蓝 tint 与系统外观；迷你栏
        // 恢复品牌强调色与 App 内外观，我的页沉浸
        // 时改随封面明暗（#125）。iPad 的系统玻璃
        // 胶囊在此施加、明暗注入套在 glassEffect
        // 外层，玻璃与墨色同吃详情明暗、无自绘层；
        // 几何与原 overlay 处一致（660×60、底距
        // 18、横距 24）。
        Group {
            if padGlassCapsule, #available(iOS 26.0, *) {
                bar
                    .frame(maxWidth: 660)
                    .frame(height: 60)
                    .glassEffect(.regular.interactive(), in: Capsule())
                    .shadow(color: .black.opacity(0.16), radius: 18, y: 6)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 18)
            } else {
                bar
            }
        }
        .environment(\.colorScheme, miniPlayerColorScheme)
        .tint(Theme.accent)
        .animation(Theme.Animation.smooth, value: miniPlayerInk)
        .animation(Theme.Animation.smooth, value: miniPlayerColorScheme)
    }
}

/// 非首屏 tab 懒建容器：未激活只出透明占位，content
/// 闭包不调用；激活后常驻。body 经 AnyView 擦除，
/// 切断 tab 页面深嵌套 opaque type 向根图的传播
/// （scene-create 看门狗 metadata 解码链）。
private struct DeferredTabContent<Content: View>: View {
    let isActive: Bool
    @ViewBuilder let content: () -> Content
    @State private var activated = false

    var body: some View {
        Group {
            if activated || isActive {
                AnyView(content())
            } else {
                Color.clear
            }
        }
        .onChange(of: isActive) { _, active in
            if active { activated = true }
        }
        .onAppear {
            if isActive { activated = true }
        }
    }
}

enum IOSTab: Hashable {
    case home, explore, search, playlists, profile, settings
    case libraryArtists, libraryAlbums, libraryPlaylists, libraryDownloads, recents
    case likedSongs
    case localPlaylist(UUID)
    case neteasePlaylist(Int)
}

private struct PadSidebarAccountFooter: View {
    let onTap: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    private var account = AccountStore.shared
    private var qqMusic = QQMusicSessionStore.shared

    private var displayName: String {
        let neteaseName = account.profile?.nickname
        let qqName = qqMusic.profileName
        if let neteaseName, !neteaseName.isEmpty, let qqName, !qqName.isEmpty {
            return "\(neteaseName) · \(qqName)"
        }
        if let neteaseName, !neteaseName.isEmpty { return neteaseName }
        if let qqName, !qqName.isEmpty { return qqName }
        return "我的账号"
    }

    private var subtitleText: String {
        var parts: [String] = []
        if account.hasAuthCookie { parts.append("网易云") }
        if qqMusic.isLoggedIn { parts.append("QQ 音乐") }
        return parts.isEmpty ? "点击登录音乐平台" : parts.joined(separator: " / ")
    }

    private var avatarURL: URL? {
        if let raw = account.profile?.avatarUrl, let url = raw.resizedImageURL(96) {
            return url
        }
        if let raw = qqMusic.avatarURL, let url = URL(string: raw) {
            return url
        }
        return nil
    }

    var body: some View {
        Button {
            Haptics.tap()
            onTap()
        } label: {
            HStack(spacing: Theme.Spacing.md) {
                Group {
                    if let avatarURL {
                        CachedAsyncImage(url: avatarURL, maxPixelSize: 96)
                            .aspectRatio(contentMode: .fill)
                    } else {
                        Circle()
                            .fill(Color.secondary.opacity(0.18))
                            .overlay {
                                Image(systemName: "person.fill")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(.secondary)
                            }
                    }
                }
                .frame(width: 34, height: 34)
                .clipShape(Circle())

                VStack(alignment: .leading, spacing: 2) {
                    Text(displayName)
                        .font(AppFont.font(size: 14, weight: .semibold))
                        .foregroundStyle(colorScheme == .dark ? Color.white : Color.black)
                        .lineLimit(1)
                    Text(subtitleText)
                        .font(AppFont.font(size: 11.5))
                        .foregroundStyle((colorScheme == .dark ? Color.white : Color.black).opacity(0.62))
                        .lineLimit(1)
                }

                Spacer(minLength: 0)
            }
            .padding(.horizontal, Theme.Spacing.sm)
            .padding(.vertical, Theme.Spacing.xs)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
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
        .init(tab: .home, title: "首页", icon: "house"),
        .init(tab: .explore, title: "发现", icon: "dot.radiowaves.left.and.right"),
        .init(tab: .playlists, title: "资料库", icon: "music.note.square.stack.fill"),
        .init(tab: .profile, title: "我的", icon: "person.crop.circle"),
    ]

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

// MARK: - tab 过渡快照（fix176）

/// 离开页快照登记表：每个 tab 栈登记一个 UIKit
/// 锚点视图（与栈同框），切 tab 时截取窗口快照
/// 并裁剪到锚点框，作为离开页的单纹理替身原地
/// 淡出（fix186 不位移，壁纸静止）；叠层宿主锚点
/// 提供裁剪框的坐标换算基准。
/// 快照走 window.snapshotView（GPU 图层拷贝），
/// 成本一次、远低于离开页整页逐帧合成。
@MainActor
private final class TabSnapshotRegistry {
    /// 弱引用锚点（复核建议）：栈拆除后旧锚点
    /// 不滞留，dismantle 时再显式注销。
    private struct WeakAnchor {
        weak var view: UIView?
    }

    private var anchors: [IOSTab: WeakAnchor] = [:]
    private weak var overlayHost: UIView?
    /// 在途快照叠层容器：快速连点重截时同步
    /// 隐藏再拍，避免旧快照被摄入新快照。
    private weak var overlayView: UIView?

    func registerAnchor(_ view: UIView, for tab: IOSTab) {
        anchors[tab] = WeakAnchor(view: view)
    }

    func unregisterAnchor(_ view: UIView, for tab: IOSTab) {
        if anchors[tab]?.view === view {
            anchors[tab] = nil
        }
    }

    func registerHost(_ view: UIView) {
        overlayHost = view
    }

    func unregisterHost(_ view: UIView) {
        if overlayHost === view {
            overlayHost = nil
        }
    }

    func registerOverlay(_ view: UIView) {
        overlayView = view
    }

    func unregisterOverlay(_ view: UIView) {
        if overlayView === view {
            overlayView = nil
        }
    }

    /// 截取指定 tab 当前显示内容的快照：窗口快照
    /// 裁剪到该栈锚点框（状态栏/底栏/迷你栏在框
    /// 外不入镜）。无宿主（iPad 双栏）、锚点不在
    /// 窗口或锚点处于隐藏层级（非当前显示栈）时
    /// 返回 nil，调用方退化为进入页自身淡入 + 微移。
    func snapshot(for tab: IOSTab) -> (view: UIView, frame: CGRect)? {
        guard let host = overlayHost,
              let anchor = anchors[tab]?.view,
              let window = anchor.window
        else { return nil }
        var probe: UIView? = anchor
        while let current = probe {
            if current.isHidden || current.alpha < 0.01 {
                return nil
            }
            probe = current.superview
        }
        let frameInWindow = anchor.convert(anchor.bounds, to: window)
        guard frameInWindow.width > 0, frameInWindow.height > 0 else { return nil }
        let overlay = overlayView
        let overlayWasHidden = overlay?.isHidden ?? true
        overlay?.isHidden = true
        let windowSnapshot = window.snapshotView(afterScreenUpdates: true)
        overlay?.isHidden = overlayWasHidden
        guard let windowSnapshot else { return nil }
        let container = UIView(frame: frameInWindow)
        container.clipsToBounds = true
        container.isUserInteractionEnabled = false
        windowSnapshot.frame = CGRect(
            x: -frameInWindow.minX,
            y: -frameInWindow.minY,
            width: window.bounds.width,
            height: window.bounds.height
        )
        container.addSubview(windowSnapshot)
        return (container, window.convert(frameInWindow, to: host))
    }
}

/// tab 栈快照锚点：透明、关命中，仅登记宿主视图。
private struct TabSnapshotAnchor: UIViewRepresentable {
    let tab: IOSTab
    let registry: TabSnapshotRegistry

    final class Coordinator {
        let registry: TabSnapshotRegistry
        var tab: IOSTab

        init(registry: TabSnapshotRegistry, tab: IOSTab) {
            self.registry = registry
            self.tab = tab
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(registry: registry, tab: tab)
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        registry.registerAnchor(view, for: tab)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.tab = tab
        registry.registerAnchor(uiView, for: tab)
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
        coordinator.registry.unregisterAnchor(uiView, for: coordinator.tab)
    }
}

/// 快照叠层宿主锚点：与叠层同框，登记坐标基准。
private struct TabSnapshotHostAnchor: UIViewRepresentable {
    let registry: TabSnapshotRegistry

    final class Coordinator {
        let registry: TabSnapshotRegistry

        init(registry: TabSnapshotRegistry) {
            self.registry = registry
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(registry: registry)
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        registry.registerHost(view)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        registry.registerHost(uiView)
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
        coordinator.registry.unregisterHost(uiView)
    }
}

/// 快照叠层视图：承载 registry 截取的裁剪快照
/// 容器；新快照到来时换入（旧快照随容器释放）。
/// 容器向 registry 登记自身，快速连点重截时
/// 由 registry 同步隐藏（复核建议）。
private struct TabSnapshotView: UIViewRepresentable {
    let snapshot: UIView
    let registry: TabSnapshotRegistry

    final class Coordinator {
        let registry: TabSnapshotRegistry

        init(registry: TabSnapshotRegistry) {
            self.registry = registry
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(registry: registry)
    }

    func makeUIView(context: Context) -> UIView {
        let container = UIView()
        container.isUserInteractionEnabled = false
        container.clipsToBounds = true
        registry.registerOverlay(container)
        return container
    }

    func updateUIView(_ container: UIView, context: Context) {
        registry.registerOverlay(container)
        guard container.subviews.first != snapshot else { return }
        container.subviews.forEach { $0.removeFromSuperview() }
        snapshot.frame = container.bounds
        snapshot.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.addSubview(snapshot)
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
        coordinator.registry.unregisterOverlay(uiView)
    }
}

/// Scene 拆除前收起全部 UIKit 呈现（sheet /
/// fullScreenCover / alert 均为 presented VC）：
/// 自每个 window 的 root 起沿 presented 链递归
/// 无动画 dismiss，最深层先关，避免 SheetBridge
/// 在 scene teardown 析构时连带 assertion abort。
enum PresentationTeardownGuard {
    @MainActor
    static func dismissAllPresented() {
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows {
                dismissPresentedChain(from: window.rootViewController)
            }
        }
    }

    @MainActor
    private static func dismissPresentedChain(from viewController: UIViewController?) {
        guard let viewController else { return }
        if let presented = viewController.presentedViewController {
            dismissPresentedChain(from: presented)
            presented.dismiss(animated: false)
        }
        for child in viewController.children {
            dismissPresentedChain(from: child)
        }
    }
}

#endif

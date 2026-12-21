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
    // 武装 token/待导航等低频属性，progress（约
    // 2Hz）与歌词高亮等未读属性变化不触发根 body
    // 重算（TabView 结构+环 overlay+accessory 门控
    // 不陪跑）；队列与最近播放变化同样不触发根重算。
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
    /// 迷你栏封面形变标识（fix206 起 overlay 卡片形
    /// 变不再使用系统 zoom 的 matchedTransitionSource，
    /// 标识保留供迷你栏与侧栏的既有参数链）。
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
    /// iPad 双栏：右侧默认常驻播放页，点左侧功能项才换成对应页面。
    @State private var padPlayerActive = true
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
    /// 屏幕常亮协调器（#131）：根视图 @State 持有单例式实例再
    /// 注入环境，视图重建不丢常亮请求集合。
    @State private var screenAwakeCoordinator = ScreenAwakeCoordinator()

    // MARK: - fix206 overlay 卡片形变转场（路线 B spike）

    /// overlay 卡片是否挂载（形变开始挂载、收起落位后
    /// 卸载）。意图源仍是 player.showNowPlaying：真→挂
    /// 载并展开，假→收起动画后卸载。
    @State private var nowPlayingOverlayMounted = false
    /// 形变进度模型值（0=迷你栏形态，1=全屏）。动画期
    /// 由 NowPlayingMorphCard 的 animatableData 插值出
    /// 逐帧呈现值；拖动期直接写模型值跟手。
    @State private var nowPlayingProgress: CGFloat = 0
    /// 展开/收起模型混合（1=展开时序、0=收起时
    /// 序）：方向切换时短时过渡，反抓不跳变。
    @State private var nowPlayingDirectionBlend: CGFloat = 1
    @State private var nowPlayingPhase: NowPlayingTransitionPhase = .idle
    /// accessory 与迷你封面的最新上报帧（全局坐标），
    /// 形变起手时快照为源帧。底栏常态/滚动收缩两态
    /// 各报各的实际帧，不做位置推算。
    @State private var nowPlayingAccessoryFrame: CGRect = .zero
    @State private var nowPlayingMiniArtworkFrame: CGRect = .zero
    /// 本次形变的源帧快照（全局坐标）：展开时取最新
    /// 上报，收起时刷新为当前上报（落位对准当前底栏
    /// 形态）。
    @State private var nowPlayingSourceCardFrame: CGRect = .zero
    @State private var nowPlayingSourceArtworkFrame: CGRect = .zero
    @State private var nowPlayingSourceIsFallback = false
    /// 播放页上报的封面目标几何（全局坐标）。
    @State private var nowPlayingArtworkTarget: NowPlayingArtworkTargetGeometry?
    /// 形变动画的起始记录：中途反抓时据此求当前视觉
    /// 进度（贝塞尔曲线求值），不跳变。
    @State private var nowPlayingAnimationStart: NowPlayingAnimationRecord?
    @State private var nowPlayingDragStartProgress: CGFloat = 0
    @State private var nowPlayingDragSamples: [(time: Date, translationY: CGFloat)] = []
    @State private var nowPlayingExpandTask: Task<Void, Never>?
    /// 状态栏隐藏延迟标记：卡片长过半程（盖住顶部）
    /// 后才隐藏，避免形变起手状态栏先闪没。
    @State private var nowPlayingStatusBarHiddenFlag = false
    @State private var nowPlayingStatusBarTask: Task<Void, Never>?
    @State private var nowPlayingFrameProbe = NowPlayingTransitionFrameProbe()
    /// overlay 单元素封面的图（同步种子 + 高清升级，
    /// rank：128=1、768=2、1500=3）。
    @State private var nowPlayingMorphArtwork: (image: PlatformImage, rank: Int, key: String)?
    /// 复刻迷你栏层的墨色/外观快照（形变起手时按迷你
    /// 栏同优先级命令式读取，不登记观察）。
    @State private var nowPlayingReplicaInk: Color = .primary
    @State private var nowPlayingReplicaScheme: ColorScheme = .dark
    /// overlay 容器（安全区）全局帧与安全区边距：拖
    /// 动门几何换算用，容器挂载后由 onGeometryChange
    /// 更新。播放层按安全区尺寸布局，与原
    /// fullScreenCover 的安全区口径一致（#103 布局
    /// 基准不漂移）。
    @State private var nowPlayingContainerGlobalFrame: CGRect = .zero
    @State private var nowPlayingContainerInsets: EdgeInsets = EdgeInsets()

    public init() {}

    public var body: some View {
        presentationRoot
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
            .tint((AppAccent(rawValue: appearanceMirror.accentRawValue) ?? .red).color)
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
                padPlayerActive = false
                requestTab(.profile)
                profilePath = NavigationPath()
                profilePath.append(Destination.accountSync)
            })
            .environment(\.openProfile, {
                padPlayerActive = false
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
                padPlayerActive = false
                push(destination)
                player.pendingDestination = nil
            }
            .onChange(of: scenePhase) { phase in
                if phase != .active {
                    player.savePlaybackProgress()
                    return
                }
                Task { @MainActor in
                    await AccountStore.shared.refreshForOpen()
                    await MusicSessionRefreshCoordinator.shared.refreshIfNeeded()
                    await CloudFavoriteStore.shared.refreshIfNeeded()
                }
            }
            .sheet(isPresented: $showSettingsSheet) {
                SettingsSheetView()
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
        let settings = SettingsManager.shared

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
            // LX 宿主预热随插件就绪立即并行启动（fix168）：
            // 此前预热被压到首页加载完成后 +600ms，冷启动
            // 后首播仍撞上未预热的宿主；解析路径已有界
            // 重试兜底，预热提前只与账号恢复的网络等待
            // 重叠，不与首帧布局抢主线程。
            LXHostCoordinator.shared.warmUp()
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
            await HomeViewModel.shared.load(
                loggedIn: account.isLoggedIn,
                mode: settings.homeRecommendationMode,
                platform: settings.homeRecommendationPlatform
            )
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
            try? await Task.sleep(for: .milliseconds(800))
            await MusicSessionRefreshCoordinator.shared.refreshIfNeeded()
        }

        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1000))
            await CloudFavoriteStore.shared.refreshIfNeeded()
        }

        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1200))
            AppDataBackupManager.shared.startAutomaticBackup()
        }

        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1800))
            MetricKitDiagnostics.shared.start()
        }

        // 缓存维护档（fix199）：启动清扫回收死进程残留
        // （tmp 暂存、封面渲染临时文件、解密暂存、过期
        // 歌词/抓取结果）并复查音乐缓存上限；全程
        // utility 分离任务，不与首帧及续播恢复抢资源。
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(2500))
            await CacheMaintenance.runLaunchSweep()
        }

        // 电池用量归因（fix204）：与缓存维护同档启动，
        // 计数器只记数不记内容，启动不与首帧抢资源。
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(2500))
            BatteryUsageStore.shared.start()
        }
    }

    @ViewBuilder
    private var presentationRoot: some View {
        // 追踪锚点：读一次 showNowPlaying 登记依赖
        // （见 showNowPlayingAnchor 注释）。
        let _ = showNowPlayingAnchor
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
        nowPlayingMorphRoot
    }

    /// iPad：竖屏同手机；横屏才切到左侧功能栏 + 常驻播放页的双栏版式。
    @ViewBuilder
    private var padRoot: some View {
        GeometryReader { geo in
            if geo.size.height > geo.size.width {
                phoneStyleRoot
            } else if geo.size.width < 720 {
                // Slide Over / 窄分屏放不下两栏，退回单栏并在需要时全屏弹出播放页。
                // 与手机同走 overlay 卡片形变呈现（fix206）。
                nowPlayingMorphRoot
            } else {
                padSplitRoot
            }
        }
    }

    private var padSplitRoot: some View {
        HStack(spacing: padSidebarCollapsed ? 0 : 14) {
            if !padSidebarCollapsed {
                PadSidebarView(
                    selectedTab: $selectedTab,
                    padPlayerActive: $padPlayerActive,
                    padSidebarCollapsed: $padSidebarCollapsed,
                    showSearch: $showSearch,
                    showSettingsSheet: $showSettingsSheet,
                    playlistsPath: $playlistsPath,
                    profilePath: $profilePath,
                    transitionNamespace: playerTransitionNamespace,
                    transitionID: playerTransitionID,
                    layoutAnimation: padLayoutAnimation,
                    onOpenPlaylist: openPadPlaylist,
                    onOpenFavorite: openFavoritePlaylist
                )
                .frame(width: 232)
                    .transition(.move(edge: .leading).combined(with: .opacity))
            }

            padContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                // 收起功能栏后不再套圆角卡片，播放页真正铺满整窗。
                .background(padSidebarCollapsed ? Color.clear : PadSidebarPalette.panel,
                            in: RoundedRectangle(cornerRadius: padSidebarCollapsed ? 0 : Theme.Radius.sheet,
                                                 style: .continuous))
                .clipShape(RoundedRectangle(cornerRadius: padSidebarCollapsed ? 0 : Theme.Radius.sheet,
                                            style: .continuous))
        }
        .padding(.horizontal, padSidebarCollapsed ? 0 : 16)
        .padding(.vertical, padSidebarCollapsed ? 0 : 16)
        .ignoresSafeArea(.container, edges: padSidebarCollapsed ? .all : [])
        .background(PadSidebarPalette.window.ignoresSafeArea())
        // iPad 双栏下也监听 openSearch / openLibrary 通知
        // （原只挂在 tabInterface）；openSearch 会切到搜索页
        // 并收起常驻播放页，与侧栏搜索项一致。
        .background { openSearchRequest }
        .background { openLibraryRequest }
        // iPad 双栏同样吃过渡期玻璃降级（复核建议）：
        // 程序化切页经 requestTab 时双栏玻璃面同
        // 口径降级，不只手机 TabView。
        .environment(\.tabTransitionActive, transitionInFlight)
        .overlay(alignment: .topLeading) {
            if padSidebarCollapsed {
                PadSidebarToggleButton(collapsed: $padSidebarCollapsed,
                                       animation: padLayoutAnimation)
                    // 全屏时窗口忽略安全区，按钮要避开设在左上角的状态栏时间，
                    // 并抬高层级，避免播放页的手势抢走点击。
                    .padding(.leading, Theme.Spacing.page)
                    .padding(.top, Theme.Spacing.wide)
                    .zIndex(10)
            }
        }
        // iPad 不盖全屏播放页：任何「打开正在播放」都回到右侧常驻播放页。
        .onChange(of: player.showNowPlaying) { show in
            guard show else { return }
            padPlayerActive = true
            player.showNowPlaying = false
        }
        .animation(Theme.Animation.smooth, value: padPlayerActive)
        // 收起功能栏即进入全屏播放页，宽度与版式一起做动画。
        .animation(padLayoutAnimation, value: padSidebarCollapsed)
        .fullScreenCover(isPresented: $showSearch) {
            searchPresentation(inline: false)
        }
    }

    @ViewBuilder
    private var padContent: some View {
        if padPlayerActive {
            NowPlayingView(embedded: true,
                           fillsWindow: padSidebarCollapsed)
                .environment(player)
                .environment(AccountStore.shared)
                .environment(SettingsManager.shared)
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
    }

    /// 灵动岛播放进度环（#123）：几何按安全区推导（见
    /// DynamicIslandRingLayout），环不拦截触摸；播放页呈现、
    /// 无当前歌曲、时长未知时不挂载。环内只观察 PlaybackClock，
    /// tick 不牵连整页重绘；显隐再叠一层播放状态门控（环内
    /// 读 clock.isPlaying，只在正在播放时显示，暂停隐藏）。
    @ViewBuilder
    private var dynamicIslandRingOverlay: some View {
        // fix206：overlay 形变挂载期间环隐藏（收起动画
        // 中 showNowPlaying 已翻假，环若按旧条件出现会
        // 压在卡片顶部；落位卸载后同帧恢复）。
        if player.currentTrack != nil, player.duration > 0,
           !player.showNowPlaying, !nowPlayingOverlayMounted {
            // GeometryReader 不加 ignoresSafeArea：加了之后
            // safeAreaInsets 归零、灵动岛判定失效。改为读
            // insets 后用安全区相对坐标定位（环中心在安全区
            // 上方时 y 为负，SwiftUI 不裁剪、照常绘制）。
            GeometryReader { geo in
                dynamicIslandRing(geo: geo)
            }
            // 播放页形变两端环淡入淡出，不硬切。
            .animation(Theme.Animation.standard, value: nowPlayingOverlayMounted)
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
        // 0.62s 的整页尺寸动画会让播放页连续几十帧重排，肉眼可见掉帧；
        // 缩短到 0.42s 并保持同一条缓动曲线，观感仍然连贯。
        .timingCurve(0.22, 0.8, 0.3, 1, duration: 0.42)
    }

    private func openPadPlaylist(_ item: PadPlaylistItem) {
        padPlayerActive = false
        selectedTab = .playlists
        playlistsPath = NavigationPath()
        DispatchQueue.main.async {
            playlistsPath.append(item.destination)
        }
    }

    private func favoritePlaylistDestination(_ item: FavoriteCollection) -> Destination? {
        let source = item.source.lowercased()
        if ["wy", "163", "netease", "neteasecloudmusic", "cloudmusic"].contains(source),
           let id = Int(item.providerID) {
            return .playlist(id)
        }
        switch source {
        case "tx", "qq", "qqmusic", "qq-music": return .lxPlaylist(source: .tx, id: item.providerID)
        case "kg", "kugou": return .lxPlaylist(source: .kg, id: item.providerID)
        case "kw", "kuwo": return .lxPlaylist(source: .kw, id: item.providerID)
        // Legacy dz/ytm playlist bookmarks (build132)
        // stay listed but no longer open a detail page:
        // their catalogue clients are gone, while the
        // bookmarked tracks themselves still play.
        default: return nil
        }
    }

    private func openFavoritePlaylist(_ item: FavoriteCollection) {
        guard let destination = favoritePlaylistDestination(item) else { return }
        padPlayerActive = false
        selectedTab = .playlists
        playlistsPath = NavigationPath()
        DispatchQueue.main.async {
            playlistsPath.append(destination)
        }
    }

    // MARK: - fix206 overlay 卡片形变呈现

    /// 展开/收回走自绘 overlay 卡片形变（路线 B
    /// spike，替代系统 zoom）：卡片 frame/圆角由
    /// progress 驱动、从 accessory 上报帧长高到全
    /// 屏，封面单元素从迷你栏封面位连续到播放页大
    /// 封面位（轨迹按 Apple Music 量测：展开 0.35s
    /// 强 ease-out、收起 0.25s）。形变期 accessory
    /// 内容透明、卡片严丝合缝遮盖（不关 accessory，
    /// 底栏常态/滚动收缩两态帧都由上报值决定）。
    /// 播放页真全屏、形变后隐藏状态栏（#103 布局
    /// 基准口径）。iPad 双栏嵌入不经此呈现。
    @ViewBuilder
    private var nowPlayingMorphRoot: some View {
        appContent
            .overlay {
                if nowPlayingOverlayMounted {
                    nowPlayingMorphOverlay
                }
            }
            .onPreferenceChange(NowPlayingAccessoryFramePreferenceKey.self) { frame in
                if frame.width > 0, frame.height > 0 {
                    nowPlayingAccessoryFrame = frame
                }
            }
            .onPreferenceChange(NowPlayingMiniArtworkFramePreferenceKey.self) { frame in
                if frame.width > 0, frame.height > 0 {
                    nowPlayingMiniArtworkFrame = frame
                }
            }
            .onPreferenceChange(NowPlayingArtworkTargetPreferenceKey.self) { target in
                if let target {
                    nowPlayingArtworkTarget = target
                    if nowPlayingPhase == .preparing {
                        startNowPlayingExpandAnimation()
                    }
                }
            }
            .onChange(of: player.showNowPlaying) { _, show in
                if show {
                    beginNowPlayingExpand()
                } else {
                    beginNowPlayingCollapse()
                }
            }
            .onAppear {
                // 意图在根挂载前已为真时补挂载（onChange
                // 只报变化，不报初值）。
                if player.showNowPlaying, !nowPlayingOverlayMounted {
                    beginNowPlayingExpand()
                }
            }
            .statusBarHidden(nowPlayingStatusBarHidden)
    }

    /// 卡片盖住顶部后隐藏状态栏（展开过半程由延迟
    /// 标记置真，拖动按实时进度）；收起开始即恢复。
    private var nowPlayingStatusBarHidden: Bool {
        guard nowPlayingOverlayMounted else { return false }
        if nowPlayingPhase == .dragging {
            // 卡片顶边离开状态栏区（p<0.92）即恢复
            // 状态栏，与整页平移的顶边位置一致。
            return nowPlayingProgress > 0.92
        }
        return nowPlayingStatusBarHiddenFlag
    }

    @ViewBuilder
    private var nowPlayingMorphOverlay: some View {
        // 容器不忽略安全区：GeometryReader 的 size 即
        // 安全区尺寸，播放层以此布局，与原
        // fullScreenCover 的安全区口径一致；卡片帧以
        // 容器本地坐标计（全屏帧原点为负安全区边
        // 距），卡片可画出容器上沿覆盖状态栏区。
        GeometryReader { geo in
            let origin = geo.frame(in: .global).origin
            let insets = geo.safeAreaInsets
            let fullFrame = CGRect(
                x: -origin.x,
                y: -origin.y,
                width: geo.size.width + insets.leading + insets.trailing,
                height: geo.size.height + insets.top + insets.bottom
            )
            NowPlayingMorphCard(
                progress: nowPlayingProgress,
                directionBlend: nowPlayingDirectionBlend,
                sourceCardFrame: nowPlayingSourceCardFrame.offsetBy(
                    dx: -origin.x,
                    dy: -origin.y
                ),
                sourceArtworkFrame: nowPlayingSourceArtworkFrame.offsetBy(
                    dx: -origin.x,
                    dy: -origin.y
                ),
                target: nowPlayingLocalArtworkTarget(origin: origin),
                fullFrame: fullFrame,
                playerFrame: CGRect(origin: .zero, size: geo.size),
                artworkImage: nowPlayingMorphArtwork?.image,
                replicaInk: nowPlayingReplicaInk,
                replicaScheme: nowPlayingReplicaScheme,
                replicaTitle: player.currentTrack?.name ?? "",
                replicaArtist: player.currentTrack?.artistNames ?? "",
                replicaIsPlaying: player.isPlaying,
                playerInteractive: nowPlayingPhase == .expanded
            ) {
                NowPlayingMorphPlayerLayer(
                    isPresented: showNowPlayingBinding,
                    player: player,
                    onGestureLog: { detail in
                        logWindowBarEvent("播放页手势", detail: detail)
                    }
                )
                .equatable()
            }
        }
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .global)
        } action: { frame in
            nowPlayingContainerGlobalFrame = frame
        }
        .onGeometryChange(for: EdgeInsets.self) { proxy in
            proxy.safeAreaInsets
        } action: { insets in
            nowPlayingContainerInsets = insets
        }
        .simultaneousGesture(nowPlayingDragGesture)
        .task(id: player.currentTrack?.playbackKey) {
            await refreshNowPlayingMorphArtwork()
        }
    }

    /// 容器本地坐标下的源卡片帧与全屏帧（拖动门与
    /// 跟手换算用；容器未挂载时退化为全局帧）。
    private var nowPlayingLocalSourceCardFrame: CGRect {
        let origin = nowPlayingContainerGlobalFrame.origin
        return nowPlayingSourceCardFrame.offsetBy(dx: -origin.x, dy: -origin.y)
    }

    private var nowPlayingLocalFullFrame: CGRect {
        let frame = nowPlayingContainerGlobalFrame
        let insets = nowPlayingContainerInsets
        return CGRect(
            x: -frame.minX,
            y: -frame.minY,
            width: frame.width + insets.leading + insets.trailing,
            height: frame.height + insets.top + insets.bottom
        )
    }

    /// 播放页目标几何换算到 overlay 容器本地坐标。
    private func nowPlayingLocalArtworkTarget(
        origin: CGPoint
    ) -> NowPlayingArtworkTargetGeometry? {
        guard let target = nowPlayingArtworkTarget else { return nil }
        return NowPlayingArtworkTargetGeometry(
            layoutFrame: target.layoutFrame.offsetBy(dx: -origin.x, dy: -origin.y),
            visualFrame: target.visualFrame.offsetBy(dx: -origin.x, dy: -origin.y),
            visualCornerRadius: target.visualCornerRadius
        )
    }

    // MARK: 形变状态机

    private func beginNowPlayingExpand() {
        if nowPlayingOverlayMounted {
            // 收起/拖动中途反抓展开：从当前视觉进度
            // 重新展开，不跳变。
            if nowPlayingPhase == .collapsing || nowPlayingPhase == .dragging {
                startNowPlayingExpandAnimation(fromCurrent: true)
            }
            return
        }
        snapshotNowPlayingSourceFrames()
        snapshotNowPlayingReplicaInk()
        seedNowPlayingMorphArtwork()
        // 清除上一会话的目标几何：等本会话播放页首
        // 帧上报后再启动展开（超时兜底见下）。
        nowPlayingArtworkTarget = nil
        nowPlayingProgress = 0
        nowPlayingDirectionBlend = 1
        nowPlayingPhase = .preparing
        nowPlayingOverlayMounted = true
        logWindowBarEvent(
            "转场形变",
            detail: "expand begin card=\(nowPlayingFrameDesc(nowPlayingSourceCardFrame)) art=\(nowPlayingFrameDesc(nowPlayingSourceArtworkFrame)) fallback=\(nowPlayingSourceIsFallback)"
        )
        // 目标帧上报超时兜底：播放页首帧布局后即报
        // 告，150ms 未到则用卡片内估算目标先行展开
        // （真实目标到达后封面以动画跟随修正）。
        nowPlayingExpandTask?.cancel()
        nowPlayingExpandTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, nowPlayingPhase == .preparing else { return }
            logWindowBarEvent("转场形变", detail: "目标帧超时兜底")
            startNowPlayingExpandAnimation()
        }
    }

    private func startNowPlayingExpandAnimation(fromCurrent: Bool = false) {
        nowPlayingExpandTask?.cancel()
        let from = fromCurrent ? currentNowPlayingVisualProgress() : 0
        nowPlayingPhase = .expanding
        if fromCurrent {
            // 反抓展开：时序模型由收起过渡到展开，
            // 与进度动画并行短时混合，不跳变。
            withAnimation(.easeOut(duration: 0.18)) {
                nowPlayingDirectionBlend = 1
            }
        } else {
            nowPlayingDirectionBlend = 1
        }
        // fix207：曲线去前载——189 的 (0.16,1,0.3,1)
        // 首帧即跳过半程（录屏展开仅 3–4 帧、首帧
        // 卡片顶边跳 600px+），改缓起曲线并拉长至
        // 0.42s，使卡片/封面轨迹逐帧连续。
        let duration = reduceMotion ? 0.2 : max(0.15, 0.42 * Double(1 - from))
        nowPlayingAnimationStart = NowPlayingAnimationRecord(
            date: Date(),
            from: from,
            to: 1,
            duration: duration,
            curve: (0.25, 0.85, 0.3, 1)
        )
        nowPlayingFrameProbe.start()
        if fromCurrent {
            setNowPlayingProgressWithoutAnimation(from)
        }
        nowPlayingStatusBarTask?.cancel()
        nowPlayingStatusBarTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(Int(duration * 850)))
            guard !Task.isCancelled,
                  nowPlayingPhase == .expanding || nowPlayingPhase == .expanded else {
                return
            }
            nowPlayingStatusBarHiddenFlag = true
        }
        withAnimation(
            .timingCurve(0.25, 0.85, 0.3, 1, duration: duration),
            completionCriteria: .logicallyComplete
        ) {
            nowPlayingProgress = 1
        } completion: {
            guard nowPlayingPhase == .expanding else { return }
            nowPlayingPhase = .expanded
            nowPlayingStatusBarHiddenFlag = true
            settleNowPlayingFrameProbe(action: "expand")
            logWindowBarEvent(
                "转场形变",
                detail: "expand done target=\(nowPlayingArtworkTarget.map { nowPlayingFrameDesc($0.visualFrame) } ?? "none")"
            )
        }
    }

    private func beginNowPlayingCollapse() {
        guard nowPlayingOverlayMounted else { return }
        if nowPlayingPhase == .preparing {
            // 尚未开始展开即收回：直接卸载。
            finishNowPlayingCollapse()
            return
        }
        if nowPlayingPhase == .collapsing {
            return
        }
        // 落位对准当前底栏形态：刷新源帧快照（滚动
        // 收缩态与展开时可能不同）。
        snapshotNowPlayingSourceFrames()
        nowPlayingStatusBarTask?.cancel()
        nowPlayingStatusBarHiddenFlag = false
        let from = currentNowPlayingVisualProgress()
        nowPlayingPhase = .collapsing
        if nowPlayingDirectionBlend != 0 {
            withAnimation(.easeOut(duration: 0.18)) {
                nowPlayingDirectionBlend = 0
            }
        }
        // fix207：收起末段不得一帧跳完——189 在 p≈0.35
        // 松手后一帧归零（0.1s 前载曲线）。时长下限
        // 0.3s 使末段形变（p<0.18）有约 0.1s 以上
        // 逐帧可见（慢放量测末段约占总时长两成）。
        let duration = reduceMotion ? 0.2 : max(0.3, 0.45 * Double(from))
        nowPlayingAnimationStart = NowPlayingAnimationRecord(
            date: Date(),
            from: from,
            to: 0,
            duration: duration,
            curve: (0.3, 0.85, 0.35, 1)
        )
        nowPlayingFrameProbe.start()
        setNowPlayingProgressWithoutAnimation(from)
        withAnimation(
            .timingCurve(0.3, 0.85, 0.35, 1, duration: duration),
            completionCriteria: .logicallyComplete
        ) {
            nowPlayingProgress = 0
        } completion: {
            guard nowPlayingPhase == .collapsing else { return }
            finishNowPlayingCollapse()
        }
    }

    private func finishNowPlayingCollapse() {
        nowPlayingExpandTask?.cancel()
        nowPlayingStatusBarTask?.cancel()
        nowPlayingStatusBarHiddenFlag = false
        nowPlayingOverlayMounted = false
        nowPlayingPhase = .idle
        nowPlayingProgress = 0
        nowPlayingAnimationStart = nil
        settleNowPlayingFrameProbe(action: "collapse")
        logWindowBarEvent("转场形变", detail: "collapse done")
    }

    private func setNowPlayingProgressWithoutAnimation(_ value: CGFloat) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            nowPlayingProgress = value
        }
    }

    /// 当前视觉进度：动画期按起始记录求贝塞尔曲线
    /// 值（反抓不跳变），其余期即模型值。
    private func currentNowPlayingVisualProgress() -> CGFloat {
        switch nowPlayingPhase {
        case .expanding, .collapsing:
            guard let record = nowPlayingAnimationStart else {
                return nowPlayingProgress
            }
            let elapsed = Date().timeIntervalSince(record.date)
            let x = min(max(elapsed / record.duration, 0), 1)
            let y = NowPlayingAnimationRecord.cubicBezierY(x: x, curve: record.curve)
            return record.from + (record.to - record.from) * CGFloat(y)
        case .idle, .preparing, .expanded, .dragging:
            return nowPlayingProgress
        }
    }

    private func settleNowPlayingFrameProbe(action: String) {
        if let summary = nowPlayingFrameProbe.stopAndSummarize() {
            logWindowBarEvent("转场帧率", detail: "\(action) \(summary)")
        }
    }

    // MARK: 源帧与墨色快照

    private func snapshotNowPlayingSourceFrames() {
        if nowPlayingAccessoryFrame.width > 0,
           nowPlayingAccessoryFrame.height > 0,
           nowPlayingMiniArtworkFrame.width > 0,
           nowPlayingMiniArtworkFrame.height > 0 {
            nowPlayingSourceCardFrame = nowPlayingAccessoryFrame
            nowPlayingSourceArtworkFrame = nowPlayingMiniArtworkFrame
            nowPlayingSourceIsFallback = false
            return
        }
        // 兜底：accessory 未挂载（如搜索未武装时经深
        // 链打开）时按底部胶囊估算源帧，形变照常
        // 进行并落诊断（spike 期明示）。
        let screen = UIScreen.main.bounds
        let width = max(screen.width - 32, 200)
        let height: CGFloat = 56
        let card = CGRect(
            x: (screen.width - width) / 2,
            y: screen.height - height - 100,
            width: width,
            height: height
        )
        nowPlayingSourceCardFrame = card
        nowPlayingSourceArtworkFrame = CGRect(
            x: card.minX + 17,
            y: card.midY - 17,
            width: 34,
            height: 34
        )
        nowPlayingSourceIsFallback = true
        logWindowBarEvent(
            "转场形变",
            detail: "源帧兜底 accessory=\(nowPlayingFrameDesc(nowPlayingAccessoryFrame)) art=\(nowPlayingFrameDesc(nowPlayingMiniArtworkFrame))"
        )
    }

    /// 复刻层墨色快照：与 MiniPlayerAccessoryView
    /// 同优先级（详情沉浸 > 报告页 > 我的页沉浸 >
    /// App 外观）。在形变起手时命令式读取信号单例，
    /// 不在 body 内读、不登记观察。
    private func snapshotNowPlayingReplicaInk() {
        if let isLight = DetailBackdropLightState.shared.topIsLight {
            nowPlayingReplicaInk = isLight ? .black : .white
            nowPlayingReplicaScheme = isLight ? .light : .dark
            return
        }
        if let isLight = ReportBackdropLightState.shared.topIsLight {
            nowPlayingReplicaInk = isLight ? .black : .white
            nowPlayingReplicaScheme = isLight ? .light : .dark
            return
        }
        if selectedTab == .profile,
           RootAppearanceMirror.shared.profileImmersiveBackground {
            let isLight = resolvedColorScheme == .light
            nowPlayingReplicaInk = isLight ? .black : .white
            nowPlayingReplicaScheme = isLight ? .light : .dark
            return
        }
        nowPlayingReplicaInk = .primary
        nowPlayingReplicaScheme = resolvedColorScheme
    }

    // MARK: overlay 封面图

    /// 同步种子：迷你栏 128 变体点按时必然在内存，
    /// 首帧即真封面（与 NowPlayingView.seedArtwork
    /// 同链：1500→768→128）。
    private func seedNowPlayingMorphArtwork() {
        guard let track = player.currentTrack,
              let picUrl = track.album.picUrl else {
            nowPlayingMorphArtwork = nil
            return
        }
        if let image = picUrl.resizedImageURL(1500).flatMap({ ImageCache.shared.cachedImage(for: $0) }) {
            nowPlayingMorphArtwork = (image, 3, track.playbackKey)
        } else if let image = picUrl.resizedImageURL(768).flatMap({ ImageCache.shared.cachedImage(for: $0) }) {
            nowPlayingMorphArtwork = (image, 2, track.playbackKey)
        } else if let image = picUrl.resizedImageURL(128).flatMap({ ImageCache.shared.cachedImage(for: $0) }) {
            nowPlayingMorphArtwork = (image, 1, track.playbackKey)
        } else {
            nowPlayingMorphArtwork = nil
        }
    }

    /// 切歌与高清升级：种子先行，播放页 loadArtwork
    /// 把 1500 变体入缓存后短轮询升级（有界四档，
    /// 升满即停）。
    private func refreshNowPlayingMorphArtwork() async {
        seedNowPlayingMorphArtwork()
        let key = player.currentTrack?.playbackKey
        for delay in [250, 600, 1200, 2500] {
            if nowPlayingMorphArtwork?.rank == 3 { return }
            try? await Task.sleep(for: .milliseconds(delay))
            if Task.isCancelled { return }
            guard player.currentTrack?.playbackKey == key else { return }
            seedNowPlayingMorphArtwork()
        }
    }

    // MARK: 下滑拖动（跟手、可中断反抓）

    private var nowPlayingDragGesture: some Gesture {
        DragGesture(minimumDistance: 12)
            .onChanged { value in
                handleNowPlayingDragChanged(value)
            }
            .onEnded { value in
                handleNowPlayingDragEnded(value)
            }
    }

    private func handleNowPlayingDragChanged(_ value: DragGesture.Value) {
        guard nowPlayingOverlayMounted else { return }
        if nowPlayingPhase != .dragging {
            guard nowPlayingDragGateAllows(value) else { return }
            nowPlayingPhase = .dragging
            // 拖动按收起模型（刚性平移）；起手 p≈1
            // 两模型重合，切换不跳变。
            nowPlayingDirectionBlend = 0
            nowPlayingDragStartProgress = currentNowPlayingVisualProgress()
            nowPlayingDragSamples = [(value.time, value.translation.height)]
            nowPlayingFrameProbe.start()
            setNowPlayingProgressWithoutAnimation(nowPlayingDragStartProgress)
            logWindowBarEvent(
                "转场形变",
                detail: "drag begin p=\(String(format: "%.2f", nowPlayingDragStartProgress))"
            )
            return
        }
        nowPlayingDragSamples.append((value.time, value.translation.height))
        if nowPlayingDragSamples.count > 4 {
            nowPlayingDragSamples.removeFirst(nowPlayingDragSamples.count - 4)
        }
        // 1:1 跟手：卡片顶边位移与手指位移相等，
        // progress 按「源顶边→屏顶」行程换算（容器
        // 本地坐标）。
        let travel = max(
            nowPlayingLocalSourceCardFrame.minY - nowPlayingLocalFullFrame.minY,
            1
        )
        let next = nowPlayingDragStartProgress - value.translation.height / travel
        nowPlayingProgress = min(max(next, 0), 1)
    }

    private func handleNowPlayingDragEnded(_ value: DragGesture.Value) {
        guard nowPlayingPhase == .dragging else { return }
        nowPlayingDragSamples.append((value.time, value.translation.height))
        let velocity = nowPlayingDragVelocity()
        if nowPlayingProgress < 0.65 || velocity > 600 {
            logWindowBarEvent(
                "转场形变",
                detail: "drag end collapse p=\(String(format: "%.2f", nowPlayingProgress)) v=\(Int(velocity))"
            )
            if player.showNowPlaying {
                // 意图翻假，onChange 驱动收起动画。
                player.showNowPlaying = false
            } else {
                beginNowPlayingCollapse()
            }
        } else {
            logWindowBarEvent(
                "转场形变",
                detail: "drag end expand p=\(String(format: "%.2f", nowPlayingProgress)) v=\(Int(velocity))"
            )
            startNowPlayingExpandAnimation(fromCurrent: true)
        }
    }

    /// 拖动接管门：起手须在卡片当前帧内、顶部区
    /// （封面底边 +30pt 以内；歌词/队列态目标为紧
    /// 凑帧，门随之收窄到头部区，歌词滚动不误触），
    /// 且竖直主导向下。进度条/控件区起手不接管。
    private func nowPlayingDragGateAllows(_ value: DragGesture.Value) -> Bool {
        let translation = value.translation
        guard translation.height > 0,
              abs(translation.height) > abs(translation.width) * 1.2 else {
            return false
        }
        let progress = currentNowPlayingVisualProgress()
        let source = nowPlayingLocalSourceCardFrame
        let full = nowPlayingLocalFullFrame
        let cardTop = source.minY + (full.minY - source.minY) * progress
        let cardBottom = source.maxY + (full.maxY - source.maxY) * progress
        let start = value.startLocation
        guard start.y >= cardTop - 4, start.y <= cardBottom + 4 else {
            return false
        }
        let targetBottom = nowPlayingArtworkTarget.map {
            $0.visualFrame.maxY - nowPlayingContainerGlobalFrame.minY
        } ?? 320
        return start.y <= targetBottom + 30
    }

    private func nowPlayingDragVelocity() -> CGFloat {
        guard let first = nowPlayingDragSamples.first,
              let last = nowPlayingDragSamples.last,
              last.time > first.time else {
            return 0
        }
        let dt = last.time.timeIntervalSince(first.time)
        guard dt > 0.01 else { return 0 }
        return (last.translationY - first.translationY) / CGFloat(dt)
    }

    private func nowPlayingFrameDesc(_ frame: CGRect) -> String {
        "(\(Int(frame.minX)),\(Int(frame.minY)),\(Int(frame.width))x\(Int(frame.height)))"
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

    @ViewBuilder
    private var miniPlayerBar: some View {
        // 墨色信号观察下沉到 accessory 子视图
        // （#138 P7）：详情/我的沉浸明暗变化只重算
        // 迷你栏，不再触发根 body 重算。
        MiniPlayerAccessoryView(
            selectedTab: selectedTab,
            resolvedColorScheme: resolvedColorScheme,
            transitionNamespace: playerTransitionNamespace,
            transitionID: playerTransitionID,
            contentHidden: nowPlayingOverlayMounted
        ) {
            player.showNowPlaying = true
        }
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
        // 搜索球分离 opt-in（fix195）：iOS 27 把搜索角色
        // tab 的独立圆钮改成 opt-in——179 首包换 iOS 27
        // SDK 编译后圆钮消失、搜索退化为普通等宽 tab。
        // .searchTabSelection 恢复右侧独立圆钮：点选即
        // 激活搜索（底栏形变为底部搜索条+键盘），取消
        // 搜索时系统重选上一 tab（经 tabSelection 绑定
        // 走 requestTab，与 closeSearch 口径一致）。API
        // 自 iOS 26 可用，部署目标 26.0 无需版本门控；
        // searchable 仍挂搜索栈根（SearchView），本修饰
        // 只改激活与呈现，不动四 tab 与迷你栏形态。
        .tabViewSearchActivation(.searchTabSelection)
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
                padPlayerActive = false
            }
    }

    private func openSearch() {
        if selectedTab != .search {
            lastPrimaryTab = selectedTab
        }
        padPlayerActive = false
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
    private var player = PlayerService.shared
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
                // 迷你条本体：有当前歌曲时常驻显示。
                if player.hasCurrentTrack {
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
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                }
            }
            .padding(.bottom, Theme.Spacing.xl)
            .animation(Theme.Animation.springStandard,
                       value: player.hasCurrentTrack)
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
    /// fix206：overlay 形变挂载期间内容透明（卡片严
    /// 丝合缝遮盖同一帧），accessory 本身不关、帧
    /// 照常上报，落位卸载同帧恢复。
    let contentHidden: Bool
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
        contentHidden: Bool,
        onExpand: @escaping () -> Void
    ) {
        self.selectedTab = selectedTab
        self.resolvedColorScheme = resolvedColorScheme
        self.transitionNamespace = transitionNamespace
        self.transitionID = transitionID
        self.contentHidden = contentHidden
        self.onExpand = onExpand
    }

    var body: some View {
        // 栏体为系统原生迷你栏（见
        // Features/Player/MiniPlayerBar.swift）。
        // accessory 在 TabView 子树内，会吃到
        // TabView 的底栏蓝 tint 与系统外观；迷你栏
        // 恢复品牌强调色与 App 内外观，我的页沉浸
        // 时改随封面明暗（#125）。
        MiniPlayerBar(
            artworkTransitionID: transitionID,
            artworkTransitionNamespace: transitionNamespace,
            ink: miniPlayerInk
        ) {
            onExpand()
        }
        .environment(\.colorScheme, miniPlayerColorScheme)
        .tint(Theme.accent)
        .animation(Theme.Animation.smooth, value: miniPlayerInk)
        .animation(Theme.Animation.smooth, value: miniPlayerColorScheme)
        // fix206：accessory 全局帧上报（形变源帧）。
        // 外层铺满 accessory 提案区，量到的是系统
        // 玻璃胶囊帧；底栏常态与滚动收缩两态各报各
        // 的实际帧。形变期内容透明但帧照常上报。
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            GeometryReader { proxy in
                Color.clear.preference(
                    key: NowPlayingAccessoryFramePreferenceKey.self,
                    value: proxy.frame(in: .global)
                )
            }
        }
        .opacity(contentHidden ? 0 : 1)
        .allowsHitTesting(!contentHidden)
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

// MARK: - fix206 overlay 卡片形变转场类型

enum NowPlayingTransitionPhase {
    case idle
    case preparing
    case expanding
    case expanded
    case collapsing
    case dragging
}

/// 一次形变动画的起始记录：中途反抓时按贝塞尔曲线
/// 求当前视觉进度，保证抓取瞬间不跳变。
struct NowPlayingAnimationRecord {
    let date: Date
    let from: CGFloat
    let to: CGFloat
    let duration: Double
    let curve: (Double, Double, Double, Double)

    /// 三次贝塞尔缓动求值：给定 x（时间分数）二分
    /// 解 t 再求 y（进度分数）。
    static func cubicBezierY(
        x: Double,
        curve: (Double, Double, Double, Double)
    ) -> Double {
        let (x1, y1, x2, y2) = curve
        func sampleX(_ t: Double) -> Double {
            let u = 1 - t
            return 3 * u * u * t * x1 + 3 * u * t * t * x2 + t * t * t
        }
        func sampleY(_ t: Double) -> Double {
            let u = 1 - t
            return 3 * u * u * t * y1 + 3 * u * t * t * y2 + t * t * t
        }
        var low = 0.0
        var high = 1.0
        var t = min(max(x, 0), 1)
        for _ in 0..<24 {
            let current = sampleX(t)
            if abs(current - x) < 0.0001 {
                break
            }
            if current < x {
                low = t
            } else {
                high = t
            }
            t = (low + high) / 2
        }
        return sampleY(t)
    }
}

/// 形变卡片内的播放页层：Equatable 恒等使卡片逐帧
/// 重算几何时跳过播放页子树重估（帧率约束）；播放
/// 页内部 @Observable 读数仍独立驱动其更新，切歌/
/// 播放状态变化不受影响。
private struct NowPlayingMorphPlayerLayer: View, Equatable {
    let isPresented: Binding<Bool>
    let player: PlayerService
    let onGestureLog: (String) -> Void

    static func == (
        lhs: NowPlayingMorphPlayerLayer,
        rhs: NowPlayingMorphPlayerLayer
    ) -> Bool {
        true
    }

    var body: some View {
        IOSNowPlayingPresentation(
            isPresented: isPresented,
            onGestureLog: onGestureLog
        ) {
            // 操作反馈条由窗口级反馈窗口呈现（覆盖播放
            // 页与其内歌手页），播放页内不再自带 toast
            // 层。封面由 overlay 单元素封面接管
            // （externalArtwork），本页只留槽位与锚点。
            NowPlayingView(externalArtwork: true)
                .environment(player)
                .environment(AccountStore.shared)
                .environment(SettingsManager.shared)
        }
    }
}

/// overlay 形变卡片（fix206 建、fix207 按 Apple
/// Music 慢放量测改两套时序）：progress 经
/// animatableData 逐帧插值，body 只做 frame/offset/
/// scale/opacity 几何计算，满足帧率约束——播放页
/// 层固定尺寸只 offset+clip（不逐帧重排），封面
/// 为单元素固定尺寸图层只做 scale+offset+圆角插
/// 值（已解码图层缩放，不重解码），背景磨砂为静
/// 态材质层与播放页不透明背景交叉淡化（不逐帧重
/// 算渐变采样），复刻迷你栏层固定源尺寸只做透明
/// 度淡化。展开/收起不对称（用户 2026-12-21 慢
/// 放录屏量测）：收起为整页刚性平移下滑（布局全
/// 程不变形、控件随页从底部退出）+ 末段卡片收进
/// accessory；展开为迷你栏卡片向上长高、封面放
/// 大上行、背景早期交叉淡入、歌名随封面落位、控
/// 件最后淡入。directionBlend（1=展开模型、
/// 0=收起模型）在方向切换时短时过渡，两模型在
/// p=0/1 两端重合，反抓不跳变。189 的屏幕钉住模
/// 型（内容钉终局位置、封面中心线性插值、卡片
/// frame 全程收缩）会使封面压歌名/控件且控件被
/// 裁而非随页退出，已取代。
private struct NowPlayingMorphCard<Content: View>: View, Animatable {
    var progress: CGFloat
    var directionBlend: CGFloat
    let sourceCardFrame: CGRect
    let sourceArtworkFrame: CGRect
    let target: NowPlayingArtworkTargetGeometry?
    /// 全屏帧（容器本地坐标，原点为负安全区边距）。
    let fullFrame: CGRect
    /// 播放层帧（安全区帧，容器本地坐标）：播放页
    /// 以此尺寸布局，与原 cover 安全区口径一致。
    let playerFrame: CGRect
    let artworkImage: PlatformImage?
    let replicaInk: Color
    let replicaScheme: ColorScheme
    let replicaTitle: String
    let replicaArtist: String
    let replicaIsPlaying: Bool
    let playerInteractive: Bool
    @ViewBuilder let content: () -> Content

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(progress, directionBlend) }
        set {
            progress = newValue.first
            directionBlend = newValue.second
        }
    }

    var body: some View {
        let p = min(max(progress, 0), 1)
        let blend = min(max(directionBlend, 0), 1)
        let geo = morphGeometry(p, blend: blend)
        let card = geo.card
        let shape = UnevenRoundedRectangle(
            cornerRadii: RectangleCornerRadii(
                topLeading: geo.topRadius,
                bottomLeading: geo.bottomRadius,
                bottomTrailing: geo.bottomRadius,
                topTrailing: geo.topRadius
            ),
            style: .continuous
        )

        ZStack(alignment: .topLeading) {
            // 磨砂承接层：静态材质，与播放页背景交叉
            // 淡化（展开早期淡入、收期末段淡回）。
            shape
                .fill(.ultraThinMaterial)
                .frame(width: card.width, height: card.height)
                .opacity(geo.baseOpacity)

            // 播放页层：固定安全区尺寸只 offset+clip。
            // 收起时整页刚性平移（内容与卡片顶边同
            // 速、控件随页从底部退出）；展开时页面随
            // 卡片顶边上行，歌名/控件经环境 lift 跟
            // 随封面底边（展开布局非刚性：歌名贴封面
            // 下方、控件最后淡入）。
            content()
                .environment(\.nowPlayingMorphControlsOpacity, geo.controlsOpacity)
                .environment(\.nowPlayingMorphTitleOpacity, geo.titleOpacity)
                .environment(\.nowPlayingMorphContentLift, geo.contentLift)
                .frame(width: playerFrame.width, height: playerFrame.height)
                .offset(
                    x: playerFrame.minX - card.minX,
                    y: playerFrame.minY + geo.shift - card.minY
                )
                .opacity(geo.playerOpacity)
                .allowsHitTesting(playerInteractive)

            // 复刻迷你栏层：固定源尺寸贴在源位置（起
            // 手/落位与 accessory 像素级重合）。
            if geo.replicaOpacity > 0.001 {
                replicaLayer
                    .frame(
                        width: sourceCardFrame.width,
                        height: sourceCardFrame.height
                    )
                    .offset(
                        x: sourceCardFrame.minX - card.minX,
                        y: sourceCardFrame.minY - card.minY
                    )
                    .opacity(geo.replicaOpacity)
                    .allowsHitTesting(false)
            }

            // 单元素封面：全程唯一可见封面。
            artworkLayer(geo.art, card: card)
                .allowsHitTesting(false)
        }
        .frame(width: card.width, height: card.height, alignment: .topLeading)
        .clipShape(shape)
        // 卡片阴影挂在 clip 之外（起手对齐 accessory
        // 玻璃阴影，落位全屏时归零）。
        .shadow(
            color: .black.opacity(0.18 * Double(1 - p)),
            radius: 12 * (1 - p),
            y: 4 * (1 - p)
        )
        .position(x: card.midX, y: card.midY)
    }

    // MARK: 几何（展开/收起两套时序，慢放量测）

    private struct ArtworkMorphGeometry {
        let layoutSide: CGFloat
        let scale: CGFloat
        let center: CGPoint
        let clipRadius: CGFloat
        let shadowOpacity: Double
        let shadowRadius: CGFloat
        let shadowY: CGFloat
    }

    private struct MorphGeometry {
        let card: CGRect
        let topRadius: CGFloat
        let bottomRadius: CGFloat
        let shift: CGFloat
        let playerOpacity: Double
        let baseOpacity: Double
        let replicaOpacity: Double
        let controlsOpacity: Double
        let titleOpacity: Double
        let contentLift: CGFloat
        let art: ArtworkMorphGeometry
    }

    /// 页顶圆角（收起下滑开始即出现并保持，展开时
    /// 由迷你胶囊圆角过渡而来、落位归零）。
    private var pageTopRadius: CGFloat { 24 }
    /// 收起末段形变起始进度（量测：卡片宽度与封面
    /// 边长在 p≈0.18 才开始收缩，此前刚性平移）。
    private var morphStart: CGFloat { 0.18 }

    private func morphGeometry(
        _ p: CGFloat,
        blend: CGFloat
    ) -> MorphGeometry {
        let expand = expandGeometry(p)
        let collapse = collapseGeometry(p)
        let b = blend
        return MorphGeometry(
            card: CGRect(
                x: lerp(collapse.card.minX, expand.card.minX, b),
                y: lerp(collapse.card.minY, expand.card.minY, b),
                width: lerp(collapse.card.width, expand.card.width, b),
                height: lerp(collapse.card.height, expand.card.height, b)
            ),
            topRadius: lerp(collapse.topRadius, expand.topRadius, b),
            bottomRadius: lerp(collapse.bottomRadius, expand.bottomRadius, b),
            shift: lerp(collapse.shift, expand.shift, b),
            playerOpacity: lerp(collapse.playerOpacity, expand.playerOpacity, Double(b)),
            baseOpacity: lerp(collapse.baseOpacity, expand.baseOpacity, Double(b)),
            replicaOpacity: lerp(collapse.replicaOpacity, expand.replicaOpacity, Double(b)),
            controlsOpacity: lerp(collapse.controlsOpacity, expand.controlsOpacity, Double(b)),
            titleOpacity: lerp(collapse.titleOpacity, expand.titleOpacity, Double(b)),
            contentLift: lerp(collapse.contentLift, expand.contentLift, b),
            art: ArtworkMorphGeometry(
                layoutSide: expand.art.layoutSide,
                scale: lerp(collapse.art.scale, expand.art.scale, b),
                center: CGPoint(
                    x: lerp(collapse.art.center.x, expand.art.center.x, b),
                    y: lerp(collapse.art.center.y, expand.art.center.y, b)
                ),
                clipRadius: lerp(collapse.art.clipRadius, expand.art.clipRadius, b),
                shadowOpacity: lerp(collapse.art.shadowOpacity, expand.art.shadowOpacity, Double(b)),
                shadowRadius: lerp(collapse.art.shadowRadius, expand.art.shadowRadius, b),
                shadowY: lerp(collapse.art.shadowY, expand.art.shadowY, b)
            )
        )
    }

    /// 收起模型：整页刚性平移（p≥morphStart 卡片全
    /// 宽贴底、顶边随 p 下行，封面全尺寸顶锚定、
    /// 封面顶距恒定，歌名/控件随页从底部退出不淡
    /// 出）+ 末段 frame 收进 accessory（宽度/底边/
    /// 圆角形变，封面缩入缩略图，背景转磨砂，迷你
    /// 内容交叉淡入）。
    private func collapseGeometry(_ p: CGFloat) -> MorphGeometry {
        let top = lerp(sourceCardFrame.minY, fullFrame.minY, p)
        let sourceRadius = sourceCardFrame.height / 2
        let card: CGRect
        let topRadius: CGFloat
        let bottomRadius: CGFloat
        if p >= morphStart {
            card = CGRect(
                x: fullFrame.minX,
                y: top,
                width: fullFrame.width,
                height: fullFrame.maxY - top
            )
            topRadius = pageTopRadius * CGFloat(1 - smoothstep(0.96, 1, p))
            bottomRadius = 0
        } else {
            // 顶边对 p 线性（拖动 1:1 跟手在末段不
            // 变速）；底边在末段后半才离开屏底收进
            // accessory（量测：封面先在屏底附近缩
            // 小、卡片底边最后才上收）。
            let q = p / morphStart
            let bottomAp = CGFloat(smoothstep(0, 0.4, q))
            card = CGRect(
                x: lerp(sourceCardFrame.minX, fullFrame.minX, q),
                y: top,
                width: lerp(sourceCardFrame.width, fullFrame.width, q),
                height: lerp(sourceCardFrame.maxY, fullFrame.maxY, bottomAp) - top
            )
            topRadius = lerp(sourceRadius, pageTopRadius, q)
            bottomRadius = lerp(sourceRadius, 0, bottomAp)
        }
        // 刚性平移：播放层位移与卡片顶边位移恒等，
        // 封面顶距全程恒定（慢放量测：顶距
        // 319–321px 不变、封面边长/横坐标恒定、歌
        // 名与控件同速下行且不透明度不变）。
        let shift = top - fullFrame.minY
        let art = artworkGeometry(
            sideAp: CGFloat(smoothstep(0.02, morphStart, p)),
            // 中心横向随边长同步收向缩略图，纵向滞
            // 后（封面先在屏底附近缩小、最后才上移
            // 落位，量测中心纵坐标末段才离开屏底）。
            centerBlendX: CGFloat(smoothstep(0.02, 0.16, p)),
            centerBlendY: CGFloat(smoothstep(0, 0.08, p)),
            anchoredTop: (target ?? fallbackTarget).visualFrame.minY + shift,
            shadowAp: CGFloat(smoothstep(morphStart, 0.6, p))
        )
        return MorphGeometry(
            card: card,
            topRadius: topRadius,
            bottomRadius: bottomRadius,
            shift: shift,
            // 背景全程不透明，末段（p<0.14）才转磨
            // 砂（量测：背景饱和度在 p≈0.14 才开始
            // 下降）。
            playerOpacity: smoothstep(0.01, 0.14, p),
            baseOpacity: 1 - smoothstep(0.01, 0.14, p),
            replicaOpacity: 1 - smoothstep(0.02, 0.1, p),
            controlsOpacity: 1,
            titleOpacity: 1,
            contentLift: 0,
            art: art
        )
    }

    /// 展开模型：迷你栏卡片向上长高（宽度/底边先
    /// 达全屏、顶边持续上升），封面从缩略图放大上
    /// 行（顶边贴卡片顶边、顶距后段才展开至落位
    /// 值），背景早期交叉淡入，歌名贴封面底边跟
    /// 随（contentLift）、控件最后淡入。
    private func expandGeometry(_ p: CGFloat) -> MorphGeometry {
        let top = lerp(sourceCardFrame.minY, fullFrame.minY, p)
        let sourceRadius = sourceCardFrame.height / 2
        let widthAp = CGFloat(smoothstep(0, 0.22, p))
        let bottom = lerp(sourceCardFrame.maxY, fullFrame.maxY, widthAp)
        let card = CGRect(
            x: lerp(sourceCardFrame.minX, fullFrame.minX, widthAp),
            y: top,
            width: lerp(sourceCardFrame.width, fullFrame.width, widthAp),
            height: bottom - top
        )
        let topRadius = lerp(
            sourceRadius,
            pageTopRadius,
            CGFloat(smoothstep(0, 0.3, p))
        ) * CGFloat(1 - smoothstep(0.92, 1, p))
        let bottomRadius = sourceRadius * (1 - widthAp)
        // 播放层随卡片顶边刚性上行；封面顶距单独
        // 建模（前段贴卡片顶边约 8pt，后段展开至
        // 落位槽位内距；增长速率低于顶边上升速率，
        // 封面中心单调上行不下沉）。
        let shift = top - fullFrame.minY
        let resolvedTarget = target ?? fallbackTarget
        let slotOffset = resolvedTarget.visualFrame.minY - fullFrame.minY
        let gap = 8 + (slotOffset - 8) * CGFloat(smoothstep(0.5, 1, p))
        let anchoredTop = top + gap
        // 边长曲线：smoothstep 中段抬升（近似
        // p^0.8，量测边长在 p≈0.5 已达全尺寸约
        // 六成、p≈0.93 约九成）。
        let sideBase = CGFloat(smoothstep(0.02, 0.92, p))
        let sideCurve = sideBase + 0.25 * sideBase * (1 - sideBase)
        let art = artworkGeometry(
            sideAp: sideCurve,
            centerBlendX: sideCurve,
            centerBlendY: CGFloat(smoothstep(0, 0.18, p)),
            anchoredTop: anchoredTop,
            shadowAp: CGFloat(smoothstep(0.55, 0.95, p))
        )
        // 歌名/控件跟随封面底边：lift 使标题渲染位
        // 置恒在封面底边下方固定间距（播放层布局中
        // 标题锚在全尺寸封面底边，展开中封面未长满
        // 时整体上移差值）。
        let artworkBottom = anchoredTop + art.scale * art.layoutSide
        let layoutArtworkBottom = resolvedTarget.visualFrame.minY + shift
            + resolvedTarget.visualFrame.width
        let lift = artworkBottom - layoutArtworkBottom
        return MorphGeometry(
            card: card,
            topRadius: topRadius,
            bottomRadius: bottomRadius,
            shift: shift,
            playerOpacity: smoothstep(0.04, 0.4, p),
            baseOpacity: 1 - smoothstep(0.04, 0.4, p),
            replicaOpacity: 1 - smoothstep(0, 0.08, p),
            controlsOpacity: smoothstep(0.45, 0.9, p),
            titleOpacity: smoothstep(0.25, 0.85, p),
            contentLift: lift,
            art: art
        )
    }

    private func artworkGeometry(
        sideAp: CGFloat,
        centerBlendX: CGFloat,
        centerBlendY: CGFloat,
        anchoredTop: CGFloat,
        shadowAp: CGFloat
    ) -> ArtworkMorphGeometry {
        let resolvedTarget = target ?? fallbackTarget
        let layoutSide = max(resolvedTarget.layoutFrame.width, 1)
        let side = lerp(
            sourceArtworkFrame.width,
            resolvedTarget.visualFrame.width,
            sideAp
        )
        let scale = side / layoutSide
        let visualRadius = lerp(
            Theme.Radius.small,
            resolvedTarget.visualCornerRadius,
            sideAp
        )
        // 顶锚定：封面顶边贴锚定顶边，中心=锚定顶
        // +边长/2，底边恒不越过歌名行；低 p 段与
        // 迷你缩略图中心交叉混合。
        let anchoredCenter = CGPoint(
            x: resolvedTarget.visualFrame.midX,
            y: anchoredTop + side / 2
        )
        let center = CGPoint(
            x: lerp(sourceArtworkFrame.midX, anchoredCenter.x, centerBlendX),
            y: lerp(sourceArtworkFrame.midY, anchoredCenter.y, centerBlendY)
        )
        return ArtworkMorphGeometry(
            layoutSide: layoutSide,
            scale: scale,
            center: center,
            clipRadius: visualRadius / max(scale, 0.001),
            shadowOpacity: Double(0.35 * shadowAp),
            shadowRadius: 28 * shadowAp,
            shadowY: 12 * shadowAp
        )
    }

    /// 目标帧未到时的估算落位（紧凑布局口径：宽=
    /// 屏宽×0.853、中心约安全区高 38%）；真实目标
    /// 到达后封面以动画跟随修正。
    private var fallbackTarget: NowPlayingArtworkTargetGeometry {
        let side = min(playerFrame.width * 0.853, playerFrame.height * 0.45)
        let frame = CGRect(
            x: playerFrame.midX - side / 2,
            y: playerFrame.minY + playerFrame.height * 0.38 - side / 2,
            width: side,
            height: side
        )
        return NowPlayingArtworkTargetGeometry(
            layoutFrame: frame,
            visualFrame: frame,
            visualCornerRadius: Theme.Radius.large
        )
    }

    private func artworkLayer(
        _ art: ArtworkMorphGeometry,
        card: CGRect
    ) -> some View {
        Group {
            if let artworkImage {
                Image(platformImage: artworkImage)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Rectangle()
                    .fill(.white.opacity(0.08))
                    .overlay {
                        Image(systemName: "music.note")
                            .font(.system(size: 48, weight: .light))
                            .foregroundStyle(.white.opacity(0.3))
                    }
            }
        }
        .frame(width: art.layoutSide, height: art.layoutSide)
        .clipShape(
            RoundedRectangle(cornerRadius: art.clipRadius, style: .continuous)
        )
        .shadow(
            color: .black.opacity(art.shadowOpacity),
            radius: art.shadowRadius,
            y: art.shadowY
        )
        .scaleEffect(art.scale)
        .position(
            x: art.center.x - card.minX,
            y: art.center.y - card.minY
        )
        // 展开落位后目标变化（歌词/队列开合、暂停缩
        // 放）时封面以页面同款弹簧跟随到新目标。
        .animation(ImmersiveArtworkTransition.animation, value: target)
    }

    // MARK: 复刻迷你栏层

    /// 与 MiniPlayerBar 同尺寸常量的静态复刻：玻璃胶
    /// 囊 + 歌名/歌手 + 播放/下一首字形（封面由单
    /// 元素封面层绘制，此处只留占位）。尺寸常量与
    /// MiniPlayerBarContent 对齐：展开封面 34/字号
    /// 14·12/间距 10/尾距 14/播放钮 34/下一首 38；
    /// inline 封面 32/字号 13·11/间距 8/尾距 10。
    private var replicaLayer: some View {
        let isInline = sourceCardFrame.width < 300
        let spacing: CGFloat = isInline ? 8 : 10
        let trailing: CGFloat = isInline ? 10 : 14
        let playWidth: CGFloat = 34
        let nextWidth: CGFloat = isInline ? 0 : 38
        let buttonHeight: CGFloat = isInline ? 32 : 34
        let artLeading = sourceArtworkFrame.minX - sourceCardFrame.minX
        let artCenterY = sourceArtworkFrame.midY - sourceCardFrame.minY
        let textLeading = artLeading + sourceArtworkFrame.width + spacing
        let playMinX = sourceCardFrame.width - trailing
            - nextWidth - (isInline ? 0 : spacing) - playWidth
        let textWidth = max(playMinX - spacing - textLeading, 0)
        let textHeight: CGFloat = isInline ? 31 : 33

        return ZStack(alignment: .topLeading) {
            Color.clear
                .glassEffect(
                    .regular,
                    in: RoundedRectangle(
                        cornerRadius: sourceCardFrame.height / 2,
                        style: .continuous
                    )
                )

            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: replicaTitle)
                    .font(AppFont.font(size: isInline ? 13 : 14, weight: .semibold))
                    .lineLimit(1)
                Text(verbatim: replicaArtist)
                    .font(AppFont.font(size: isInline ? 11 : 12, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(replicaInk)
            .frame(width: textWidth, alignment: .leading)
            .offset(x: textLeading, y: artCenterY - textHeight / 2)

            Image(systemName: replicaIsPlaying ? "pause.fill" : "play.fill")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(replicaInk)
                .frame(width: playWidth, height: buttonHeight)
                .offset(x: playMinX, y: artCenterY - buttonHeight / 2)

            if !isInline {
                Image(systemName: "forward.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(replicaInk)
                    .frame(width: nextWidth, height: buttonHeight)
                    .offset(
                        x: sourceCardFrame.width - trailing - nextWidth,
                        y: artCenterY - buttonHeight / 2
                    )
            }
        }
        .environment(\.colorScheme, replicaScheme)
    }

    // MARK: 插值工具

    private func lerp(_ from: CGFloat, _ to: CGFloat, _ p: CGFloat) -> CGFloat {
        from + (to - from) * p
    }

    private func lerp(_ from: Double, _ to: Double, _ p: Double) -> Double {
        from + (to - from) * p
    }

    private func smoothstep(
        _ edge0: CGFloat,
        _ edge1: CGFloat,
        _ x: CGFloat
    ) -> Double {
        let t = min(max((x - edge0) / (edge1 - edge0), 0), 1)
        return Double(t * t * (3 - 2 * t))
    }
}

#endif

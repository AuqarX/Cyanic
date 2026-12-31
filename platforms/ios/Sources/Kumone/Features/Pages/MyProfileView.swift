#if os(iOS)
import CoreTransferable
import PhotosUI
import Observation
import UniformTypeIdentifiers
import SwiftUI
import UIKit

/// Beans-style profile hub surface. It is intentionally a real navigation hub,
/// not a decorative replacement for Settings: every card opens the existing
/// Moumusic feature and keeps the account/source separation intact.
struct MyProfileView: View {
    @Environment(AccountStore.self) private var account
    @Environment(SettingsManager.self) private var settings
    @Environment(AppSettings.self) private var appSettings
    @Environment(QQMusicSessionStore.self) private var qqMusic
    @State private var showSettings = false
    @State private var settingsTargetPage: SettingsView.SettingsPage?
    /// 插件登录路由目标（PluginLoginRouting，阶段4
    /// 插件单路）：插件活跃时登录触发置此值弹插件
    /// 登录页；无插件时经 openLogin 落账号页未启用
    /// 态并引导去插件管理。
    @State private var pluginLoginTarget: PluginLoginTarget?
    /// 观察插件启停：账号卡文案与登录分发随插件
    /// 在场翻转即时更新（未登录态无门面变化兜底）。
    @ObservedObject private var pluginManager = PluginManager.shared
    @Environment(\.colorScheme) private var colorScheme
    private var appearance = ProfileAppearanceStore.shared
    @State private var signedInTarget: SignedInTarget?
    /// Per-platform header counts loaded with the playlist APIs, so
    /// the header 歌单 number matches the account's real playlists.
    /// Missing = not loaded / failed.
    @State private var headerPlaylistCounts: [LXCatalogPlatform: Int] = [:]
    @State private var qishuiEnrichedProfile: UserProfile?
    private enum SignedInTarget: String, Identifiable { case qq; var id: String { rawValue } }

    // MARK: - #123 A 个人主页式新增状态

    private var favorites = FavoritesStore.shared
    private var localStore = LocalPlaylistStore.shared
    private var player = PlayerService.shared
    private var pendingSync = PendingFavoriteSyncStore.shared
    @Environment(\.openLogin) private var openLogin
    /// 沉浸背景明暗（fix180 起与 App 模式同族：深色
    /// 恒深、浅色恒浅）：驱动整页前景色自适应
    /// （colorScheme 环境翻转）。状态共享给 TabView 层
    /// 迷你栏（#125：accessory 不在页面环境子树内，
    /// 须同源信号才能与页面前景同步翻转）。
    @Bindable private var backdrop = ProfileBackdropLightState.shared
    private var immersiveIsLight: Bool { backdrop.isLight }
    /// 头部计数同批拉到的云端歌单摘要（歌单横滑复用，
    /// 不重复发请求）。
    @State private var cloudSummaries: [LXCatalogPlatform: [CachedPlaylistSummary]] = [:]
    /// 当前平台官方收藏（歌单/歌手横滑合并口径与资料库、
    /// 推荐页一致）。
    @State private var officialCollections: OfficialCollectionsService.Collections?
    @State private var railsSettled = false
    /// 横滑派生缓存（#137 A20）：合并/排序/去重只在
    /// 输入变化时重算，body 直接读缓存（与资料库
    /// refreshDerivedCaches 同口径）。刷新点见
    /// refreshRailCaches 调用处与 body 的 onChange。
    @State private var cachedPlaylistEntries: [ProfilePlaylistEntry] = []
    @State private var cachedArtistEntries: [FollowedArtistEntry] = []
    /// 横滑数据所属平台：切平台才清官方收藏重拉，
    /// 同平台刷新保留旧数据上屏不闪空。
    @State private var railsPlatform: LXCatalogPlatform?
    /// 网易云歌单格计数是否已落地：未落地显示「—」，
    /// 不拿空数组的 0 冒充真实歌单数（#137 A20）。
    @State private var neteasePlaylistsSettled = false
    /// 听歌报告入口卡：本周时长读本机
    /// ListeningStatsStore（与报告页同口径），
    /// 右半耳机图片与报告页圆环共用同一存储。
    private var listeningStats = ListeningStatsStore.shared
    private var earphoneStore = ReportEarphoneImageStore.shared
    @State private var showEarphonePicker = false
    @State private var earphoneItem: PhotosPickerItem?


    /// 沉浸背景开关（设置「页面与标签栏」）：开时整页以
    /// 当前歌曲封面为背景、前景色按封面明暗自适应；
    /// 关时回到系统底色与常规深浅配色。
    private var immersiveEnabled: Bool { settings.profileImmersiveBackground }

    /// 沉浸背板实际明暗（fix180）：背板明暗与 App
    /// 模式同族——深色模式恒深色背板（壁纸对齐压暗
    /// 或封面渐变压暗）、浅色模式恒浅色背板（壁纸
    /// 对齐或封面渐变提亮），前景同口径判定，四 tab
    /// 互切不跳变；不读封面原始明暗信号。
    private var effectiveBackdropIsLight: Bool {
        immersiveEnabled && colorScheme == .light
    }

    /// 沉浸背景有效配色（拆出 body 表达式防类型检查超时）。
    private var effectiveColorScheme: ColorScheme {
        immersiveEnabled ? (effectiveBackdropIsLight ? .light : .dark) : colorScheme
    }

    /// 沉浸背景有效墨色（与 effectiveColorScheme 同源判定）。
    private var effectiveDetailInk: Color {
        immersiveEnabled
            ? (effectiveBackdropIsLight ? .black : .white)
            : (colorScheme == .light ? .black : .white)
    }

    @ViewBuilder
    private var immersiveBackground: some View {
        if immersiveEnabled {
            MyProfileImmersiveBackground(
                fallbackAvatarURL: currentPlatformAvatarURL,
                isLight: $backdrop.isLight,
                appColorScheme: colorScheme)
        }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.Spacing.page) {
                platformHome
                PlayerClearanceSpacer()
            }
            .padding(.top, Theme.Spacing.lg)
        }
        // 自绘大标题头：标题贴状态栏下方（原顶栏按钮行位），
        // 右上深浅/设置玻璃胶囊保留在大标题行与折叠栏；
        // 滚动折叠为居中小标题栏。
        .tabRootHeader(title: "我的") {
            profileHeaderCapsule
        }
        .scrollIndicators(.hidden)
        // 下拉刷新（#137 A18）：报告、四格计数与两条
        // 横滑同批重拉；别处收藏后切回本页也能手动
        // 刷到最新，不再只靠 task id 的登录态变化。
        .refreshable { await refreshProfilePage() }
        // 全屏沉浸背景（#123）：封面融合背景铺满整页（含
        // 状态栏下），与详情页同语言；背景层自成子树观察
        // 播放直读，切歌只重绘背景层。前景自适应走
        // colorScheme 环境翻转（.primary/.secondary、玻璃
        // 材质、平台字形 .primary 全部随之切换）。背板
        // 明暗与 App 模式同族（fix180）：有静态壁纸时
        // 取统一壁纸背板与其它 tab 同源，无壁纸时封面
        // 渐变按模式压暗/提亮，切换不闪白不跳变。
        .background { immersiveBackground }
        .environment(\.colorScheme, effectiveColorScheme)
        .environment(\.detailInk, effectiveDetailInk)
        .gatedAnimation(Theme.Animation.smooth, value: effectiveBackdropIsLight)
        .gatedAnimation(Theme.Animation.smooth, value: immersiveEnabled)
        // task id 纳入网易云 uid（#137 A19）：冷启动时
        // profile 未就绪先不拉官方数据，uid
        // 落地后 id 变化自动重跑本函数。
        .task(id: "\(activeProfilePlatform.rawValue)-\(isLoggedIn(activeProfilePlatform))-\(account.profile?.userId ?? 0)") {
            await loadRails()
        }
        // 横滑派生缓存的输入变化刷新点（#137 A20）：
        // 收藏/本地歌单/云端歌单/待同步意图/最近播放
        // 任一变化只重算派生数组，body 不再全量合并。
        .onChange(of: favorites.items) { _, _ in refreshRailCaches() }
        .onChange(of: favorites.tracks.count) { _, _ in refreshRailCaches() }
        .onChange(of: favorites.tracks.first?.playbackKey) { _, _ in refreshRailCaches() }
        .onChange(of: localStore.playlists) { _, _ in refreshRailCaches() }
        .onChange(of: account.userPlaylists.map { "\($0.id)|\($0.trackCount)|\($0.updateTime)" }) { _, _ in
            refreshRailCaches()
        }
        .onChange(of: cloudSummaries) { _, _ in refreshRailCaches() }
        .onChange(of: player.recentArtistNames) { _, _ in refreshRailCaches() }
        .onChange(of: pendingSync.entries.map { "\($0.entityKey)|\($0.liked)" }) { _, _ in
            refreshRailCaches()
        }
        .photosPicker(isPresented: $showEarphonePicker, selection: $earphoneItem, matching: .images)
        .onChange(of: earphoneItem) { _, item in
            guard let item else { return }
            Task { await importEarphone(item) }
        }
        .sheet(isPresented: $showSettings) {
            // sheet 不继承沉浸翻转色：设置是外观控制面，
            // 保持 App 原始深浅（与深浅按钮隔离同法）。
            SettingsSheetView()
                .environment(\.colorScheme, colorScheme)
        }
        .sheet(item: $settingsTargetPage) { page in
            SettingsSheetView(initialPage: page)
                .environment(\.colorScheme, colorScheme)
        }
        .sheet(item: $pluginLoginTarget) { target in
            PluginLoginRouting.sheetContent(for: target)
                .environment(\.colorScheme, colorScheme)
        }
        .sheet(item: $signedInTarget) { target in
            switch target {
            case .qq:
                PlatformAccountPage(platform: .tx).environment(qqMusic)
                    .environment(\.colorScheme, colorScheme)
            }
        }
    }





    /// 右上角玻璃胶囊：深浅切换与设置同处一个液态玻璃
    /// 胶囊（原系统工具栏自绘等价物），在大标题行与折叠
    /// 小标题栏各一份、交叉淡入。账号与平台入口已删，
    /// 从设置顶部账号卡进入（Destination.accountSync）。
    private var profileHeaderCapsule: some View {
        HStack(spacing: Theme.Spacing.xs) {
            // 深浅按钮读 colorScheme 决定切换方向：沉浸
            // 背景翻转了页面环境色，须把按钮隔离回 App
            // 原始深浅（方向与图标语义不变），图标颜色则
            // 单独走背景自适应墨色保证可读。
            ThemeRevealButton()
                .environment(\.colorScheme, colorScheme)
                .foregroundStyle(immersiveEnabled
                                 ? effectiveDetailInk
                                 : Color.primary)
                .font(AppFont.font(size: 16, weight: .semibold))
                .frame(width: 40, height: 44)
                .contentShape(Rectangle())
            Button {
                CrashCatcher.mark("设置入口：我的页面 gearshape")
                showSettings = true
            } label: {
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .frame(width: 40, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("设置")
        }
        .padding(.horizontal, Theme.Spacing.sm)
        .frame(height: 44)
        .compatGlass(interactive: true, flattenOnWallpaper: false, in: Capsule())
    }

    private var activeProfilePlatform: LXCatalogPlatform {
        settings.homeRecommendationMode == .netease ? .wy : settings.homeRecommendationPlatform
    }

    /// 两卡共用的液态玻璃面（#124）：玻璃作背景层单独
    /// 成容器，卡内元素（尤其头像平台圆钮）不在容器
    /// 作用域内，相邻玻璃形状不合并、圆钮圆形边缘独立。
    private var profileCardGlass: some View {
        GlassEffectContainer {
            Color.clear
                .compatGlass(flattenOnWallpaper: false, in: RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous))
        }
    }

    /// 头像右下角平台小玻璃球（fix184）：纯装饰，
    /// 只标识当前平台，不再承担切换——切换改由点按
    /// 头像本身在已登录平台间轮换（见
    /// cycleLoggedInPlatform）。保留 44pt 布局框使
    /// 视觉圆位置与原圆钮一致，但不参与命中测试。
    private func platformBall(current: LXCatalogPlatform) -> some View {
        PlatformGlyph(platform: current, size: 15)
            .foregroundStyle(.primary)
            .frame(width: 27, height: 27)
            .compatGlass(flattenOnWallpaper: false, in: Circle())
            .frame(width: 44, height: 44)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private func isLoggedIn(_ platform: LXCatalogPlatform) -> Bool {
        switch platform {
        case .wy: return account.isLoggedIn
        case .tx: return qqMusic.isLoggedIn
        case .qs: return OfficialCollectionsService.isLoggedIn(.qs)
        default: return false
        }
    }

    /// 汽水插件会话资料（第三登录平台，插件唯一供数）。
    private var qishuiProfile: UserProfile? {
        qishuiEnrichedProfile ?? pluginManager.platform(for: .qishui)?.sessionProfile
    }

    /// 未登录平台的登录流程（阶段4 插件单路）：插件
    /// 在场直弹插件登录页；不在场经 openLogin 落
    /// 账号页未启用态，引导去插件管理。
    private func presentLogin(_ platform: LXCatalogPlatform) {
        if let target = PluginLoginRouting.target(for: platform) {
            pluginLoginTarget = target
        } else {
            openLogin()
        }
    }

    /// 跳资料库 tab 并切段：通知延一拍发，等资料库页
    /// 挂载订阅后再送达，首访不丢分段（与 iPad 侧栏
    /// 收藏入口同法，IOSMainWindow 侧栏注明的坑）。
    private func openLibrary(segment: LibrarySegment) {
        DispatchQueue.main.async {
            NotificationCenter.default.post(
                name: .echoOpenLibrary, object: nil,
                userInfo: ["segment": segment.rawValue])
        }
    }

    /// 当前平台头像（沉浸背景无当前歌曲时的回退图源）。
    private var currentPlatformAvatarURL: URL? {
        let raw: String?
        switch activeProfilePlatform {
        case .wy: raw = account.profile?.avatarUrl
        case .tx: raw = qqMusic.avatarURL
        case .qs: raw = qishuiProfile?.avatarUrl
        default: raw = nil
        }
        return raw?.resizedImageURL(512)
    }

    private func selectProfilePlatform(_ platform: LXCatalogPlatform) {
        // 与首页平台切换同序：先 mode 后 platform，避免半更新
        // 的组合触发错误数据源的加载。
        settings.homeRecommendationMode = platform == .wy ? .netease : .lx
        settings.homeRecommendationPlatform = platform
    }

    /// 点按头像切换平台（fix184）：在已登录平台间
    /// 按 switcherCases 顺序轮换到下一个；当前平台
    /// 未登录时切到第一个已登录平台；仅一个已登录
    /// 平台且即当前平台时给明确反馈不切换；无已
    /// 登录平台时走当前平台现行登录流程。切换后整
    /// 页数据随 platformHome 的平台 id 重建同步切换。
    private func cycleLoggedInPlatform() {
        let loggedInPlatforms = LXCatalogPlatform.switcherCases.filter { isLoggedIn($0) }
        guard let first = loggedInPlatforms.first else {
            presentLogin(activeProfilePlatform)
            return
        }
        guard loggedInPlatforms.count > 1 else {
            if first == activeProfilePlatform {
                FeedbackCenter.shared.show("仅登录了一个平台", kind: .info)
            } else {
                selectProfilePlatform(first)
            }
            return
        }
        if let index = loggedInPlatforms.firstIndex(of: activeProfilePlatform) {
            withAnimation(.spring(response: 0.48, dampingFraction: 0.78)) {
                selectProfilePlatform(loggedInPlatforms[(index + 1) % loggedInPlatforms.count])
            }
        } else {
            withAnimation(.spring(response: 0.48, dampingFraction: 0.78)) {
                selectProfilePlatform(first)
            }
        }
    }

    @ViewBuilder
    private var platformHome: some View {
        switch activeProfilePlatform {
        case .wy:
            neteaseProfile
        case .tx:
            qqProfile
        case .qs:
            qishuiProfileCard
        default:
            MouGlassCard {
                Text("\(activeProfilePlatform.displayName) 还没有个人主页，下面这些是本机记录。")
                    .font(AppFont.font(.subheadline))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, Theme.Spacing.page)
        }
        quickEntries
        reportCard
        quickControlsGrid
    }

    private var neteaseProfile: some View {
        accountCard(
            name: account.profile?.nickname,
            avatar: account.profile?.avatarUrl,
            platform: .wy,
            title: "网易云音乐",
            loggedIn: account.isLoggedIn,
            level: account.profile?.level ?? 0,
            // 会员徽标按官方分级（fix170）：插件会员名
            // 为主、vipType 兜底；hasActiveVIP 含插件
            // membership 判定（部分 SVIP 账号 profile
            // vipType 为 0），无会员不显示徽标。
            membershipBadge: OfficialMembershipBadge.netease(
                name: account.pluginMembership?.name,
                vipType: account.vipType,
                isMember: account.hasActiveVIP,
                level: account.membershipLevel,
                iconURL: account.membershipIconURL),
            membershipText: account.isLoggedIn
                ? (account.hasActiveVIP ? nil : (account.vipLabel ?? "非会员"))
                : (PluginLoginRouting.isPluginManaged(.wy)
                    ? "登录后同步歌单和收藏"
                    : "网易云插件未启用 · 点击查看"),
            signature: account.profile?.signature,
            stats: [
                // 四格只展示（fix213）：不可点击、不进
                // 任何页面；账号卡唯一可点处是头像
                // （点按切平台）与未登录时的登录按钮。
                // 歌单格计数未落地时显示「—」，不拿
                // 空数组的 0 冒充。
                CardStat(slot: HeaderSlot(label: "关注", value: account.profile?.follows)),
                CardStat(slot: HeaderSlot(label: "歌单",
                                          value: account.isLoggedIn && neteasePlaylistsSettled
                                            ? account.userPlaylists.count : nil)),
                CardStat(slot: HeaderSlot(label: "粉丝", value: account.profile?.followeds)),
                CardStat(slot: HeaderSlot(label: "听歌", value: account.profile?.listenSongs)),
            ],
            avatarAction: { cycleLoggedInPlatform() },
            login: {
                if let target = PluginLoginRouting.target(for: .wy) {
                    pluginLoginTarget = target
                } else {
                    openLogin()
                }
            }
        )
        .task(id: account.isLoggedIn) {
            guard account.isLoggedIn else {
                neteasePlaylistsSettled = false
                return
            }
            await account.refreshLibrary()
            guard !Task.isCancelled else { return }
            neteasePlaylistsSettled = true
            // fix212: the account card renders the
            // membership badge from the host level read;
            // ask for it here (guarded, idempotent) so
            // the card shows the leveled badge.
            await account.refreshMembershipBadge()
        }
    }

    // MARK: - 沉浸账号卡（A 个人主页式）

    /// One header slot: a real metric label plus its count.
    /// nil renders "—" — the layout skeleton stays, no fake numbers.
    private struct HeaderSlot {
        let label: String
        let value: Int?
    }

    /// 账号卡四格之一：只展示数值（fix213 起四格不可
    /// 点击，无跳转）。
    private struct CardStat {
        let slot: HeaderSlot
    }

    /// A 版账号卡：大头像（72，右下液态玻璃平台圆钮）+
    /// 昵称与等级 + 平台名与登录状态 + 会员行，下方四格
    /// 数据一排。卡面走系统液态玻璃（GlassEffectContainer
    /// + glassEffect .regular，#124），沉浸背景开启时浮
    /// 在封面背景上、文字随
    /// colorScheme 环境按背景明暗自适应；关闭时为普通
    /// 分组卡面。账号管理入口维持现行（设置顶部账号卡）。
    /// fix213：卡面空白区与四格均不可点击（账号详情页
    /// 已整删）；唯一可点处是头像（点按切平台）与未
    /// 登录时的登录按钮。
    /// 已登录不显示「重新登录」按钮（现行口径）。
    @ViewBuilder
    private func accountCard(
        name: String?,
        avatar: String?,
        platform: LXCatalogPlatform,
        title: String,
        loggedIn: Bool,
        level: Int,
        levelLabel: String? = nil,
        levelIconURL: String? = nil,
        membershipBadge: OfficialMembershipBadge?,
        membershipText: String?,
        signature: String? = nil,
        stats: [CardStat],
        avatarAction: @escaping () -> Void,
        login: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.page) {
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                HStack {
                    Spacer(minLength: Theme.Spacing.none)
                    Text("点击头像切换平台")
                        .font(AppFont.font(size: 11))
                        .foregroundStyle(.secondary)
                }
                HStack(alignment: .center, spacing: Theme.Spacing.lg) {
                dualPlatformAvatar(activePlatform: platform, avatarAction: avatarAction)

                VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                    HStack(spacing: Theme.Spacing.sm) {
                        Text(loggedIn ? (name ?? title) : "未登录\(title)")
                            .font(AppFont.font(size: 19, weight: .bold))
                            .lineLimit(1)
                        if loggedIn {
                            let resolvedLevelLabel = levelLabel ?? (level > 0 ? "Lv.\(level)" : nil)
                            if let levelIconURL, let url = URL(string: levelIconURL) {
                                CachedAsyncImage(url: url, animated: false, maxPixelSize: 192, contentMode: .fit) {
                                    if let resolvedLevelLabel {
                                        levelCapsule(resolvedLevelLabel)
                                    }
                                }
                                .frame(height: 18)
                                .accessibilityLabel(resolvedLevelLabel ?? "等级")
                            } else if let resolvedLevelLabel {
                                levelCapsule(resolvedLevelLabel)
                            }
                        }
                    }
                    if loggedIn, let membershipBadge {
                        ProfileCardMembershipBadge(badge: membershipBadge)
                    } else if let membershipText {
                        Text(membershipText)
                            .font(AppFont.font(.caption))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    if let signature, !signature.isEmpty {
                        Text(signature)
                            .font(AppFont.font(size: 12.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: Theme.Spacing.none)
                if loggedIn {
                    activePlatformBadge(platform: platform, title: title)
                } else {
                    Button(action: login) {
                        Label("登录", systemImage: "person.badge.plus")
                            .font(AppFont.font(size: 12.5, weight: .semibold))
                            .padding(.horizontal, Theme.Spacing.xxl)
                            .padding(.vertical, Theme.Spacing.md)
                            .background(.primary.opacity(0.07), in: Capsule())
                    }
                    .buttonStyle(.pressable)
                    .accessibilityLabel("登录\(title)")
                }
                }
            }

            HStack(spacing: Theme.Spacing.none) {
                ForEach(Array(stats.enumerated()), id: \.offset) { _, stat in
                    cardStatCell(stat)
                }
            }
        }
        .padding(.horizontal, Theme.Spacing.page)
        .padding(.vertical, Theme.Spacing.section)
        // 卡面背景只作玻璃面（fix213）：空白区无入口
        // 控件，点按不进任何页面。
        .background { profileCardGlass }
        .padding(.horizontal, Theme.Spacing.page)
    }

    /// 双平台交叉叠放头像：当前平台压在前方高亮，另一平台
    /// 压暗退居后方；点按时两枚头像呈轨道旋转交互交换上下层。
    @ViewBuilder
    private func dualPlatformAvatar(
        activePlatform: LXCatalogPlatform,
        avatarAction: @escaping () -> Void
    ) -> some View {
        // 当前平台压前方，另一已登录平台（无则网易云）
        // 压暗退后；三平台轮换同此形态。
        let backPlatform: LXCatalogPlatform = LXCatalogPlatform.switcherCases
            .first { $0 != activePlatform && isLoggedIn($0) }
            ?? (activePlatform == .wy ? .tx : .wy)
        ZStack {
            avatarCircle(
                platform: backPlatform,
                avatarURL: platformAvatarURL(backPlatform),
                loggedIn: isLoggedIn(backPlatform),
                isFront: false
            )
            .offset(x: 11, y: 0)
            .scaleEffect(0.80)
            .rotationEffect(.degrees(backPlatform == .wy ? 14 : -14))
            .opacity(0.60)
            .brightness(-0.18)
            .zIndex(1)

            avatarCircle(
                platform: activePlatform,
                avatarURL: platformAvatarURL(activePlatform),
                loggedIn: isLoggedIn(activePlatform),
                isFront: true
            )
            .offset(x: -7, y: 0)
            .zIndex(2)
        }
        .frame(width: 78, height: 60)
        .contentShape(Rectangle())
        .onTapGesture { avatarAction() }
        .animation(.spring(response: 0.48, dampingFraction: 0.78), value: activePlatform)
        .accessibilityLabel("切换音乐平台，当前\(activePlatform.displayName)")
    }

    private func platformAvatarURL(_ platform: LXCatalogPlatform) -> String? {
        switch platform {
        case .wy: return account.isLoggedIn ? account.profile?.avatarUrl : nil
        case .tx: return qqMusic.isLoggedIn ? qqMusic.avatarURL : nil
        case .qs: return isLoggedIn(.qs) ? qishuiProfile?.avatarUrl : nil
        default: return nil
        }
    }

    @ViewBuilder
    private func avatarCircle(
        platform: LXCatalogPlatform,
        avatarURL: String?,
        loggedIn: Bool,
        isFront: Bool
    ) -> some View {
        Group {
            if loggedIn, let avatarURL {
                CachedAsyncImage(url: avatarURL.resizedImageURL(384)) {
                    PlatformMarkPlaceholder(platform: platform, size: 62)
                }
            } else {
                PlatformMarkPlaceholder(platform: platform, size: 62)
            }
        }
        .frame(width: 58, height: 58)
        .clipShape(Circle())
        .overlay(
            Circle().strokeBorder(
                Color.primary.opacity(isFront ? 0.28 : 0.10),
                lineWidth: isFront ? 1.5 : 1
            )
        )
        .shadow(color: .black.opacity(isFront ? 0.22 : 0.08), radius: isFront ? 8 : 3, y: 2)
    }

    /// 账号卡右侧当前活跃平台图标：只显示平台图标标识（无胶囊无文字）。
    private func activePlatformBadge(platform: LXCatalogPlatform, title: String) -> some View {
        PlatformGlyph(platform: platform, size: 20)
            .foregroundStyle(.primary.opacity(0.85))
            .accessibilityLabel(title)
    }

    /// 四格单元格（fix213）：纯展示，无链接无按钮，
    /// 点按无反应。
    private func cardStatCell(_ stat: CardStat) -> some View {
        headerSlot(stat.slot)
            .frame(maxWidth: .infinity)
    }

    private func headerSlot(_ slot: HeaderSlot) -> some View {
        VStack(spacing: Theme.Spacing.sm) {
            Text(slot.value.map(Self.groupedCount) ?? "—")
                .font(AppFont.font(size: 19, weight: .bold, design: .rounded))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(slot.label)
                .font(AppFont.font(.caption))
                .foregroundStyle(.secondary)
        }
        .accessibilityLabel("\(slot.label) \(slot.value.map(Self.groupedCount) ?? "暂无数据")")
    }

    /// Cached: NumberFormatter creation is comparatively expensive and this
    /// runs for every profile header stat on each render. Never mutated
    /// after creation, so concurrent use is safe.
    private static let groupedCountFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.groupingSeparator = ","
        return formatter
    }()

    private static func groupedCount(_ value: Int) -> String {
        groupedCountFormatter.string(from: NSNumber(value: value)) ?? "\(value)"
    }

    private func levelCapsule(_ text: String) -> some View {
        Text(text)
            .font(AppFont.font(size: 11, weight: .bold))
            .foregroundStyle(Theme.accent)
            .padding(.horizontal, Theme.Spacing.sm)
            .padding(.vertical, Theme.Spacing.micro)
            .background(Theme.accent.opacity(0.14), in: Capsule())
    }

    // MARK: Per-platform headers

    private var qqLevelLabel: String? {
        if let lvl = qqMusic.officialLevel {
            if let name = qqMusic.officialLevelName?.trimmingCharacters(in: .whitespacesAndNewlines),
               !name.isEmpty {
                return name
            }
            return "S\(lvl)"
        }
        return qqMusic.level > 0 ? "Lv.\(qqMusic.level)" : nil
    }

    private var qqProfile: some View {
        accountCard(
            name: qqMusic.profileName,
            avatar: qqMusic.avatarURL,
            platform: .tx,
            title: "QQ 音乐",
            loggedIn: qqMusic.isLoggedIn,
            level: qqMusic.officialLevel ?? qqMusic.level,
            levelLabel: qqLevelLabel,
            levelIconURL: qqMusic.officialLevelIconURL,
            // QQ 会员徽标同理按插件会员名分级（fix170）：
            // 无会员信息不显示，不编等级。
            // fix267: a proven-dead refresh credential
            // replaces the badge line with an explicit
            // re-login notice (transient renewal
            // failures never reach this state).
            membershipBadge: qqMusic.sessionNeedsRelogin
                ? nil
                : OfficialMembershipBadge.qq(
                    name: qqMusic.vipLabel,
                    isMember: qqMusic.isVIP == true,
                    level: qqMusic.level > 0 ? qqMusic.level : nil),
            membershipText: qqMusic.sessionNeedsRelogin
                ? "QQ 登录已失效，请重新登录"
                : qqMusic.isLoggedIn
                ? (qqMusic.isVIP == false ? "非会员" : nil)
                : (PluginLoginRouting.isPluginManaged(.tx)
                    ? "登录后同步这个平台的歌单"
                    : "QQ 音乐插件未启用 · 点击查看"),
            stats: [
                // 四格只展示（fix213）：不可点击。
                CardStat(slot: HeaderSlot(label: "关注", value: qqMusic.follows)),
                CardStat(slot: HeaderSlot(label: "歌单", value: headerPlaylistCounts[.tx])),
                CardStat(slot: HeaderSlot(label: "粉丝", value: qqMusic.fans)),
                // 听歌格（fix173）：QQ 官方听歌口径是
                // 时长不是首数——官方累计时长在场时显
                // 小时数并标「听歌时长」；官方时长取不
                // 到时才退插件统计首数，再退本机去重数
                // 并标注「本机」，不冒充官方累计。
                CardStat(slot: qqListenSlot),
            ],
            avatarAction: { cycleLoggedInPlatform() },
            login: { presentLogin(.tx) }
        )
        .task(id: headerLoadKey(.tx)) { await loadHeaderCounts(.tx) }
    }

    /// 汽水账号卡：资料取插件会话，四格取不到显示
    /// 「—」不编数；未装插件/未登录明确空态。
    private var qishuiProfileCard: some View {
        accountCard(
            name: qishuiProfile?.nickname,
            avatar: qishuiProfile?.avatarUrl,
            platform: .qs,
            title: "汽水音乐",
            loggedIn: isLoggedIn(.qs),
            level: qishuiProfile?.level ?? 0,
            membershipBadge: nil,
            membershipText: isLoggedIn(.qs)
                ? nil
                : (PluginLoginRouting.isPluginManaged(.qs)
                    ? "登录后同步这个平台的歌单"
                    : "汽水音乐插件未启用 · 点击查看"),
            stats: [
                CardStat(slot: HeaderSlot(label: "关注", value: qishuiProfile.flatMap { $0.follows > 0 ? $0.follows : nil })),
                CardStat(slot: HeaderSlot(label: "歌单", value: headerPlaylistCounts[.qs])),
                CardStat(slot: HeaderSlot(label: "粉丝", value: qishuiProfile.flatMap { $0.followeds > 0 ? $0.followeds : nil })),
                CardStat(slot: HeaderSlot(label: "听歌", value: qishuiProfile.flatMap { $0.listenSongs > 0 ? $0.listenSongs : nil })),
            ],
            avatarAction: { cycleLoggedInPlatform() },
            login: { presentLogin(.qs) }
        )
        .task(id: "qs-\(isLoggedIn(.qs))") { await loadQishuiHeaderCount() }
    }

    @MainActor
    private func loadQishuiHeaderCount() async {
        guard isLoggedIn(.qs) else { return }
        if let plugin = pluginManager.platform(for: .qishui),
           let enriched = await plugin.enrichedSessionProfile() {
            qishuiEnrichedProfile = enriched
        }
        if let lists = try? await OfficialCollectionsService.accountPlaylists(platform: .qs) {
            headerPlaylistCounts[.qs] = lists.count
        }
    }

    /// QQ 听歌格（fix173）：官方累计时长（小时）优先；
    /// 无官方时长时退首数口径（插件统计 → 本机去重
    /// 并标注），两者皆无渲染「—」。
    private var qqListenSlot: HeaderSlot {
        if let total = qqMusic.officialTotalSeconds {
            // Sub-hour totals read in minutes, sub-minute
            // in seconds (fix176 + review fix) so a real
            // official total never shows 0.
            // fix191: a today-floor total is labeled 今日
            // so the header never passes a one-day floor
            // off as the lifetime figure.
            let floor = qqMusic.officialTotalIsTodayFloor
            if total >= 3_600 {
                return HeaderSlot(label: floor ? "今日时长" : "听歌时长", value: total / 3_600)
            }
            if total >= 60 {
                return HeaderSlot(label: floor ? "今日分钟" : "听歌分钟", value: total / 60)
            }
            return HeaderSlot(label: floor ? "今日秒数" : "听歌秒数", value: total)
        }
        return HeaderSlot(
            label: qqMusic.listenSongsIsLocal ? "听歌·本机" : "听歌",
            value: qqMusic.effectiveListenSongs)
    }

    // MARK: Header count loading

    /// Keyed on login state only: loadHeaderCounts calls refreshProfile,
    /// which bumps sessionRevision — keying on the revision would make
    /// the task retrigger itself forever. Platform switches rebuild the
    /// home via platformHome's identity, so counts still reload then.
    private func headerLoadKey(_ platform: LXCatalogPlatform) -> String {
        switch platform {
        case .tx: return "tx-\(qqMusic.isLoggedIn)"
        default: return platform.rawValue
        }
    }

    /// Loads the header's 歌单 count from the cached
    /// playlist summaries, so the numbers agree with the account's
    /// real playlists without a second network request: cached counts
    /// paint instantly, the profile refresh and the list load run
    /// concurrently, and the list request itself is coalesced through
    /// the shared cache. Failures leave the slots on "—".
    @MainActor
    private func loadHeaderCounts(_ platform: LXCatalogPlatform) async {
        let started = Date()
        let cache = PlatformPlaylistListCache.shared
        switch platform {
        case .tx:
            guard qqMusic.isLoggedIn else { return }
            let account = PlatformPlaylistLoader.accountFingerprint(.tx)
            applyHeaderCounts(platform: .tx, cache: cache, account: account, started: started)
            async let profileRefresh: Void = qqMusic.refreshProfile()
            async let summaries = loadHeaderSummaries(cache: cache, account: account) {
                // 自建歌单走收藏门面（阶段4 插件单路：
                // 插件 userPlaylists 同口径回 PlaylistItem）。
                let lists = try await OfficialCollectionsService.accountPlaylists(platform: .tx)
                var seen = Set<String>()
                return lists.filter { seen.insert($0.id).inserted }.map {
                    CachedPlaylistSummary(id: $0.id, name: $0.name,
                                          coverURL: $0.coverURL, trackCount: $0.trackCount)
                }
            }
            _ = await profileRefresh
            if let summaries = await summaries,
               PlatformPlaylistLoader.accountFingerprint(.tx) == account {
                cloudSummaries[.tx] = summaries
                headerPlaylistCounts[.tx] = summaries.count
                PlaylistLoadTiming.log(
                    category: "我的页分区", message: "QQ 头部计数已加载",
                    detail: "歌单数：\(summaries.count) · 总耗时：\(PlaylistLoadTiming.milliseconds(since: started))ms")
            }
        default:
            break
        }
    }

    /// Paints header counts from cache before any network work.
    @MainActor
    private func applyHeaderCounts(platform: LXCatalogPlatform,
                                   cache: PlatformPlaylistListCache,
                                   account: String, started: Date) {
        guard let entry = cache.entry(platform: platform, account: account) else { return }
        cloudSummaries[platform] = entry.summaries
        headerPlaylistCounts[platform] = entry.summaries.count
        PlaylistLoadTiming.log(
            category: "我的页分区", message: "\(platform.displayName)头部计数缓存命中",
            detail: "歌单数：\(entry.summaries.count) · 缓存耗时：\(PlaylistLoadTiming.milliseconds(since: started))ms")
    }

    /// Fresh cache short-circuits; otherwise the load coalesces with
    /// any in-flight request for the same platform + account.
    @MainActor
    private func loadHeaderSummaries(
        cache: PlatformPlaylistListCache, account: String,
        fetch: @escaping () async throws -> [CachedPlaylistSummary]?
    ) async -> [CachedPlaylistSummary]? {
        // The platform is recoverable from the account fingerprint
        // prefix ("tx:…").
        let platform: LXCatalogPlatform
        if account.hasPrefix("tx:") { platform = .tx }
        else { return nil }
        if let entry = cache.entry(platform: platform, account: account),
           cache.isFresh(entry) {
            return entry.summaries
        }
        return try? await cache.load(platform: platform, account: account) {
            guard let summaries = try await fetch() else {
                throw HeaderCountError.missingCredential
            }
            return summaries
        }
    }

    private enum HeaderCountError: LocalizedError {
        case missingCredential

        var errorDescription: String? { "登录凭证缺失" }
    }

    // MARK: - 四入口（取代三小球）

    /// 红心歌曲 / 最近播放 / 听歌排行 / 下载管理一行四
    /// 入口：圆形玻璃图标 + 文字，红心实心红、其余
    /// 中性（随 colorScheme 环境在沉浸背景下自适应）。
    /// 听歌排行进独立排行页（Destination.listeningRank，
    /// 平台跟随本页平台球）；下载管理跳资料库已下载段
    /// （echoOpenLibrary 通知切 tab + 切段，与 iPad
    /// 侧栏收藏入口同机制）。
    private var quickEntries: some View {
        HStack(spacing: Theme.Spacing.none) {
            entryLink("最近播放", icon: "clock.fill", tint: .primary, destination: .recents)
            Spacer(minLength: Theme.Spacing.none)
            entryLink("听歌排行", icon: "chart.bar.fill", tint: .primary,
                      destination: .listeningRank(activeProfilePlatform))
            Spacer(minLength: Theme.Spacing.none)
            sleepTimerEntry
            Spacer(minLength: Theme.Spacing.none)
            entryLink("账号同步", icon: "arrow.triangle.2.circlepath", tint: .primary,
                      destination: .accountSync)
        }
        .padding(.horizontal, Theme.Spacing.section)
    }

    private var sleepTimerEntry: some View {
        let timer = player.sleepTimer
        return Menu {
            ForEach([15, 30, 45, 60, 90], id: \.self) { minutes in
                Button("\(minutes) 分钟") {
                    timer.schedule(afterMinutes: minutes)
                }
                .disabled(!player.hasCurrentTrack)
            }
            Button {
                timer.scheduleAtEndOfCurrentTrack()
            } label: {
                Label("当前歌曲结束时停止", systemImage: "music.note")
            }
            .disabled(!player.hasCurrentTrack)
            if timer.state.isActive {
                Divider()
                Button("取消睡眠定时", role: .destructive) {
                    timer.cancel()
                }
            }
        } label: {
            entryLabel(
                timer.state.isActive ? "定时中" : "睡眠定时",
                icon: timer.state.isActive ? "timer.circle.fill" : "moon.zzz.fill",
                tint: timer.state.isActive ? Theme.accent : .primary
            )
        }
    }

    private func entryLink(_ title: String, icon: String, tint: Color,
                           destination: Destination) -> some View {
        NavigationLink(value: destination) {
            entryLabel(title, icon: icon, tint: tint)
                .libraryZoomSource(destination.zoomSourceID)
        }
        .buttonStyle(.plain)
    }

    private func entryLabel(_ title: String, icon: String, tint: Color) -> some View {
        VStack(spacing: Theme.Spacing.sm) {
            Image(systemName: icon)
                .font(.system(size: 21, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 52, height: 52)
                .artistGlass(interactive: true, in: Circle())
            Text(title)
                .font(AppFont.font(size: 12, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .contentShape(Rectangle())
        .accessibilityLabel(Text(verbatim: title))
    }

    // MARK: - 听歌报告卡

    /// 报告入口卡（取代内嵌报告分区）：左侧本周听歌
    /// 时长大数字（本机 ListeningStatsStore 周聚合，
    /// 与报告页同口径），右半区域为耳机图片区
    /// （2026-12-19 用户定版：原歌手排行板块删除，
    /// 改上传自定义耳机图片，与报告页圆环共用同一
    /// 存储）；点卡片其余区域进完整报告页
    /// （Destination.listeningReport）。
    private var reportCard: some View {
        NavigationLink(value: Destination.listeningReport) {
            VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
                HStack(spacing: Theme.Spacing.md) {
                    Image(systemName: "waveform.path.ecg")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Theme.accent)
                    Text("听歌报告")
                        .font(AppFont.font(size: 16, weight: .bold))
                        .foregroundStyle(.primary)
                    Text("本周")
                        .font(AppFont.font(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: Theme.Spacing.md)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                reportCardBody
            }
            .padding(Theme.Spacing.page)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background { profileCardGlass }
            // 整卡登记为 zoom 源（#125）：点按形变展开到
            // 完整报告页，与点歌单进详情同口径。
            .libraryZoomSource(Destination.listeningReport.zoomSourceID)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, Theme.Spacing.page)
        .accessibilityLabel("听歌报告，本周")
    }

    @ViewBuilder
    private var reportCardBody: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            HStack(alignment: .center, spacing: Theme.Spacing.page) {
                VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                    Text(reportDurationText)
                        .font(AppFont.font(size: 30, weight: .bold, design: .rounded))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                    Text("本周听歌（本机记录）")
                        .font(AppFont.font(size: 11))
                        .foregroundStyle(.secondary)
                    if reportWeekSeconds <= 0 {
                        Text("本周还没有听歌记录，听几首歌后这里会生成你的报告")
                            .font(AppFont.font(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                weeklyBarChart
            }

            let topTracks = weeklyTopTracks
            Divider().opacity(0.3)
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                HStack(alignment: .center) {
                    Text("Top 3 本周单曲")
                        .font(AppFont.font(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: Theme.Spacing.sm)
                    compactEarphoneArea
                }
                if !topTracks.isEmpty {
                    ForEach(Array(topTracks.enumerated()), id: \.offset) { _, item in
                        HStack(spacing: Theme.Spacing.sm) {
                            CachedAsyncImage(url: item.track.album.picUrl?.resizedImageURL(128)) {
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .fill(.primary.opacity(0.08))
                            }
                            .frame(width: 26, height: 26)
                            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                            Text(item.track.name)
                                .font(AppFont.font(size: 12.5, weight: .medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text("— \(item.track.artistNames)")
                                .font(AppFont.font(size: 12))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                    }
                } else {
                    Text("本周还没有单曲播放记录")
                        .font(AppFont.font(size: 11))
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }

    /// 本周 7 天柱状缩略图（周日到周六）。
    private var weeklyBarChart: some View {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        let weekday = cal.component(.weekday, from: today)
        let sunday = cal.date(byAdding: .day, value: -(weekday - 1), to: today) ?? today
        let daySeconds: [Double] = (0..<7).map { offset in
            guard let start = cal.date(byAdding: .day, value: offset, to: sunday),
                  let end = cal.date(byAdding: .day, value: 1, to: start) else { return 0 }
            return listeningStats.seconds(from: start, to: end)
        }
        let maxSec = max(daySeconds.max() ?? 0, 1)

        return HStack(alignment: .bottom, spacing: 6) {
            ForEach(0..<7, id: \.self) { index in
                let ratio = daySeconds[index] / maxSec
                let barHeight = max(6, CGFloat(ratio) * 44)
                Capsule()
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(red: 0.30, green: 0.90, blue: 0.80),
                                Color(red: 0.48, green: 0.44, blue: 0.96),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .frame(width: 7, height: barHeight)
                    .opacity(daySeconds[index] > 0 ? 1.0 : 0.25)
            }
        }
        .frame(height: 48, alignment: .bottom)
        .accessibilityHidden(true)
    }

    /// 缩小版自定义耳机图：放在「Top 3 本周单曲」同行右侧。
    @ViewBuilder
    private var compactEarphoneArea: some View {
        if let image = earphoneStore.image {
            Menu {
                Button {
                    showEarphonePicker = true
                } label: {
                    Label("更换图片", systemImage: "photo")
                }
                Button(role: .destructive) {
                    earphoneStore.clear()
                } label: {
                    Label("删除图片", systemImage: "trash")
                }
            } label: {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 44, height: 30)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        } else {
            Button {
                showEarphonePicker = true
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "headphones")
                        .font(.system(size: 12, weight: .semibold))
                    Text("耳机图")
                        .font(AppFont.font(size: 11, weight: .medium))
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, Theme.Spacing.sm)
                .padding(.vertical, 4)
                .background(.primary.opacity(0.06), in: Capsule())
            }
            .buttonStyle(.plain)
        }
    }

    private var weeklyTopTracks: [(track: Track, seconds: Double)] {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        let weekday = cal.component(.weekday, from: today)
        let sunday = cal.date(byAdding: .day, value: -(weekday - 1), to: today) ?? today
        let end = cal.date(byAdding: .day, value: 7, to: sunday) ?? today
        let weekEvents = listeningStats.events(from: sunday, to: end)
        var buckets: [String: (track: Track, seconds: Double)] = [:]
        for ev in weekEvents {
            let key = ev.track.playbackKey
            if let existing = buckets[key] {
                buckets[key] = (existing.track, existing.seconds + ev.seconds)
            } else {
                buckets[key] = (ev.track, ev.seconds)
            }
        }
        return buckets.values
            .sorted { $0.seconds > $1.seconds }
            .prefix(3)
            .map { $0 }
    }

    // MARK: - 2x2 快捷控制

    private var quickControlsGrid: some View {
        let tier = PowerConstraintPolicy.tierNow
        let powerSavingOn = appSettings.globalPowerSavingEnabled
        let tierText: String = {
            if powerSavingOn { return "全局省电已开 · 降频降载" }
            switch tier {
            case .normal: return "正常 · 全速"
            case .fair: return "微热 · 自动降载"
            case .constrained: return "受限 · 省电护航"
            case .critical: return "过热 · 强力保护"
            }
        }()
        let activePluginCount = pluginManager.plugins.count
        let pendingPluginCount = pluginManager.pluginsAwaitingApproval.count
        let pluginSummary = pendingPluginCount > 0
            ? "\(pendingPluginCount) 个待确认"
            : "\(activePluginCount) 个已安装"

        return LazyVGrid(
            columns: [
                GridItem(.flexible(), spacing: Theme.Spacing.md),
                GridItem(.flexible(), spacing: Theme.Spacing.md),
            ],
            spacing: Theme.Spacing.md
        ) {
            // 1. 省电与温控（替换 EQ）：点击一键切省电，右上小钮直达电池用量
            Button {
                Haptics.selectionHaptic()
                appSettings.globalPowerSavingEnabled.toggle()
            } label: {
                controlTile(
                    icon: powerSavingOn || tier >= .fair ? "bolt.shield.fill" : "bolt.fill",
                    iconTint: powerSavingOn ? .green : (tier >= .fair ? .orange : .primary),
                    title: "省电与温控",
                    subtitle: tierText,
                    isActive: powerSavingOn,
                    trailingAction: {
                        settingsTargetPage = .batteryUsage
                    }
                )
            }
            .buttonStyle(.plain)

            // 2. AutoMix
            Button {
                Haptics.selectionHaptic()
                let next = !player.autoMixEnabled
                AutoMix017Preferences.shared.isEnabled = next
                player.setAutoMixEnabled(next)
            } label: {
                controlTile(
                    icon: "point.topleft.down.to.point.bottomright.curvepath",
                    iconTint: player.autoMixEnabled ? Theme.accent : .primary,
                    title: "AutoMix",
                    subtitle: player.autoMixEnabled ? "智能混音中" : "已关闭",
                    isActive: player.autoMixEnabled
                )
            }
            .buttonStyle(.plain)

            // 3. 插件与音源
            Button {
                settingsTargetPage = .plugins
            } label: {
                controlTile(
                    icon: "checkmark.seal.fill",
                    iconTint: pendingPluginCount > 0 ? .orange : .green,
                    title: "插件与音源",
                    subtitle: pluginSummary,
                    isActive: false
                )
            }
            .buttonStyle(.plain)

            // 4. 缓存管理
            Button {
                settingsTargetPage = .storage
            } label: {
                controlTile(
                    icon: "internaldrive.fill",
                    iconTint: .primary,
                    title: "缓存管理",
                    subtitle: "清理与备份",
                    isActive: false
                )
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, Theme.Spacing.page)
    }

    private func controlTile(
        icon: String,
        iconTint: Color,
        title: String,
        subtitle: String,
        isActive: Bool,
        trailingAction: (() -> Void)? = nil
    ) -> some View {
        HStack(spacing: Theme.Spacing.md) {
            Image(systemName: icon)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(iconTint)
                .frame(width: 30, height: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(AppFont.font(size: 13.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(subtitle)
                    .font(AppFont.font(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if let trailingAction {
                Button(action: trailingAction) {
                    Image(systemName: "chart.line.uptrend.xyaxis")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(6)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("查看电池用量报告")
            }
        }
        .padding(.horizontal, Theme.Spacing.lg)
        .padding(.vertical, Theme.Spacing.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background { profileCardGlass }
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                .strokeBorder(isActive ? Theme.accent.opacity(0.45) : .clear, lineWidth: 1)
        )
    }

    /// 本周本机听歌秒数（周日起的日历周，与报告页
    /// ReportPeriodKind.week 的 offset 0 区间同口径）。
    private var reportWeekSeconds: Double {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        let weekday = cal.component(.weekday, from: today)
        let sunday = cal.date(byAdding: .day, value: -(weekday - 1), to: today) ?? today
        let end = cal.date(byAdding: .day, value: 7, to: sunday) ?? today
        return listeningStats.seconds(from: sunday, to: end)
    }

    private var reportDurationText: String {
        let minutes = reportWeekSeconds / 60
        guard minutes > 0 else { return "—" }
        if minutes >= 60 {
            return String(format: "%.1f 小时", minutes / 60)
        }
        return "\(Int(minutes.rounded())) 分钟"
    }

    /// 入口卡右半耳机图片区（2026-12-19 用户定版：
    /// 占卡片右半区域、完整落在卡内不溢出；与报告页
    /// 圆环共用 ReportEarphoneImageStore 同一张图；
    /// 内层控件拦截点按，不误触发整卡进报告）。上传
    /// 后图片直接呈现在卡片上：无底板方框、无描边、
    /// 无圆角裁剪，透明底图主体浮在卡片底色上、不
    /// 透明图按原图完整呈现（fit 不裁切）；未上传时
    /// 保留底板占位形态，上传入口可辨识（10:56 定
    /// 版）。交互（10:59 定版）：未上传点按直接选图；
    /// 已上传点按在原地弹出系统液态玻璃菜单（上
    /// 「更换图片」、下「删除图片」红色字），原长按
    /// 菜单移除、统一为点按菜单。
    @ViewBuilder
    private var earphoneImageArea: some View {
        if let image = earphoneStore.image {
            Menu {
                Button {
                    showEarphonePicker = true
                } label: {
                    Label("更换图片", systemImage: "photo")
                }
                Button(role: .destructive) {
                    earphoneStore.clear()
                } label: {
                    Label("删除图片", systemImage: "trash")
                }
            } label: {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 132, height: 92)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(Text(verbatim: "更换耳机图片"))
        } else {
            Button {
                showEarphonePicker = true
            } label: {
                VStack(spacing: Theme.Spacing.xs) {
                    Image(systemName: "headphones")
                        .font(.system(size: 24, weight: .medium))
                    Text("上传耳机图片")
                        .font(AppFont.font(size: 11, weight: .medium))
                }
                .foregroundStyle(.secondary)
                .frame(width: 132, height: 92)
                .background(
                    Color.primary.opacity(0.06),
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: "上传耳机图片"))
        }
    }

    @MainActor
    private func importEarphone(_ item: PhotosPickerItem) async {
        defer { earphoneItem = nil }
        do {
            guard let data = try await loadEarphoneImageData(from: item),
                  earphoneStore.save(data: data) else {
                FeedbackCenter.shared.show("无法读取图片，请重新选择", kind: .failure)
                return
            }
            FeedbackCenter.shared.show("耳机图片已更新", kind: .success)
        } catch {
            FeedbackCenter.shared.show("耳机图片读取失败，请检查照片权限", kind: .failure)
        }
    }

    private func loadEarphoneImageData(from item: PhotosPickerItem) async throws -> Data? {
        do {
            if let data = try await item.loadTransferable(type: Data.self),
               UIImage(data: data) != nil {
                return data
            }
        } catch {
            // 落到图片表示再试一次（与报告页同口径）。
        }
        return try await item.loadTransferable(type: ProfileEarphoneImageTransfer.self)?.data
    }

    // MARK: - 我的歌单横滑

    /// 歌单横滑条目：我喜欢打头，自建/云端/收藏混排，
    /// 与资料库歌手段同一合并口径（待删意图隐藏、按
    /// 平台|id 去重），只取当前平台 + 本地歌单。
    private struct ProfilePlaylistEntry: Identifiable {
        enum Kind {
            case liked
            case local(LocalPlaylist)
            case cloud(LXCatalogPlatform, CachedPlaylistSummary)
            case netease(PlaylistSummary)
            case official(OfficialCollectionsService.PlaylistItem)
            case favorite(FavoriteCollection)
        }

        let id: String
        let name: String
        let coverURL: String?
        let subtitle: String
        let platform: LXCatalogPlatform?
        let destination: Destination
        let kind: Kind

        /// 兜底我喜欢卡与红心歌曲入口同 destination，
        /// zoom 源只登记入口一处，避免同 ID 重复登记。
        var zoomID: String? {
            if case .liked = kind { return nil }
            return destination.zoomSourceID
        }
    }

    private var playlistsRail: some View {
        let entries = cachedPlaylistEntries
        return VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            HomeSectionHeader(title: "我的歌单") {
                Button {
                    openLibrary(segment: .playlists)
                } label: {
                    Text("查看全部")
                        .font(AppFont.font(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
            if entries.isEmpty {
                Text(railsSettled
                     ? "还没有歌单，登录或导入歌单后会显示在这里"
                     : "正在加载歌单…")
                    .font(AppFont.font(.subheadline))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, Theme.Spacing.page)
                    .padding(.vertical, Theme.Spacing.lg)
            } else {
                HorizontalShelfRow(rowHeight: 196) {
                    ForEach(entries) { entry in
                        NavigationLink(value: entry.destination) {
                            CoverCardBody(
                                coverURL: entry.coverURL?.resizedImageURL(384),
                                title: entry.name,
                                subtitle: entry.subtitle,
                                compactText: true,
                                zoomSourceID: entry.zoomID
                            )
                            .overlay(alignment: .topTrailing) {
                                if let platform = entry.platform {
                                    PlatformGlyph(platform: platform, size: 16)
                                        .foregroundStyle(.secondary)
                                        .padding(Theme.Spacing.sm)
                                        .accessibilityHidden(true)
                                }
                            }
                        }
                        .buttonStyle(.interactiveCard)
                        .collectionContextMenu(profilePlaylistMenuModel(entry))
                    }
                }
            }
        }
    }

    /// 横滑条目合并：我喜欢 → 本平台云端歌单（网易云按
    /// 官方 updateTime 降序，其余保持官方顺序，接口无
    /// 更新时间不编造）→ 官方收藏歌单（去重）→ 本地
    /// 歌单 → 本地收藏歌单（去重），取前 10 张。
    private func computeProfilePlaylistEntries() -> [ProfilePlaylistEntry] {
        let platform = activeProfilePlatform
        var entries: [ProfilePlaylistEntry] = []
        var seen = Set<String>()

        func append(_ entry: ProfilePlaylistEntry, key: String) {
            guard seen.insert(key).inserted else { return }
            entries.append(entry)
        }

        // 我喜欢的音乐打头：优先真实云端喜欢歌单，
        // 无云端时落到红心歌曲页（本地收藏仍可达）。
        if platform == .wy, let liked = account.userPlaylists.first(where: \.isLikedSongsList),
           PendingFavoriteSyncStore.shared.intent(
               kind: .playlist, source: "wy", providerID: String(liked.id)) != false {
            append(ProfilePlaylistEntry(
                id: "liked|wy|\(liked.id)", name: "我喜欢的音乐",
                coverURL: liked.coverURL,
                subtitle: liked.trackCount > 0 ? "\(liked.trackCount) 首" : "红心歌曲",
                platform: .wy, destination: .playlist(liked.id),
                kind: .netease(liked)), key: "wy|\(liked.id)")
        } else if let liked = (cloudSummaries[platform] ?? []).first(where: {
            $0.isLiked || $0.name.contains("我喜欢")
        }) {
            append(ProfilePlaylistEntry(
                id: "liked|\(platform.rawValue)|\(liked.id)", name: "我喜欢的音乐",
                coverURL: liked.coverURL,
                subtitle: liked.trackCount > 0 ? "\(liked.trackCount) 首" : "红心歌曲",
                platform: platform, destination: cloudDestination(platform, liked),
                kind: .cloud(platform, liked)), key: "\(platform.rawValue)|\(liked.id)")
        } else {
            append(ProfilePlaylistEntry(
                id: "likedSongs", name: "我喜欢的音乐",
                coverURL: favorites.tracks.first?.album.picUrl,
                subtitle: "红心歌曲",
                platform: platform == .aggregate ? nil : platform,
                destination: .likedSongs, kind: .liked), key: "likedSongs")
        }

        if platform == .wy {
            let own = account.userPlaylists
                .filter { !$0.isLikedSongsList }
                .sorted { $0.updateTime > $1.updateTime }
            for playlist in own {
                guard PendingFavoriteSyncStore.shared.intent(
                    kind: .playlist, source: "wy", providerID: String(playlist.id)) != false
                else { continue }
                append(ProfilePlaylistEntry(
                    id: "wy|\(playlist.id)", name: playlist.name,
                    coverURL: playlist.coverURL,
                    subtitle: playlist.trackCount > 0 ? "\(playlist.trackCount) 首" : "",
                    platform: .wy, destination: .playlist(playlist.id),
                    kind: .netease(playlist)), key: "wy|\(playlist.id)")
            }
        } else {
            for summary in cloudSummaries[platform] ?? [] {
                guard PendingFavoriteSyncStore.shared.intent(
                    kind: .playlist, source: platform.rawValue, providerID: summary.id) != false
                else { continue }
                append(ProfilePlaylistEntry(
                    id: "cloud|\(platform.rawValue)|\(summary.id)", name: summary.name,
                    coverURL: summary.coverURL,
                    subtitle: summary.trackCount > 0 ? "\(summary.trackCount) 首" : "",
                    platform: platform, destination: cloudDestination(platform, summary),
                    kind: .cloud(platform, summary)), key: "\(platform.rawValue)|\(summary.id)")
            }
        }

        for item in officialCollections?.playlists ?? [] {
            guard PendingFavoriteSyncStore.shared.intent(
                kind: .playlist, source: platform.rawValue, providerID: item.id) != false
            else { continue }
            let key = "\(platform.rawValue)|\(item.id)"
            let nameKey = "\(platform.rawValue)|name|\(item.name)"
            guard !seen.contains(key), !seen.contains(nameKey) else { continue }
            seen.insert(nameKey)
            append(ProfilePlaylistEntry(
                id: "official|\(key)", name: item.name,
                coverURL: item.coverURL,
                subtitle: item.trackCount > 0 ? "\(item.trackCount) 首" : "收藏歌单",
                platform: platform, destination: officialDestination(item),
                kind: .official(item)), key: key)
        }

        for playlist in localStore.playlists {
            append(ProfilePlaylistEntry(
                id: "local|\(playlist.id.uuidString)", name: playlist.name,
                coverURL: playlist.coverURL,
                subtitle: playlist.tracks.isEmpty ? "本地歌单" : "\(playlist.tracks.count) 首",
                platform: nil, destination: .localPlaylist(playlist.id),
                kind: .local(playlist)), key: "local|\(playlist.id.uuidString)")
        }

        for item in favorites.items where item.kind == .playlist
            && LibraryView.platform(forSource: item.source) == platform {
            let key = "\(platform.rawValue)|\(item.providerID)"
            let nameKey = "\(platform.rawValue)|name|\(item.name)"
            guard !seen.contains(key), !seen.contains(nameKey),
                  let destination = favoriteDestination(item) else { continue }
            seen.insert(nameKey)
            append(ProfilePlaylistEntry(
                id: "favorite|\(item.id)", name: item.name,
                coverURL: item.coverURL,
                subtitle: "收藏歌单",
                platform: platform, destination: destination,
                kind: .favorite(item)), key: key)
        }

        return Array(entries.prefix(10))
    }

    private func cloudDestination(_ platform: LXCatalogPlatform,
                                  _ summary: CachedPlaylistSummary) -> Destination {
        switch platform {
        case .wy:
            return .playlist(Int(summary.id) ?? 0)
        case .tx:
            return .lxPlaylist(source: .tx, id: summary.id)
        default:
            return .accountPlaylist(AccountPlaylistRoute(
                platform: platform, id: summary.id, name: summary.name,
                coverURL: summary.coverURL, trackCount: summary.trackCount,
                ownerId: summary.ownerId, isLiked: summary.isLiked))
        }
    }

    private func officialDestination(_ item: OfficialCollectionsService.PlaylistItem) -> Destination {
        if item.source == .wy, let id = Int(item.id) { return .playlist(id) }
        return .lxPlaylist(source: item.source, id: item.id)
    }

    private func favoriteDestination(_ item: FavoriteCollection) -> Destination? {
        switch item.source.lowercased() {
        case "wy", "163", "netease", "neteasecloudmusic", "cloudmusic":
            return Int(item.providerID).map { Destination.playlist($0) }
        case "tx", "qq", "qqmusic", "qq-music":
            return .lxPlaylist(source: .tx, id: item.providerID)
        case "kg", "kugou":
            return .lxPlaylist(source: .kg, id: item.providerID)
        case "kw", "kuwo":
            return .lxPlaylist(source: .kw, id: item.providerID)
        // Legacy dz/ytm playlist bookmarks (build132)
        // stay listed but no longer open a detail page;
        // their tracks still play via the LX chain.
        default:
            return nil
        }
    }

    /// 横滑歌单长按菜单（统一口径，与资料库 playlistMenuModel
    /// 同语义）：自己的云端/本地歌单无收藏星星，官方收藏与
    /// 本地收藏走本地优先收藏切换。
    private func profilePlaylistMenuModel(_ entry: ProfilePlaylistEntry) -> CollectionMenuModel {
        let shareContent: OfficialShareContent
        let isCollected: (@MainActor () -> Bool)?
        let toggleCollect: (@MainActor () -> Void)?
        let notInterested: (@MainActor () -> Void)?
        switch entry.kind {
        case .liked:
            shareContent = OfficialShareContent(
                url: nil, title: entry.name,
                coverURL: entry.coverURL?.resizedImageURL(512),
                fallbackText: entry.name)
            isCollected = nil
            toggleCollect = nil
            notInterested = nil
        case .local(let playlist):
            shareContent = OfficialShareContent(
                url: nil, title: entry.name,
                coverURL: entry.coverURL?.resizedImageURL(512),
                fallbackText: localStore.exportText(playlist))
            isCollected = nil
            toggleCollect = nil
            notInterested = nil
        case .netease(let playlist):
            shareContent = OfficialShareLinkBuilder.playlistContent(
                platform: .wy, id: String(playlist.id), title: entry.name,
                coverURL: entry.coverURL?.resizedImageURL(512))
            // 自己创建的歌单无收藏语义；订阅（收藏）的歌单
            // 走本地优先收藏切换（与资料库同口径）。
            if playlist.subscribed {
                isCollected = {
                    OfficialCollectionsService.entityDisplayCollected(
                        kind: .playlist, platform: .wy,
                        providerID: String(playlist.id), officialState: true)
                }
                toggleCollect = {
                    let target = !OfficialCollectionsService.entityDisplayCollected(
                        kind: .playlist, platform: .wy,
                        providerID: String(playlist.id), officialState: true)
                    OfficialCollectionsService.setEntityCollected(
                        kind: .playlist, platform: .wy,
                        providerID: String(playlist.id),
                        name: playlist.name, coverURL: playlist.coverURL,
                        subtitle: nil, collected: target)
                }
                notInterested = {
                    NotInterestedStore.shared.markPlaylist(
                        platform: .wy, id: String(playlist.id))
                }
            } else {
                isCollected = nil
                toggleCollect = nil
                notInterested = nil
            }
        case .cloud(let platform, let summary):
            shareContent = OfficialShareLinkBuilder.playlistContent(
                platform: platform, id: summary.id, title: entry.name,
                coverURL: entry.coverURL?.resizedImageURL(512))
            isCollected = nil
            toggleCollect = nil
            notInterested = nil
        case .official(let item):
            let platform = entry.platform ?? item.source
            shareContent = OfficialShareLinkBuilder.playlistContent(
                platform: platform, id: item.id, title: entry.name,
                coverURL: entry.coverURL?.resizedImageURL(512))
            isCollected = {
                OfficialCollectionsService.entityDisplayCollected(
                    kind: .playlist, platform: platform, providerID: item.id,
                    officialState: true)
            }
            toggleCollect = {
                let target = !OfficialCollectionsService.entityDisplayCollected(
                    kind: .playlist, platform: platform, providerID: item.id,
                    officialState: true)
                OfficialCollectionsService.setEntityCollected(
                    kind: .playlist, platform: platform, providerID: item.id,
                    name: item.name, coverURL: item.coverURL,
                    subtitle: nil, collected: target)
            }
            notInterested = {
                NotInterestedStore.shared.markPlaylist(platform: platform, id: item.id)
            }
        case .favorite(let item):
            let platform = entry.platform ?? activeProfilePlatform
            shareContent = OfficialShareLinkBuilder.playlistContent(
                platform: platform, id: item.providerID, title: entry.name,
                coverURL: entry.coverURL?.resizedImageURL(512))
            isCollected = {
                favorites.contains(kind: .playlist, source: item.source,
                                   providerID: item.providerID)
            }
            toggleCollect = {
                if favorites.contains(kind: .playlist, source: item.source,
                                      providerID: item.providerID) {
                    favorites.remove(item)
                } else {
                    favorites.setCollected(
                        kind: .playlist, source: item.source,
                        providerID: item.providerID, name: item.name,
                        coverURL: item.coverURL, subtitle: item.subtitle,
                        collected: true)
                }
            }
            notInterested = nil
        }
        return CollectionMenuModel(
            title: entry.name,
            subtitle: entry.subtitle.isEmpty ? nil : entry.subtitle,
            coverURL: entry.coverURL?.resizedImageURL(256),
            destination: entry.destination,
            shareContent: shareContent,
            isCollected: isCollected,
            toggleCollect: toggleCollect,
            fetchTracks: { await fetchProfilePlaylistTracks(entry) },
            notInterested: notInterested,
            emptyTracksMessage: String(localized: "暂时无法读取这张歌单的歌曲"))
    }

    /// 菜单播放/随机取数（与资料库 fetchPlaylistTracks 同源）。
    private func fetchProfilePlaylistTracks(_ entry: ProfilePlaylistEntry) async -> [Track] {
        switch entry.kind {
        case .liked:
            return favorites.tracks.filter { OfficialCollectionsService.trackPlatform($0) == activeProfilePlatform }
        case .local(let playlist):
            return playlist.tracks
        case .netease(let playlist):
            return (try? await LXCatalogService.playlistDetail(playlistID: playlist.id))?.playlist.tracks ?? []
        case .favorite(let item):
            guard let platform = entry.platform else { return [] }
            if platform == .wy, let id = Int(item.providerID) {
                return (try? await LXCatalogService.playlistDetail(playlistID: id))?.playlist.tracks ?? []
            }
            return (try? await LXCatalogService.playlistDetail(
                source: platform, id: item.providerID))?.tracks ?? []
        case .cloud(let platform, let summary):
            switch platform {
            case .wy:
                guard let id = Int(summary.id) else { return [] }
                return (try? await LXCatalogService.playlistDetail(playlistID: id))?.playlist.tracks ?? []
            case .tx, .qs, .kg, .kw:
                return (try? await LXCatalogService.playlistDetail(source: platform, id: summary.id))?.tracks ?? []
            case .aggregate:
                return []
            }
        case .official(let item):
            switch item.source {
            case .wy:
                guard let id = Int(item.id) else { return [] }
                return (try? await LXCatalogService.playlistDetail(playlistID: id))?.playlist.tracks ?? []
            case .tx, .qs, .kg, .kw:
                return (try? await LXCatalogService.playlistDetail(source: item.source, id: item.id))?.tracks ?? []
            case .aggregate:
                return []
            }
        }
    }

    // MARK: - 收藏歌手横滑

    /// 与推荐页关注歌手同口径：官方+本地合并、按最近
    /// 播放歌手排序、大头像 84；「查看全部」进专属
    /// 歌手列表页。
    private var artistsRail: some View {
        let entries = cachedArtistEntries
        return VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            HomeSectionHeader(title: "收藏歌手") {
                NavigationLink(value: Destination.followedArtistsAll(activeProfilePlatform)) {
                    Text("查看全部")
                        .font(AppFont.font(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
            if entries.isEmpty {
                Text(railsSettled ? "还没有收藏的歌手" : "正在加载歌手…")
                    .font(AppFont.font(.subheadline))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, Theme.Spacing.page)
                    .padding(.vertical, Theme.Spacing.lg)
            } else {
                HorizontalShelfRow(rowHeight: 122) {
                    ForEach(Array(entries.prefix(12))) { entry in
                        NavigationLink(value: entry.destination) {
                            ArtistCircleCell(
                                name: entry.name,
                                avatarURL: entry.avatarURL?.resizedImageURL(256),
                                subtitle: entry.subtitle,
                                zoomSourceID: entry.destination.zoomSourceID,
                                avatarSize: 84
                            )
                            .equatable()
                        }
                        .buttonStyle(.plain)
                        .artistContextMenu(
                            FollowedArtistEntry.menuModel(
                                entry: entry, platform: activeProfilePlatform) {
                                await loadRails()
                            })
                    }
                }
            }
        }
    }

    private func computeFollowedArtistEntries() -> [FollowedArtistEntry] {
        FollowedArtistEntry.merged(
            platform: activeProfilePlatform,
            official: officialCollections?.artists ?? [],
            favoriteItems: favorites.items,
            recentNames: player.recentArtistNames)
    }

    /// 横滑派生缓存重算（#137 A20）：只在输入变化
    /// 与加载落地时调用，body 求值直接读缓存数组。
    @MainActor
    private func refreshRailCaches() {
        cachedPlaylistEntries = computeProfilePlaylistEntries()
        cachedArtistEntries = computeFollowedArtistEntries()
    }

    /// 下拉刷新（#137 A18）：四格计数与两条横滑
    /// 同批重拉（报告卡为本机数据同步读、无需重拉）；
    /// 同平台刷新保留旧数据
    /// 上屏，新数据落地原地替换。
    @MainActor
    private func refreshProfilePage() async {
        let platform = activeProfilePlatform
        if platform == .wy, account.isLoggedIn {
            await account.refreshLibrary()
            guard activeProfilePlatform == platform else { return }
            neteasePlaylistsSettled = true
        }
        if platform == .tx {
            await loadHeaderCounts(.tx)
        }
        await loadRails(preserveVisible: true)
    }

    /// 横滑数据加载：官方收藏（歌单+歌手同批）；
    /// 切平台由 platformHome 的 id 重建触发重跑，
    /// 代次守卫防旧平台结果回写。
    @MainActor
    private func loadRails(preserveVisible: Bool = false) async {
        let platform = activeProfilePlatform
        let samePlatform = railsPlatform == platform
        railsPlatform = platform
        if !samePlatform {
            // 切平台才清旧平台官方收藏，避免串平台
            // 显示；同平台刷新保留旧数据上屏。
            officialCollections = nil
            railsSettled = false
        }
        refreshRailCaches()
        if OfficialCollectionsService.hasOfficialAccount(platform),
           OfficialCollectionsService.isLoggedIn(platform) {
            let loaded = try? await OfficialCollectionsService.loadCollections(platform: platform)
            guard activeProfilePlatform == platform else { return }
            if let loaded {
                officialCollections = loaded
            } else if !samePlatform {
                officialCollections = nil
            }
        }
        guard activeProfilePlatform == platform else { return }
        railsSettled = true
        refreshRailCaches()
    }

}
/// 「我的」页沉浸背景明暗的共享状态（#125）：背景层写入、
/// 页面前景与 TabView 层迷你栏同读，保证两处翻转同源
/// 同步（fix180 起背板明暗与 App 模式同族，写入值即
/// 当前模式的背板明暗）。
/// 相册图片的 Transferable 兜底表示（与报告页同法）。
private struct ProfileEarphoneImageTransfer: Transferable {
    let data: Data

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(importedContentType: .image) { data in
            ProfileEarphoneImageTransfer(data: data)
        }
    }
}

@MainActor
@Observable
final class ProfileBackdropLightState {
    static let shared = ProfileBackdropLightState()
    var isLight = false
}

/// 「我的」页全屏沉浸背景（#123）：以当前歌曲封面为整页
/// 背景，复用详情页融合背景（封面模糊铺满 + 取色渐变 +
/// 融合罩，种子图先画、主图分档解码 1024）。背景层自成
/// 子树直读播放状态：切歌只重绘背景，内容层不陪跑。
/// 背板明暗与 App 模式同族（fix180）：静态壁纸同步到
/// App 时直接取统一壁纸背板（与其它 tab 的导航容器
/// 背景、过渡打底同源同呈现，深色叠压罩、浅色原样），
/// 四 tab 互切不跳变；无壁纸时封面渐变按模式压暗
/// （深色）或提亮（浅色）并回报同族前景。无当前歌曲
/// 时回退当前平台头像，头像也没有时融合背景自带中性
/// 渐变兜底。
private struct MyProfileImmersiveBackground: View {
    let fallbackAvatarURL: URL?
    @Binding var isLight: Bool
    let appColorScheme: ColorScheme
    /// tab 过渡背板抵消位移（fix186）：整栈微移
    /// 时背板反向抵消，壁纸/封面渐变静止、只有
    /// 内容层过渡；非过渡期恒 0。
    @Environment(\.tabBackdropCounterOffsetX) private var backdropCounterOffsetX
    private var player = PlayerService.shared
    private var backgroundStore = BackgroundImageStore.shared
    private var imageURL: URL? {
        player.currentTrack?.album.picUrl?.resizedImageURL(1024) ?? fallbackAvatarURL
    }

    /// 壁纸对齐是否生效：与统一背板同口径（syncToApp
    /// 开且当前方案有图，方案图缺失时回退另一张，
    /// 与其它 tab 显示的同一张）。
    private var wallpaperAligned: Bool {
        backgroundStore.syncToApp
            && backgroundStore.image(for: appColorScheme) != nil
    }

    init(fallbackAvatarURL: URL?, isLight: Binding<Bool>, appColorScheme: ColorScheme) {
        self.fallbackAvatarURL = fallbackAvatarURL
        self._isLight = isLight
        self.appColorScheme = appColorScheme
    }

    var body: some View {
        Group {
            if wallpaperAligned {
                // 壁纸背板抵消位移（fix186）：露边带由
                // 栈外同源静态背板补齐（同图同框）。
                AppWallpaperBackdropView(resolvedColorScheme: appColorScheme)
                    .offset(x: backdropCounterOffsetX)
                    .onAppear { isLight = appColorScheme == .light }
                    .onChange(of: appColorScheme) { _, scheme in
                        isLight = scheme == .light
                    }
            } else {
                // 封面渐变背板抵消位移已下沉进
                // ArtistFusedBackground 本体（fix186
                // 复核 L1），此处不再重复抵消。
                ArtistFusedBackground(
                    imageURL: imageURL,
                    isLight: $isLight,
                    forcesDarkBackdrop: appColorScheme == .dark,
                    forcesLightBackdrop: appColorScheme == .light)
                    .gatedAnimation(Theme.Animation.emphasis, value: imageURL)
                    .gatedAnimation(Theme.Animation.emphasis, value: appColorScheme)
            }
        }
        .gatedAnimation(Theme.Animation.emphasis, value: wallpaperAligned)
    }
}

/// Light/dark toggle. The change is revealed with a circle that grows from
/// the button over a snapshot of the previous appearance.
struct ThemeRevealButton: View {
    @Environment(SettingsManager.self) private var settings
    @Environment(\.colorScheme) private var colorScheme
    @State private var center: CGPoint = .zero

    var body: some View {
        Button {
            toggle()
        } label: {
            Image(systemName: colorScheme == .dark ? "sun.max.fill" : "moon.stars.fill")
        }
        .background {
            GeometryReader { proxy in
                Color.clear
                    .onAppear { center = CGPoint(x: proxy.frame(in: .global).midX, y: proxy.frame(in: .global).midY) }
                    .onChange(of: proxy.frame(in: .global)) { frame in
                        center = CGPoint(x: frame.midX, y: frame.midY)
                    }
            }
        }
        .accessibilityLabel(colorScheme == .dark ? "切换到浅色" : "切换到深色")
    }

    private func toggle() {
        let next: AppAppearance = colorScheme == .dark ? .light : .dark
        guard let window = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .flatMap(\.windows)
            .first(where: \.isKeyWindow),
            let snapshot = window.snapshotView(afterScreenUpdates: false) else {
            settings.appearance = next
            return
        }
        window.addSubview(snapshot)
        settings.appearance = next

        let bounds = window.bounds
        let corners = [CGPoint(x: 0, y: 0), CGPoint(x: bounds.width, y: 0),
                       CGPoint(x: 0, y: bounds.height), CGPoint(x: bounds.width, y: bounds.height)]
        let radius = corners.map { hypot($0.x - center.x, $0.y - center.y) }.max() ?? bounds.height

        // The snapshot keeps the old look; a hole that grows from the button
        // uncovers the new appearance underneath.
        let mask = CAShapeLayer()
        mask.fillRule = .evenOdd
        let start = UIBezierPath(rect: bounds)
        start.append(UIBezierPath(arcCenter: center, radius: 1, startAngle: 0, endAngle: .pi * 2, clockwise: true))
        let end = UIBezierPath(rect: bounds)
        end.append(UIBezierPath(arcCenter: center, radius: radius, startAngle: 0, endAngle: .pi * 2, clockwise: true))
        mask.path = end.cgPath
        snapshot.layer.mask = mask

        CATransaction.begin()
        CATransaction.setCompletionBlock { snapshot.removeFromSuperview() }
        let animation = CABasicAnimation(keyPath: "path")
        animation.fromValue = start.cgPath
        animation.toValue = end.cgPath
        animation.duration = 0.55
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        mask.add(animation, forKey: "reveal")
        CATransaction.commit()
    }
}



#endif

#if os(iOS)
import PhotosUI
import Observation
import SwiftUI
import UIKit

/// Beans-style profile hub surface. It is intentionally a real navigation hub,
/// not a decorative replacement for Settings: every card opens the existing
/// Moumusic feature and keeps the account/source separation intact.
struct MyProfileView: View {
    @Environment(AccountStore.self) private var account
    @Environment(SettingsManager.self) private var settings
    @Environment(QQMusicSessionStore.self) private var qqMusic
    @State private var showSettings = false
    @State private var showQQMusicLogin = false
    @State private var previewImage: PreviewImage?
    @Environment(\.colorScheme) private var colorScheme
    private var appearance = ProfileAppearanceStore.shared
    @State private var signedInTarget: SignedInTarget?
    /// Per-platform header counts loaded with the playlist APIs, so
    /// the header 歌单 number matches the account's real playlists.
    /// Missing = not loaded / failed.
    @State private var headerPlaylistCounts: [LXCatalogPlatform: Int] = [:]
    @State private var headerLikedCounts: [LXCatalogPlatform: Int] = [:]
    private enum SignedInTarget: String, Identifiable { case qq; var id: String { rawValue } }

    // MARK: - #123 A 个人主页式新增状态

    private var favorites = FavoritesStore.shared
    private var localStore = LocalPlaylistStore.shared
    private var player = PlayerService.shared
    private var pendingSync = PendingFavoriteSyncStore.shared
    @Environment(\.openLogin) private var openLogin
    /// 沉浸背景明暗（ArtworkPalette 按封面真实平均亮度判定）：
    /// 驱动整页前景色自适应（colorScheme 环境翻转），
    /// 与详情页同一机制。状态共享给 TabView 层迷你栏
    /// （#125：accessory 不在页面环境子树内，须同源信号
    /// 才能与页面前景同步翻转，避免亮底白字不可读）。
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
    /// 听歌报告卡（网易云官方周播放记录聚合）。
    @State private var reportTopArtists: [(name: String, count: Int)] = []
    @State private var reportWeekMinutes: Double?
    @State private var reportSettled = false
    @State private var reportFailed = false


    /// 沉浸背景开关（设置「页面与标签栏」）：开时整页以
    /// 当前歌曲封面为背景、前景色按封面明暗自适应；
    /// 关时回到系统底色与常规深浅配色。
    private var immersiveEnabled: Bool { settings.profileImmersiveBackground }

    /// 沉浸背景有效配色（拆出 body 表达式防类型检查超时）。
    private var effectiveColorScheme: ColorScheme {
        immersiveEnabled ? (immersiveIsLight ? .light : .dark) : colorScheme
    }

    /// 沉浸背景有效墨色（与 effectiveColorScheme 同源判定）。
    private var effectiveDetailInk: Color {
        immersiveEnabled
            ? (immersiveIsLight ? .black : .white)
            : (colorScheme == .light ? .black : .white)
    }

    @ViewBuilder
    private var immersiveBackground: some View {
        if immersiveEnabled {
            MyProfileImmersiveBackground(
                fallbackAvatarURL: currentPlatformAvatarURL,
                isLight: $backdrop.isLight)
        }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.Spacing.page) {
                // 平台切换后强制重建整段主页，避免 SwiftUI
                // 复用上一平台的歌单/头像状态，出现「已经是
                // 新平台但还显示旧歌单」。横滑区自带左右留白，
                // 故整栈不加水平 padding，各分区自行内缩。
                platformHome
                    .id(activeProfilePlatform.rawValue)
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
        // 材质、平台字形 .primary 全部随之切换），判定
        // 来自 ArtworkPalette 对封面的真实平均亮度；
        // 渐变遮罩（融合背景自带）保底线对比。
        .background { immersiveBackground }
        .environment(\.colorScheme, effectiveColorScheme)
        .environment(\.detailInk, effectiveDetailInk)
        .gatedAnimation(Theme.Animation.smooth, value: immersiveIsLight)
        .gatedAnimation(Theme.Animation.smooth, value: immersiveEnabled)
        // task id 纳入网易云 uid（#137 A19）：冷启动时
        // profile 未就绪先不 settled 报告空态，uid
        // 落地后 id 变化自动重跑，报告不再误报。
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
        .fullScreenCover(item: $previewImage) { image in
            ImagePreviewViewer(image: image)
        }
        .sheet(isPresented: $showSettings) {
            // sheet 不继承沉浸翻转色：设置是外观控制面，
            // 保持 App 原始深浅（与深浅按钮隔离同法）。
            SettingsSheetView()
                .environment(\.colorScheme, colorScheme)
        }
        .sheet(isPresented: $showQQMusicLogin) {
            QQMusicLoginSheet()
                .environment(qqMusic)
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
                                 ? (immersiveIsLight ? Color.black : Color.white)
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

    /// 头像右下角平台圆钮（#124 恢复原口径，取代 #123
    /// 平台横排行）：液态玻璃圆钮显示当前平台标识，
    /// 点按展开系统 Menu（玻璃胀开）切换平台，菜单项
    /// 图标在前文字在后、无对勾、选中加粗，顺序
    /// switcherCases（网易云/QQ）；切换后整页
    /// 数据随 platformHome 的平台 id 重建同步切换（代次
    /// 守卫防旧平台回写）；点未登录平台切换后走该平台
    /// 现行登录流程。字形走模板图 + foregroundStyle，
    /// 沉浸背景下随 colorScheme 环境翻转。
    private func platformBall(current: LXCatalogPlatform) -> some View {
        Menu {
            ForEach(LXCatalogPlatform.switcherCases) { platform in
                Button {
                    selectProfilePlatform(platform)
                    if !isLoggedIn(platform) { presentLogin(platform) }
                } label: {
                    if isActiveProfilePlatform(platform) {
                        Label {
                            Text(platform.displayName).fontWeight(.semibold)
                        } icon: {
                            PlatformGlyph(platform: platform, size: 18)
                        }
                    } else {
                        Label {
                            Text(platform.displayName)
                        } icon: {
                            PlatformGlyph(platform: platform, size: 18)
                        }
                    }
                }
            }
        } label: {
            PlatformGlyph(platform: current, size: 15)
                .foregroundStyle(.primary)
                .frame(width: 27, height: 27)
                .compatGlass(interactive: true, flattenOnWallpaper: false, in: Circle())
                // 视觉圆 27pt，命中区扩到 44pt 规范下限，
                // 边缘点按不误落头像预览。
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(Text(verbatim: "切换音乐平台，当前\(current.displayName)"))
    }

    private func isLoggedIn(_ platform: LXCatalogPlatform) -> Bool {
        switch platform {
        case .wy: return account.isLoggedIn
        case .tx: return qqMusic.isLoggedIn
        default: return false
        }
    }

    /// 未登录平台的现行登录流程：网易云走全局 openLogin，
    /// QQ 走登录 sheet。
    private func presentLogin(_ platform: LXCatalogPlatform) {
        switch platform {
        case .wy: openLogin()
        case .tx: showQQMusicLogin = true
        default: break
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
        default: raw = nil
        }
        return raw?.resizedImageURL(512)
    }

    private func isActiveProfilePlatform(_ platform: LXCatalogPlatform) -> Bool {
        if platform == .wy { return settings.homeRecommendationMode == .netease }
        return settings.homeRecommendationMode == .lx
            && settings.homeRecommendationPlatform == platform
    }

    private func selectProfilePlatform(_ platform: LXCatalogPlatform) {
        // 与首页平台切换同序：先 mode 后 platform，避免半更新
        // 的组合触发错误数据源的加载。
        settings.homeRecommendationMode = platform == .wy ? .netease : .lx
        settings.homeRecommendationPlatform = platform
    }

    /// A 个人主页式结构（#123 定版，#124 平台切换改回
    /// 头像右下玻璃圆钮）：沉浸账号卡 → 三入口 → 听歌
    /// 报告卡 → 我的歌单横滑 →
    /// 收藏歌手横滑。资料库保留全量管理（排序/筛选/新建/
    /// 导入），本页歌单/歌手为快捷入口，「查看全部」回
    /// 资料库对应段或专属歌手列表页。
    @ViewBuilder
    private var platformHome: some View {
        switch activeProfilePlatform {
        case .wy:
            neteaseProfile
        case .tx:
            qqProfile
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
        playlistsRail
        artistsRail
    }

    /// 网易云社交页目标：仅已登录且 uid 真实就绪时
    /// 给出，未就绪返回 nil 使四格不跳转（#137 A20）。
    private func neteaseSocialDestination(kind: NeteaseAPI.SocialKind) -> Destination? {
        guard account.isLoggedIn, let uid = account.profile?.userId, uid > 0 else {
            return nil
        }
        return .neteaseSocial(uid: uid, kind: kind)
    }

    private var neteaseProfile: some View {
        accountCard(
            name: account.profile?.nickname,
            avatar: account.profile?.avatarUrl,
            platform: .wy,
            title: "网易云音乐",
            loggedIn: account.isLoggedIn,
            level: account.profile?.level ?? 0,
            membershipBadge: account.profile?.hasActiveVIP == true
                ? (account.vipLabel ?? "黑胶 VIP") : nil,
            membershipText: account.isLoggedIn
                ? (account.profile?.hasActiveVIP == true ? nil : (account.vipLabel ?? "非会员"))
                : "登录后同步歌单和收藏",
            signature: account.profile?.signature,
            stats: [
                // 四格入口门控（#137 A20）：未登录或 uid
                // 未就绪时不给跳转目标，尤其不跳 uid=0
                // 的社交页；点按改走登录引导（见
                // cardStatCell）。歌单格计数未落地时
                // 显示「—」，不拿空数组的 0 冒充。
                CardStat(slot: HeaderSlot(label: "关注", value: account.profile?.follows),
                         destination: neteaseSocialDestination(kind: .follows)),
                CardStat(slot: HeaderSlot(label: "歌单",
                                          value: account.isLoggedIn && neteasePlaylistsSettled
                                            ? account.userPlaylists.count : nil),
                         destination: account.isLoggedIn ? .neteaseAccountPlaylists : nil),
                CardStat(slot: HeaderSlot(label: "粉丝", value: account.profile?.followeds),
                         destination: neteaseSocialDestination(kind: .fans)),
                CardStat(slot: HeaderSlot(label: "听歌", value: account.profile?.listenSongs),
                         destination: account.isLoggedIn ? .listeningReport : nil),
            ],
            avatarAction: { previewAvatar() },
            login: { openLogin() }
        )
        .task(id: account.isLoggedIn) {
            guard account.isLoggedIn else {
                neteasePlaylistsSettled = false
                return
            }
            await account.refreshLibrary()
            guard !Task.isCancelled else { return }
            neteasePlaylistsSettled = true
        }
    }

    // MARK: - 沉浸账号卡（A 个人主页式）

    /// One header slot: a real metric label plus its count.
    /// nil renders "—" — the layout skeleton stays, no fake numbers.
    private struct HeaderSlot {
        let label: String
        let value: Int?
    }

    /// 账号卡四格之一：数值 + 可选跳转（关注/歌单/粉丝/
    /// 听歌各自去向与改造前一致）。
    private struct CardStat {
        let slot: HeaderSlot
        var destination: Destination? = nil
    }

    /// A 版账号卡：大头像（72，右下液态玻璃平台圆钮）+
    /// 昵称与等级 + 平台名与登录状态 + 会员行，下方四格
    /// 数据一排。卡面走系统液态玻璃（GlassEffectContainer
    /// + glassEffect .regular，#124），沉浸背景开启时浮
    /// 在封面背景上、文字随
    /// colorScheme 环境按背景明暗自适应；关闭时为普通
    /// 分组卡面。账号管理入口维持现行（设置顶部账号卡），
    /// 本卡纯展示（头像点按预览、四格点按跳转除外）。
    /// 已登录不显示「重新登录」按钮（现行口径）。
    @ViewBuilder
    private func accountCard(
        name: String?,
        avatar: String?,
        platform: LXCatalogPlatform,
        title: String,
        loggedIn: Bool,
        level: Int,
        membershipBadge: String?,
        membershipText: String?,
        signature: String? = nil,
        stats: [CardStat],
        avatarAction: @escaping () -> Void,
        login: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.page) {
            HStack(alignment: .center, spacing: Theme.Spacing.xxl) {
                Group {
                    if loggedIn, let avatar {
                        CachedAsyncImage(url: avatar.resizedImageURL(384)) {
                            PlatformMarkPlaceholder(platform: platform, size: 72)
                        }
                    } else if platform == .wy {
                        Image(systemName: "person.crop.circle.fill")
                            .resizable().scaledToFit().foregroundStyle(.secondary)
                    } else {
                        PlatformMarkPlaceholder(platform: platform, size: 72)
                    }
                }
                .frame(width: 72, height: 72)
                .clipShape(Circle())
                .overlay(Circle().strokeBorder(.primary.opacity(0.14), lineWidth: 1))
                .contentShape(Circle())
                .onTapGesture { avatarAction() }
                .accessibilityLabel("头像")
                .overlay(alignment: .bottomTrailing) {
                    // 圆钮命中框 44pt、视觉圆居中：offset
                    // 11.5 使视觉圆心与 27pt 框时一致（贴
                    // 头像右下边缘）。
                    platformBall(current: platform)
                        .offset(x: 11.5, y: 11.5)
                }

                VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                    HStack(spacing: Theme.Spacing.sm) {
                        Text(loggedIn ? (name ?? title) : "未登录\(title)")
                            .font(AppFont.font(size: 19, weight: .bold))
                            .lineLimit(1)
                        if loggedIn, level > 0 {
                            Text("Lv.\(level)")
                                .font(AppFont.font(size: 11, weight: .bold))
                                .foregroundStyle(Theme.accent)
                                .padding(.horizontal, Theme.Spacing.sm)
                                .padding(.vertical, Theme.Spacing.micro)
                                .background(Theme.accent.opacity(0.14), in: Capsule())
                        }
                    }
                    Text("\(title) · \(loggedIn ? "已登录" : "未登录")")
                        .font(AppFont.font(size: 12.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if loggedIn, let membershipBadge {
                        ProfileCardMembershipBadge(title: membershipBadge)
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
                if !loggedIn {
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

            HStack(spacing: Theme.Spacing.none) {
                ForEach(Array(stats.enumerated()), id: \.offset) { _, stat in
                    cardStatCell(stat, loggedIn: loggedIn, login: login)
                }
            }
        }
        .padding(.horizontal, Theme.Spacing.page)
        .padding(.vertical, Theme.Spacing.section)
        .background { profileCardGlass }
        .padding(.horizontal, Theme.Spacing.page)
    }

    @ViewBuilder
    private func cardStatCell(_ stat: CardStat, loggedIn: Bool,
                              login: @escaping () -> Void) -> some View {
        let cell = headerSlot(stat.slot)
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        if let destination = stat.destination, loggedIn {
            NavigationLink(value: destination) { cell }
                .buttonStyle(.plain)
        } else if !loggedIn {
            // 未登录门控（#137 A20）：四格不跳任何
            // 账号页，点按走现行登录流程作引导。
            Button(action: login) { cell }
                .buttonStyle(.plain)
                .accessibilityHint("点按登录")
        } else {
            cell
        }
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

    // MARK: Per-platform headers

    private var qqProfile: some View {
        accountCard(
            name: qqMusic.profileName,
            avatar: qqMusic.avatarURL,
            platform: .tx,
            title: "QQ 音乐",
            loggedIn: qqMusic.isLoggedIn,
            level: qqMusic.level,
            membershipBadge: qqMusic.isVIP == true ? (qqMusic.vipLabel ?? "绿钻") : nil,
            membershipText: qqMusic.isLoggedIn
                ? (qqMusic.isVIP == false ? "非会员" : nil)
                : "登录后同步这个平台的歌单",
            stats: [
                CardStat(slot: HeaderSlot(label: "关注", value: qqMusic.follows),
                         destination: .providerProfile(.tx)),
                CardStat(slot: HeaderSlot(label: "歌单", value: headerPlaylistCounts[.tx]),
                         destination: .providerProfile(.tx)),
                CardStat(slot: HeaderSlot(label: "粉丝", value: qqMusic.fans),
                         destination: .providerProfile(.tx)),
                CardStat(slot: qqMusic.listenSongs != nil
                            ? HeaderSlot(label: "听歌", value: qqMusic.listenSongs)
                            : HeaderSlot(label: "喜欢", value: headerLikedCounts[.tx]),
                         destination: .providerProfile(.tx)),
            ],
            avatarAction: { previewAvatar(urlString: qqMusic.avatarURL, title: qqMusic.profileName ?? "QQ 音乐") },
            login: { showQQMusicLogin = true }
        )
        .task(id: headerLoadKey(.tx)) { await loadHeaderCounts(.tx) }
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

    /// Loads the header's 歌单 / 喜欢 counts from the cached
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
            let account = PlaylistAccountFingerprint.cookie(platform: .tx, cookie: qqMusic.cookie)
            applyHeaderCounts(platform: .tx, cache: cache, account: account, started: started)
            // Capture on the main actor: the fetch closure is
            // nonisolated and cannot touch the session store.
            let qqCookie = qqMusic.cookie
            async let profileRefresh: Void = qqMusic.refreshProfile()
            async let summaries = loadHeaderSummaries(cache: cache, account: account) {
                guard let cookie = qqCookie else { return nil }
                let lists = try await QQMusicAPI.shared.userPlaylists(cookie: cookie)
                var seen = Set<String>()
                return lists.filter { seen.insert($0.id).inserted }.map {
                    CachedPlaylistSummary(id: $0.id, name: $0.name,
                                          coverURL: $0.coverURL, trackCount: $0.count)
                }
            }
            _ = await profileRefresh
            if let summaries = await summaries,
               PlaylistAccountFingerprint.cookie(platform: .tx, cookie: qqMusic.cookie) == account {
                cloudSummaries[.tx] = summaries
                headerPlaylistCounts[.tx] = summaries.count
                headerLikedCounts[.tx] = summaries.first { $0.name.contains("我喜欢") }?.trackCount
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
        headerLikedCounts[platform] =
            entry.summaries.first { $0.name.contains("我喜欢") }?.trackCount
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

    private func previewAvatar() {
        guard let url = account.profile?.avatarUrl?.resizedImageURL(1024) else { return }
        previewImage = PreviewImage(url: url, title: account.profile?.nickname)
    }

    private func previewAvatar(urlString: String?, title: String?) {
        guard let urlString, let url = urlString.resizedImageURL(1024) else { return }
        previewImage = PreviewImage(url: url, title: title)
    }

    // MARK: - 三入口（取代三小球）

    /// 红心歌曲 / 最近播放 / 下载管理一行三入口（听歌
    /// 排行已并入听歌报告页，入口撤除）：圆形玻璃图标
    /// + 文字，红心实心红、其余中性（随 colorScheme
    /// 环境在沉浸背景下自适应）。下载管理跳资料库已
    /// 下载段（echoOpenLibrary 通知切 tab + 切段，与
    /// iPad 侧栏收藏入口同机制）。
    private var quickEntries: some View {
        HStack(spacing: Theme.Spacing.none) {
            entryLink("红心歌曲", icon: "heart.fill", tint: .red, destination: .likedSongs)
            Spacer(minLength: Theme.Spacing.none)
            entryLink("最近播放", icon: "clock.fill", tint: .primary, destination: .recents)
            Spacer(minLength: Theme.Spacing.none)
            Button {
                openLibrary(segment: .downloads)
            } label: {
                entryLabel("下载管理", icon: "arrow.down.circle.fill", tint: .primary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, Theme.Spacing.section)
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

    /// 报告卡（取代内嵌报告分区）：本周听歌时长大数字 +
    /// Top 歌手前 3，点进完整报告页（Destination
    /// .listeningReport，内容与原内嵌同一份
    /// ListeningReportContent）。数据口径：网易云走官方
    /// 周播放记录聚合（时长为次数×曲长估算，卡面注明）；
    /// 其余平台无可核实逐曲数据，诚实空态不编数。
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
        if activeProfilePlatform != .wy {
            Text("\(activeProfilePlatform.displayName)暂未开放逐曲播放数据，本周报告暂不可用；点按查看本机听歌报告")
                .font(AppFont.font(.subheadline))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } else if !account.isLoggedIn {
            Text("登录网易云后，这里会生成你的本周听歌报告")
                .font(AppFont.font(.subheadline))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } else if !reportSettled {
            HStack(spacing: Theme.Spacing.lg) {
                ProgressView()
                Text("正在生成本周报告…")
                    .font(AppFont.font(.subheadline))
                    .foregroundStyle(.secondary)
            }
        } else if reportFailed, reportTopArtists.isEmpty {
            // 刷新失败但已有旧报告时保留旧数据上屏，
            // 不拿失败文案顶掉可读内容（#137 A18）。
            Text("本周报告暂时无法读取，点按查看本机听歌报告")
                .font(AppFont.font(.subheadline))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } else if reportTopArtists.isEmpty {
            Text("本周还没有听歌记录，听几首歌后这里会生成你的报告")
                .font(AppFont.font(.subheadline))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            HStack(alignment: .center, spacing: Theme.Spacing.page) {
                VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                    Text(reportDurationText)
                        .font(AppFont.font(size: 30, weight: .bold, design: .rounded))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                    Text("本周听歌（按官方记录估算）")
                        .font(AppFont.font(size: 11))
                        .foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                    ForEach(Array(reportTopArtists.enumerated()), id: \.offset) { _, artist in
                        HStack(spacing: Theme.Spacing.sm) {
                            Text(artist.name)
                                .font(AppFont.font(size: 13, weight: .medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text("\(artist.count) 次")
                                .font(AppFont.font(size: 12))
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                    }
                }
                Spacer(minLength: Theme.Spacing.none)
            }
        }
    }

    private var reportDurationText: String {
        guard let minutes = reportWeekMinutes, minutes > 0 else { return "—" }
        if minutes >= 60 {
            return String(format: "%.1f 小时", minutes / 60)
        }
        return "\(Int(minutes.rounded())) 分钟"
    }

    /// 网易云官方周播放记录聚合：Top 歌手按播放次数合计
    /// （以第一位歌手归属），时长为次数×曲长估算。
    @MainActor
    private func loadReport(preserveVisible: Bool = false) async {
        if !preserveVisible || !reportSettled {
            reportSettled = false
        }
        reportFailed = false
        guard activeProfilePlatform == .wy, account.isLoggedIn else {
            reportSettled = true
            return
        }
        // 时序门控（#137 A19）：已登录但 profile.uid
        // 未就绪时不 settled 空态，保持加载态；
        // uid 落地后 task id 变化自动重跑本函数。
        guard let uid = account.profile?.userId, uid > 0 else { return }
        do {
            let records = try await NeteaseAPI.playRecords(uid: uid, week: true)
            guard activeProfilePlatform == .wy else { return }
            var counts: [String: Int] = [:]
            var minutes = 0.0
            for record in records where record.playCount > 0 {
                let name = record.song.artists.first?.name ?? record.song.artistNames
                if !name.isEmpty { counts[name, default: 0] += record.playCount }
                minutes += Double(record.playCount) * record.song.duration / 60
            }
            reportTopArtists = counts.sorted {
                $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value
            }.prefix(3).map { (name: $0.key, count: $0.value) }
            reportWeekMinutes = minutes
            reportFailed = false
            reportSettled = true
        } catch {
            // 取消（含 URLSession 的 URLError.cancelled）不
            // 写失败态，避免旧任务的失败盖掉新任务的成功。
            if error is CancellationError || Task.isCancelled { return }
            reportFailed = true
            reportSettled = true
        }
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
            return (try? await NeteaseAPI.playlistDetail(id: playlist.id))?.playlist.tracks ?? []
        case .favorite(let item):
            guard let platform = entry.platform else { return [] }
            if platform == .wy, let id = Int(item.providerID) {
                return (try? await NeteaseAPI.playlistDetail(id: id))?.playlist.tracks ?? []
            }
            return (try? await LXCatalogService.playlistDetail(
                source: platform, id: item.providerID))?.tracks ?? []
        case .cloud(let platform, let summary):
            switch platform {
            case .wy:
                guard let id = Int(summary.id) else { return [] }
                return (try? await NeteaseAPI.playlistDetail(id: id))?.playlist.tracks ?? []
            case .tx, .kg, .kw:
                return (try? await LXCatalogService.playlistDetail(source: platform, id: summary.id))?.tracks ?? []
            case .aggregate:
                return []
            }
        case .official(let item):
            switch item.source {
            case .wy:
                guard let id = Int(item.id) else { return [] }
                return (try? await NeteaseAPI.playlistDetail(id: id))?.playlist.tracks ?? []
            case .tx, .kg, .kw:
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

    /// 下拉刷新（#137 A18）：四格计数、听歌报告与
    /// 两条横滑同批重拉；同平台刷新保留旧数据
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

    /// 横滑数据加载：官方收藏（歌单+歌手同批）与报告
    /// 并行；切平台由 platformHome 的 id 重建触发重跑，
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
        async let report: Void = loadReport(
            preserveVisible: preserveVisible || (samePlatform && reportSettled))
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
        _ = await report
        guard activeProfilePlatform == platform else { return }
        railsSettled = true
        refreshRailCaches()
    }

}
/// 「我的」页沉浸背景明暗的共享状态（#125）：背景层写入、
/// 页面前景与 TabView 层迷你栏同读，保证两处翻转同源
/// 同步（同一 ArtworkPalette 亮度判定、同一 0.60 阈值）。
@MainActor
@Observable
final class ProfileBackdropLightState {
    static let shared = ProfileBackdropLightState()
    var isLight = false
}

/// 「我的」页全屏沉浸背景（#123）：以当前歌曲封面为整页
/// 背景，复用详情页融合背景（封面模糊铺满 + 取色渐变 +
/// 融合罩，种子图先画、主图分档解码 1024）。背景层自成
/// 子树直读播放状态：切歌只重绘背景，内容层不陪跑；
/// 明暗判定来自 ArtworkPalette 对封面小图的真实平均
/// 亮度（brightness > 0.60 为浅），经 isLight 回报页面
/// 翻转前景色。无当前歌曲时回退当前平台头像，头像也
/// 没有时融合背景自带中性渐变兜底。
private struct MyProfileImmersiveBackground: View {
    let fallbackAvatarURL: URL?
    @Binding var isLight: Bool
    private var player = PlayerService.shared
    private var imageURL: URL? {
        player.currentTrack?.album.picUrl?.resizedImageURL(1024) ?? fallbackAvatarURL
    }

    init(fallbackAvatarURL: URL?, isLight: Binding<Bool>) {
        self.fallbackAvatarURL = fallbackAvatarURL
        self._isLight = isLight
    }

    var body: some View {
        ArtistFusedBackground(imageURL: imageURL, isLight: $isLight)
            .gatedAnimation(Theme.Animation.emphasis, value: imageURL)
    }
}

/// 完整听歌报告页（Destination.listeningReport）：报告卡
/// 点按进入。2026-12-19 重做（方向 A 沉浸封面打底 +
/// 方向 B 图表板块）：背景取所选范围内最常听歌曲
/// 封面色场，数据全部来自本机 ListeningStatsStore
/// （daily 每日秒数 + 逐曲事件日志）；逐曲板块在
/// 事件积累不足时如实空态，不编造。
struct ListeningReportPage: View {
    private var stats = ListeningStatsStore.shared
    @State private var range: ListeningReportRange = .week
    @State private var weekOffset = 0
    @State private var snapshot: ListeningReportSnapshot?
    @State private var backgroundIsLight = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.Spacing.section) {
                if stats.totalPlayCount == 0 {
                    Text("本机还没有听歌记录，听几首歌后这里会生成你的报告")
                        .font(AppFont.font(.subheadline))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(Theme.Spacing.page)
                        .background(Color(.secondarySystemGroupedBackground),
                                    in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
                        .padding(.horizontal, Theme.Spacing.page)
                    // 官方排行与本机计数无关：本机零记录时
                    // 也照常呈现（换机/重装用户的主入口）。
                    OfficialRankSections()
                        .padding(.horizontal, Theme.Spacing.page)
                } else {
                    ListeningReportContent(snapshot: effectiveSnapshot, range: $range, weekOffset: $weekOffset)
                }
                PlayerClearanceSpacer()
            }
            .padding(.top, Theme.Spacing.xl)
        }
        .detailSoftTopScrollEdge()
        .background { reportBackground }
        .environment(\.colorScheme, effectiveColorScheme)
        .gatedAnimation(Theme.Animation.smooth, value: backgroundIsLight)
        .navigationTitle("听歌报告")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarColorScheme(effectiveColorScheme, for: .navigationBar)
        .task(id: range) { rebuildSnapshot() }
        .onChange(of: weekOffset) { rebuildSnapshot() }
        .onChange(of: stats.events.count) { rebuildSnapshot() }
        .onChange(of: stats.totalSeconds) { rebuildSnapshot() }
    }

    /// 沉浸背景：范围内最常听歌曲封面（无逐曲数据时
    /// 回退当前歌曲封面）；封面也取不到时回退系统底色。
    @ViewBuilder
    private var reportBackground: some View {
        if let coverURL = effectiveSnapshot.coverURL {
            ArtistFusedBackground(imageURL: coverURL, isLight: $backgroundIsLight)
        } else {
            Color(.systemBackground).ignoresSafeArea()
        }
    }

    private var effectiveColorScheme: ColorScheme {
        effectiveSnapshot.coverURL != nil
            ? (backgroundIsLight ? .light : .dark)
            : colorScheme
    }

    /// 首帧 task 未跑时同步兜底，避免空白一帧。
    private var effectiveSnapshot: ListeningReportSnapshot {
        snapshot ?? ListeningReportSnapshot.make(stats: stats, range: range, weekOffset: weekOffset)
    }

    private func rebuildSnapshot() {
        snapshot = ListeningReportSnapshot.make(stats: stats, range: range, weekOffset: weekOffset)
    }
}

/// 报告时间范围：近 7 天 / 近 30 天 / 今年。
private enum ListeningReportRange: String, CaseIterable, Identifiable {
    case week
    case month
    case year

    var id: String { rawValue }

    var title: String {
        switch self {
        case .week: return "本周"
        case .month: return "近 30 天"
        case .year: return "今年"
        }
    }

    /// 区间 [start, end)：周视图为日历周（周日起，
    /// 与官方周报同口径），weekOffset 0=本周、-1=上周；
    /// 其余范围 end 恒为明天零点（包含今天）。
    func bounds(now: Date = Date(), weekOffset: Int = 0) -> (start: Date, end: Date) {
        let cal = Calendar.current
        let tomorrow = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: now)) ?? now
        switch self {
        case .week:
            let today = cal.startOfDay(for: now)
            let weekday = cal.component(.weekday, from: today)
            let sunday = cal.date(byAdding: .day, value: -(weekday - 1) + weekOffset * 7, to: today) ?? today
            return (sunday, cal.date(byAdding: .day, value: 7, to: sunday) ?? tomorrow)
        case .month:
            return (cal.date(byAdding: .day, value: -29, to: cal.startOfDay(for: now)) ?? now, tomorrow)
        case .year:
            let year = cal.component(.year, from: now)
            let jan1 = cal.date(from: DateComponents(year: year, month: 1, day: 1)) ?? now
            return (jan1, tomorrow)
        }
    }

    /// 上一周期（环比对照）：等长紧邻区间；周视图
    /// 按已流逝天数对齐上周同段（半周不比整周）；
    /// 今年对去年同期。
    func previousBounds(now: Date = Date(), weekOffset: Int = 0) -> (start: Date, end: Date) {
        let cal = Calendar.current
        let current = bounds(now: now, weekOffset: weekOffset)
        switch self {
        case .week:
            let today = cal.startOfDay(for: now)
            let elapsed = min(7, max(1, (cal.dateComponents([.day], from: current.start, to: today).day ?? 0) + 1))
            let prevStart = cal.date(byAdding: .day, value: -7, to: current.start) ?? current.start
            return (prevStart, cal.date(byAdding: .day, value: elapsed, to: prevStart) ?? current.start)
        case .month:
            let length = current.end.timeIntervalSince(current.start)
            return (current.start.addingTimeInterval(-length), current.start)
        case .year:
            let start = cal.date(byAdding: .year, value: -1, to: current.start) ?? current.start
            let end = cal.date(byAdding: .year, value: -1, to: current.end) ?? current.end
            return (start, end)
        }
    }
}

/// 报告派生快照：全部板块一次算好，body 只读。
private struct ListeningReportSnapshot {
    struct Bar: Identifiable {
        var id: Date { date }
        var date: Date
        var label: String
        var minutes: Double
        var isCurrent: Bool
    }

    struct PlatformShare: Identifiable {
        var id: String { key }
        var key: String
        var label: String
        var seconds: Double
    }

    struct ArtistStat: Identifiable {
        var id: String { key }
        var key: String
        var name: String
        var artistID: Int
        var providerID: String?
        var platformKey: String
        var avatarURL: URL?
        var count: Int
        var seconds: Double
    }

    struct TrackStat: Identifiable {
        var id: String { track.playbackKey }
        var track: Track
        var count: Int
        var seconds: Double
    }

    var range: ListeningReportRange
    var rangeSeconds: Double
    var deltaPercent: Double?
    var playCount: Int
    var averageMinutes: Double
    var peakBarMinutes: Double
    var bars: [Bar]
    var platformShares: [PlatformShare]
    var hourBuckets: [Double]
    var peakWindowText: String?
    var topArtists: [ArtistStat]
    var topTracks: [TrackStat]
    var persona: String?
    var coverURL: URL?
    var hasEvents: Bool
    var coverageStart: Date?
    var eventsByBar: [Date: [TrackStat]]
    /// 本周期已听天数 / 已流逝天数（「已听 X/N 天」）。
    var daysListened: Int
    var periodDayCount: Int
    /// 周期标签（周视图「12.13 - 12.19」）。
    var periodLabel: String
    /// 今日收听（去重、最近在前，全量）。
    var todayTracks: [Track]

    @MainActor
    static func make(stats: ListeningStatsStore, range: ListeningReportRange, weekOffset: Int = 0) -> ListeningReportSnapshot {
        let cal = Calendar.current
        let now = Date()
        let bounds = range.bounds(now: now, weekOffset: weekOffset)
        let previous = range.previousBounds(now: now, weekOffset: weekOffset)
        let rangeSeconds = stats.seconds(from: bounds.start, to: bounds.end)
        let previousSeconds = stats.seconds(from: previous.start, to: previous.end)
        let delta: Double? = previousSeconds > 0
            ? (rangeSeconds - previousSeconds) / previousSeconds * 100
            : nil
        let events = stats.events(from: bounds.start, to: bounds.end)

        // 柱状：7/30 天按天，今年按月。
        var bars: [Bar] = []
        var eventsByBar: [Date: [TrackStat]] = [:]
        switch range {
        case .week, .month:
            let symbols = ["日", "一", "二", "三", "四", "五", "六"]
            var day = bounds.start
            while day < bounds.end {
                let weekday = cal.component(.weekday, from: day) - 1
                let label = range == .week
                    ? symbols[weekday]
                    : "\(cal.component(.day, from: day))"
                bars.append(Bar(date: day, label: label,
                                minutes: stats.minutes(on: day),
                                isCurrent: cal.isDateInToday(day)))
                day = cal.date(byAdding: .day, value: 1, to: day) ?? bounds.end
            }
        case .year:
            let year = cal.component(.year, from: now)
            for month in 1...12 {
                guard let monthStart = cal.date(from: DateComponents(year: year, month: month, day: 1)),
                      monthStart < bounds.end else { continue }
                let monthEnd = cal.date(byAdding: .month, value: 1, to: monthStart) ?? bounds.end
                let minutes = stats.seconds(from: monthStart, to: min(monthEnd, bounds.end)) / 60
                bars.append(Bar(date: monthStart, label: "\(month)月",
                                minutes: minutes,
                                isCurrent: month == cal.component(.month, from: now)))
            }
        }
        // 逐曲聚合：歌曲 / 歌手 / 平台 / 时段。
        var trackGroups: [String: TrackStat] = [:]
        var artistGroups: [String: ArtistStat] = [:]
        var platformSeconds: [String: Double] = [:]
        var hourBuckets = Array(repeating: 0.0, count: 24)
        for event in events {
            let key = event.track.playbackKey
            if var stat = trackGroups[key] {
                stat.count += 1
                stat.seconds += event.seconds
                stat.track = event.track
                trackGroups[key] = stat
            } else {
                trackGroups[key] = TrackStat(track: event.track, count: 1, seconds: event.seconds)
            }
            for artist in event.track.artists {
                let artistKey = artist.providerID.map { "\(event.platformKey):\($0)" }
                    ?? (artist.id > 0 ? "\(event.platformKey):\(artist.id)" : "\(event.platformKey):name:\(artist.name)")
                if var stat = artistGroups[artistKey] {
                    stat.count += 1
                    stat.seconds += event.seconds
                    if stat.avatarURL == nil {
                        stat.avatarURL = artist.picUrl.flatMap { URL(string: $0) }
                            ?? event.track.album.picUrl.flatMap { URL(string: $0) }
                    }
                    artistGroups[artistKey] = stat
                } else {
                    artistGroups[artistKey] = ArtistStat(
                        key: artistKey, name: artist.name, artistID: artist.id,
                        providerID: artist.providerID, platformKey: event.platformKey,
                        avatarURL: artist.picUrl.flatMap { URL(string: $0) }
                            ?? event.track.album.picUrl.flatMap { URL(string: $0) },
                        count: 1, seconds: event.seconds)
                }
            }
            platformSeconds[event.platformKey, default: 0] += event.seconds
            let hour = cal.component(.hour, from: event.startedAt)
            if hourBuckets.indices.contains(hour) {
                hourBuckets[hour] += event.seconds
            }
        }
        let topTracks = trackGroups.values
            .sorted { ($0.count, $0.seconds) > ($1.count, $1.seconds) }
        let topArtists = artistGroups.values
            .sorted { ($0.count, $0.seconds) > ($1.count, $1.seconds) }
        let platformShares = platformSeconds
            .filter { $0.value > 0 }
            .map { PlatformShare(key: $0.key, label: platformLabel($0.key), seconds: $0.value) }
            .sorted { $0.seconds > $1.seconds }

        // 每柱 Top3（点柱展开）。
        for bar in bars {
            let barEnd: Date
            switch range {
            case .week, .month:
                barEnd = cal.date(byAdding: .day, value: 1, to: bar.date) ?? bar.date
            case .year:
                barEnd = cal.date(byAdding: .month, value: 1, to: bar.date) ?? bar.date
            }
            var groups: [String: TrackStat] = [:]
            for event in events where event.startedAt >= bar.date && event.startedAt < barEnd {
                let key = event.track.playbackKey
                if var stat = groups[key] {
                    stat.count += 1
                    stat.seconds += event.seconds
                    stat.track = event.track
                    groups[key] = stat
                } else {
                    groups[key] = TrackStat(track: event.track, count: 1, seconds: event.seconds)
                }
            }
            eventsByBar[bar.date] = groups.values
                .sorted { ($0.count, $0.seconds) > ($1.count, $1.seconds) }
                .prefix(3).map { $0 }
        }

        // 时段峰值：3 小时滑动窗（跨零点环绕）。
        var peakWindowText: String?
        var peakShare = 0.0
        var peakStartHour = 0
        let hourTotal = hourBuckets.reduce(0, +)
        if hourTotal > 0 {
            for start in 0..<24 {
                let window = hourBuckets[start]
                    + hourBuckets[(start + 1) % 24]
                    + hourBuckets[(start + 2) % 24]
                if window / hourTotal > peakShare {
                    peakShare = window / hourTotal
                    peakStartHour = start
                }
            }
            peakWindowText = "峰值 \(peakStartHour)–\((peakStartHour + 3) % 24) 点"
        }

        // 听歌人格：单曲循环 > 时段峰值 > 平台偏好。
        var persona: String?
        if events.count >= 20 {
            if let top = topTracks.first, top.count >= 10 {
                persona = "单曲循环型 · 《\(top.track.name)》循环 \(top.count) 次"
            } else if peakShare >= 0.35 {
                let label: String
                switch peakStartHour {
                case 21, 22, 23, 0, 1: label = "深夜型"
                case 5, 6, 7, 8: label = "清晨型"
                case 11, 12, 13: label = "午间型"
                case 18, 19, 20: label = "晚间型"
                default: label = "高峰型"
                }
                persona = "\(label) · \(peakStartHour) 点后占 \(Int((peakShare * 100).rounded()))%"
            } else if let top = platformShares.first {
                let total = platformShares.reduce(0) { $0 + $1.seconds }
                if total > 0, top.seconds / total >= 0.7 {
                    persona = "\(top.label)偏好型 · 占 \(Int((top.seconds / total * 100).rounded()))%"
                }
            }
        }

        let coverURL = topTracks.first?.track.album.picUrl.flatMap { URL(string: $0) }
            ?? PlayerService.shared.currentTrack?.album.picUrl.flatMap { URL(string: $0) }
        let elapsedDays: Int
        switch range {
        case .week:
            elapsedDays = min(7, max(1, (cal.dateComponents([.day], from: bounds.start, to: cal.startOfDay(for: now)).day ?? 0) + 1))
        case .month:
            elapsedDays = 30
        case .year:
            elapsedDays = cal.ordinality(of: .day, in: .year, for: now) ?? 1
        }
        // 日均分母：周视图按已流逝天数（日历周未流逝
        // 的未来日不稀释日均）。
        let dayCount = range == .week
            ? Double(elapsedDays)
            : max(1.0, bounds.end.timeIntervalSince(bounds.start) / 86400)
        let coverageStart: Date? = range == .year
            ? stats.daily.keys.sorted().first.flatMap { key in
                guard key.count == 8,
                      let year = Int(key.prefix(4)),
                      let month = Int(key.dropFirst(4).prefix(2)),
                      let day = Int(key.suffix(2)) else { return nil }
                return cal.date(from: DateComponents(year: year, month: month, day: day))
            }
            : nil

        let daysListened: Int
        if range == .year {
            var counted = 0
            var cursor = bounds.start
            while cursor < bounds.end {
                if stats.minutes(on: cursor) > 0 { counted += 1 }
                cursor = cal.date(byAdding: .day, value: 1, to: cursor) ?? bounds.end
            }
            daysListened = counted
        } else {
            daysListened = bars.prefix(elapsedDays).filter { $0.minutes > 0 }.count
        }
        let periodLabel: String
        switch range {
        case .week:
            let fmt = DateFormatter()
            fmt.locale = Locale(identifier: "en_US_POSIX")
            fmt.dateFormat = "M.d"
            let lastDay = cal.date(byAdding: .day, value: 6, to: bounds.start) ?? bounds.start
            periodLabel = "\(fmt.string(from: bounds.start)) - \(fmt.string(from: lastDay))"
        case .month:
            periodLabel = "近 30 天"
        case .year:
            periodLabel = "今年"
        }
        var todaySeen = Set<String>()
        var todayTracks: [Track] = []
        for event in stats.events.reversed() where cal.isDateInToday(event.startedAt) {
            if todaySeen.insert(event.track.playbackKey).inserted {
                todayTracks.append(event.track)
            }
        }

        return ListeningReportSnapshot(
            range: range,
            rangeSeconds: rangeSeconds,
            deltaPercent: delta,
            playCount: events.count,
            averageMinutes: rangeSeconds / 60 / dayCount,
            peakBarMinutes: bars.map(\.minutes).max() ?? 0,
            bars: bars,
            platformShares: platformShares,
            hourBuckets: hourBuckets,
            peakWindowText: peakWindowText,
            topArtists: Array(topArtists.prefix(3)),
            topTracks: Array(topTracks.prefix(5)),
            persona: persona,
            coverURL: coverURL,
            hasEvents: !events.isEmpty,
            coverageStart: coverageStart,
            eventsByBar: eventsByBar,
            daysListened: daysListened,
            periodDayCount: range == .week ? 7 : elapsedDays,
            periodLabel: periodLabel,
            todayTracks: todayTracks
        )
    }

    static func platformLabel(_ key: String) -> String {
        switch key {
        case "wy", "163", "netease", "neteasecloudmusic", "netease-cloud-music", "cloudmusic":
            return "网易云"
        case "tx", "qq", "qqmusic", "qq-music":
            return "QQ 音乐"
        case "kg", "kugou":
            return "酷狗"
        case "kw", "kuwo":
            return "酷我"
        case "local", "file":
            return "本地"
        default:
            return LXCatalogPlatform.displayName(for: key)
        }
    }

    static func platformColor(_ key: String) -> Color {
        switch key {
        case "wy", "163", "netease", "neteasecloudmusic", "netease-cloud-music", "cloudmusic":
            return Theme.accent
        case "tx", "qq", "qqmusic", "qq-music":
            return Color(red: 0.13, green: 0.78, blue: 0.45)
        case "kg", "kugou":
            return Color(red: 0.20, green: 0.55, blue: 0.95)
        case "kw", "kuwo":
            return Color(red: 0.95, green: 0.60, blue: 0.15)
        case "local", "file":
            return Color(red: 0.55, green: 0.55, blue: 0.60)
        default:
            return Color(red: 0.65, green: 0.45, blue: 0.95)
        }
    }
}

/// 听歌报告内容（方向 A 沉浸打底 + 方向 B 图表板块）。
private struct ListeningReportContent: View {
    var snapshot: ListeningReportSnapshot
    @Binding var range: ListeningReportRange
    @Binding var weekOffset: Int

    private var stats = ListeningStatsStore.shared
    private var player = PlayerService.shared
    private var favorites = FavoritesStore.shared
    private var cloudFavorites = CloudFavoriteStore.shared
    @State private var selectedBar: Date?
    @State private var barsShown = false
    @State private var showTodayList = false
    @State private var didAppear = false
    @State private var shareImage: ReportShareImage?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion


    init(snapshot: ListeningReportSnapshot, range: Binding<ListeningReportRange>, weekOffset: Binding<Int>) {
        self.snapshot = snapshot
        self._range = range
        self._weekOffset = weekOffset
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.section) {
            hero
            rangeSwitcher
            coreCards
            smallMetrics
            platformSection
            chartSection
            todaySection
            hourSection
            artistSection
            OfficialRankSections()
            posterButton
        }
        .padding(.horizontal, Theme.Spacing.page)
        .onAppear {
            if !didAppear {
                didAppear = true
                resetSelection()
            }
            barsShown = false
            withAnimation(Theme.Animation.gated(Theme.Animation.emphasis, reduceMotion: reduceMotion)) {
                barsShown = true
            }
        }
        .onChange(of: snapshot.periodLabel) { resetSelection() }
        .sheet(item: $shareImage) { item in
            ReportShareSheet(image: item.image)
        }
        .sheet(isPresented: $showTodayList) {
            todayListSheet
        }
    }

    /// 气泡默认选中：本周视图默认今日柱，其余范围
    /// 默认不选中（点柱后气泡跟随）。
    private func resetSelection() {
        if snapshot.range == .week, weekOffset == 0,
           let today = snapshot.bars.first(where: { $0.isCurrent }) {
            selectedBar = today.date
        } else {
            selectedBar = nil
        }
    }

    // MARK: - 头部

    private var hero: some View {
        VStack(spacing: Theme.Spacing.sm) {
            Text(stats.formattedDuration)
                .font(AppFont.font(size: 44, weight: .bold, design: .rounded))
                .monospacedDigit()
                .contentTransition(.numericText())
                .gatedAnimation(Theme.Animation.smooth, value: stats.totalSeconds)
            Text("累计听歌")
                .font(AppFont.font(.subheadline))
                .foregroundStyle(.secondary)
            if let delta = snapshot.deltaPercent {
                Text(deltaText(delta))
                    .font(AppFont.font(.caption, weight: .semibold))
                    .padding(.horizontal, Theme.Spacing.lg)
                    .padding(.vertical, Theme.Spacing.xs)
                    .compatGlass(in: Capsule())
            }
            if let persona = snapshot.persona {
                Text(persona)
                    .font(AppFont.font(.subheadline, weight: .medium))
                    .multilineTextAlignment(.center)
                    .padding(.top, Theme.Spacing.xs)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, Theme.Spacing.section)
    }

    private func deltaText(_ delta: Double) -> String {
        let value = Int(abs(delta).rounded())
        let period = snapshot.range == .year ? "去年同期" : "上一周期"
        if value == 0 { return "与\(period)持平" }
        return delta > 0 ? "比\(period)多 \(value)% ↑" : "比\(period)少 \(value)% ↓"
    }

    private var rangeSwitcher: some View {
        HStack(spacing: Theme.Spacing.xs) {
            ForEach(ListeningReportRange.allCases) { item in
                Button {
                    withAnimation(Theme.Animation.gated(Theme.Animation.springSnappy, reduceMotion: reduceMotion)) {
                        range = item
                    }
                } label: {
                    Text(item.title)
                        .font(AppFont.font(.subheadline, weight: range == item ? .semibold : .medium))
                        .foregroundStyle(range == item ? Color.white : Color.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, Theme.Spacing.md)
                        .background {
                            if range == item {
                                Capsule().fill(Theme.accent)
                            }
                        }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(Theme.Spacing.xs)
        .compatGlass(in: Capsule())
    }

    // MARK: - 核心指标

    private var coreCards: some View {
        HStack(spacing: Theme.Spacing.lg) {
            coreCard("今日", minutesText(stats.minutes(on: Date())), "sun.max")
            coreCard("连续聆听", "\(stats.streakDays) 天", "flame")
            coreCard("区间播放", "\(snapshot.playCount)", "play.fill")
        }
    }

    private func coreCard(_ title: String, _ value: String, _ symbol: String) -> some View {
        VStack(spacing: Theme.Spacing.sm) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Theme.accent)
                .frame(width: 32, height: 32)
                .background(Theme.accent.opacity(0.14), in: Circle())
            Text(value)
                .font(AppFont.font(size: 17, weight: .bold, design: .rounded))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .contentTransition(.numericText())
                .gatedAnimation(Theme.Animation.smooth, value: value)
            Text(title)
                .font(AppFont.font(.caption2))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, Theme.Spacing.xl)
        .compatGlass(in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
    }

    private var smallMetrics: some View {
        HStack(spacing: Theme.Spacing.lg) {
            smallMetric("日均", minutesText(snapshot.averageMinutes))
            smallMetric("区间总时长", minutesText(snapshot.rangeSeconds / 60))
            smallMetric(snapshot.range == .year ? "最久一月" : "最久一天",
                        minutesText(snapshot.peakBarMinutes))
        }
        .padding(.horizontal, Theme.Spacing.xl)
        .padding(.vertical, Theme.Spacing.lg)
        .compatGlass(in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
    }

    private func smallMetric(_ title: String, _ value: String) -> some View {
        VStack(spacing: Theme.Spacing.micro) {
            Text(value)
                .font(AppFont.font(size: 14, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            Text(title)
                .font(AppFont.font(.caption2))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - 平台占比

    @ViewBuilder
    private var platformSection: some View {
        sectionTitle("平台占比")
        if !snapshot.hasEvents {
            emptyCard("逐曲统计从本次更新后开始积累，听几首歌后这里会出现平台占比")
        } else if snapshot.platformShares.isEmpty {
            emptyCard("本区间播放时长尚未结算，稍后再来看看")
        } else if snapshot.platformShares.count <= 1 {
            HStack(spacing: Theme.Spacing.lg) {
                if let share = snapshot.platformShares.first {
                    Circle()
                        .fill(ListeningReportSnapshot.platformColor(share.key))
                        .frame(width: 10, height: 10)
                    Text(share.label)
                        .font(AppFont.font(.subheadline, weight: .medium))
                    Spacer()
                    Text(minutesText(share.seconds / 60))
                        .font(AppFont.font(.subheadline, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                }
            }
            .padding(Theme.Spacing.page)
            .compatGlass(in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        } else {
            HStack(spacing: Theme.Spacing.section) {
                donut
                VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                    ForEach(snapshot.platformShares) { share in
                        HStack(spacing: Theme.Spacing.md) {
                            Circle()
                                .fill(ListeningReportSnapshot.platformColor(share.key))
                                .frame(width: 9, height: 9)
                            Text(share.label)
                                .font(AppFont.font(.subheadline))
                            Spacer(minLength: Theme.Spacing.md)
                            Text("\(Int((share.seconds / max(snapshot.platformShares.reduce(0) { $0 + $1.seconds }, 1) * 100).rounded()))%")
                                .font(AppFont.font(.subheadline, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                        }
                    }
                }
                .frame(maxWidth: .infinity)
            }
            .padding(Theme.Spacing.page)
            .compatGlass(in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        }
    }

    private struct DonutSegment: Identifiable {
        var id: String { share.id }
        var share: ListeningReportSnapshot.PlatformShare
        var start: Double
        var end: Double
    }

    private var donut: some View {
        let total = max(snapshot.platformShares.reduce(0) { $0 + $1.seconds }, 1)
        var segments: [DonutSegment] = []
        var cursor = 0.0
        for share in snapshot.platformShares {
            let fraction = share.seconds / total
            segments.append(DonutSegment(share: share, start: cursor, end: cursor + fraction))
            cursor += fraction
        }
        return ZStack {
            ForEach(segments) { segment in
                Circle()
                    .trim(from: segment.start, to: max(segment.end - 0.004, segment.start))
                    .stroke(ListeningReportSnapshot.platformColor(segment.share.key),
                            style: StrokeStyle(lineWidth: 13, lineCap: .butt))
                    .rotationEffect(.degrees(-90))
            }
            VStack(spacing: Theme.Spacing.micro) {
                Text(minutesText(snapshot.platformShares.reduce(0) { $0 + $1.seconds } / 60))
                    .font(AppFont.font(size: 14, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                Text(snapshot.range.title)
                    .font(AppFont.font(.caption2))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, Theme.Spacing.xxl)
        }
        .frame(width: 104, height: 104)
    }

    // MARK: - 每日柱状

    @ViewBuilder
    private var chartSection: some View {
        sectionTitle("聆听分布")
        VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
            if snapshot.range == .week {
                periodSwitcher
            }
            periodHeader
            capsuleChart
            if let coverage = snapshot.coverageStart, snapshot.range == .year {
                Text("本机记录自 \(coverageText(coverage)) 起，此前月份无数据")
                    .font(AppFont.font(.caption2))
                    .foregroundStyle(.secondary)
            }
            selectedBarDetail
        }
        .padding(Theme.Spacing.page)
        .compatGlass(in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
    }

    private func coverageText(_ date: Date) -> String {
        let cal = Calendar.current
        return "\(cal.component(.month, from: date))月\(cal.component(.day, from: date))日"
    }

    /// 周期条（周视图）：左右箭头切周，下一周到
    /// 本周为止禁用。
    private var periodSwitcher: some View {
        HStack {
            Button {
                withAnimation(Theme.Animation.gated(Theme.Animation.springStandard, reduceMotion: reduceMotion)) {
                    weekOffset -= 1
                }
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("上一周")
            Spacer()
            Text(snapshot.periodLabel)
                .font(AppFont.font(.subheadline, weight: .semibold, design: .rounded))
                .monospacedDigit()
            Spacer()
            Button {
                withAnimation(Theme.Animation.gated(Theme.Animation.springStandard, reduceMotion: reduceMotion)) {
                    weekOffset += 1
                }
            } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(weekOffset >= 0)
            .opacity(weekOffset >= 0 ? 0.25 : 1)
            .accessibilityLabel("下一周")
        }
    }

    /// 周期大数字（图表卡口径，与英雄区累计不冲突）。
    private var periodHeader: some View {
        let totalMinutes = Int(snapshot.rangeSeconds / 60)
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        return VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            Text(periodTitle)
                .font(AppFont.font(size: 24, weight: .bold))
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                VStack(alignment: .trailing, spacing: Theme.Spacing.micro) {
                HStack(alignment: .firstTextBaseline, spacing: 2) {
                    if hours > 0 {
                        Text("\(hours)")
                            .font(AppFont.font(size: 34, weight: .bold, design: .rounded))
                            .monospacedDigit()
                        Text("小时")
                            .font(AppFont.font(.subheadline, weight: .semibold))
                        Text("\(minutes)")
                            .font(AppFont.font(size: 34, weight: .bold, design: .rounded))
                            .monospacedDigit()
                        Text("分")
                            .font(AppFont.font(.subheadline, weight: .semibold))
                    } else {
                        Text("\(minutes)")
                            .font(AppFont.font(size: 34, weight: .bold, design: .rounded))
                            .monospacedDigit()
                        Text("分钟")
                            .font(AppFont.font(.subheadline, weight: .semibold))
                    }
                }
                .contentTransition(.numericText())
                Text("已听 \(snapshot.daysListened)/\(snapshot.periodDayCount) 天")
                    .font(AppFont.font(.footnote))
                    .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var periodTitle: String {
        switch snapshot.range {
        case .week: return weekOffset == 0 ? "本周收听时长" : "该周收听时长"
        case .month: return "近 30 天收听时长"
        case .year: return "今年收听时长"
        }
    }

    /// 纵轴刻度：峰值向上取整到小时档（0.5/1/1.5/2/3…），
    /// 三档网格线（0 / 中值 / 峰值档）。
    private var axisTopHours: Double {
        let peakHours = (snapshot.bars.map(\.minutes).max() ?? 0) / 60
        let steps: [Double] = [0.5, 1, 1.5, 2, 2.5, 3, 4, 5, 6, 8, 10, 12, 15, 20, 24, 30, 40, 50, 60, 80, 100, 120, 160, 200, 240, 300, 400, 500, 600]
        return steps.first { $0 >= max(peakHours, 0.5) } ?? 600
    }

    private func axisLabel(_ hours: Double) -> String {
        if hours <= 0 { return "0分钟" }
        if hours < 1 { return "\(Int((hours * 60).rounded()))分钟" }
        if hours == hours.rounded() { return "\(Int(hours))小时" }
        return "\(hours)小时"
    }

    /// 胶囊柱图（官方周报形态）：全圆角宽柱、低值
    /// 退化为圆点、三档网格线、选中气泡带尾巴。
    private var capsuleChart: some View {
        let plotHeight: CGFloat = 150
        let bubbleZone: CGFloat = 62
        let axisWidth: CGFloat = 46
        let topHours = axisTopHours
        return GeometryReader { geo in
            let plotWidth = max(geo.size.width - axisWidth, 10)
            let count = max(snapshot.bars.count, 1)
            let slot = plotWidth / CGFloat(count)
            let barWidth = min(slot * 0.68, snapshot.bars.count > 14 ? 10 : 40)
            ZStack(alignment: .topLeading) {
                // 网格线与刻度
                ForEach([0.0, 0.5, 1.0], id: \.self) { frac in
                    let y = bubbleZone + plotHeight * (1 - CGFloat(frac))
                    Text(axisLabel(topHours * frac))
                        .font(AppFont.font(size: 10))
                        .foregroundStyle(.secondary)
                        .frame(width: axisWidth - 6, alignment: .trailing)
                        .offset(x: 0, y: y - 7)
                    Rectangle()
                        .fill(Color.primary.opacity(frac == 0 ? 0.14 : 0.07))
                        .frame(width: plotWidth, height: 1)
                        .offset(x: axisWidth, y: y)
                }
                // 柱体
                ForEach(Array(snapshot.bars.enumerated()), id: \.element.id) { index, bar in
                    capsuleBar(bar, slot: slot, barWidth: barWidth,
                               plotHeight: plotHeight, topHours: topHours)
                        .offset(x: axisWidth + slot * CGFloat(index), y: bubbleZone)
                }
                // 选中气泡
                if let selected = selectedBarIndex {
                    chartBubble(index: selected, slot: slot, barWidth: barWidth,
                                plotWidth: plotWidth, plotHeight: plotHeight,
                                bubbleZone: bubbleZone, topHours: topHours)
                        .offset(x: axisWidth, y: 0)
                }
                // 横轴标签
                ForEach(Array(snapshot.bars.enumerated()), id: \.element.id) { index, bar in
                    Group {
                        if snapshot.range == .week && bar.isCurrent {
                            Text("今")
                                .font(AppFont.font(size: 10, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(width: 18, height: 18)
                                .background(Theme.accent, in: Circle())
                        } else if snapshot.bars.count <= 14 || index % 5 == 0 || bar.isCurrent {
                            Text(bar.label)
                                .font(AppFont.font(size: 10, weight: bar.isCurrent ? .bold : .medium))
                                .foregroundStyle(bar.isCurrent ? Theme.accent : Color.secondary)
                        } else {
                            Color.clear
                        }
                    }
                    .frame(width: slot, height: 20)
                    .offset(x: axisWidth + slot * CGFloat(index), y: bubbleZone + plotHeight + 4)
                }
            }
        }
        .frame(height: bubbleZone + plotHeight + 28)
    }

    private var selectedBarIndex: Int? {
        guard let selectedBar else { return nil }
        return snapshot.bars.firstIndex { $0.date == selectedBar }
    }

    private func capsuleBar(_ bar: ListeningReportSnapshot.Bar, slot: CGFloat,
                            barWidth: CGFloat, plotHeight: CGFloat, topHours: Double) -> some View {
        let ratio = topHours > 0 ? min(bar.minutes / 60 / topHours, 1) : 0
        let height = plotHeight * CGFloat(ratio)
        let active = selectedBar == bar.date
        let highlighted = bar.isCurrent || active
        return ZStack(alignment: .bottom) {
            Color.clear
                .frame(width: slot, height: plotHeight)
            if bar.minutes > 0 {
                if height < barWidth {
                    // 低值日退化为圆点（官方周报形态）。
                    Circle()
                        .fill(Theme.accent.opacity(highlighted ? 0.85 : 0.45))
                        .frame(width: barWidth, height: barWidth)
                        .overlay {
                            Color.clear.compatGlass(in: Circle())
                        }
                } else {
                    Capsule()
                        .fill(LinearGradient(
                            colors: highlighted
                                ? [Theme.accent, Theme.accent.opacity(0.62)]
                                : [Theme.accent.opacity(0.55), Theme.accent.opacity(0.30)],
                            startPoint: .top, endPoint: .bottom))
                        .frame(width: barWidth, height: barsShown ? height : barWidth)
                        .gatedAnimation(Theme.Animation.springStandard, value: snapshot.periodLabel)
                        .overlay {
                            Color.clear.compatGlass(in: Capsule())
                        }
                }
            }
        }
        .frame(width: slot, height: plotHeight)
        .contentShape(Rectangle())
        .onTapGesture {
            withAnimation(Theme.Animation.gated(Theme.Animation.springStandard, reduceMotion: reduceMotion)) {
                selectedBar = active ? nil : bar.date
            }
        }
        .accessibilityLabel("\(bar.label) \(minutesText(bar.minutes))")
    }

    /// 白色气泡（带尾巴指向柱顶）：今日/周X + 听歌时长。
    private func chartBubble(index: Int, slot: CGFloat, barWidth: CGFloat, plotWidth: CGFloat,
                             plotHeight: CGFloat, bubbleZone: CGFloat, topHours: Double) -> some View {
        let bar = snapshot.bars[index]
        let ratio = topHours > 0 ? min(bar.minutes / 60 / topHours, 1) : 0
        // 圆点柱按圆点实际高度算顶（尾巴不埋进圆点）。
        let effectiveHeight = bar.minutes > 0 ? max(plotHeight * CGFloat(ratio), barWidth) : 0
        let barTop = bubbleZone + plotHeight - effectiveHeight
        let centerX = slot * CGFloat(index) + slot / 2
        let bubbleWidth: CGFloat = 108
        let bubbleX = min(max(centerX - bubbleWidth / 2, 0), max(plotWidth - bubbleWidth, 0))
        let bubbleY = max(barTop - 58, 0)
        return ZStack(alignment: .topLeading) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 3) {
                    Image(systemName: "headphones")
                        .font(.system(size: 10, weight: .semibold))
                    Text(bubbleTitle(bar))
                        .font(AppFont.font(size: 12, weight: .semibold))
                }
                HStack(spacing: 3) {
                    Text("听歌")
                        .font(AppFont.font(size: 11))
                        .foregroundStyle(.secondary)
                    Text(bubbleDuration(bar.minutes))
                        .font(AppFont.font(size: 13, weight: .bold, design: .rounded))
                        .monospacedDigit()
                }
            }
            .foregroundStyle(Color.black.opacity(0.85))
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(width: bubbleWidth, alignment: .leading)
            .background(Color.white, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .shadow(color: Color.black.opacity(0.18), radius: 6, y: 2)
            .offset(x: bubbleX, y: bubbleY)
            // 尾巴：指向柱顶的小三角。
            TriangleTail()
                .fill(Color.white)
                .frame(width: 12, height: 12)
                .offset(x: centerX - 6, y: bubbleY + 46)
        }
        .allowsHitTesting(false)
    }

    private func bubbleTitle(_ bar: ListeningReportSnapshot.Bar) -> String {
        if bar.isCurrent { return "今日" }
        switch snapshot.range {
        case .week: return "周\(bar.label)"
        case .month:
            let cal = Calendar.current
            return "\(cal.component(.month, from: bar.date))月\(cal.component(.day, from: bar.date))日"
        case .year: return bar.label
        }
    }

    private func bubbleDuration(_ minutes: Double) -> String {
        let total = Int(minutes.rounded())
        if total >= 60 { return "\(total / 60)时\(total % 60)分" }
        return "\(total)分"
    }

    // MARK: - 今日收听

    @ViewBuilder
    private var todaySection: some View {
        if snapshot.range == .week, weekOffset == 0, !snapshot.todayTracks.isEmpty {
            VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                HStack(spacing: Theme.Spacing.sm) {
                    Image(systemName: "headphones")
                        .font(.system(size: 13, weight: .semibold))
                    Text("今日收听")
                        .font(AppFont.font(.headline, weight: .semibold))
                }
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text("\(snapshot.todayTracks.count)")
                        .font(AppFont.font(size: 30, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .contentTransition(.numericText())
                    Text("首歌曲")
                        .font(AppFont.font(.subheadline, weight: .semibold))
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: Theme.Spacing.md) {
                        ForEach(Array(snapshot.todayTracks.prefix(5).enumerated()), id: \.offset) { index, track in
                            Button {
                                player.play(tracks: snapshot.todayTracks, source: .none, startAtIndex: index)
                            } label: {
                                CachedAsyncImage(url: track.album.picUrl?.resizedImageURL(200)
                                                 ?? track.album.picUrl.flatMap { URL(string: $0) },
                                                 animated: false) {
                                    RoundedRectangle(cornerRadius: Theme.Radius.thumb, style: .continuous)
                                        .fill(Theme.accent.opacity(0.16))
                                }
                                .frame(width: 56, height: 56)
                                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.thumb, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("播放\(track.name)")
                        }
                        Button {
                            showTodayList = true
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(.system(size: 16, weight: .bold))
                                .foregroundStyle(.secondary)
                                .frame(width: 56, height: 56)
                                .compatGlass(in: RoundedRectangle(cornerRadius: Theme.Radius.thumb, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("今日全部歌曲")
                    }
                }
            }
            .padding(Theme.Spacing.page)
            .compatGlass(in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        }
    }

    private var todayListSheet: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: Theme.Spacing.micro) {
                    let currentKey = player.currentTrack?.playbackKey
                    ForEach(Array(snapshot.todayTracks.enumerated()), id: \.offset) { index, track in
                        let rowKey = track.playbackKey
                        let isCurrent = rowKey == currentKey
                        TrackRow(
                            track: track,
                            playbackKey: rowKey,
                            index: index + 1,
                            style: .compact,
                            trailingText: nil,
                            isCurrent: isCurrent,
                            isPlayingCurrent: isCurrent && player.isPlaying && !player.showNowPlaying,
                            servedQuality: isCurrent ? player.servedQuality : nil,
                            isLocallyFavorite: favorites.contains(key: rowKey),
                            isCloudFavorite: cloudFavorites.displayContains(playbackKey: rowKey, track: track),
                            onToggleFavorite: { toggleTrackFavoriteWithToast(track) }
                        ) {
                            player.play(tracks: snapshot.todayTracks, source: .none, startAtIndex: index)
                            showTodayList = false
                        }
                        .equatable()
                    }
                }
                .padding(.horizontal, Theme.Spacing.page)
                .padding(.vertical, Theme.Spacing.md)
            }
            .navigationTitle("今日收听")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    @ViewBuilder
    private var selectedBarDetail: some View {
        if let selectedBar, let bar = snapshot.bars.first(where: { $0.date == selectedBar }) {
            VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                HStack {
                    Text(barDetailTitle(bar))
                        .font(AppFont.font(.subheadline, weight: .semibold))
                    Spacer()
                    Text(minutesText(bar.minutes))
                        .font(AppFont.font(.subheadline, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                }
                if (snapshot.eventsByBar[bar.date] ?? []).isEmpty {
                    Text(bar.minutes > 0
                         ? "当天逐曲记录尚未积累（逐曲统计从本次更新后开始）"
                         : "这天没有听歌记录")
                        .font(AppFont.font(.footnote))
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(Array((snapshot.eventsByBar[bar.date] ?? []).enumerated()), id: \.offset) { index, stat in
                        trackRow(stat, rank: index + 1)
                    }
                }
            }
            .padding(.top, Theme.Spacing.xs)
        } else {
            Text("轻点任意柱子查看当天最常听的歌")
                .font(AppFont.font(.footnote))
                .foregroundStyle(.secondary)
        }
    }

    private func barDetailTitle(_ bar: ListeningReportSnapshot.Bar) -> String {
        let cal = Calendar.current
        if snapshot.range == .year {
            return "\(cal.component(.month, from: bar.date))月"
        }
        let names = ["周日", "周一", "周二", "周三", "周四", "周五", "周六"]
        let weekday = cal.component(.weekday, from: bar.date)
        return "\(cal.component(.month, from: bar.date))月\(cal.component(.day, from: bar.date))日 \(names[(weekday - 1) % 7])"
    }

    // MARK: - 聆听时段

    @ViewBuilder
    private var hourSection: some View {
        HStack {
            Text("聆听时段")
                .font(AppFont.font(.headline, weight: .semibold))
            Spacer()
            if let peak = snapshot.peakWindowText {
                Text(peak)
                    .font(AppFont.font(.caption, weight: .semibold))
                    .foregroundStyle(Theme.accent)
            }
        }
        if !snapshot.hasEvents {
            emptyCard("逐曲统计从本次更新后开始积累，听几首歌后这里会出现你的聆听时段")
        } else {
            VStack(spacing: Theme.Spacing.md) {
                HStack(alignment: .bottom, spacing: 2) {
                    ForEach(Array(snapshot.hourBuckets.enumerated()), id: \.offset) { _, seconds in
                        hourBar(seconds: seconds)
                    }
                }
                .frame(height: 44, alignment: .bottom)
                HStack {
                    Text("0 点")
                    Spacer()
                    Text("6 点")
                    Spacer()
                    Text("12 点")
                    Spacer()
                    Text("18 点")
                    Spacer()
                    Text("24 点")
                }
                .font(AppFont.font(size: 9))
                .foregroundStyle(.secondary)
            }
            .padding(Theme.Spacing.page)
            .compatGlass(in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        }
    }

    private func hourBar(seconds: Double) -> some View {
        let peak = max(snapshot.hourBuckets.max() ?? 1, 1)
        let ratio = seconds / peak
        return RoundedRectangle(cornerRadius: 2, style: .continuous)
            .fill(seconds > 0
                  ? Theme.accent.opacity(0.25 + 0.75 * ratio)
                  : Color.primary.opacity(0.07))
            .frame(maxWidth: .infinity)
            .frame(height: barsShown ? max(4, 44 * ratio) : 4)
    }

    // MARK: - 歌手 / 歌曲榜单

    @ViewBuilder
    private var artistSection: some View {
        sectionTitle("最常听歌手")
        if snapshot.topArtists.isEmpty {
            emptyCard("逐曲统计从本次更新后开始积累，听几首歌后这里会出现你的歌手榜单")
        } else {
            VStack(spacing: Theme.Spacing.md) {
                ForEach(snapshot.topArtists) { artist in
                    artistRow(artist)
                }
            }
        }
    }

    @ViewBuilder
    private func artistRow(_ artist: ListeningReportSnapshot.ArtistStat) -> some View {
        if let destination = artistDestination(artist) {
            NavigationLink(value: destination) { artistRowContent(artist) }
                .buttonStyle(.plain)
        } else {
            artistRowContent(artist)
        }
    }

    private func artistRowContent(_ artist: ListeningReportSnapshot.ArtistStat) -> some View {
        HStack(spacing: Theme.Spacing.lg) {
            CachedAsyncImage(url: artist.avatarURL?.absoluteString.resizedImageURL(200) ?? artist.avatarURL,
                             animated: false) {
                Circle().fill(Theme.accent.opacity(0.18))
                    .overlay {
                        Text(String(artist.name.prefix(1)))
                            .font(AppFont.font(.subheadline, weight: .bold))
                            .foregroundStyle(Theme.accent)
                    }
            }
            .frame(width: 42, height: 42)
            .clipShape(Circle())
            VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                Text(artist.name)
                    .font(AppFont.font(.subheadline, weight: .semibold))
                    .lineLimit(1)
                Text("\(artist.count) 次 · \(minutesText(artist.seconds / 60))")
                    .font(AppFont.font(.caption2))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if artistDestination(artist) != nil {
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(Theme.Spacing.lg)
        .compatGlass(in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
    }

    private func artistDestination(_ artist: ListeningReportSnapshot.ArtistStat) -> Destination? {
        switch artist.platformKey {
        case "wy", "163", "netease", "neteasecloudmusic", "netease-cloud-music", "cloudmusic":
            guard artist.artistID > 0 else { return nil }
            return .artist(artist.artistID, seedName: artist.name, seedAvatarURL: artist.avatarURL)
        case "tx", "qq", "qqmusic", "qq-music":
            return .lxArtist(source: .tx, name: artist.name,
                             avatarURL: artist.avatarURL?.absoluteString,
                             artistID: artist.providerID)
        case "kg", "kugou":
            return .lxArtist(source: .kg, name: artist.name,
                             avatarURL: artist.avatarURL?.absoluteString,
                             artistID: artist.providerID)
        case "kw", "kuwo":
            return .lxArtist(source: .kw, name: artist.name,
                             avatarURL: artist.avatarURL?.absoluteString,
                             artistID: artist.providerID)
        default:
            return nil
        }
    }

    private func trackRow(_ stat: ListeningReportSnapshot.TrackStat, rank: Int) -> some View {
        HStack(spacing: Theme.Spacing.lg) {
            Text("\(rank)")
                .font(AppFont.font(size: 15, weight: .bold, design: .rounded))
                .foregroundStyle(Theme.accent)
                .frame(width: 18)
            CachedAsyncImage(url: stat.track.album.picUrl?.resizedImageURL(200)
                             ?? stat.track.album.picUrl.flatMap { URL(string: $0) },
                             animated: false) {
                RoundedRectangle(cornerRadius: Theme.Radius.thumb, style: .continuous)
                    .fill(Theme.accent.opacity(0.16))
            }
            .frame(width: 42, height: 42)
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.thumb, style: .continuous))
            VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                Text(stat.track.name)
                    .font(AppFont.font(.subheadline, weight: .semibold))
                    .lineLimit(1)
                Text(stat.track.artistNames)
                    .font(AppFont.font(.caption2))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Text("\(stat.count) 次")
                .font(AppFont.font(.caption, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - 分享海报

    private var posterButton: some View {
        Button {
            shareImage = renderPoster()
        } label: {
            HStack(spacing: Theme.Spacing.md) {
                Image(systemName: "square.and.arrow.up")
                Text("生成分享海报")
                    .font(AppFont.font(.subheadline, weight: .semibold))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, Theme.Spacing.lg)
            .compatGlass(interactive: true, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    @MainActor
    private func renderPoster() -> ReportShareImage? {
        let cover = snapshot.coverURL.flatMap { ImageCache.shared.cachedImageVariant(for: $0) }
        let colors = cover.map { ArtworkPalette.extract(from: $0, cacheKey: snapshot.coverURL?.absoluteString ?? "report") }
            ?? .fallback
        let poster = ListeningReportPoster(
            snapshot: snapshot,
            totalText: stats.formattedDuration,
            cover: cover,
            colors: colors)
        let renderer = ImageRenderer(content: poster)
        renderer.scale = 3
        guard let image = renderer.uiImage else { return nil }
        return ReportShareImage(image: image)
    }

    // MARK: - 通用

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(AppFont.font(.headline, weight: .semibold))
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func emptyCard(_ text: String) -> some View {
        Text(text)
            .font(AppFont.font(.footnote))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Theme.Spacing.page)
            .compatGlass(in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
    }

    private func minutesText(_ minutes: Double) -> String {
        let total = Int(minutes.rounded())
        if total >= 60 { return "\(total / 60)小时\(total % 60)分" }
        return "\(total)分钟"
    }
}

/// 官方排行板块（最常听 Top 5 + 听歌排行全量）：
/// 数据来自网易云官方播放记录（/api/v1/play/record），
/// 与本机范围切换无关；自原排行页整页迁入，接口
/// 调用与行口径原样。独立成视图：本机零记录时
/// 报告页也照常呈现。
private struct OfficialRankSections: View {
    @Environment(AccountStore.self) private var account
    @Environment(SettingsManager.self) private var settings
    @Environment(\.openLogin) private var openLogin
    private var player = PlayerService.shared
    private var favorites = FavoritesStore.shared
    private var cloudFavorites = CloudFavoriteStore.shared

    @State private var rankPlatform: LXCatalogPlatform = .wy
    @State private var didInitPlatform = false
    @State private var rankWeek = true
    @State private var weekRecords: [PlayRecordItem] = []
    @State private var allRecords: [PlayRecordItem] = []
    @State private var allLoaded = false
    @State private var loadedUID = 0
    @State private var rankLoading = false
    @State private var rankError: String?
    @State private var rankGeneration = 0

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.section) {
            topFiveSection
            rankSection
        }
        .onAppear {
            if !didInitPlatform {
                didInitPlatform = true
                // 初始平台跟随「我的」页平台球同口径。
                let derived = settings.homeRecommendationMode == .netease
                    ? LXCatalogPlatform.wy : settings.homeRecommendationPlatform
                rankPlatform = derived == .aggregate ? .wy : derived
            }
        }
        .task(id: "\(account.profile?.userId ?? 0)-\(rankWeek)-\(rankGeneration)") {
            await loadCurrentRank()
        }
        .refreshable {
            allLoaded = false
            rankGeneration += 1
        }
    }

    // MARK: - 数据加载

    private var rankRecords: [PlayRecordItem] {
        rankWeek ? weekRecords : allRecords
    }

    private var rankTracks: [Track] {
        rankRecords.map { $0.song.normalizedForLXPlayback() }
    }

    private var topFiveRecords: [PlayRecordItem] {
        Array(weekRecords.prefix(5))
    }

    /// 按当前周/总口径加载：账号切换（uid 变化）先
    /// 清两榜缓存再拉，避免上一账号数据残留；重试
    /// 只需 bump rankGeneration，task 按当前口径重拉。
    @MainActor private func loadCurrentRank() async {
        let uid = account.profile?.userId ?? 0
        if uid != loadedUID {
            loadedUID = uid
            weekRecords = []
            allRecords = []
            allLoaded = false
            rankError = nil
        }
        guard account.isLoggedIn, uid != 0 else { return }
        if rankWeek {
            await loadRank(uid: uid, week: true)
        } else if !allLoaded {
            await loadRank(uid: uid, week: false)
        }
    }

    @MainActor private func loadRank(uid: Int, week: Bool) async {
        rankLoading = true
        rankError = nil
        defer { rankLoading = false }
        do {
            let records = try await NeteaseAPI.playRecords(uid: uid, week: week)
            if week {
                weekRecords = records
            } else {
                allRecords = records
                allLoaded = true
            }
        } catch {
            if error is CancellationError { return }
            rankError = "排行暂时无法读取，请稍后重试"
        }
    }

    // MARK: - 最常听 Top 5（官方周榜）

    @ViewBuilder
    private var topFiveSection: some View {
        sectionTitle("最常听歌曲 · 网易云官方周榜")
        if !account.isLoggedIn {
            emptyCard("登录网易云后，这里会显示官方周榜前五")
        } else if rankLoading && weekRecords.isEmpty {
            ProgressView()
                .frame(maxWidth: .infinity, minHeight: 80)
                .compatGlass(in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        } else if let rankError, weekRecords.isEmpty {
            HStack(spacing: Theme.Spacing.md) {
                Text(rankError)
                    .font(AppFont.font(.footnote))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("重试") { rankGeneration += 1 }
                    .font(AppFont.font(.footnote, weight: .semibold))
            }
            .padding(Theme.Spacing.page)
            .compatGlass(in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        } else if topFiveRecords.isEmpty {
            emptyCard("暂无官方排行，多听几首歌再来看看")
        } else {
            VStack(spacing: Theme.Spacing.md) {
                ForEach(Array(topFiveRecords.enumerated()), id: \.offset) { index, item in
                    Button {
                        // 队列为周榜全量，点哪首从哪首起播。
                        player.play(tracks: weekRecords.map { $0.song.normalizedForLXPlayback() },
                                    source: .none, startAtIndex: index)
                    } label: {
                        officialTrackRow(item, rank: index + 1)
                            .padding(Theme.Spacing.lg)
                            .compatGlass(in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func officialTrackRow(_ item: PlayRecordItem, rank: Int) -> some View {
        let track = item.song.normalizedForLXPlayback()
        return HStack(spacing: Theme.Spacing.lg) {
            Text("\(rank)")
                .font(AppFont.font(size: 15, weight: .bold, design: .rounded))
                .foregroundStyle(Theme.accent)
                .frame(width: 18)
            CachedAsyncImage(url: track.album.picUrl?.resizedImageURL(200)
                             ?? track.album.picUrl.flatMap { URL(string: $0) },
                             animated: false) {
                RoundedRectangle(cornerRadius: Theme.Radius.thumb, style: .continuous)
                    .fill(Theme.accent.opacity(0.16))
            }
            .frame(width: 42, height: 42)
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.thumb, style: .continuous))
            VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                Text(track.name)
                    .font(AppFont.font(.subheadline, weight: .semibold))
                    .lineLimit(1)
                Text(track.artistNames)
                    .font(AppFont.font(.caption2))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Text(item.playCount > 0 ? "\(item.playCount) 次" : "—")
                .font(AppFont.font(.caption, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - 听歌排行（官方数据，原排行页整页迁入）

    @ViewBuilder
    private var rankSection: some View {
        sectionTitle("听歌排行 · 官方数据")
        rankHeader
        rankContent
    }

    private var rankHeader: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xl) {
            HStack(spacing: Theme.Spacing.lg) {
                Menu {
                    ForEach(LXCatalogPlatform.switcherCases) { candidate in
                        Button {
                            rankPlatform = candidate
                        } label: {
                            if rankPlatform == candidate {
                                Label {
                                    Text(candidate.displayName).fontWeight(.semibold)
                                } icon: {
                                    PlatformGlyph(platform: candidate, size: 18)
                                }
                            } else {
                                Label {
                                    Text(candidate.displayName)
                                } icon: {
                                    PlatformGlyph(platform: candidate, size: 18)
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: Theme.Spacing.sm) {
                        PlatformGlyph(platform: rankPlatform, size: 20)
                            .foregroundStyle(.primary)
                        Text(rankPlatform.displayName)
                            .font(AppFont.font(size: 17, weight: .bold))
                            .foregroundStyle(.primary)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("切换排行平台，当前\(rankPlatform.displayName)")

                Spacer(minLength: Theme.Spacing.md)

                if rankPlatform == .wy, !rankRecords.isEmpty {
                    Button {
                        player.play(tracks: rankTracks, source: .none, startAtIndex: nil)
                    } label: {
                        Label("播放全部", systemImage: "play.fill")
                            .font(AppFont.font(size: 12.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, Theme.Spacing.xxl)
                            .padding(.vertical, Theme.Spacing.md)
                            .background(Theme.accentGradient, in: Capsule())
                    }
                    .buttonStyle(.pressable)

                    Button {
                        player.play(tracks: rankTracks, source: .none, startAtIndex: nil, shuffleOrder: true)
                    } label: {
                        Label("随机播放", systemImage: "shuffle")
                            .font(AppFont.font(size: 12.5, weight: .semibold))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, Theme.Spacing.xxl)
                            .padding(.vertical, Theme.Spacing.md)
                            .background(Color.primary.opacity(0.08), in: Capsule())
                    }
                    .buttonStyle(.pressable)
                }
            }

            if rankPlatform == .wy {
                Picker("排行范围", selection: $rankWeek) {
                    Text("最近一周").tag(true)
                    Text("全部").tag(false)
                }
                .pickerStyle(.segmented)
            }
        }
    }

    @ViewBuilder
    private var rankContent: some View {
        if !OfficialCollectionsService.isLoggedIn(rankPlatform) {
            VStack(spacing: Theme.Spacing.page) {
                EmptyStateView(icon: "chart.bar",
                               title: "登录\(rankPlatform.displayName)查看听歌排行",
                               subtitle: "排行来自\(rankPlatform.displayName)账号的真实播放记录")
                    .frame(maxWidth: .infinity, minHeight: 220)
                Button("登录\(rankPlatform.displayName)") { openLogin() }
                    .buttonStyle(.borderedProminent)
            }
        } else if rankPlatform != .wy {
            EmptyStateView(icon: "chart.bar",
                           title: "该平台暂无听歌排行数据",
                           subtitle: "\(rankPlatform.displayName)暂未开放逐曲播放次数的排行接口，有数据后这里会直接展示")
                .frame(maxWidth: .infinity, minHeight: 220)
        } else if rankLoading && rankRecords.isEmpty {
            ProgressView().frame(maxWidth: .infinity, minHeight: 260)
        } else if let rankError, rankRecords.isEmpty {
            ErrorStateView(message: rankError) { rankGeneration += 1 }
                .frame(minHeight: 260)
        } else if rankRecords.isEmpty {
            EmptyStateView(icon: "chart.bar", title: "暂无排行", subtitle: "多听几首歌再来看看")
                .frame(maxWidth: .infinity, minHeight: 260)
        } else {
            rankList
        }
    }

    private var rankList: some View {
        LazyVStack(spacing: Theme.Spacing.micro) {
            let currentKey = player.currentTrack?.playbackKey
            ForEach(Array(rankRecords.enumerated()), id: \.offset) { index, item in
                let track = item.song.normalizedForLXPlayback()
                let rowKey = track.playbackKey
                let isCurrent = rowKey == currentKey
                TrackRow(
                    track: track,
                    playbackKey: rowKey,
                    index: index + 1,
                    style: .compact,
                    trailingText: item.playCount > 0 ? "\(item.playCount) 次" : nil,
                    isCurrent: isCurrent,
                    isPlayingCurrent: isCurrent && player.isPlaying && !player.showNowPlaying,
                    servedQuality: isCurrent ? player.servedQuality : nil,
                    isLocallyFavorite: favorites.contains(key: rowKey),
                    isCloudFavorite: cloudFavorites.displayContains(playbackKey: rowKey, track: track),
                    onToggleFavorite: { toggleTrackFavoriteWithToast(track) }
                ) {
                    // 队列=排行完整曲目，位置落在被点行（重复歌
                    // 按行号落位，与详情内搜索点播同口径）。
                    player.play(tracks: rankTracks, source: .none, startAtIndex: index)
                }
                .equatable()
            }
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(AppFont.font(.headline, weight: .semibold))
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func emptyCard(_ text: String) -> some View {
        Text(text)
            .font(AppFont.font(.footnote))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Theme.Spacing.page)
            .compatGlass(in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
    }
}

/// 气泡尾巴小三角（指向柱顶）。
private struct TriangleTail: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

/// 分享海报图（ImageRenderer 渲染，3 倍图）。
private struct ListeningReportPoster: View {
    var snapshot: ListeningReportSnapshot
    var totalText: String
    var cover: PlatformImage?
    var colors: ArtworkColors

    init(snapshot: ListeningReportSnapshot, totalText: String,
         cover: PlatformImage?, colors: ArtworkColors) {
        self.snapshot = snapshot
        self.totalText = totalText
        self.cover = cover
        self.colors = colors
    }

    var body: some View {
        ZStack {
            LinearGradient(
                stops: [
                    .init(color: Color(hue: colors.hue, saturation: min(colors.saturation * 1.1, 0.9),
                                       brightness: min(max(colors.brightness, 0.30), 0.46)), location: 0),
                    .init(color: Color(hue: colors.hue, saturation: colors.saturation * 0.7,
                                       brightness: 0.16), location: 1)
                ],
                startPoint: .top, endPoint: .bottom)
            VStack(spacing: 14) {
                if let cover {
                    Image(platformImage: cover)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 92, height: 92)
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
                VStack(spacing: 4) {
                    Text(totalText)
                        .font(.system(size: 36, weight: .bold, design: .rounded))
                    Text("累计听歌 · \(snapshot.range.title) \(posterMinutes(snapshot.rangeSeconds / 60))")
                        .font(.system(size: 12))
                        .opacity(0.75)
                }
                if let persona = snapshot.persona {
                    Text(persona)
                        .font(.system(size: 13, weight: .medium))
                        .multilineTextAlignment(.center)
                }
                if !snapshot.topArtists.isEmpty {
                    VStack(spacing: 6) {
                        ForEach(snapshot.topArtists) { artist in
                            HStack {
                                Text(artist.name)
                                    .font(.system(size: 13, weight: .semibold))
                                Spacer()
                                Text("\(artist.count) 次")
                                    .font(.system(size: 12))
                                    .opacity(0.75)
                            }
                        }
                    }
                    .padding(12)
                    .background(Color.white.opacity(0.10),
                                in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                posterBars
                Spacer(minLength: 0)
                Text("Cyanic 听歌报告")
                    .font(.system(size: 11, weight: .semibold))
                    .opacity(0.6)
            }
            .foregroundStyle(.white)
            .padding(22)
        }
        .frame(width: 360, height: 480)
    }

    private var posterBars: some View {
        let bars = Array(snapshot.bars.suffix(14))
        let peak = max(bars.map(\.minutes).max() ?? 1, 1)
        return HStack(alignment: .bottom, spacing: 4) {
            ForEach(bars) { bar in
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .fill(Color.white.opacity(bar.isCurrent ? 0.95 : 0.55))
                    .frame(maxWidth: .infinity)
                    .frame(height: max(4, 52 * min(bar.minutes / peak, 1)))
            }
        }
        .frame(height: 52, alignment: .bottom)
    }

    private func posterMinutes(_ minutes: Double) -> String {
        let total = Int(minutes.rounded())
        if total >= 60 { return "\(total / 60)小时\(total % 60)分" }
        return "\(total)分钟"
    }
}

private struct ReportShareImage: Identifiable {
    var id = UUID()
    var image: UIImage
}

/// 系统分享面板（存相册/分享走系统活动）。
private struct ReportShareSheet: UIViewControllerRepresentable {
    var image: UIImage

    init(image: UIImage) {
        self.image = image
    }

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [image], applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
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

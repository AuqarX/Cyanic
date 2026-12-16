#if os(iOS)
import PhotosUI
import SwiftUI
import UIKit

/// Beans-style profile hub surface. It is intentionally a real navigation hub,
/// not a decorative replacement for Settings: every card opens the existing
/// Moumusic feature and keeps the account/source separation intact.
struct MyProfileView: View {
    @EnvironmentObject private var account: AccountStore
    @EnvironmentObject private var settings: SettingsManager
    @EnvironmentObject private var qqMusic: QQMusicSessionStore
    @EnvironmentObject private var kugou: KugouSessionStore
    @ObservedObject private var qishui = QishuiSessionStore.shared
    @State private var showSettings = false
    @State private var showQQMusicLogin = false
    @State private var showKugouLogin = false
    @State private var showQishuiLogin = false
    @State private var previewImage: PreviewImage?
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var appearance = ProfileAppearanceStore.shared
    @State private var signedInTarget: SignedInTarget?
    /// Per-platform header counts loaded with the playlist APIs, so
    /// the header 歌单 number matches the account's real playlists.
    /// Missing = not loaded / failed.
    @State private var headerPlaylistCounts: [LXCatalogPlatform: Int] = [:]
    @State private var headerLikedCounts: [LXCatalogPlatform: Int] = [:]
    private enum SignedInTarget: String, Identifiable { case qq, kugou; var id: String { rawValue } }

    // MARK: - #123 A 个人主页式新增状态

    @ObservedObject private var favorites = FavoritesStore.shared
    @ObservedObject private var localStore = LocalPlaylistStore.shared
    @ObservedObject private var playback = PlaybackSnapshot.shared
    @Environment(\.openLogin) private var openLogin
    /// 沉浸背景明暗（ArtworkPalette 按封面真实平均亮度判定）：
    /// 驱动整页前景色自适应（colorScheme 环境翻转），
    /// 与详情页同一机制。状态共享给 TabView 层迷你栏
    /// （#125：accessory 不在页面环境子树内，须同源信号
    /// 才能与页面前景同步翻转，避免亮底白字不可读）。
    @ObservedObject private var backdrop = ProfileBackdropLightState.shared
    private var immersiveIsLight: Bool { backdrop.isLight }
    /// 头部计数同批拉到的云端歌单摘要（歌单横滑复用，
    /// 不重复发请求）。
    @State private var cloudSummaries: [LXCatalogPlatform: [CachedPlaylistSummary]] = [:]
    /// 当前平台官方收藏（歌单/歌手横滑合并口径与资料库、
    /// 推荐页一致）。
    @State private var officialCollections: OfficialCollectionsService.Collections?
    @State private var railsSettled = false
    /// 听歌报告卡（网易云官方周播放记录聚合）。
    @State private var reportTopArtists: [(name: String, count: Int)] = []
    @State private var reportWeekMinutes: Double?
    @State private var reportSettled = false
    @State private var reportFailed = false


    /// 沉浸背景开关（设置「页面与标签栏」）：开时整页以
    /// 当前歌曲封面为背景、前景色按封面明暗自适应；
    /// 关时回到系统底色与常规深浅配色。
    private var immersiveEnabled: Bool { settings.profileImmersiveBackground }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                // 平台切换后强制重建整段主页，避免 SwiftUI
                // 复用上一平台的歌单/头像状态，出现「已经是
                // 新平台但还显示旧歌单」。横滑区自带左右留白，
                // 故整栈不加水平 padding，各分区自行内缩。
                platformHome
                    .id(activeProfilePlatform.rawValue)
                PlayerClearanceSpacer()
            }
            .padding(.top, 10)
        }
        // 自绘大标题头：标题贴状态栏下方（原顶栏按钮行位），
        // 右上深浅/设置玻璃胶囊保留在大标题行与折叠栏；
        // 滚动折叠为居中小标题栏。
        .tabRootHeader(title: "我的") {
            profileHeaderCapsule
        }
        .scrollIndicators(.hidden)
        // 全屏沉浸背景（#123）：封面融合背景铺满整页（含
        // 状态栏下），与详情页同语言；背景层自成子树观察
        // 播放快照，切歌只重绘背景层。前景自适应走
        // colorScheme 环境翻转（.primary/.secondary、玻璃
        // 材质、平台字形 .primary 全部随之切换），判定
        // 来自 ArtworkPalette 对封面的真实平均亮度；
        // 渐变遮罩（融合背景自带）保底线对比。
        .background {
            if immersiveEnabled {
                MyProfileImmersiveBackground(
                    fallbackAvatarURL: currentPlatformAvatarURL,
                    isLight: $backdrop.isLight)
            }
        }
        .environment(\.colorScheme,
                     immersiveEnabled ? (immersiveIsLight ? .light : .dark) : colorScheme)
        .environment(\.detailInk,
                     immersiveEnabled
                        ? (immersiveIsLight ? .black : .white)
                        : (colorScheme == .light ? .black : .white))
        .animation(.easeInOut(duration: 0.35), value: immersiveIsLight)
        .animation(.easeInOut(duration: 0.35), value: immersiveEnabled)
        .task(id: "\(activeProfilePlatform.rawValue)-\(isLoggedIn(activeProfilePlatform))") {
            await loadRails()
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
                .environmentObject(qqMusic)
                .environment(\.colorScheme, colorScheme)
        }
        .sheet(isPresented: $showKugouLogin) {
            KugouLoginSheet()
                .environmentObject(kugou)
                .environment(\.colorScheme, colorScheme)
        }
        .sheet(isPresented: $showQishuiLogin) {
            QishuiLoginSheet()
                .environment(\.colorScheme, colorScheme)
        }
        .sheet(item: $signedInTarget) { target in
            switch target {
            case .qq:
                PlatformAccountPage(platform: .tx).environmentObject(qqMusic).environmentObject(kugou)
                    .environment(\.colorScheme, colorScheme)
            case .kugou:
                PlatformAccountPage(platform: .kg).environmentObject(qqMusic).environmentObject(kugou)
                    .environment(\.colorScheme, colorScheme)
            }
        }
    }





    /// 右上角玻璃胶囊：深浅切换与设置同处一个液态玻璃
    /// 胶囊（原系统工具栏自绘等价物），在大标题行与折叠
    /// 小标题栏各一份、交叉淡入。账号与平台入口已删，
    /// 从设置顶部账号卡进入（Destination.accountSync）。
    private var profileHeaderCapsule: some View {
        HStack(spacing: 4) {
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
        .padding(.horizontal, 6)
        .frame(height: 44)
        .glassEffect(.regular.interactive(), in: Capsule())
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
                .glassEffect(.regular,
                             in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
    }

    /// 头像右下角平台圆钮（#124 恢复原口径，取代 #123
    /// 四平台横排行）：液态玻璃圆钮显示当前平台标识，
    /// 点按展开系统 Menu（玻璃胀开）切换四平台，菜单项
    /// 图标在前文字在后、无对勾、选中加粗，顺序
    /// switcherCases（网易云/QQ/酷狗/汽水）；切换后整页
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
                .glassEffect(.regular.interactive(), in: Circle())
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
        case .kg: return kugou.isLoggedIn
        case .sd: return qishui.isLoggedIn
        default: return false
        }
    }

    /// 未登录平台的现行登录流程：网易云走全局 openLogin，
    /// 其余三平台走各自登录 sheet。
    private func presentLogin(_ platform: LXCatalogPlatform) {
        switch platform {
        case .wy: openLogin()
        case .tx: showQQMusicLogin = true
        case .kg: showKugouLogin = true
        case .sd: showQishuiLogin = true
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
        case .kg: raw = kugou.avatarURL
        case .sd: raw = qishui.avatarURL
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
    /// 头像右下玻璃圆钮）：沉浸账号卡 → 四入口 → 听歌
    /// 报告卡 → 我的歌单横滑 →
    /// 收藏歌手横滑。资料库保留全量管理（排序/筛选/新建/
    /// 导入），本页歌单/歌手为快捷入口，「查看全部」回
    /// 资料库对应段或专属歌手列表页。
    @ViewBuilder
    private var platformHome: some View {
        switch activeProfilePlatform {
        case .wy:
            neteaseProfile
        case .kg:
            kugouProfile
        case .tx:
            qqProfile
        case .sd:
            qishuiProfile
        default:
            MouGlassCard {
                Text("\(activeProfilePlatform.displayName) 还没有个人主页，下面这些是本机记录。")
                    .font(AppFont.font(.subheadline))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)
        }
        quickEntries
        reportCard
        playlistsRail
        artistsRail
        if activeProfilePlatform == .sd, qishui.isLoggedIn {
            QishuiAccountLibrary()
                .padding(.horizontal, 16)
        }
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
                CardStat(slot: HeaderSlot(label: "关注", value: account.profile?.follows),
                         destination: .neteaseSocial(uid: account.profile?.userId ?? 0, kind: .follows)),
                CardStat(slot: HeaderSlot(label: "歌单",
                                          value: account.isLoggedIn ? account.userPlaylists.count : nil),
                         destination: .neteaseAccountPlaylists),
                CardStat(slot: HeaderSlot(label: "粉丝", value: account.profile?.followeds),
                         destination: .neteaseSocial(uid: account.profile?.userId ?? 0, kind: .fans)),
                CardStat(slot: HeaderSlot(label: "听歌", value: account.profile?.listenSongs),
                         destination: .listeningRank(.wy)),
            ],
            avatarAction: { previewAvatar() },
            login: { openLogin() }
        )
        .task {
            guard account.isLoggedIn else { return }
            await account.refreshLibrary()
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
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .center, spacing: 14) {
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

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(loggedIn ? (name ?? title) : "未登录\(title)")
                            .font(AppFont.font(size: 19, weight: .bold))
                            .lineLimit(1)
                        if loggedIn, level > 0 {
                            Text("Lv.\(level)")
                                .font(AppFont.font(size: 11, weight: .bold))
                                .foregroundStyle(Theme.accent)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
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
                Spacer(minLength: 0)
                if !loggedIn {
                    Button(action: login) {
                        Label("登录", systemImage: "person.badge.plus")
                            .font(AppFont.font(size: 12.5, weight: .semibold))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(.primary.opacity(0.07), in: Capsule())
                    }
                    .buttonStyle(.pressable)
                    .accessibilityLabel("登录\(title)")
                }
            }

            HStack(spacing: 0) {
                ForEach(Array(stats.enumerated()), id: \.offset) { _, stat in
                    cardStatCell(stat)
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 20)
        .background { profileCardGlass }
        .padding(.horizontal, 16)
    }

    @ViewBuilder
    private func cardStatCell(_ stat: CardStat) -> some View {
        let cell = headerSlot(stat.slot)
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        if let destination = stat.destination {
            NavigationLink(value: destination) { cell }
                .buttonStyle(.plain)
        } else {
            cell
        }
    }

    private func headerSlot(_ slot: HeaderSlot) -> some View {
        VStack(spacing: 6) {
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

    private var kugouProfile: some View {
        accountCard(
            name: kugou.profileName,
            avatar: kugou.avatarURL,
            platform: .kg,
            title: "酷狗音乐",
            loggedIn: kugou.isLoggedIn,
            level: kugou.level,
            membershipBadge: kugou.isVIP ? "酷狗 VIP" : nil,
            membershipText: kugou.isLoggedIn
                ? (kugou.isVIP ? nil : "非会员")
                : "登录后同步这个平台的歌单",
            stats: [
                CardStat(slot: HeaderSlot(label: "关注", value: kugou.follows),
                         destination: .providerProfile(.kg)),
                CardStat(slot: HeaderSlot(label: "歌单", value: headerPlaylistCounts[.kg]),
                         destination: .providerProfile(.kg)),
                CardStat(slot: HeaderSlot(label: "粉丝", value: kugou.fans),
                         destination: .providerProfile(.kg)),
                CardStat(slot: kugou.listenSongs != nil
                            ? HeaderSlot(label: "听歌", value: kugou.listenSongs)
                            : HeaderSlot(label: "喜欢", value: headerLikedCounts[.kg]),
                         destination: .providerProfile(.kg)),
            ],
            avatarAction: { previewAvatar(urlString: kugou.avatarURL, title: kugou.profileName ?? "酷狗音乐") },
            login: { showKugouLogin = true }
        )
        .task(id: headerLoadKey(.kg)) { await loadHeaderCounts(.kg) }
    }

    private var qishuiProfile: some View {
        accountCard(
            name: qishui.profileName,
            avatar: qishui.avatarURL,
            platform: .sd,
            title: "汽水音乐",
            loggedIn: qishui.isLoggedIn,
            level: 0,
            membershipBadge: qishui.isVIP ? "汽水会员" : nil,
            membershipText: qishui.isLoggedIn
                ? (qishui.isVIP ? nil : "非会员")
                : "登录后同步这个平台的歌单",
            stats: [
                CardStat(slot: HeaderSlot(label: "关注", value: qishui.follows)),
                CardStat(slot: HeaderSlot(label: "歌单", value: headerPlaylistCounts[.sd])),
                CardStat(slot: HeaderSlot(label: "粉丝", value: qishui.fans)),
                CardStat(slot: HeaderSlot(label: "喜欢", value: headerLikedCounts[.sd])),
            ],
            avatarAction: { previewAvatar(urlString: qishui.avatarURL, title: qishui.profileName ?? "汽水音乐") },
            login: { showQishuiLogin = true }
        )
        .task(id: headerLoadKey(.sd)) { await loadHeaderCounts(.sd) }
    }

    // MARK: Header count loading

    /// Keyed on login state only: loadHeaderCounts calls refreshProfile,
    /// which bumps sessionRevision — keying on the revision would make
    /// the task retrigger itself forever. Platform switches rebuild the
    /// home via platformHome's identity, so counts still reload then.
    private func headerLoadKey(_ platform: LXCatalogPlatform) -> String {
        switch platform {
        case .tx: return "tx-\(qqMusic.isLoggedIn)"
        case .kg: return "kg-\(kugou.isLoggedIn)"
        case .sd: return "sd-\(qishui.isLoggedIn)"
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
        case .kg:
            guard kugou.isLoggedIn else { return }
            let account = PlaylistAccountFingerprint.cookie(platform: .kg, cookie: kugou.cookie)
            applyHeaderCounts(platform: .kg, cache: cache, account: account, started: started)
            // Device registration gates the playlist API, so resolve
            // the cookie first; profile and list then run together.
            guard let cookie = await kugou.cookieWithDevice() else { return }
            async let profileRefresh: Void = kugou.refreshProfile()
            async let summaries = loadHeaderSummaries(cache: cache, account: account) {
                let lists = try await KugouAPI.shared.userPlaylists(cookie: cookie)
                var seen = Set<String>()
                return lists.filter { seen.insert($0.id).inserted }.map {
                    CachedPlaylistSummary(id: $0.id, name: $0.name,
                                          coverURL: $0.coverURL, trackCount: $0.count)
                }
            }
            _ = await profileRefresh
            if let summaries = await summaries,
               PlaylistAccountFingerprint.cookie(platform: .kg, cookie: kugou.cookie) == account {
                cloudSummaries[.kg] = summaries
                headerPlaylistCounts[.kg] = summaries.count
                headerLikedCounts[.kg] = summaries.first { $0.name.contains("我喜欢") }?.trackCount
                PlaylistLoadTiming.log(
                    category: "我的页分区", message: "酷狗头部计数已加载",
                    detail: "歌单数：\(summaries.count) · 总耗时：\(PlaylistLoadTiming.milliseconds(since: started))ms")
            }
        case .sd:
            guard qishui.isLoggedIn else { return }
            let account = PlaylistAccountFingerprint.qishui(userId: qishui.credential?.userId)
            applyHeaderCounts(platform: .sd, cache: cache, account: account, started: started)
            // Capture on the main actor: the fetch closure is
            // nonisolated and cannot touch the session store.
            let qishuiCredential = qishui.credential
            async let profileRefresh: Void = qishui.refreshProfile()
            async let summaries = loadHeaderSummaries(cache: cache, account: account) {
                guard let credential = qishuiCredential else { return nil }
                let lists = try await QishuiCatalogService.myPlaylists(credential: credential)
                var seen = Set<String>()
                return lists.filter { seen.insert($0.id).inserted }.map {
                    CachedPlaylistSummary(id: $0.id, name: $0.name,
                                          coverURL: $0.coverURL, trackCount: $0.trackCount,
                                          ownerId: $0.ownerId, isLiked: $0.isLiked)
                }
            }
            _ = await profileRefresh
            if let summaries = await summaries,
               PlaylistAccountFingerprint.qishui(userId: qishui.credential?.userId) == account {
                cloudSummaries[.sd] = summaries
                headerPlaylistCounts[.sd] = summaries.count
                headerLikedCounts[.sd] = summaries.first { $0.isLiked }?.trackCount
                PlaylistLoadTiming.log(
                    category: "我的页分区", message: "汽水头部计数已加载",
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
        headerLikedCounts[platform] = platform == .sd
            ? entry.summaries.first { $0.isLiked }?.trackCount
            : entry.summaries.first { $0.name.contains("我喜欢") }?.trackCount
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
        // prefix ("tx:…", "kg:…", "sd:…").
        let platform: LXCatalogPlatform
        if account.hasPrefix("tx:") { platform = .tx }
        else if account.hasPrefix("kg:") { platform = .kg }
        else if account.hasPrefix("sd:") { platform = .sd }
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

    // MARK: - 四入口（取代三小球）

    /// 红心歌曲 / 最近播放 / 听歌排行 / 下载管理一行四入口：
    /// 圆形玻璃图标 + 文字，红心实心红、其余中性（随
    /// colorScheme 环境在沉浸背景下自适应）。下载管理跳
    /// 资料库已下载段（echoOpenLibrary 通知切 tab + 切段，
    /// 与 iPad 侧栏收藏入口同机制）。
    private var quickEntries: some View {
        HStack(spacing: 0) {
            entryLink("红心歌曲", icon: "heart.fill", tint: .red, destination: .likedSongs)
            Spacer(minLength: 0)
            entryLink("最近播放", icon: "clock.fill", tint: .primary, destination: .recents)
            Spacer(minLength: 0)
            entryLink("听歌排行", icon: "chart.bar.fill", tint: .primary,
                      destination: .listeningRank(activeProfilePlatform))
            Spacer(minLength: 0)
            Button {
                openLibrary(segment: .downloads)
            } label: {
                entryLabel("下载管理", icon: "arrow.down.circle.fill", tint: .primary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 20)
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
        VStack(spacing: 6) {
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
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "waveform.path.ecg")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Theme.accent)
                    Text("听歌报告")
                        .font(AppFont.font(size: 16, weight: .bold))
                        .foregroundStyle(.primary)
                    Text("本周")
                        .font(AppFont.font(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                reportCardBody
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background { profileCardGlass }
            // 整卡登记为 zoom 源（#125）：点按形变展开到
            // 完整报告页，与点歌单进详情同口径。
            .libraryZoomSource(Destination.listeningReport.zoomSourceID)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 16)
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
            HStack(spacing: 10) {
                ProgressView()
                Text("正在生成本周报告…")
                    .font(AppFont.font(.subheadline))
                    .foregroundStyle(.secondary)
            }
        } else if reportFailed {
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
            HStack(alignment: .center, spacing: 18) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(reportDurationText)
                        .font(AppFont.font(size: 30, weight: .bold, design: .rounded))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                    Text("本周听歌（按官方记录估算）")
                        .font(AppFont.font(size: 11))
                        .foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(reportTopArtists.enumerated()), id: \.offset) { _, artist in
                        HStack(spacing: 6) {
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
                Spacer(minLength: 0)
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
    private func loadReport() async {
        reportSettled = false
        reportFailed = false
        guard activeProfilePlatform == .wy, account.isLoggedIn,
              let uid = account.profile?.userId else {
            reportSettled = true
            return
        }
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
        let entries = profilePlaylistEntries
        return VStack(alignment: .leading, spacing: 4) {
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
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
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
                                        .padding(6)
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
    private var profilePlaylistEntries: [ProfilePlaylistEntry] {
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
        if let gid = item.cloudGID {
            return .accountPlaylist(AccountPlaylistRoute(
                platform: .kg, id: gid, name: item.name,
                coverURL: item.coverURL, trackCount: item.trackCount))
        }
        if item.source == .wy, let id = Int(item.id) { return .playlist(id) }
        return .lxPlaylist(source: item.source, id: item.id)
    }

    private func favoriteDestination(_ item: FavoriteCollection) -> Destination? {
        switch item.source.lowercased() {
        case "wy", "163", "netease", "neteasecloudmusic", "cloudmusic":
            return Int(item.providerID).map { Destination.playlist($0) }
        case "kg", "kugou":
            return .lxPlaylist(source: .kg, id: item.providerID)
        case "tx", "qq", "qqmusic", "qq-music":
            return .lxPlaylist(source: .tx, id: item.providerID)
        case "sd", "soda", "qishui":
            return .lxPlaylist(source: .sd, id: item.providerID)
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
            case .tx:
                return (try? await LXCatalogService.playlistDetail(source: .tx, id: summary.id))?.tracks ?? []
            case .kg:
                guard let cookie = await KugouSessionStore.shared.cookieWithDevice()
                        ?? KugouSessionStore.shared.cookie else { return [] }
                let songs = (try? await KugouAPI.shared.cloudPlaylistSongs(id: summary.id, cookie: cookie)) ?? []
                return songs.compactMap { AccountPlaylistsView.kugouTrack($0) }
            case .sd:
                guard let credential = QishuiSessionStore.shared.credential else { return [] }
                return (try? await QishuiCatalogService.playlistDetail(
                    id: summary.id, ownerId: summary.ownerId, limit: 1000,
                    credential: credential))?.tracks ?? []
            case .aggregate:
                return []
            }
        case .official(let item):
            switch item.source {
            case .wy:
                guard let id = Int(item.id) else { return [] }
                return (try? await NeteaseAPI.playlistDetail(id: id))?.playlist.tracks ?? []
            case .tx:
                return (try? await LXCatalogService.playlistDetail(source: .tx, id: item.id))?.tracks ?? []
            case .kg:
                if let gid = item.cloudGID,
                   let cookie = await KugouSessionStore.shared.cookieWithDevice()
                       ?? KugouSessionStore.shared.cookie {
                    let songs = (try? await KugouAPI.shared.cloudPlaylistSongs(id: gid, cookie: cookie)) ?? []
                    return songs.compactMap { AccountPlaylistsView.kugouTrack($0) }
                }
                return (try? await LXCatalogService.playlistDetail(source: .kg, id: item.id))?.tracks ?? []
            case .sd:
                guard let credential = QishuiSessionStore.shared.credential else { return [] }
                return (try? await QishuiCatalogService.playlistDetail(
                    id: item.id, limit: 1000, credential: credential))?.tracks ?? []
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
        let entries = followedArtistEntries
        return VStack(alignment: .leading, spacing: 4) {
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
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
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

    private var followedArtistEntries: [FollowedArtistEntry] {
        FollowedArtistEntry.merged(
            platform: activeProfilePlatform,
            official: officialCollections?.artists ?? [],
            favoriteItems: favorites.items,
            recentNames: playback.recentArtistNames)
    }

    /// 横滑数据加载：官方收藏（歌单+歌手同批）与报告
    /// 并行；切平台由 platformHome 的 id 重建触发重跑，
    /// 代次守卫防旧平台结果回写。
    @MainActor
    private func loadRails() async {
        let platform = activeProfilePlatform
        railsSettled = false
        officialCollections = nil
        async let report: Void = loadReport()
        if OfficialCollectionsService.hasOfficialAccount(platform),
           OfficialCollectionsService.isLoggedIn(platform) {
            let loaded = try? await OfficialCollectionsService.loadCollections(platform: platform)
            guard activeProfilePlatform == platform else { return }
            officialCollections = loaded
        }
        _ = await report
        guard activeProfilePlatform == platform else { return }
        railsSettled = true
    }

}
/// 「我的」页沉浸背景明暗的共享状态（#125）：背景层写入、
/// 页面前景与 TabView 层迷你栏同读，保证两处翻转同源
/// 同步（同一 ArtworkPalette 亮度判定、同一 0.60 阈值）。
@MainActor
final class ProfileBackdropLightState: ObservableObject {
    static let shared = ProfileBackdropLightState()
    @Published var isLight = false
}

/// 「我的」页全屏沉浸背景（#123）：以当前歌曲封面为整页
/// 背景，复用详情页融合背景（封面模糊铺满 + 取色渐变 +
/// 融合罩，种子图先画、主图分档解码 1024）。背景层自成
/// 子树观察播放快照：切歌只重绘背景，内容层不陪跑；
/// 明暗判定来自 ArtworkPalette 对封面小图的真实平均
/// 亮度（brightness > 0.60 为浅），经 isLight 回报页面
/// 翻转前景色。无当前歌曲时回退当前平台头像，头像也
/// 没有时融合背景自带中性渐变兜底。
private struct MyProfileImmersiveBackground: View {
    let fallbackAvatarURL: URL?
    @Binding var isLight: Bool
    @ObservedObject private var playback = PlaybackSnapshot.shared

    private var imageURL: URL? {
        playback.currentTrack?.album.picUrl?.resizedImageURL(1024) ?? fallbackAvatarURL
    }

    var body: some View {
        ArtistFusedBackground(imageURL: imageURL, isLight: $isLight)
            .animation(.easeInOut(duration: 0.5), value: imageURL)
    }
}

/// 完整听歌报告页（Destination.listeningReport）：报告卡
/// 点按进入，内容与原「我的」页内嵌报告同一份
/// ListeningReportContent（本机听歌记录口径不变）。
struct ListeningReportPage: View {
    @ObservedObject private var stats = ListeningStatsStore.shared

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                if stats.totalPlayCount == 0 {
                    Text("还没有听歌记录，听几首歌后这里会生成你的报告")
                        .font(AppFont.font(.subheadline))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                        .background(Color(.secondarySystemGroupedBackground),
                                    in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .padding(.horizontal, 16)
                } else {
                    ListeningReportContent(horizontalPadding: 16)
                }
                PlayerClearanceSpacer()
            }
            .padding(.top, 12)
        }
        .detailSoftTopScrollEdge()
        .navigationTitle("听歌报告")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct ListeningRibbon: View {
    let days: [(label: String, minutes: Double)]
    @Binding var selected: Int?
    var endDate: Date = Calendar.current.startOfDay(for: Date())

    private let calendar = Calendar.current
    private let cellHeight: CGFloat = 30
    private let cellSpacing: CGFloat = 5
    private let weekdaySymbols = ["一", "二", "三", "四", "五", "六", "日"]

    var body: some View {
        let peak = max(days.map(\.minutes).max() ?? 1, 1)
        // 近三天 / 近七天用柱状，柱少时数值看得清；
        // 一个月和自选区间天数多，改用按周排列的小方格日历。
        let dense = days.count > 10
        VStack(alignment: .leading, spacing: 14) {
            if dense {
                calendarHeatGrid(peak: peak)
            } else {
                barChart(peak: peak)
            }
            footer(peak: peak, dense: dense)
        }
    }

    private func barChart(peak: Double) -> some View {
        HStack(alignment: .bottom, spacing: 8) {
            ForEach(Array(days.enumerated()), id: \.offset) { index, day in
                let ratio = peak > 0 ? min(day.minutes / peak, 1) : 0
                let active = selected == index
                VStack(spacing: 8) {
                    Group {
                        if day.minutes > 0 {
                            Text(ListeningRibbon.shortDuration(day.minutes))
                                .font(AppFont.font(size: 9, weight: .semibold, design: .rounded))
                                .foregroundStyle(active ? Theme.accent : .secondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.6)
                        } else {
                            Color.clear
                        }
                    }
                    .frame(height: 11)
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: day.minutes > 0
                                    ? [Theme.accent.opacity(active ? 1 : 0.78), Theme.accent.opacity(active ? 0.55 : 0.28)]
                                    : [Color.primary.opacity(0.08), Color.primary.opacity(0.04)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                        .frame(height: max(8, 92 * ratio))
                        .shadow(color: active ? Theme.accent.opacity(0.28) : .clear, radius: 8, y: 3)
                        .overlay {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(Color.white.opacity(active ? 0.28 : 0.08), lineWidth: 1)
                        }
                    Text(day.label)
                        .font(AppFont.font(size: 10, weight: active ? .semibold : .medium))
                        .foregroundStyle(active ? .primary : .secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
                .onTapGesture {
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) {
                        selected = active ? nil : index
                    }
                }
                .accessibilityLabel("\(day.label) \(Int(day.minutes)) 分钟")
            }
        }
        .frame(height: 132, alignment: .bottom)
    }

    /// 按周排列的日期热力历：顶部标注区间与星期，每格自带日期与时长。
    private func calendarHeatGrid(peak: Double) -> some View {
        let blanks = Array(repeating: -1, count: leadingBlanks)
        let cells = blanks + Array(days.indices)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(rangeText)
                    .font(AppFont.font(.footnote, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Spacer(minLength: 8)
                legend
            }
            HStack(spacing: cellSpacing) {
                ForEach(weekdaySymbols, id: \.self) { symbol in
                    Text(symbol)
                        .font(AppFont.font(size: 10, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity)
                }
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: cellSpacing), count: 7),
                      spacing: cellSpacing) {
                ForEach(Array(cells.enumerated()), id: \.offset) { _, index in
                    if index < 0 {
                        Color.clear.frame(height: cellHeight)
                    } else {
                        heatCell(index: index, peak: peak)
                    }
                }
            }
        }
    }

    private func heatCell(index: Int, peak: Double) -> some View {
        let day = days[index]
        let ratio = peak > 0 ? min(day.minutes / peak, 1) : 0
        let active = selected == index
        return VStack(spacing: 1) {
            Text("\(calendar.component(.day, from: date(at: index)))")
                .font(AppFont.font(size: 10, weight: .semibold, design: .rounded))
                .foregroundStyle(day.minutes > 0 ? Color.white.opacity(0.82) : Color.secondary)
                .monospacedDigit()
            Text(day.minutes > 0 ? ListeningRibbon.shortDuration(day.minutes) : "–")
                .font(AppFont.font(size: 9, weight: .bold, design: .rounded))
                .foregroundStyle(day.minutes > 0 ? Color.white.opacity(0.95) : Color.secondary.opacity(0.5))
                .lineLimit(1)
                .minimumScaleFactor(0.55)
        }
        .frame(maxWidth: .infinity)
        .frame(height: cellHeight)
        .background {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(day.minutes > 0
                      ? AnyShapeStyle(Theme.accent.opacity(0.16 + 0.72 * ratio))
                      : AnyShapeStyle(Color.primary.opacity(0.055)))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(active ? Theme.accent : Color.primary.opacity(0.06),
                              lineWidth: active ? 2 : 1)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                selected = active ? nil : index
            }
        }
        .accessibilityLabel("\(dateLabel(index)) \(Int(day.minutes)) 分钟")
    }

    private var legend: some View {
        HStack(spacing: 3) {
            Text("少")
                .font(AppFont.font(size: 9, weight: .medium))
                .foregroundStyle(.tertiary)
            ForEach([0.18, 0.44, 0.70, 0.92], id: \.self) { level in
                RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                    .fill(Theme.accent.opacity(level))
                    .frame(width: 10, height: 10)
            }
            Text("多")
                .font(AppFont.font(size: 9, weight: .medium))
                .foregroundStyle(.tertiary)
        }
    }

    /// 下方说明：加粗主文案 + 辅助行，替代原先的小号灰字。
    private func footer(peak: Double, dense: Bool) -> some View {
        HStack(alignment: .center, spacing: 10) {
            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                .fill(Theme.accent.opacity(0.85))
                .frame(width: 3, height: 32)
            VStack(alignment: .leading, spacing: 2) {
                if let selected, days.indices.contains(selected) {
                    Text(dateLabel(selected))
                        .font(AppFont.font(.subheadline, weight: .semibold))
                    Text(ListeningRibbon.duration(days[selected].minutes)
                         + (peak > 0 ? " · 占本区间最高 \(Int((days[selected].minutes / peak * 100).rounded()))%" : ""))
                        .font(AppFont.font(.footnote))
                        .foregroundStyle(.secondary)
                } else {
                    Text(dense ? "颜色越深，当天听得越久" : "柱高代表当天听了多久")
                        .font(AppFont.font(.subheadline, weight: .semibold))
                    Text(dense ? "轻点任意方格查看当天日期与时长" : "轻点任意柱子查看具体时长")
                        .font(AppFont.font(.footnote))
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color.primary.opacity(0.04),
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var leadingBlanks: Int {
        guard let first = days.indices.first else { return 0 }
        // Calendar 的 weekday 从周日=1 开始，这里换算成「周一为第一列」。
        let weekday = calendar.component(.weekday, from: date(at: first))
        return (weekday + 5) % 7
    }

    private func date(at index: Int) -> Date {
        let back = days.count - 1 - index
        return calendar.date(byAdding: .day, value: -back, to: endDate) ?? endDate
    }

    private func dateLabel(_ index: Int) -> String {
        let date = date(at: index)
        let month = calendar.component(.month, from: date)
        let day = calendar.component(.day, from: date)
        let weekday = calendar.component(.weekday, from: date)
        let names = ["周日", "周一", "周二", "周三", "周四", "周五", "周六"]
        return "\(month)月\(day)日 \(names[(weekday - 1) % 7])"
    }

    private static let rangeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M月d日"
        return formatter
    }()

    private var rangeText: String {
        guard !days.isEmpty else { return "" }
        let start = date(at: 0)
        let end = date(at: days.count - 1)
        let formatter = Self.rangeFormatter
        if calendar.isDate(start, equalTo: end, toGranularity: .month) {
            return "\(formatter.string(from: start)) – \(calendar.component(.day, from: end))日"
        }
        return "\(formatter.string(from: start)) – \(formatter.string(from: end))"
    }

    static func shortDuration(_ minutes: Double) -> String {
        if minutes >= 60 {
            return String(format: "%.1fh", minutes / 60)
        }
        return "\(Int(minutes.rounded()))m"
    }

    static func duration(_ minutes: Double) -> String {
        let total = max(0, Int((minutes * 60).rounded()))
        let hours = total / 3600
        let mins = (total % 3600) / 60
        if hours > 0 { return "\(hours)小时\(mins)分" }
        return "\(mins)分钟"
    }
}

private enum ListeningBlockSpan { case threeDays, week, month, custom }

/// 听歌报告内容（累计时长、播放/连续/今日/日均/近 7 天/
/// 最久一天瓷砖、聆听分布色带）：「我的」页内嵌分区呈现。
private struct ListeningReportContent: View {
    var horizontalPadding: CGFloat = 16

    @ObservedObject private var stats = ListeningStatsStore.shared
    @State private var selectedDay: Int?
    @State private var blockSpan: ListeningBlockSpan = .week
    @State private var blockStart = Calendar.current.date(byAdding: .day, value: -7, to: Date()) ?? Date()
    @State private var blockEnd = Date()
    @State private var showBlockRange = false

    var body: some View {
            VStack(spacing: 0) {
                VStack(spacing: 6) {
                    Text(stats.formattedDuration)
                        .font(AppFont.font(size: 34, weight: .bold, design: .rounded))
                    Text("累计听歌")
                        .font(AppFont.font(.subheadline))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 22)

                VStack(spacing: 10) {
                    HStack(spacing: 10) {
                        reportTile("播放", "\(stats.totalPlayCount)", "play.fill", wide: true)
                        reportTile("连续", "\(stats.streakDays) 天", "flame")
                    }
                    HStack(spacing: 10) {
                        reportTile("今日", minutesText(todayMinutes), "sun.max")
                        reportTile("日均", minutesText(averageMinutes), "chart.bar")
                    }
                    HStack(spacing: 10) {
                        reportTile("近 7 天", minutesText(weekMinutes), "calendar", wide: true)
                        reportTile("最久一天", minutesText(peakMinutes), "star")
                    }
                }
                .padding(.horizontal, horizontalPadding)
                .padding(.top, 8)

                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Text("聆听分布")
                            .font(AppFont.font(.headline, weight: .semibold))
                        Spacer()
                        Menu {
                            Button("近三天") { blockSpan = .threeDays }
                            Button("近七天") { blockSpan = .week }
                            Button("近一个月") { blockSpan = .month }
                            Button("自选区间") {
                                blockSpan = .custom
                                showBlockRange = true
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text(blockTitle)
                                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                            }
                            .font(AppFont.font(.caption, weight: .semibold))
                            .foregroundStyle(.secondary)
                        }
                    }
                    ListeningRibbon(days: blockDays, selected: $selectedDay, endDate: blockEndDay)
                }
                .padding(.horizontal, horizontalPadding)
                .padding(.vertical, 16)
            }
        .sheet(isPresented: $showBlockRange) {
            NavigationStack {
                Form {
                    DatePicker("开始", selection: $blockStart, displayedComponents: .date)
                    DatePicker("结束", selection: $blockEnd, displayedComponents: .date)
                }
                .navigationTitle("自选区间")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .background(FullScreenPopGestureInstaller())
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { showBlockRange = false }
                    }
                }
            }
            .presentationDetents([.medium])
        }
    }

    private func reportTile(_ title: String, _ value: String, _ symbol: String, wide: Bool = false) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Theme.accent)
                .frame(width: 30, height: 30)
                .background(Theme.accent.opacity(0.12), in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text(value)
                    .font(AppFont.font(size: wide ? 20 : 16, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                Text(title)
                    .font(AppFont.font(.caption2))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 12)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }



    private var blockTitle: String {
        switch blockSpan {
        case .threeDays: return "近三天"
        case .week: return "近七天"
        case .month: return "近一个月"
        case .custom: return "自选区间"
        }
    }

    private var blockEndDay: Date {
        let calendar = Calendar.current
        return calendar.startOfDay(for: blockSpan == .custom ? max(blockStart, blockEnd) : Date())
    }

    private var blockDays: [(label: String, minutes: Double)] {
        let calendar = Calendar.current
        let symbols = ["日", "一", "二", "三", "四", "五", "六"]
        let end = blockEndDay
        let count: Int
        switch blockSpan {
        case .threeDays: count = 3
        case .week: count = 7
        case .month: count = 30
        case .custom:
            let start = calendar.startOfDay(for: min(blockStart, blockEnd))
            count = min(max(calendar.dateComponents([.day], from: start, to: end).day ?? 0, 0) + 1, 42)
        }
        return (0..<count).map { offset in
            let date = calendar.date(byAdding: .day, value: -(count - 1 - offset), to: end) ?? end
            let weekday = calendar.component(.weekday, from: date) - 1
            let label = count <= 7 ? symbols[weekday] : "\(calendar.component(.day, from: date))"
            return (label, stats.minutes(on: date))
        }
    }

    private var week: [(label: String, minutes: Double)] { stats.lastSevenDays() }
    private var weekMinutes: Double { week.reduce(0) { $0 + $1.minutes } }
    private var todayMinutes: Double { week.last?.minutes ?? 0 }
    private var averageMinutes: Double { week.isEmpty ? 0 : weekMinutes / Double(week.count) }
    private var peakMinutes: Double { week.map(\.minutes).max() ?? 0 }


    private func minutesText(_ minutes: Double) -> String {
        let total = Int(minutes.rounded())
        if total >= 60 { return "\(total / 60)小时\(total % 60)分" }
        return "\(total)分钟"
    }

}

/// Light/dark toggle. The change is revealed with a circle that grows from
/// the button over a snapshot of the previous appearance.
struct ThemeRevealButton: View {
    @EnvironmentObject private var settings: SettingsManager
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

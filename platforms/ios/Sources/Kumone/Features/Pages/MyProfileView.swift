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
    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var qqMusic: QQMusicSessionStore
    @EnvironmentObject private var kugou: KugouSessionStore
    @ObservedObject private var qishui = QishuiSessionStore.shared
    @StateObject private var moumusicServer = MoumusicServerStore.shared
    @State private var showSettings = false
    @State private var moreRoute: ProfileMoreRoute?
    @State private var showMoreExpanded = false
    @State private var showMoumusicAdminLogin = false
    @State private var showMoumusicAdminUsers = false
    @State private var showQQMusicLogin = false
    @State private var showKugouLogin = false
    @State private var showQishuiLogin = false
    @State private var showMoumusicProfileEditor = false
    @State private var previewImage: PreviewImage?
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var appearance = ProfileAppearanceStore.shared
    @ObservedObject private var stats = ListeningStatsStore.shared
    @State private var signedInTarget: SignedInTarget?
    @State private var showAccountPlaylists = false
    /// Per-platform header counts loaded with the playlist APIs, so
    /// the header 歌单 number matches the account's real playlists.
    /// Missing = not loaded / failed.
    @State private var headerPlaylistCounts: [LXCatalogPlatform: Int] = [:]
    @State private var headerLikedCounts: [LXCatalogPlatform: Int] = [:]
    private enum SignedInTarget: String, Identifiable { case qq, kugou; var id: String { rawValue } }
    private enum ProfileMoreRoute: String, Identifiable, Hashable {
        case rank, report
        var id: String { rawValue }
    }


    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                // 平台切换入口在搜索页与本页账号区；切换后强制重建整段主页，
                // 避免 SwiftUI 复用上一平台的歌单/头像状态，
                // 出现「已经是新平台但还显示旧歌单」。
                platformHome
                    .id(activeProfilePlatform.rawValue)
                PlayerClearanceSpacer()
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
        }
        // 自绘大标题头：标题贴状态栏下方（原顶栏按钮行位），
        // 右上账号/深浅/设置玻璃胶囊保留在大标题行与折叠栏；
        // 滚动折叠为居中小标题栏。
        .tabRootHeader(title: "我的") {
            profileHeaderCapsule
        }
        .scrollIndicators(.hidden)
        .task {
            _ = await moumusicServer.start()
            await DeviceReporter.shared.reportHeartbeat()
        }
        .onAppear {
            // 回到「我的」根部（从设置页退出也走这里）：恢复底栏。
            BottomDockVisibilityStore.shared.setSettingsActive(false)
        }
        .fullScreenCover(item: $previewImage) { image in
            ImagePreviewViewer(image: image)
        }
        .sheet(isPresented: $showSettings) {
            SettingsSheetView()
        }
        .sheet(isPresented: $showMoumusicAdminLogin) {
            MoumusicAdminLoginView()
                .environmentObject(moumusicServer)
        }
        .sheet(isPresented: $showMoumusicAdminUsers) {
            MoumusicAdminUsersView()
                .environmentObject(moumusicServer)
        }
        .sheet(isPresented: $showQQMusicLogin) {
            QQMusicLoginSheet()
                .environmentObject(qqMusic)
        }
        .sheet(isPresented: $showKugouLogin) {
            KugouLoginSheet()
                .environmentObject(kugou)
        }
        .sheet(isPresented: $showQishuiLogin) {
            QishuiLoginSheet()
        }
        .navigationDestination(isPresented: $showAccountPlaylists) {
            AccountPlaylistsView()
        }
        .sheet(item: $signedInTarget) { target in
            switch target {
            case .qq:
                PlatformAccountPage(platform: .tx).environmentObject(qqMusic).environmentObject(kugou).environmentObject(player)
            case .kugou:
                PlatformAccountPage(platform: .kg).environmentObject(qqMusic).environmentObject(kugou).environmentObject(player)
            }
        }
        .sheet(isPresented: $showMoumusicProfileEditor) {
            MoumusicProfileEditorView()
                .environmentObject(moumusicServer)
        }
    }





    /// 右上角玻璃胶囊：账号与平台、深浅切换、设置同处一个
    /// 液态玻璃胶囊（原系统工具栏三件套的自绘等价物），在
    /// 大标题行与折叠小标题栏各一份、交叉淡入。账号入口
    /// 目的地与设置页账号卡一致（Destination.accountSync）。
    private var profileHeaderCapsule: some View {
        HStack(spacing: 4) {
            NavigationLink(value: Destination.accountSync) {
                Image(systemName: "person.2.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .frame(width: 40, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("账号与平台")
            ThemeRevealButton()
                .font(.system(size: 16, weight: .semibold))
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

    /// 头像右下角的平台切换小球：静止时显示当前平台标识，
    /// 点击展开四平台菜单（图标在前文字在后、无对勾、选中
    /// 加粗，顺序网易云/QQ/酷狗/汽水），点哪个切到哪个，
    /// 账号信息随 activeProfilePlatform 同步切换（整段主页
    /// 以平台为 id 重建，数据不会串台）。
    private var avatarPlatformBall: some View {
        Menu {
            ForEach(LXCatalogPlatform.switcherCases) { platform in
                let selected = isActiveProfilePlatform(platform)
                Button {
                    selectProfilePlatform(platform)
                } label: {
                    Label {
                        Text(platform.displayName)
                            .font(.body.weight(selected ? .bold : .regular))
                    } icon: {
                        PlatformGlyph(platform: platform, size: 20)
                            .foregroundStyle(.primary)
                    }
                }
            }
        } label: {
            PlatformGlyph(platform: activeProfilePlatform, size: 17)
                .foregroundStyle(.primary)
                .frame(width: 32, height: 32)
                .contentShape(Circle())
                .artistGlass(interactive: true, in: Circle())
        }
        .accessibilityLabel("切换音乐平台，当前\(activeProfilePlatform.displayName)")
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
            if qishui.isLoggedIn {
                QishuiAccountLibrary()
            }
        default:
            MouGlassCard {
                Text("\(activeProfilePlatform.displayName) 还没有个人主页，下面这些是本机记录。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        // 歌单统一在资料库 tab 管理，本页不再列分区歌单；
        // 原分区位置改放听歌报告，内容直接内嵌呈现。
        quickLinks
        listeningReportSection
    }

    private var neteaseProfile: some View {
        VStack(alignment: .leading, spacing: 14) {
            // 账号信息平铺在页面背景上，不套液态玻璃卡片。
            VStack(spacing: 10) {
                    HStack(alignment: .center, spacing: 18) {
                        VStack(spacing: 22) {
                            NavigationLink(value: Destination.neteaseSocial(uid: account.profile?.userId ?? 0, kind: .follows)) {
                                profileCount("关注", account.profile?.follows ?? 0)
                            }.buttonStyle(.plain)
                            NavigationLink { NeteaseAccountPlaylistsView() } label: {
                                profileCount("歌单", account.userPlaylists.count)
                            }.buttonStyle(.plain)
                        }
                        .frame(maxWidth: .infinity)

                        CachedAsyncImage(url: account.profile?.avatarUrl?.resizedImageURL(384)) {
                            Image(systemName: "person.crop.circle.fill")
                                .resizable().scaledToFit().foregroundStyle(.secondary)
                        }
                        .frame(width: 100, height: 100)
                        .clipShape(Circle())
                        .overlay(Circle().strokeBorder(.white.opacity(0.65), lineWidth: 3))
                        .shadow(color: .black.opacity(0.18), radius: 12, y: 5)
                        .contentShape(Circle())
                        .onTapGesture { previewAvatar() }
                        .overlay(alignment: .bottomTrailing) {
                            avatarPlatformBall
                                .offset(x: 5, y: 5)
                        }

                        VStack(spacing: 22) {
                            NavigationLink(value: Destination.neteaseSocial(uid: account.profile?.userId ?? 0, kind: .fans)) {
                                profileCount("粉丝", account.profile?.followeds ?? 0)
                            }.buttonStyle(.plain)
                            NavigationLink { ListeningRankView() } label: {
                                profileCount("听歌", account.profile?.listenSongs ?? 0)
                            }.buttonStyle(.plain)
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .padding(.vertical, 16)

                    HStack(spacing: 6) {
                        Text(account.profile?.nickname ?? "未登录网易云")
                            .font(.title3.weight(.bold))
                            .lineLimit(1)
                        if let level = account.profile?.level, level > 0 {
                            Text("Lv.\(level)")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(Theme.accent)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Theme.accent.opacity(0.14), in: Capsule())
                        }
                    }

                    if account.profile?.hasActiveVIP == true {
                        ProfileCardMembershipBadge(title: account.vipLabel ?? "黑胶 VIP")
                    } else {
                        Text(account.isLoggedIn ? (account.vipLabel ?? "非会员") : "登录后同步歌单和收藏")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if let signature = account.profile?.signature, !signature.isEmpty {
                        Text(signature)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .lineLimit(3)
                    }

                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
        }
        .task {
            guard account.isLoggedIn else { return }
            await account.refreshLibrary()
        }
    }

    // MARK: - Unified platform profile header

    /// One header slot: a real metric label plus its count.
    /// nil renders "—" — the layout skeleton stays, no fake numbers.
    private struct HeaderSlot {
        let label: String
        let value: Int?
    }

    /// The NetEase header layout, shared by every platform: avatar
    /// centered, two counts on each side (top-leading / bottom-leading /
    /// top-trailing / bottom-trailing), nickname + level capsule below,
    /// then the membership badge (or a plain membership line). The
    /// NetEase header above stays untouched as the reference layout.
    @ViewBuilder
    private func platformProfileHeader(
        name: String?,
        avatar: String?,
        platform: LXCatalogPlatform,
        title: String,
        loggedIn: Bool,
        level: Int,
        membershipBadge: String?,
        membershipText: String?,
        topLeading: HeaderSlot,
        bottomLeading: HeaderSlot,
        topTrailing: HeaderSlot,
        bottomTrailing: HeaderSlot,
        caption: String? = nil,
        statsLink: LXCatalogPlatform? = nil,
        avatarAction: @escaping () -> Void,
        login: @escaping () -> Void
    ) -> some View {
        // 账号信息平铺在页面背景上，不套液态玻璃卡片。
        VStack(spacing: 10) {
            headerStatsRow(avatar: avatar, platform: platform, loggedIn: loggedIn,
                           topLeading: topLeading, bottomLeading: bottomLeading,
                           topTrailing: topTrailing, bottomTrailing: bottomTrailing,
                           statsLink: statsLink, avatarAction: avatarAction)

            HStack(spacing: 6) {
                Text(loggedIn ? (name ?? title) : "未登录\(title)")
                    .font(.title3.weight(.bold))
                    .lineLimit(1)
                if loggedIn, level > 0 {
                    Text("Lv.\(level)")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(Theme.accent)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Theme.accent.opacity(0.14), in: Capsule())
                }
            }

            if loggedIn, let membershipBadge {
                ProfileCardMembershipBadge(title: membershipBadge)
            } else if let membershipText {
                Text(membershipText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let caption {
                Text(caption)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // 已登录不再显示「重新登录」按钮；重新登录与退出登录
            // 统一在设置「账号与平台」的平台账号分区内管理。
            if !loggedIn {
                Button(action: login) {
                    Label("登录\(title)", systemImage: "person.badge.plus")
                        .font(.system(size: 12.5, weight: .semibold))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 7)
                        .background(.primary.opacity(0.06), in: Capsule())
                }
                .buttonStyle(.pressable)
                .accessibilityLabel("登录\(title)")
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 4)
    }

    private func headerStatsRow(
        avatar: String?,
        platform: LXCatalogPlatform,
        loggedIn: Bool,
        topLeading: HeaderSlot,
        bottomLeading: HeaderSlot,
        topTrailing: HeaderSlot,
        bottomTrailing: HeaderSlot,
        statsLink: LXCatalogPlatform?,
        avatarAction: @escaping () -> Void
    ) -> some View {
        HStack(alignment: .center, spacing: 18) {
            // Slot columns link to the platform status page (QQ/Kugou,
            // as before); the avatar stays outside the links so its own
            // tap (preview / account page) keeps working.
            slotColumn(top: topLeading, bottom: bottomLeading, statsLink: statsLink)

            Group {
                if loggedIn, let avatar {
                    CachedAsyncImage(url: avatar.resizedImageURL(384)) {
                        PlatformMarkPlaceholder(platform: platform, size: 100)
                    }
                } else {
                    PlatformMarkPlaceholder(platform: platform, size: 100)
                }
            }
            .frame(width: 100, height: 100)
            .clipShape(Circle())
            .overlay(Circle().strokeBorder(.white.opacity(0.65), lineWidth: 3))
            .shadow(color: .black.opacity(0.18), radius: 12, y: 5)
            .contentShape(Circle())
            .onTapGesture { avatarAction() }
            .overlay(alignment: .bottomTrailing) {
                avatarPlatformBall
                    .offset(x: 5, y: 5)
            }

            slotColumn(top: topTrailing, bottom: bottomTrailing, statsLink: statsLink)
        }
        .padding(.vertical, 16)
    }

    @ViewBuilder
    private func slotColumn(top: HeaderSlot, bottom: HeaderSlot, statsLink: LXCatalogPlatform?) -> some View {
        let column = VStack(spacing: 22) {
            headerSlot(top)
            headerSlot(bottom)
        }
        .frame(maxWidth: .infinity)
        if let statsLink {
            NavigationLink {
                ProviderProfileStatusView(platform: statsLink)
            } label: {
                column
            }
            .buttonStyle(.plain)
        } else {
            column
        }
    }

    private func headerSlot(_ slot: HeaderSlot) -> some View {
        VStack(spacing: 4) {
            Text(slot.value.map(Self.groupedCount) ?? "—")
                .font(.system(size: 20, weight: .bold, design: .rounded))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(slot.label)
                .font(.caption)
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
        platformProfileHeader(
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
            topLeading: HeaderSlot(label: "关注", value: qqMusic.follows),
            bottomLeading: HeaderSlot(label: "歌单", value: headerPlaylistCounts[.tx]),
            topTrailing: HeaderSlot(label: "粉丝", value: qqMusic.fans),
            bottomTrailing: qqMusic.listenSongs != nil
                ? HeaderSlot(label: "听歌", value: qqMusic.listenSongs)
                : HeaderSlot(label: "喜欢", value: headerLikedCounts[.tx]),
            statsLink: .tx,
            avatarAction: { previewAvatar(urlString: qqMusic.avatarURL, title: qqMusic.profileName ?? "QQ 音乐") },
            login: { showQQMusicLogin = true }
        )
        .task(id: headerLoadKey(.tx)) { await loadHeaderCounts(.tx) }
    }

    private var kugouProfile: some View {
        platformProfileHeader(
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
            topLeading: HeaderSlot(label: "关注", value: kugou.follows),
            bottomLeading: HeaderSlot(label: "歌单", value: headerPlaylistCounts[.kg]),
            topTrailing: HeaderSlot(label: "粉丝", value: kugou.fans),
            bottomTrailing: kugou.listenSongs != nil
                ? HeaderSlot(label: "听歌", value: kugou.listenSongs)
                : HeaderSlot(label: "喜欢", value: headerLikedCounts[.kg]),
            statsLink: .kg,
            avatarAction: { previewAvatar(urlString: kugou.avatarURL, title: kugou.profileName ?? "酷狗音乐") },
            login: { showKugouLogin = true }
        )
        .task(id: headerLoadKey(.kg)) { await loadHeaderCounts(.kg) }
    }

    private var qishuiProfile: some View {
        platformProfileHeader(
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
            topLeading: HeaderSlot(label: "关注", value: qishui.follows),
            bottomLeading: HeaderSlot(label: "歌单", value: headerPlaylistCounts[.sd]),
            topTrailing: HeaderSlot(label: "粉丝", value: qishui.fans),
            bottomTrailing: HeaderSlot(label: "喜欢", value: headerLikedCounts[.sd]),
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
            if let summaries = await summaries {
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
            if let summaries = await summaries {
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
            if let summaries = await summaries {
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

    private func profileCount(_ title: String, _ value: Int) -> some View {
        VStack(spacing: 4) {
            Text("\(value)")
                .font(.system(size: 20, weight: .bold, design: .rounded))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    /// 功能入口：三个原生液态玻璃小球，居中排在账号信息下方。
    /// 顺序：红心歌曲、最近播放、更多（其余功能收进「更多」展开）。
    /// 收藏数据已迁资料库 tab，本页不再留收藏入口。
    private var quickLinks: some View {
        VStack(spacing: 12) {
            HStack(spacing: 0) {
                profileBall("红心歌曲", icon: "heart.fill", tint: .pink, destination: .likedSongs)
                Spacer(minLength: 0)
                profileBall("最近播放", icon: "clock.fill", tint: .orange, destination: .recents)
                Spacer(minLength: 0)
                moreBall
            }
            .frame(maxWidth: 360)
            .frame(maxWidth: .infinity)

            if showMoreExpanded {
                moreExpandedCard
            }
        }
        .navigationDestination(item: $moreRoute) { route in
            switch route {
            case .rank: ListeningRankView()
            case .report: ListeningReportView()
            }
        }
    }

    /// 听歌报告分区：原分区歌单位置改放听歌报告，内容直接
    /// 内嵌呈现（与完整报告页同一份 ListeningReportContent）。
    /// 区头只留标题（箭头入口与「查看全部」已删，报告就在
    /// 本页看）。无听歌记录时诚实空态，不编数。
    private var listeningReportSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "waveform.path.ecg")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                    .frame(width: 28, height: 28)
                Text("听歌报告")
                    .font(.system(size: 19, weight: .bold))
                    .foregroundStyle(.primary)
                Spacer(minLength: 8)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("听歌报告")

            if stats.totalPlayCount == 0 {
                Text("还没有听歌记录，听几首歌后这里会生成你的报告")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                    .background(Color(.secondarySystemGroupedBackground),
                                in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            } else {
                ListeningReportContent(horizontalPadding: 0)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func profileBall(_ title: String, icon: String, tint: Color, destination: Destination) -> some View {
        NavigationLink(value: destination) {
            profileBallLabel(title, tint: tint) {
                Image(systemName: icon)
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 68, height: 68)
                    .libraryZoomSource(destination.zoomSourceID)
            }
        }
        .buttonStyle(.plain)
    }

    private func profileBallLabel<Icon: View>(_ title: String, tint: Color,
                                              @ViewBuilder icon: () -> Icon) -> some View {
        VStack(spacing: 6) {
            icon()
                .frame(width: 68, height: 68)
                .artistGlass(interactive: true, in: Circle())
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .contentShape(Rectangle())
    }

    /// 第四个小球「更多」：iOS 26 上用原生 Menu 从小球液态形变展开
    /// （与详情页 … 菜单同款）；旧系统点按展开下方玻璃卡。
    @ViewBuilder
    private var moreBall: some View {
        if #available(iOS 26.0, *) {
            Menu {
                Button { moreRoute = .rank } label: { Label("听歌排行", systemImage: "chart.bar.fill") }
            } label: {
                profileBallLabel("更多", tint: .gray) {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 24, weight: .bold))
                        .foregroundStyle(.primary)
                }
            }
        } else {
            Button {
                withAnimation(.easeInOut(duration: 0.22)) { showMoreExpanded.toggle() }
            } label: {
                profileBallLabel("更多", tint: .gray) {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 24, weight: .bold))
                        .foregroundStyle(.primary)
                }
            }
            .buttonStyle(.plain)
        }
    }

    private var moreExpandedCard: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3), spacing: 10) {
            moreItem("听歌排行", icon: "chart.bar.fill", tint: .purple) { moreRoute = .rank }
        }
        .padding(14)
        .artistGlass(in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private func moreItem(_ title: String, icon: String, tint: Color, action: @escaping () -> Void) -> some View {
        moreItem(title, tint: tint, action: action) {
            Image(systemName: icon)
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(tint)
        }
    }

    private func moreItem<Icon: View>(_ title: String, tint: Color, action: @escaping () -> Void,
                                      @ViewBuilder icon: () -> Icon) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                icon()
                    .frame(width: 40, height: 40)
                    .background(tint.opacity(0.14), in: Circle())
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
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
                                .font(.system(size: 9, weight: .semibold, design: .rounded))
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
                        .font(.system(size: 10, weight: active ? .semibold : .medium))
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
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Spacer(minLength: 8)
                legend
            }
            HStack(spacing: cellSpacing) {
                ForEach(weekdaySymbols, id: \.self) { symbol in
                    Text(symbol)
                        .font(.system(size: 10, weight: .semibold))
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
                .font(.system(size: 10, weight: .semibold, design: .rounded))
                .foregroundStyle(day.minutes > 0 ? Color.white.opacity(0.82) : Color.secondary)
                .monospacedDigit()
            Text(day.minutes > 0 ? ListeningRibbon.shortDuration(day.minutes) : "–")
                .font(.system(size: 9, weight: .bold, design: .rounded))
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
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(.tertiary)
            ForEach([0.18, 0.44, 0.70, 0.92], id: \.self) { level in
                RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                    .fill(Theme.accent.opacity(level))
                    .frame(width: 10, height: 10)
            }
            Text("多")
                .font(.system(size: 9, weight: .medium))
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
                        .font(.subheadline.weight(.semibold))
                    Text(ListeningRibbon.duration(days[selected].minutes)
                         + (peak > 0 ? " · 占本区间最高 \(Int((days[selected].minutes / peak * 100).rounded()))%" : ""))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    Text(dense ? "颜色越深，当天听得越久" : "柱高代表当天听了多久")
                        .font(.subheadline.weight(.semibold))
                    Text(dense ? "轻点任意方格查看当天日期与时长" : "轻点任意柱子查看具体时长")
                        .font(.footnote)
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

private struct ListeningReportView: View {
    var body: some View {
        ScrollView {
            ListeningReportContent(horizontalPadding: 16)
        }
        .navigationTitle("听歌报告")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }
}

/// 听歌报告内容（累计时长、播放/连续/今日/日均/近 7 天/
/// 最久一天瓷砖、聆听分布色带）：完整报告页与「我的」页
/// 内嵌分区共用同一份内容与数据口径。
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
                        .font(.system(size: 34, weight: .bold, design: .rounded))
                    Text("累计听歌")
                        .font(.subheadline)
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
                            .font(.headline.weight(.semibold))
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
                            .font(.caption.weight(.semibold))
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
                    .font(.system(size: wide ? 20 : 16, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                Text(title)
                    .font(.caption2)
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

private struct MoumusicProfileEditorView: View {
    private func positionSlider(_ title: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        HStack {
            Text(title).frame(width: 72, alignment: .leading)
            Slider(value: value, in: range)
        }
    }

    @EnvironmentObject private var server: MoumusicServerStore
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var appearance = ProfileAppearanceStore.shared
    @State private var cardItem: PhotosPickerItem?
    @State private var nickname = ""
    @State private var backgroundURL = ""
    @State private var signature = ""
    @State private var isSaving = false

    var body: some View {
        NavigationStack {
            Form {
                Section("个人资料") {
                    TextField("昵称", text: $nickname)
                    TextField("个性签名", text: $signature, axis: .vertical)
                        .lineLimit(2...4)
                }

                Section("个人卡片背景") {
                    PhotosPicker(selection: $cardItem, matching: .images) {
                        Label(appearance.cardBackground == nil ? "从相册选择图片" : "更换图片", systemImage: "photo.on.rectangle")
                    }
                    if appearance.cardBackground != nil {
                        VStack(spacing: 8) {
                            Text(nickname.isEmpty ? "Cyanic 用户" : nickname).font(.headline)
                            Text("个人 ID：\(server.displayID)").font(.caption).profileCardForeground(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: 150)
                        .editableProfileCardBackground("moumusic", cornerRadius: 16, showsEditor: false)
                        positionSlider("缩放", value: $appearance.cardZoom, range: 1...3)
                        positionSlider("水平位置", value: $appearance.cardOffsetX, range: -1...1)
                        positionSlider("垂直位置", value: $appearance.cardOffsetY, range: -1...1)
                        Button("还原位置") {
                            appearance.cardZoom = 1
                            appearance.cardOffsetX = 0
                            appearance.cardOffsetY = 0
                        }
                        Button("移除相册图片", role: .destructive) { appearance.resetCardBackground() }
                    }
                    TextField("或填写图片 URL", text: $backgroundURL)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)

                    if let url = URL(string: backgroundURL), !backgroundURL.isEmpty {
                        AsyncImage(url: url) { phase in
                            if case .success(let image) = phase {
                                image.resizable().scaledToFill()
                            } else {
                                Color.secondary.opacity(0.12)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: 130)
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }

                    Text("保存后会用于 Cyanic 个人 ID 卡片。建议使用稳定的 HTTPS 图片地址。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("编辑个人卡片")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .background(FullScreenPopGestureInstaller())
            .onChange(of: cardItem) { item in
                guard let item else { return }
                Task {
                    if let data = try? await item.loadTransferable(type: Data.self) { appearance.setCardBackground(data) }
                    cardItem = nil
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        isSaving = true
                        Task {
                            await server.updateProfile(
                                nickname: nickname.trimmingCharacters(in: .whitespacesAndNewlines),
                                signature: signature.trimmingCharacters(in: .whitespacesAndNewlines),
                                backgroundURL: backgroundURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                    ? nil
                                    : backgroundURL.trimmingCharacters(in: .whitespacesAndNewlines)
                            )
                            isSaving = false
                            dismiss()
                        }
                    }
                    .disabled(isSaving || nickname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .overlay {
                if isSaving {
                    ProgressView()
                        .padding(20)
                        .mouMaterialBackground(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                }
            }
            .task {
                guard let profile = server.profile else { return }
                nickname = profile.nickname
                signature = profile.signature ?? ""
                backgroundURL = profile.backgroundURL ?? ""
            }
        }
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

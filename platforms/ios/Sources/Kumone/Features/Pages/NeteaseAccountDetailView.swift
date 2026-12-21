#if os(iOS)
import SwiftUI

/// 网易云账号详情页（fix173 建、fix211 按 v3 定版
/// 改造）：删沉浸头黑卡，浅色底纵排——160pt 头像
/// 居中、名称 + Lv. 胶囊、平台名、会员行、四格卡；
/// 下方听歌数据 → 关注与粉丝 → 我的歌单。数据：
/// 资料与歌手/歌单走插件供数，粉丝列表与累计时长
/// 插件无能力、走宿主直连官方读侧
/// （NeteaseAccountRelationsReader），取不到显示
/// 「—」不编数。四格与内四格点按滚动到对应分区，
/// 原直达页（关注歌手全量页/歌单全量页/听歌排行）
/// 保留为分区内二级入口。
struct NeteaseAccountDetailView: View {
    let initialSection: ProviderProfileSection

    @Environment(AccountStore.self) private var account
    @ObservedObject private var pluginManager = PluginManager.shared

    private enum RelationTab: Int, CaseIterable {
        case artists, fans

        var title: String {
            switch self {
            case .artists: return "歌手"
            case .fans: return "粉丝"
            }
        }
    }

    @State private var relationTab: RelationTab
    @State private var artists: [OfficialCollectionsService.ArtistItem] = []
    @State private var artistsSettled = false
    @State private var artistsFailed = false
    @State private var artistsLoading = false

    @State private var followers: [NeteaseAccountRelationsReader.FollowerEntry] = []
    @State private var followersTotal: Int?
    @State private var followersNextOffset = 0
    @State private var followersHasMore = true
    @State private var followersSettled = false
    @State private var followersFailed = false
    @State private var followersLoading = false
    @State private var followersErrorText: String?

    @State private var cumulativeMinutes: Int?
    @State private var playlistsSettled = false
    @State private var isRefreshing = false

    init(initialSection: ProviderProfileSection) {
        self.initialSection = initialSection
        _relationTab = State(initialValue: initialSection == .fans ? .fans : .artists)
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Spacing.section) {
                    if account.isLoggedIn, let profile = account.profile {
                        headerSection(profile, proxy: proxy)
                        listeningCard
                            .id("listening")
                        relationsCard
                            .id("relations")
                        playlistsCard
                            .id("playlists")
                    } else if PluginLoginRouting.isPluginManaged(.wy) {
                        EmptyStateView(
                            icon: "person.crop.circle.badge.plus",
                            title: "尚未登录网易云音乐",
                            subtitle: "返回「我的」页登录后查看账号资料")
                            .frame(minHeight: 320)
                    } else {
                        VStack(spacing: Theme.Spacing.xxl) {
                            EmptyStateView(
                                icon: "puzzlepiece.extension",
                                title: "网易云插件未启用",
                                subtitle: "启用插件后可查看账号资料")
                                .frame(minHeight: 260)
                            NavigationLink(value: Destination.pluginManager) {
                                Text("去插件管理")
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                    PlayerClearanceSpacer()
                }
                .padding(.vertical, Theme.Spacing.page)
            }
            .navigationTitle("网易云账号")
            .navigationBarTitleDisplayMode(.inline)
            .task {
                await account.bootstrap()
                playlistsSettled = account.isLoggedIn
                await account.refreshMembershipBadge()
                await loadCumulative(force: false)
                scrollToInitialSection(proxy)
                await loadArtists(reset: false)
                if relationTab == .fans {
                    await loadFollowers(reset: false)
                }
                // 列表落地后分区高度变化，初始定位再对
                // 一次（歌单货架/关系列表晚到时不偏位）。
                scrollToInitialSection(proxy)
            }
            .refreshable { await refreshAll() }
        }
    }

    private func scrollToInitialSection(_ proxy: ScrollViewProxy) {
        switch initialSection {
        case .follows:
            selectRelationTab(.artists)
            withAnimation { proxy.scrollTo("relations", anchor: .top) }
        case .fans:
            selectRelationTab(.fans)
            withAnimation { proxy.scrollTo("relations", anchor: .top) }
        case .listening:
            withAnimation { proxy.scrollTo("listening", anchor: .top) }
        case .playlists:
            withAnimation { proxy.scrollTo("playlists", anchor: .top) }
        case .overview:
            break
        }
    }

    // MARK: - Header

    private func headerSection(_ profile: UserProfile, proxy: ScrollViewProxy) -> some View {
        VStack(spacing: Theme.Spacing.page) {
            VStack(spacing: Theme.Spacing.md) {
                CachedAsyncImage(url: profile.avatarUrl?.resizedImageURL(768)) {
                    Image(systemName: "person.crop.circle.fill")
                        .resizable().scaledToFit().foregroundStyle(.tertiary)
                }
                .frame(width: 160, height: 160)
                .clipShape(Circle())
                .overlay(Circle().strokeBorder(.primary.opacity(0.08), lineWidth: 1))
                HStack(spacing: Theme.Spacing.sm) {
                    Text(profile.nickname)
                        .font(AppFont.font(size: 26, weight: .bold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if profile.level > 0 {
                        Text("Lv.\(profile.level)")
                            .font(AppFont.font(size: 12, weight: .bold))
                            .foregroundStyle(Theme.accent)
                            .padding(.horizontal, Theme.Spacing.md)
                            .padding(.vertical, Theme.Spacing.xs)
                            .background(Theme.accent.opacity(0.14), in: Capsule())
                    }
                }
                Text("网易云音乐 · 已登录")
                    .font(AppFont.font(size: 13))
                    .foregroundStyle(.secondary)
                if let badge = OfficialMembershipBadge.netease(
                    name: account.pluginMembership?.name,
                    vipType: account.vipType,
                    isMember: account.hasActiveVIP,
                    level: account.membershipLevel,
                    iconURL: account.membershipIconURL) {
                    ProfileCardMembershipBadge(badge: badge)
                } else if !account.hasActiveVIP {
                    Text("非会员")
                        .font(AppFont.font(size: 12.5))
                        .foregroundStyle(.secondary)
                }
                if let signature = profile.signature, !signature.isEmpty {
                    Text(signature)
                        .font(AppFont.font(size: 12.5))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .padding(.horizontal, Theme.Spacing.page)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.top, Theme.Spacing.md)

            HStack(spacing: Theme.Spacing.none) {
                statCell(label: "关注", value: "\(profile.follows)") {
                    selectRelationTab(.artists)
                    withAnimation { proxy.scrollTo("relations", anchor: .top) }
                }
                statDivider
                statCell(
                    label: "歌单",
                    value: playlistsSettled ? "\(account.userPlaylists.count)" : "—") {
                    withAnimation { proxy.scrollTo("playlists", anchor: .top) }
                }
                statDivider
                statCell(label: "粉丝", value: "\(profile.followeds)") {
                    selectRelationTab(.fans)
                    withAnimation { proxy.scrollTo("relations", anchor: .top) }
                }
                statDivider
                statCell(label: "累计时长", value: cumulativeStatText) {
                    withAnimation { proxy.scrollTo("listening", anchor: .top) }
                }
            }
            .padding(.vertical, Theme.Spacing.lg)
            .cyanStaticSurface(in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
            .padding(.horizontal, Theme.Spacing.page)
        }
    }

    private var statDivider: some View {
        Divider().frame(height: 36)
    }

    private func statCell(
        label: String, value: String, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: Theme.Spacing.sm) {
                Text(value)
                    .font(AppFont.font(size: 18, weight: .bold, design: .rounded))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Text(label)
                    .font(AppFont.font(.caption))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(label) \(value)")
    }

    private var cumulativeStatText: String {
        guard let minutes = cumulativeMinutes else { return "—" }
        if minutes >= 60 { return "\(minutes / 60)小时" }
        return "\(minutes)分钟"
    }

    private var cumulativeRowText: String? {
        guard let minutes = cumulativeMinutes else { return nil }
        if minutes >= 60 {
            let rest = minutes % 60
            return rest > 0 ? "\(minutes / 60) 小时 \(rest) 分" : "\(minutes / 60) 小时"
        }
        return "\(minutes) 分钟"
    }

    // MARK: - Listening data

    private var listeningCard: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.page) {
            SectionHeader(title: "听歌数据")
                .padding(.horizontal, Theme.Spacing.xxl)
            VStack(spacing: Theme.Spacing.none) {
                listeningRowContent(
                    icon: "hourglass", title: "累计听歌时长",
                    value: cumulativeRowText, showsChevron: false)
                Divider().padding(.leading, Theme.Spacing.xxl)
                NavigationLink(value: Destination.listeningRank(.wy)) {
                    listeningRowContent(
                        icon: "chart.bar.fill", title: "听歌排行",
                        value: account.profile.map { "\($0.listenSongs) 首" },
                        showsChevron: true)
                }
                .buttonStyle(.plain)
                Divider().padding(.leading, Theme.Spacing.xxl)
                NavigationLink(value: Destination.listeningReport) {
                    listeningRowContent(
                        icon: "doc.text.fill", title: "听歌报告",
                        value: nil, showsChevron: true)
                }
                .buttonStyle(.plain)
            }
            .cyanStaticSurface(in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
            .padding(.horizontal, Theme.Spacing.page)
        }
    }

    private func listeningRowContent(
        icon: String, title: String, value: String?, showsChevron: Bool
    ) -> some View {
        HStack(spacing: Theme.Spacing.xl) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Theme.accent)
                .frame(width: 24)
            Text(title)
                .font(AppFont.font(.body))
                .foregroundStyle(.primary)
            Spacer()
            if let value {
                Text(value)
                    .font(AppFont.font(.body, weight: .semibold, design: .rounded))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            } else if !showsChevron {
                Text("—")
                    .font(AppFont.font(.body, weight: .semibold, design: .rounded))
                    .foregroundStyle(.secondary)
            }
            if showsChevron {
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, Theme.Spacing.xxl)
        .padding(.vertical, Theme.Spacing.lg)
        .contentShape(Rectangle())
    }

    // MARK: - Relations

    private var relationsCard: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.page) {
            SectionHeader(title: "关注与粉丝")
                .padding(.horizontal, Theme.Spacing.xxl)
            AccountGlassSegmentedControl(
                titles: RelationTab.allCases.map(\.title),
                counts: [artistsCount, followersCount],
                selection: Binding(
                    get: { relationTab.rawValue },
                    set: { raw in
                        if let tab = RelationTab(rawValue: raw) {
                            selectRelationTab(tab)
                        }
                    }))
                .padding(.horizontal, Theme.Spacing.page)
            if relationTab == .artists {
                artistsList
            } else {
                followersList
            }
        }
    }

    /// 歌手分类计数以插件列表返回条数为准（官方关注
    /// 总数含用户关注、与歌手子集不同口径，不强行
    /// 对齐四格 18）；未落地不显示数字。
    private var artistsCount: Int? {
        artistsSettled && !artistsFailed ? artists.count : nil
    }

    /// 粉丝分类计数以粉丝列表接口 total 为准；接口未
    /// 给 total 且已全量落地时以已载条数计。
    private var followersCount: Int? {
        if let followersTotal { return followersTotal }
        if followersSettled && !followersHasMore { return followers.count }
        return nil
    }

    private func selectRelationTab(_ tab: RelationTab) {
        relationTab = tab
        switch tab {
        case .artists:
            if !artistsSettled {
                Task { await loadArtists(reset: false) }
            }
        case .fans:
            if !followersSettled {
                Task { await loadFollowers(reset: false) }
            }
        }
    }

    @ViewBuilder
    private var artistsList: some View {
        if !artistsSettled && artists.isEmpty {
            VStack(spacing: Theme.Spacing.xl) {
                ProgressView()
                Text("正在加载歌手…")
                    .font(AppFont.font(.subheadline))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 180)
        } else if artistsFailed && artists.isEmpty {
            VStack(spacing: Theme.Spacing.xl) {
                EmptyStateView(
                    icon: "wifi.exclamationmark",
                    title: "歌手读取失败",
                    subtitle: "请检查网络后重试")
                    .frame(minHeight: 160)
                Button("重新加载") {
                    Task { await loadArtists(reset: true) }
                }
                .buttonStyle(.borderedProminent)
            }
        } else if artists.isEmpty {
            EmptyStateView(
                icon: "person.crop.circle",
                title: "暂无关注的歌手",
                subtitle: "关注歌手后会显示在这里")
                .frame(minHeight: 180)
        } else {
            LazyVStack(spacing: Theme.Spacing.none) {
                ForEach(artists) { artist in
                    artistRow(artist)
                    Divider().padding(.leading, 76)
                }
                NavigationLink(value: Destination.followedArtistsAll(.wy)) {
                    HStack(spacing: Theme.Spacing.xl) {
                        Text("查看全部关注歌手")
                            .font(AppFont.font(.subheadline, weight: .medium))
                            .foregroundStyle(Theme.accent)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, Theme.Spacing.xxl)
                    .padding(.vertical, Theme.Spacing.lg)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .cyanStaticSurface(in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
            .padding(.horizontal, Theme.Spacing.page)
        }
    }

    private func artistRow(_ artist: OfficialCollectionsService.ArtistItem) -> some View {
        NavigationLink(value: artistDestination(artist)) {
            HStack(spacing: Theme.Spacing.xl) {
                CachedAsyncImage(url: artist.avatarURL?.resizedImageURL(160), maxPixelSize: 160) {
                    Image(systemName: "person.crop.circle.fill")
                        .resizable().scaledToFit().foregroundStyle(.tertiary)
                }
                .frame(width: 48, height: 48)
                .clipShape(Circle())
                VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                    Text(artist.name)
                        .font(AppFont.font(.body, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text("歌手")
                        .font(AppFont.font(.caption))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: Theme.Spacing.none)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, Theme.Spacing.xxl)
            .padding(.vertical, Theme.Spacing.lg)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func artistDestination(
        _ artist: OfficialCollectionsService.ArtistItem
    ) -> Destination {
        if let id = Int(artist.id) {
            return .artist(
                id, seedName: artist.name,
                seedAvatarURL: artist.avatarURL?.resizedImageURL(512))
        }
        return .lxArtist(
            source: .wy, name: artist.name,
            avatarURL: artist.avatarURL, artistID: artist.id)
    }

    @ViewBuilder
    private var followersList: some View {
        if !followersSettled && followers.isEmpty {
            VStack(spacing: Theme.Spacing.xl) {
                ProgressView()
                Text("正在加载粉丝…")
                    .font(AppFont.font(.subheadline))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 180)
        } else if followersFailed && followers.isEmpty {
            VStack(spacing: Theme.Spacing.xl) {
                EmptyStateView(
                    icon: "wifi.exclamationmark",
                    title: "粉丝读取失败",
                    subtitle: followersErrorText.map { LocalizedStringKey($0) } ?? "请检查网络后重试")
                    .frame(minHeight: 160)
                Button("重新加载") {
                    Task { await loadFollowers(reset: true) }
                }
                .buttonStyle(.borderedProminent)
            }
        } else if followers.isEmpty {
            EmptyStateView(
                icon: "person.2",
                title: "暂无粉丝",
                subtitle: "有人关注你后会显示在这里")
                .frame(minHeight: 180)
        } else {
            LazyVStack(spacing: Theme.Spacing.none) {
                ForEach(followers) { follower in
                    followerRow(follower)
                    if follower.id != followers.last?.id {
                        Divider().padding(.leading, 76)
                    }
                }
                if followersHasMore {
                    HStack(spacing: Theme.Spacing.md) {
                        if followersLoading { ProgressView() }
                        Text(followersLoading ? "正在加载更多…" : "加载更多")
                            .font(AppFont.font(.subheadline))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .onAppear {
                        Task { await loadFollowers(reset: false) }
                    }
                }
            }
            .cyanStaticSurface(in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
            .padding(.horizontal, Theme.Spacing.page)
        }
    }

    private func followerRow(
        _ follower: NeteaseAccountRelationsReader.FollowerEntry
    ) -> some View {
        HStack(spacing: Theme.Spacing.xl) {
            CachedAsyncImage(url: follower.avatarURL?.resizedImageURL(160), maxPixelSize: 160) {
                Image(systemName: "person.crop.circle.fill")
                    .resizable().scaledToFit().foregroundStyle(.tertiary)
            }
            .frame(width: 48, height: 48)
            .clipShape(Circle())
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                Text(follower.nickname)
                    .font(AppFont.font(.body, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(follower.signature ?? "关注了你")
                    .font(AppFont.font(.caption))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: Theme.Spacing.none)
        }
        .padding(.horizontal, Theme.Spacing.xxl)
        .padding(.vertical, Theme.Spacing.lg)
        .contentShape(Rectangle())
    }

    // MARK: - Playlists

    private var playlistsCard: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.page) {
            SectionHeader(title: "我的歌单", destination: .neteaseAccountPlaylists)
                .padding(.horizontal, Theme.Spacing.xxl)
            if account.userPlaylists.isEmpty {
                EmptyStateView(
                    icon: "music.note.list",
                    title: playlistsSettled ? "暂无网易云歌单" : "正在加载歌单…",
                    subtitle: playlistsSettled ? "创建或收藏歌单后会显示在这里" : nil)
                    .frame(maxWidth: .infinity, minHeight: 180)
                    .cyanStaticSurface(in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
                    .padding(.horizontal, Theme.Spacing.page)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: Theme.Spacing.page) {
                        ForEach(account.userPlaylists) { playlist in
                            NavigationLink(value: Destination.playlist(playlist.id)) {
                                CoverCardBody(
                                    coverURL: playlist.coverURL?.resizedImageURL(384),
                                    title: playlist.name,
                                    subtitle: "\(playlist.trackCount) 首",
                                    zoomSourceID: Destination.playlist(playlist.id).zoomSourceID)
                            }
                            .buttonStyle(.plain)
                            .collectionContextMenu(.netEasePlaylist(playlist))
                        }
                    }
                    .frame(height: Theme.Layout.coverShelfHeight)
                    .padding(.horizontal, Theme.Spacing.xxl)
                    .padding(.vertical, Theme.Spacing.md)
                }
                .padding(.vertical, Theme.Spacing.xxl)
                .cyanStaticSurface(in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
                .padding(.horizontal, Theme.Spacing.page)
            }
        }
    }

    // MARK: - Loading

    @MainActor
    private func refreshAll() async {
        guard account.isLoggedIn, !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        await account.bootstrap()
        playlistsSettled = account.isLoggedIn
        await account.refreshMembershipBadge()
        await loadCumulative(force: true)
        await loadArtists(reset: true)
        followers = []
        followersTotal = nil
        followersNextOffset = 0
        followersHasMore = true
        followersSettled = false
        followersFailed = false
        followersErrorText = nil
        if relationTab == .fans {
            await loadFollowers(reset: false)
        }
    }

    @MainActor
    private func loadCumulative(force: Bool) async {
        guard let uid = account.profile?.userId, uid > 0 else { return }
        if let minutes = await NeteaseAccountRelationsReader
            .cumulativeListenMinutes(userID: uid, force: force) {
            cumulativeMinutes = minutes
        }
    }

    @MainActor
    private func loadArtists(reset: Bool) async {
        guard account.isLoggedIn, !artistsLoading else { return }
        if reset {
            artistsSettled = false
            artistsFailed = false
        }
        guard reset || !artistsSettled else { return }
        artistsLoading = true
        defer { artistsLoading = false }
        do {
            let loaded = try await OfficialCollectionsService.followedArtists(platform: .wy)
            guard !Task.isCancelled else { return }
            artists = loaded
            artistsFailed = false
            artistsSettled = true
        } catch {
            guard !Task.isCancelled else { return }
            artistsFailed = true
            artistsSettled = true
        }
    }

    @MainActor
    private func loadFollowers(reset: Bool) async {
        guard account.isLoggedIn, let uid = account.profile?.userId, uid > 0,
              !followersLoading else { return }
        if reset {
            followers = []
            followersTotal = nil
            followersNextOffset = 0
            followersHasMore = true
            followersSettled = false
            followersFailed = false
            followersErrorText = nil
        }
        guard followersHasMore else { return }
        followersLoading = true
        defer { followersLoading = false }
        do {
            let page = try await NeteaseAccountRelationsReader.followersPage(
                userID: uid, offset: followersNextOffset)
            guard !Task.isCancelled else { return }
            followersFailed = false
            followersErrorText = nil
            followersSettled = true
            var seen = Set(followers.map(\.id))
            followers += page.entries.filter { seen.insert($0.id).inserted }
            if let total = page.total { followersTotal = total }
            followersNextOffset += page.rawCount
            followersHasMore = page.hasMore && page.rawCount > 0
        } catch {
            guard !Task.isCancelled else { return }
            followersFailed = true
            followersSettled = true
            followersErrorText = error.localizedDescription
            followersHasMore = false
        }
    }
}
#endif

import SwiftUI

private struct OpenLoginKey: EnvironmentKey {
    static let defaultValue: () -> Void = {}
}

private struct OpenProfileKey: EnvironmentKey {
    static let defaultValue: () -> Void = {}
}

/// 封面 zoom 转场命名空间：由 AppDestinationsView 声明并
/// 注入导航栈，各列表页封面以 matchedTransitionSource 登记
/// 为源，详情页以 navigationTransition(.zoom) 承接。栈外
/// 页面（如 macOS 侧栏直达）取 nil，源与转场自动退回
/// 系统默认。
private struct LibraryZoomNamespaceKey: EnvironmentKey {
    static let defaultValue: Namespace.ID? = nil
}

extension EnvironmentValues {
    var libraryZoomNamespace: Namespace.ID? {
        get { self[LibraryZoomNamespaceKey.self] }
        set { self[LibraryZoomNamespaceKey.self] = newValue }
    }

    var openLogin: () -> Void {
        get { self[OpenLoginKey.self] }
        set { self[OpenLoginKey.self] = newValue }
    }

    var openProfile: () -> Void {
        get { self[OpenProfileKey.self] }
        set { self[OpenProfileKey.self] = newValue }
    }
}

struct PlayerChromeModifier: ViewModifier {
    private var player = PlayerService.shared
    let detailWidth: CGFloat

    init(detailWidth: CGFloat) {
        self.detailWidth = detailWidth
    }

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .bottomTrailing) {
                PlayerBar()
                    .frame(width: detailWidth)
            }
            .overlay(alignment: .trailing) {
                rightPanel
            }
            .animation(AppAnimation.standard, value: player.activePanel)
    }

    @ViewBuilder
    private var rightPanel: some View {
        if let panel = player.activePanel {
            Group {
                switch panel {
                case .lyrics:
                    LyricsPanel()
                case .queue:
                    QueuePanel()
                }
            }
            .padding(.top, Theme.Spacing.xl)
            .padding(.bottom, Theme.Layout.playerChromeClearance + 10)
            .padding(.trailing, Theme.Spacing.page)
            .transition(.move(edge: .trailing).combined(with: .opacity))
        }
    }
}

enum SidebarItem: Hashable {
    case home
    case explore
    case fm
    case likedSongs
    case daily
    case recents
    case collections
    case cloud
    case playlist(Int)
}

/// 账号云歌单路由（QQ 走账号歌单页的 LX 取数构造）：
/// 视图型 NavigationLink 在 path 驱动的栈里是匿名 push，
/// 后续 value 追加会被插到它下面（#123 栈序错位根因），
/// 故账号歌单也收进 Destination 统一走 value 导航。
/// shareID 为官方分享 id，为空时分享回退文本。
struct AccountPlaylistRoute: Hashable {
    let platform: LXCatalogPlatform
    let id: String
    let name: String
    let coverURL: String?
    let trackCount: Int
    var ownerId: String = ""
    var isLiked: Bool = false
    var shareID: String = ""
}

enum Destination: Hashable {
    case playlist(Int)
    case toplist(Int)
    case lxPlaylist(source: LXCatalogPlatform, id: String)
    case album(Int)
    case lxAlbum(source: LXCatalogPlatform, id: String?, name: String,
                 artistName: String, coverURL: String?)
    /// 种子名/头像（#137 C9）：入口卡片携带，歌手页
    /// 首帧即有 Hero；种子为 nil 时歌手页保持转圈
    /// 态。zoom 源 ID 只认 id，种子不影响转场登记。
    case artist(Int, seedName: String?, seedAvatarURL: URL?)
    case lxArtist(source: LXCatalogPlatform, name: String, avatarURL: String?, artistID: String?)
    case daily
    case accountSync
    case toplists
    case recents
    case collections
    case cloud
    case search(String)
    case localPlaylists
    case localPlaylist(UUID)
    case likedSongs
    case neteaseSocial(uid: Int, kind: NeteaseAPI.SocialKind)
    case neteaseUser(UserProfile)
    // #123 栈序统一：原视图型 NavigationLink / item 型
    // navigationDestination 呈现的页面全部收进 value 路由，
    // 保证 path 驱动的栈里每一次 push 都在 path 内、顺序
    // 恒为追加在栈顶。
    case accountPlaylist(AccountPlaylistRoute)
    case neteaseAccountPlaylists
    case accountPlaylists
    case platformPlaylistsAll(LXCatalogPlatform)
    case listeningRank(LXCatalogPlatform)
    case listeningReport
    case providerProfile(LXCatalogPlatform)
    case homePlaylistsAll
    case likedSimilarAll
    case followedArtistsAll(LXCatalogPlatform)
    case artistAllSongs(artistID: Int, artistName: String, tracks: [Track], totalCount: Int?, backgroundURL: URL?)
    case artistAlbums(artistID: Int, title: String, albums: [AlbumSummary], totalCount: Int?, seedRawOffset: Int, epOnly: Bool, backgroundURL: URL?)
    case lxArtistAllSongs(source: LXCatalogPlatform, artistID: String?, tracks: [Track], totalCount: Int?, backgroundURL: URL?)
    case lxArtistAlbums(source: LXCatalogPlatform, artistID: String?, artistName: String, title: String, albums: [LXCatalogService.LXArtistAlbum], totalCount: Int?, seedRawOffset: Int, epOnly: Bool, backgroundURL: URL?)

    /// zoom 转场源 ID：与资料库列表登记的封面源同口径。无对应
    /// 封面源的入口（推荐/搜索等）系统自动回退默认转场。
    var zoomSourceID: String? {
        switch self {
        case .playlist(let id), .toplist(let id):
            return "playlist|wy|\(id)"
        case .lxPlaylist(let source, let id):
            return "playlist|\(source.rawValue)|\(id)"
        case .album(let id):
            return "album|wy|\(id)"
        case .lxAlbum(let source, let id, let name, _, _):
            return "album|\(source.rawValue)|\(id ?? "name|\(name)")"
        case .artist(let id, _, _):
            return "artist|wy|\(id)"
        case .lxArtist(let source, let name, _, let artistID):
            return "artist|\(source.rawValue)|\(artistID ?? "name|\(name)")"
        case .localPlaylist(let id):
            return "localPlaylist|\(id.uuidString)"
        case .likedSongs:
            return "likedSongs"
        case .recents:
            return "recents"
        case .daily:
            return "daily"
        case .accountPlaylist(let route):
            return "playlist|\(route.platform.rawValue)|\(route.id)"
        // 我的页听歌排行入口与听歌报告卡同歌单入口走
        // zoom 形变（#125）：源为入口/卡片本身。
        case .listeningRank(let platform):
            return "listeningRank|\(platform.rawValue)"
        case .listeningReport:
            return "listeningReport"
        case .accountSync, .toplists, .collections, .cloud,
             .search, .localPlaylists, .neteaseSocial, .neteaseUser,
             .neteaseAccountPlaylists, .accountPlaylists,
             .platformPlaylistsAll, .providerProfile,
             .homePlaylistsAll, .likedSimilarAll,
             .followedArtistsAll, .artistAllSongs, .artistAlbums,
             .lxArtistAllSongs, .lxArtistAlbums:
            return nil
        }
    }

    /// 详情页判定（内存优化 A 组采样用）：歌单/专辑/
    /// 歌手详情及其子页、本地歌单与账号歌单详情、
    /// 每日/最近/红心等曲目列表页。搜索、索引列表、
    /// 账号页与报告/排行页不算（报告页有独立采样场
    /// 景）。穷举全部 case，新增路由时编译器强制归类。
    var isDetailPage: Bool {
        switch self {
        case .playlist, .toplist, .lxPlaylist, .album, .lxAlbum,
             .artist, .lxArtist, .daily, .recents, .localPlaylist,
             .likedSongs, .accountPlaylist, .artistAllSongs,
             .artistAlbums, .lxArtistAllSongs, .lxArtistAlbums:
            return true
        case .accountSync, .toplists, .collections, .cloud, .search,
             .localPlaylists, .neteaseSocial, .neteaseUser,
             .neteaseAccountPlaylists, .accountPlaylists,
             .platformPlaylistsAll, .listeningRank, .listeningReport,
             .providerProfile, .homePlaylistsAll, .likedSimilarAll,
             .followedArtistsAll:
            return false
        }
    }
}

extension View {
    /// 把封面登记为 zoom 转场源（命名空间缺失时无操作）。
    @ViewBuilder
    func libraryZoomSource(_ id: String?) -> some View {
        if let id {
            modifier(LibraryZoomSourceModifier(id: id))
        } else {
            self
        }
    }

    /// 详情页承接 zoom 转场：封面源连续形变展开到详情页，
    /// 侧滑返回跟手反向收回；无对应封面源时系统自动回退
    /// 默认转场。命名空间由导航栈根的 AppDestinationsView
    /// 持有并显式传入，转场直接挂在目标视图上（与播放器
    /// 展开同款挂法）；#82 经环境可选值 + 修饰符中转 +
    /// Group 包装挂载，真机未触发形变（只有普通推入），
    /// 本轮改直接挂载，命名空间也从 ViewModifier 移到
    /// View 层声明（Apple 规范式）。
    func libraryZoomTransition(_ id: String?, in namespace: Namespace.ID) -> some View {
        modifier(LibraryZoomTransitionModifier(id: id, namespace: namespace))
    }

}

/// zoom 转场承接（#138 G8）：Reduce Motion 开时不挂
/// zoom 形变，回退系统默认推入转场。
private struct LibraryZoomTransitionModifier: ViewModifier {
    let id: String?
    let namespace: Namespace.ID
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @ViewBuilder
    func body(content: Content) -> some View {
        if let id, !reduceMotion {
            content.navigationTransition(.zoom(sourceID: id, in: namespace))
        } else {
            content
        }
    }
}

private struct LibraryZoomSourceModifier: ViewModifier {
    let id: String
    @Environment(\.libraryZoomNamespace) private var namespace

    func body(content: Content) -> some View {
        if let namespace {
            content.matchedTransitionSource(id: id, in: namespace)
        } else {
            content
        }
    }
}

#if os(iOS)
struct ProviderProfileStatusView: View {
    let platform: LXCatalogPlatform
    @Environment(QQMusicSessionStore.self) private var qqMusic
    @State private var loading = false
    private var loggedIn: Bool { qqMusic.isLoggedIn }

    var body: some View {
        List {
            if loggedIn {
                Section("账号资料") {
                    if let name = qqMusic.profileName { Text(name) }
                    if let count = qqMusic.follows { Text("关注：\(count)") }
                    if let count = qqMusic.fans { Text("粉丝：\(count)") }
                    if let error = qqMusic.profileError {
                        Text(error).foregroundStyle(.secondary)
                    }
                    Button(loading ? "刷新中…" : "刷新真实资料") { Task { await refresh() } }
                        .disabled(loading)
                }
                Section("我的歌单") { PlatformAccountPlaylists(platform: platform) }
            } else {
                Text("尚未登录\(platform.displayName)，请返回我的页面登录。")
            }
            PlayerClearanceSpacer()
        }
        .navigationTitle("\(platform.displayName)账号资料")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task { await refresh() }
    }

    @MainActor private func refresh() async {
        guard loggedIn, !loading else { return }
        loading = true
        defer { loading = false }
        await qqMusic.refreshProfile()
    }
}

#endif

/// 网易云社交（关注/粉丝/他人主页）：插件协议无对应
/// 能力，规格定保留内置只读（同账号）。入口可达性
/// 不依赖插件状态：Destination.neteaseSocial /
/// neteaseUser 无条件注册（AppDestinationsView），
/// MyProfile 入口仅以 account.isLoggedIn + uid 门控，
/// D 门面使插件会话同样满足门控，插件时仍可达。
struct NeteaseSocialListView: View {
    let uid: Int
    let kind: NeteaseAPI.SocialKind
    @Environment(AccountStore.self) private var account
    @State private var users: [UserProfile] = []
    @State private var offset = 0
    @State private var hasMore = true
    @State private var loading = false
    @State private var error: String?
    @State private var generation = UUID()
    private var sessionID: Int? { account.isLoggedIn ? account.profile?.userId : nil }

    var body: some View {
        List {
            if !account.isLoggedIn {
                NavigationLink(value: Destination.accountSync) { Text("登录网易云后查看") }
            } else {
                ForEach(users, id: \.userId) { user in
                    NavigationLink(value: Destination.neteaseUser(user)) {
                        HStack {
                            CachedAsyncImage(url: user.avatarUrl?.resizedImageURL(96)) {
                                Image(systemName: "person.crop.circle")
                            }
                            .frame(width: 44, height: 44).clipShape(Circle())
                            VStack(alignment: .leading) {
                                Text(user.nickname)
                                if let signature = user.signature, !signature.isEmpty {
                                    Text(signature).font(AppFont.font(.caption)).foregroundStyle(.secondary).lineLimit(2)
                                }
                            }
                        }
                    }
                }
                if let error {
                    Text(error).foregroundStyle(.secondary)
                    Button("重试") { Task { await load() } }
                } else if loading {
                    ProgressView()
                } else if hasMore {
                    Button("加载更多") { Task { await load() } }

                } else if users.isEmpty {
                    Text("暂无\(kind.title)")
                }
                PlayerClearanceSpacer()
            }
        }
        .detailSoftTopScrollEdge()
        .navigationTitle(kind.title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task(id: sessionID) {
            generation = UUID()
            users = []
            offset = 0
            hasMore = true
            loading = false
            error = nil
            if sessionID != nil { await load() }
        }
    }

    @MainActor private func load() async {
        guard account.isLoggedIn, !loading else { return }
        let requestGeneration = generation
        let requestSession = sessionID
        loading = true
        error = nil
        defer { if generation == requestGeneration { loading = false } }
        do {
            let page = try await NeteaseAPI.userSocial(uid: uid, kind: kind, offset: offset)
            guard !Task.isCancelled, generation == requestGeneration, sessionID == requestSession else { return }
            offset += page.users.count
            for user in page.users where !users.contains(where: { $0.userId == user.userId }) {
                users.append(user)
            }
            hasMore = page.hasMore
        } catch {
            guard !Task.isCancelled, generation == requestGeneration, sessionID == requestSession else { return }
            self.error = error.localizedDescription
        }
    }
}

struct NeteaseSocialUserView: View {
    let profile: UserProfile
    @Environment(\.colorScheme) private var colorScheme
    @State private var detail: NeteaseAPI.UserDetail?
    @State private var detailError: String?
    @State private var playlists: [PlaylistSummary] = []
    @State private var error: String?
    @State private var loading = true
    private var displayedProfile: UserProfile { detail?.profile ?? profile }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.wide) {
                profileHeader
                VStack(alignment: .leading, spacing: Theme.Spacing.page) {
                    HStack(spacing: Theme.Spacing.none) {
                        NavigationLink(value: Destination.neteaseSocial(uid: profile.userId, kind: .follows)) {
                            socialStatistic("关注", count: detail?.follows)
                        }
                        Divider().frame(height: 32)
                        NavigationLink(value: Destination.neteaseSocial(uid: profile.userId, kind: .fans)) {
                            socialStatistic("粉丝", count: detail?.fans)
                        }
                        Divider().frame(height: 32)
                        socialStatistic("累计听歌", count: detail?.listenSongs)
                    }
                    .buttonStyle(.plain)
                    HStack {
                        Text(socialLabel("歌单", count: detail?.playlistCount))
                        Spacer()
                        Text(socialLabel("动态", count: detail?.eventCount))
                    }
                    .font(AppFont.font(.subheadline))
                    .foregroundStyle(.secondary)
                    if let detailError {
                        Text(detailError).font(AppFont.font(.caption)).foregroundStyle(.secondary)
                        Button("重试个人资料") { Task { await loadDetail() } }
                    }
                    Divider()
                    Text("公开歌单").font(AppFont.font(.title3, weight: .bold))
                    if loading { ProgressView() }
                    if let error {
                        Text(error).foregroundStyle(.secondary)
                        Button("重试歌单") { Task { await loadPlaylists() } }
                    }
                    ForEach(playlists) { playlist in
                        NavigationLink(value: Destination.playlist(playlist.id)) { Text(playlist.name) }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, Theme.Spacing.md)
                            .collectionContextMenu(.netEasePlaylist(playlist))
                    }
                    if !loading && error == nil && playlists.isEmpty { Text("暂无公开歌单") }
                }
                .padding(.horizontal, Theme.Spacing.section)
                PlayerClearanceSpacer()
            }
        }
        .detailSoftTopScrollEdge()
        .navigationTitle("个人资料")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task(id: profile.userId) {
            async let profileRequest: Void = loadDetail()
            async let playlistRequest: Void = loadPlaylists()
            _ = await (profileRequest, playlistRequest)
        }
    }

    private var profileHeader: some View {
        VStack(spacing: Theme.Spacing.xxl) {
            CachedAsyncImage(url: (displayedProfile.avatarUrl ?? profile.avatarUrl)?.resizedImageURL(320)) {
                Image(systemName: "person.crop.circle.fill")
                    .resizable().foregroundStyle(.secondary)
            }
            .frame(width: 104, height: 104)
            .clipShape(Circle())
            .overlay(Circle().stroke(.white.opacity(0.8), lineWidth: 3))
            HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.xl) {
                Text(displayedProfile.nickname).font(AppFont.font(.title2, weight: .bold))
                if let level = detail?.level, level >= 0 {
                    Text("Lv.\(level)").font(AppFont.font(.subheadline, weight: .bold))
                }
            }
            Text("网易云音乐 · uid \(profile.userId)").font(AppFont.font(.caption)).foregroundStyle(.secondary)
            if let signature = displayedProfile.signature, !signature.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(signature)
                    .font(AppFont.font(.subheadline))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, Theme.Spacing.wide)
        .padding(.top, 64)
        .padding(.bottom, Theme.Spacing.wide)
        .frame(maxWidth: .infinity)
        .background {
            GeometryReader { geometry in
                ZStack {
                    Color.clear
                    if let background = displayedProfile.backgroundUrl ?? profile.backgroundUrl,
                       !background.isEmpty {
                        CachedAsyncImage(url: background.resizedImageURL(1200)) { Color.clear }
                            .frame(width: geometry.size.width, height: geometry.size.height)
                            .clipped()
                    }
                    LinearGradient(colors: [.clear, colorScheme == .dark ? .black : .white], startPoint: .top, endPoint: .bottom)
                }
            }
        }
    }

    private func socialStatistic(_ title: String, count: Int?) -> some View {
        VStack(spacing: Theme.Spacing.sm) {
            Text(count.map { $0 >= 0 ? String($0) : "—" } ?? "—")
                .font(AppFont.font(.title3, weight: .bold))
            Text(title).font(AppFont.font(.caption)).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    private func socialLabel(_ title: String, count: Int?) -> String {
        guard let count, count >= 0 else { return title }
        return "\(count) \(title)"
    }

    @MainActor private func loadDetail() async {
        detailError = nil
        do {
            let result = try await NeteaseAPI.userDetail(uid: profile.userId)
            guard !Task.isCancelled else { return }
            detail = result
        } catch {
            guard !Task.isCancelled else { return }
            detailError = error.localizedDescription
        }
    }

    @MainActor private func loadPlaylists() async {
        loading = true
        error = nil
        defer { loading = false }
        do {
            let result = try await NeteaseAPI.userPlaylists(uid: profile.userId)
            guard !Task.isCancelled else { return }
            playlists = result.filter { $0.privacy == 0 }
        } catch {
            guard !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
    }
}

/// Registers all shared navigation destinations on a stack.
///
/// 命名空间在 View 层声明（Apple zoom 规范式：@Namespace
/// 属于结构位置稳定的 View，源与目标共用同一实例）；
/// #82 把命名空间放在 ViewModifier 里、目标转场又经环境
/// 可选值在修饰符里中转挂载，真机形变未触发，本轮两处
/// 都改回规范式。
struct AppDestinationsView<Content: View>: View {
    /// 封面 zoom 转场命名空间：源在栈内各列表页登记，
    /// 详情页在此承接；每条导航栈各一份，互不串扰。
    @Namespace private var libraryZoomNamespace

    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .environment(\.libraryZoomNamespace, libraryZoomNamespace)
            .navigationDestination(for: Destination.self) { destination in
            destinationView(destination)
            .playerContentInset()
            .onAppear {
                // 内存采样（内存优化 A 组）：进详情页记
                // 一行；挂在导航分发处一处覆盖全部详情
                // 页（含 LX 变体），等价于各详情页
                // onAppear，同场景 180 秒内合并计数。
                if destination.isDetailPage {
                    DiagnosticLogStore.shared.recordMemorySample(scene: "详情页")
                }
            }
        }
    }

    /// zoom 转场逐 case 直接挂在目标视图上（显式命名空间），
    /// 不再经 Group 包装统一挂载。
    @ViewBuilder
    private func destinationView(_ destination: Destination) -> some View {
        switch destination {
        case .playlist(let id):
            PlaylistDetailView(playlistID: id)
                .libraryZoomTransition(destination.zoomSourceID, in: libraryZoomNamespace)
        case .toplist(let id):
            PlaylistDetailView(playlistID: id, isToplist: true)
                .libraryZoomTransition(destination.zoomSourceID, in: libraryZoomNamespace)
        case .lxPlaylist(let source, let id):
            LXPlaylistDetailView(source: source, playlistID: id)
                .libraryZoomTransition(destination.zoomSourceID, in: libraryZoomNamespace)
        case .album(let id):
            AlbumDetailView(albumID: id)
                .libraryZoomTransition(destination.zoomSourceID, in: libraryZoomNamespace)
        case .lxAlbum(let source, let id, let name, let artistName, let coverURL):
            LXAlbumDetailView(source: source, albumID: id, albumName: name,
                              artistName: artistName, coverURL: coverURL)
                .libraryZoomTransition(destination.zoomSourceID, in: libraryZoomNamespace)
        case .artist(let id, let seedName, let seedAvatarURL):
            ArtistDetailView(artistID: id, seedName: seedName, seedAvatarURL: seedAvatarURL)
                .libraryZoomTransition(destination.zoomSourceID, in: libraryZoomNamespace)
        case .lxArtist(let source, let name, let avatarURL, let artistID):
            LXArtistDetailView(source: source, artistName: name, avatarURL: avatarURL,
                               artistID: artistID)
                .libraryZoomTransition(destination.zoomSourceID, in: libraryZoomNamespace)
        case .daily:
            // zoom 源是首页每日推荐卡。
            DailySongsView()
                .libraryZoomTransition(destination.zoomSourceID, in: libraryZoomNamespace)
        case .accountSync:
            AccountSyncView()
        case .toplists:
            ToplistsView()
        case .recents:
            RecentsView()
                .libraryZoomTransition(destination.zoomSourceID, in: libraryZoomNamespace)
        case .collections:
            LibraryView(isTabRoot: false)
        case .cloud:
            CloudView()
        case .search(let query):
            // push 进已有栈的搜索页不用系统 searchable：栈内
            // 可能已有搜索页/歌单页的搜索上下文，两个系统搜索框
            // 同栈会触发 “already borrowed” 崩溃，改自绘搜索条。
            SearchView(query: query, usesSystemSearchField: false)
        case .localPlaylists:
            LibraryView(isTabRoot: false)
        case .localPlaylist(let id):
            LocalPlaylistDetailView(playlistID: id)
                .libraryZoomTransition(destination.zoomSourceID, in: libraryZoomNamespace)
        case .likedSongs:
            LikedSongsView()
                .libraryZoomTransition(destination.zoomSourceID, in: libraryZoomNamespace)
        case .neteaseSocial(let uid, let kind):
            NeteaseSocialListView(uid: uid, kind: kind)
        case .neteaseUser(let profile):
            NeteaseSocialUserView(profile: profile)
        case .accountPlaylist(let route):
            AccountPlaylistDestinationView(route: route)
                .libraryZoomTransition(destination.zoomSourceID, in: libraryZoomNamespace)
        case .neteaseAccountPlaylists:
            #if os(iOS)
            NeteaseAccountPlaylistsView()
            #else
            EmptyView()
            #endif
        case .accountPlaylists:
            #if os(iOS)
            AccountPlaylistsView()
            #else
            EmptyView()
            #endif
        case .platformPlaylistsAll(let platform):
            #if os(iOS)
            PlatformAccountPlaylistsAllView(platform: platform)
            #else
            EmptyView()
            #endif
        case .listeningRank(let platform):
            #if os(iOS)
            ListeningRankView(platform: platform)
                .libraryZoomTransition(destination.zoomSourceID, in: libraryZoomNamespace)
            #else
            EmptyView()
            #endif
        case .listeningReport:
            #if os(iOS)
            ListeningReportPage()
                .libraryZoomTransition(destination.zoomSourceID, in: libraryZoomNamespace)
            #else
            EmptyView()
            #endif
        case .providerProfile(let platform):
            #if os(iOS)
            ProviderProfileStatusView(platform: platform)
            #else
            EmptyView()
            #endif
        case .homePlaylistsAll:
            HomePlaylistsAllView()
        case .likedSimilarAll:
            LikedSimilarAllView()
        case .followedArtistsAll(let platform):
            FollowedArtistsAllView(platform: platform)
        case .artistAllSongs(let artistID, let artistName, let tracks, let totalCount, let backgroundURL):
            ArtistAllSongsView(
                title: "歌曲排行",
                tracks: tracks,
                source: .artist(artistID),
                context: .artist(id: artistID, name: artistName),
                backgroundURL: backgroundURL,
                totalCount: totalCount,
                pageLoader: { offset in
                    // 网易云全部歌曲走官方 /artist/songs
                    // 分页（build126）；种子为空时首屏即
                    // offset 0 页，队列随已加载全量增长。
                    do {
                        let page = try await LXCatalogService.artistSongs(
                            artistID: artistID, limit: 50, offset: offset)
                        return (page.tracks, page.total,
                                !(page.more ?? false) || page.tracks.isEmpty,
                                page.rawCount)
                    } catch {
                        return ([], nil, true, 0)
                    }
                }
            )
        case .artistAlbums(let artistID, let title, let albums, let totalCount, let seedRawOffset, let epOnly, let backgroundURL):
            ArtistAlbumGridView(
                title: title,
                albums: albums,
                backgroundURL: backgroundURL,
                artistDestination: .artist(artistID, seedName: nil, seedAvatarURL: backgroundURL),
                totalCount: totalCount,
                seedRawOffset: seedRawOffset,
                pageLoader: { offset in
                    // 完整专辑页续拉（build128）：官方
                    // /artist/album 按原始条数推进偏移，
                    // 本分类（#137 C7：官方 subType 分类
                    // isEPOrSingle，与歌手页同源）过滤后
                    // 累积，more=false 或空页判耗尽。
                    do {
                        let result = try await LXCatalogService.artistAlbums(
                            artistID: artistID, limit: 100, offset: offset)
                        let filtered: [AlbumSummary] = result.hotAlbums.filter {
                            epOnly ? $0.isEPOrSingle : !$0.isEPOrSingle
                        }
                        return (filtered, nil,
                                result.hotAlbums.isEmpty || !(result.more ?? false),
                                result.hotAlbums.count)
                    } catch {
                        return ([], nil, true, 0)
                    }
                }
            )
        case .lxArtistAlbums(let source, let artistID, let artistName, let title, let albums, let totalCount, let seedRawOffset, let epOnly, let backgroundURL):
            LXArtistAlbumGridView(
                title: title,
                albums: albums,
                source: source,
                artistName: artistName,
                artistID: artistID,
                backgroundURL: backgroundURL,
                totalCount: totalCount,
                seedRawOffset: seedRawOffset,
                pageLoader: artistID.map { id in
                    { offset in
                        // QQ 完整专辑页续拉（build128）：
                        // GetAlbumList 原始行数推进偏移，
                        // 不足页/空页判耗尽（build127
                        // 口径）；分类按 isEPOrSingle 过滤。
                        let page = await LXCatalogService.artistAlbumsPage(
                            source: source, artistID: id, offset: offset, limit: 100)
                        let filtered: [LXCatalogService.LXArtistAlbum] = page.albums.filter {
                            $0.isEPOrSingle == epOnly
                        }
                        return (filtered, nil,
                                page.rawCount == 0 || page.rawCount < 100,
                                page.rawCount)
                    }
                }
            )
        case .lxArtistAllSongs(let source, let artistID, let tracks, let totalCount, let backgroundURL):
            ArtistAllSongsView(
                title: "歌曲排行",
                tracks: tracks,
                source: .none,
                backgroundURL: backgroundURL,
                totalCount: totalCount,
                pageLoader: artistID.map { id in
                    { offset in
                        // 耗尽以原始行数判定（build127）：
                        // 空页或原始行数不足请求页大小；
                        // 不再以解析条数/总量提前截断
                        // （QQ 页大小修复前每页只回 30 条
                        // 会误停，原始行数可多于官方计数）。
                        let page = await LXCatalogService.artistSongsPage(
                            source: source, artistID: id, offset: offset, limit: 50)
                        return (page.tracks, page.total,
                                page.tracks.isEmpty || page.rawCount < 50,
                                page.rawCount)
                    }
                }
            )
        }
    }
}

extension View {
    func playerChrome(detailWidth: CGFloat) -> some View {
        modifier(PlayerChromeModifier(detailWidth: detailWidth))
    }

    /// Pages clear the floating player bar with an explicit trailing
    /// `PlayerClearanceSpacer` in their scroll content; safeAreaPadding
    /// proved unreliable inside navigation stacks (#12).
    func playerContentInset() -> some View {
        self
    }

    func appDestinations() -> some View {
        AppDestinationsView { self }
    }
}

/// Trailing spacer for scrollable pages so the last row clears the
/// floating player bar.
struct PlayerClearanceSpacer: View {

    var body: some View {
        #if os(iOS)
        // 系统底栏 + accessory 的高度由 TabView 的 safe area
        // 自动给滚动内容留出，最后一行能滚到可见区；这里只留
        // 8pt 收尾间距，不再按旧悬浮 dock 的 136pt 预留。
        Color.clear.frame(height: 8)
        #else
        Color.clear.frame(height: Theme.Layout.playerChromeClearance + 8)
        #endif
    }
}

import SwiftUI

private struct OpenLoginKey: EnvironmentKey {
    static let defaultValue: () -> Void = {}
}

private struct OpenProfileKey: EnvironmentKey {
    static let defaultValue: () -> Void = {}
}

/// 当前页面所在 tab 的底栏 + 迷你播放器是否整组隐藏（设置页 /
/// 歌单详情链）。由 IOSMainWindow 的 tabStack 按 tab 注入，
/// PlayerClearanceSpacer 据此回收尾部留白。不在 tab 栈内的
/// 页面（如根部呈现的 sheet）取默认值 false，保持原留白。
private struct EchoDockHiddenKey: EnvironmentKey {
    static let defaultValue = false
}

/// 封面 zoom 转场命名空间：由 AppDestinationsView 声明并
/// 注入导航栈，各列表页封面以 matchedTransitionSource 登记
/// 为源，详情页以 navigationTransition(.zoom) 承接。栈外
/// 页面（如 macOS 侧栏直达）取 nil，源与转场自动退回
/// 系统默认。
private struct LibraryZoomNamespaceKey: EnvironmentKey {
    static let defaultValue: Namespace.ID? = nil
}

/// 搜索根页的详情 push 覆盖（#90 第 5 项）：系统 searchable
/// 托管下 zoom 源查找失效、搜索详情闪现，搜索根页注入此
/// 闭包后，结果卡与单曲菜单改走「先停用搜索呈现、落定
/// 后 push」，源在正常托管下被找到、zoom 与全局一致。
/// 非搜索根页为 nil，走普通 NavigationLink。
private struct DestinationPushOverrideKey: EnvironmentKey {
    static let defaultValue: ((Destination) -> Void)? = nil
}

extension EnvironmentValues {
    var libraryZoomNamespace: Namespace.ID? {
        get { self[LibraryZoomNamespaceKey.self] }
        set { self[LibraryZoomNamespaceKey.self] = newValue }
    }

    var destinationPushOverride: ((Destination) -> Void)? {
        get { self[DestinationPushOverrideKey.self] }
        set { self[DestinationPushOverrideKey.self] = newValue }
    }

    var openLogin: () -> Void {
        get { self[OpenLoginKey.self] }
        set { self[OpenLoginKey.self] = newValue }
    }

    var openProfile: () -> Void {
        get { self[OpenProfileKey.self] }
        set { self[OpenProfileKey.self] = newValue }
    }

    var echoDockHidden: Bool {
        get { self[EchoDockHiddenKey.self] }
        set { self[EchoDockHiddenKey.self] = newValue }
    }
}

struct PlayerChromeModifier: ViewModifier {
    @EnvironmentObject private var player: PlayerService
    let detailWidth: CGFloat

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
            .padding(.top, 12)
            .padding(.bottom, Theme.Layout.playerChromeClearance + 10)
            .padding(.trailing, 16)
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

enum Destination: Hashable {
    case playlist(Int)
    case toplist(Int)
    case lxPlaylist(source: LXCatalogPlatform, id: String)
    case album(Int)
    case lxAlbum(source: LXCatalogPlatform, id: String?, name: String,
                 artistName: String, coverURL: String?)
    case artist(Int)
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
        case .artist(let id):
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
        case .accountSync, .toplists, .collections, .cloud,
             .search, .localPlaylists, .neteaseSocial, .neteaseUser:
            return nil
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
    @ViewBuilder
    func libraryZoomTransition(_ id: String?, in namespace: Namespace.ID) -> some View {
        if let id {
            navigationTransition(.zoom(sourceID: id, in: namespace))
        } else {
            self
        }
    }

    /// 视图型 NavigationLink 的目标页承接 zoom：调用处从
    /// 栈根环境读出命名空间后显式传入（与 value 型链接的
    /// 直接挂载同口径）；命名空间缺失（栈外呈现）时不挂、
    /// 走系统默认转场。
    @ViewBuilder
    func libraryZoomDestination(_ id: String?, in namespace: Namespace.ID?) -> some View {
        if let id, let namespace {
            navigationTransition(.zoom(sourceID: id, in: namespace))
        } else {
            self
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
    @EnvironmentObject private var qqMusic: QQMusicSessionStore
    @EnvironmentObject private var kugou: KugouSessionStore
    @State private var loading = false
    private var isQQ: Bool { platform == .tx }
    private var loggedIn: Bool { isQQ ? qqMusic.isLoggedIn : kugou.isLoggedIn }

    var body: some View {
        List {
            if loggedIn {
                Section("账号资料") {
                    if let name = isQQ ? qqMusic.profileName : kugou.profileName { Text(name) }
                    if let count = isQQ ? qqMusic.follows : kugou.follows { Text("关注：\(count)") }
                    if let count = isQQ ? qqMusic.fans : kugou.fans { Text("粉丝：\(count)") }
                    if let error = isQQ ? qqMusic.profileError : kugou.profileError {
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
        if isQQ { await qqMusic.refreshProfile() } else { await kugou.refreshProfile() }
    }
}

#endif

struct NeteaseSocialListView: View {
    let uid: Int
    let kind: NeteaseAPI.SocialKind
    @EnvironmentObject private var account: AccountStore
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
                                    Text(signature).font(.caption).foregroundStyle(.secondary).lineLimit(2)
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
            VStack(alignment: .leading, spacing: 24) {
                profileHeader
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 0) {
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
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    if let detailError {
                        Text(detailError).font(.caption).foregroundStyle(.secondary)
                        Button("重试个人资料") { Task { await loadDetail() } }
                    }
                    Divider()
                    Text("公开歌单").font(.title3.bold())
                    if loading { ProgressView() }
                    if let error {
                        Text(error).foregroundStyle(.secondary)
                        Button("重试歌单") { Task { await loadPlaylists() } }
                    }
                    ForEach(playlists) { playlist in
                        NavigationLink(value: Destination.playlist(playlist.id)) { Text(playlist.name) }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 8)
                    }
                    if !loading && error == nil && playlists.isEmpty { Text("暂无公开歌单") }
                }
                .padding(.horizontal, 20)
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
        VStack(spacing: 14) {
            CachedAsyncImage(url: (displayedProfile.avatarUrl ?? profile.avatarUrl)?.resizedImageURL(320)) {
                Image(systemName: "person.crop.circle.fill")
                    .resizable().foregroundStyle(.secondary)
            }
            .frame(width: 104, height: 104)
            .clipShape(Circle())
            .overlay(Circle().stroke(.white.opacity(0.8), lineWidth: 3))
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(displayedProfile.nickname).font(.title2.bold())
                if let level = detail?.level, level >= 0 {
                    Text("Lv.\(level)").font(.subheadline.bold())
                }
            }
            Text("网易云音乐 · uid \(profile.userId)").font(.caption).foregroundStyle(.secondary)
            if let signature = displayedProfile.signature, !signature.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(signature)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, 24)
        .padding(.top, 64)
        .padding(.bottom, 24)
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
        VStack(spacing: 5) {
            Text(count.map { $0 >= 0 ? String($0) : "—" } ?? "—")
                .font(.title3.bold())
            Text(title).font(.caption).foregroundStyle(.secondary)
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
    @Environment(\.echoDockHidden) private var dockHidden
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
            // push 的下级页接力隐藏系统底栏：歌单详情链/设置
            // 期间整条链都不露底栏，退出链后 echoDockHidden
            // 复位、底栏自动回来。
            .toolbar(dockHidden ? .hidden : .automatic, for: .tabBar)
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
        case .artist(let id):
            ArtistDetailView(artistID: id)
                .libraryZoomTransition(destination.zoomSourceID, in: libraryZoomNamespace)
        case .lxArtist(let source, let name, let avatarURL, let artistID):
            LXArtistDetailView(source: source, artistName: name, avatarURL: avatarURL,
                               artistID: artistID)
                .libraryZoomTransition(destination.zoomSourceID, in: libraryZoomNamespace)
        case .daily:
            // 每日推荐同属歌单详情链入口：入口标记挂在
            // destination 上；zoom 源是首页每日推荐卡。
            DailySongsView()
                .playlistChainEntry()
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

/// 歌单详情链入口标记：挂在歌单详情页（含 toplist、LX、
/// 本地、红心、每日推荐）上。出现时请求主窗口隐藏底栏 +
/// 迷你播放器，消失时上报（主窗口结合栈深判断是被下级页
/// 盖住还是退出链）。下级页面不带此标记，靠栈深维持隐藏；
/// 返回歌单列表后由主窗口清除链、恢复底栏。
struct PlaylistChainEntryModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .onAppear {
                #if os(iOS)
                BottomDockVisibilityStore.shared.requestPlaylistChainEntry()
                #endif
            }
            .onDisappear {
                #if os(iOS)
                BottomDockVisibilityStore.shared.reportPlaylistEntryDisappeared()
                #endif
            }
    }
}

extension View {
    func playlistChainEntry() -> some View {
        modifier(PlaylistChainEntryModifier())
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

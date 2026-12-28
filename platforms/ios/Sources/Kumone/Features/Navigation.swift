import SwiftUI
#if os(iOS)
import UIKit
#endif

private struct OpenLoginKey: EnvironmentKey {
    static let defaultValue: () -> Void = {}
}

private struct OpenProfileKey: EnvironmentKey {
    static let defaultValue: () -> Void = {}
}

/// 打开插件管理（阶段4）：无插件空态的「去插件管理」
/// 入口经此环境动作抵达插件管理页，注入点在
/// IOSMainWindow（仿 openLogin）。
private struct OpenPluginManagerKey: EnvironmentKey {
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

    var openPluginManager: () -> Void {
        get { self[OpenPluginManagerKey.self] }
        set { self[OpenPluginManagerKey.self] = newValue }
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
    case daily(platform: LXCatalogPlatform? = nil)
    case accountSync
    case toplists
    case recents
    case collections
    case cloud
    case search(String)
    case localPlaylists
    case localPlaylist(UUID)
    case likedSongs
    /// 插件管理（阶段4）：无插件空态与账号页未启用行
    /// 的引导落点，目标为 PluginManagerView。
    case pluginManager
    // #123 栈序统一：原视图型 NavigationLink / item 型
    // navigationDestination 呈现的页面全部收进 value 路由，
    // 保证 path 驱动的栈里每一次 push 都在 path 内、顺序
    // 恒为追加在栈顶。
    case accountPlaylist(AccountPlaylistRoute)
    case accountPlaylists
    case platformPlaylistsAll(LXCatalogPlatform)
    case listeningRank(LXCatalogPlatform)
    /// QQ 在听热度榜（fix265 宿主自组榜）：推荐页第二页
    /// 「在听」卡点进详情页，不再点卡起播热歌榜。
    case qqListeningHeat
    /// QQ 歌手漫游官方 Mix 详情页（fix265）：卡身点进
    /// 列表，卡上播放键直接起播不进详情。
    case qqSingerMix
    case listeningReport
    case homePlaylistsAll(LXCatalogPlatform)
    case likedSimilarAll(LXCatalogPlatform)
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
        case .daily(let platform):
            return "daily|\(platform?.rawValue ?? "default")"
        case .accountPlaylist(let route):
            return "playlist|\(route.platform.rawValue)|\(route.id)"
        // 我的页听歌排行入口与听歌报告卡同歌单入口走
        // zoom 形变（#125）：源为入口/卡片本身。
        case .listeningRank(let platform):
            return "listeningRank|\(platform.rawValue)"
        case .listeningReport:
            return "listeningReport"
        case .qqListeningHeat:
            return "qqListeningHeat"
        case .qqSingerMix:
            return "qqSingerMix"
        case .accountSync, .toplists, .collections, .cloud,
             .search, .localPlaylists, .pluginManager,
             .accountPlaylists,
             .platformPlaylistsAll,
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
             .likedSongs, .accountPlaylist, .qqListeningHeat, .qqSingerMix, .artistAllSongs,
             .artistAlbums, .lxArtistAllSongs, .lxArtistAlbums:
            return true
        case .accountSync, .toplists, .collections, .cloud, .search,
             .localPlaylists, .pluginManager,
             .accountPlaylists,
             .platformPlaylistsAll, .listeningRank, .listeningReport,
             .homePlaylistsAll, .likedSimilarAll,
             .followedArtistsAll:
            return false
        }
    }

    /// 自带 ArtistTopBar 返回键的页面（顶行已同行）；
    /// 其余 pushed 页面走系统返回，iPad 上由
    /// PadAlignedBackButton 收进悬浮栏同行。
    var hasOwnTopBar: Bool {
        switch self {
        // 2026-12-28 听歌排行 / 推荐详情改成歌单详情同架构
        // 后自画 ArtistTopBar（含返回键），iPad 不再叠系统
        // 悬浮返回钮。
        case .playlist, .toplist, .lxPlaylist, .album, .lxAlbum,
             .artist, .lxArtist, .localPlaylist, .accountPlaylist,
             .listeningRank, .likedSimilarAll:
            return true
        case .daily, .accountSync, .toplists, .recents, .collections,
             .cloud, .search, .localPlaylists, .likedSongs,
             .pluginManager, .accountPlaylists, .platformPlaylistsAll,
             .qqListeningHeat, .qqSingerMix,
             .listeningReport, .homePlaylistsAll,
             .followedArtistsAll, .artistAllSongs, .artistAlbums,
             .lxArtistAllSongs, .lxArtistAlbums:
            return false
        }
    }
}


/// iPad 全部页面返回键与顶部悬浮栏并行（2026-12-25
/// 扩范围）：系统导航栏返回键落在悬浮栏下一行，
/// iPad 上隐藏系统返回、改自绘 44 圆玻璃钮钉在
/// 状态栏行（top 30，与悬浮栏同行等高）；iPhone
/// 与 macOS 原样不动。无返回键的根页不挂此修饰符。
struct PadAlignedBackButton: ViewModifier {
    @Environment(\.dismiss) private var dismiss

    private var isPad: Bool {
        #if os(iOS)
        return UIDevice.current.userInterfaceIdiom == .pad
        #else
        return false
        #endif
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        if isPad {
            content
                .navigationBarBackButtonHidden(true)
                .overlay(alignment: .topLeading) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 17, weight: .semibold))
                            .frame(width: 44, height: 44)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .modifier(PadBackGlass())
                    .accessibilityLabel("返回")
                    .padding(.leading, 16)
                    .padding(.top, 30)
                    .ignoresSafeArea(.container, edges: .top)
                }
        } else {
            content
        }
    }
}

private struct PadBackGlass: ViewModifier {
    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            content.glassEffect(.regular.interactive(), in: Circle())
        } else {
            content.background(.ultraThinMaterial, in: Circle())
        }
    }
}

extension View {
    func padAlignedBackButton() -> some View {
        modifier(PadAlignedBackButton())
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


private struct PadBackGate: ViewModifier {
    let hasOwnTopBar: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if hasOwnTopBar {
            content
        } else {
            content.padAlignedBackButton()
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
            .modifier(PadBackGate(hasOwnTopBar: destination.hasOwnTopBar))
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
        case .daily(let platform):
            // zoom 源是首页每日推荐卡。
            DailySongsView(targetPlatform: platform)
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
        case .pluginManager:
            PluginManagerView()
        case .accountPlaylist(let route):
            AccountPlaylistDestinationView(route: route)
                .libraryZoomTransition(destination.zoomSourceID, in: libraryZoomNamespace)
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
        case .qqListeningHeat:
            QQListeningHeatView()
                .libraryZoomTransition(destination.zoomSourceID, in: libraryZoomNamespace)
        case .qqSingerMix:
            QQSingerMixView()
                .libraryZoomTransition(destination.zoomSourceID, in: libraryZoomNamespace)
        case .homePlaylistsAll(let platform):
            HomePlaylistsAllView(platform: platform)
        case .likedSimilarAll(let platform):
            LikedSimilarAllView(platform: platform)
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
                        // fix170: 耗尽按官方总量判定（服务层
                        // 已填满本页并回送 total），总量未知
                        // 时回退不足页口径。
                        let exhausted = page.albums.isEmpty
                            || (page.total.map { offset + page.rawCount >= $0 }
                                ?? (page.rawCount < 100))
                        return (filtered, page.total, exhausted, page.rawCount)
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
                        // 耗尽以服务层 hasMore 判定
                        // （fix170：插件单批可小于请求
                        // 页大小，原始行数不足 50 不再
                        // 等于耗尽）；空页恒耗尽。
                        let page = await LXCatalogService.artistSongsPage(
                            source: source, artistID: id, offset: offset, limit: 50)
                        return (page.tracks, page.total,
                                page.tracks.isEmpty || !page.hasMore,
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

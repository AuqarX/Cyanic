import SwiftUI
#if os(iOS)
import UIKit
#endif
import Observation
import UniformTypeIdentifiers

extension Notification.Name {
    /// 跳转资料库 tab 并选中指定段（userInfo["segment"] 为
    /// LibrarySegment.rawValue）。「我的」页收藏球与 iPad
    /// 侧栏本地收藏入口都走它，收藏数据只在资料库呈现。
    static let echoOpenLibrary = Notification.Name("echo.openLibrary")
}

/// 资料库四段（原「歌单」tab 改造，2026-12-14 定版）。
enum LibrarySegment: String, CaseIterable, Identifiable {
    case playlists
    case artists
    case albums
    case downloads

    var id: String { rawValue }

    var title: String {
        switch self {
        case .playlists: return "歌单"
        case .artists: return "歌手"
        case .albums: return "专辑"
        case .downloads: return "已下载"
        }
    }
}

/// 「资料库」页：头部大标题 + 系统液态玻璃分段横条（歌单 /
/// 歌手 / 专辑 / 已下载）。歌单段合并本地歌单与网易云/QQ 云端
/// 歌单、官方收藏歌单；歌手/专辑段承接原「收藏」页的官方
/// 关注歌手与收藏专辑（OfficialCollectionsService 数据与同步
/// 逻辑不变，只换呈现位置）；已下载段复用 DownloadManager。
/// 各段右上角 ••• 走系统 Menu 液态玻璃胀开，呈现/排序选择
/// 持久化。tab 根页用自绘大标题头，push 进入时用系统导航栏。
struct LibraryView: View {
    var isTabRoot: Bool = true
    var initialSegment: LibrarySegment = .playlists

    @State private var segment: LibrarySegment
    @State private var store = LocalPlaylistStore.shared
    private var favorites = FavoritesStore.shared
    private var cloudFavorites = CloudFavoriteStore.shared
    @State private var downloads = DownloadManager.shared
    @Environment(AccountStore.self) private var account
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    /// iPad regular：右上筛选球与 +••• 胶囊撑到 44
    /// 与顶部悬浮栏等高同行（TabRootHeader 钉行位）；
    /// iPhone 与分屏窄窗原 40。
    private var padHeaderAligned: Bool {
        #if os(iOS)
        return UIDevice.current.userInterfaceIdiom == .pad && horizontalSizeClass == .regular
        #else
        return false
        #endif
    }
    private var pendingSync = PendingFavoriteSyncStore.shared
    private var player: PlayerService { PlayerService.shared }
    @State private var showImport = false
    @State private var showCreate = false
    @State private var newName = ""

    // 呈现与排序（持久化）。
    @AppStorage("cyanic.library.playlistLayout") private var playlistLayoutRaw = LibraryLayout.list.rawValue
    @AppStorage("cyanic.library.playlistSort") private var playlistSortRaw = PlaylistSort.manual.rawValue
    @AppStorage("cyanic.library.playlistPlatformFilter") private var playlistFilterRaw = PlaylistPlatformFilter.all.rawValue
    @AppStorage("cyanic.library.artistSort") private var artistSortRaw = ArtistSort.name.rawValue
    @AppStorage("cyanic.library.albumLayout") private var albumLayoutRaw = LibraryLayout.grid.rawValue
    @AppStorage("cyanic.library.albumSort") private var albumSortRaw = AlbumSort.name.rawValue
    @AppStorage("cyanic.library.downloadSort") private var downloadSortRaw = DownloadSort.date.rawValue
    // 平台筛选四段共用一份状态（playlistFilterRaw）：切
    // 分区时筛选球图标与口径不跳变（#85）。旧的歌手/专辑/
    // 已下载三段独立键弃用，统一读歌单段这份。

    // 云端歌单与官方收藏的合并加载状态。
    @State private var cloudSummaries: [LXCatalogPlatform: [CachedPlaylistSummary]] = [:]
    @State private var cloudErrors: [LXCatalogPlatform: String] = [:]
    @State private var collections: [LXCatalogPlatform: OfficialCollectionsService.Collections] = [:]
    @State private var collectionsErrors: [LXCatalogPlatform: String] = [:]
    @State private var isLoading = false
    @State private var loadGeneration = 0
    /// 手动排序拖拽状态（A14）：源 id 与悬停目标
    /// 计数同住一个 MainActor 状态盒，DropDelegate
    /// 回调经盒写入，不跨隔离捕获 Binding。
    @State private var dragState = PlaylistDragState()

    // 派生数据缓存（性能治理，审计 #4）：筛选/排序/分组
    // 结果只在输入变化时重算，body 求值直接读缓存，不再
    // 每次重算 localizedStandardCompare 排序链。刷新点：
    // load() 落地、收藏/本地歌单/下载记录变化、排序筛选
    // 变化、待同步意图变化（见 refreshDerivedCaches）。
    @State private var cachedPlaylistEntries: [LibraryPlaylistEntry] = []
    @State private var cachedAllArtistEntries: [LibraryArtistEntry] = []
    @State private var cachedArtistEntries: [LibraryArtistEntry] = []
    @State private var cachedAllAlbumEntries: [LibraryAlbumEntry] = []
    @State private var cachedAlbumEntries: [LibraryAlbumEntry] = []
    @State private var cachedAlbumGroups: [(artist: String, albums: [LibraryAlbumEntry])] = []
    @State private var cachedSortedDownloadRecords: [DownloadManager.Record] = []
    @State private var cachedDownloadGroups: [(artist: String, records: [DownloadManager.Record])] = []

    private func refreshDerivedCaches() {
        cachedPlaylistEntries = computePlaylistEntries()
        cachedAllArtistEntries = allArtistEntries
        cachedArtistEntries = cachedAllArtistEntries.filter { artistFilter.matches(platform: $0.platform) }
        cachedAllAlbumEntries = allAlbumEntries
        cachedAlbumEntries = cachedAllAlbumEntries.filter { albumFilter.matches(platform: $0.platform) }
        let groupedAlbums = Dictionary(grouping: cachedAlbumEntries) {
            $0.artistName.isEmpty ? "未知歌手" : $0.artistName
        }
        cachedAlbumGroups = groupedAlbums.keys
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .map { artist in
                (artist: artist, albums: (groupedAlbums[artist] ?? []).sorted {
                    $0.name.localizedStandardCompare($1.name) == .orderedAscending
                })
            }
        cachedSortedDownloadRecords = sortDownloadRecords(filteredDownloadRecords)
        let groupedDownloads = Dictionary(grouping: cachedSortedDownloadRecords) {
            $0.track.artistNames.isEmpty ? "未知歌手" : $0.track.artistNames
        }
        cachedDownloadGroups = groupedDownloads.keys
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .map { (artist: $0, records: groupedDownloads[$0] ?? []) }
    }

    private static let topAnchor = "libraryTop"
    private static let accountPlatforms: [LXCatalogPlatform] = [.wy, .tx, .qs]

    init(isTabRoot: Bool = true, initialSegment: LibrarySegment = .playlists) {
        self.isTabRoot = isTabRoot
        self.initialSegment = initialSegment
        _segment = State(initialValue: initialSegment)
    }

    var body: some View {
        scrollContent
        .sheet(isPresented: $showImport) {
            ImportPlaylistSheet()
        }
        .alert("新建本地歌单", isPresented: $showCreate) {
            TextField("歌单名称", text: $newName)
            Button("创建") {
                _ = store.create(name: newName)
                newName = ""
            }
            Button("取消", role: .cancel) { newName = "" }
        }
        .task {
            refreshDerivedCaches()
            await load()
        }
        .onChange(of: favorites.items) { _, _ in refreshDerivedCaches() }
        .onChange(of: store.playlists) { _, _ in refreshDerivedCaches() }
        .onChange(of: downloads.records) { _, _ in refreshDerivedCaches() }
        .onChange(of: playlistSortRaw) { _, newValue in
            refreshDerivedCaches()
            // A14：切出手动排序模式清全部拖拽状态，
            // 进行中的拖拽不把 draggingID 带进新模式。
            if PlaylistSort(rawValue: newValue) != .manual {
                dragState.clear()
            }
        }
        .onChange(of: playlistFilterRaw) { _, _ in refreshDerivedCaches() }
        .onChange(of: artistSortRaw) { _, _ in refreshDerivedCaches() }
        .onChange(of: albumSortRaw) { _, _ in refreshDerivedCaches() }
        .onChange(of: downloadSortRaw) { _, _ in refreshDerivedCaches() }
        .onChange(of: pendingSync.entries.map { "\($0.entityKey)|\($0.liked)" }) { _, _ in
            Task { @MainActor in refreshDerivedCaches() }
        }
        .onAppear {
            // 登录态在别处变化后回来：还没有任何云端数据时补拉。
            if !isLoading, cloudSummaries.isEmpty, collections.isEmpty,
               Self.accountPlatforms.contains(where: PlatformPlaylistLoader.isLoggedIn) {
                Task { await load() }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .echoOpenLibrary)) { note in
            if let raw = note.userInfo?["segment"] as? String,
               let target = LibrarySegment(rawValue: raw) {
                segment = target
            }
        }
    }

    private var scrollContent: some View {
        ScrollViewReader { proxy in
            Group {
                if isTabRoot {
                    scrollView
                        .tabRootHeader(title: "资料库", resetID: segmentResetID) { headerTrailing }
                } else {
                    scrollView
                        .navigationTitle("资料库")
                        #if os(iOS)
                        .navigationBarTitleDisplayMode(.inline)
                        #endif
                        .toolbar {
                            #if os(iOS)
                            ToolbarItem(placement: .topBarTrailing) { headerTrailing }
                            #else
                            ToolbarItem(placement: .primaryAction) { headerTrailing }
                            #endif
                        }
                }
            }
            .onChange(of: segment) { _, _ in
                #if os(iOS)
                Haptics.selectionHaptic()
                #endif
                // 切段回顶不带动画：带动画的 scrollTo 会让头
                // 部折叠进度逐帧经过中间值，出现大/小标题同
                // 框的中间态（#85 视频1）。
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    proxy.scrollTo(Self.topAnchor, anchor: .top)
                }
            }
        }
    }

    /// 头部修饰符直接挂在 ScrollView 上，自绘大标题的滚动
    /// 折叠追踪才落到这条滚动视图。分段横条在滚动内容流
    /// 内（不再用 safeAreaInset 固定）：下拉刷新时随页面
    /// 一起下移，且不带单独背景条，避免与折叠栏毛玻璃
    /// 双层叠加出重影。
    private var scrollView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.page) {
                // 顶部 8pt 留白做成锚点自身的高度而非 VStack
                // 的 padding：scrollTo(.top) 的落点偏移因此为
                // 0，与内容短于视口的段被系统钳制的偏移一致，
                // 四段静止时横条屏幕位置与头部折叠态像素级
                // 一致（原 padding 使高内容段落点偏移为 8，
                // 切段时横条跳 8pt）。横条内容 Y 不变（8+16）。
                Color.clear.frame(height: 8).id(Self.topAnchor)
                segmentBar
                segmentContent
                PlayerClearanceSpacer()
            }
            // 切段不做内容交叉动画：动画会牵动头部折叠与尾
            // 随玻璃的几何插值，顶栏在切段瞬间跳变（#85）。
        }
        .refreshable { await load() }
    }

    /// 系统液态玻璃横条：分段选择器可点选也可滑动切换。
    /// 不给横条单独做背景（iOS 26 分段控件自带玻璃）。
    private var segmentBar: some View {
        Picker("资料库分类", selection: $segment) {
            ForEach(LibrarySegment.allCases) { item in
                Text(item.title).tag(item)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .padding(.horizontal, Theme.Layout.contentInset)
    }

    @ViewBuilder
    private var segmentContent: some View {
        switch segment {
        case .playlists: playlistsSegment
        case .artists: artistsSegment
        case .albums: albumsSegment
        case .downloads: downloadsSegment
        }
    }

    // MARK: - Header trailing

    /// 头部复位令牌：分段序号变化即令头部折叠状态归零，
    /// 与切段回顶同帧（见 TabRootHeaderModifier.resetID）。
    private var segmentResetID: Int {
        LibrarySegment.allCases.firstIndex(of: segment) ?? 0
    }

    /// 四个分区右上按钮组合完全一致：平台筛选球 + 「+ •••」
    /// 胶囊，切段不增减按钮、不换组合（#85）。+ 的导入/新建
    /// 是全局动作，任一分区可用；••• 菜单内容按分区切换。
    private var headerTrailing: some View {
        HStack(spacing: Theme.Spacing.md) {
            platformFilterMenu
            addDotsCapsule
        }
    }

    /// + 与 ••• 同装一个液态玻璃胶囊（四段同款）。
    private var addDotsCapsule: some View {
        HStack(spacing: Theme.Spacing.none) {
            Menu {
                Button {
                    showImport = true
                } label: {
                    Label("导入歌单", systemImage: "square.and.arrow.down")
                }
                Button {
                    showCreate = true
                } label: {
                    Label("新建本地歌单", systemImage: "plus")
                }
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 42, height: padHeaderAligned ? 44 : 40)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("导入或新建歌单")

            Menu {
                segmentDotsMenu
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(.primary)
                    .frame(width: 42, height: padHeaderAligned ? 44 : 40)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("呈现与排序")
        }
        .modifier(LibraryGlassCapsule())
    }

    /// ••• 菜单内容按当前分区切换（按钮本体四段一致）。
    @ViewBuilder
    private var segmentDotsMenu: some View {
        switch segment {
        case .playlists: playlistMenu
        case .artists: artistMenu
        case .albums: albumMenu
        case .downloads: downloadMenu
        }
    }

    @ViewBuilder
    private var playlistMenu: some View {
        Picker("呈现", selection: playlistLayoutBinding) {
            Text("格状").tag(LibraryLayout.grid)
            Text("列表").tag(LibraryLayout.list)
        }
        Divider()
        Picker("排序", selection: playlistSortBinding) {
            Text("手动").tag(PlaylistSort.manual)
            Text("名称（A-Z）").tag(PlaylistSort.name)
            Text("加入日期").tag(PlaylistSort.dateAdded)
        }
    }

    @ViewBuilder
    private var artistMenu: some View {
        Picker("排序", selection: artistSortBinding) {
            Text("名称（A-Z）").tag(ArtistSort.name)
            Text("加入日期").tag(ArtistSort.dateAdded)
        }
    }

    @ViewBuilder
    private var albumMenu: some View {
        Picker("呈现", selection: albumLayoutBinding) {
            Text("格状").tag(LibraryLayout.grid)
            Text("列表").tag(LibraryLayout.list)
        }
        Divider()
        Picker("排序", selection: albumSortBinding) {
            Text("名称").tag(AlbumSort.name)
            Text("加入日期").tag(AlbumSort.dateAdded)
            Text("艺人").tag(AlbumSort.artist)
            Text("年份").tag(AlbumSort.year)
        }
    }

    @ViewBuilder
    private var downloadMenu: some View {
        Picker("排序", selection: downloadSortBinding) {
            Text("名称").tag(DownloadSort.name)
            Text("歌手").tag(DownloadSort.artist)
            Text("日期").tag(DownloadSort.date)
        }
    }

    /// 切换平台（筛选歌单来源）：模板图标菜单，顺序网易云 /
    /// QQ / 本地 / 全部；选中靠文字加粗、无对勾
    /// （与全站平台切换菜单同口径）。
    private var platformFilterMenu: some View {
        Menu {
            ForEach(PlaylistPlatformFilter.menuOrder) { option in
                let selected = option == playlistFilter
                Button {
                    playlistFilterRaw = option.rawValue
                } label: {
                    Label {
                        Text(option.displayName)
                            .font(AppFont.font(.body, weight: selected ? .bold : .regular))
                    } icon: {
                        option.glyph
                            .foregroundStyle(.primary)
                    }
                }
            }
        } label: {
            playlistFilter.glyph
                .foregroundStyle(.primary)
                .frame(width: padHeaderAligned ? 44 : 40, height: padHeaderAligned ? 44 : 40)
                .contentShape(Circle())
                .modifier(LibraryGlassCircle())
        }
        .accessibilityLabel("筛选平台，当前\(playlistFilter.displayName)")
    }

    // MARK: - Persisted option bindings

    private var playlistLayout: LibraryLayout {
        LibraryLayout(rawValue: playlistLayoutRaw) ?? .list
    }
    private var playlistLayoutBinding: Binding<LibraryLayout> {
        Binding(get: { playlistLayout }, set: { playlistLayoutRaw = $0.rawValue })
    }
    private var playlistSort: PlaylistSort {
        PlaylistSort(rawValue: playlistSortRaw) ?? .manual
    }
    private var playlistSortBinding: Binding<PlaylistSort> {
        Binding(get: { playlistSort }, set: { playlistSortRaw = $0.rawValue })
    }
    private var playlistFilter: PlaylistPlatformFilter {
        PlaylistPlatformFilter(rawValue: playlistFilterRaw) ?? .all
    }
    private var artistSort: ArtistSort {
        ArtistSort(rawValue: artistSortRaw) ?? .name
    }
    private var artistSortBinding: Binding<ArtistSort> {
        Binding(get: { artistSort }, set: { artistSortRaw = $0.rawValue })
    }
    private var albumLayout: LibraryLayout {
        LibraryLayout(rawValue: albumLayoutRaw) ?? .grid
    }
    private var albumLayoutBinding: Binding<LibraryLayout> {
        Binding(get: { albumLayout }, set: { albumLayoutRaw = $0.rawValue })
    }
    private var albumSort: AlbumSort {
        AlbumSort(rawValue: albumSortRaw) ?? .name
    }
    private var albumSortBinding: Binding<AlbumSort> {
        Binding(get: { albumSort }, set: { albumSortRaw = $0.rawValue })
    }
    private var downloadSort: DownloadSort {
        DownloadSort(rawValue: downloadSortRaw) ?? .date
    }
    private var downloadSortBinding: Binding<DownloadSort> {
        Binding(get: { downloadSort }, set: { downloadSortRaw = $0.rawValue })
    }
    /// 四段共用同一平台筛选（与歌单段同一份状态）：切段
    /// 时筛选球图标与口径保持不变。
    private var artistFilter: PlaylistPlatformFilter { playlistFilter }
    private var albumFilter: PlaylistPlatformFilter { playlistFilter }
    private var downloadFilter: PlaylistPlatformFilter { playlistFilter }

    // MARK: - Loading

    private var loggedInPlatforms: [LXCatalogPlatform] {
        Self.accountPlatforms.filter(PlatformPlaylistLoader.isLoggedIn)
    }

    /// 云端歌单与官方收藏一次合并加载：先画缓存，再各平台
    /// 并行拉取（歌单走 PlatformPlaylistListCache 合并请求，
    /// 收藏走 OfficialCollectionsService 官方接口）。单平台
    /// 失败只记该平台错误，不拖垮其他平台与本地数据。
    @MainActor
    private func load() async {
        loadGeneration &+= 1
        let generation = loadGeneration
        let platforms = loggedInPlatforms
        guard !platforms.isEmpty else { return }
        for platform in platforms {
            if let cached = PlatformPlaylistLoader.cachedSummaries(platform: platform) {
                cloudSummaries[platform] = cached
            }
        }
        refreshDerivedCaches()
        isLoading = true
        defer { if generation == loadGeneration { isLoading = false } }

        await withTaskGroup(of: LibraryLoadResult.self) { group in
            for platform in platforms {
                group.addTask {
                    do {
                        let summaries = try await PlatformPlaylistLoader.loadSummaries(platform: platform)
                        return .summaries(platform, .success(summaries))
                    } catch {
                        return .summaries(platform, .failure(LibraryLoadFailure(message: error.localizedDescription)))
                    }
                }
                group.addTask {
                    do {
                        let loaded = try await OfficialCollectionsService.loadCollections(platform: platform)
                        return .collections(platform, .success(loaded))
                    } catch {
                        return .collections(platform, .failure(LibraryLoadFailure(message: error.localizedDescription)))
                    }
                }
            }
            for await result in group {
                guard generation == loadGeneration, !Task.isCancelled else { return }
                switch result {
                case .summaries(let platform, .success(let summaries)):
                    cloudSummaries[platform] = summaries
                    cloudErrors[platform] = nil
                case .summaries(let platform, .failure(let error)):
                    if cloudSummaries[platform]?.isEmpty != false {
                        cloudErrors[platform] = error.message
                    }
                case .collections(let platform, .success(let loaded)):
                    collections[platform] = loaded
                    collectionsErrors[platform] = nil
                case .collections(let platform, .failure(let error)):
                    if collections[platform] == nil {
                        collectionsErrors[platform] = error.message
                    }
                }
                // 每平台数据落地即刷新派生缓存，保持原
                // 逐平台渐进上屏（不在 body 里现算）。
                refreshDerivedCaches()
            }
        }
        refreshDerivedCaches()
    }

    private func sectionBanner(_ text: String) -> some View {
        HStack(spacing: Theme.Spacing.md) {
            Image(systemName: "exclamationmark.triangle")
            Text(text)
                .font(AppFont.font(.footnote))
            Spacer(minLength: Theme.Spacing.none)
            Button("重试") {
                Task { await load() }
            }
            .font(AppFont.font(.footnote, weight: .semibold))
        }
        .foregroundStyle(.secondary)
        .padding(Theme.Spacing.xl)
        .cyanStaticSurface(in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        .padding(.horizontal, Theme.Layout.contentInset)
    }

    // MARK: - Playlists segment

    @ViewBuilder
    private var playlistsSegment: some View {
        // The local library decodes off the main actor at
        // launch; treat "not decoded yet" as loading so the
        // empty state never flashes before the playlists land.
        if isLoading || !store.isLoaded, cachedPlaylistEntries.isEmpty {
            ProgressView()
                .frame(maxWidth: .infinity, minHeight: 300)
        } else {
            if let banner = playlistsBannerText {
                sectionBanner(banner)
            }
            if cachedPlaylistEntries.isEmpty {
                playlistsEmptyState
            } else if playlistLayout == .grid {
                playlistGrid
            } else {
                playlistList
            }
        }
    }

    private var playlistsBannerText: String? {
        let failed = loggedInPlatforms.filter {
            cloudErrors[$0] != nil && (cloudSummaries[$0]?.isEmpty ?? true)
        }
        guard !failed.isEmpty else { return nil }
        return "\(failed.map(\.displayName).joined(separator: "、"))歌单读取失败，其他歌单已正常显示"
    }

    /// 歌单段空态是否需要登录引导（#137 A12）：与
    /// 歌手/专辑段 notLoggedInState 对齐——筛选的
    /// 平台未登录、或全部筛选下无任何平台登录时，
    /// 先引导登录，不让用户误以为云端歌单丢失；
    /// 本地筛选不引导（本地歌单与登录无关）。
    private var playlistLoginGuidance: (needed: Bool, platformName: String?) {
        if let platform = playlistFilter.platform {
            return loggedInPlatforms.contains(platform)
                ? (false, nil) : (true, platform.displayName)
        }
        if playlistFilter == .all, loggedInPlatforms.isEmpty {
            return (true, nil)
        }
        return (false, nil)
    }

    private var playlistsEmptyState: some View {
        VStack(spacing: Theme.Spacing.xxl) {
            if playlistLoginGuidance.needed {
                EmptyStateView(
                    icon: "person.crop.circle.badge.xmark",
                    title: playlistLoginGuidance.platformName.map { "还没有登录\($0)" } ?? "还没有登录音乐平台",
                    subtitle: "登录后这里会显示你的云端歌单，也可以先导入本地歌单")
                NavigationLink(value: Destination.accountSync) {
                    Text("去登录")
                        .font(AppFont.font(size: 15, weight: .semibold))
                        .padding(.horizontal, Theme.Spacing.section)
                        .padding(.vertical, Theme.Spacing.lg)
                        .background(Theme.accent, in: Capsule())
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
            } else {
                EmptyStateView(
                    icon: "music.note.list",
                    title: playlistFilter == .all ? "还没有歌单" : "该平台暂无歌单",
                    subtitle: "可以导入其他音乐软件的歌单，或在歌曲页面点“加入歌单”"
                )
            }
            Button {
                showImport = true
            } label: {
                Label("导入歌单", systemImage: "square.and.arrow.down")
            }
            .buttonStyle(.borderedProminent)
            .frame(minHeight: 44)
        }
        .frame(maxWidth: .infinity, minHeight: 360)
        .padding(.horizontal, Theme.Layout.contentInset)
    }

    /// 滚动窗口预取（#137，fix223 F10 窗口 24→12）：
    /// 当前格之后 12 张封面提前进缓存，快速滚动
    /// 不闪块；滑不到的预取减半。走预取 urgent
    /// 车道，不被首屏批量积压拖住；内存已驻留的
    /// 封面在预取内直接跳过。
    private func prefetchPlaylistWindow(from index: Int, maxPixelSize: Int) {
        let window = cachedPlaylistEntries.dropFirst(index + 1).prefix(12)
        let urls = window.compactMap { $0.coverURL?.resizedImageURL(maxPixelSize) }
        ImageCache.prefetch(urls: urls, maxPixelSize: maxPixelSize, urgent: true)
    }

    private func prefetchArtistWindow(from index: Int) {
        let window = cachedArtistEntries.dropFirst(index + 1).prefix(12)
        let urls = window.compactMap { $0.avatarURL?.resizedImageURL(160) }
        ImageCache.prefetch(urls: urls, maxPixelSize: 160, urgent: true)
    }

    private func prefetchAlbumWindow(
        from index: Int, in entries: [LibraryAlbumEntry], maxPixelSize: Int
    ) {
        let window = entries.dropFirst(index + 1).prefix(12)
        let urls = window.compactMap { $0.coverURL?.resizedImageURL(maxPixelSize) }
        ImageCache.prefetch(urls: urls, maxPixelSize: maxPixelSize, urgent: true)
    }

    /// 手动排序模式下本地歌单行的长按归拖拽独占
    /// （A14）：同行再挂 collectionContextMenu 会与
    /// onDrag 互抢长按、二者必有一方失效，故排序
    /// 模式下本地行不挂载长按菜单（菜单动作切回
    /// 名称/日期排序后恢复）；云端/收藏行不参与
    /// 拖拽、无冲突，菜单照常。
    private var manualSortDragActive: Bool {
        playlistSort == .manual
    }

    private func isLocalPlaylistEntry(_ entry: LibraryPlaylistEntry) -> Bool {
        if case .local = entry.kind { return true }
        return false
    }

    private var playlistList: some View {
        LazyVStack(spacing: Theme.Spacing.none) {
            ForEach(Array(cachedPlaylistEntries.enumerated()), id: \.element.id) { index, entry in
                playlistLink(entry) {
                    playlistRow(entry)
                }
                .modifier(PlaylistRowMenuModifier(
                    model: playlistMenuModel(entry),
                    extras: { playlistMenuExtras(entry) },
                    enabled: !(manualSortDragActive && isLocalPlaylistEntry(entry))
                ))
                .modifier(PlaylistDragModifier(
                    entry: entry,
                    enabled: manualSortDragActive,
                    dragState: dragState,
                    onMove: moveLocalPlaylist
                ))
                .onAppear { prefetchPlaylistWindow(from: index, maxPixelSize: 160) }
                if index < cachedPlaylistEntries.count - 1 {
                    Divider()
                        .padding(.leading, Theme.Layout.contentInset + 68)
                }
            }
        }
    }

    private var playlistGrid: some View {
        CardGrid(minWidth: 150) {
            ForEach(Array(cachedPlaylistEntries.enumerated()), id: \.element.id) { index, entry in
                playlistLink(entry) {
                    CoverCardBody(
                        coverURL: entry.coverURL?.resizedImageURL(384),
                        title: entry.name,
                        subtitle: entry.subtitle,
                        zoomSourceID: entry.zoomID
                    )
                    .overlay(alignment: .topTrailing) {
                        entry.platformGlyphBadge
                            .padding(Theme.Spacing.sm)
                    }
                }
                .buttonStyle(.interactiveCard)
                .collectionContextMenu(playlistMenuModel(entry)) {
                    playlistMenuExtras(entry)
                }
                .onAppear { prefetchPlaylistWindow(from: index, maxPixelSize: 384) }
            }
        }
        .padding(.horizontal, Theme.Layout.contentInset)
    }

    /// 全部走 value 导航（#123 栈序统一）：云端账号歌单
    /// 经 Destination.accountPlaylist 由账号歌单页呈现。
    @ViewBuilder
    private func playlistLink<Label: View>(
        _ entry: LibraryPlaylistEntry,
        @ViewBuilder label: () -> Label
    ) -> some View {
        switch entry.kind {
        case .local(let playlist):
            NavigationLink(value: Destination.localPlaylist(playlist.id)) { label() }
                .buttonStyle(.plain)
        case .cloud(let platform, let summary):
            // 全部走 value 导航：视图型 NavigationLink 在 path
            // 驱动的栈里是匿名 push，详情内菜单再追加 value
            // 目标会被插到本页之下（#123 栈序错位）。
            switch platform {
            case .wy:
                NavigationLink(value: Destination.playlist(Int(summary.id) ?? 0)) { label() }
                    .buttonStyle(.plain)
            case .tx:
                NavigationLink(value: Destination.lxPlaylist(source: .tx, id: summary.id)) { label() }
                    .buttonStyle(.plain)
            default:
                NavigationLink(value: Destination.accountPlaylist(AccountPlaylistRoute(
                    platform: platform, id: summary.id, name: summary.name,
                    coverURL: summary.coverURL, trackCount: summary.trackCount,
                    ownerId: summary.ownerId, isLiked: summary.isLiked))) { label() }
                    .buttonStyle(.plain)
            }
        case .favorite(let item):
            if let destination = favoriteDestination(item) {
                NavigationLink(value: destination) { label() }
                    .buttonStyle(.plain)
            } else {
                label()
            }
        case .official(let item):
            officialPlaylistLink(item) { label() }
        }
    }

    @ViewBuilder
    private func officialPlaylistLink<Label: View>(
        _ playlist: OfficialCollectionsService.PlaylistItem,
        @ViewBuilder label: () -> Label
    ) -> some View {
        if playlist.source == .wy, let id = Int(playlist.id) {
            NavigationLink(value: Destination.playlist(id)) { label() }
                .buttonStyle(.plain)
        } else {
            NavigationLink(value: Destination.lxPlaylist(source: playlist.source, id: playlist.id)) { label() }
                .buttonStyle(.plain)
        }
    }

    private func playlistRow(_ entry: LibraryPlaylistEntry) -> some View {
        HStack(spacing: Theme.Spacing.xl) {
            playlistCover(entry)
                .frame(width: 56, height: 56)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))
                .libraryZoomSource(entry.zoomID)
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                Text(entry.name)
                    .font(AppFont.font(.body, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if !entry.subtitle.isEmpty {
                    Text(entry.subtitle)
                        .font(AppFont.font(.caption))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: Theme.Spacing.none)
            entry.platformGlyphBadge
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, Theme.Layout.contentInset)
        .padding(.vertical, Theme.Spacing.md)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func playlistCover(_ entry: LibraryPlaylistEntry) -> some View {
        if case .local(let playlist) = entry.kind,
           playlist.sourceName != nil || playlist.remoteSource != nil {
            ImportedPlaylistCover(playlist: playlist, size: 56)
        } else {
            CachedAsyncImage(url: entry.coverURL?.resizedImageURL(160), animated: false)
                .background(.quaternary.opacity(0.5))
                .overlay {
                    if entry.coverURL == nil {
                        Image(systemName: "music.note.list")
                            .foregroundStyle(.secondary)
                    }
                }
        }
    }

    /// 歌单长按菜单模型（统一轮，参考图一）：播放/随机
    /// 走 fetchPlaylistTracks 的完整曲目，收藏走本地优先
    /// 既有口径，页面专属项（导入/同步/导出/删除）保留
    /// 在 playlistMenuExtras。
    private func playlistMenuModel(_ entry: LibraryPlaylistEntry) -> CollectionMenuModel {
        let shareContent: OfficialShareContent
        let isCollected: (@MainActor () -> Bool)?
        let toggleCollect: (@MainActor () -> Void)?
        let notInterested: (@MainActor () -> Void)?
        switch entry.kind {
        case .local(let playlist):
            shareContent = OfficialShareContent(
                url: nil, title: entry.name,
                coverURL: entry.coverURL?.resizedImageURL(512),
                fallbackText: store.exportText(playlist))
            isCollected = nil
            toggleCollect = nil
            notInterested = nil
        case .favorite(let item):
            let platform = entry.platform
                ?? Self.platform(forSource: item.source) ?? .aggregate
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
        case .cloud, .official:
            let own = isOwnPlaylist(entry)
            if let toggle = entry.favoriteToggle {
                shareContent = OfficialShareLinkBuilder.playlistContent(
                    platform: entry.platform ?? .aggregate,
                    id: toggle.providerID, title: entry.name,
                    coverURL: entry.coverURL?.resizedImageURL(512))
            } else {
                shareContent = OfficialShareContent(
                    url: nil, title: entry.name,
                    coverURL: entry.coverURL?.resizedImageURL(512),
                    fallbackText: entry.name)
            }
            if own {
                isCollected = nil
                toggleCollect = nil
                notInterested = nil
            } else {
                isCollected = { isPlaylistCollected(entry) }
                toggleCollect = {
                    Task { await togglePlaylistCollected(entry) }
                }
                notInterested = {
                    if let platform = entry.platform,
                       let toggle = entry.favoriteToggle {
                        NotInterestedStore.shared.markPlaylist(
                            platform: platform, id: toggle.providerID)
                    }
                }
            }
        }
        return CollectionMenuModel(
            title: entry.name,
            subtitle: entry.subtitle.isEmpty ? nil : entry.subtitle,
            coverURL: entry.coverURL?.resizedImageURL(256),
            destination: playlistPreviewDestination(entry),
            shareContent: shareContent,
            isCollected: isCollected,
            toggleCollect: toggleCollect,
            fetchTracks: { await fetchPlaylistTracks(entry) },
            notInterested: notInterested,
            emptyTracksMessage: String(localized: "暂时无法读取这张歌单的歌曲"))
    }

    /// 预览头点按目标：与行点按（playlistLink）逐路同构的
    /// 值型目标，预览头点按与行点按进同一详情页。
    private func playlistPreviewDestination(_ entry: LibraryPlaylistEntry) -> Destination? {
        switch entry.kind {
        case .local(let playlist):
            return .localPlaylist(playlist.id)
        case .favorite(let item):
            return favoriteDestination(item)
        case .official(let item):
            if item.source == .wy, let id = Int(item.id) { return .playlist(id) }
            return .lxPlaylist(source: item.source, id: item.id)
        case .cloud(let platform, let summary):
            switch platform {
            case .wy:
                return Int(summary.id).map { Destination.playlist($0) }
            case .tx:
                return .lxPlaylist(source: .tx, id: summary.id)
            default:
                return .accountPlaylist(AccountPlaylistRoute(
                    platform: platform, id: summary.id, name: summary.name,
                    coverURL: summary.coverURL, trackCount: summary.trackCount,
                    ownerId: summary.ownerId, isLiked: summary.isLiked))
            }
        }
    }

    @ViewBuilder
    private func playlistMenuExtras(_ entry: LibraryPlaylistEntry) -> some View {
        switch entry.kind {
        case .local(let playlist):
            Divider()
            Button {
                Task {
                    await account.syncLocalPlaylistToOfficialPlaylist(localPlaylistID: playlist.id)
                }
            } label: {
                Label("同步到官方歌单", systemImage: "arrow.triangle.2.circlepath")
            }
            ShareLink(item: store.exportText(playlist)) {
                Label("导出歌单", systemImage: "square.and.arrow.up")
            }
            Button("删除歌单", role: .destructive) {
                store.delete(id: playlist.id)
                FeedbackCenter.shared.show("已删除歌单", kind: .success)
            }
        case .favorite, .cloud, .official:
            Divider()
            Button {
                Task { await importPlaylistEntry(entry) }
            } label: {
                Label("导入为本地歌单", systemImage: "square.and.arrow.down")
            }
        }
    }

    /// Own NetEase playlists cannot be subscribed; the collect item
    /// is hidden for them instead of failing on tap.
    private func isOwnPlaylist(_ entry: LibraryPlaylistEntry) -> Bool {
        guard entry.platform == .wy, case .cloud(_, let summary) = entry.kind,
              let id = Int(summary.id), let uid = account.profile?.userId else { return false }
        return account.userPlaylists.first { $0.id == id }?.creator?.userId == uid
    }

    private func isPlaylistCollected(_ entry: LibraryPlaylistEntry) -> Bool {
        if let toggle = entry.favoriteToggle,
           let intent = PendingFavoriteSyncStore.shared.intent(
            kind: .playlist, source: toggle.source, providerID: toggle.providerID) {
            return intent
        }
        switch entry.kind {
        case .official:
            return true
        case .cloud(let platform, let summary):
            if platform == .wy, let id = Int(summary.id) {
                return account.userPlaylists.first { $0.id == id }?.subscribed ?? false
            }
            return collections[platform]?.playlists.contains { $0.id == summary.id } ?? false
        case .local, .favorite:
            return false
        }
    }

    private func togglePlaylistCollected(_ entry: LibraryPlaylistEntry) async {
        guard let toggle = entry.favoriteToggle, let platform = entry.platform else { return }
        let collected = isPlaylistCollected(entry)
        OfficialCollectionsService.setEntityCollected(
            kind: .playlist, platform: platform, providerID: toggle.providerID,
            name: entry.name, coverURL: entry.coverURL, subtitle: nil,
            collected: !collected)
        await load()
    }

    private func importPlaylistEntry(_ entry: LibraryPlaylistEntry) async {
        let tracks = await fetchPlaylistTracks(entry)
        guard !tracks.isEmpty else {
            FeedbackCenter.shared.show(String(localized: "暂时无法读取这张歌单的歌曲"), kind: .failure)
            return
        }
        _ = store.create(name: entry.name, tracks: tracks,
                         coverURL: entry.coverURL, sourceName: entry.platform?.displayName)
        FeedbackCenter.shared.show(String(localized: "已导入为本地歌单"), kind: .success)
    }

    /// Track fetch for long-press play/import, using the same
    /// services as the playlist detail pages.
    private func fetchPlaylistTracks(_ entry: LibraryPlaylistEntry) async -> [Track] {
        switch entry.kind {
        case .local(let playlist):
            return playlist.tracks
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

    private func moveLocalPlaylist(from dragging: UUID, to target: UUID) {
        guard let from = store.playlists.firstIndex(where: { $0.id == dragging }),
              let to = store.playlists.firstIndex(where: { $0.id == target }),
              from != to else { return }
        store.move(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to)
    }

    // MARK: Playlist entries

    private func computePlaylistEntries() -> [LibraryPlaylistEntry] {
        let filtered = allPlaylistEntries.filter { playlistFilter.matches($0) }
        switch playlistSort {
        case .manual:
            return filtered.sorted { $0.orderIndex < $1.orderIndex }
        case .name:
            return filtered.sorted {
                let order = $0.name.localizedStandardCompare($1.name)
                return order == .orderedSame ? $0.orderIndex < $1.orderIndex : order == .orderedAscending
            }
        case .dateAdded:
            return filtered.sorted {
                switch ($0.addedDate, $1.addedDate) {
                case let (a?, b?): return a == b ? $0.orderIndex < $1.orderIndex : a > b
                case (_?, nil): return true
                case (nil, _?): return false
                case (nil, nil): return $0.orderIndex < $1.orderIndex
                }
            }
        }
    }

    /// 合并顺序（手动排序的基准）：本地歌单（存储顺序）→
    /// 云端账号歌单（网易云/QQ）→ 官方收藏歌单
    /// （与云端去重后剩余）→ 本地收藏歌单（去重后剩余）。
    /// 云端与官方条目接口不给加入日期，加入日期排序时无日期
    /// 的条目排在有日期之后并保持合并顺序，不编造日期。
    private var allPlaylistEntries: [LibraryPlaylistEntry] {
        var entries: [LibraryPlaylistEntry] = []
        var seenKeys = Set<String>()
        var order = 0

        for playlist in store.playlists {
            entries.append(LibraryPlaylistEntry(
                id: "local|\(playlist.id.uuidString)",
                name: playlist.name,
                coverURL: playlist.coverURL,
                trackCount: playlist.tracks.count,
                platform: nil,
                addedDate: playlist.createdAt,
                orderIndex: order,
                kind: .local(playlist)))
            order += 1
        }

        for platform in Self.accountPlatforms {
            for summary in cloudSummaries[platform] ?? [] {
                // 待删意图优先：官方列表暂时还在也先隐藏。
                guard PendingFavoriteSyncStore.shared.intent(
                    kind: .playlist, source: platform.rawValue, providerID: summary.id) != false
                else { continue }
                let key = "\(platform.rawValue)|\(summary.id)"
                guard seenKeys.insert(key).inserted else { continue }
                entries.append(LibraryPlaylistEntry(
                    id: "cloud|\(key)",
                    name: summary.name,
                    coverURL: summary.coverURL,
                    trackCount: summary.trackCount,
                    platform: platform,
                    addedDate: nil,
                    orderIndex: order,
                    kind: .cloud(platform, summary)))
                order += 1
            }
        }

        for platform in Self.accountPlatforms {
            for item in collections[platform]?.playlists ?? [] {
                guard PendingFavoriteSyncStore.shared.intent(
                    kind: .playlist, source: platform.rawValue, providerID: item.id) != false
                else { continue }
                let key = "\(platform.rawValue)|\(item.id)"
                // 官方收藏 id 形态与账号列表不一致时按名称兜底去重。
                let nameKey = "\(platform.rawValue)|name|\(item.name)"
                guard !seenKeys.contains(key), !seenKeys.contains(nameKey) else { continue }
                seenKeys.insert(key)
                seenKeys.insert(nameKey)
                entries.append(LibraryPlaylistEntry(
                    id: "official|\(key)",
                    name: item.name,
                    coverURL: item.coverURL,
                    trackCount: item.trackCount,
                    platform: platform,
                    addedDate: nil,
                    orderIndex: order,
                    kind: .official(item)))
                order += 1
            }
        }

        for item in favorites.items where item.kind == .playlist {
            // Legacy bookmarks from removed sources stay
            // listed (build132): platform resolves to nil,
            // the row has no destination (its catalogue
            // client is gone) but the long-press menu can
            // still uncollect it, matching the iPad
            // sidebar. Tracks inside remain playable via
            // the LX chain from search/favorites.
            let platform = Self.platform(forSource: item.source)
            let key = "\(platform?.rawValue ?? item.source.lowercased())|\(item.providerID)"
            let nameKey = "\(platform?.rawValue ?? item.source.lowercased())|name|\(item.name)"
            guard !seenKeys.contains(key), !seenKeys.contains(nameKey) else { continue }
            seenKeys.insert(key)
            seenKeys.insert(nameKey)
            entries.append(LibraryPlaylistEntry(
                id: "favorite|\(item.id)",
                name: item.name,
                coverURL: item.coverURL,
                trackCount: 0,
                platform: platform,
                addedDate: item.updatedAt,
                orderIndex: order,
                kind: .favorite(item)))
            order += 1
        }

        return entries
    }

    private func favoriteDestination(_ item: FavoriteCollection) -> Destination? {
        let source = item.source.lowercased()
        let netease = ["wy", "163", "netease", "neteasecloudmusic", "cloudmusic"]
        if netease.contains(source), let id = Int(item.providerID) {
            return .playlist(id)
        }
        switch source {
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

    static func platform(forSource source: String) -> LXCatalogPlatform? {
        switch source.lowercased() {
        case "wy", "163", "netease", "neteasecloudmusic", "cloudmusic": return .wy
        case "tx", "qq", "qqmusic", "qq-music": return .tx
        default: return LXCatalogPlatform(rawValue: source.lowercased())
        }
    }

    // MARK: - Artists segment

    @ViewBuilder
    private var artistsSegment: some View {
        if isLoading, cachedArtistEntries.isEmpty {
            ProgressView()
                .frame(maxWidth: .infinity, minHeight: 300)
        } else if cachedArtistEntries.isEmpty {
            if artistFilter != .all, !cachedAllArtistEntries.isEmpty {
                EmptyStateView(icon: "music.microphone", title: "该平台暂无关注歌手")
                    .frame(minHeight: 300)
            } else if let error = artistsErrorText {
                ErrorStateView(message: error) {
                    Task { await load() }
                }
                .frame(minHeight: 300)
            } else if loggedInPlatforms.isEmpty {
                notLoggedInState(platformName: nil)
            } else {
                EmptyStateView(icon: "music.microphone", title: "还没有关注歌手")
                    .frame(minHeight: 300)
            }
        } else {
            if let banner = artistsBannerText {
                sectionBanner(banner)
            }
            LazyVStack(spacing: Theme.Spacing.none) {
                ForEach(Array(cachedArtistEntries.enumerated()), id: \.element.id) { index, entry in
                    NavigationLink(value: entry.destination) {
                        artistRow(entry)
                    }
                    .buttonStyle(.plain)
                    .artistContextMenu(libraryArtistMenuModel(entry))
                    .onAppear { prefetchArtistWindow(from: index) }
                    if index < cachedArtistEntries.count - 1 {
                        Divider()
                            .padding(.leading, Theme.Layout.contentInset + 64)
                    }
                }
            }
        }
    }

    private func artistRow(_ entry: LibraryArtistEntry) -> some View {
        HStack(spacing: Theme.Spacing.xl) {
            CachedAsyncImage(url: entry.avatarURL?.resizedImageURL(160))
                .frame(width: 52, height: 52)
                .clipShape(Circle())
                .libraryZoomSource(entry.zoomID)
            // 标题下方不注释平台名，平台只看行右侧标识。
            Text(entry.name)
                .font(AppFont.font(.body, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
            Spacer(minLength: Theme.Spacing.none)
            PlatformGlyph(platform: entry.platform, size: 18)
                .foregroundStyle(.secondary)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, Theme.Layout.contentInset)
        .padding(.vertical, Theme.Spacing.md)
        .contentShape(Rectangle())
    }

    /// 资料库歌手长按菜单走统一 ArtistMenuContent（#137
    /// A13）：与详情 ••• 同项（艺人简介/关注/播放热门
    /// 歌曲/随机播放/分享），不再自建一套。关注切换按
    /// 条目来源分流：官方条目走本地优先官方同步并重拉
    /// 列表，本地收藏条目移除本地收藏。
    private func libraryArtistMenuModel(_ entry: LibraryArtistEntry) -> ArtistMenuModel {
        let providerID = entry.artistID ?? "name:\(entry.name)"
        return ArtistMenuModel(
            name: entry.name,
            avatarURL: entry.avatarURL?.resizedImageURL(256),
            destination: entry.destination,
            platform: entry.platform,
            artistID: entry.artistID,
            isFollowed: {
                OfficialCollectionsService.entityDisplayCollected(
                    kind: .artist, platform: entry.platform,
                    providerID: providerID, officialState: entry.isOfficial)
            },
            toggleFollow: {
                if entry.isOfficial {
                    let target = !OfficialCollectionsService.entityDisplayCollected(
                        kind: .artist, platform: entry.platform,
                        providerID: providerID, officialState: true)
                    OfficialCollectionsService.setEntityCollected(
                        kind: .artist, platform: entry.platform, providerID: providerID,
                        name: entry.name, coverURL: entry.avatarURL,
                        subtitle: entry.platform.displayName, collected: target)
                    Task { await load() }
                } else if let item = entry.favoriteItem {
                    favorites.remove(item)
                }
            },
            fetchHotTracks: {
                await ArtistHotTracks.fetch(
                    platform: entry.platform, name: entry.name, artistID: entry.artistID)
            },
            shareContent: OfficialShareLinkBuilder.artistContent(
                platform: entry.platform, id: entry.artistID ?? "",
                name: entry.name, coverURL: entry.avatarURL?.resizedImageURL(512)),
            playSource: entry.platform == .wy
                ? (entry.artistID.flatMap(Int.init).map { PlaySource.artist($0) } ?? .none)
                : .none,
            playContext: entry.platform == .wy
                ? entry.artistID.flatMap(Int.init).map { PlayContext.artist(id: $0, name: entry.name) }
                : nil)
    }

    private var artistsErrorText: String? {
        let messages = Self.accountPlatforms.compactMap { platform -> String? in
            if let message = collections[platform]?.artistError { return message }
            return collectionsErrors[platform]
        }
        return messages.first
    }

    private var artistsBannerText: String? {
        let failed = Self.accountPlatforms.filter {
            collections[$0]?.artistError != nil || collectionsErrors[$0] != nil
        }
        guard !failed.isEmpty else { return nil }
        return "\(failed.map(\.displayName).joined(separator: "、"))关注歌手读取失败，其他歌手已正常显示"
    }


    private var allArtistEntries: [LibraryArtistEntry] {
        var entries: [LibraryArtistEntry] = []
        var seenKeys = Set<String>()
        var order = 0

        for platform in Self.accountPlatforms {
            for artist in collections[platform]?.artists ?? [] {
                guard PendingFavoriteSyncStore.shared.intent(
                    kind: .artist, source: platform.rawValue, providerID: artist.id) != false
                else { continue }
                let key = "\(platform.rawValue)|\(artist.id)"
                guard seenKeys.insert(key).inserted else { continue }
                entries.append(LibraryArtistEntry(
                    id: "official|\(key)",
                    name: artist.name,
                    avatarURL: artist.avatarURL,
                    platform: platform,
                    artistID: artist.id,
                    isOfficial: true,
                    favoriteItem: nil,
                    addedDate: nil,
                    orderIndex: order,
                    destination: artist.source == .wy && Int(artist.id) != nil
                        ? .artist(Int(artist.id) ?? 0, seedName: artist.name, seedAvatarURL: artist.avatarURL?.resizedImageURL(512))
                        : .lxArtist(source: artist.source, name: artist.name,
                                    avatarURL: artist.avatarURL, artistID: artist.id)))
                order += 1
            }
        }

        for item in favorites.items where item.kind == .artist {
            // Legacy bookmarks from removed sources stay
            // listed (build132): they resolve through the
            // aggregate artist page by name.
            let platform = Self.platform(forSource: item.source) ?? .aggregate
            let artistID = item.providerID.hasPrefix("name:") ? nil : item.providerID
            // Dedupe key (build132 review round 2):
            // known platforms normalize to the platform
            // raw value so favorites still dedupe against
            // official entries; legacy entries (aggregate
            // fallback) key on their raw source, so two
            // legacy artists from different removed
            // sources with colliding numeric IDs both
            // stay listed.
            let key = "\(platform == .aggregate ? item.source.lowercased() : platform.rawValue)|\(artistID ?? "name:\(item.name)")"
            guard seenKeys.insert(key).inserted else { continue }
            let destination: Destination
            if platform == .wy, let id = Int(item.providerID) {
                destination = .artist(id, seedName: item.name, seedAvatarURL: item.coverURL?.resizedImageURL(512))
            } else {
                destination = .lxArtist(source: platform, name: item.name,
                                        avatarURL: item.coverURL,
                                        artistID: platform == .aggregate ? nil : artistID)
            }
            entries.append(LibraryArtistEntry(
                id: "favorite|\(item.id)",
                name: item.name,
                avatarURL: item.coverURL,
                platform: platform,
                artistID: artistID,
                isOfficial: false,
                favoriteItem: item,
                addedDate: item.updatedAt,
                orderIndex: order,
                destination: destination))
            order += 1
        }

        switch artistSort {
        case .name:
            return entries.sorted {
                let order = $0.name.localizedStandardCompare($1.name)
                return order == .orderedSame ? $0.orderIndex < $1.orderIndex : order == .orderedAscending
            }
        case .dateAdded:
            return entries.sorted {
                switch ($0.addedDate, $1.addedDate) {
                case let (a?, b?): return a == b ? $0.orderIndex < $1.orderIndex : a > b
                case (_?, nil): return true
                case (nil, _?): return false
                case (nil, nil): return $0.orderIndex < $1.orderIndex
                }
            }
        }
    }

    // MARK: - Albums segment

    @ViewBuilder
    private var albumsSegment: some View {
        if isLoading, cachedAlbumEntries.isEmpty {
            ProgressView()
                .frame(maxWidth: .infinity, minHeight: 300)
        } else if cachedAlbumEntries.isEmpty {
            if albumFilter != .all, !cachedAllAlbumEntries.isEmpty {
                EmptyStateView(icon: "square.stack", title: "该平台暂无收藏专辑")
                    .frame(minHeight: 300)
            } else if let error = albumsErrorText {
                ErrorStateView(message: error) {
                    Task { await load() }
                }
                .frame(minHeight: 300)
            } else if loggedInPlatforms.isEmpty {
                notLoggedInState(platformName: nil)
            } else {
                EmptyStateView(icon: "square.stack", title: "还没有收藏专辑")
                    .frame(minHeight: 300)
            }
        } else {
            if let banner = albumsBannerText {
                sectionBanner(banner)
            }
            if albumSort == .artist {
                albumArtistGroups
            } else if albumLayout == .grid {
                albumGrid(cachedAlbumEntries)
            } else {
                albumList(cachedAlbumEntries)
            }
        }
    }

    private var albumsErrorText: String? {
        let messages = Self.accountPlatforms.compactMap { platform -> String? in
            if let message = collections[platform]?.albumError { return message }
            return collectionsErrors[platform]
        }
        return messages.first
    }

    private var albumsBannerText: String? {
        let failed = Self.accountPlatforms.filter {
            collections[$0]?.albumError != nil || collectionsErrors[$0] != nil
        }
        guard !failed.isEmpty else { return nil }
        return "\(failed.map(\.displayName).joined(separator: "、"))收藏专辑读取失败，其他专辑已正常显示"
    }

    private func albumGrid(_ entries: [LibraryAlbumEntry]) -> some View {
        CardGrid(minWidth: 150) {
            ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                NavigationLink(value: entry.destination) {
                    CoverCardBody(
                        coverURL: entry.coverURL?.resizedImageURL(384),
                        title: entry.name,
                        subtitle: entry.subtitle,
                        zoomSourceID: entry.zoomID
                    )
                    .overlay(alignment: .topTrailing) {
                        PlatformGlyph(platform: entry.platform, size: 16)
                            .foregroundStyle(.primary)
                            .padding(Theme.Spacing.sm)
                            .cyanStaticSurface(in: Circle())
                            .padding(Theme.Spacing.sm)
                    }
                }
                .buttonStyle(.interactiveCard)
                .collectionContextMenu(albumMenuModel(entry)) {
                    albumMenuExtras(entry)
                }
                .onAppear { prefetchAlbumWindow(from: index, in: entries, maxPixelSize: 384) }
            }
        }
        .padding(.horizontal, Theme.Layout.contentInset)
    }

    private func albumList(_ entries: [LibraryAlbumEntry]) -> some View {
        LazyVStack(spacing: Theme.Spacing.none) {
            ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                NavigationLink(value: entry.destination) {
                    albumRow(entry)
                }
                .buttonStyle(.plain)
                .collectionContextMenu(albumMenuModel(entry)) {
                    albumMenuExtras(entry)
                }
                .onAppear { prefetchAlbumWindow(from: index, in: entries, maxPixelSize: 160) }
                if index < entries.count - 1 {
                    Divider()
                        .padding(.leading, Theme.Layout.contentInset + 64)
                }
            }
        }
    }

    private func albumRow(_ entry: LibraryAlbumEntry) -> some View {
        HStack(spacing: Theme.Spacing.xl) {
            CachedAsyncImage(url: entry.coverURL?.resizedImageURL(160))
                .frame(width: 52, height: 52)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
                .libraryZoomSource(entry.zoomID)
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                Text(entry.name)
                    .font(AppFont.font(.body, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if !entry.subtitle.isEmpty {
                    Text(entry.subtitle)
                        .font(AppFont.font(.caption))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: Theme.Spacing.none)
            PlatformGlyph(platform: entry.platform, size: 18)
                .foregroundStyle(.secondary)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, Theme.Layout.contentInset)
        .padding(.vertical, Theme.Spacing.md)
        .contentShape(Rectangle())
    }

    /// 专辑长按菜单模型（统一轮，参考图一）：收藏走
    /// 本地优先既有口径（官方条目取消收藏写本地意图，
    /// 网易云/QQ 再异步同步官方），导入为本地歌单
    /// 保留在 albumMenuExtras。
    private func albumMenuModel(_ entry: LibraryAlbumEntry) -> CollectionMenuModel {
        CollectionMenuModel(
            title: entry.name,
            subtitle: entry.artistName.isEmpty ? nil : entry.artistName,
            detail: entry.year.map { String($0) },
            coverURL: entry.coverURL?.resizedImageURL(256),
            destination: entry.destination,
            shareContent: OfficialShareLinkBuilder.albumContent(
                platform: entry.platform, id: entry.albumID ?? "",
                title: entry.name, coverURL: entry.coverURL?.resizedImageURL(512),
                artistName: entry.artistName.isEmpty ? nil : entry.artistName),
            isCollected: { albumIsCollected(entry) },
            toggleCollect: { toggleAlbumCollected(entry) },
            fetchTracks: { await fetchAlbumTracks(entry) },
            artistDestination: entry.platform != .wy && !entry.artistName.isEmpty
                ? .lxArtist(source: entry.platform, name: entry.artistName,
                            avatarURL: nil, artistID: nil)
                : nil,
            notInterested: {
                NotInterestedStore.shared.markAlbum(
                    platform: entry.platform,
                    id: entry.albumID ?? "name:\(entry.name)",
                    artistName: entry.artistName)
            },
            emptyTracksMessage: String(localized: "暂时无法读取这张专辑的歌曲"))
    }

    private func albumIsCollected(_ entry: LibraryAlbumEntry) -> Bool {
        if let item = entry.favoriteItem {
            return favorites.contains(kind: .album, source: item.source,
                                      providerID: item.providerID)
        }
        return OfficialCollectionsService.entityDisplayCollected(
            kind: .album, platform: entry.platform,
            providerID: entry.albumID ?? "name:\(entry.name)",
            officialState: entry.isOfficial)
    }

    private func toggleAlbumCollected(_ entry: LibraryAlbumEntry) {
        if let item = entry.favoriteItem {
            if favorites.contains(kind: .album, source: item.source,
                                  providerID: item.providerID) {
                favorites.remove(item)
            } else {
                favorites.setCollected(
                    kind: .album, source: item.source,
                    providerID: item.providerID, name: item.name,
                    coverURL: item.coverURL, subtitle: item.subtitle,
                    collected: true)
            }
            return
        }
        guard let albumID = entry.albumID, !albumID.isEmpty else {
            FeedbackCenter.shared.show(String(localized: "未能识别这张专辑"), kind: .failure)
            return
        }
        OfficialCollectionsService.setEntityCollected(
            kind: .album, platform: entry.platform, providerID: albumID,
            name: entry.name, coverURL: entry.coverURL,
            subtitle: entry.artistName, collected: !albumIsCollected(entry))
        Task { await load() }
    }

    @ViewBuilder
    private func albumMenuExtras(_ entry: LibraryAlbumEntry) -> some View {
        Divider()
        Button {
            Task { await importAlbumEntry(entry) }
        } label: {
            Label("导入为本地歌单", systemImage: "square.and.arrow.down")
        }
    }

    private func importAlbumEntry(_ entry: LibraryAlbumEntry) async {
        let tracks = await fetchAlbumTracks(entry)
        guard !tracks.isEmpty else {
            FeedbackCenter.shared.show(String(localized: "暂时无法读取这张专辑的歌曲"), kind: .failure)
            return
        }
        _ = store.create(name: entry.name, tracks: tracks,
                         coverURL: entry.coverURL, sourceName: entry.platform.displayName)
        FeedbackCenter.shared.show(String(localized: "已加入本地歌单"), kind: .success)
    }

    private func fetchAlbumTracks(_ entry: LibraryAlbumEntry) async -> [Track] {
        if entry.platform == .wy, let id = entry.albumID.flatMap(Int.init) {
            return (try? await LXCatalogService.albumDetail(albumID: id))?.songs ?? []
        }
        // Legacy entries resolve through the aggregate
        // path, whose id matching compares against other
        // platforms' album IDs: a legacy numeric ID could
        // collide with an unrelated album (build132
        // review round 2). Match by name+artist only,
        // same as the detail page.
        return (try? await LXCatalogService.albumTracks(
            source: entry.platform,
            albumID: entry.platform == .aggregate ? nil : entry.albumID,
            name: entry.name, artistName: entry.artistName)) ?? []
    }

    /// 艺人排序：按歌手名 A-Z 分组，组内专辑名升序。
    private var albumArtistGroups: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.section) {
            ForEach(cachedAlbumGroups, id: \.artist) { group in
                VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
                    Text(group.artist)
                        .font(AppFont.font(.title3, weight: .bold))
                        .padding(.horizontal, Theme.Layout.contentInset)
                    if albumLayout == .grid {
                        albumGrid(group.albums)
                    } else {
                        albumList(group.albums)
                    }
                }
            }
        }
    }


    private var allAlbumEntries: [LibraryAlbumEntry] {
        var entries: [LibraryAlbumEntry] = []
        var seenKeys = Set<String>()
        var order = 0

        for platform in Self.accountPlatforms {
            for album in collections[platform]?.albums ?? [] {
                guard PendingFavoriteSyncStore.shared.intent(
                    kind: .album, source: platform.rawValue, providerID: album.id) != false
                else { continue }
                let key = "\(platform.rawValue)|\(album.id)"
                guard seenKeys.insert(key).inserted else { continue }
                let destination: Destination = album.source == .wy && Int(album.id) != nil
                    ? .album(Int(album.id) ?? 0)
                    : .lxAlbum(source: album.source, id: album.id, name: album.name,
                               artistName: album.artistName, coverURL: album.coverURL)
                entries.append(LibraryAlbumEntry(
                    id: "official|\(key)",
                    name: album.name,
                    coverURL: album.coverURL,
                    artistName: album.artistName,
                    platform: platform,
                    albumID: album.id,
                    isOfficial: true,
                    favoriteItem: nil,
                    year: album.year,
                    addedDate: nil,
                    orderIndex: order,
                    destination: destination))
                order += 1
            }
        }

        for item in favorites.items where item.kind == .album {
            // Legacy bookmarks from removed sources stay
            // listed (build132): they open through the
            // aggregate album path (name+artist matching).
            let platform = Self.platform(forSource: item.source) ?? .aggregate
            let albumID = item.providerID.hasPrefix("name:") ? nil : item.providerID
            // Same dedupe key rule as the artist loop
            // above (build132 review round 2).
            let key = "\(platform == .aggregate ? item.source.lowercased() : platform.rawValue)|\(albumID ?? "name:\(item.name)")"
            guard seenKeys.insert(key).inserted else { continue }
            let parts = item.subtitle?.split(separator: "|", maxSplits: 1).map(String.init) ?? []
            let artist = parts.first ?? item.subtitle ?? ""
            let destination: Destination
            if platform == .wy, let id = Int(item.providerID) {
                destination = .album(id)
            } else {
                destination = .lxAlbum(source: platform,
                                       id: platform == .aggregate ? nil : albumID,
                                       name: item.name,
                                       artistName: artist, coverURL: item.coverURL)
            }
            entries.append(LibraryAlbumEntry(
                id: "favorite|\(item.id)",
                name: item.name,
                coverURL: item.coverURL,
                artistName: artist,
                platform: platform,
                albumID: albumID,
                isOfficial: false,
                favoriteItem: item,
                year: nil,
                addedDate: item.updatedAt,
                orderIndex: order,
                destination: destination))
            order += 1
        }

        switch albumSort {
        case .name, .artist:
            return entries.sorted {
                let order = $0.name.localizedStandardCompare($1.name)
                return order == .orderedSame ? $0.orderIndex < $1.orderIndex : order == .orderedAscending
            }
        case .dateAdded:
            return entries.sorted {
                switch ($0.addedDate, $1.addedDate) {
                case let (a?, b?): return a == b ? $0.orderIndex < $1.orderIndex : a > b
                case (_?, nil): return true
                case (nil, _?): return false
                case (nil, nil): return $0.orderIndex < $1.orderIndex
                }
            }
        case .year:
            // 年份新→旧；接口未给年份的专辑排在有年份之后，
            // 保持合并顺序，不编造年份。
            return entries.sorted {
                switch ($0.year, $1.year) {
                case let (a?, b?): return a == b ? $0.orderIndex < $1.orderIndex : a > b
                case (_?, nil): return true
                case (nil, _?): return false
                case (nil, nil): return $0.orderIndex < $1.orderIndex
                }
            }
        }
    }

    // MARK: - Downloads segment

    @ViewBuilder
    private var downloadsSegment: some View {
        if downloads.records.isEmpty, downloads.activeDownloads.isEmpty {
            VStack(spacing: Theme.Spacing.xl) {
                Image(systemName: "arrow.down.circle")
                    .font(.system(size: 42))
                    .foregroundStyle(.secondary)
                Text("暂无下载")
                    .font(AppFont.font(.headline))
                Text("在歌曲列表或播放页的“更多操作”中选择下载")
                    .font(AppFont.font(.subheadline))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, minHeight: 360)
            .padding(.horizontal, Theme.Layout.contentInset)
        } else if cachedSortedDownloadRecords.isEmpty, downloads.activeDownloads.isEmpty {
            EmptyStateView(icon: "arrow.down.circle", title: "该平台暂无下载")
                .frame(minHeight: 300)
        } else {
            if !downloads.activeDownloads.isEmpty {
                activeDownloadsSection
            }
            if downloadSort == .artist {
                downloadArtistGroups
            } else {
                downloadList(cachedSortedDownloadRecords)
            }
        }
    }

    /// 已下载按来源平台筛选：曲目 source 为 nil 的是网易云
    /// 下载（与下载段 zoom 归属同口径）；来源映射不到平台
    /// 的只在「全部」可见。
    private var filteredDownloadRecords: [DownloadManager.Record] {
        downloads.records.filter { record in
            let platform: LXCatalogPlatform?
            if let source = record.track.source {
                platform = Self.platform(forSource: source)
            } else {
                platform = .wy
            }
            return downloadFilter.matchesDownload(platform: platform)
        }
    }

    private var activeDownloadsSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
            Text("正在下载")
                .font(AppFont.font(.title3, weight: .bold))
                .padding(.horizontal, Theme.Layout.contentInset)
            LazyVStack(spacing: Theme.Spacing.none) {
                // 字典遍历无序会让行序随进度更新跳动（#137
                // A16）：按歌名+下载键稳定排序，进度变化不
                // 改变行序。
                ForEach(downloads.activeDownloads.values.sorted {
                    let order = $0.track.name.localizedStandardCompare($1.track.name)
                    return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
                }) { item in
                    HStack(spacing: Theme.Spacing.xl) {
                        CachedAsyncImage(url: item.track.album.picUrl?.resizedImageURL(128))
                            .frame(width: 52, height: 52)
                            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))
                        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                            Text(item.track.name)
                                .lineLimit(1)
                            Text("请求音质：\(item.requestedQuality.displayName)")
                                .font(AppFont.font(.caption))
                                .foregroundStyle(.secondary)
                            if let fraction = item.fraction {
                                ProgressView(value: fraction)
                            } else {
                                ProgressView()
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        if let fraction = item.fraction {
                            Text("\(Int(fraction * 100))%")
                                .font(AppFont.font(.caption).monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)
                    .padding(.vertical, Theme.Spacing.md)
                }
            }
        }
    }


    private func sortDownloadRecords(
        _ records: [DownloadManager.Record]
    ) -> [DownloadManager.Record] {
        switch downloadSort {
        case .name:
            return records.sorted {
                $0.track.name.localizedStandardCompare($1.track.name) == .orderedAscending
            }
        case .artist:
            return records.sorted {
                let order = $0.track.artistNames.localizedStandardCompare($1.track.artistNames)
                return order == .orderedSame
                    ? $0.track.name.localizedStandardCompare($1.track.name) == .orderedAscending
                    : order == .orderedAscending
            }
        case .date:
            return records.sorted { $0.createdAt > $1.createdAt }
        }
    }

    /// 已下载点播：队列为当前平台筛选后的下载列表（歌手
    /// 分组时为该歌手在筛选内的分区，#137 A15），点中行
    /// 按其在队列中的确切位置起播；筛选为「全部」时与
    /// 完整列表一致。
    private func playDownload(_ record: DownloadManager.Record) {
        let context: [DownloadManager.Record]
        if downloadSort == .artist {
            let artist = record.track.artistNames.isEmpty
                ? "未知歌手" : record.track.artistNames
            context = cachedSortedDownloadRecords.filter {
                ($0.track.artistNames.isEmpty ? "未知歌手" : $0.track.artistNames) == artist
            }
        } else {
            context = cachedSortedDownloadRecords
        }
        player.play(
            tracks: context.map(\.track),
            source: .none,
            startAtIndex: context.firstIndex { $0.id == record.id })
    }

    private var downloadArtistGroups: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.section) {
            ForEach(cachedDownloadGroups, id: \.artist) { group in
                VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
                    Text(group.artist)
                        .font(AppFont.font(.title3, weight: .bold))
                        .padding(.horizontal, Theme.Layout.contentInset)
                    downloadList(group.records)
                }
            }
        }
    }

    /// Downloaded songs render through TrackRow so the long-press
    /// menu is the app's original track menu （播放 / 下一首播放 /
    /// 收藏 / 下载 / 收藏到歌单…), with 删除下载 added.
    private func downloadList(_ records: [DownloadManager.Record]) -> some View {
        // 同一专辑只给首行封面登记 zoom 源，避免同 ID 多源；
        // 其余行走专辑详情时回退默认转场。
        var seenAlbumIDs = Set<Int>()
        let zoomRecordIDs = Set(records.compactMap { record -> String? in
            let track = record.track
            guard track.source == nil || track.source == "wy", track.album.id > 0,
                  seenAlbumIDs.insert(track.album.id).inserted else { return nil }
            return record.id
        })
        return LazyVStack(spacing: Theme.Spacing.none) {
            let currentKey = player.currentTrack?.playbackKey
            ForEach(Array(records.enumerated()), id: \.element.id) { index, record in
                let rowKey = record.track.playbackKey
                let isCurrent = rowKey == currentKey
                TrackRow(
                    track: record.track,
                    playbackKey: rowKey,
                    index: index + 1,
                    style: .compact,
                    trailingText: AudioQuality.resolvedDisplayName(record.quality),
                    isCurrent: isCurrent,
                    isPlayingCurrent: isCurrent && player.isPlaying && !player.showNowPlaying,
                    servedQuality: isCurrent ? player.servedQuality : nil,
                    isLocallyFavorite: favorites.contains(key: rowKey),
                    isCloudFavorite: cloudFavorites.displayContains(playbackKey: rowKey, track: record.track),
                    onDeleteDownload: {
                        downloads.delete(record)
                        FeedbackCenter.shared.show("已删除下载", kind: .success)
                    },
                    zoomSourceID: zoomRecordIDs.contains(record.id)
                        ? "album|wy|\(record.track.album.id)" : nil,
                    onToggleFavorite: { toggleTrackFavoriteWithToast(record.track) },
                    onPlay: { playDownload(record) }
                )
                .equatable()
                if index < records.count - 1 {
                    Divider()
                        .padding(.leading, Theme.Layout.contentInset + 108)
                }
            }
        }
    }

    // MARK: - Shared states

    private func notLoggedInState(platformName: String?) -> some View {
        VStack(spacing: Theme.Spacing.xxl) {
            EmptyStateView(
                icon: "person.crop.circle.badge.xmark",
                title: platformName.map { "还没有登录\($0)" } ?? "还没有登录音乐平台",
                subtitle: "登录后这里会显示你的官方收藏")
            NavigationLink(value: Destination.accountSync) {
                Text("去登录")
                    .font(AppFont.font(size: 15, weight: .semibold))
                    .padding(.horizontal, Theme.Spacing.section)
                    .padding(.vertical, Theme.Spacing.lg)
                    .background(Theme.accent, in: Capsule())
                    .foregroundStyle(.white)
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity, minHeight: 300)
    }
}

// MARK: - Options

private enum LibraryLayout: String {
    case grid
    case list
}

private enum PlaylistSort: String {
    case manual
    case name
    case dateAdded
}

private enum ArtistSort: String {
    case name
    case dateAdded
}

private enum AlbumSort: String {
    case name
    case dateAdded
    case artist
    case year
}

private enum DownloadSort: String {
    case name
    case artist
    case date
}

private enum PlaylistPlatformFilter: String, CaseIterable, Identifiable {
    case all
    case local
    case wy
    case tx
    case qs

    var id: String { rawValue }

    /// 菜单顺序：网易云 / QQ / 汽水 / 本地 / 全部。
    static let menuOrder: [PlaylistPlatformFilter] = [.wy, .tx, .qs, .local, .all]

    var platform: LXCatalogPlatform? {
        switch self {
        case .wy: return .wy
        case .tx: return .tx
        case .qs: return .qs
        case .all, .local: return nil
        }
    }

    var displayName: String {
        switch self {
        case .all: return "全部"
        case .local: return "本地"
        case .wy, .tx, .qs: return platform?.displayName ?? rawValue
        }
    }

    @ViewBuilder
    var glyph: some View {
        if let platform {
            PlatformGlyph(platform: platform, size: 20)
        } else if self == .local {
            Image(systemName: "iphone")
                .font(.system(size: 16, weight: .semibold))
                .frame(width: 20, height: 20)
        } else {
            Image(systemName: "square.stack.3d.up")
                .font(.system(size: 16, weight: .semibold))
                .frame(width: 20, height: 20)
        }
    }

    func matches(_ entry: LibraryPlaylistEntry) -> Bool {
        switch self {
        case .all: return true
        case .local: return entry.platform == nil
        case .wy, .tx, .qs: return entry.platform == platform
        }
    }

    /// 歌手/专辑段的平台归属匹配：本地档只留无平台归属的
    /// 本地收藏条目，与歌单段「本地」同一口径。
    func matches(platform entryPlatform: LXCatalogPlatform?) -> Bool {
        switch self {
        case .all: return true
        case .local: return entryPlatform == nil
        case .wy, .tx, .qs: return entryPlatform == platform
        }
    }

    /// 已下载段匹配：下载文件本身都在本地，「本地」档与
    /// 「全部」同义；其余档按来源平台筛。
    func matchesDownload(platform entryPlatform: LXCatalogPlatform?) -> Bool {
        switch self {
        case .all, .local: return true
        case .wy, .tx, .qs: return entryPlatform == platform
        }
    }
}

/// 平台筛选四段共用 PlaylistPlatformFilter 一份状态与菜单
/// （#85 统一口径，原歌手/专辑/已下载独立筛选枚举已删）。

// MARK: - Entries

private struct LibraryPlaylistEntry: Identifiable {
    enum Kind {
        case local(LocalPlaylist)
        case cloud(LXCatalogPlatform, CachedPlaylistSummary)
        case official(OfficialCollectionsService.PlaylistItem)
        case favorite(FavoriteCollection)
    }

    let id: String
    let name: String
    let coverURL: String?
    let trackCount: Int
    /// nil 表示本地歌单。
    let platform: LXCatalogPlatform?
    let addedDate: Date?
    let orderIndex: Int
    let kind: Kind

    /// 副标题只报歌曲数：平台归属由行右侧/卡片角标的
    /// 平台标识表达，标题下方不再注释平台名。
    var subtitle: String {
        trackCount > 0 ? "\(trackCount) 首" : ""
    }

    @ViewBuilder
    var platformGlyphBadge: some View {
        if let platform {
            PlatformGlyph(platform: platform, size: 16)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
    }

    /// zoom 转场源 ID（与 Destination.zoomSourceID 同口径）。
    var zoomID: String {
        switch kind {
        case .local(let playlist):
            return "localPlaylist|\(playlist.id.uuidString)"
        case .cloud(let platform, let summary):
            return "playlist|\(platform.rawValue)|\(summary.id)"
        case .official(let item):
            return "playlist|\(item.source.rawValue)|\(item.id)"
        case .favorite(let item):
            return "playlist|\(platform?.rawValue ?? item.source.lowercased())|\(item.providerID)"
        }
    }

    /// 云端/官方歌单收藏到本地的镜像键（与 FavoritesStore 同口径）。
    var favoriteToggle: (source: String, providerID: String)? {
        switch kind {
        case .cloud(let platform, let summary):
            return (platform.rawValue, summary.id)
        case .official(let item):
            return (item.source.rawValue, item.id)
        case .local, .favorite:
            return nil
        }
    }
}

private struct LibraryArtistEntry: Identifiable {
    var zoomID: String {
        "artist|\(platform.rawValue)|\(artistID ?? "name|\(name)")"
    }

    let id: String
    let name: String
    let avatarURL: String?
    let platform: LXCatalogPlatform
    let artistID: String?
    let isOfficial: Bool
    let favoriteItem: FavoriteCollection?
    let addedDate: Date?
    let orderIndex: Int
    let destination: Destination
}

private struct LibraryAlbumEntry: Identifiable {
    var zoomID: String {
        "album|\(platform.rawValue)|\(albumID ?? "name|\(name)")"
    }

    let id: String
    let name: String
    let coverURL: String?
    let artistName: String
    let platform: LXCatalogPlatform
    let albumID: String?
    let isOfficial: Bool
    let favoriteItem: FavoriteCollection?
    let year: Int?
    let addedDate: Date?
    let orderIndex: Int
    let destination: Destination

    /// 副标题只报歌手与年份：平台归属由行右侧/卡片角标
    /// 的平台标识表达，标题下方不再注释平台名。
    var subtitle: String {
        var parts: [String] = []
        if !artistName.isEmpty { parts.append(artistName) }
        if let year { parts.append(String(year)) }
        return parts.joined(separator: " · ")
    }
}

private struct LibraryLoadFailure: Error, Sendable {
    let message: String
}

private enum LibraryLoadResult: Sendable {
    case summaries(LXCatalogPlatform, Result<[CachedPlaylistSummary], LibraryLoadFailure>)
    case collections(LXCatalogPlatform, Result<OfficialCollectionsService.Collections, LibraryLoadFailure>)
}

// MARK: - Glass chrome

/// 液态玻璃小球（iOS 26 原生 glassEffect，旧系统自绘玻璃）。
private struct LibraryGlassCircle: ViewModifier {
    // #138 玻璃收一：统一 compatGlass；旧系统保留描边。
    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            content.compatGlass(interactive: true, in: Circle())
        } else {
            content
                .compatGlass(interactive: true, in: Circle())
                .overlay(Circle().strokeBorder(.primary.opacity(0.16), lineWidth: 0.8))
        }
    }
}

/// 液态玻璃胶囊（+ 与 ••• 同装一囊）。
private struct LibraryGlassCapsule: ViewModifier {
    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            content.compatGlass(interactive: true, in: Capsule())
        } else {
            content
                .compatGlass(interactive: true, in: Capsule())
                .overlay(Capsule().strokeBorder(.primary.opacity(0.16), lineWidth: 0.8))
        }
    }
}

// MARK: - Manual reorder

/// 手动排序时本地歌单行可拖拽重排（与名称/日期排序互斥，
/// 照 Apple Music：选手动才可拖）。云端/收藏行不参与拖拽，
/// 其顺序跟官方与合并基准。
/// 歌单行长按菜单开关（A14）：enabled 为假时不挂载
/// collectionContextMenu，行上只剩拖拽长按；为真时
/// 与原直挂写法一致。extras 以闭包延迟构建，禁用
/// 时不求值菜单附加项。
private struct PlaylistRowMenuModifier<Extras: View>: ViewModifier {
    let model: CollectionMenuModel
    let extras: () -> Extras
    let enabled: Bool

    func body(content: Content) -> some View {
        if enabled {
            content.collectionContextMenu(model) { extras() }
        } else {
            content
        }
    }
}

/// 手动排序拖拽状态盒（A14）：draggingID 为被拖
/// 本地歌单 id，hoverCount 为当前悬停目标计数
/// （dropEntered +1、dropExited -1）。状态只在
/// MainActor 上读写；DropDelegate 回调不保证线程，
/// 一律经 Task 跳回主线程写盒，不跨隔离捕获
/// Binding。
@MainActor
@Observable
private final class PlaylistDragState {
    private(set) var draggingID: UUID?
    @ObservationIgnored private(set) var hoverCount = 0

    func beginDrag(_ id: UUID) {
        draggingID = id
        hoverCount = 0
    }

    func enterTarget() {
        hoverCount += 1
    }

    /// 拖出目标行：计数归零且短延迟后仍为零（已
    /// 拖出全部行、松手不会有 performDrop）才清
    /// draggingID；行间移动时新行 entered 先把计数
    /// 抬回，延迟清理自动作废。
    func exitTarget() {
        hoverCount = max(hoverCount - 1, 0)
        guard hoverCount == 0 else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard let self, self.hoverCount == 0 else { return }
            self.draggingID = nil
        }
    }

    func clear() {
        draggingID = nil
        hoverCount = 0
    }
}

private struct PlaylistDragModifier: ViewModifier {
    let entry: LibraryPlaylistEntry
    let enabled: Bool
    let dragState: PlaylistDragState
    let onMove: @MainActor (UUID, UUID) -> Void

    func body(content: Content) -> some View {
        if enabled, case .local(let playlist) = entry.kind {
            content
                .onDrag {
                    // onDrag 闭包隔离不由签名保证：状态盒
                    // 写入跳主线程，与 dropEntered 的主线
                    // 程任务同序排队（先记源、后记悬停）。
                    let dragState = dragState
                    let playlistID = playlist.id
                    Task { @MainActor in dragState.beginDrag(playlistID) }
                    return NSItemProvider(object: playlist.id.uuidString as NSString)
                }
                .onDrop(of: [UTType.text], delegate: PlaylistDropDelegate(
                    targetID: playlist.id,
                    dragState: dragState,
                    onMove: onMove))
        } else {
            content
        }
    }
}

private struct PlaylistDropDelegate: DropDelegate {
    let targetID: UUID
    let dragState: PlaylistDragState
    let onMove: @MainActor (UUID, UUID) -> Void

    func dropEntered(info: DropInfo) {
        // DropDelegate 回调线程不由协议保证，状态写入
        // 与重排都跳回主线程执行，避免 assumeIsolated
        // 在非主线程投递时 trap。悬停计数先记再排：
        // 行间连续拖动时 entered/exited 交替，计数
        // 恒大于零，exit 的延迟清理不会误清源 id。
        let dragState = dragState
        let targetID = targetID
        let onMove = onMove
        Task { @MainActor in
            dragState.enterTarget()
            guard let draggingID = dragState.draggingID,
                  draggingID != targetID else { return }
            onMove(draggingID, targetID)
        }
    }

    func dropExited(info: DropInfo) {
        let dragState = dragState
        Task { @MainActor in dragState.exitTarget() }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        let dragState = dragState
        Task { @MainActor in dragState.clear() }
        return true
    }
}


import SwiftUI

@MainActor
final class HomeViewModel: ObservableObject {
    /// Shared so the loaded page survives sidebar switches (no skeleton flash).
    static let shared = HomeViewModel()

    enum State {
        case idle, loading, loaded
        case error(String)
    }

    /// The personalized radar family — global playlist IDs whose content is
    /// generated per logged-in account (same list YesPlayMusic special-cases,
    /// plus the later 时光/乐迷/神秘/宝藏/新歌雷达 family).
    static let radarPlaylistIDs = [
        3_136_952_023, // 私人雷达
        2_829_883_282, // 华语私人雷达
        2_829_816_518, // 欧美私人雷达
        2_829_896_389, // 日系私人雷达
        2_829_920_189, // 韩系私人雷达
        5_320_167_908, // 时光雷达
        5_327_906_368, // 乐迷雷达
        5_341_776_086, // 神秘雷达
        5_362_359_247, // 宝藏雷达
        5_300_458_264, // 新歌雷达
    ]

    /// 官方排行榜分页区展示的官方榜（按展示顺序）：热歌、新歌、飙升、原创。
    static let officialChartIDs = [3_778_678, 3_779_629, 19_723_756, 2_884_035]

    struct RadarPlaylist: Identifiable, Hashable {
        let id: Int
        let title: String
        let subtitle: String?
        let coverURL: String?
    }

    @Published var state: State = .idle
    @Published var recommendPlaylists: [PlaylistSummary] = []
    @Published var radarPlaylists: [RadarPlaylist] = []
    @Published var toplists: [ToplistItem] = []
    @Published var newAlbums: [AlbumSummary] = []
    @Published var topArtists: [ArtistSummary] = []
    @Published var dailyFirstCover: String?
    @Published private(set) var activeMode: HomeRecommendationMode = .netease
    @Published private(set) var activePlatform: LXCatalogPlatform = .wy
    @Published var recommendTracks: [Track] = []
    @Published var lxRecommendPlaylists: [LXPlaylistSummary] = []
    /// The platform's own official charts (shown instead of the recommended-playlist shelf).
    @Published var lxToplists: [LXPlaylistSummary] = []
    /// 官方排行榜分页区：每个官方榜的前 3 首真实歌曲（封面/可播放）。
    @Published var chartPreviews: [Int: [Track]] = [:]
    /// 「根据你喜爱的歌曲为你推荐」：红心歌曲的相似歌曲汇总。
    @Published var likedSimilarTracks: [Track] = []

    /// 官方排行榜分页区实际展示的榜：官方四榜里已拉到预览的，
    /// 按热歌→新歌→飙升→原创顺序；预览拉取失败的榜不占页。
    var officialCharts: [ToplistItem] {
        Self.officialChartIDs.compactMap { id in
            guard let item = toplists.first(where: { $0.id == id }),
                  !(chartPreviews[id] ?? []).isEmpty else { return nil }
            return item
        }
    }
    private struct LoadRequest: Equatable {
        let loggedIn: Bool
        let mode: HomeRecommendationMode
        let platform: LXCatalogPlatform
        let qishuiSessionRevision: Int
    }

    private var activeRequest: LoadRequest?
    private var loadTask: Task<Void, Never>?
    private var loadGeneration = 0
    /// Set by a manual refresh so the next load asks the feed for different songs.
    private var wantsVariety = false
    private var lastLoadedAt: Date?
    private static let didPerformInstallRefreshKey = "moumusic.home.didPerformInstallRefresh.v2"
    private let recommendationCache = HomeRecommendationCache.shared

    private func cacheKey(for request: LoadRequest) -> HomeRecommendationCache.Key {
        HomeRecommendationCache.Key(
            loggedIn: request.loggedIn,
            mode: request.mode.rawValue,
            platform: request.platform.rawValue,
            qishuiSessionRevision: request.qishuiSessionRevision
        )
    }

    private func resetContent() {
        recommendPlaylists = []
        radarPlaylists = []
        toplists = []
        newAlbums = []
        topArtists = []
        dailyFirstCover = nil
        recommendTracks = []
        lxRecommendPlaylists = []
        lxToplists = []
        chartPreviews = [:]
        likedSimilarTracks = []
    }

    private func apply(_ snapshot: HomeRecommendationCache.Snapshot) {
        recommendPlaylists = snapshot.recommendPlaylists
        radarPlaylists = snapshot.radarPlaylists
        toplists = snapshot.toplists
        newAlbums = snapshot.newAlbums
        topArtists = snapshot.topArtists
        dailyFirstCover = snapshot.dailyFirstCover
        recommendTracks = snapshot.recommendTracks
        lxRecommendPlaylists = snapshot.lxRecommendPlaylists
        lxToplists = snapshot.lxToplists ?? []
        chartPreviews = snapshot.chartPreviews
        likedSimilarTracks = snapshot.likedSimilarTracks
        state = snapshot.hasContent ? .loaded : .idle
    }

    private func saveSnapshot(at date: Date = Date()) {
        guard let activeRequest else { return }
        recommendationCache.save(
            HomeRecommendationCache.Snapshot(
                savedAt: date,
                recommendPlaylists: recommendPlaylists,
                radarPlaylists: radarPlaylists,
                toplists: toplists,
                newAlbums: newAlbums,
                topArtists: topArtists,
                dailyFirstCover: dailyFirstCover,
                recommendTracks: recommendTracks,
                lxRecommendPlaylists: lxRecommendPlaylists,
                lxToplists: lxToplists,
                chartPreviews: chartPreviews,
                likedSimilarTracks: likedSimilarTracks
            ),
            for: cacheKey(for: activeRequest)
        )
    }

    func load(loggedIn: Bool, mode: HomeRecommendationMode,
              platform: LXCatalogPlatform,
              qishuiSessionRevision: Int = 0) async {
        let request = LoadRequest(loggedIn: loggedIn, mode: mode, platform: platform,
                                  qishuiSessionRevision: qishuiSessionRevision)
        let requestKey = cacheKey(for: request)

        // Apply a source-specific snapshot before starting a request. This is
        // the stale-while-revalidate pattern used by Beans Music: fresh data
        // returns immediately; stale data remains visible while refreshing.
        if activeRequest != request {
            activeRequest = request
            // Keep the displayed platform in step with the cached snapshot we apply.
            activeMode = mode
            activePlatform = mode == .netease ? .wy : platform
            if let snapshot = recommendationCache.snapshot(for: requestKey) {
                apply(snapshot)
                // An old snapshot without charts is shown, then refreshed in place.
                lastLoadedAt = (mode == .lx && snapshot.lxToplists == nil) ? nil : snapshot.savedAt
            } else {
                resetContent()
                lastLoadedAt = nil
                state = .idle
            }
        }

        if activeRequest == request {
            switch state {
            case .loaded:
                if let lastLoadedAt,
                   Date().timeIntervalSince(lastLoadedAt) < recommendationCache.ttl {
                    return
                }
            case .loading, .error:
                // The actual request is owned by the model rather than by the
                // SwiftUI view task. This lets it survive the first TabView
                // transition, which can cancel and recreate HomeView.
                if let loadTask {
                    await loadTask.value
                    return
                }
            case .idle:
                break
            }
        }

        loadGeneration += 1
        let generation = loadGeneration
        loadTask?.cancel()
        activeRequest = request

        // A clean install gets a small, bounded warm-up retry because the
        // source/catalogue bridge may still be starting. Persist the marker
        // only after a successful request so a cancelled/failed first launch
        // can recover on the next launch. The v2 key also gives users who
        // upgraded from the broken v1 warm-up one automatic retry.
        let needsInstallRefresh = !UserDefaults.standard.bool(forKey: Self.didPerformInstallRefreshKey)
        state = .loading
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performLoad(request, generation: generation,
                                   warmStart: needsInstallRefresh)
        }
        loadTask = task
        await task.value
    }

    private func performLoad(_ request: LoadRequest, generation: Int,
                             warmStart: Bool) async {
        let attempts = warmStart ? 4 : 1
        for attempt in 0..<attempts {
            guard generation == loadGeneration else { return }
            await loadOnce(loggedIn: request.loggedIn, mode: request.mode,
                           platform: request.platform, generation: generation)
            guard generation == loadGeneration else { return }
            if case .loaded = state {
                lastLoadedAt = Date()
                if warmStart {
                    UserDefaults.standard.set(true, forKey: Self.didPerformInstallRefreshKey)
                }
                loadTask = nil
                return
            }
            if attempt + 1 < attempts {
                do {
                    try await Task.sleep(for: .milliseconds(700 + attempt * 900))
                } catch {
                    return
                }
            }
        }
        if generation == loadGeneration {
            loadTask = nil
        }
    }

    private func loadOnce(loggedIn: Bool, mode: HomeRecommendationMode,
                          platform: LXCatalogPlatform, generation: Int) async {
        guard generation == loadGeneration else { return }
        let variety = wantsVariety
        wantsVariety = false
        activeMode = mode
        activePlatform = mode == .netease ? .wy : platform
        let hasExistingContent = !recommendTracks.isEmpty || !recommendPlaylists.isEmpty
            || !lxRecommendPlaylists.isEmpty || !toplists.isEmpty
            || !newAlbums.isEmpty || !topArtists.isEmpty
        if !hasExistingContent {
            state = .loading
        }

        if mode == .lx {
            // LX recommendations are catalogue-only. The selected source is
            // still the only component allowed to resolve audio on iOS.
            async let toplistsTask = LXCatalogService.officialToplists(platform: platform)
            let content = await LXCatalogService.recommendedContent(platform: platform, limit: 30, variety: variety)
            let charts = await toplistsTask
            guard generation == loadGeneration else { return }
            lxToplists = charts
            lxRecommendPlaylists = content.playlists
            var tracks = content.tracks

            // The WY catalogue has a reliable live song feed, while its
            // recommended playlist details can occasionally fail independently
            // of the playlist list request. Keep the homepage useful in that
            // case and normalize these tracks before they enter the queue so
            // playback still goes through the selected LX source.
            if platform == .wy {
                var liveTracks = (try? await NeteaseAPI.hotSongs(limit: variety ? 100 : 30))?
                    .map { $0.normalizedForLXPlayback() } ?? []
                if variety { liveTracks = Array(liveTracks.shuffled().prefix(30)) }
                if !liveTracks.isEmpty {
                    tracks = liveTracks
                }
                // LX 网易首页与网易模式共用同一套新分区（官方排行榜
                // 分页、推荐歌单、雷达、红心相似推荐），数据一并拉。
                await loadNetEaseHomeExtras(loggedIn: loggedIn, generation: generation)
                guard generation == loadGeneration else { return }
            }
            // 汽水的场景歌单解析失败时，用官方歌曲流补上「推荐歌曲」。
            if platform == .sd, tracks.isEmpty {
                tracks = await QishuiCatalogService.freshRecommendedTracks(limit: 30)
            }
            recommendTracks = tracks
            dailyFirstCover = tracks.first?.album.picUrl
                ?? content.playlists.first?.coverURL
            saveSnapshot()
            state = recommendTracks.isEmpty && lxRecommendPlaylists.isEmpty && lxToplists.isEmpty
                && toplists.isEmpty && recommendPlaylists.isEmpty
                ? .error("LX 暂无推荐结果，请检查网络或切换推荐平台")
                : .loaded
            return
        }

        // Public NetEase recommendations are restored as a catalogue family.
        // No account or NetEase audio URL is used here; queued tracks are
        // resolved by the selected LX User API in PlayerService.
        async let playlistsTask = fetchRecommendPlaylists(loggedIn: loggedIn)
        async let hotSongsTask = try? NeteaseAPI.hotSongs(limit: variety ? 100 : 30)
        async let toplistsTask = try? NeteaseAPI.toplists()
        async let albumsTask = try? NeteaseAPI.newAlbums(limit: 20)
        async let artistsTask = try? NeteaseAPI.topArtists()

        recommendPlaylists = await playlistsTask
        guard generation == loadGeneration else { return }
        let hotSongs = await hotSongsTask ?? []
        guard generation == loadGeneration else { return }
        // Never replace a live recommendation feed with a fixed keyword
        // search. An empty response is shown as an empty state and can be
        // retried with pull-to-refresh.
        var normalizedHot = hotSongs.map { $0.normalizedForLXPlayback() }
        if variety { normalizedHot = Array(normalizedHot.shuffled().prefix(30)) }
        recommendTracks = normalizedHot
        guard generation == loadGeneration else { return }
        toplists = Self.orderedToplists(await toplistsTask ?? [])
        newAlbums = await albumsTask ?? []
        topArtists = Array((await artistsTask ?? []).prefix(12))
        guard generation == loadGeneration else { return }
        await loadChartPreviews(generation: generation)
        guard generation == loadGeneration else { return }
        if loggedIn {
            if let daily = try? await NeteaseAPI.dailyRecommendSongs() {
                dailyFirstCover = daily.first?.album.picUrl
            }
            await loadRadarPlaylists()
            await loadLikedSimilarTracks(generation: generation)
        }
        saveSnapshot()
        state = recommendPlaylists.isEmpty && recommendTracks.isEmpty
            && newAlbums.isEmpty && toplists.isEmpty && topArtists.isEmpty
            ? .error("网易云推荐暂时不可用，请检查网络后重试")
            : .loaded
    }

    func reload(loggedIn: Bool, mode: HomeRecommendationMode,
                platform: LXCatalogPlatform,
                qishuiSessionRevision: Int = 0) async {
        if let activeRequest {
            recommendationCache.invalidate(cacheKey(for: activeRequest))
        }
        loadGeneration += 1
        loadTask?.cancel()
        loadTask = nil
        wantsVariety = true
        activeRequest = nil
        resetContent()
        lastLoadedAt = nil
        state = .idle
        await load(loggedIn: loggedIn, mode: mode, platform: platform,
                   qishuiSessionRevision: qishuiSessionRevision)
    }

    private func loadRadarPlaylists() async {
        let briefs = await withTaskGroup(of: (Int, NeteaseAPI.PlaylistBrief.Body?).self) { group in
            for id in Self.radarPlaylistIDs {
                group.addTask {
                    (id, try? await NeteaseAPI.playlistBrief(id: id))
                }
            }
            var byID: [Int: NeteaseAPI.PlaylistBrief.Body] = [:]
            for await (id, brief) in group {
                if let brief { byID[id] = brief }
            }
            return byID
        }
        radarPlaylists = Self.radarPlaylistIDs.compactMap { id in
            guard let brief = briefs[id] else { return nil }
            // Names arrive as "今天从《…》听起|私人雷达" — split into title/subtitle.
            let parts = (brief.name ?? "").components(separatedBy: "|")
            let title = parts.count > 1 ? parts.last! : (brief.name ?? String(localized: "雷达歌单"))
            let subtitle = parts.count > 1 ? parts.dropLast().joined(separator: "|") : nil
            return RadarPlaylist(id: id, title: title, subtitle: subtitle, coverURL: brief.coverImgUrl)
        }
    }

    /// 官方四榜排最前（分页区靠它取榜），其余榜单随后补齐到 12 个，
    /// 避免官方榜被接口返回顺序截掉。
    static func orderedToplists(_ all: [ToplistItem]) -> [ToplistItem] {
        let official = officialChartIDs.compactMap { id in all.first { $0.id == id } }
        let rest = all.filter { !officialChartIDs.contains($0.id) }
        return Array((official + rest).prefix(12))
    }

    /// LX 网易分支补拉网易模式同款分区数据：官方榜 + 前 3 首
    /// 预览、推荐歌单、雷达歌单、红心相似推荐。
    private func loadNetEaseHomeExtras(loggedIn: Bool, generation: Int) async {
        async let playlistsTask = fetchRecommendPlaylists(loggedIn: loggedIn)
        async let toplistsTask = try? NeteaseAPI.toplists()
        recommendPlaylists = await playlistsTask
        guard generation == loadGeneration else { return }
        toplists = Self.orderedToplists(await toplistsTask ?? [])
        guard generation == loadGeneration else { return }
        await loadChartPreviews(generation: generation)
        guard generation == loadGeneration else { return }
        if loggedIn {
            await loadRadarPlaylists()
            await loadLikedSimilarTracks(generation: generation)
        }
    }

    /// 官方四榜各拉前 3 首真实歌曲（ToplistItem 自带的预览
    /// 只有歌名/歌手字符串，没有封面也不能播）。
    private func loadChartPreviews(generation: Int) async {
        let ids = Self.officialChartIDs.filter { id in
            toplists.contains { $0.id == id }
        }
        guard !ids.isEmpty else { return }
        let previews = await withTaskGroup(of: (Int, [Track]).self) { group in
            for id in ids {
                group.addTask {
                    (id, (try? await NeteaseAPI.playlistPreview(id: id, limit: 3)) ?? [])
                }
            }
            var byID: [Int: [Track]] = [:]
            for await (id, tracks) in group where !tracks.isEmpty {
                byID[id] = tracks
            }
            return byID
        }
        guard generation == loadGeneration else { return }
        chartPreviews = previews
    }

    /// 「根据你喜爱的歌曲为你推荐」：取几首红心歌曲走相似
    /// 歌曲接口，汇总去重、剔除已红心的，封顶 12 首。没有
    /// 红心歌曲时保持空，分区不出现。
    private func loadLikedSimilarTracks(generation: Int) async {
        let liked = AccountStore.shared.likedTrackIDs
        guard !liked.isEmpty else {
            likedSimilarTracks = []
            return
        }
        let seeds = Array(liked.prefix(6))
        let batches = await withTaskGroup(of: [Track].self) { group in
            for seed in seeds {
                group.addTask {
                    (try? await NeteaseAPI.similarSongs(id: seed, limit: 10)) ?? []
                }
            }
            var all: [[Track]] = []
            for await batch in group { all.append(batch) }
            return all
        }
        guard generation == loadGeneration else { return }
        var seen = Set<Int>()
        var merged: [Track] = []
        // 按种子轮流取，保证每首红心歌的相似歌都有露脸机会，
        // 而不是被第一批刷满。
        let maxBatch = batches.map(\.count).max() ?? 0
        for index in 0..<maxBatch {
            for batch in batches where batch.indices.contains(index) {
                let track = batch[index]
                guard !liked.contains(track.id), seen.insert(track.id).inserted else { continue }
                merged.append(track.normalizedForLXPlayback())
                if merged.count >= 12 { break }
            }
            if merged.count >= 12 { break }
        }
        likedSimilarTracks = merged
    }

    private func fetchRecommendPlaylists(loggedIn: Bool) async -> [PlaylistSummary] {
        if loggedIn {
            async let recommend = try? NeteaseAPI.recommendResource()
            async let personalized = try? NeteaseAPI.personalizedPlaylists(limit: 30)
            let head = await recommend ?? []
            let tail = await personalized ?? []
            var seen = Set<Int>()
            return (head + tail).filter { seen.insert($0.id).inserted }
        }
        return (try? await NeteaseAPI.personalizedPlaylists(limit: 30)) ?? []
    }
}

struct HomeView: View {
    @EnvironmentObject private var account: AccountStore
    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var settings: SettingsManager
#if os(iOS)
    /// Bilibili is one more home platform: the window swaps the bottom tabs while this is on.
    @AppStorage("moumusic.home.bilibiliActive") private var bilibiliActive = false
    @EnvironmentObject private var qqMusic: QQMusicSessionStore
    @EnvironmentObject private var kugou: KugouSessionStore
    @State private var showPlatformAccount = false
#endif
    @StateObject private var model = HomeViewModel.shared
#if os(iOS)
    @ObservedObject private var remoteControl = RemoteControlStore.shared
    @AppStorage("moumusic.announcement.lastShown") private var lastShownAnnouncement = ""
    /// The announcement the user closed with the X; a changed announcement text shows the card again.
    @AppStorage("moumusic.announcement.dismissed") private var dismissedAnnouncement = ""
    @State private var showAnnouncementPopup = false
#endif
    /// 大标题折叠的滚动 offset（0 = 顶部），只驱动标题与顶栏
    /// 毛玻璃，底栏收缩仍走 BottomBarCollapseStore。
    @State private var titleCollapseOffset: CGFloat = 0
    @State private var roamCovers: [URL] = []
    @State private var heartbeatCovers: [URL] = []
    @State private var lxChartCovers: [String: [URL]] = [:]
    /// 官方榜全量歌曲缓存（点行播放时拉一次，之后直接用）。
    @State private var chartFullTracks: [Int: [Track]] = [:]
    @State private var coverToken = UUID()

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    EchoLargeTitleHeader(title: "推荐",
                                         offset: titleCollapseOffset,
                                         leadingPadding: Theme.Layout.contentInset)

                    communityAnnouncement

                    standardHomeBody
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                // Blank space below short content belongs to the
                // scroll content too, so dragging there still scrolls
                // and pulls to refresh.
                .frame(minHeight: proxy.size.height, alignment: .top)
                .contentShape(Rectangle())
                .modifier(BeansScrollCollapseTracker())
                .echoTitleCollapseContent(offset: $titleCollapseOffset)
            }
            .scrollBounceBehavior(.always)
            .coordinateSpace(name: BeansScrollCollapse.coordinateSpace)
            .modifier(BeansScrollCollapseScrollModifier())
            .echoTitleCollapseScroll(offset: $titleCollapseOffset)
            .echoTitleCollapseBar(title: "推荐", offset: titleCollapseOffset)
        }
        // 大标题改走内容区自绘（滚动折叠），系统标题留空，
        // 折叠后的小标题由 echoTitleCollapseBar 呈现。
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        #if os(iOS)
        .toolbar {
            if UIDevice.current.userInterfaceIdiom != .pad {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Section("首页推荐平台") {
                            ForEach(homePlatforms) { platform in
                                Button {
                                    selectHomePlatform(platform)
                                } label: {
                                    HStack(spacing: 8) {
                                        PlatformGlyph(platform: platform, contentMode: .fill)
                                            .frame(width: 28, height: 28)
                                            .clipShape(Circle())
                                        Text(platform.displayName)
                                        if isHomePlatform(platform) {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                            if settings.bilibiliMode != .disabled {
                                Button {
                                    bilibiliActive = true
                                } label: {
                                    HStack(spacing: 8) {
                                        BrandIconView(name: "BrandBilibili", contentMode: .fill)
                                            .frame(width: 28, height: 28)
                                            .clipShape(Circle())
                                        Text("哔哩哔哩")
                                    }
                                }
                            }
                        }
                    } label: {
                        HomePlatformBadge(platform: selectedHomePlatform)
                    }
                    .accessibilityLabel("当前首页平台：\(selectedHomePlatform.displayName)，点击切换")
                    .accessibilityHint("选择首页推荐平台或打开哔哩哔哩")
                }
                .echoCircleItem()
                if selectedHomePlatform == .tx || selectedHomePlatform == .kg {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            showPlatformAccount = true
                        } label: {
                            platformAccountMark
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(selectedHomePlatform.displayName)账号")
                    }
                    .echoCircleItem()
                }
                ToolbarItem(placement: .topBarTrailing) {
                    EchoAvatarButton()
                }
                .echoCircleItem()
            }
        }
        #endif
        .task(id: homeTaskID) {
            await loadCurrentHome()
        }
        .onAppear {
            // The shared model keeps scroll state between tabs, but the feed
            // itself must be refreshed after its short cache expires.
            Task {
                await loadCurrentHome()
            }
        }
        .refreshable {
            await loadCurrentHome(force: true)
        }
        #if os(iOS)
        .sheet(isPresented: $showPlatformAccount) {
            PlatformAccountPage(platform: selectedHomePlatform)
                .environmentObject(qqMusic)
                .environmentObject(kugou)
                .environmentObject(player)
        }
        .task { await RemoteControlStore.shared.refreshIfNeeded() }
        .onChange(of: remoteControl.announcementText) { _ in presentAnnouncementIfNew() }
        .onChange(of: remoteControl.announcementEnabled) { _ in presentAnnouncementIfNew() }
        .onAppear { presentAnnouncementIfNew() }
        .alert("公告", isPresented: $showAnnouncementPopup) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text(remoteControl.announcementText)
        }
        #endif
    }

    #if os(iOS)
    private func presentAnnouncementIfNew() {
        guard remoteControl.announcementEnabled, !remoteControl.announcementText.isEmpty,
              lastShownAnnouncement != remoteControl.announcementText else { return }
        lastShownAnnouncement = remoteControl.announcementText
        showAnnouncementPopup = true
    }
    #endif

    private var homeTaskID: String {
        return "music-\(account.isLoggedIn)-\(settings.homeRecommendationMode.rawValue)-\(settings.homeRecommendationPlatform.rawValue)"
    }

    @ViewBuilder
    private var standardHomeBody: some View {
        switch model.state {
        case .idle, .loading:
            loadingBody
        case .error(let message):
            ErrorStateView(message: message) {
                Task { await loadCurrentHome(force: true) }
            }
            .frame(minHeight: 400)
        case .loaded:
            if model.activeMode == .lx {
                lxLoadedBody
            } else {
                loadedBody
            }
        }
    }

    @MainActor
    private func loadCurrentHome(force: Bool = false) async {
        if force {
            await model.reload(loggedIn: account.isLoggedIn,
                               mode: settings.homeRecommendationMode,
                               platform: settings.homeRecommendationPlatform,
                               qishuiSessionRevision: 0)
        } else {
            await model.load(loggedIn: account.isLoggedIn,
                             mode: settings.homeRecommendationMode,
                             platform: settings.homeRecommendationPlatform,
                             qishuiSessionRevision: 0)
        }
        await loadRotatingCovers()
    }

    /// Live song art for LX 漫游, 心动模式 and the official charts. Does not start playback.
    private func loadRotatingCovers() async {
        let token = UUID()
        coverToken = token
        if settings.homeRecommendationMode == .lx {
            let pool = echoCoverURLs(from: model.recommendTracks, limit: 24)
            var assigned: [String: [URL]] = [:]
            let charts = model.lxToplists
            if pool.count > 1, !charts.isEmpty {
                let slice = max(1, pool.count / max(charts.count, 1))
                for (index, chart) in charts.enumerated() {
                    let start = min(index * slice, max(pool.count - 1, 0))
                    let end = min(max(start + max(slice, 2), start + 1), pool.count)
                    let part = Array(pool[start..<end])
                    if part.count > 1 { assigned[chart.id] = part }
                }
            }
            // 漫游卡用 LX 推荐流的封面；心动模式仍是网易云红心歌曲，
            // 封面不能跟着清空，否则「进软件后这两张卡一直没有图，切平台回来才恢复」。
            let likedIDs = Array(account.likedTrackIDs.prefix(8))
            var likedTracks: [Track] = []
            if !likedIDs.isEmpty {
                likedTracks = (try? await NeteaseAPI.songDetails(ids: likedIDs))?.songs ?? []
            }
            guard coverToken == token else { return }
            lxChartCovers = assigned
            roamCovers = pool
            heartbeatCovers = echoCoverURLs(from: likedTracks)
            return
        }

        async let fmTracks = (try? await NeteaseAPI.personalFM()) ?? []
        let likedIDs = Array(account.likedTrackIDs.prefix(8))
        async let likedTracks = likedIDs.isEmpty
            ? [Track]()
            : ((try? await NeteaseAPI.songDetails(ids: likedIDs))?.songs ?? [])
        var fm = await fmTracks
        var liked = await likedTracks
        // 刚启动时网易云登录态/网络可能还没就绪，FM 和红心歌单会返回空；
        // 之前只能「切个平台再回来」才恢复，这里补一次短重试。
        if fm.isEmpty, account.isLoggedIn {
            try? await Task.sleep(nanoseconds: 700_000_000)
            fm = (try? await NeteaseAPI.personalFM()) ?? []
        }
        if liked.isEmpty, account.isLoggedIn, !account.likedTrackIDs.isEmpty {
            let retryIDs = Array(account.likedTrackIDs.prefix(8))
            liked = (try? await NeteaseAPI.songDetails(ids: retryIDs))?.songs ?? []
        }
        guard coverToken == token else { return }
        roamCovers = echoCoverURLs(from: fm)
        heartbeatCovers = echoCoverURLs(from: liked)
        lxChartCovers = [:]
    }

    private var announcementKey: String {
        #if os(iOS)
        if remoteControl.announcementEnabled {
            return remoteControl.announcementText.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        #endif
        return ""
    }

    @ViewBuilder
    private var communityAnnouncement: some View {
        if !announcementKey.isEmpty, dismissedAnnouncement != announcementKey {
            ZStack(alignment: .topTrailing) {
                announcementCard
                Button {
                    withAnimation(.easeOut(duration: 0.2)) { dismissedAnnouncement = announcementKey }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                // Sits inside the card's top-right corner (card insets: contentInset horizontally, 8 on top).
                .padding(.top, 8 + 4)
                .padding(.trailing, Theme.Layout.contentInset + 4)
                .accessibilityLabel("关闭公告")
            }
        }
    }

    @ViewBuilder
    private var announcementCard: some View {
        #if os(iOS)
        if remoteControl.announcementEnabled, !remoteControl.announcementText.isEmpty {
            RemoteAnnouncementCard(text: remoteControl.announcementText,
                                   imageURL: remoteControl.announcementImageURL,
                                   colorHex: remoteControl.announcementTextColorHex)
        }
        #endif
    }
    private var lxLoadedBody: some View {
        LazyVStack(alignment: .leading, spacing: 10) {
#if os(macOS)
            homePlatformPicker
#endif
            if model.activePlatform == .wy {
                featureCards
            }
            #if os(iOS)
            if model.activePlatform != .wy && platformSignedIn {
                NavigationLink(value: Destination.daily) {
                    FeatureCard(
                        title: "每日推荐",
                        subtitle: "根据你的口味生成",
                        icon: "calendar",
                        coverURL: model.dailyFirstCover?.resizedImageURL(512),
                        showsDate: true
                    )
                }
                .buttonStyle(.plain)
                .padding(.horizontal, Theme.Layout.contentInset)
            }
            #endif

            #if os(iOS)
            // QQ 音乐 home has no 我的歌单 shelf; account playlists live on the account page.
            // 汽水的推荐页也不放「我的歌单」，收藏歌单统一收在「我的 → 汽水收藏」。
            if model.activePlatform != .tx, model.activePlatform != .sd {
                PlatformAccountPlaylists(platform: model.activePlatform)
            }
            #endif

            // 网易平台与网易模式共用同一套新分区（官方排行榜分页、
            // 推荐歌单、雷达、红心相似推荐）；其他平台保留各自的
            // 平台榜单与推荐歌曲。
            if model.activePlatform == .wy {
                netEaseHomeSections
            } else if !model.lxToplists.isEmpty || !model.recommendTracks.isEmpty || !model.lxRecommendPlaylists.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    if !model.lxToplists.isEmpty {
                        Shelf(title: "官方排行榜", rowHeight: 208) {
                            ForEach(model.lxToplists) { chart in
                                lxPlaylistCard(chart)
                            }
                        }
                    }
                    if model.activePlatform == .sd {
                        // 汽水的场景入口改成「点一下随机播放」的卡片，不再依赖歌单封面。
                        // 与上方排行榜卡片拉开距离，否则两排标题贴在一起。
                        QishuiSceneRadio()
                            .padding(.top, 22)
                    } else if model.lxToplists.isEmpty, !model.lxRecommendPlaylists.isEmpty {
                        Shelf(title: "热门歌单", rowHeight: 208) {
                            ForEach(model.lxRecommendPlaylists.prefix(12)) { playlist in
                                lxPlaylistCard(playlist)
                            }
                        }
                    }
                    if !model.recommendTracks.isEmpty {
                        HStack(alignment: .center, spacing: 8) {
                            SectionHeader(title: model.activePlatform == .wy
                                          ? "热门歌曲"
                                          : (model.activePlatform == .sd ? "汽水推荐歌曲" : "推荐歌曲"))
                            #if os(iOS)
                            TrackBatchDownloadButton(tracks: model.recommendTracks)
                            #endif
                        }
                        .padding(.horizontal, Theme.Layout.contentInset)
                        // 上方若是横向卡片架，标题需要留出呼吸空间，否则两行文字会贴在一起。
                        .padding(.top, (model.activePlatform == .sd || !model.lxRecommendPlaylists.isEmpty) ? 26 : 0)
                        TrackListView(tracks: model.recommendTracks, showsSummary: false, showsBatchDownload: false)
                            .padding(.horizontal, Theme.Layout.contentInset - 10)
                    }
                    // 汽水没有歌单广场，用官方搜索补两条风格内容，避免只有场景电台。
                    if model.activePlatform == .sd {
                        QishuiDiscoverySection(keyword: "华语", title: "华语精选")
                        QishuiDiscoverySection(keyword: "新歌", title: "新歌速递")
                    }
                }
            }
            PlayerClearanceSpacer()
        }
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

#if os(macOS)
    private var homePlatformPicker: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("首页推荐平台")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)

            HStack(spacing: 10) {
                ForEach(homePlatforms) { platform in
                    Button {
                        selectHomePlatform(platform)
                    } label: {
                        Text(platform.displayName)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(isHomePlatform(platform) ? .white : .primary)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(isHomePlatform(platform) ? Theme.accent : Color.secondary.opacity(0.12))
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .frame(minHeight: 32)
                }
            }
        }
        .padding(.top, 4)
    }
#endif

    private var homePlatforms: [LXCatalogPlatform] {
        LXCatalogPlatform.switcherCases
    }

#if os(iOS)
    private var selectedHomePlatform: LXCatalogPlatform {
        settings.homeRecommendationMode == .netease ? .wy : settings.homeRecommendationPlatform
    }

    private var platformAccountMark: some View {
        let loggedIn = selectedHomePlatform == .kg ? kugou.isLoggedIn : qqMusic.isLoggedIn
        let avatarURL = selectedHomePlatform == .kg ? kugou.avatarURL : qqMusic.avatarURL
        return ZStack {
            Circle().fill(.ultraThinMaterial)
            if loggedIn, let avatarURL {
                CachedAsyncImage(url: avatarURL.resizedImageURL(160)) {
                    Image(systemName: "person.crop.circle.fill")
                        .resizable().scaledToFit().foregroundStyle(.secondary)
                }
                .frame(width: 42, height: 42)
                .clipShape(Circle())
            } else {
                Image(systemName: loggedIn ? "person.crop.circle.fill" : "person.crop.circle.badge.plus")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: 42, height: 42)
        .clipShape(Circle())
        .overlay {
            Circle().strokeBorder(.white.opacity(0.55), lineWidth: 1.5)
        }
        .fixedSize()
    }

    private func platformMenuIcon(_ platform: LXCatalogPlatform) -> String {
        switch platform {
        case .wy: return "cloud.fill"
        case .kw: return "music.note"
        case .kg: return "headphones"
        case .tx: return "music.note.list"
        case .mg: return "waveform"
        case .sd: return "drop.fill"
        case .aggregate: return "music.note.house.fill"
        }
    }
#endif

    private func isHomePlatform(_ platform: LXCatalogPlatform) -> Bool {
        if platform == .wy { return settings.homeRecommendationMode == .netease }
        return settings.homeRecommendationMode == .lx
            && settings.homeRecommendationPlatform == platform
    }

    private func selectHomePlatform(_ platform: LXCatalogPlatform) {
#if os(iOS)
        bilibiliActive = false
#endif
        // Set the mode first: .task(id:) reads both, and a half-updated pair would
        // start a load for the wrong source.
        settings.homeRecommendationMode = platform == .wy ? .netease : .lx
        settings.homeRecommendationPlatform = platform
    }

    #if os(iOS)
    /// 每日推荐 shows on every platform that has a signed-in account (Kuwo and Migu have none in the app).
    private var platformSignedIn: Bool {
        switch model.activePlatform {
        // Only NetEase has a personalised daily list in the app; QQ / Kugou would only repeat their feed.
        case .wy: return account.isLoggedIn
        default: return false
        }
    }
    #endif

    private func lxPlaylistCard(_ playlist: LXPlaylistSummary) -> some View {
        NavigationLink(value: Destination.lxPlaylist(source: playlist.source, id: playlist.id)) {
            CoverCardBody(
                coverURL: playlist.coverURL?.resizedImageURL(384),
                title: playlist.name,
                subtitle: playlist.author ?? "",
                playCount: playlist.playCount,
                covers: lxChartCovers[playlist.id] ?? []
            )
        }
        .buttonStyle(.plain)
    }

    private var loadingBody: some View {
        VStack(alignment: .leading, spacing: 32) {
            HStack(spacing: 16) {
                ForEach(0..<3, id: \.self) { _ in
                    SkeletonView(cornerRadius: Theme.Radius.large)
                        .frame(width: 230, height: 132)
                }
            }
            SkeletonShelf()
            SkeletonShelf()
        }
        .padding(Theme.Layout.contentInset)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var loadedBody: some View {
        LazyVStack(alignment: .leading, spacing: 4) {
#if os(macOS)
            homePlatformPicker
#endif
            featureCards

            netEaseHomeSections

            if !model.newAlbums.isEmpty {
                Shelf(title: "新碟上架", rowHeight: Theme.Layout.coverShelfHeight) {
                    ForEach(model.newAlbums) { album in
                        albumCard(album)
                    }
                }
            }

            if !model.topArtists.isEmpty {
                Shelf(title: "推荐歌手", rowHeight: Theme.Layout.artistShelfHeight) {
                    ForEach(model.topArtists) { artist in
                        artistCard(artist)
                    }
                }
            }

            PlayerClearanceSpacer()
        }
        .padding(.top, 0)
        .padding(.bottom, Theme.Layout.contentInset - 8)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - 网易新分区（官方排行榜分页 / 推荐歌单 / 雷达 / 红心相似推荐）

    /// 每日推荐 / LX 漫游 / 心动模式下方的四个分区，网易模式与
    /// LX 网易分支共用。每个分区数据为空时整区不出现，不留空壳。
    @ViewBuilder
    private var netEaseHomeSections: some View {
        if !model.officialCharts.isEmpty {
            officialChartsSection
        }

        if !model.recommendPlaylists.isEmpty {
            Shelf(title: "推荐歌单", rowHeight: 208) {
                ForEach(model.recommendPlaylists.prefix(12)) { playlist in
                    playlistCard(playlist)
                }
            }
        }

        if !model.radarPlaylists.isEmpty {
            Shelf(title: "雷达歌单", rowHeight: Theme.Layout.coverShelfHeight) {
                ForEach(model.radarPlaylists) { radar in
                    NavigationLink(value: Destination.playlist(radar.id)) {
                        CoverCardBody(
                            coverURL: radar.coverURL?.resizedImageURL(384),
                            title: radar.title,
                            subtitle: radar.subtitle
                        ) {
                            playPlaylist(radar.id)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
        }

        if !model.likedSimilarTracks.isEmpty {
            likedSimilarSection
        }
    }

    /// 官方排行榜：横向分页滑切换榜单，每页榜名 + 前 3 首。
    /// 页宽钉死（屏宽减边距再减一截露出下一页），整页吸附。
    private var officialChartsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionHeader(title: "官方排行榜")
                .padding(.horizontal, Theme.Layout.contentInset)
            GeometryReader { geo in
                let pageWidth = max(geo.size.width - Theme.Layout.contentInset * 2 - 28, 240)
                chartPager(pageWidth: pageWidth)
            }
            .frame(height: Self.chartPageHeight)
        }
        .padding(.top, 16)
    }

    private static let chartPageHeight: CGFloat = 236

    @ViewBuilder
    private func chartPager(pageWidth: CGFloat) -> some View {
        let pages = LazyHStack(alignment: .top, spacing: 12) {
            ForEach(model.officialCharts) { chart in
                chartPage(chart, width: pageWidth)
            }
        }
        .padding(.horizontal, Theme.Layout.contentInset)
        .padding(.vertical, 4)

        if #available(iOS 17.0, macOS 14.0, *) {
            ScrollView(.horizontal, showsIndicators: false) {
                pages.scrollTargetLayout()
            }
            .scrollTargetBehavior(.viewAligned)
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                pages
            }
        }
    }

    private func chartPage(_ chart: ToplistItem, width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            NavigationLink(value: Destination.toplist(chart.id)) {
                HStack(spacing: 10) {
                    Text(chart.name)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.tertiary)
                    Spacer(minLength: 0)
                    if let frequency = chart.updateFrequency, !frequency.isEmpty {
                        Text(frequency)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .frame(height: 52)

            ForEach(Array((model.chartPreviews[chart.id] ?? []).prefix(3).enumerated()),
                    id: \.element.playbackKey) { index, track in
                chartRow(chart: chart, track: track, rank: index + 1)
                if index < 2 {
                    Divider().padding(.leading, 82)
                }
            }
        }
        .frame(width: width, height: Self.chartPageHeight, alignment: .topLeading)
    }

    private func chartRow(chart: ToplistItem, track: Track, rank: Int) -> some View {
        Button {
            playChartTrack(chartID: chart.id, chartName: chart.name, track: track)
        } label: {
            HStack(spacing: 10) {
                CachedAsyncImage(url: track.album.picUrl?.resizedImageURL(128))
                    .frame(width: 44, height: 44)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                Text("\(rank)")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(rank == 1 ? Theme.accent : .secondary)
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 2) {
                    Text(track.name)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(track.artistNames)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: "play.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                    .frame(width: 30, height: 30)
                    .background(Theme.accent.opacity(0.12), in: Circle())
            }
            .frame(height: 56)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("播放 \(track.name)")
    }

    /// 点榜单行：拉全榜歌曲后从所点歌曲开始播（只播 3 首
    /// 预览队列太短）；拉取失败时退回预览队列。
    private func playChartTrack(chartID: Int, chartName: String, track: Track) {
        Task {
            var tracks = chartFullTracks[chartID] ?? []
            if tracks.isEmpty {
                if let detail = try? await NeteaseAPI.playlistDetail(id: chartID) {
                    tracks = detail.playlist.tracks
                    if tracks.isEmpty {
                        let ids = detail.playlist.trackIds.map(\.id)
                        tracks = (try? await NeteaseAPI.songDetails(ids: Array(ids.prefix(500))))?.songs ?? []
                    }
                }
                if !tracks.isEmpty {
                    chartFullTracks[chartID] = tracks
                }
            }
            if tracks.isEmpty {
                tracks = model.chartPreviews[chartID] ?? []
            }
            guard !tracks.isEmpty else { return }
            player.play(tracks: tracks, source: .playlist(chartID), startAt: track,
                        context: .playlist(id: chartID, name: chartName))
        }
    }

    /// 根据你喜爱的歌曲为你推荐：红心歌曲的相似歌曲列表。
    private var likedSimilarSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            SectionHeader(title: "根据你喜爱的歌曲为你推荐")
                .padding(.horizontal, Theme.Layout.contentInset)
            VStack(spacing: 0) {
                ForEach(Array(model.likedSimilarTracks.prefix(8).enumerated()),
                        id: \.element.playbackKey) { index, track in
                    likedSimilarRow(track)
                    if index < min(model.likedSimilarTracks.count, 8) - 1 {
                        Divider().padding(.leading, 72)
                    }
                }
            }
            .padding(.horizontal, Theme.Layout.contentInset)
        }
        .padding(.top, 16)
    }

    private func likedSimilarRow(_ track: Track) -> some View {
        Button {
            player.play(tracks: model.likedSimilarTracks, source: .none, startAt: track,
                        context: nil)
        } label: {
            HStack(spacing: 10) {
                CachedAsyncImage(url: track.album.picUrl?.resizedImageURL(128))
                    .frame(width: 44, height: 44)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(track.name)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(track.artistNames)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: "play.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                    .frame(width: 30, height: 30)
                    .background(Theme.accent.opacity(0.12), in: Circle())
            }
            .frame(height: 56)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("播放 \(track.name)")
    }

    // MARK: - Feature cards

    private var featureCards: some View {
        GeometryReader { geo in
            let gap: CGFloat = 10
            let dailyWidth = max((geo.size.width - gap) * 0.56, 168)
            let sideWidth = max(geo.size.width - dailyWidth - gap, 118)
            HStack(alignment: .top, spacing: gap) {
                NavigationLink(value: Destination.daily) {
                    FeatureCard(
                        title: "每日推荐",
                        subtitle: "根据你的口味生成",
                        icon: "calendar",
                        coverURL: model.dailyFirstCover?.resizedImageURL(512),
                        showsDate: true,
                        size: CGSize(width: dailyWidth, height: 148)
                    )
                }
                .buttonStyle(.plain)

                VStack(spacing: gap) {
                    Button {
                        player.startFM()
                    } label: {
                        FeatureCard(
                            title: "LX 漫游",
                            subtitle: "按首页平台生成漫游队列",
                            icon: "wave.3.right.circle.fill",
                            coverURL: roamCovers.first,
                            covers: roamCovers,
                            gradient: [Color(red: 0.16, green: 0.20, blue: 0.42),
                                       Color(red: 0.36, green: 0.24, blue: 0.62)],
                            size: CGSize(width: sideWidth, height: 69)
                        )
                    }
                    .buttonStyle(.interactiveCard)

                    Button {
                        startHeartbeatMode()
                    } label: {
                        FeatureCard(
                            title: "心动模式",
                            subtitle: account.isLoggedIn ? "你的红心歌曲和相似推荐" : "登录后开启",
                            icon: "heart.circle.fill",
                            coverURL: heartbeatCovers.first,
                            covers: heartbeatCovers,
                            gradient: [Color(red: 0.85, green: 0.19, blue: 0.41),
                                       Color(red: 0.98, green: 0.42, blue: 0.34)],
                            size: CGSize(width: sideWidth, height: 69)
                        )
                    }
                    .buttonStyle(.interactiveCard)
                }
            }
        }
        .frame(height: 148)
        .padding(.horizontal, Theme.Layout.contentInset)
        .padding(.vertical, 6)
    }

    private func startHeartbeatMode() {
        guard account.isLoggedIn else {
            ToastCenter.shared.show(String(localized: "登录网易云后即可使用心动模式"))
            return
        }
        Task {
            // 启动时账号资料可能还没同步完（likedSongsPlaylist / 红心歌单为空），
            // 这里补拉一次，避免「刚进软件点心动模式没反应，切平台回来才好」。
            if account.likedSongsPlaylist == nil || account.likedTrackIDs.isEmpty {
                await account.refreshLibrary()
            }
            guard let likedList = account.likedSongsPlaylist else {
                ToastCenter.shared.show(String(localized: "心动模式暂时不可用，请稍后重试"))
                return
            }
            guard let seed = account.likedTrackIDs.randomElement() else {
                ToastCenter.shared.show(String(localized: "先收藏一些喜欢的歌曲吧"))
                return
            }
            do {
                let tracks = try await NeteaseAPI.intelligenceList(songID: seed, playlistID: likedList.id)
                guard !tracks.isEmpty else {
                    ToastCenter.shared.show(String(localized: "心动模式暂时不可用"))
                    return
                }
                player.play(tracks: tracks, source: .playlist(likedList.id),
                            context: .heartbeat)
                ToastCenter.shared.show(String(localized: "已开启心动模式"))
            } catch {
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

    // MARK: - Cards

    private func playlistCard(_ playlist: PlaylistSummary) -> some View {
        NavigationLink(value: Destination.playlist(playlist.id)) {
            CoverCardBody(
                coverURL: playlist.coverURL?.resizedImageURL(384),
                title: playlist.name,
                subtitle: playlist.copywriter,
                playCount: playlist.playCount
            ) {
                playPlaylist(playlist.id)
            }
        }
        .buttonStyle(.plain)
    }

    private func albumCard(_ album: AlbumSummary) -> some View {
        NavigationLink(value: Destination.album(album.id)) {
            CoverCardBody(
                coverURL: album.picUrl?.resizedImageURL(384),
                title: album.name,
                subtitle: album.artistName
            ) {
                Task {
                    if let detail = try? await NeteaseAPI.album(id: album.id) {
                        player.play(tracks: detail.songs, source: .album(album.id),
                                    context: .album(id: album.id, name: album.name))
                    }
                }
            }
        }
        .buttonStyle(.plain)
    }

    private func artistCard(_ artist: ArtistSummary) -> some View {
        NavigationLink(value: Destination.artist(artist.id)) {
            VStack(spacing: 10) {
                CachedAsyncImage(url: artist.picUrl?.resizedImageURL(256))
                    .frame(width: 128, height: 128)
                    .clipShape(Circle())
                    .overlay(Circle().strokeBorder(.primary.opacity(0.08), lineWidth: 0.5))
                Text(artist.name)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            .frame(width: 140)
        }
        .buttonStyle(.plain)
    }

    private func playPlaylist(_ id: Int) {
        Task {
            guard let detail = try? await NeteaseAPI.playlistDetail(id: id) else { return }
            var tracks = detail.playlist.tracks
            if tracks.isEmpty {
                let ids = detail.playlist.trackIds.map(\.id)
                tracks = (try? await NeteaseAPI.songDetails(ids: Array(ids.prefix(500))))?.songs ?? []
            }
            player.play(tracks: tracks, source: .playlist(id),
                        context: .playlist(id: id, name: detail.playlist.name))
        }
    }
}

// MARK: - Feature card

struct FeatureCard: View {
    let title: String
    let subtitle: String
    let icon: String
    var coverURL: URL?
    var covers: [URL] = []
    var gradient: [Color] = [Color(red: 0.75, green: 0.16, blue: 0.22),
                             Color(red: 0.95, green: 0.35, blue: 0.28)]
    var showsDate = false
    var size: CGSize = CGSize(width: 230, height: 132)

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            if covers.count > 1 {
                RotatingCover(urls: covers)
                    .frame(width: size.width, height: size.height)
                LinearGradient(colors: [.black.opacity(0.1), .black.opacity(0.68)],
                               startPoint: .top, endPoint: .bottom)
            } else if let coverURL {
                CachedAsyncImage(url: coverURL)
                    .frame(width: size.width, height: size.height)
                LinearGradient(colors: [.black.opacity(0.1), .black.opacity(0.68)],
                               startPoint: .top, endPoint: .bottom)
            } else {
                LinearGradient(colors: gradient, startPoint: .topLeading, endPoint: .bottomTrailing)
                RadialGradient(colors: [.white.opacity(0.18), .clear],
                               center: .topLeading, startRadius: 0, endRadius: 220)
            }

            VStack(alignment: .leading, spacing: 3) {
                Group {
                    if showsDate {
                        dailyDateIcon
                    } else {
                        Image(systemName: icon)
                            .font(.system(size: size.height < 90 ? 16 : 22, weight: .medium))
                            .foregroundStyle(.white)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                Text(title)
                    .font(.system(size: size.height < 90 ? 13 : 15, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.75))
                    .lineLimit(1)
            }
            .padding(size.height < 90 ? 10 : 14)
            .shadow(color: .black.opacity(0.4), radius: 2, y: 1)
        }
        .frame(width: size.width, height: size.height)
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous)
                .strokeBorder(.white.opacity(0.12), lineWidth: 0.5)
        )
        .contentShape(Rectangle())
    }

    /// 系统日历符号自带日期格点，看起来像背后的小白点。这里只画空框，日期居中。
    private var dailyDateIcon: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .strokeBorder(.white, lineWidth: 1.4)
            VStack(spacing: 0) {
                Capsule()
                    .fill(.white)
                    .frame(width: 10, height: 1.6)
                    .offset(y: -7)
                Text("\(Calendar.current.component(.day, from: .now))")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white)
                    .offset(y: 1)
            }
        }
        .frame(width: 22, height: 22)
    }
}

#if os(iOS)
struct HomePlatformBadge: View {
    let platform: LXCatalogPlatform
    /// Stays under the 44pt bar height, so the badge stays a circle.
    var size: CGFloat = 42

    var body: some View {
        ZStack {
            Circle().fill(.ultraThinMaterial)
            PlatformGlyph(platform: platform, contentMode: .fill)
                .frame(width: size, height: size)
                .clipShape(Circle())
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay {
            Circle().strokeBorder(.white.opacity(0.55), lineWidth: 2.4)
        }
        .fixedSize()
    }

    private var iconName: String {
        switch platform {
        case .wy: return "cloud.fill"
        case .kw: return "waveform"
        case .kg: return "headphones"
        case .tx: return "music.note.list"
        case .mg: return "music.note"
        case .sd: return "drop.fill"
        case .aggregate: return "square.stack.3d.up.fill"
        }
    }

    private var tint: Color {
        switch platform {
        case .wy: return .red
        case .kw: return .orange
        case .kg: return .blue
        case .tx: return .green
        case .mg: return .purple
        case .sd: return .pink
        case .aggregate: return Theme.accent
        }
    }
}
#endif

/// Card body without its own Button wrapper (for use inside NavigationLink).
struct CoverCardBody: View {
    let coverURL: URL?
    let title: String
    var subtitle: String?
    var playCount: Int = 0
    var size: CGFloat = Theme.Layout.cardSize
    var covers: [URL] = []
    var onPlay: (() -> Void)?

    @State private var isHovering = false
    @Environment(\.flexibleCardWidth) private var flexibleWidth

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .bottomLeading) {
                artwork
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous)
                            .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
                    )
                if playCount > 0 {
                    PlayCountBadge(count: playCount)
                        .padding(6)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                }
                if let onPlay {
                    PlayOverlayButton(visible: isHovering, action: onPlay)
                        .padding(8)
                }
            }

            // Fixed-height text block: every card is exactly the same height, so cards
            // line up on the shelf no matter how many title lines or whether there is a subtitle.
            Text(title)
                .font(.system(size: 13, weight: .medium))
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .foregroundStyle(.primary)
                .frame(maxWidth: flexibleWidth ? .infinity : size, minHeight: 34, maxHeight: 34, alignment: .topLeading)
            Text((subtitle?.isEmpty == false) ? subtitle! : " ")
                .font(.system(size: 11))
                .lineLimit(1)
                .foregroundStyle(.secondary)
                .frame(maxWidth: flexibleWidth ? .infinity : size, minHeight: 14, maxHeight: 14, alignment: .topLeading)
        }
        .frame(maxWidth: flexibleWidth ? .infinity : size, alignment: .leading)
        // Pin every card to the top of its shelf row; cards with a one-line title
        // used to sit lower than cards with a two-line title.
        .frame(maxHeight: flexibleWidth ? nil : .infinity, alignment: .top)
        .contentShape(Rectangle())
        #if os(macOS)
        .onHover { isHovering = $0 }
        #endif
    }

    @ViewBuilder
    private var artwork: some View {
        if covers.count > 1 {
            RotatingCover(urls: covers)
                .aspectRatio(1, contentMode: .fit)
                .frame(maxWidth: flexibleWidth ? .infinity : size, maxHeight: flexibleWidth ? .infinity : size)
                .frame(width: flexibleWidth ? nil : size, height: flexibleWidth ? nil : size)
        } else if flexibleWidth {
            CachedAsyncImage(url: coverURL)
                .aspectRatio(1, contentMode: .fit)
                .frame(maxWidth: .infinity)
        } else {
            CachedAsyncImage(url: coverURL)
                .frame(width: size, height: size)
        }
    }
}

private struct RotatingCover: View {
    let urls: [URL]
    @State private var index = 0

    var body: some View {
        CachedAsyncImage(url: urls.indices.contains(index) ? urls[index] : urls.first)
            .id(index)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            .task(id: urls) {
                index = 0
                guard urls.count > 1 else { return }
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 4_000_000_000)
                    guard !Task.isCancelled, urls.count > 1 else { return }
                    withAnimation(.easeInOut(duration: 0.45)) {
                        index = (index + 1) % urls.count
                    }
                }
            }
    }
}

private func echoCoverURLs(from tracks: [Track], limit: Int = 8) -> [URL] {
    var seen = Set<String>()
    var urls: [URL] = []
    for track in tracks {
        guard let raw = track.album.picUrl, !raw.isEmpty, seen.insert(raw).inserted,
              let url = raw.resizedImageURL(512) else { continue }
        urls.append(url)
        if urls.count >= limit { break }
    }
    return urls
}

#if os(iOS)
/// Remote announcement set from the developer tools; long text wraps instead of overflowing.
private struct RemoteAnnouncementCard: View {
    let text: String
    let imageURL: URL?
    let colorHex: String

    private var textColor: Color {
        let hex = colorHex.trimmingCharacters(in: CharacterSet(charactersIn: "# "))
        guard hex.count == 6, let value = UInt32(hex, radix: 16) else { return .primary }
        return Color(red: Double((value >> 16) & 0xFF) / 255, green: Double((value >> 8) & 0xFF) / 255, blue: Double(value & 0xFF) / 255)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "megaphone.fill").foregroundStyle(Theme.accent)
                Text("公告").font(.caption.weight(.semibold)).foregroundStyle(Theme.accent)
            }
            if let imageURL {
                AsyncImage(url: imageURL) { image in
                    image.resizable().scaledToFit()
                } placeholder: { Color.clear.frame(height: 1) }
                .frame(maxWidth: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            Text(text)
                .font(.subheadline)
                .foregroundStyle(textColor)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .mouMaterialBackground(.thinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Theme.accent.opacity(0.16), lineWidth: 1)
        }
        .padding(.horizontal, Theme.Layout.contentInset)
        .padding(.top, 8)
    }
}
#endif

/// 汽水音乐没有歌单广场，用官方搜索按风格补一条内容，避免推荐页只有场景电台。
struct QishuiDiscoverySection: View {
    let keyword: String
    let title: String
    @State private var tracks: [Track] = []

    var body: some View {
        Group {
            if !tracks.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .center, spacing: 8) {
                        Text(title)
                            .font(.title2.weight(.semibold))
                        #if os(iOS)
                        TrackBatchDownloadButton(tracks: tracks)
                        #endif
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)
                    TrackListView(tracks: tracks, showsSummary: false, showsBatchDownload: false)
                        .padding(.horizontal, Theme.Layout.contentInset - 10)
                }
                .padding(.top, 10)
            }
        }
        .task(id: keyword) {
            guard tracks.isEmpty else { return }
            tracks = (try? await QishuiCatalogService.search(keyword, limit: 20)) ?? []
        }
    }
}
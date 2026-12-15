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
    /// LX 官方排行榜分页区：每个官方榜的前 3 首（键为榜单 LX id）。
    @Published var lxChartPreviews: [String: [Track]] = [:]
    /// LX 雷达等价分区：最新/更多歌单。
    @Published var lxHotPlaylists: [LXPlaylistSummary] = []
    /// LX 新碟上架（QQ 官方新碟接口；其余平台为空，走新歌速递）。
    @Published var lxNewAlbums: [LXCatalogService.LXAlbumSummary] = []
    /// LX 新歌速递：新歌榜前 8 首。
    @Published var lxNewSongs: [Track] = []
    @Published var lxNewSongsFromChart = false
    /// LX 推荐歌手。
    @Published var lxHotArtists: [LXCatalogService.LXArtistSummary] = []
    /// LX「根据你喜爱的歌曲为你推荐」：本地红心歌手的同歌手歌曲汇总。
    @Published var lxLikedSimilarTracks: [Track] = []
    /// 部分分区加载失败时的页面提示（整页仍有内容时展示）。
    @Published var lxSectionError: String?
    /// 下拉刷新代次：每次手动刷新递增，各分区据此推进官方
    /// 分页/窗口/场景轮换；汽水独立分区的视图也靠它重拉。
    @Published private(set) var refreshGeneration = 0

    /// LX 官方排行榜分页区实际展示的榜：已拉到预览的官方榜（最多 6 个）。
    var lxOfficialCharts: [LXPlaylistSummary] {
        Array(lxToplists.filter { !(lxChartPreviews[$0.id] ?? []).isEmpty }.prefix(6))
    }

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
    /// 下拉刷新前的旧内容快照：刷新期间旧内容保持上屏，
    /// 整轮失败时回滚到它，不让页面被骨架或错误页顶掉。
    private var refreshFallback: HomeRecommendationCache.Snapshot?
    /// 本轮加载起点（首屏可交互耗时打点用）。
    private var loadStartedAt: Date?
    private var loadTask: Task<Void, Never>?
    /// 首屏核心分区上屏后，后台并行补齐下方分区的任务。
    /// 新一轮加载开始时取消，代次守卫兜底防旧数据落地。
    private var deferredExtrasTask: Task<Void, Never>?
    private var loadGeneration = 0
    /// Set by a manual refresh so the next load asks the feed for different songs.
    private var wantsVariety = false
    private var lastLoadedAt: Date?
    private static let didPerformInstallRefreshKey = "moumusic.home.didPerformInstallRefresh.v2"
    private let recommendationCache = HomeRecommendationCache.shared

    init() {
        // 冷启动预热：上次会话的磁盘快照在首帧前直接上屏，
        // 网络刷新随后在后台进行（load() 会按真实请求键对账：
        // 键一致则无缝续用，键不一致则换上对应快照或骨架）。
        if let (key, snapshot) = recommendationCache.lastSnapshot(), snapshot.hasContent,
           key.mode == SettingsManager.shared.homeRecommendationMode.rawValue,
           key.mode == HomeRecommendationMode.netease.rawValue
               || key.platform == SettingsManager.shared.homeRecommendationPlatform.rawValue {
            activeMode = HomeRecommendationMode(rawValue: key.mode) ?? .netease
            activePlatform = activeMode == .netease
                ? .wy
                : (LXCatalogPlatform(rawValue: key.platform) ?? .wy)
            apply(snapshot)
            lastLoadedAt = snapshot.savedAt
            StartupTiming.mark("缓存快照上屏")
            prefetchHomeCovers()
        }
    }

    /// 当前是否已有内容上屏（决定加载时是否显示骨架）。
    private var hasDisplayedContent: Bool {
        !recommendPlaylists.isEmpty || !recommendTracks.isEmpty
            || !lxRecommendPlaylists.isEmpty || !toplists.isEmpty
            || !lxToplists.isEmpty || !newAlbums.isEmpty
            || !topArtists.isEmpty || !lxHotPlaylists.isEmpty
            || !lxNewSongs.isEmpty
    }

    /// 核心分区是否已有一路数据（首屏可交互判据）。
    private var hasCoreContent: Bool {
        !recommendPlaylists.isEmpty || !recommendTracks.isEmpty
            || !lxRecommendPlaylists.isEmpty || !toplists.isEmpty
            || !lxToplists.isEmpty || !newAlbums.isEmpty
            || !topArtists.isEmpty
    }

    /// 首个核心分区落地即上屏：骨架只等最快的一路，
    /// 其余分区到了再逐区出现。
    private func markCoreReadyIfNeeded() {
        if case .loaded = state { return }
        guard hasCoreContent else { return }
        state = .loaded
        StartupTiming.markHomeDataReady()
        if let loadStartedAt {
            logLoadTiming("首屏可交互", since: loadStartedAt, count: 1)
        }
        prefetchHomeCovers()
    }

    private func logLoadTiming(_ section: String, since start: Date, count: Int) {
        let ms = Int(Date().timeIntervalSince(start) * 1000)
        DiagnosticLogStore.shared.append(
            level: .info, category: "推荐加载",
            message: "分区耗时·\(section)",
            detail: "ms=\(ms) count=\(count)")
    }

    /// 首屏封面预取：与各卡片实际请求的尺寸一致
    /// （歌单/专辑 384、歌手 256、单曲行 128），
    /// 数据落地即预热图片缓存，滚动时不现等解码。
    private func prefetchHomeCovers() {
        var urls: [URL] = []
        urls += recommendPlaylists.prefix(12).compactMap { $0.coverURL?.resizedImageURL(384) }
        urls += lxRecommendPlaylists.prefix(12).compactMap { $0.coverURL?.resizedImageURL(384) }
        urls += recommendTracks.prefix(12).compactMap { $0.album.picUrl?.resizedImageURL(128) }
        urls += newAlbums.prefix(6).compactMap { $0.picUrl?.resizedImageURL(384) }
        urls += lxNewAlbums.prefix(6).compactMap { $0.coverURL?.resizedImageURL(384) }
        urls += topArtists.prefix(6).compactMap { $0.picUrl?.resizedImageURL(256) }
        urls += lxHotArtists.prefix(6).compactMap { $0.avatarURL?.resizedImageURL(256) }
        urls += toplists.prefix(4).compactMap { $0.coverImgUrl?.resizedImageURL(384) }
        urls += lxToplists.prefix(4).compactMap { $0.coverURL?.resizedImageURL(384) }
        urls += radarPlaylists.prefix(6).compactMap { $0.coverURL?.resizedImageURL(384) }
        urls += chartPreviews.values.flatMap { $0 }.prefix(12).compactMap { $0.album.picUrl?.resizedImageURL(128) }
        urls += lxChartPreviews.values.flatMap { $0 }.prefix(12).compactMap { $0.album.picUrl?.resizedImageURL(128) }
        if let dailyFirstCover, let url = dailyFirstCover.resizedImageURL(512) {
            urls.append(url)
        }
        ImageCache.prefetch(urls: urls)
    }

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
        lxChartPreviews = [:]
        lxHotPlaylists = []
        lxNewAlbums = []
        lxNewSongs = []
        lxNewSongsFromChart = false
        lxHotArtists = []
        lxLikedSimilarTracks = []
        lxSectionError = nil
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
        lxChartPreviews = snapshot.lxChartPreviews
        lxHotPlaylists = snapshot.lxHotPlaylists
        lxNewAlbums = snapshot.lxNewAlbums
        lxNewSongs = snapshot.lxNewSongs
        lxNewSongsFromChart = snapshot.lxNewSongsFromChart
        lxHotArtists = snapshot.lxHotArtists
        lxLikedSimilarTracks = snapshot.lxLikedSimilarTracks
        lxSectionError = nil
        state = snapshot.hasContent ? .loaded : .idle
    }

    private func makeSnapshot(at date: Date = Date()) -> HomeRecommendationCache.Snapshot {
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
            likedSimilarTracks: likedSimilarTracks,
            lxChartPreviews: lxChartPreviews,
            lxHotPlaylists: lxHotPlaylists,
            lxNewAlbums: lxNewAlbums,
            lxNewSongs: lxNewSongs,
            lxNewSongsFromChart: lxNewSongsFromChart,
            lxHotArtists: lxHotArtists,
            lxLikedSimilarTracks: lxLikedSimilarTracks
        )
    }

    private func saveSnapshot(at date: Date = Date()) {
        guard let activeRequest else { return }
        recommendationCache.save(makeSnapshot(at: date), for: cacheKey(for: activeRequest))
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
                if case .loaded = state {
                    StartupTiming.markHomeDataReady()
                }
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
                    DiagnosticLogStore.shared.append(
                        level: .info, category: "推荐加载",
                        message: "缓存命中·跳过拉取",
                        detail: "ageSec=\(Int(Date().timeIntervalSince(lastLoadedAt)))")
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
        deferredExtrasTask?.cancel()
        deferredExtrasTask = nil
        activeRequest = request

        // A clean install gets a small, bounded warm-up retry because the
        // source/catalogue bridge may still be starting. Persist the marker
        // only after a successful request so a cancelled/failed first launch
        // can recover on the next launch. The v2 key also gives users who
        // upgraded from the broken v1 warm-up one automatic retry.
        let needsInstallRefresh = !UserDefaults.standard.bool(forKey: Self.didPerformInstallRefreshKey)
        // stale-while-revalidate：已有内容上屏时后台刷新不切骨架，
        // 新数据逐区落地替换；只有真正没内容时才进加载态。
        if !hasDisplayedContent {
            state = .loading
        }
        loadStartedAt = Date()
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
                refreshFallback = nil
                StartupTiming.markHomeDataReady()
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

        let rotation = variety ? max(refreshGeneration, 1) : refreshGeneration

        if mode == .lx {
            // LX recommendations are catalogue-only. The selected source is
            // still the only component allowed to resolve audio on iOS.
            // 三路核心请求并发，谁先回来谁先上屏：首屏不再等最慢
            // 的一路跑完才出现（原先三路全齐才置 loaded）。
            enum LXCoreSection {
                case toplists([LXPlaylistSummary])
                case content(playlists: [LXPlaylistSummary], tracks: [Track])
                case liveTracks([Track])
            }
            var contentPlaylists: [LXPlaylistSummary] = []
            var contentTracks: [Track] = []
            var liveTracks: [Track] = []
            var contentSettled = false
            var liveSettled = platform != .wy
            var tracksAssigned = false

            func assignTracksIfReady() {
                guard contentSettled, liveSettled, !tracksAssigned else { return }
                tracksAssigned = true
                var tracks = contentTracks
                // The WY catalogue has a reliable live song feed, while its
                // recommended playlist details can occasionally fail independently
                // of the playlist list request. Keep the homepage useful in that
                // case and normalize these tracks before they enter the queue so
                // playback still goes through the selected LX source.
                if platform == .wy {
                    // 推荐歌曲走官方热歌榜窗口轮换（offset 推进），
                    // 不再本地洗牌同一批前 30 首。
                    if !liveTracks.isEmpty {
                        tracks = liveTracks
                    }
                    LXCatalogService.logSection(.wy, page: "推荐", section: "推荐歌曲",
                        endpoint: "/api/v6/playlist/detail(热歌榜3778678,offset=\(rotation * 30))",
                        count: tracks.count)
                }
                recommendTracks = tracks
                dailyFirstCover = tracks.first?.album.picUrl
                    ?? contentPlaylists.first?.coverURL
                markCoreReadyIfNeeded()
            }

            await withTaskGroup(of: LXCoreSection.self) { group in
                group.addTask {
                    let start = Date()
                    let charts = await LXCatalogService.officialToplists(platform: platform, fresh: variety)
                    await MainActor.run {
                        DiagnosticLogStore.shared.append(
                            level: .info, category: "推荐加载",
                            message: "分区耗时·官方排行榜",
                            detail: "ms=\(Int(Date().timeIntervalSince(start) * 1000)) count=\(charts.count)")
                    }
                    return .toplists(charts)
                }
                group.addTask {
                    let start = Date()
                    let content = await LXCatalogService.recommendedContent(
                        platform: platform, limit: 30, variety: variety, generation: rotation)
                    await MainActor.run {
                        DiagnosticLogStore.shared.append(
                            level: .info, category: "推荐加载",
                            message: "分区耗时·推荐目录",
                            detail: "ms=\(Int(Date().timeIntervalSince(start) * 1000)) count=\(content.playlists.count + content.tracks.count)")
                    }
                    return .content(playlists: content.playlists, tracks: content.tracks)
                }
                if platform == .wy {
                    group.addTask {
                        let start = Date()
                        let tracks = await self.fetchWYLiveTracks(platform: platform, rotation: rotation)
                        await MainActor.run {
                            DiagnosticLogStore.shared.append(
                                level: .info, category: "推荐加载",
                                message: "分区耗时·热歌榜实时流",
                                detail: "ms=\(Int(Date().timeIntervalSince(start) * 1000)) count=\(tracks.count)")
                        }
                        return .liveTracks(tracks)
                    }
                }
                for await section in group {
                    guard generation == loadGeneration else {
                        group.cancelAll()
                        break
                    }
                    switch section {
                    case .toplists(let charts):
                        lxToplists = charts
                    case .content(let playlists, let tracks):
                        contentPlaylists = playlists
                        contentTracks = tracks
                        contentSettled = true
                        lxRecommendPlaylists = playlists
                    case .liveTracks(let tracks):
                        liveTracks = tracks
                        liveSettled = true
                    }
                    assignTracksIfReady()
                    markCoreReadyIfNeeded()
                }
            }
            guard generation == loadGeneration else { return }
            // 汽水的场景歌单解析失败时，用官方歌曲流补上「推荐歌曲」。
            if platform == .sd, recommendTracks.isEmpty {
                let start = Date()
                let fallback = await QishuiCatalogService.freshRecommendedTracks(
                    limit: 30, generation: rotation)
                guard generation == loadGeneration else { return }
                logLoadTiming("汽水歌曲流补位", since: start, count: fallback.count)
                if !fallback.isEmpty {
                    recommendTracks = fallback
                    dailyFirstCover = fallback.first?.album.picUrl
                        ?? contentPlaylists.first?.coverURL
                }
                markCoreReadyIfNeeded()
            }

            let coreHasContent = !recommendTracks.isEmpty
                || !lxRecommendPlaylists.isEmpty || !lxToplists.isEmpty
            if coreHasContent {
                // 首帧先出：功能卡、推荐歌单、推荐歌曲已齐，立刻上屏；
                // 网易的同款新分区（官方排行榜分页、推荐歌单、雷达、
                // 红心相似推荐）与其余平台的网易式分区转入后台并行
                // 补齐，到了再逐区出现，不再让整页骨架等最慢的分区。
                saveSnapshot()
                state = .loaded
                scheduleDeferredExtras(generation: generation) { [weak self] in
                    guard let self else { return }
                    if platform == .wy {
                        await self.loadNetEaseHomeExtras(loggedIn: loggedIn, variety: variety,
                                                         rotation: rotation, generation: generation)
                    } else {
                        await self.loadLXHomeExtras(platform: platform, variety: variety,
                                                    rotation: rotation, generation: generation)
                    }
                }
                return
            }

            // 核心分区全空时保持原口径：等补充区也跑完再判定整页
            // 错误，避免把「补充区能救回来的页面」误判为不可用。
            if platform == .wy {
                await loadNetEaseHomeExtras(loggedIn: loggedIn, variety: variety,
                                            rotation: rotation, generation: generation)
            } else {
                await loadLXHomeExtras(platform: platform, variety: variety,
                                       rotation: rotation, generation: generation)
            }
            guard generation == loadGeneration else { return }
            let lxAllEmpty = recommendTracks.isEmpty && lxRecommendPlaylists.isEmpty && lxToplists.isEmpty
                && toplists.isEmpty && recommendPlaylists.isEmpty
                && lxHotPlaylists.isEmpty && lxNewSongs.isEmpty
            if lxAllEmpty, let refreshFallback, refreshFallback.hasContent {
                // 下拉刷新整轮失败：回滚刷新前内容，不顶掉页面。
                apply(refreshFallback)
                lxSectionError = "刷新失败，已保留上次内容"
                state = .loaded
                return
            }
            saveSnapshot()
            state = lxAllEmpty
                ? .error("LX 暂无推荐结果，请检查网络或切换推荐平台")
                : .loaded
            return
        }

        // Public NetEase recommendations are restored as a catalogue family.
        // No account or NetEase audio URL is used here; queued tracks are
        // resolved by the selected LX User API in PlayerService.
        // 刷新时各分区都走官方接口重新拉取并推进分页/窗口：
        // 推荐歌单大池子窗口、热歌榜 offset、新碟 offset、
        // 歌手榜窗口、榜单列表绕缓存。
        // 五路核心请求并发，谁先回来谁先上屏：首屏只等最快
        // 的一路，不再五路全齐才置 loaded（原先骨架等最慢分区）。
        enum NetEaseCoreSection {
            case playlists([PlaylistSummary])
            case tracks([Track])
            case toplists([ToplistItem])
            case albums([AlbumSummary])
            case artists([ArtistSummary])
        }
        await withTaskGroup(of: NetEaseCoreSection.self) { group in
            group.addTask {
                let start = Date()
                let playlists = await self.fetchRecommendPlaylists(
                    loggedIn: loggedIn, variety: variety, rotation: rotation)
                await self.logLoadTiming("推荐歌单", since: start, count: playlists.count)
                return .playlists(playlists)
            }
            group.addTask {
                let start = Date()
                let songs = (try? await NeteaseAPI.hotSongs(limit: 30, offset: rotation * 30)) ?? []
                await self.logLoadTiming("推荐歌曲", since: start, count: songs.count)
                return .tracks(songs.map { $0.normalizedForLXPlayback() })
            }
            group.addTask {
                let start = Date()
                let charts = (try? await NeteaseAPI.toplists(bypassCache: variety)) ?? []
                await self.logLoadTiming("官方排行榜", since: start, count: charts.count)
                return .toplists(Self.orderedToplists(charts))
            }
            group.addTask {
                let start = Date()
                let albums = await self.fetchNewAlbums(variety: variety, rotation: rotation)
                await self.logLoadTiming("新碟上架", since: start, count: albums.count)
                return .albums(albums)
            }
            group.addTask {
                let start = Date()
                let artists = (try? await NeteaseAPI.topArtists()) ?? []
                await self.logLoadTiming("推荐歌手", since: start, count: artists.count)
                return .artists(variety
                    ? LXCatalogService.rotatedWindow(artists, start: rotation * 12, take: 12)
                    : Array(artists.prefix(12)))
            }
            for await section in group {
                guard generation == loadGeneration else {
                    group.cancelAll()
                    break
                }
                switch section {
                case .playlists(let playlists):
                    recommendPlaylists = playlists
                case .tracks(let tracks):
                    // Never replace a live recommendation feed with a fixed keyword
                    // search. An empty response is shown as an empty state and can be
                    // retried with pull-to-refresh.
                    recommendTracks = tracks
                    LXCatalogService.logSection(.wy, page: "推荐", section: "推荐歌曲",
                        endpoint: "/api/v6/playlist/detail(热歌榜3778678,offset=\(rotation * 30))",
                        count: recommendTracks.count)
                case .toplists(let charts):
                    toplists = charts
                    LXCatalogService.logSection(.wy, page: "推荐", section: "官方排行榜",
                        endpoint: "/api/toplist", count: toplists.count)
                case .albums(let albums):
                    newAlbums = albums
                    LXCatalogService.logSection(.wy, page: "推荐", section: "新碟上架",
                        endpoint: "/api/album/new(offset=\(variety ? (rotation * 20) % 40 : 0))",
                        count: newAlbums.count)
                case .artists(let artists):
                    topArtists = artists
                    LXCatalogService.logSection(.wy, page: "推荐", section: "推荐歌手",
                        endpoint: "/api/toplist/artist", count: topArtists.count)
                }
                markCoreReadyIfNeeded()
            }
        }
        guard generation == loadGeneration else { return }
        let coreHasContent = !recommendPlaylists.isEmpty || !recommendTracks.isEmpty
            || !newAlbums.isEmpty || !toplists.isEmpty || !topArtists.isEmpty
        if coreHasContent {
            // 首帧先出：功能卡、推荐歌单、新碟、歌手已齐，立刻上屏；
            // 排行榜预览、每日推荐封面、雷达、红心相似这几个下方
            // 分区转入后台并行补齐，到了再逐区出现，不再让整页
            // 骨架等最慢的分区串行跑完。
            saveSnapshot()
            state = .loaded
            scheduleDeferredExtras(generation: generation) { [weak self] in
                guard let self else { return }
                await self.loadNetEaseDeferredExtras(loggedIn: loggedIn, variety: variety,
                                                     rotation: rotation, generation: generation)
            }
            return
        }
        // 核心分区全空时保持原口径：等补充区也跑完再判定整页错误。
        await loadNetEaseDeferredExtras(loggedIn: loggedIn, variety: variety,
                                        rotation: rotation, generation: generation)
        guard generation == loadGeneration else { return }
        let netEaseAllEmpty = recommendPlaylists.isEmpty && recommendTracks.isEmpty
            && newAlbums.isEmpty && toplists.isEmpty && topArtists.isEmpty
        if netEaseAllEmpty, let refreshFallback, refreshFallback.hasContent {
            // 下拉刷新整轮失败：回滚刷新前内容，不顶掉页面。
            apply(refreshFallback)
            lxSectionError = "刷新失败，已保留上次内容"
            state = .loaded
            return
        }
        saveSnapshot()
        state = netEaseAllEmpty
            ? .error("网易云推荐暂时不可用，请检查网络后重试")
            : .loaded
    }

    /// 等后台补充区全部落地（没有在跑的补充区时立即返回）。
    /// 封面池等依赖补充区数据的装饰性加载用它对齐时机，
    /// 不阻塞首屏加载本身的完成。
    func awaitDeferredExtras() async {
        await deferredExtrasTask?.value
    }

    /// 首屏核心分区上屏后，后台并行补齐下方分区；全部落地后
    /// 再存一份完整快照。代次变化（切平台/刷新）时旧任务被取消，
    /// 各分区赋值前的代次守卫兜底。
    private func scheduleDeferredExtras(generation: Int,
                                        _ work: @escaping @MainActor () async -> Void) {
        deferredExtrasTask?.cancel()
        deferredExtrasTask = Task { @MainActor [weak self] in
            await work()
            guard let self, generation == self.loadGeneration else { return }
            self.saveSnapshot()
            self.prefetchHomeCovers()
            self.deferredExtrasTask = nil
        }
    }

    /// 网易模式的下方分区：排行榜预览、每日推荐封面、雷达歌单、
    /// 红心相似推荐四路并行，互不等待；各路落地即赋值上屏。
    private func loadNetEaseDeferredExtras(loggedIn: Bool, variety: Bool, rotation: Int,
                                           generation: Int) async {
        async let previews: Void = loadChartPreviews(generation: generation)
        async let daily: Void = loadDailyFirstCover(loggedIn: loggedIn, variety: variety,
                                                    generation: generation)
        async let radar: Void = loadRadarIfLoggedIn(loggedIn: loggedIn, generation: generation)
        async let liked: Void = loadLikedSimilarIfLoggedIn(loggedIn: loggedIn, rotation: rotation,
                                                           generation: generation)
        _ = await (previews, daily, radar, liked)
    }

    /// 每日推荐卡封面：登录时拉每日推荐第一首的封面。
    /// 刷新时传 afresh，让官方按新一轮口味重算。
    private func loadDailyFirstCover(loggedIn: Bool, variety: Bool, generation: Int) async {
        guard loggedIn else { return }
        guard let daily = try? await NeteaseAPI.dailyRecommendSongs(afresh: variety) else { return }
        guard generation == loadGeneration else { return }
        dailyFirstCover = daily.first?.album.picUrl
        LXCatalogService.logSection(.wy, page: "推荐", section: "每日推荐",
            endpoint: "/api/v3/discovery/recommend/songs(afresh=\(variety ? 1 : 0))",
            count: daily.count)
    }

    private func loadRadarIfLoggedIn(loggedIn: Bool, generation: Int) async {
        guard loggedIn else { return }
        await loadRadarPlaylists(generation: generation)
    }

    private func loadLikedSimilarIfLoggedIn(loggedIn: Bool, rotation: Int, generation: Int) async {
        guard loggedIn else { return }
        await loadLikedSimilarTracks(rotation: rotation, generation: generation)
    }

    /// LX 网易平台的实时推荐歌曲：官方热歌榜窗口轮换（offset 推进），
    /// 不再本地洗牌同一批前 30 首。非网易平台直接返回空。
    private func fetchWYLiveTracks(platform: LXCatalogPlatform, rotation: Int) async -> [Track] {
        guard platform == .wy else { return [] }
        return (try? await NeteaseAPI.hotSongs(limit: 30, offset: rotation * 30))?
            .map { $0.normalizedForLXPlayback() } ?? []
    }

    /// 新碟上架：刷新时用官方 offset 分页取下一批，偏移批为空
    /// （已翻过最新一页）时退回第一批，不让分区消失。
    private func fetchNewAlbums(variety: Bool, rotation: Int) async -> [AlbumSummary] {
        let offset = variety ? (rotation * 20) % 40 : 0
        let albums = (try? await NeteaseAPI.newAlbums(limit: 20, offset: offset)) ?? []
        if albums.isEmpty, offset > 0 {
            return (try? await NeteaseAPI.newAlbums(limit: 20, offset: 0)) ?? []
        }
        return albums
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
        deferredExtrasTask?.cancel()
        deferredExtrasTask = nil
        wantsVariety = true
        refreshGeneration += 1
        // 下拉刷新不清空页面：旧内容保持上屏，新数据逐区落地
        // 替换（官方换批口径不变）；整轮失败时回滚到这份快照。
        // 请求键变化（切平台后刷新）时旧内容属于旧来源，仍清空。
        let request = LoadRequest(loggedIn: loggedIn, mode: mode, platform: platform,
                                  qishuiSessionRevision: qishuiSessionRevision)
        if activeRequest == request, hasDisplayedContent {
            refreshFallback = makeSnapshot()
        } else {
            refreshFallback = nil
            activeRequest = nil
            resetContent()
            state = .idle
        }
        lastLoadedAt = nil
        await load(loggedIn: loggedIn, mode: mode, platform: platform,
                   qishuiSessionRevision: qishuiSessionRevision)
    }

    private func loadRadarPlaylists(generation: Int) async {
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
        // 后台补齐期间用户可能已切平台/刷新：旧代次的雷达不落地。
        guard generation == loadGeneration else { return }
        radarPlaylists = Self.radarPlaylistIDs.compactMap { id in
            guard let brief = briefs[id] else { return nil }
            // Names arrive as "今天从《…》听起|私人雷达" — split into title/subtitle.
            let parts = (brief.name ?? "").components(separatedBy: "|")
            let title = parts.count > 1 ? parts.last! : (brief.name ?? String(localized: "雷达歌单"))
            let subtitle = parts.count > 1 ? parts.dropLast().joined(separator: "|") : nil
            return RadarPlaylist(id: id, title: title, subtitle: subtitle, coverURL: brief.coverImgUrl)
        }
        // 雷达是固定 10 个官方全局歌单 id，但歌单内容由官方按
        // 登录账号实时生成（标题/封面每次现拉），不是本地固定内容。
        LXCatalogService.logSection(.wy, page: "推荐", section: "雷达歌单",
            endpoint: "/api/v6/playlist/detail(官方雷达歌单id)", count: radarPlaylists.count)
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
    private func loadNetEaseHomeExtras(loggedIn: Bool, variety: Bool, rotation: Int,
                                       generation: Int) async {
        // 推荐歌单与榜单并发、逐区落地，不再等歌单回来才赋榜单。
        enum ExtrasSection {
            case playlists([PlaylistSummary])
            case toplists([ToplistItem])
        }
        await withTaskGroup(of: ExtrasSection.self) { group in
            group.addTask {
                let start = Date()
                let playlists = await self.fetchRecommendPlaylists(
                    loggedIn: loggedIn, variety: variety, rotation: rotation)
                await self.logLoadTiming("推荐歌单", since: start, count: playlists.count)
                return .playlists(playlists)
            }
            group.addTask {
                let start = Date()
                let charts = (try? await NeteaseAPI.toplists(bypassCache: variety)) ?? []
                await self.logLoadTiming("官方排行榜", since: start, count: charts.count)
                return .toplists(Self.orderedToplists(charts))
            }
            for await section in group {
                guard generation == loadGeneration else {
                    group.cancelAll()
                    break
                }
                switch section {
                case .playlists(let playlists):
                    recommendPlaylists = playlists
                case .toplists(let charts):
                    toplists = charts
                    LXCatalogService.logSection(.wy, page: "推荐", section: "官方排行榜",
                        endpoint: "/api/toplist", count: toplists.count)
                }
                markCoreReadyIfNeeded()
            }
        }
        guard generation == loadGeneration else { return }
        // 排行榜预览、雷达、红心相似互不依赖，并行补齐；
        // 各路落地即赋值上屏，不再串行排队。
        async let previews: Void = loadChartPreviews(generation: generation)
        async let radar: Void = loadRadarIfLoggedIn(loggedIn: loggedIn, generation: generation)
        async let liked: Void = loadLikedSimilarIfLoggedIn(loggedIn: loggedIn, rotation: rotation,
                                                           generation: generation)
        _ = await (previews, radar, liked)
    }

    /// 非网易 LX 平台的网易式分区数据：官方排行榜前 3 首预览、
    /// 最新歌单（雷达等价位）、红心相似推荐、新碟上架（QQ）、
    /// 新歌速递（新歌榜）、推荐歌手。单分区失败只降级该分区并
    /// 在页面顶部提示，不拖垮整页；刷新时按代次推进各分区
    /// 官方分页/窗口，连续刷新尽量不重复。
    private func loadLXHomeExtras(platform: LXCatalogPlatform, variety: Bool, rotation: Int,
                                  generation: Int) async {
        // 四个下方分区互不依赖，并行补齐：排行榜预览/新歌速递、
        // 最新歌单、新碟+推荐歌手、红心相似。各路落地即赋值上屏，
        // 不再串行排队等前一路跑完。
        async let chartFailures = loadLXChartExtras(platform: platform, rotation: rotation,
                                                    generation: generation)
        async let hotFailures = loadLXHotPlaylists(platform: platform, rotation: rotation,
                                                   generation: generation)
        async let albumsArtists: Void = loadLXAlbumsAndArtists(platform: platform,
                                                               rotation: rotation,
                                                               generation: generation)
        async let likedSimilar: Void = loadLXLikedSimilar(platform: platform, rotation: rotation,
                                                          generation: generation)
        let failures = await chartFailures + hotFailures
        _ = await (albumsArtists, likedSimilar)
        guard generation == loadGeneration else { return }

        lxSectionError = failures > 0 ? "部分推荐内容加载失败，下拉可重试" : nil
    }

    /// 官方排行榜预览 + 新歌速递：取前 5 个官方榜，并确保
    /// 「新歌」榜在拉取集合里（新歌速递靠它供数，榜单排序
    /// 不保证它在前 6）。预览取前 3 首；新歌速递刷新时在
    /// 新歌榜内窗口轮换，避免永远是榜首那 8 首。
    /// 返回失败计数（0/1），供整页分区失败提示汇总。
    private func loadLXChartExtras(platform: LXCatalogPlatform, rotation: Int,
                                   generation: Int) async -> Int {
        var charts = Array(lxToplists.prefix(5))
        if let newSongChart = lxToplists.first(where: { $0.name.contains("新歌") }),
           !charts.contains(where: { $0.id == newSongChart.id }) {
            charts.append(newSongChart)
        }
        guard !charts.isEmpty else {
            lxChartPreviews = [:]
            lxNewSongs = []
            lxNewSongsFromChart = false
            return 0
        }
        let fetched = await withTaskGroup(of: (String, [Track]).self) { group in
            for chart in charts {
                group.addTask {
                    let bareID = chart.id.hasPrefix("top:") ? String(chart.id.dropFirst(4)) : chart.id
                    let detail = try? await LXCatalogService.toplistDetail(source: platform, id: bareID)
                    return (chart.id, detail?.tracks ?? [])
                }
            }
            var byID: [String: [Track]] = [:]
            for await (id, tracks) in group where !tracks.isEmpty {
                byID[id] = tracks
            }
            return byID
        }
        guard generation == loadGeneration else { return 0 }
        lxChartPreviews = fetched.mapValues { Array($0.prefix(3)) }
        LXCatalogService.logSection(platform, page: "推荐", section: "排行榜预览",
            endpoint: platform == .tx
                ? "musicToplist.ToplistInfoServer/GetDetail"
                : platform == .kg ? "mobilecdnbj.kugou.com/api/v3/rank/song" : "/luna/pc/charts/{id}",
            count: fetched.values.reduce(0) { $0 + min($1.count, 3) })
        if let newSongChart = charts.first(where: { $0.name.contains("新歌") }),
           let tracks = fetched[newSongChart.id], !tracks.isEmpty {
            lxNewSongs = LXCatalogService.rotatedWindow(
                tracks, start: rotation * 8, take: 8)
            lxNewSongsFromChart = true
            LXCatalogService.logSection(platform, page: "推荐", section: "新歌速递",
                endpoint: "官方新歌榜(\(newSongChart.name))", count: lxNewSongs.count)
        } else {
            lxNewSongs = []
            lxNewSongsFromChart = false
        }
        return fetched.isEmpty ? 1 : 0
    }

    /// 最新歌单（雷达等价位）：刷新时按代次推进官方分页
    /// （1→5 轮换），不再只在第 1/2 页之间来回。
    /// 返回失败计数（0/1），供整页分区失败提示汇总。
    private func loadLXHotPlaylists(platform: LXCatalogPlatform, rotation: Int,
                                    generation: Int) async -> Int {
        let hotPage = 1 + (rotation % 5)
        var failures = 0
        var playlists: [LXPlaylistSummary] = []
        do {
            playlists = try await LXCatalogService.sortedSonglists(
                platform: platform, category: "最新", page: hotPage, limit: 12)
        } catch {
            failures = 1
        }
        guard generation == loadGeneration else { return 0 }
        lxHotPlaylists = playlists
        LXCatalogService.logSection(platform, page: "推荐", section: "最新歌单",
            endpoint: platform == .tx
                ? "playlist.PlayListPlazaServer/get_playlist_by_tag(order=2,page=\(hotPage))"
                : platform == .kg ? "yueku/v9/special/getSpecial(t=7,p=\(hotPage))"
                : "/luna/pc/search/playlist(最新,page=\(hotPage))",
            count: lxHotPlaylists.count)
        return failures
    }

    /// 新碟上架（QQ 官方新碟接口，sin 轮换）与推荐歌手
    /// （官方歌手列表，sin/窗口轮换）并行拉。
    private func loadLXAlbumsAndArtists(platform: LXCatalogPlatform, rotation: Int,
                                        generation: Int) async {
        async let albumsTask = LXCatalogService.newAlbums(
            platform: platform, limit: 12, generation: rotation)
        async let artistsTask = LXCatalogService.hotArtists(
            platform: platform, limit: 12, generation: rotation)
        let albums = await albumsTask
        var artists = await artistsTask
        guard generation == loadGeneration else { return }
        lxNewAlbums = albums
        if artists.isEmpty {
            // 无官方歌手列表接口的平台（汽水）：从本轮
            // 官方推荐歌曲的歌手派生，数据仍是该平台真实目录。
            artists = Self.derivedArtists(from: recommendTracks, platform: platform)
            LXCatalogService.logSection(platform, page: "推荐", section: "推荐歌手",
                endpoint: "无官方接口,派生自官方推荐歌曲歌手", count: artists.count)
        }
        lxHotArtists = artists
    }

    /// 红心相似推荐：本地红心歌曲（该平台）的歌手种子搜索汇总，
    /// 刷新时轮换种子与搜索页码（见 LXCatalogService）。
    private func loadLXLikedSimilar(platform: LXCatalogPlatform, rotation: Int,
                                    generation: Int) async {
        let seeds = FavoritesStore.shared.tracks.filter { ($0.source ?? "") == platform.rawValue }
        let tracks = seeds.isEmpty
            ? []
            : await LXCatalogService.likedSimilarTracks(
                platform: platform, seeds: seeds, generation: rotation)
        guard generation == loadGeneration else { return }
        lxLikedSimilarTracks = tracks
    }

    private static func derivedArtists(from tracks: [Track], platform: LXCatalogPlatform) -> [LXCatalogService.LXArtistSummary] {
        var seen: Set<String> = []
        var result: [LXCatalogService.LXArtistSummary] = []
        for track in tracks {
            for artist in track.artists where !artist.name.isEmpty {
                guard seen.insert(artist.name).inserted else { continue }
                result.append(LXCatalogService.LXArtistSummary(
                    id: platform == .sd && artist.id > 0 ? String(artist.id) : "name:\(artist.name)",
                    name: artist.name,
                    avatarURL: artist.picUrl ?? track.album.picUrl,
                    source: platform))
                if result.count >= 12 { return result }
            }
        }
        return result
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
        LXCatalogService.logSection(.wy, page: "推荐", section: "排行榜预览",
            endpoint: "/api/v6/playlist/detail(官方四榜前3首)",
            count: previews.values.reduce(0) { $0 + $1.count })
    }

    /// 「根据你喜爱的歌曲为你推荐」：取几首红心歌曲走官方相似
    /// 歌曲接口，汇总去重、剔除已红心的，封顶 12 首。刷新时
    /// 轮换种子窗口与 simiSong 的 offset，避免永远同一批种子
    /// 给出同一批结果。没有红心歌曲时保持空，分区不出现。
    private func loadLikedSimilarTracks(rotation: Int, generation: Int) async {
        let liked = AccountStore.shared.likedTrackIDs
        guard !liked.isEmpty else {
            likedSimilarTracks = []
            return
        }
        let likedList = Array(liked)
        let seeds = LXCatalogService.rotatedWindow(likedList, start: rotation * 3, take: 6)
        let offset = (rotation % 3) * 5
        let batches = await withTaskGroup(of: [Track].self) { group in
            for seed in seeds {
                group.addTask {
                    (try? await NeteaseAPI.similarSongs(id: seed, limit: 10, offset: offset)) ?? []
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
        LXCatalogService.logSection(.wy, page: "推荐", section: "根据喜爱推荐",
            endpoint: "/api/v1/discovery/simiSong(offset=\(offset))", count: merged.count)
    }

    /// 推荐歌单：登录时官方每日推荐歌单（recommend/resource，
    /// 按天更新）打头 + 官方推荐歌单池（personalized）；刷新时
    /// personalized 取 100 张大池子绕缓存并按代次窗口轮换，
    /// 不再每次都是同一批前 30 张。
    private func fetchRecommendPlaylists(loggedIn: Bool, variety: Bool, rotation: Int) async -> [PlaylistSummary] {
        let poolLimit = variety ? 100 : 30
        if loggedIn {
            async let recommend = try? NeteaseAPI.recommendResource()
            async let personalized = try? NeteaseAPI.personalizedPlaylists(
                limit: poolLimit, bypassCache: variety)
            let head = await recommend ?? []
            let pool = await personalized ?? []
            let tail = variety
                ? LXCatalogService.rotatedWindow(pool, start: rotation * 12, take: 30)
                : pool
            var seen = Set<Int>()
            let merged = (head + tail).filter { seen.insert($0.id).inserted }
            LXCatalogService.logSection(.wy, page: "推荐", section: "推荐歌单",
                endpoint: "/api/v1/discovery/recommend/resource+/api/personalized/playlist",
                count: merged.count)
            return merged
        }
        let pool = (try? await NeteaseAPI.personalizedPlaylists(
            limit: poolLimit, bypassCache: variety)) ?? []
        let result = variety
            ? LXCatalogService.rotatedWindow(pool, start: rotation * 12, take: 30)
            : pool
        LXCatalogService.logSection(.wy, page: "推荐", section: "推荐歌单",
            endpoint: "/api/personalized/playlist", count: result.count)
        return result
    }
}

struct HomeView: View {
    @EnvironmentObject private var account: AccountStore
    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var settings: SettingsManager
    @StateObject private var model = HomeViewModel.shared
#if os(iOS)
    @ObservedObject private var remoteControl = RemoteControlStore.shared
    @AppStorage("moumusic.announcement.lastShown") private var lastShownAnnouncement = ""
    /// The announcement the user closed with the X; a changed announcement text shows the card again.
    @AppStorage("moumusic.announcement.dismissed") private var dismissedAnnouncement = ""
    @State private var showAnnouncementPopup = false
#endif
    @State private var roamCovers: [URL] = []
    @State private var heartbeatCovers: [URL] = []
    @State private var lxChartCovers: [String: [URL]] = [:]
    /// 官方榜全量歌曲缓存（点行播放时拉一次，之后直接用）。
    @State private var chartFullTracks: [Int: [Track]] = [:]
    /// LX 官方榜全量歌曲缓存（键为榜单 LX id）。
    @State private var lxChartFullTracks: [String: [Track]] = [:]
    @State private var coverToken = UUID()
    /// 上次功能卡封面加载的输入签名：切 tab 回来输入没变时
    /// 不再重复拉 FM/红心封面请求。
    @State private var lastCoverSignature = ""

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    communityAnnouncement

                    standardHomeBody
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                // Blank space below short content belongs to the
                // scroll content too, so dragging there still scrolls
                // and pulls to refresh.
                .frame(minHeight: proxy.size.height, alignment: .top)
                .contentShape(Rectangle())
            }
            .scrollBounceBehavior(.always)
            // 自绘大标题头：标题贴状态栏下方（原顶栏按钮行位），
            // 滚动折叠为居中小标题栏；顶栏不再放切换平台与
            // 头像入口（平台切换保留在搜索页与「我的」页）。
            .tabRootHeader(title: "推荐")
        }
        .task(id: homeTaskID) {
            await loadCurrentHome()
        }
        .onAppear {
            // 首帧先出：先标记首屏首帧（打点推迟到下一轮 runloop，
            // 确保帧已上屏），网络刷新在 loadCurrentHome 里等首帧
            // 之后才启动，不与首帧渲染抢主线程。加载触发统一走
            // .task(id: homeTaskID)（出现与键变化都会跑），
            // 不再在 onAppear 里重复触发一轮。
            StartupTiming.markFirstFrame()
        }
        .refreshable {
            await loadCurrentHome(force: true)
        }
        #if os(iOS)
        .task {
            await StartupTiming.waitForFirstFrame()
            await RemoteControlStore.shared.refreshIfNeeded()
        }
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
            // 冷启动/切回首页时先等首帧上屏再发网络请求：
            // 首帧只渲染骨架与缓存数据，刷新在帧后异步进行。
            // 下拉刷新（force）是用户主动触发，不延后。
            await StartupTiming.waitForFirstFrame()
            await model.load(loggedIn: account.isLoggedIn,
                             mode: settings.homeRecommendationMode,
                             platform: settings.homeRecommendationPlatform,
                             qishuiSessionRevision: 0)
        }
        // 功能卡轮播封面是装饰性数据：后台补齐即可，不阻塞
        // 本轮加载完成（下拉刷新转圈等它没有意义，卡片先以
        // 渐变占位渲染，封面到了再填）。
        Task { await loadRotatingCovers() }
    }

    /// Live song art for LX 漫游, 心动模式 and the official charts. Does not start playback.
    private func loadRotatingCovers() async {
        // 输入没变且封面已在手时跳过：切 tab 回来不重复拉
        // FM/红心封面请求（封面本身走图片缓存、零网络）。
        let signature = "\(settings.homeRecommendationMode.rawValue)-\(model.activePlatform.rawValue)-\(model.recommendTracks.first?.id ?? 0)-\(model.lxToplists.count)-\(account.likedTrackIDs.count)-\(model.recommendPlaylists.first?.id ?? 0)"
        if signature == lastCoverSignature,
           !roamCovers.isEmpty || !heartbeatCovers.isEmpty || !lxChartCovers.isEmpty {
            return
        }
        lastCoverSignature = signature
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
            // 漫游卡用 LX 推荐流的封面。心动模式封面：网易平台仍是
            // 网易云红心歌曲；其余平台用本地红心歌曲 + 红心相似推荐
            // 的封面。封面不能跟着清空，否则「进软件后这两张卡一直
            // 没有图，切平台回来才恢复」。
            var likedTracks: [Track] = []
            if model.activePlatform == .wy {
                let likedIDs = Array(account.likedTrackIDs.prefix(8))
                if !likedIDs.isEmpty {
                    likedTracks = (try? await NeteaseAPI.songDetails(ids: likedIDs))?.songs ?? []
                }
            } else {
                // 心动封面池含补充区的红心相似推荐：等补充区落地
                // 再取池，保持与全量加载完成时一致的封面构成。
                await model.awaitDeferredExtras()
                guard coverToken == token else { return }
                let seeds = FavoritesStore.shared.tracks.filter {
                    ($0.source ?? "") == model.activePlatform.rawValue
                }
                likedTracks = seeds + model.lxLikedSimilarTracks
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
            } else {
                lxFeatureCards
            }

            #if os(iOS)
            // QQ 音乐 home has no 我的歌单 shelf; account playlists live on the account page.
            // 汽水的推荐页也不放「我的歌单」，收藏歌单统一收在「我的 → 汽水收藏」。
            if model.activePlatform != .tx, model.activePlatform != .sd {
                PlatformAccountPlaylists(platform: model.activePlatform)
            }
            #endif

            // 网易平台与网易模式共用同一套新分区；其余平台按同一
            // 分区结构与版式重做（官方排行榜分页 / 推荐歌单 /
            // 最新歌单 / 红心相似推荐 / 新碟或新歌速递 / 推荐歌手），
            // 数据换各平台官方接口。
            if model.activePlatform == .wy {
                netEaseHomeSections
            } else {
                lxHomeSections
            }
            PlayerClearanceSpacer()
        }
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - LX 平台推荐页（网易式分区）

    @ViewBuilder
    private var lxHomeSections: some View {
        if let sectionError = model.lxSectionError {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle")
                Text(sectionError)
                    .font(.footnote)
                Spacer(minLength: 0)
            }
            .foregroundStyle(.secondary)
            .padding(12)
            .mouMaterialBackground(.thinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .padding(.horizontal, Theme.Layout.contentInset)
        }

        if !model.lxOfficialCharts.isEmpty {
            lxOfficialChartsSection
        } else if !model.lxToplists.isEmpty {
            // 预览没拉到时退回卡片式榜单架，不让榜单区消失。
            Shelf(title: "官方排行榜", rowHeight: 208) {
                ForEach(model.lxToplists) { chart in
                    lxPlaylistCard(chart)
                }
            }
        }

        if !model.lxRecommendPlaylists.isEmpty {
            Shelf(title: "推荐歌单", rowHeight: 208) {
                ForEach(model.lxRecommendPlaylists.prefix(12)) { playlist in
                    lxPlaylistCard(playlist)
                }
            }
        }

        if !model.lxHotPlaylists.isEmpty {
            Shelf(title: lxHotPlaylistsTitle, rowHeight: Theme.Layout.coverShelfHeight) {
                ForEach(model.lxHotPlaylists.prefix(12)) { playlist in
                    lxPlaylistCard(playlist)
                }
            }
        }

        if model.activePlatform == .sd {
            // 汽水的场景入口改成「点一下随机播放」的卡片，不再依赖歌单封面。
            // id 绑刷新代次：下拉刷新时重建该分区、重拉官方场景流，
            // 不让它停留在首次加载的数据上。
            QishuiSceneRadio()
                .id(model.refreshGeneration)
                .padding(.top, 22)
        }

        if !model.lxLikedSimilarTracks.isEmpty {
            lxLikedSimilarSection
        }

        if model.lxNewSongsFromChart, !model.lxNewSongs.isEmpty {
            lxNewSongsSection
        }

        if !model.recommendTracks.isEmpty {
            HStack(alignment: .center, spacing: 8) {
                SectionHeader(title: model.activePlatform == .sd ? "汽水推荐歌曲" : "推荐歌曲")
                #if os(iOS)
                TrackBatchDownloadButton(tracks: model.recommendTracks)
                #endif
            }
            .padding(.horizontal, Theme.Layout.contentInset)
            .padding(.top, 16)
            TrackListView(tracks: model.recommendTracks, showsSummary: false, showsBatchDownload: false)
                .padding(.horizontal, Theme.Layout.contentInset - 10)
        }

        if !model.lxNewAlbums.isEmpty {
            Shelf(title: "新碟上架", rowHeight: Theme.Layout.coverShelfHeight) {
                ForEach(model.lxNewAlbums) { album in
                    let destination = Destination.lxAlbum(
                        source: album.source, id: album.id, name: album.name,
                        artistName: album.artistName, coverURL: album.coverURL)
                    NavigationLink(value: destination) {
                        CoverCardBody(
                            coverURL: album.coverURL?.resizedImageURL(384),
                            title: album.name,
                            subtitle: album.artistName,
                            zoomSourceID: destination.zoomSourceID
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }

        if !model.lxHotArtists.isEmpty {
            Shelf(title: "推荐歌手", rowHeight: Theme.Layout.artistShelfHeight) {
                ForEach(model.lxHotArtists) { artist in
                    let destination = Destination.lxArtist(
                        source: artist.source, name: artist.name,
                        avatarURL: artist.avatarURL,
                        artistID: artist.id.isEmpty || artist.id.hasPrefix("name:") ? nil : artist.id)
                    NavigationLink(value: destination) {
                        VStack(spacing: 10) {
                            CachedAsyncImage(url: artist.avatarURL?.resizedImageURL(256))
                                .frame(width: 128, height: 128)
                                .clipShape(Circle())
                                .overlay(Circle().strokeBorder(.primary.opacity(0.08), lineWidth: 0.5))
                                .libraryZoomSource(destination.zoomSourceID)
                            Text(artist.name)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                        }
                        .frame(width: 140)
                    }
                    .buttonStyle(.plain)
                }
            }
        }

        // 汽水没有歌单广场：华语精选走官方搜索（刷新轮换
        // cursor），新歌速递走官方新歌榜，不再用搜「新歌」
        // 冒充新歌速递。两分区都绑刷新代次，下拉真重拉。
        if model.activePlatform == .sd {
            QishuiDiscoverySection(keyword: "华语", title: "华语精选",
                                   refreshToken: model.refreshGeneration)
            QishuiDiscoverySection(keyword: "新歌", title: "新歌速递",
                                   refreshToken: model.refreshGeneration,
                                   chartName: "新歌")
        }

        if model.lxOfficialCharts.isEmpty, model.lxToplists.isEmpty,
           model.lxRecommendPlaylists.isEmpty, model.lxHotPlaylists.isEmpty,
           model.recommendTracks.isEmpty, model.lxNewAlbums.isEmpty,
           model.lxHotArtists.isEmpty, model.lxLikedSimilarTracks.isEmpty {
            EmptyStateView(icon: "music.note.list", title: "暂无推荐内容，下拉刷新")
                .frame(minHeight: 300)
        }
    }

    private var lxHotPlaylistsTitle: LocalizedStringKey {
        switch model.activePlatform {
        case .sd: return "更多歌单"
        default: return "最新歌单"
        }
    }

    /// LX 官方排行榜：与网易版同一分页版式，每页榜名 + 前 3 首。
    private var lxOfficialChartsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionHeader(title: "官方排行榜")
                .padding(.horizontal, Theme.Layout.contentInset)
            GeometryReader { geo in
                let pageWidth = max(geo.size.width - Theme.Layout.contentInset * 2 - 28, 240)
                lxChartPager(pageWidth: pageWidth)
            }
            .frame(height: Self.chartPageHeight)
        }
        .padding(.top, 16)
    }

    @ViewBuilder
    private func lxChartPager(pageWidth: CGFloat) -> some View {
        let pages = LazyHStack(alignment: .top, spacing: 12) {
            ForEach(model.lxOfficialCharts) { chart in
                lxChartPage(chart, width: pageWidth)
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

    private func lxChartPage(_ chart: LXPlaylistSummary, width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            NavigationLink(value: Destination.lxPlaylist(source: chart.source, id: chart.id)) {
                HStack(spacing: 10) {
                    Text(chart.name)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.tertiary)
                    Spacer(minLength: 0)
                    if let frequency = chart.description, !frequency.isEmpty {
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

            ForEach(Array((model.lxChartPreviews[chart.id] ?? []).prefix(3).enumerated()),
                    id: \.element.playbackKey) { index, track in
                rankedTrackRow(track: track, rank: index + 1) {
                    playLXChartTrack(chart: chart, track: track)
                }
                if index < 2 {
                    Divider().padding(.leading, 82)
                }
            }
        }
        .frame(width: width, height: Self.chartPageHeight, alignment: .topLeading)
    }

    /// 点 LX 榜单行：拉全榜后从所点歌曲开始播，失败退回预览队列。
    private func playLXChartTrack(chart: LXPlaylistSummary, track: Track) {
        Task {
            var tracks = lxChartFullTracks[chart.id] ?? []
            if tracks.isEmpty {
                let bareID = chart.id.hasPrefix("top:") ? String(chart.id.dropFirst(4)) : chart.id
                if let detail = try? await LXCatalogService.toplistDetail(source: chart.source, id: bareID) {
                    tracks = detail.tracks
                }
                if !tracks.isEmpty {
                    lxChartFullTracks[chart.id] = tracks
                }
            }
            if tracks.isEmpty {
                tracks = model.lxChartPreviews[chart.id] ?? []
            }
            guard !tracks.isEmpty else { return }
            player.play(tracks: tracks, source: .none, startAt: track, context: nil)
        }
    }

    /// LX「根据你喜爱的歌曲为你推荐」：本地红心歌手的同歌手歌曲。
    private var lxLikedSimilarSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            SectionHeader(title: "根据你喜爱的歌曲为你推荐")
                .padding(.horizontal, Theme.Layout.contentInset)
            VStack(spacing: 0) {
                ForEach(Array(model.lxLikedSimilarTracks.prefix(8).enumerated()),
                        id: \.element.playbackKey) { index, track in
                    likedSimilarRow(track, queue: model.lxLikedSimilarTracks)
                    if index < min(model.lxLikedSimilarTracks.count, 8) - 1 {
                        Divider().padding(.leading, 72)
                    }
                }
            }
            .padding(.horizontal, Theme.Layout.contentInset)
        }
        .padding(.top, 16)
    }

    /// LX 新歌速递：官方新歌榜前 8 首。
    private var lxNewSongsSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            SectionHeader(title: "新歌速递")
                .padding(.horizontal, Theme.Layout.contentInset)
            VStack(spacing: 0) {
                ForEach(Array(model.lxNewSongs.prefix(8).enumerated()),
                        id: \.element.playbackKey) { index, track in
                    rankedTrackRow(track: track, rank: index + 1) {
                        player.play(tracks: model.lxNewSongs, source: .none,
                                    startAt: track, context: nil)
                    }
                    if index < min(model.lxNewSongs.count, 8) - 1 {
                        Divider().padding(.leading, 82)
                    }
                }
            }
            .padding(.horizontal, Theme.Layout.contentInset)
        }
        .padding(.top, 16)
    }

    /// LX 平台的功能卡：每日推荐（播该平台官方推荐歌曲队列）、
    /// LX 漫游、心动模式（本地红心 + 同歌手相似推荐）。
    private var lxFeatureCards: some View {
        GeometryReader { geo in
            let gap: CGFloat = 10
            let dailyWidth = max((geo.size.width - gap) * 0.56, 168)
            let sideWidth = max(geo.size.width - dailyWidth - gap, 118)
            HStack(alignment: .top, spacing: gap) {
                Button {
                    if model.recommendTracks.isEmpty {
                        FeedbackCenter.shared.show(String(localized: "暂无推荐歌曲"), kind: .failure)
                    } else {
                        player.play(tracks: model.recommendTracks, source: .none, context: nil)
                    }
                } label: {
                    FeatureCard(
                        title: "每日推荐",
                        subtitle: "\(model.activePlatform.displayName)官方推荐",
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
                        startLXHeartbeatMode()
                    } label: {
                        FeatureCard(
                            title: "心动模式",
                            subtitle: model.lxLikedSimilarTracks.isEmpty ? "先红心几首歌吧" : "你的红心歌曲和相似推荐",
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

    private func startLXHeartbeatMode() {
        let seeds = FavoritesStore.shared.tracks.filter {
            ($0.source ?? "") == model.activePlatform.rawValue
        }
        let queue = (seeds + model.lxLikedSimilarTracks).shuffled()
        guard !queue.isEmpty else {
            FeedbackCenter.shared.show(String(localized: "先收藏一些喜欢的歌曲吧"), kind: .info)
            return
        }
        player.play(tracks: queue, source: .none, context: .heartbeat)
        FeedbackCenter.shared.show(String(localized: "已开启心动模式"), kind: .success)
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
                        HStack(spacing: 5) {
                            PlatformGlyph(platform: platform, size: 16)
                            // 选中态不用对勾：胶囊变强调色 +
                            // 文字加粗区分（图标随前景色变白）。
                            Text(platform.displayName)
                                .font(.system(size: 13, weight: isHomePlatform(platform) ? .bold : .medium))
                        }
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

    private func isHomePlatform(_ platform: LXCatalogPlatform) -> Bool {
        if platform == .wy { return settings.homeRecommendationMode == .netease }
        return settings.homeRecommendationMode == .lx
            && settings.homeRecommendationPlatform == platform
    }

    private func selectHomePlatform(_ platform: LXCatalogPlatform) {
        // Set the mode first: .task(id:) reads both, and a half-updated pair would
        // start a load for the wrong source.
        settings.homeRecommendationMode = platform == .wy ? .netease : .lx
        settings.homeRecommendationPlatform = platform
    }

    private func lxPlaylistCard(_ playlist: LXPlaylistSummary) -> some View {
        let destination = Destination.lxPlaylist(source: playlist.source, id: playlist.id)
        return NavigationLink(value: destination) {
            CoverCardBody(
                coverURL: playlist.coverURL?.resizedImageURL(384),
                title: playlist.name,
                subtitle: playlist.author ?? "",
                playCount: playlist.playCount,
                covers: lxChartCovers[playlist.id] ?? [],
                zoomSourceID: destination.zoomSourceID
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
                            subtitle: radar.subtitle,
                            zoomSourceID: Destination.playlist(radar.id).zoomSourceID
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
        rankedTrackRow(track: track, rank: rank) {
            playChartTrack(chartID: chart.id, chartName: chart.name, track: track)
        }
    }

    /// 带名次的歌曲行（网易官方榜 / LX 官方榜 / 新歌速递共用版式）。
    private func rankedTrackRow(track: Track, rank: Int, action: @escaping () -> Void) -> some View {
        Button {
            action()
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
                    likedSimilarRow(track, queue: model.likedSimilarTracks)
                    if index < min(model.likedSimilarTracks.count, 8) - 1 {
                        Divider().padding(.leading, 72)
                    }
                }
            }
            .padding(.horizontal, Theme.Layout.contentInset)
        }
        .padding(.top, 16)
    }

    private func likedSimilarRow(_ track: Track, queue: [Track]) -> some View {
        Button {
            player.play(tracks: queue, source: .none, startAt: track,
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
                    .libraryZoomSource(Destination.daily.zoomSourceID)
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
            FeedbackCenter.shared.show(String(localized: "登录网易云后即可使用心动模式"), kind: .failure)
            return
        }
        Task {
            // 启动时账号资料可能还没同步完（likedSongsPlaylist / 红心歌单为空），
            // 这里补拉一次，避免「刚进软件点心动模式没反应，切平台回来才好」。
            if account.likedSongsPlaylist == nil || account.likedTrackIDs.isEmpty {
                await account.refreshLibrary()
            }
            guard let likedList = account.likedSongsPlaylist else {
                FeedbackCenter.shared.show(String(localized: "心动模式暂时不可用，请稍后重试"), kind: .failure)
                return
            }
            guard let seed = account.likedTrackIDs.randomElement() else {
                FeedbackCenter.shared.show(String(localized: "先收藏一些喜欢的歌曲吧"), kind: .info)
                return
            }
            do {
                let tracks = try await NeteaseAPI.intelligenceList(songID: seed, playlistID: likedList.id)
                guard !tracks.isEmpty else {
                    FeedbackCenter.shared.show(String(localized: "心动模式暂时不可用"), kind: .failure)
                    return
                }
                player.play(tracks: tracks, source: .playlist(likedList.id),
                            context: .heartbeat)
                FeedbackCenter.shared.show(String(localized: "已开启心动模式"), kind: .success)
            } catch {
                FeedbackCenter.shared.show(error.localizedDescription, kind: .failure)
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
                playCount: playlist.playCount,
                zoomSourceID: Destination.playlist(playlist.id).zoomSourceID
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
                subtitle: album.artistName,
                zoomSourceID: Destination.album(album.id).zoomSourceID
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
                    .libraryZoomSource(Destination.artist(artist.id).zoomSourceID)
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
    /// 按钮本体占位边长（工具栏 44pt 高度内）；图标裸显示，
    /// 不自绘圆底/描边圈，系统玻璃形态由工具栏项负责。
    var size: CGFloat = 42

    var body: some View {
        // 按钮本体显示当前平台的线条图标，切平台后随之更新；
        // .primary 渲染，深色下白、浅色下黑，随 App 内
        // 手动深浅切换同步变化。
        PlatformGlyph(platform: platform, size: size * 0.62)
            .foregroundStyle(.primary)
            .frame(width: size, height: size)
            .contentShape(Rectangle())
            .fixedSize()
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
    /// zoom 转场源 ID：登记在封面图上（形变只动封面、不带
    /// 标题文字）；nil 时不登记。声明在 onPlay 之前，调用处
    /// 可同时传 zoomSourceID 与尾随 onPlay 闭包。
    var zoomSourceID: String? = nil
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
            .libraryZoomSource(zoomSourceID)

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
    @Environment(\.scenePhase) private var scenePhase
    @State private var index = 0

    var body: some View {
        CachedAsyncImage(url: urls.indices.contains(index) ? urls[index] : urls.first)
            .id(index)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            // scenePhase 进 task id：进后台直接取消轮换任务
            // （.task 不随后台取消，此前后台仍每 4 秒切图），
            // 回前台重启。
            .task(id: urls.map(\.absoluteString).joined(separator: "|") + "|\(scenePhase == .active)") {
                index = 0
                guard urls.count > 1, scenePhase == .active else { return }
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

/// 汽水推荐页的风格分区：华语精选走官方搜索（刷新时轮换
/// cursor 取下一批），新歌速递走官方新歌榜（chartName 非空
/// 时）。task 绑 refreshToken：下拉刷新真重拉官方接口，
/// 不再因「已有数据」短路而永远停在首屏那批。
struct QishuiDiscoverySection: View {
    let keyword: String
    let title: String
    var refreshToken: Int = 0
    var chartName: String?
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
        .task(id: "\(keyword)-\(refreshToken)") {
            let loaded = await loadTracks()
            // 新数据落地才替换；刷新失败保留旧内容，不闪空。
            if !loaded.isEmpty { tracks = loaded }
        }
    }

    private func loadTracks() async -> [Track] {
        if let chartName {
            let charts = await QishuiCatalogService.charts(bypassCache: refreshToken > 0)
            if let chart = charts.first(where: { $0.name.contains(chartName) }),
               let detail = try? await QishuiCatalogService.chartTracks(id: chart.id, limit: 20) {
                LXCatalogService.logSection(.sd, page: "推荐", section: title,
                    endpoint: "/luna/pc/charts/\(chart.id)(\(chart.name))", count: detail.tracks.count)
                return detail.tracks
            }
        }
        let offset = (refreshToken % 4) * 20
        let searched = (try? await QishuiCatalogService.search(
            keyword, limit: 20, offset: offset)) ?? []
        LXCatalogService.logSection(.sd, page: "推荐", section: title,
            endpoint: "/luna/pc/search/track(q=\(keyword),cursor=\(offset))", count: searched.count)
        return searched
    }
}
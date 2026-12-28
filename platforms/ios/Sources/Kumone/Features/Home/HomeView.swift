import Observation
import SwiftUI

@MainActor
@Observable
final class HomeViewModel {
    /// Shared so the loaded page survives sidebar switches (no skeleton flash).
    static let shared = HomeViewModel(preferredPlatform: .wy)
    static let txShared = HomeViewModel(preferredPlatform: .tx)

    static func forPlatform(_ platform: LXCatalogPlatform) -> HomeViewModel {
        platform == .tx ? txShared : shared
    }

    enum State: Equatable {
        case idle, loading, loaded
        case error(String)
        /// 阶段4：当前平台无启用插件的整页空态，
        /// 与网络错误分开（不排静默重试、不显快照）。
        case pluginUnavailable
    }

    /// 私人雷达族列表经 LXCatalogService.radarPlaylists
    /// 入口取得（阶段4插件单路：插件 radarPlaylists
    /// 直供，无插件回空、雷达分区不出现）；
    /// 页面只消费列表，不再持有 id 表。

    /// 官方排行榜分页区展示的官方榜（按展示顺序）：热歌、新歌、飙升、原创。
    static let officialChartIDs = [3_778_678, 3_779_629, 19_723_756, 2_884_035]

    struct RadarPlaylist: Identifiable, Hashable {
        let id: Int
        let title: String
        let subtitle: String?
        let coverURL: String?
    }

    struct StarMixCardData {
        var radio: LXCatalogService.LXRadioSummary
        var tracks: [Track]
        var mixPlaylistID: String? = nil
        var mixName: String? = nil
    }

    struct ListeningCardData {
        var chartID: String
        var chartName: String
        var tracks: [Track]
    }

    var state: State = .idle
    var roamCovers: [URL] = []
    var heartbeatCovers: [URL] = []
    var qqHeartbeatPreviewTrack: Track?
    var similarArtistCard: LXCatalogService.LXSimilarArtistCardData?
    var similarArtistSettled = false
    var starMixCard: StarMixCardData?
    var starMixSettled = false
    var listeningCard: ListeningCardData?
    var listeningSettled = false
    var recommendPlaylists: [PlaylistSummary] = []
    var radarPlaylists: [RadarPlaylist] = []
    var toplists: [ToplistItem] = []
    var newAlbums: [AlbumSummary] = []
    var topArtists: [ArtistSummary] = []
    var dailyFirstCover: String?
    /// Today's daily-recommend tracks of the active platform
    /// (fix170: NetEase dailySongs / QQ 每日 30 首), kept so
    /// the hero card can play the full set without a second
    /// request. `dailyPlatform` pins the owning platform:
    /// a platform switch clears the other platform's set.
    var dailyTracks: [Track] = []
    private(set) var dailyPlatform: LXCatalogPlatform?
    /// "Because you liked X" attribution for liked-similar tracks,
    /// keyed by `Track.playbackKey`. Empty when no seed can be
    /// attributed truthfully.
    var likedSimilarSeedNames: [String: String] = [:]
    private(set) var activeMode: HomeRecommendationMode = .netease
    private(set) var activePlatform: LXCatalogPlatform = .wy
    var recommendTracks: [Track] = []
    var lxRecommendPlaylists: [LXPlaylistSummary] = []
    /// The platform's own official charts (shown instead of the recommended-playlist shelf).
    var lxToplists: [LXPlaylistSummary] = []
    /// 官方排行榜分页区：每个官方榜的前 3 首真实歌曲（封面/可播放）。
    var chartPreviews: [Int: [Track]] = [:]
    /// 「根据你喜爱的歌曲为你推荐」：红心歌曲的相似歌曲汇总。
    var likedSimilarTracks: [Track] = []
    /// LX 官方排行榜分页区：每个官方榜的前 3 首（键为榜单 LX id）。
    var lxChartPreviews: [String: [Track]] = [:]
    /// LX 雷达等价分区：最新/更多歌单。
    var lxHotPlaylists: [LXPlaylistSummary] = []
    /// LX 新碟上架（QQ 官方新碟接口；其余平台为空，走新歌速递）。
    var lxNewAlbums: [LXCatalogService.LXAlbumSummary] = []
    /// LX 新歌速递：新歌榜前 8 首。
    var lxNewSongs: [Track] = []
    var lxNewSongsFromChart = false
    /// LX 推荐歌手。
    var lxHotArtists: [LXCatalogService.LXArtistSummary] = []
    /// LX「根据你喜爱的歌曲为你推荐」：本地红心歌手的同歌手歌曲汇总。
    var lxLikedSimilarTracks: [Track] = []
    /// 「你的专属推荐歌单」（fix170，fix173 改跟随当前
    /// 登录平台）：只装当前平台的账号个性化歌单
    /// （网易云每日推荐歌单 / QQ 个性化推荐歌单），
    /// 标识与数据与发现页「音乐动态」同规矩单平台
    /// 切换，不再双平台合并。
    var personalPlaylists: [LXPlaylistSummary] = []
    /// 专属板块是否适用：当前平台插件有登录会话。
    /// 加载落定前为 false，视图以 homeSettled 区分
    /// 「未判定」与「不适用」，不闪空态。
    private(set) var personalApplicable = false

    /// 专属板块归属平台（fix173）：跟随当前登录平台
    /// ——QQ 平台取 QQ，其余（网易云模式/网易云平台/
    /// 搜索源平台）取网易云，与「音乐动态」的
    /// dynamicsPlatform 同一口径。
    var personalPlatform: LXCatalogPlatform {
        activePlatform == .tx ? .tx : .wy
    }

    static func personalPlatform(mode: HomeRecommendationMode,
                                 platform: LXCatalogPlatform) -> LXCatalogPlatform {
        mode == .netease ? .wy : (platform == .tx ? .tx : .wy)
    }
    /// 部分分区加载失败时的页面提示（整页仍有内容时展示）。
    var lxSectionError: String?
    /// 下拉刷新代次：每次手动刷新递增，各分区据此推进官方
    /// 分页/窗口轮换。
    private(set) var refreshGeneration = 0

    /// 「根据你喜爱的歌曲推荐」加载更多状态（fix166）：
    /// 种子游标记录已消费的红心种子数，加载更多轮换
    /// 下一窗种子续拉，不再用 simiSong offset 翻页。
    private(set) var likedSimilarExhausted = true
    private(set) var likedSimilarLoadingMore = false
    @ObservationIgnored private var likedSimilarSeedCursor = 0
    @ObservationIgnored private var likedSimilarRotation = 0
    @ObservationIgnored private var likedSimilarShownIDs: Set<Int> = []
    /// 最近批次用过的种子（fix167）：下拉刷新选窗时
    /// 避开最近 3 批（18 颗）种子，种子池不足时才
    /// 回绕复用；刷新与加载更多共用同一份记录。
    @ObservationIgnored private var likedSimilarRecentSeeds: [Int] = []
    /// 本轮刷新落定的种子顺序（fix167）：刷新时按
    /// 「未用种子在前」重排，加载更多沿此顺序与
    /// 游标续拉，不再按 rotation 重算窗口。
    @ObservationIgnored private var likedSimilarSeedOrder: [Int] = []
    /// 上一批已展示曲目（fix167）：刷新合并优先取
    /// 未展示过的候选，不足 12 首才回填已展示的，
    /// 保证连续下拉逐批出新。
    @ObservationIgnored private var likedSimilarPreviousShownIDs: Set<Int> = []

    /// 刷新失败静默重试（fix166）：有旧内容上屏时
    /// 失败不报失败态，后台按 12/30/60 秒退避重试，
    /// 耗尽才给中性提示；手动下拉重置计数。
    @ObservationIgnored private var silentRetryTask: Task<Void, Never>?
    @ObservationIgnored private var silentRetryCount = 0
    /// reload() 置位、load() 消费：区分手动强制刷新与
    /// .task 重触发的普通 load，后者走同请求合并。
    @ObservationIgnored private var forceNextLoad = false

    /// LX 官方排行榜分页区实际展示的榜：已拉到预览的官方榜（最多 6 个）。
    /// 「减少建议」标记过的榜不展示（与榜单菜单标记同键）。
    var lxOfficialCharts: [LXPlaylistSummary] {
        Array(lxToplists.filter {
            !(lxChartPreviews[$0.id] ?? []).isEmpty
                && !NotInterestedStore.shared.isPlaylistFiltered(
                    platform: $0.source, id: $0.id)
        }.prefix(6))
    }

    /// 官方排行榜分页区实际展示的榜：官方四榜里已拉到预览的，
    /// 按热歌→新歌→飙升→原创顺序；预览拉取失败的榜不占页。
    var officialCharts: [ToplistItem] {
        Self.officialChartIDs.compactMap { id in
            guard let item = toplists.first(where: { $0.id == id }),
                  !(chartPreviews[id] ?? []).isEmpty,
                  !NotInterestedStore.shared.isPlaylistFiltered(
                    platform: .wy, id: String(id)) else { return nil }
            return item
        }
    }
    private struct LoadRequest: Equatable {
        let loggedIn: Bool
        let mode: HomeRecommendationMode
        let platform: LXCatalogPlatform
    }

    /// 阶段4可用性门：当前请求形态下无启用插件的
    /// 平台（网易模式恒 wy；LX 模式看所选平台，
    /// kg/kw 无插件概念恒可用）。nil = 可正常加载。
    static func unavailablePlatform(mode: HomeRecommendationMode,
                                    platform: LXCatalogPlatform) -> LXCatalogPlatform? {
        // Stage 4 review H2: before plugin bootstrap settles
        // every platform reads unavailable; that window is
        // "still loading", not "plugin missing" — the
        // bootstrap bit in homeTaskID re-runs the load once
        // registration lands.
        guard PluginManager.shared.isBootstrapped else { return nil }
        let target = mode == .netease ? LXCatalogPlatform.wy : platform
        return target.isPluginAvailable ? nil : target
    }

    /// 当前展示形态的不可用平台名（无插件空态用）。
    var pluginUnavailablePlatformName: String? {
        Self.unavailablePlatform(mode: activeMode, platform: activePlatform)?.displayName
    }

    /// 落无插件空态（阶段4）：取消在跑轮次与静默
    /// 重试、清内容与回滚快照，不读缓存、不排重试；
    /// 插件装回后由 homeTaskID 的在场位触发重拉。
    private func enterPluginUnavailable(request: LoadRequest) {
        // Stage 4 review H2: a pre-bootstrap platformUnavailable
        // throw (funnel sees no registered plugin yet) must
        // not clear the snapshot or settle the cold-start
        // timing as failed; homeTaskID's bootstrap bit
        // re-runs the load once registration lands.
        guard PluginManager.shared.isBootstrapped else {
            loadGeneration += 1
            loadTask?.cancel()
            loadTask = nil
            return
        }
        loadGeneration += 1
        loadTask?.cancel()
        loadTask = nil
        deferredExtrasTask?.cancel()
        deferredExtrasTask = nil
        backfillTask?.cancel()
        backfillTask = nil
        silentRetryTask?.cancel()
        silentRetryTask = nil
        likedRetryTask?.cancel()
        likedRetryTask = nil
        likedRetryCount = 0
        dailyRetryTask?.cancel()
        dailyRetryTask = nil
        likedSimilarFailed = false
        resumeAllLXToplistsWaiters()
        activeRequest = request
        activeMode = request.mode
        activePlatform = request.mode == .netease ? .wy : request.platform
        refreshFallback = nil
        resetContent()
        pendingSections = []
        resumeCoreSettleWaitersIfCoreSettled()
        // 冷启动分段汇总落定（与整页失败同口径）：
        // 无插件时首屏数据未就绪，分区齐段一并
        // 落定，汇总行不悬挂。
        StartupTiming.markSectionsReady()
        StartupTiming.markHomeDataFailed()
        state = .pluginUnavailable
    }

    @ObservationIgnored private var activeRequest: LoadRequest?
    /// 下拉刷新前的旧内容快照：刷新期间旧内容保持上屏，
    /// 整轮失败时回滚到它，不让页面被骨架或错误页顶掉。
    @ObservationIgnored private var refreshFallback: HomeRecommendationCache.Snapshot?
    /// 本轮加载起点（首屏可交互耗时打点用）。
    @ObservationIgnored private var loadStartedAt: Date?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    /// 本会话已完整跑过补充区的请求（fix170）：TTL
    /// 完整性判定据此区分「快照缺补充区」与「补充区
    /// 合法为空」，后者不重复补拉。
    @ObservationIgnored private var deferredSettledRequest: LoadRequest?
    /// 「根据你喜爱的歌曲推荐」本轮拉取结局（fix181）：
    /// landed 已有内容上屏；legitEmpty 输入合法为空
    /// （红心已落地且为空/无红心种子），分区不出现；
    /// starved 输入适用却没取到（红心 ID 未落地、
    /// 插件会话未就绪、相似接口空返回），不得当
    /// 合法为空落定——保占位自动重试，耗尽落失败
    /// 态给重试入口。冷启动资料先行恢复下红心 ID
    /// 在后台续拉，旧口径把「还没拉到」当「没有」
    /// 清空分区并标记补充区已落定，整段会话不再
    /// 补拉（真机：冷启动喜爱推荐空态）。
    private enum LikedFetchOutcome {
        case landed
        case legitEmpty
        case starved
    }

    /// 喜爱推荐自动重试耗尽后的失败态（fix181）：
    /// 板块显示重试入口，不落整页空态文案。
    var likedSimilarFailed = false
    @ObservationIgnored private var likedRetryTask: Task<Void, Never>?
    @ObservationIgnored private var likedRetryCount = 0
    /// LX 喜爱推荐本轮轮换代次（fix181）：失败态
    /// 手动重试沿同一代次重跑，不换批。
    @ObservationIgnored private var lxLikedRotation = 0
    /// 网易喜爱推荐本轮轮换代次（fix181）：拉取在
    /// 种子账本落定前 starved 时 likedSimilarRotation
    /// 尚未更新，手动重试沿本轮代次重跑。
    @ObservationIgnored private var likedRotation = 0
    /// 每日推荐自动重试任务（fix224）：冷启动首轮
    /// 拉取失败/空返回时排定 2s/5s/12s 三轮重试，
    /// 与喜爱推荐重试链同口径；新一轮加载入口与
    /// 无插件空态取消，代次守卫兜底。
    @ObservationIgnored private var dailyRetryTask: Task<Void, Never>?
    /// 首屏核心分区上屏后，后台并行补齐下方分区的任务。
    /// 新一轮加载开始时取消，代次守卫兜底防旧数据落地。
    @ObservationIgnored private var deferredExtrasTask: Task<Void, Never>?
    @ObservationIgnored private var loadGeneration = 0
    /// Set by a manual refresh so the next load asks the feed for different songs.
    @ObservationIgnored private var wantsVariety = false
    @ObservationIgnored private var lastLoadedAt: Date?
    private static let didPerformInstallRefreshKey = "moumusic.home.didPerformInstallRefresh.v2"
    @ObservationIgnored private let recommendationCache = HomeRecommendationCache.shared

    init(preferredPlatform: LXCatalogPlatform? = nil) {
        // 推荐页双平台分区：wy/tx 各持一个模型。带平台偏好的模型只认
        // 自己平台的快照（tx 模型不走快照预热，等 load 落地），不读
        // 全局 homeRecommendationMode/Platform，避免另一平台的快照或
        // 平台状态串进本分区。
        if preferredPlatform == .tx {
            activeMode = .lx
            activePlatform = .tx
            return
        }
        // 冷启动预热：上次会话的磁盘快照在首帧前直接上屏，
        // 网络刷新随后在后台进行（load() 会按真实请求键对账：
        // 键一致则无缝续用，键不一致则换上对应快照或骨架）。
        if let (key, snapshot) = recommendationCache.lastSnapshot(), snapshot.hasContent {
            let matches: Bool
            if let preferredPlatform {
                // 带偏好的模型（推荐页分区）：只认网易云快照。
                matches = preferredPlatform == .wy
                    ? key.mode == HomeRecommendationMode.netease.rawValue
                    : key.mode == HomeRecommendationMode.lx.rawValue
                        && key.platform == preferredPlatform.rawValue
            } else {
                matches = key.mode == SettingsManager.shared.homeRecommendationMode.rawValue
                    && (key.mode == HomeRecommendationMode.netease.rawValue
                        || key.platform == SettingsManager.shared.homeRecommendationPlatform.rawValue)
            }
            if matches {
                activeMode = HomeRecommendationMode(rawValue: key.mode) ?? .netease
                activePlatform = activeMode == .netease
                    ? .wy
                    : (LXCatalogPlatform(rawValue: key.platform) ?? .wy)
                // 插件启动已落定且该平台无插件时不预载
                // 快照（阶段4：旧内容不得冒充可用）；启动
                // 未落定时无法判定，保留预载，load 入口
                // 的可用性门为准、落空态前清内容。
                guard !PluginManager.shared.isBootstrapped
                    || activePlatform.isPluginAvailable else { return }
                apply(snapshot)
                lastLoadedAt = snapshot.savedAt
                StartupTiming.mark("缓存快照上屏")
                // 封面预取改首帧后入队：init 只做快照解码+
                // apply 这一件首帧必需事，预取不占首帧前主线程。
                Task { @MainActor [weak self] in
                    await StartupTiming.waitForFirstFrame()
                    self?.prefetchHomeCovers()
                }
            }
        }
    }

    /// 当前是否已有内容上屏（决定加载时是否显示骨架）。
    private var hasDisplayedContent: Bool {
        !recommendPlaylists.isEmpty || !recommendTracks.isEmpty
            || !lxRecommendPlaylists.isEmpty || !toplists.isEmpty
            || !lxToplists.isEmpty || !newAlbums.isEmpty
            || !topArtists.isEmpty || !lxHotPlaylists.isEmpty
            || !lxNewSongs.isEmpty || !personalPlaylists.isEmpty
    }

    /// 核心分区是否已有一路数据（首屏可交互判据）。
    private var hasCoreContent: Bool {
        !recommendPlaylists.isEmpty || !recommendTracks.isEmpty
            || !lxRecommendPlaylists.isEmpty || !toplists.isEmpty
            || !lxToplists.isEmpty || !newAlbums.isEmpty
            || !topArtists.isEmpty
    }

    /// 首页分区（pending 按分区拆分）：核心五区与补充
    /// 四区各自落地各自收起占位，最慢分区不再拖住
    /// 已落地分区的占位判定。
    enum HomeSection: Hashable {
        case playlists, tracks, toplists, albums, artists
        case chartPreviews, daily, radar, likedSimilar, personal
    }

    /// 仍在落地的分区集合（#123 等高占位的分区级判据）：
    /// 视图据此给未落地板块留等高占位，数据到了原地
    /// 替换、不顶开下方内容。
    private(set) var pendingSections: Set<HomeSection> = []

    /// 整页核心/补充 pending（计算属性，兼容整页语义
    /// 消费点）：由分区集合派生，不再单独存储。
    var corePending: Bool {
        !pendingSections.isDisjoint(
            with: [.playlists, .tracks, .toplists, .albums, .artists])
    }

    var deferredPending: Bool {
        !pendingSections.isDisjoint(
            with: [.chartPreviews, .daily, .radar, .likedSimilar, .personal])
    }

    /// 整页是否已落定（fix170）：插件与账号 bootstrap
    /// 均完成、无在跑加载轮次、无未落地分区。落定前
    /// 视图只显示骨架/等高占位，不落空态文案——冷
    /// 启动快照上屏与 bootstrap 落定之间的窗口曾闪
    /// 「暂无推荐内容」空态。
    var homeSettled: Bool {
        PluginManager.shared.isBootstrapped
            && AccountStore.shared.isBootstrapped
            && loadTask == nil
            && deferredExtrasTask == nil
            && pendingSections.isEmpty
    }

    func isPending(_ section: HomeSection) -> Bool {
        pendingSections.contains(section)
    }

    /// 本轮最近一次核心分区实际发布的代次（转圈预算
    /// 判据绑定它，不凭 hasCoreContent——旧内容上屏时
    /// 后者恒真）。
    @ObservationIgnored private var lastCorePublishGeneration = 0

    private struct CoreSettleWaiter {
        let afterGeneration: Int
        let continuation: CheckedContinuation<Void, Never>
        var budgetExpired: Bool
    }

    @ObservationIgnored private var coreSettleWaiters: [CoreSettleWaiter] = []
    @ObservationIgnored private var backfillTask: Task<Void, Never>?
    @ObservationIgnored private var backfillGeneration = 0
    @ObservationIgnored private var lxToplistsLandedGeneration = 0
    @ObservationIgnored private var lxToplistsWaiters: [(generation: Int, continuation: CheckedContinuation<Void, Never>)] = []

    /// 分区落地结算：代次守卫防旧轮次误清新轮次
    /// pending；结算后检查转圈等待恢复条件。
    private func removePending(_ section: HomeSection, generation: Int) {
        guard generation == loadGeneration else { return }
        pendingSections.remove(section)
        resumeCoreSettleWaitersIfCoreSettled()
        finishSectionsIfSettled(generation: generation)
    }

    /// 分区齐判据（fix166）：核心五区与首屏可见补充
    /// 区（榜单预览/每日封面/雷达）全部落地即结算；
    /// 「根据你喜爱的歌曲推荐」有等高占位、不挡首屏
    /// 内容呈现，其 6 路相似调用在插件 JS 队列尾部
    /// 排队，原判据等它把分区齐拖尾约 600ms。它仍
    /// 按原路落地替换占位，只是不再计入启动完成点。
    private var sectionsSettledForStartup: Bool {
        // 专属推荐歌单与喜爱推荐同口径：有等高占位、
        // 不挡首屏，不计入启动完成点（fix170）。
        pendingSections.subtracting([.likedSimilar, .personal]).isEmpty
    }

    /// 核心集合清空时恢复转圈等待（慢分区已全部落地，
    /// 转圈按核心齐停）。
    private func resumeCoreSettleWaitersIfCoreSettled() {
        guard !corePending else { return }
        var resumed: [CheckedContinuation<Void, Never>] = []
        coreSettleWaiters.removeAll { waiter in
            guard loadGeneration > waiter.afterGeneration else { return false }
            resumed.append(waiter.continuation)
            return true
        }
        for continuation in resumed {
            continuation.resume()
        }
    }

    /// 预算到期且本轮已有核心发布时恢复转圈等待；
    /// 预算先到期、发布后到时由 markCoreReadyIfNeeded
    /// 再次调用本函数恢复（budgetExpired 标记防提前停）。
    private func resumeCoreSettleWaitersAfterPublish() {
        var resumed: [CheckedContinuation<Void, Never>] = []
        coreSettleWaiters.removeAll { waiter in
            guard waiter.budgetExpired,
                  lastCorePublishGeneration > waiter.afterGeneration else { return false }
            resumed.append(waiter.continuation)
            return true
        }
        for continuation in resumed {
            continuation.resume()
        }
    }

    private func expireCoreSettleBudget(afterGeneration: Int) {
        for index in coreSettleWaiters.indices
        where coreSettleWaiters[index].afterGeneration == afterGeneration {
            coreSettleWaiters[index].budgetExpired = true
        }
        resumeCoreSettleWaitersAfterPublish()
        resumeCoreSettleWaitersIfCoreSettled()
    }

    // 转圈等待的恢复只有两路：核心集合清空
    // （resumeCoreSettleWaitersIfCoreSettled）与预算
    // 到期后本轮发布（resumeCoreSettleWaitersAfterPublish）；
    // 两路都经 removeAll 摘除后恢复，CheckedContinuation
    // 只恢复一次。新一轮加载 supersede 旧等待时，旧
    // 等待由新轮次的发布/结算条件自然恢复
    // （判据均为 loadGeneration > afterGeneration），
    // 不在 load/reload 入口全量恢复——那会误恢复本轮
    // reloadForRefresh 自己的等待。

    private func resumeAllLXToplistsWaiters() {
        let waiters = lxToplistsWaiters
        lxToplistsWaiters = []
        for waiter in waiters {
            waiter.continuation.resume()
        }
    }

    /// LX 排行榜预览等榜单分区落地信号（核心 .toplists
    /// 落地处触发，见 loadLXChartExtrasGated）。
    private func waitForLXToplists(generation: Int) async {
        if lxToplistsLandedGeneration == generation { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lxToplistsWaiters.append((generation: generation, continuation: continuation))
        }
    }

    private func signalLXToplistsLanded(generation: Int) {
        lxToplistsLandedGeneration = generation
        var resumed: [CheckedContinuation<Void, Never>] = []
        lxToplistsWaiters.removeAll { waiter in
            guard waiter.generation == generation else { return false }
            resumed.append(waiter.continuation)
            return true
        }
        for continuation in resumed {
            continuation.resume()
        }
    }

    /// 分区齐结算：核心与补充全部分区落地后打点并
    /// 启动榜单预览行后台补齐（同代次只启动一次）。
    private func finishSectionsIfSettled(generation: Int) {
        guard generation == loadGeneration, sectionsSettledForStartup else { return }
        // 整轮真正成功（有内容且无分区保留旧值）才清零
        // 静默重试链（fix166）：核心先行上屏时 performLoad
        // 已返回，补充区部分失败在此之前已排定重试，
        // 不能被核心成功误清零成无限重试。
        if pendingSections.isEmpty, !refreshPartialFailure, hasDisplayedContent {
            silentRetryCount = 0
        }
        StartupTiming.markSectionsReady()
        startBackfillToplistPreviewRows(generation: generation)
    }

    private func startBackfillToplistPreviewRows(generation: Int) {
        guard backfillGeneration != generation else { return }
        backfillGeneration = generation
        backfillTask?.cancel()
        backfillTask = Task(priority: .utility) { @MainActor [weak self] in
            await self?.backfillToplistPreviewRows(generation: generation)
        }
    }

    /// 其余榜单预览行后台补齐（列表页前三行小字，非
    /// 关键路径）：对 tracks 为空的榜分批（每批 8 张、
    /// toplistPreviews 有界并发 4）补齐并逐批发布，
    /// 代次守卫防旧数据落地；补齐完成时再存快照。
    private func backfillToplistPreviewRows(generation: Int) async {
        guard generation == loadGeneration else { return }
        let missingIDs = toplists.filter { $0.tracks.isEmpty }.map(\.id)
        guard !missingIDs.isEmpty else { return }
        var index = 0
        while index < missingIDs.count {
            guard generation == loadGeneration, !Task.isCancelled else { return }
            let batch = Array(missingIDs[index..<min(index + 8, missingIDs.count)])
            index += batch.count
            let fetched = await LXCatalogService.toplistPreviews(ids: batch)
            guard generation == loadGeneration, !Task.isCancelled else { return }
            guard !fetched.isEmpty else { continue }
            let previews = fetched.mapValues { Array($0.prefix(3)) }
            toplists = applyPreviewRows(toplists, previews: previews, overwrite: true)
        }
        guard generation == loadGeneration else { return }
        saveSnapshot()
    }

    /// 把预览真实曲目回填为榜单行前三小字（ToplistItem
    /// .tracks 为 let，走显式 init 构造式重建；构造
    /// 口径与 ScriptPlatform toplistItem 一致）。
    private func applyPreviewRows(
        _ items: [ToplistItem], previews: [Int: [Track]], overwrite: Bool
    ) -> [ToplistItem] {
        items.map { item in
            guard let tracks = previews[item.id], !tracks.isEmpty else { return item }
            guard overwrite || item.tracks.isEmpty else { return item }
            return ToplistItem(
                id: item.id, name: item.name, coverImgUrl: item.coverImgUrl,
                updateFrequency: item.updateFrequency,
                tracks: tracks.map { ToplistTrackPreview(first: $0.name, second: $0.artistNames) },
                playCount: item.playCount)
        }
    }

    /// 本轮刷新是否有分区取到空结果而保留了旧内容。
    @ObservationIgnored private var refreshPartialFailure = false

    /// 刷新部分失败保旧（#123）：新结果为空而旧内容已
    /// 上屏时保留旧值并记一次部分失败，整轮结束统一
    /// 提示；首载无旧内容时不触发（空就是空）。
    private func keptIfEmpty<T>(_ new: [T], _ old: [T]) -> [T] {
        if new.isEmpty, !old.isEmpty {
            refreshPartialFailure = true
            return old
        }
        return new
    }

    /// 按 id 去重保首现（build-165 崩溃修复）：插件供数
    /// 可在同一列表返回同 id 双条目，重复 id 进单个
    /// ForEach 会在懒加载容器图更新期撞身份。各分区
    /// 数组赋值处统一过此口径，官方数据无重复时为
    /// 恒等变换，顺序与条目数不变。
    nonisolated static func deduped<T, K: Hashable>(_ items: [T], by key: KeyPath<T, K>) -> [T] {
        var seen = Set<K>()
        return items.filter { seen.insert($0[keyPath: key]).inserted }
    }

    nonisolated static func dedupedByID<T: Identifiable>(_ items: [T]) -> [T] {
        deduped(items, by: \.id)
    }

    /// 部分失败收尾（fix166）：有旧内容上屏时不报
    /// 失败态，静默后台重试（12/30/60 秒退避共 3 次）；
    /// 重试耗尽才给中性提示。无旧内容时由整页错误
    /// 路径处理，不在此提示。
    private func surfacePartialFailureIfNeeded() {
        guard refreshPartialFailure else { return }
        if hasDisplayedContent, silentRetryCount < 3 {
            scheduleSilentRetry(after: Self.silentRetryDelays[silentRetryCount],
                                request: activeRequest)
            return
        }
        if lxSectionError == nil {
            lxSectionError = "已保留上次内容，网络恢复后将自动更新"
        }
    }

    private static let silentRetryDelays: [TimeInterval] = [12, 30, 60]

    /// 排定一次静默重试（fix166）：单飞，代次变化
    /// （手动刷新/切平台）时自动作废。限流重试不计入
    /// 3 次退避额度，冷却未结束时由 load 的限流门
    /// 再次排定。
    private func scheduleSilentRetry(after delay: TimeInterval,
                                     request: LoadRequest?,
                                     isRateLimitRetry: Bool = false) {
        guard let request else { return }
        // 无插件不是可重试失败（阶段4）：不排静默
        // 重试，插件装回靠 homeTaskID 在场位重拉。
        guard Self.unavailablePlatform(mode: request.mode,
                                       platform: request.platform) == nil else { return }
        silentRetryTask?.cancel()
        let generation = loadGeneration
        silentRetryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(max(0, delay)))
            guard let self, !Task.isCancelled,
                  generation == self.loadGeneration else { return }
            self.silentRetryTask = nil
            if !isRateLimitRetry { self.silentRetryCount += 1 }
            await self.reload(loggedIn: request.loggedIn, mode: request.mode,
                              platform: request.platform, silentRetry: true)
        }
    }

    /// 整轮刷新失败（回滚旧内容后）的统一收尾
    /// （fix166）：先静默重试，耗尽才提示；网易云
    /// 限流时按冷却剩余排定并给明确稍后再试提示。
    private func handleRefreshRoundFailed(request: LoadRequest) {
        if Self.unavailablePlatform(mode: request.mode, platform: request.platform) != nil {
            enterPluginUnavailable(request: request)
            return
        }
        let wyRelevant = request.mode == .netease || request.platform == .wy
        if wyRelevant, AccountStore.shared.isLibraryRateLimited {
            let remaining = AccountStore.shared.libraryRateLimitRemaining
            lxSectionError = "网易云请求频繁，约 \(Int(remaining.rounded(.up))) 秒后自动刷新"
            scheduleSilentRetry(after: remaining + 1, request: request,
                                isRateLimitRetry: true)
            return
        }
        if silentRetryCount < 3 {
            scheduleSilentRetry(after: Self.silentRetryDelays[silentRetryCount],
                                request: request)
            return
        }
        lxSectionError = "已保留上次内容，网络恢复后将自动更新"
    }

    /// 首个核心分区落地即上屏：骨架只等最快的一路，
    /// 其余分区到了再逐区出现。
    private func markCoreReadyIfNeeded() {
        guard hasCoreContent else { return }
        // 本轮核心发布记录：调用点均在分区赋值之后，
        // 赋值即本轮一次实际发布（刷新时 state 已是
        // .loaded 也要记，转圈预算判据靠它）。
        if lastCorePublishGeneration != loadGeneration {
            lastCorePublishGeneration = loadGeneration
            resumeCoreSettleWaitersAfterPublish()
        }
        if case .loaded = state { return }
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
            detail: "ms=\(ms) count=\(count)", runCategory: .interface)
    }

    /// 两页封面预取（#120 性能治理，审计 #5）：尺寸与两页
    /// 显示尺寸对齐——横滑卡 160pt 用 480、52pt 行封面用
    /// 160、36pt 榜单行用 128、72pt 圆头像用 256、每日
    /// 大卡全宽用 1024，预取与显示共用同一 resize 路径，
    /// 避免预取了另一档、显示时再解一遍。
    private func prefetchHomeCovers() {
        // 按显示档分组预热：档位与各卡/行请求一致，非网易云
        // URL 无尺寸声明时预热不落进 1024 档而请求落空。
        var cardURLs: [URL] = []
        cardURLs += recommendPlaylists.prefix(12).compactMap { $0.coverURL?.resizedImageURL(480) }
        cardURLs += lxRecommendPlaylists.prefix(12).compactMap { $0.coverURL?.resizedImageURL(480) }
        cardURLs += lxHotPlaylists.prefix(12).compactMap { $0.coverURL?.resizedImageURL(480) }
        cardURLs += radarPlaylists.prefix(6).compactMap { $0.coverURL?.resizedImageURL(480) }
        cardURLs += newAlbums.prefix(6).compactMap { $0.picUrl?.resizedImageURL(480) }
        cardURLs += lxNewAlbums.prefix(6).compactMap { $0.coverURL?.resizedImageURL(480) }
        cardURLs += toplists.prefix(4).compactMap { $0.coverImgUrl?.resizedImageURL(480) }
        cardURLs += lxToplists.prefix(4).compactMap { $0.coverURL?.resizedImageURL(480) }
        ImageCache.prefetch(urls: cardURLs, maxPixelSize: 480)

        var trackURLs: [URL] = []
        trackURLs += likedSimilarTracks.prefix(12).compactMap { $0.album.picUrl?.resizedImageURL(160) }
        trackURLs += lxLikedSimilarTracks.prefix(12).compactMap { $0.album.picUrl?.resizedImageURL(160) }
        trackURLs += recommendTracks.prefix(12).compactMap { $0.album.picUrl?.resizedImageURL(160) }
        ImageCache.prefetch(urls: trackURLs, maxPixelSize: 160)

        var artistURLs: [URL] = []
        artistURLs += topArtists.prefix(6).compactMap { $0.picUrl?.resizedImageURL(256) }
        artistURLs += lxHotArtists.prefix(6).compactMap { $0.avatarURL?.resizedImageURL(256) }
        ImageCache.prefetch(urls: artistURLs, maxPixelSize: 256)

        var chartURLs: [URL] = []
        chartURLs += chartPreviews.values.flatMap { $0 }.prefix(20).compactMap { $0.album.picUrl?.resizedImageURL(128) }
        chartURLs += lxChartPreviews.values.flatMap { $0 }.prefix(25).compactMap { $0.album.picUrl?.resizedImageURL(128) }
        ImageCache.prefetch(urls: chartURLs, maxPixelSize: 128)

        if let dailyFirstCover, let url = dailyFirstCover.resizedImageURL(1024) {
            ImageCache.prefetch(urls: [url], maxPixelSize: 1024)
        }

        // 三卡首图预取（fix208）：心动/漫游卡封面
        // 与轮换池同源（512 档），核心落定即预热，
        // 不等轮换池网络补齐后视图才起拉。
        var heroURLs: [URL] = []
        if let url = likedSimilarTracks.first?.album.picUrl?.resizedImageURL(512) {
            heroURLs.append(url)
        }
        if let url = lxLikedSimilarTracks.first?.album.picUrl?.resizedImageURL(512) {
            heroURLs.append(url)
        }
        if let url = recommendTracks.first?.album.picUrl?.resizedImageURL(512) {
            heroURLs.append(url)
        }
        ImageCache.prefetch(urls: heroURLs, maxPixelSize: 512)
    }

    private func cacheKey(for request: LoadRequest) -> HomeRecommendationCache.Key {
        HomeRecommendationCache.Key(
            loggedIn: request.loggedIn,
            mode: request.mode.rawValue,
            platform: request.platform.rawValue
        )
    }

    private func resetContent() {
        recommendPlaylists = []
        radarPlaylists = []
        toplists = []
        newAlbums = []
        topArtists = []
        dailyFirstCover = nil
        dailyTracks = []
        likedSimilarSeedNames = [:]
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
        personalPlaylists = []
        personalApplicable = false
        lxSectionError = nil
        // 种子账本随内容一起清（fix167）：换平台/账号后
        // 旧游标与种子顺序不得续用到新红心池。
        likedSimilarSeedCursor = 0
        likedSimilarRotation = 0
        likedSimilarShownIDs = []
        likedSimilarRecentSeeds = []
        likedSimilarSeedOrder = []
        likedSimilarPreviousShownIDs = []
        likedSimilarExhausted = true
    }

    private func apply(_ snapshot: HomeRecommendationCache.Snapshot) {
        // 旧版快照可能带重复 id（fix165 修复前落盘）：
        // 上屏前按现行口径去重，首帧不撞 ForEach 身份。
        recommendPlaylists = Self.dedupedByID(snapshot.recommendPlaylists)
        radarPlaylists = Self.dedupedByID(snapshot.radarPlaylists)
        toplists = Self.dedupedByID(snapshot.toplists)
        newAlbums = Self.dedupedByID(snapshot.newAlbums)
        topArtists = Self.dedupedByID(snapshot.topArtists)
        dailyFirstCover = snapshot.dailyFirstCover
        // Snapshots are per-platform, so the cover they carry
        // belongs to the platform just activated (fix170).
        dailyPlatform = activePlatform
        // Snapshots carry no daily track list or seed attribution;
        // both are refetched by the load that follows.
        dailyTracks = []
        likedSimilarSeedNames = [:]
        recommendTracks = snapshot.recommendTracks
        lxRecommendPlaylists = Self.deduped(snapshot.lxRecommendPlaylists, by: \.compositeKey)
        lxToplists = Self.deduped(snapshot.lxToplists ?? [], by: \.compositeKey)
        chartPreviews = snapshot.chartPreviews
        likedSimilarTracks = snapshot.likedSimilarTracks
        // 快照批次同步进种子账本（fix167 复核建议 1）：
        // 冷启动 TTL 命中不跑加载时加载更多仍可用，
        // 首拉的未展示优先也有上一批可比。
        if !snapshot.likedSimilarTracks.isEmpty {
            likedSimilarShownIDs = Set(snapshot.likedSimilarTracks.map(\.id))
            likedSimilarPreviousShownIDs = likedSimilarShownIDs
            likedSimilarExhausted = false
        }
        lxChartPreviews = snapshot.lxChartPreviews
        lxHotPlaylists = Self.deduped(snapshot.lxHotPlaylists, by: \.compositeKey)
        lxNewAlbums = Self.dedupedByID(snapshot.lxNewAlbums)
        lxNewSongs = snapshot.lxNewSongs
        lxNewSongsFromChart = snapshot.lxNewSongsFromChart
        lxHotArtists = Self.dedupedByID(snapshot.lxHotArtists)
        lxLikedSimilarTracks = snapshot.lxLikedSimilarTracks
        // 专属歌单只认当前平台（fix173）：旧版快照可能
        // 带双平台合并条目，上屏前按当前平台过滤，
        // 不串显他平台数据。
        personalPlaylists = Self.deduped(
            snapshot.personalPlaylists.filter { $0.source == personalPlatform },
            by: \.compositeKey)
        // 快照带专属数据即视为适用（fix170）：占位判定
        // 在首轮加载落定前不收起板块；无数据时等加载
        // 的会话判定落定再决定。
        if !personalPlaylists.isEmpty { personalApplicable = true }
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
            lxLikedSimilarTracks: lxLikedSimilarTracks,
            personalPlaylists: personalPlaylists
        )
    }

    private func saveSnapshot(at date: Date = Date()) {
        guard let activeRequest else { return }
        var snapshot = makeSnapshot(at: date)
        // 核心分区先行落盘不得抹掉补充区（fix170）：
        // 核心齐时补充区（喜爱推荐/雷达/专属等）可能
        // 尚未落地，内存里为空而旧快照有值时保留旧值，
        // 否则下一冷启动快照缺喜爱推荐、TTL 命中又跳
        // 过拉取，只能手动刷新才出数据。补充区已落地
        // （pending 不含该区）时以内存为准，合法的空
        // 结果不被旧值复活。
        if let stored = recommendationCache.snapshot(for: cacheKey(for: activeRequest)) {
            snapshot = Self.mergingDeferred(snapshot, stored: stored,
                                            pending: pendingSections)
        }
        recommendationCache.save(snapshot, for: cacheKey(for: activeRequest))
    }

    /// 补充区字段合并（fix170）：内存为空、旧快照非空、
    /// 且该区在本轮仍 pending 时保留旧值。
    private static func mergingDeferred(
        _ snapshot: HomeRecommendationCache.Snapshot,
        stored: HomeRecommendationCache.Snapshot,
        pending: Set<HomeSection>
    ) -> HomeRecommendationCache.Snapshot {
        HomeRecommendationCache.Snapshot(
            savedAt: snapshot.savedAt,
            recommendPlaylists: snapshot.recommendPlaylists,
            radarPlaylists: snapshot.radarPlaylists.isEmpty && pending.contains(.radar)
                ? stored.radarPlaylists : snapshot.radarPlaylists,
            toplists: snapshot.toplists,
            newAlbums: snapshot.newAlbums,
            topArtists: snapshot.topArtists,
            dailyFirstCover: snapshot.dailyFirstCover ?? stored.dailyFirstCover,
            recommendTracks: snapshot.recommendTracks,
            lxRecommendPlaylists: snapshot.lxRecommendPlaylists,
            lxToplists: snapshot.lxToplists,
            chartPreviews: snapshot.chartPreviews.isEmpty && pending.contains(.chartPreviews)
                ? stored.chartPreviews : snapshot.chartPreviews,
            likedSimilarTracks: snapshot.likedSimilarTracks.isEmpty && pending.contains(.likedSimilar)
                ? stored.likedSimilarTracks : snapshot.likedSimilarTracks,
            lxChartPreviews: snapshot.lxChartPreviews.isEmpty && pending.contains(.chartPreviews)
                ? stored.lxChartPreviews : snapshot.lxChartPreviews,
            lxHotPlaylists: snapshot.lxHotPlaylists,
            lxNewAlbums: snapshot.lxNewAlbums,
            lxNewSongs: snapshot.lxNewSongs,
            lxNewSongsFromChart: snapshot.lxNewSongsFromChart,
            lxHotArtists: snapshot.lxHotArtists,
            lxLikedSimilarTracks: snapshot.lxLikedSimilarTracks.isEmpty && pending.contains(.likedSimilar)
                ? stored.lxLikedSimilarTracks : snapshot.lxLikedSimilarTracks,
            personalPlaylists: snapshot.personalPlaylists.isEmpty && pending.contains(.personal)
                ? stored.personalPlaylists : snapshot.personalPlaylists
        )
    }

    /// 快照是否缺适用补充区数据（fix170）：喜爱推荐
    /// （网易登录看 likedSimilarTracks、LX 非网易看
    /// 本地红心种子与 lxLikedSimilarTracks）与专属
    /// 歌单（当前平台有会话而快照无该平台数据，
    /// fix173 起专属只认当前平台）。本会话已完整
    /// 跑过补充区的请求不再判定（合法为空不重复
    /// 补拉）。
    private func snapshotNeedsDeferredLoad(
        _ snapshot: HomeRecommendationCache.Snapshot?,
        request: LoadRequest
    ) async -> Bool {
        guard let snapshot else { return false }
        if deferredSettledRequest == request { return false }
        if request.mode == .netease || request.platform == .wy {
            if request.loggedIn,
               snapshot.likedSimilarTracks.isEmpty || (snapshot.dailyFirstCover ?? "").isEmpty {
                return true
            }
        } else {
            if request.platform == .tx,
               QQMusicSessionStore.shared.isLoggedIn,
               (snapshot.dailyFirstCover ?? "").isEmpty {
                return true
            }
            let hasSeeds = FavoritesStore.shared.tracks.contains {
                ($0.source ?? "") == request.platform.rawValue
            }
            // 本地收藏未解码完时种子读数不可信
            // （fix181）：按缺补充区补拉，拉取侧再以
            // isLoaded 判定合法为空或重试。
            if hasSeeds || !FavoritesStore.shared.isLoaded,
               snapshot.lxLikedSimilarTracks.isEmpty { return true }
        }
        let platform = Self.personalPlatform(mode: request.mode,
                                             platform: request.platform)
        if snapshot.personalPlaylists.allSatisfy({ $0.source != platform }),
           await LXCatalogService.hasPluginSession(platform: platform) {
            return true
        }
        // 旧快照同池判定（fix176 复核建议）：fix176
        // 前落盘的快照推荐池带每日推荐打头、与专属
        // 整批重叠，展示层货架让位后只剩专属一区；
        // 识别为需补拉，核心重拉以独立池替换旧池，
        // 不等 TTL 过期。
        let personalKeys = Set(snapshot.personalPlaylists
            .filter { $0.source == platform }.map(\.compositeKey))
        if !personalKeys.isEmpty {
            if platform == .wy {
                let personalIDs = Set(snapshot.personalPlaylists
                    .filter { $0.source == .wy }.map(\.id))
                if !snapshot.recommendPlaylists.isEmpty,
                   snapshot.recommendPlaylists.allSatisfy({
                       personalIDs.contains(String($0.id))
                   }) {
                    return true
                }
            } else {
                let shelf = snapshot.lxHotPlaylists + snapshot.lxRecommendPlaylists
                if !shelf.isEmpty,
                   shelf.allSatisfy({ personalKeys.contains($0.compositeKey) }) {
                    return true
                }
            }
        }
        return false
    }

    func load(loggedIn: Bool, mode: HomeRecommendationMode,
              platform: LXCatalogPlatform) async {
        let request = LoadRequest(loggedIn: loggedIn, mode: mode, platform: platform)
        let requestKey = cacheKey(for: request)
        let forced = forceNextLoad
        forceNextLoad = false

        // 可用性门（阶段4）：快照 apply 与限流门
        // 之前判定——无插件直接落空态，不读快照、
        // 不排静默重试、不进限流分支。
        if Self.unavailablePlatform(mode: mode, platform: platform) != nil {
            enterPluginUnavailable(request: request)
            return
        }

        // 同请求合并（fix166）：.task(id:) 在登录态翻转/
        // 快照失效时数秒内重触发多次，旧实现只在
        // loading/error 态合并，loaded 态每次都新起一轮
        // 全分区拉取（build-165 日志 02:00:50–57 同
        // 分区 ×3）。已有同请求在跑时直接等它落地。
        if !forced, activeRequest == request, let loadTask {
            await loadTask.value
            return
        }


        // Apply a source-specific snapshot before starting a request. This is
        // the stale-while-revalidate pattern used by Beans Music: fresh data
        // returns immediately; stale data remains visible while refreshing.
        if activeRequest != request {
            // The keep-displayed guard below compares the
            // request being replaced, not the one just
            // assigned (fix166 review M3).
            let previousRequest = activeRequest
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
            } else if hasDisplayedContent,
                      previousRequest?.mode == mode,
                      previousRequest?.platform == platform {
                // 仅登录态翻转且快照被登录失效清掉
                // （fix166）：旧内容保持上屏逐区替换，
                // 整轮失败回滚到这份快照，不再先清空
                // 成骨架再被限流打成整页错误。
                refreshFallback = makeSnapshot()
                lastLoadedAt = nil
            } else {
                resetContent()
                lastLoadedAt = nil
                state = .idle
            }
        }

        // 网易云限流门（fix166）：快照已上屏后判定——
        // 资料库冷却期内不发新一轮分区拉取（同账号限流
        // 会连带目录接口），有内容时保留上屏并排定冷却
        // 后静默重试，无内容时给明确稍后再试的错误态，
        // 同样自动重试。下拉刷新走 reload → load 同样
        // 经过此门。限流门先于汇合等待：冷却期内在跑的
        // 轮次同样只会拿到空返回。
        let wyRelevant = mode == .netease || platform == .wy
        // A non-forced load that the TTL cache would answer
        // anyway never reaches the gate (fix166 review S5):
        // revisiting the tab inside the cooldown must not
        // flash the rate-limit banner over fresh content.
        // 快照完整性（fix170）：核心先行落盘的快照可能
        // 缺喜爱推荐/专属歌单，TTL 命中跳过拉取会让
        // 分区整段会话缺席（真机：只能手动刷新才出
        // 数据）。缺补充区时不算 TTL 命中，落正常加载
        // 补拉（旧内容保持上屏逐区替换）。
        let ttlSnapshot = recommendationCache.snapshot(for: requestKey)
        let deferredIncomplete = await snapshotNeedsDeferredLoad(ttlSnapshot, request: request)
        if deferredIncomplete {
            DiagnosticLogStore.shared.append(
                level: .info, category: "推荐加载",
                message: "快照缺补充区·自动补拉",
                detail: "mode=\(request.mode.rawValue) platform=\(request.platform.rawValue)", runCategory: .interface)
        }
        let ttlHit = !forced && activeRequest == request && !deferredIncomplete
            && lastLoadedAt.map {
                ttlSnapshot != nil
                    && Date().timeIntervalSince($0) < recommendationCache.ttl
            } ?? false
        if wyRelevant, !ttlHit, AccountStore.shared.isLibraryRateLimited {
            let remaining = AccountStore.shared.libraryRateLimitRemaining
            if hasDisplayedContent {
                lxSectionError = "网易云请求频繁，约 \(Int(remaining.rounded(.up))) 秒后自动刷新"
                state = .loaded
            } else {
                state = .error("网易云请求频繁，请稍后再试")
            }
            scheduleSilentRetry(after: remaining + 1, request: request,
                                isRateLimitRetry: true)
            return
        }

        // 同请求已有加载在跑则汇合等待，不取消重开
        // （fix166 冷启动）：快照上屏时 state 为 .loaded，
        // 原逻辑在 .loaded 分支落空后会取消在跑轮次并
        // 重开一轮，两轮插件调用在同一 JS 队列叠加
        // （真机日志两轮核心组并存、分区齐被第二轮
        // 拖尾）。reload 路径已先清 loadTask，不受影响。
        if activeRequest == request, let loadTask {
            await loadTask.value
            return
        }

        if activeRequest == request {
            switch state {
            case .loaded:
                // 插件接管/停用时缓存由宿主失效：快照已
                // 不在缓存中即视为失效，跳过 TTL 直接
                // 重拉（旧内容保持上屏，逐区替换）。
                // 快照缺补充区（fix170）同样不吃 TTL。
                if let lastLoadedAt, !deferredIncomplete,
                   recommendationCache.snapshot(for: requestKey) != nil,
                   Date().timeIntervalSince(lastLoadedAt) < recommendationCache.ttl {
                    DiagnosticLogStore.shared.append(
                        level: .info, category: "推荐加载",
                        message: "缓存命中·跳过拉取",
                        detail: "ageSec=\(Int(Date().timeIntervalSince(lastLoadedAt)))", runCategory: .interface)
                    // 快照即全量分区，冷启动汇总的分区齐段
                    // 在此落定，否则汇总行永不发出。
                    StartupTiming.markSectionsReady()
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
            case .idle, .pluginUnavailable:
                break
            }
        }

        loadGeneration += 1
        let generation = loadGeneration
        loadTask?.cancel()
        deferredExtrasTask?.cancel()
        deferredExtrasTask = nil
        backfillTask?.cancel()
        backfillTask = nil
        // 新一轮加载接管喜爱推荐重试链（fix181）：
        // 旧重试取消、计数与失败态清零，本轮重新判定。
        likedRetryTask?.cancel()
        likedRetryTask = nil
        likedRetryCount = 0
        likedSimilarFailed = false
        // 每日推荐重试链同口径（fix224）：新一轮
        // 加载接管，旧重试取消、本轮重新判定。
        dailyRetryTask?.cancel()
        dailyRetryTask = nil
        resumeAllLXToplistsWaiters()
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
            if case .pluginUnavailable = state {
                loadTask = nil
                return
            }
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
            // 整页失败收尾也落冷启动 home 段：失败启动
            // 正是最需要分段汇总的场景（fix165 复核建议 4）。
            if case .error = state {
                StartupTiming.markHomeDataFailed()
            }
        }
    }

    private func loadOnce(loggedIn: Bool, mode: HomeRecommendationMode,
                          platform: LXCatalogPlatform, generation: Int) async {
        guard generation == loadGeneration else { return }
        if Self.unavailablePlatform(mode: mode, platform: platform) != nil {
            enterPluginUnavailable(request: LoadRequest(
                loggedIn: loggedIn, mode: mode, platform: platform))
            return
        }
        let variety = wantsVariety
        wantsVariety = false
        refreshPartialFailure = false
        lxSectionError = nil
        backfillGeneration = 0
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
            // 分区 pending：核心三路映射 toplists→.toplists、
            // content→.playlists+.tracks、live→.tracks。
            pendingSections = [.playlists, .tracks, .toplists]
            // 补充区与核心区并行启动：网易分支六路与 LX
            // 核心无数据依赖；非网易分支排行榜预览一路
            // 等榜单分区落地信号（loadLXChartExtrasGated），
            // 其余三路直接并行。不再等核心排空才启动。
            scheduleDeferredExtras(
                generation: generation,
                sections: platform == .wy
                    ? [.chartPreviews, .daily, .radar, .likedSimilar, .albums, .artists, .personal]
                    : (platform == .tx
                        ? [.chartPreviews, .daily, .radar, .likedSimilar, .albums, .artists, .personal]
                        : [.chartPreviews, .radar, .likedSimilar, .albums, .artists, .personal])
            ) { [weak self] in
                guard let self else { return }
                if platform == .wy {
                    await self.loadNetEaseHomeExtras(loggedIn: loggedIn, variety: variety,
                                                     rotation: rotation, generation: generation)
                } else {
                    await self.loadLXHomeExtras(platform: platform, variety: variety,
                                                rotation: rotation, generation: generation)
                }
            }
            enum LXCoreSection {
                case toplists([LXPlaylistSummary])
                case playlists([LXPlaylistSummary])
                case contentTracks([Track])
                case liveTracks([Track])
            }
            // 歌单池独立成路先发布（fix166）：原 content
            // 一路把歌单扣到歌曲腿（每日尝试 + 派生详情）
            // 跑完才返回，歌单 452ms 就绪、1411ms 上屏。
            // 歌曲腿的派生兜底需要歌单池，经共享任务取
            // 值，每日腿与歌单池并行不互等。
            let playlistsTask = Task {
                await LXCatalogService.recommendedPlaylists(
                    platform: platform, limit: 30, variety: variety, generation: rotation)
            }
            var contentPlaylists: [LXPlaylistSummary] = []
            var contentTracks: [Track] = []
            var liveTracks: [Track] = []
            var contentTracksSettled = false
            var liveSettled = platform != .wy
            var tracksAssigned = false

            // 推荐歌曲发布口径（与原 assignTracksIfReady
            // 最终值一致，只提前发布时机）：网易平台以
            // 热歌榜实时流为准，实时流非空一落地即发布，
            // 不再等歌曲腿（原双路汇合门把 1076ms 的
            // 实时流扣到 1411ms）；实时流为空时等歌曲腿
            // 兜底；歌曲腿先到时暂存，等实时流判定。
            func publishTracksIfReady() {
                guard !tracksAssigned else { return }
                let chosen: [Track]
                if platform == .wy {
                    if liveSettled, !liveTracks.isEmpty {
                        chosen = liveTracks
                    } else if liveSettled, contentTracksSettled {
                        chosen = contentTracks
                    } else {
                        return
                    }
                } else {
                    guard contentTracksSettled else { return }
                    chosen = contentTracks
                }
                tracksAssigned = true
                if platform == .wy {
                    LXCatalogService.logSection(.wy, page: "推荐", section: "推荐歌曲",
                        endpoint: "/api/v6/playlist/detail(热歌榜3778678,offset=\(rotation * 30))",
                        count: chosen.count)
                }
                recommendTracks = keptIfEmpty(
                    NotInterestedStore.shared.filterTracks(chosen), recommendTracks)
                dailyFirstCover = recommendTracks.first?.album.picUrl
                    ?? contentPlaylists.first?.coverURL
                // .tracks 在真正赋值后才结算（发布口径与
                // 原双路汇合的最终值一致）。
                removePending(.tracks, generation: generation)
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
                            detail: "ms=\(Int(Date().timeIntervalSince(start) * 1000)) count=\(charts.count)", runCategory: .interface)
                    }
                    return .toplists(charts)
                }
                group.addTask {
                    let start = Date()
                    let playlists = await playlistsTask.value
                    await MainActor.run {
                        DiagnosticLogStore.shared.append(
                            level: .info, category: "推荐加载",
                            message: "分区耗时·推荐歌单",
                            detail: "ms=\(Int(Date().timeIntervalSince(start) * 1000)) count=\(playlists.count)", runCategory: .interface)
                    }
                    return .playlists(playlists)
                }
                group.addTask {
                    let start = Date()
                    let daily = await LXCatalogService.recommendedDailyTracks(
                        platform: platform, limit: 30, variety: variety, generation: rotation)
                    let tracks: [Track]
                    if !daily.isEmpty {
                        tracks = daily
                    } else {
                        let playlists = await playlistsTask.value
                        tracks = await LXCatalogService.derivedRecommendedTracks(
                            platform: platform, playlists: playlists, limit: 30,
                            variety: variety, generation: rotation)
                    }
                    await MainActor.run {
                        DiagnosticLogStore.shared.append(
                            level: .info, category: "推荐加载",
                            message: "分区耗时·推荐歌曲",
                            detail: "ms=\(Int(Date().timeIntervalSince(start) * 1000)) count=\(tracks.count)", runCategory: .interface)
                    }
                    return .contentTracks(tracks)
                }
                if platform == .wy {
                    group.addTask {
                        let start = Date()
                        let tracks = await self.fetchWYLiveTracks(platform: platform, rotation: rotation)
                        await MainActor.run {
                            DiagnosticLogStore.shared.append(
                                level: .info, category: "推荐加载",
                                message: "分区耗时·热歌榜实时流",
                                detail: "ms=\(Int(Date().timeIntervalSince(start) * 1000)) count=\(tracks.count)", runCategory: .interface)
                        }
                        return .liveTracks(tracks)
                    }
                }
                for await section in group {
                    guard generation == loadGeneration else {
                        group.cancelAll()
                        playlistsTask.cancel()
                        break
                    }
                    switch section {
                    case .toplists(let charts):
                        lxToplists = keptIfEmpty(Self.deduped(charts, by: \.compositeKey), lxToplists)
                        removePending(.toplists, generation: generation)
                        // 榜单落地即触发排行榜预览一路（非网易
                        // 分支的 loadLXChartExtras 在此信号后跑）。
                        signalLXToplistsLanded(generation: generation)
                    case .playlists(let playlists):
                        contentPlaylists = playlists
                        lxRecommendPlaylists = keptIfEmpty(Self.deduped(playlists.filter {
                            !NotInterestedStore.shared.isPlaylistFiltered(
                                platform: $0.source, id: $0.id)
                        }, by: \.compositeKey), lxRecommendPlaylists)
                        removePending(.playlists, generation: generation)
                        // 实时流先发布时歌单池可能未到：封面
                        // 兜底在此补齐（与原双路汇合时
                        // dailyFirstCover 取值一致）。
                        if tracksAssigned, dailyFirstCover == nil {
                            dailyFirstCover = contentPlaylists.first?.coverURL
                        }
                    case .contentTracks(let tracks):
                        contentTracks = tracks
                        contentTracksSettled = true
                    case .liveTracks(let tracks):
                        liveTracks = tracks
                        liveSettled = true
                    }
                    publishTracksIfReady()
                    markCoreReadyIfNeeded()
                }
            }
            guard generation == loadGeneration else { return }
            // 核心组排空兜底信号：.toplists 未落地（取消
            // 等异常路径）时也恢复预览等待，等待方靠代次
            // 守卫退出，不悬挂。
            signalLXToplistsLanded(generation: generation)

            let coreHasContent = !recommendTracks.isEmpty
                || !lxRecommendPlaylists.isEmpty || !lxToplists.isEmpty
            if coreHasContent {
                // 首帧先出：功能卡、推荐歌单、推荐歌曲已齐，立刻上屏；
                // 补充区已在核心组之前并行启动（网易同款分区与其余
                // 平台网易式分区），到了再逐区出现，不再让整页骨架
                // 等最慢的分区。
                saveSnapshot()
                state = .loaded
                finishSectionsIfSettled(generation: generation)
                return
            }

            // 核心分区全空时保持原口径：等补充区也跑完再判定整页
            // 错误，避免把「补充区能救回来的页面」误判为不可用。
            // 补充区已在跑，等它落地再判定，语义不变。
            await deferredExtrasTask?.value
            guard generation == loadGeneration else { return }
            let lxAllEmpty = recommendTracks.isEmpty && lxRecommendPlaylists.isEmpty && lxToplists.isEmpty
                && toplists.isEmpty && recommendPlaylists.isEmpty
                && lxHotPlaylists.isEmpty && lxNewSongs.isEmpty
            // 插件中途停用/崩溃（阶段4）：整轮全空
            // 不回滚旧快照冒充可用，落无插件空态。
            if Self.unavailablePlatform(mode: mode, platform: platform) != nil {
                enterPluginUnavailable(request: LoadRequest(
                    loggedIn: loggedIn, mode: mode, platform: platform))
                return
            }
            if lxAllEmpty, let refreshFallback, refreshFallback.hasContent {
                // 下拉刷新整轮失败：回滚刷新前内容，不顶掉页面。
                apply(refreshFallback)
                handleRefreshRoundFailed(request: LoadRequest(
                    loggedIn: loggedIn, mode: mode, platform: platform))
                state = .loaded
                finishSectionsIfSettled(generation: generation)
                return
            }
            surfacePartialFailureIfNeeded()
            saveSnapshot()
            if lxAllEmpty {
                state = .error("LX 暂无推荐结果，请检查网络或切换推荐平台")
                if silentRetryCount < 3 {
                    scheduleSilentRetry(
                        after: Self.silentRetryDelays[silentRetryCount],
                        request: LoadRequest(loggedIn: loggedIn, mode: mode,
                                             platform: platform))
                }
            } else {
                state = .loaded
            }
            finishSectionsIfSettled(generation: generation)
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
        pendingSections = [.playlists, .tracks, .toplists, .albums, .artists]
        // 补充区与核心区并行：四路均不依赖核心数据（预览
        // 依赖常量四榜 ID、每日/雷达只依赖 loggedIn、红心
        // 相似只依赖红心种子），逐路落地即发布，不再等
        // 核心排空才启动（排行榜预览曾被最慢核心分区
        // 挡住起点）。
        scheduleDeferredExtras(
            generation: generation,
            sections: [.chartPreviews, .daily, .radar, .likedSimilar, .personal]
        ) { [weak self] in
            guard let self else { return }
            await self.loadNetEaseDeferredExtras(loggedIn: loggedIn, variety: variety,
                                                 rotation: rotation, generation: generation)
        }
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
                let songs = (try? await LXCatalogService.hotSongs(platform: .wy, limit: 30, offset: rotation * 30)) ?? []
                await self.logLoadTiming("推荐歌曲", since: start, count: songs.count)
                return .tracks(songs.map { $0.normalizedForLXPlayback() })
            }
            group.addTask {
                let start = Date()
                let charts = (try? await LXCatalogService.toplists(platform: .wy, bypassCache: variety)) ?? []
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
                let artists = (try? await LXCatalogService.topArtists(platform: .wy)) ?? []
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
                    recommendPlaylists = keptIfEmpty(Self.dedupedByID(playlists.filter {
                        !NotInterestedStore.shared.isPlaylistFiltered(
                            platform: .wy, id: String($0.id))
                    }), recommendPlaylists)
                    removePending(.playlists, generation: generation)
                case .tracks(let tracks):
                    // Never replace a live recommendation feed with a fixed keyword
                    // search. An empty response is shown as an empty state and can be
                    // retried with pull-to-refresh.
                    recommendTracks = keptIfEmpty(
                        NotInterestedStore.shared.filterTracks(tracks), recommendTracks)
                    LXCatalogService.logSection(.wy, page: "推荐", section: "推荐歌曲",
                        endpoint: "/api/v6/playlist/detail(热歌榜3778678,offset=\(rotation * 30))",
                        count: recommendTracks.count)
                    removePending(.tracks, generation: generation)
                case .toplists(let charts):
                    // 预览先落地时榜单行小字在此补齐（并行
                    // 启动后两路到达次序不定）。
                    toplists = keptIfEmpty(
                        applyPreviewRows(Self.dedupedByID(charts), previews: chartPreviews, overwrite: false),
                        toplists)
                    LXCatalogService.logSection(.wy, page: "推荐", section: "官方排行榜",
                        endpoint: "/api/toplist", count: toplists.count)
                    removePending(.toplists, generation: generation)
                case .albums(let albums):
                    newAlbums = keptIfEmpty(Self.dedupedByID(albums), newAlbums)
                    LXCatalogService.logSection(.wy, page: "推荐", section: "新碟上架",
                        endpoint: "/api/album/new(offset=\(variety ? (rotation * 20) % 40 : 0))",
                        count: newAlbums.count)
                    removePending(.albums, generation: generation)
                case .artists(let artists):
                    topArtists = keptIfEmpty(Self.dedupedByID(artists), topArtists)
                    LXCatalogService.logSection(.wy, page: "推荐", section: "推荐歌手",
                        endpoint: "/api/toplist/artist", count: topArtists.count)
                    removePending(.artists, generation: generation)
                }
                markCoreReadyIfNeeded()
            }
        }
        guard generation == loadGeneration else { return }
        let coreHasContent = !recommendPlaylists.isEmpty || !recommendTracks.isEmpty
            || !newAlbums.isEmpty || !toplists.isEmpty || !topArtists.isEmpty
        if coreHasContent {
            // 首帧先出：功能卡、推荐歌单、新碟、歌手已齐，立刻上屏；
            // 补充区（排行榜预览、每日推荐封面、雷达、红心相似）已在
            // 核心组之前并行启动，到了再逐区出现，不再让整页骨架
            // 等最慢的分区串行跑完。
            saveSnapshot()
            state = .loaded
            finishSectionsIfSettled(generation: generation)
            return
        }
        // 核心分区全空时保持原口径：等补充区也跑完再判定整页错误。
        // 补充区已在跑，等它落地再判定，语义不变。
        await deferredExtrasTask?.value
        guard generation == loadGeneration else { return }
        let netEaseAllEmpty = recommendPlaylists.isEmpty && recommendTracks.isEmpty
            && newAlbums.isEmpty && toplists.isEmpty && topArtists.isEmpty
        if Self.unavailablePlatform(mode: mode, platform: platform) != nil {
            enterPluginUnavailable(request: LoadRequest(
                loggedIn: loggedIn, mode: mode, platform: platform))
            return
        }
        if netEaseAllEmpty, let refreshFallback, refreshFallback.hasContent {
            // 下拉刷新整轮失败：回滚刷新前内容，不顶掉页面。
            apply(refreshFallback)
            handleRefreshRoundFailed(request: LoadRequest(
                loggedIn: loggedIn, mode: mode, platform: platform))
            state = .loaded
            finishSectionsIfSettled(generation: generation)
            return
        }
        surfacePartialFailureIfNeeded()
        saveSnapshot()
        if netEaseAllEmpty {
            // 限流中途开启时给稍后再试口径并排定冷却后
            // 重试（fix166），不与普通网络失败混同。
            if AccountStore.shared.isLibraryRateLimited {
                state = .error("网易云请求频繁，请稍后再试")
                scheduleSilentRetry(
                    after: AccountStore.shared.libraryRateLimitRemaining + 1,
                    request: LoadRequest(loggedIn: loggedIn, mode: mode,
                                         platform: platform),
                    isRateLimitRetry: true)
            } else {
                state = .error("网易云推荐暂时不可用，请检查网络后重试")
                if silentRetryCount < 3 {
                    scheduleSilentRetry(
                        after: Self.silentRetryDelays[silentRetryCount],
                        request: LoadRequest(loggedIn: loggedIn, mode: mode,
                                             platform: platform))
                }
            }
        } else {
            state = .loaded
        }
        finishSectionsIfSettled(generation: generation)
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
    private func scheduleDeferredExtras(generation: Int, sections: Set<HomeSection>,
                                        _ work: @escaping @MainActor () async -> Void) {
        deferredExtrasTask?.cancel()
        // 补充区启动时插入其分区 pending，各路落地时
        // 自行结算（removePending），不再整页二值。
        pendingSections.formUnion(sections)
        deferredExtrasTask = Task { @MainActor [weak self] in
            await work()
            guard let self, generation == self.loadGeneration else { return }
            // 补充区本轮已完整跑过（fix170）：TTL 完整性
            // 判定据此放行合法为空的分区。喜爱推荐仍
            // 在重试链或已落失败态时不标记落定
            // （fix181）：TTL 补拉判定继续认它缺补充
            // 区，切回首页仍可补拉，不被本轮空返回
            // 永久放行。
            if !self.pendingSections.contains(.likedSimilar),
               !self.likedSimilarFailed {
                self.deferredSettledRequest = self.activeRequest
            }
            self.surfacePartialFailureIfNeeded()
            if self.pendingSections.isEmpty {
                self.saveSnapshot()
                self.prefetchHomeCovers()
                self.finishSectionsIfSettled(generation: generation)
            }
            self.deferredExtrasTask = nil
        }
    }

    /// 补充区错峰启动（fix166）：各路以 300ms 间隔
    /// 依次起跑，把登录/刷新瞬间的并发请求峰摊平，
    /// 不与核心区五路同毫秒叠加；取消时直接放弃
    /// （新一轮加载已接管 pending 集合）。
    private func staggered(_ milliseconds: Int,
                           _ work: @MainActor () async -> Void) async {
        if milliseconds > 0 {
            try? await Task.sleep(for: .milliseconds(milliseconds))
        }
        guard !Task.isCancelled else { return }
        await work()
    }

    /// staggered 的失败计数版（LX 补充区用）：取消时
    /// 返回 0（新一轮已接管，不计本轮失败）。
    private func staggeredFailures(_ milliseconds: Int,
                                   _ work: @MainActor () async -> Int) async -> Int {
        if milliseconds > 0 {
            try? await Task.sleep(for: .milliseconds(milliseconds))
        }
        guard !Task.isCancelled else { return 0 }
        return await work()
    }

    /// 网易模式的下方分区：排行榜预览、每日推荐封面、雷达歌单、
    /// 红心相似推荐四路错峰并行，各路落地即赋值上屏。
    private func loadNetEaseDeferredExtras(loggedIn: Bool, variety: Bool, rotation: Int,
                                           generation: Int) async {
        // 登录态执行时复核（fix208）：与 LX 网易分支
        // 同口径，冷启动首轮未登录态启动时三路不按
        // 请求时登录态跳过，会话恢复后本轮直接跑。
        async let previews: Void = staggered(0) { await self.loadChartPreviews(generation: generation) }
        async let daily: Void = staggered(300) { await self.loadDailyFirstCover(platform: .wy, loggedIn: loggedIn || AccountStore.shared.isLoggedIn, variety: variety, generation: generation) }
        async let radar: Void = staggered(600) { await self.loadRadarIfLoggedIn(loggedIn: loggedIn || AccountStore.shared.isLoggedIn, generation: generation) }
        async let liked: Void = staggered(900) { await self.loadLikedSimilarIfLoggedIn(loggedIn: loggedIn || AccountStore.shared.isLoggedIn, rotation: rotation, generation: generation) }
        async let personal: Void = staggered(1200) { await self.loadPersonalPlaylists(generation: generation) }
        _ = await (previews, daily, radar, liked, personal)
    }

    /// 「你的专属推荐歌单」（fix170，fix173 改跟随当前
    /// 登录平台）：只拉当前平台的账号个性化歌单，
    /// 入口内按该平台会话判定适用性；无会话时板块
    /// 不出现。切平台时旧平台条目不保留兜底。
    private func loadPersonalPlaylists(generation: Int) async {
        defer { removePending(.personal, generation: generation) }
        let platform = personalPlatform
        let result = await LXCatalogService.personalRecommendedPlaylists(platform: platform)
        guard generation == loadGeneration else { return }
        personalApplicable = result.hasSession
        personalPlaylists = keptIfEmpty(
            Self.deduped(result.playlists.filter {
                $0.source == platform
                    && !NotInterestedStore.shared.isPlaylistFiltered(
                        platform: $0.source, id: $0.id)
            }, by: \.compositeKey),
            personalPlaylists.filter { $0.source == platform })
        // 拉到后为何没渲染的判据（fix176）：拉取数、
        // 落地数与货架重叠数同行落日志，真机可直接
        // 对照（旧口径重叠=拉取数时专属被整批滤空）。
        let shelfIDs: Set<String> = platform == .wy
            ? Set(recommendPlaylists.map { String($0.id) })
                .union(radarPlaylists.map { String($0.id) })
            : Set(lxRecommendPlaylists.map(\.id))
                .union(lxHotPlaylists.map(\.id))
        let overlap = personalPlaylists.filter { shelfIDs.contains($0.id) }.count
        DiagnosticLogStore.shared.append(
            level: .info, category: "推荐加载",
            message: "专属推荐歌单落地",
            detail: "platform=\(platform.rawValue) 拉取=\(result.playlists.count) 落地=\(personalPlaylists.count) 与货架重叠=\(overlap) 有会话=\(result.hasSession)",
            runCategory: .interface)
    }

    /// 每日推荐卡封面（fix170 平台绑定）：按当前平台
    /// 拉该平台官方每日推荐第一首的封面（网易云
    /// dailySongs / QQ 每日 30 首），刷新时传 afresh
    /// 让官方按新一轮口味重算。平台切换后旧平台的
    /// 每日曲目与封面先清掉，绝不串显。
    private func loadDailyFirstCover(platform: LXCatalogPlatform, loggedIn: Bool,
                                     variety: Bool, generation: Int) async {
        dailyRetryTask?.cancel()
        dailyRetryTask = nil
        if let previous = dailyPlatform, previous != platform {
            dailyTracks = []
            dailyFirstCover = nil
        }
        dailyPlatform = platform
        guard loggedIn else {
            removePending(.daily, generation: generation)
            return
        }
        // 首轮失败/空返回不再静默放弃（fix224）：
        // 冷启动插件会话恢复与 JS 队列拥塞期首轮
        // 拉取常抛错或回空，旧口径直接 return 后
        // 整段会话每日卡无封面、只能手动刷新恢复
        // （真机：冷启动每日卡封面加载不出来）。
        // 与喜爱推荐同口径排 2s/5s/12s 三轮自动
        // 重试，pending 在重试期间保持、落地结算。
        let daily = try? await LXCatalogService.dailyRecommendSongs(platform: platform, afresh: variety)
        guard generation == loadGeneration, !Task.isCancelled else {
            removePending(.daily, generation: generation)
            return
        }
        if let daily, !daily.isEmpty {
            landDaily(daily, platform: platform, variety: variety, generation: generation)
            return
        }
        scheduleDailyRetry(platform: platform, variety: variety,
                           generation: generation, attempt: 1)
    }

    /// 每日推荐落地（fix224）：封面与曲目同帧赋值，
    /// 数据到达即触发三卡封面预取（不再等补充区
    /// 全部落定才预热），pending 结算；重试落地时
    /// 补充区任务已结束则补存快照并落定分区齐段，
    /// 与喜爱推荐重试落地同口径。
    private func landDaily(_ daily: [Track], platform: LXCatalogPlatform,
                           variety: Bool, generation: Int) {
        guard generation == loadGeneration else { return }
        dailyFirstCover = daily.first?.album.picUrl
        dailyTracks = daily
        LXCatalogService.logSection(platform, page: "推荐", section: "每日推荐",
            endpoint: platform == .tx
                ? "插件 recommendations@1/getDailySongs（QQ 每日 30 首）"
                : "/api/v3/discovery/recommend/songs(afresh=\(variety ? 1 : 0))",
            count: daily.count)
        prefetchArrivedHeroCovers()
        removePending(.daily, generation: generation)
        if deferredExtrasTask == nil {
            saveSnapshot()
            deferredSettledRequest = activeRequest
            finishSectionsIfSettled(generation: generation)
        }
    }

    /// 每日推荐自动重试（fix224）：2s/5s/12s 三轮，
    /// 每轮执行时复核代次与平台登录态（会话中途
    /// 退出即结算 pending 停止）；耗尽保留现有
    /// 快照封面与曲目、落诊断行，不落失败态。
    private func scheduleDailyRetry(platform: LXCatalogPlatform, variety: Bool,
                                    generation: Int, attempt: Int) {
        guard generation == loadGeneration else { return }
        let delays: [Duration] = [.seconds(2), .seconds(5), .seconds(12)]
        guard attempt <= delays.count else {
            if (dailyFirstCover ?? "").isEmpty, platform == .wy {
                dailyFirstCover = recommendTracks.first?.album.picUrl
                    ?? recommendPlaylists.first?.coverURL
                    ?? lxRecommendPlaylists.first?.coverURL
            }
            DiagnosticLogStore.shared.append(
                level: .info, category: "推荐加载",
                message: "每日推荐重试耗尽·保留现有封面",
                detail: "platform=\(platform.rawValue) generation=\(generation)",
                runCategory: .interface)
            removePending(.daily, generation: generation)
            if deferredExtrasTask == nil {
                saveSnapshot()
                finishSectionsIfSettled(generation: generation)
            }
            return
        }
        let delaySeconds = [2, 5, 12][attempt - 1]
        DiagnosticLogStore.shared.append(
            level: .info, category: "推荐加载",
            message: "每日推荐未落地·排定重试",
            detail: "platform=\(platform.rawValue) attempt=\(attempt) delaySec=\(delaySeconds)",
            runCategory: .interface)
        dailyRetryTask?.cancel()
        dailyRetryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delays[attempt - 1])
            guard let self, !Task.isCancelled,
                  generation == self.loadGeneration else { return }
            let stillLoggedIn = platform == .tx
                ? QQMusicSessionStore.shared.isLoggedIn
                : AccountStore.shared.isLoggedIn
            guard stillLoggedIn, self.dailyPlatform == platform else {
                self.removePending(.daily, generation: generation)
                return
            }
            let daily = try? await LXCatalogService.dailyRecommendSongs(platform: platform, afresh: variety)
            guard generation == self.loadGeneration, !Task.isCancelled else { return }
            if let daily, !daily.isEmpty {
                self.landDaily(daily, platform: platform, variety: variety, generation: generation)
            } else {
                self.scheduleDailyRetry(platform: platform, variety: variety,
                                        generation: generation, attempt: attempt + 1)
            }
        }
    }

    /// 三卡与喜爱行封面到达即预取（fix224）：每日/
    /// 喜爱数据落地时立即预热对应显示档（每日大卡
    /// 1024、喜爱行 160、心动/漫游首图 512），不
    /// 等补充区全部落定后 prefetchHomeCovers 才
    /// 触发；档位与 prefetchHomeCovers 同口径，
    /// 预取与显示共用同一 resize 路径。
    private func prefetchArrivedHeroCovers() {
        if let dailyFirstCover, let url = dailyFirstCover.resizedImageURL(1024) {
            ImageCache.prefetch(urls: [url], maxPixelSize: 1024)
        }
        var trackURLs: [URL] = []
        trackURLs += likedSimilarTracks.prefix(12).compactMap { $0.album.picUrl?.resizedImageURL(160) }
        trackURLs += lxLikedSimilarTracks.prefix(12).compactMap { $0.album.picUrl?.resizedImageURL(160) }
        ImageCache.prefetch(urls: trackURLs, maxPixelSize: 160)
        var heroURLs: [URL] = []
        if let url = likedSimilarTracks.first?.album.picUrl?.resizedImageURL(512) {
            heroURLs.append(url)
        }
        if let url = lxLikedSimilarTracks.first?.album.picUrl?.resizedImageURL(512) {
            heroURLs.append(url)
        }
        if let url = recommendTracks.first?.album.picUrl?.resizedImageURL(512) {
            heroURLs.append(url)
        }
        ImageCache.prefetch(urls: heroURLs, maxPixelSize: 512)
    }

    /// Full daily-recommend set for hero-card playback: returns the
    /// already-loaded tracks of the active platform, fetching
    /// once when the snapshot path left them empty.
    func dailyTracksForPlayback() async -> [Track] {
        if dailyPlatform != activePlatform {
            dailyTracks = []
            dailyFirstCover = nil
            dailyPlatform = activePlatform
        }
        if !dailyTracks.isEmpty { return dailyTracks }
        let fetched = (try? await LXCatalogService.dailyRecommendSongs(platform: activePlatform)) ?? []
        if !fetched.isEmpty {
            dailyTracks = fetched
            dailyFirstCover = fetched.first?.album.picUrl
            prefetchArrivedHeroCovers()
        }
        return fetched
    }

    private func loadRadarIfLoggedIn(loggedIn: Bool, generation: Int) async {
        defer { removePending(.radar, generation: generation) }
        guard loggedIn else { return }
        await loadRadarPlaylists(generation: generation)
    }

    private func loadLikedSimilarIfLoggedIn(loggedIn: Bool, rotation: Int, generation: Int) async {
        guard loggedIn else {
            removePending(.likedSimilar, generation: generation)
            return
        }
        likedRotation = rotation
        let outcome = await loadLikedSimilarTracks(rotation: rotation, generation: generation)
        settleLikedOutcome(outcome, generation: generation) { [weak self] in
            guard let self else { return .starved }
            return await self.loadLikedSimilarTracks(
                rotation: rotation, generation: generation)
        }
    }

    /// 喜爱推荐拉取结局结算（fix181）：landed 与
    /// legitEmpty 正常落定；starved 不落定——保
    /// pending 占位排自动重试（fix208 起 2s/5s/
    /// 12s 共三轮），耗尽落失败态由板块给重试
    /// 入口，资料库未落地时另挂落地补触发。
    /// 重试落地后补存快照并标记补充区落定。
    private func settleLikedOutcome(
        _ outcome: LikedFetchOutcome, generation: Int,
        retry: @escaping @MainActor () async -> LikedFetchOutcome
    ) {
        guard generation == loadGeneration else { return }
        switch outcome {
        case .landed, .legitEmpty:
            likedSimilarFailed = false
            likedRetryCount = 0
            likedRetryTask = nil
            // 喜爱数据到达即预热行封面与心动首图
            // （fix224），不等补充区全部落定。
            prefetchArrivedHeroCovers()
            removePending(.likedSimilar, generation: generation)
            if deferredExtrasTask == nil {
                // 重试落地补存快照（fix181 复核必挂
                // 4）：removePending 后再存，合法为空
                // 的清零真正落盘，不让磁盘旧曲目下次
                // 冷启动复活又被 TTL 抑制纠正。
                saveSnapshot()
                deferredSettledRequest = activeRequest
            }
        case .starved:
            scheduleLikedRetry(generation: generation, retry: retry)
        }
    }

    private func scheduleLikedRetry(
        generation: Int,
        retry: @escaping @MainActor () async -> LikedFetchOutcome
    ) {
        guard generation == loadGeneration else { return }
        guard likedRetryCount < 3 else {
            likedSimilarFailed = true
            likedRetryTask = nil
            removePending(.likedSimilar, generation: generation)
            DiagnosticLogStore.shared.append(
                level: .info, category: "推荐加载",
                message: "喜爱推荐重试耗尽·落失败态",
                detail: "generation=\(generation)", runCategory: .interface)
            // 资料库落地补触发（fix208）：耗尽时红心
            // ID 仍未落地（限流冷却 60 秒等长窗口，
            // 真机日志 17:05 冷启动即此形态）则挂
            // 有界等待，资料库一落地自动重跑一轮，
            // 不把恢复留给用户点重试或切 tab。
            if !AccountStore.shared.likedIDsLoaded {
                likedRetryTask = Task { @MainActor [weak self] in
                    let loaded = await AccountStore.shared.awaitLikedIDsLoaded(timeout: .seconds(120))
                    guard let self, loaded,
                          generation == self.loadGeneration,
                          self.likedSimilarFailed else { return }
                    DiagnosticLogStore.shared.append(
                        level: .info, category: "推荐加载",
                        message: "喜爱推荐资料库落地·自动补触发",
                        detail: "generation=\(generation)", runCategory: .interface)
                    self.retryLikedSimilar()
                }
            }
            return
        }
        likedRetryCount += 1
        // 三轮退避（fix208）：冷启动插件队列拥塞时
        // 两轮 2s/5s 窗口不够，第三轮 12s 覆盖
        // 会话恢复与队列排空的常见时长。
        let delaySeconds = [2, 5, 12][likedRetryCount - 1]
        let delay: Duration = .seconds(delaySeconds)
        pendingSections.insert(.likedSimilar)
        DiagnosticLogStore.shared.append(
            level: .info, category: "推荐加载",
            message: "喜爱推荐未落地·排定重试",
            detail: "attempt=\(likedRetryCount) delaySec=\(delaySeconds)",
            runCategory: .interface)
        likedRetryTask?.cancel()
        likedRetryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled,
                  generation == self.loadGeneration else { return }
            let outcome = await retry()
            guard generation == self.loadGeneration else { return }
            self.settleLikedOutcome(outcome, generation: generation, retry: retry)
        }
    }

    /// 喜爱推荐失败态重试入口（fix181）：清失败态
    /// 与计数，按当前平台重跑一轮拉取并重新进入
    /// 自动重试链；pending 占位在拉取期间顶住。
    func retryLikedSimilar() {
        guard likedSimilarFailed else { return }
        likedSimilarFailed = false
        likedRetryCount = 0
        let generation = loadGeneration
        pendingSections.insert(.likedSimilar)
        likedRetryTask?.cancel()
        likedRetryTask = Task { @MainActor [weak self] in
            guard let self, generation == self.loadGeneration else { return }
            let outcome: LikedFetchOutcome
            if self.activeMode == .netease || self.activePlatform == .wy {
                let rotation = self.likedRotation
                outcome = await self.loadLikedSimilarTracks(
                    rotation: rotation, generation: generation)
                guard generation == self.loadGeneration else { return }
                self.settleLikedOutcome(outcome, generation: generation) { [weak self] in
                    guard let self else { return .starved }
                    return await self.loadLikedSimilarTracks(
                        rotation: rotation, generation: generation)
                }
            } else {
                let platform = self.activePlatform
                let rotation = self.lxLikedRotation
                outcome = await self.loadLXLikedSimilar(
                    platform: platform, rotation: rotation,
                    generation: generation)
                guard generation == self.loadGeneration else { return }
                self.settleLikedOutcome(outcome, generation: generation) { [weak self] in
                    guard let self else { return .starved }
                    return await self.loadLXLikedSimilar(
                        platform: platform, rotation: rotation,
                        generation: generation)
                }
            }
        }
    }

    /// LX 网易平台的实时推荐歌曲：官方热歌榜窗口轮换（offset 推进），
    /// 不再本地洗牌同一批前 30 首。非网易平台直接返回空。
    private func fetchWYLiveTracks(platform: LXCatalogPlatform, rotation: Int) async -> [Track] {
        guard platform == .wy else { return [] }
        return (try? await LXCatalogService.hotSongs(platform: .wy, limit: 30, offset: rotation * 30))?
            .map { $0.normalizedForLXPlayback() } ?? []
    }

    /// 新碟上架：刷新时用官方 offset 分页取下一批，偏移批为空
    /// （已翻过最新一页）时退回第一批，不让分区消失。
    private func fetchNewAlbums(variety: Bool, rotation: Int) async -> [AlbumSummary] {
        let offset = variety ? (rotation * 20) % 40 : 0
        let albums = (try? await LXCatalogService.newAlbums(platform: .wy, limit: 20, offset: offset)) ?? []
        if albums.isEmpty, offset > 0 {
            return (try? await LXCatalogService.newAlbums(platform: .wy, limit: 20, offset: 0)) ?? []
        }
        return albums
    }

    func reload(loggedIn: Bool, mode: HomeRecommendationMode,
                platform: LXCatalogPlatform, silentRetry: Bool = false) async {
        if !silentRetry {
            // 手动刷新重置静默重试链（fix166）。
            silentRetryTask?.cancel()
            silentRetryTask = nil
            silentRetryCount = 0
        }
        if let activeRequest {
            recommendationCache.invalidate(cacheKey(for: activeRequest))
        }
        loadGeneration += 1
        loadTask?.cancel()
        loadTask = nil
        deferredExtrasTask?.cancel()
        deferredExtrasTask = nil
        backfillTask?.cancel()
        backfillTask = nil
        resumeAllLXToplistsWaiters()
        wantsVariety = true
        refreshGeneration += 1
        // 下拉刷新不清空页面：旧内容保持上屏，新数据逐区落地
        // 替换（官方换批口径不变）；整轮失败时回滚到这份快照。
        // 请求键变化（切平台后刷新）时旧内容属于旧来源，仍清空。
        let request = LoadRequest(loggedIn: loggedIn, mode: mode, platform: platform)
        if activeRequest == request, hasDisplayedContent {
            refreshFallback = makeSnapshot()
        } else {
            refreshFallback = nil
            activeRequest = nil
            resetContent()
            state = .idle
        }
        lastLoadedAt = nil
        forceNextLoad = true
        await load(loggedIn: loggedIn, mode: mode, platform: platform)
    }

    /// 下拉刷新专用：启动一轮 reload，转圈等核心分区
    /// 齐或 2s 预算（本轮已有核心分区发布时）；慢分区
    /// 不取消，继续后台落地逐区替换占位。
    func reloadForRefresh(loggedIn: Bool, mode: HomeRecommendationMode,
                          platform: LXCatalogPlatform) async {
        let generationBefore = loadGeneration
        let task = Task { @MainActor [weak self] in
            await self?.reload(loggedIn: loggedIn, mode: mode, platform: platform)
        }
        await waitForCoreSettled(afterGeneration: generationBefore, budget: .seconds(2))
        _ = task  // 不取消：慢分区后台继续
    }

    private func waitForCoreSettled(afterGeneration: Int, budget: Duration) async {
        if loadGeneration > afterGeneration, !corePending { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            coreSettleWaiters.append(CoreSettleWaiter(
                afterGeneration: afterGeneration,
                continuation: continuation, budgetExpired: false))
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: budget)
                self?.expireCoreSettleBudget(afterGeneration: afterGeneration)
            }
        }
    }

    private func loadRadarPlaylists(generation: Int) async {
        // 雷达列表经目录入口取得（阶段4插件单路）：
        // 插件 radarPlaylists 直供列表，无插件回空、
        // 分区不出现；标题与副标题的拆分在入口内
        // 完成，页面只消费列表。
        let fresh = await LXCatalogService.radarPlaylists(platform: .wy)
        // 后台补齐期间用户可能已切平台/刷新：旧代次的雷达不落地。
        guard generation == loadGeneration else { return }
        // 显式标注结果与闭包返回类型（#123 推断教训，
        // 与改造前同口径），标注后推断无歧义。
        let freshRadar: [RadarPlaylist] = fresh.compactMap { item -> RadarPlaylist? in
            guard !NotInterestedStore.shared.isPlaylistFiltered(
                platform: .wy, id: String(item.id)) else { return nil }
            return RadarPlaylist(id: item.id, title: item.title,
                                 subtitle: item.subtitle, coverURL: item.coverURL)
        }
        radarPlaylists = keptIfEmpty(Self.dedupedByID(freshRadar), radarPlaylists)
        LXCatalogService.logSection(.wy, page: "推荐", section: "雷达歌单",
            endpoint: "/api/v6/playlist/detail(官方雷达歌单id)", count: radarPlaylists.count)
    }

    /// 官方四榜排最前（分页区靠它取榜），其余榜单随后补齐到 12 个，
    /// 避免官方榜被接口返回顺序截掉。
    /// 纯函数（只读 Sendable 常量 officialChartIDs），标
    /// nonisolated 供 TaskGroup 子任务直接调用（#107 并发
    /// 拉取在非 MainActor 上下文排序，Swift 6 不允许跨
    /// 隔离调用 MainActor 静态方法）。
    nonisolated static func orderedToplists(_ all: [ToplistItem]) -> [ToplistItem] {
        let official = officialChartIDs.compactMap { id in all.first { $0.id == id } }
        let rest = dedupedByID(all.filter { !officialChartIDs.contains($0.id) })
        return Array((official + rest).prefix(12))
    }

    /// LX 网易分支补拉网易模式同款分区数据：官方榜 + 前 3 首
    /// 预览、推荐歌单、雷达歌单、红心相似推荐。
    private func loadNetEaseHomeExtras(loggedIn: Bool, variety: Bool, rotation: Int,
                                       generation: Int) async {
        // 六路补充（预览/雷达/红心/每日/新碟/歌手）与
        // 歌单/榜单组并行：async let 在组之前启动，组
        // 排空后统一 await，不再等歌单/榜单回来才启动。
        // 登录态执行时复核（fix208）：冷启动首轮
        // load 可能在插件会话恢复完成前以未登录态
        // 启动（bootstrap 先行返回），雷达/每日/喜爱
        // 三路若按请求时登录态跳过，要等登录态翻转
        // 触发第二轮才出数（真机日志首轮三路全缺、
        // 第二轮排队约 11 秒）。错峰闭包执行时读
        // 实时登录态，会话已恢复即本轮直接跑。
        async let previews: Void = staggered(0) { await self.loadChartPreviews(generation: generation) }
        async let radar: Void = staggered(300) { await self.loadRadarIfLoggedIn(loggedIn: loggedIn || AccountStore.shared.isLoggedIn, generation: generation) }
        async let liked: Void = staggered(600) { await self.loadLikedSimilarIfLoggedIn(loggedIn: loggedIn || AccountStore.shared.isLoggedIn, rotation: rotation, generation: generation) }
        async let daily: Void = staggered(900) { await self.loadDailyFirstCover(platform: .wy, loggedIn: loggedIn || AccountStore.shared.isLoggedIn, variety: variety, generation: generation) }
        async let albums: Void = staggered(1200) { await self.loadNewAlbumsExtra(variety: variety, rotation: rotation, generation: generation) }
        async let artists: Void = staggered(1500) { await self.loadTopArtistsExtra(variety: variety, rotation: rotation, generation: generation) }
        async let personal: Void = staggered(1800) { await self.loadPersonalPlaylists(generation: generation) }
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
                let charts = (try? await LXCatalogService.toplists(platform: .wy, bypassCache: variety)) ?? []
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
                    recommendPlaylists = keptIfEmpty(Self.dedupedByID(playlists.filter {
                        !NotInterestedStore.shared.isPlaylistFiltered(
                            platform: .wy, id: String($0.id))
                    }), recommendPlaylists)
                    removePending(.playlists, generation: generation)
                case .toplists(let charts):
                    toplists = keptIfEmpty(
                        applyPreviewRows(Self.dedupedByID(charts), previews: chartPreviews, overwrite: false),
                        toplists)
                    LXCatalogService.logSection(.wy, page: "推荐", section: "官方排行榜",
                        endpoint: "/api/toplist", count: toplists.count)
                    removePending(.toplists, generation: generation)
                }
                markCoreReadyIfNeeded()
            }
        }
        guard generation == loadGeneration else { return }
        // 六路已在组之前启动，此处统一 await 收尾；各路
        // 落地即赋值上屏，不再串行排队。LX 网易分支与
        // 网易模式同口径：每日推荐、新碟上架与热门歌手
        // 一并补齐（发现页三区靠它们供数）。
        _ = await (previews, radar, liked, daily, albums, artists, personal)
    }

    private func loadNewAlbumsExtra(variety: Bool, rotation: Int, generation: Int) async {
        defer { removePending(.albums, generation: generation) }
        let albums = await fetchNewAlbums(variety: variety, rotation: rotation)
        guard generation == loadGeneration else { return }
        newAlbums = keptIfEmpty(Self.dedupedByID(albums), newAlbums)
    }

    private func loadTopArtistsExtra(variety: Bool, rotation: Int, generation: Int) async {
        defer { removePending(.artists, generation: generation) }
        let artists = (try? await LXCatalogService.topArtists(platform: .wy, limit: 30)) ?? []
        guard generation == loadGeneration else { return }
        topArtists = keptIfEmpty(
            Self.dedupedByID(LXCatalogService.rotatedWindow(artists, start: rotation * 10, take: 15)), topArtists)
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
        async let chartFailures = loadLXChartExtrasGated(platform: platform, rotation: rotation,
                                                         generation: generation)
        async let hotFailures = staggeredFailures(300) {
            await self.loadLXHotPlaylists(platform: platform, rotation: rotation,
                                          generation: generation)
        }
        async let albumsArtists: Void = staggered(600) { await self.loadLXAlbumsAndArtists(platform: platform, rotation: rotation, generation: generation) }
        async let likedSimilar: Void = staggered(900) { await self.loadLXLikedSimilarSettled(platform: platform, rotation: rotation, generation: generation) }
        // 每日推荐随平台绑定（fix170）：QQ 平台拉 QQ
        // 官方每日 30 首（登录门为 QQ 会话），其余
        // LX 平台无官方每日推荐、不进 pending。
        async let daily: Void = staggered(1050) {
            if platform == .tx {
                await self.loadDailyFirstCover(
                    platform: .tx, loggedIn: QQMusicSessionStore.shared.isLoggedIn,
                    variety: variety, generation: generation)
            }
        }
        async let personal: Void = staggered(1200) { await self.loadPersonalPlaylists(generation: generation) }
        let failures = await chartFailures + hotFailures
        _ = await (albumsArtists, likedSimilar, daily, personal)
        guard generation == loadGeneration else { return }

        // 分区失败静默重试（fix166）：有内容上屏时不报
        // 失败态，后台重试；耗尽才给中性提示。
        if failures > 0 || refreshPartialFailure {
            if hasDisplayedContent, silentRetryCount < 3 {
                scheduleSilentRetry(
                    after: Self.silentRetryDelays[silentRetryCount],
                    request: activeRequest)
                lxSectionError = nil
            } else {
                lxSectionError = "已保留上次内容，网络恢复后将自动更新"
            }
        } else {
            lxSectionError = nil
        }
    }

    /// 排行榜预览一路依赖 lxToplists：等核心 .toplists
    /// 落地信号后才跑（信号在核心组 .toplists 落地处
    /// 触发）；其余三路无依赖、已在 loadLXHomeExtras
    /// 内直接并行。
    private func loadLXChartExtrasGated(platform: LXCatalogPlatform, rotation: Int,
                                        generation: Int) async -> Int {
        await waitForLXToplists(generation: generation)
        guard generation == loadGeneration else {
            removePending(.chartPreviews, generation: generation)
            return 0
        }
        return await loadLXChartExtras(platform: platform, rotation: rotation,
                                       generation: generation)
    }

    /// 官方排行榜预览 + 新歌速递：取前 5 个官方榜，并确保
    /// 「新歌」榜在拉取集合里（新歌速递靠它供数，榜单排序
    /// 不保证它在前 6）。预览取前 5 首（发现页榜单卡展示
    /// 5 行）；新歌速递刷新时在新歌榜内窗口轮换，避免
    /// 永远是榜首那 8 首。
    /// 返回失败计数（0/1），供整页分区失败提示汇总。
    private func loadLXChartExtras(platform: LXCatalogPlatform, rotation: Int,
                                   generation: Int) async -> Int {
        defer { removePending(.chartPreviews, generation: generation) }
        var charts = Array(lxToplists.prefix(5))
        if let newSongChart = lxToplists.first(where: { $0.name.contains("新歌") }),
           !charts.contains(where: { $0.id == newSongChart.id }) {
            charts.append(newSongChart)
        }
        guard generation == loadGeneration else { return 0 }
        guard !charts.isEmpty else {
            // 榜单源本轮为空：保留已有预览/新歌速递（#123），
            // 不整区清空。无插件时例外（阶段4）：旧
            // 预览不保留冒充可用，分区收起。
            if !platform.isPluginAvailable {
                lxChartPreviews = [:]
                lxNewSongs = []
                lxNewSongsFromChart = false
                return 0
            }
            if !lxChartPreviews.isEmpty || !lxNewSongs.isEmpty {
                refreshPartialFailure = true
            }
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
        if fetched.isEmpty {
            if !platform.isPluginAvailable {
                lxChartPreviews = [:]
                lxNewSongs = []
                lxNewSongsFromChart = false
                return 1
            }
            if !lxChartPreviews.isEmpty || !lxNewSongs.isEmpty {
                refreshPartialFailure = true
            }
            return 1
        }
        // 预览逐榜合并：本轮缺失的榜保留旧预览，不整区消失。
        lxChartPreviews = lxChartPreviews.merging(
            fetched.mapValues { Array($0.prefix(Self.chartPreviewCount)) }) { _, new in new }
        LXCatalogService.logSection(platform, page: "推荐", section: "排行榜预览",
            endpoint: "musicToplist.ToplistInfoServer/GetDetail",
            count: fetched.values.reduce(0) { $0 + min($1.count, Self.chartPreviewCount) })
        if let newSongChart = charts.first(where: { $0.name.contains("新歌") }),
           let tracks = fetched[newSongChart.id], !tracks.isEmpty {
            lxNewSongs = LXCatalogService.rotatedWindow(
                tracks, start: rotation * 8, take: 8)
            lxNewSongsFromChart = true
            LXCatalogService.logSection(platform, page: "推荐", section: "新歌速递",
                endpoint: "官方新歌榜(\(newSongChart.name))", count: lxNewSongs.count)
        } else if lxNewSongs.isEmpty {
            lxNewSongsFromChart = false
        }
        // 新歌榜本轮无数据时保留旧速递（#123），不清空。
        return fetched.isEmpty ? 1 : 0
    }

    /// 最新歌单（雷达等价位）：刷新时按代次推进官方分页
    /// （1→5 轮换），不再只在第 1/2 页之间来回。
    /// 返回失败计数（0/1），供整页分区失败提示汇总。
    private func loadLXHotPlaylists(platform: LXCatalogPlatform, rotation: Int,
                                    generation: Int) async -> Int {
        defer { removePending(.radar, generation: generation) }
        let hotPage = 1 + (rotation % 5)
        var failures = 0
        var playlists: [LXPlaylistSummary] = []
        do {
            playlists = try await LXCatalogService.sortedSonglists(
                platform: platform, category: "最新", page: hotPage, limit: 12)
        } catch {
            failures = 1
            // 无插件时不保留旧歌单（阶段4）：清旧值
            // 走空态，keptIfEmpty 不再兜底。
            if !platform.isPluginAvailable {
                lxHotPlaylists = []
            }
        }
        guard generation == loadGeneration else { return 0 }
        lxHotPlaylists = keptIfEmpty(Self.deduped(playlists.filter {
            !NotInterestedStore.shared.isPlaylistFiltered(platform: $0.source, id: $0.id)
        }, by: \.compositeKey), lxHotPlaylists)
        LXCatalogService.logSection(platform, page: "推荐", section: "最新歌单",
            endpoint: "playlist.PlayListPlazaServer/get_playlist_by_tag(order=2,page=\(hotPage))",
            count: lxHotPlaylists.count)
        return failures
    }

    /// 新碟上架（QQ 官方新碟接口，sin 轮换）与推荐歌手
    /// （官方歌手列表，sin/窗口轮换）并行拉。
    private func loadLXAlbumsAndArtists(platform: LXCatalogPlatform, rotation: Int,
                                        generation: Int) async {
        defer {
            removePending(.albums, generation: generation)
            removePending(.artists, generation: generation)
        }
        async let albumsTask = LXCatalogService.newAlbums(
            platform: platform, limit: 12, generation: rotation)
        async let artistsTask = LXCatalogService.hotArtists(
            platform: platform, limit: 12, generation: rotation)
        let albums = await albumsTask
        var artists = await artistsTask
        guard generation == loadGeneration else { return }
        lxNewAlbums = keptIfEmpty(Self.dedupedByID(albums), lxNewAlbums)
        if artists.isEmpty {
            // 官方歌手列表为空时：从本轮官方推荐歌曲的
            // 歌手派生，数据仍是该平台真实目录。
            artists = Self.derivedArtists(from: recommendTracks, platform: platform)
            LXCatalogService.logSection(platform, page: "推荐", section: "推荐歌手",
                endpoint: "无官方接口,派生自官方推荐歌曲歌手", count: artists.count)
        }
        lxHotArtists = keptIfEmpty(Self.dedupedByID(artists), lxHotArtists)
    }

    /// 红心相似推荐：本地红心歌曲（该平台）的歌手种子搜索汇总，
    /// 刷新时轮换种子与搜索页码（见 LXCatalogService）。
    private func loadLXLikedSimilarSettled(platform: LXCatalogPlatform, rotation: Int,
                                           generation: Int) async {
        let outcome = await loadLXLikedSimilar(
            platform: platform, rotation: rotation, generation: generation)
        settleLikedOutcome(outcome, generation: generation) { [weak self] in
            guard let self else { return .starved }
            return await self.loadLXLikedSimilar(
                platform: platform, rotation: rotation, generation: generation)
        }
    }

    private func loadLXLikedSimilar(platform: LXCatalogPlatform, rotation: Int,
                                    generation: Int) async -> LikedFetchOutcome {
        let seeds = FavoritesStore.shared.tracks.filter { ($0.source ?? "") == platform.rawValue }
        if seeds.isEmpty, !FavoritesStore.shared.isLoaded {
            // 本地收藏仍在后台解码（fix181）：读到的
            // 空种子不可作「无红心」判据，走重试链
            // 等解码落地（QQ 冷启动同口径）。
            return .starved
        }
        let tracks = seeds.isEmpty
            ? []
            : await LXCatalogService.likedSimilarTracks(
                platform: platform, seeds: seeds, generation: rotation)
        guard generation == loadGeneration else { return .starved }
        lxLikedRotation = rotation
        // 推荐理由只写能如实归属的：与某首本地红心种子同歌手时
        // 写「因为你红心了《种子》」，归属不了的不写。
        var reasons: [String: String] = [:]
        for track in tracks {
            let names = Set(track.artists.map(\.name))
            if let seed = seeds.first(where: { seed in
                seed.artists.contains { names.contains($0.name) }
            }) {
                reasons[track.playbackKey] = "因为你红心了《\(seed.name)》"
            }
        }
        if tracks.isEmpty, !seeds.isEmpty, !lxLikedSimilarTracks.isEmpty {
            // 有种子却取到空：保留旧推荐（#123）；种子为空
            // 是合法清零，正常赋值为空。
            refreshPartialFailure = true
            return .landed
        }
        if tracks.isEmpty, !seeds.isEmpty {
            // 有种子却取到空且无旧内容可保（fix181）：
            // 插件会话未就绪/接口空返回都落这里，不当
            // 合法为空落定，走自动重试链。
            return .starved
        }
        lxLikedSimilarTracks = NotInterestedStore.shared.filterTracks(tracks)
        likedSimilarSeedNames = reasons
        return seeds.isEmpty ? .legitEmpty : .landed
    }

    private static func derivedArtists(from tracks: [Track], platform: LXCatalogPlatform) -> [LXCatalogService.LXArtistSummary] {
        var seen: Set<String> = []
        var result: [LXCatalogService.LXArtistSummary] = []
        for track in tracks {
            for artist in track.artists where !artist.name.isEmpty {
                guard seen.insert(artist.name).inserted else { continue }
                result.append(LXCatalogService.LXArtistSummary(
                    id: "name:\(artist.name)",
                    name: artist.name,
                    avatarURL: artist.picUrl ?? track.album.picUrl,
                    source: platform))
                if result.count >= 12 { return result }
            }
        }
        return result
    }

    /// 官方四榜各拉前 5 首真实歌曲（ToplistItem 自带的预览
    /// 只有歌名/歌手字符串，没有封面也不能播）。
    static let chartPreviewCount = 5

    private func loadChartPreviews(generation: Int) async {
        defer { removePending(.chartPreviews, generation: generation) }
        // 四榜 ID 为常量，预览与榜单列表无数据依赖：与
        // 核心区并行拉取，不等 toplists 落地（原实现
        // 过滤 toplists.contains 使预览起点被最慢核心
        // 分区挡住）。
        let ids = Self.officialChartIDs
        let need = Self.chartPreviewCount
        var fetched = await LXCatalogService.toplistPreviews(ids: ids)
        // 插件无 getToplistPreview 能力或某榜返回不足 5 首：
        // 回退全量详情截取路逐榜补齐（原 TaskGroup 代码
        // 保留作回退）。
        let incompleteIDs = ids.filter { (fetched[$0]?.count ?? 0) < need }
        if !incompleteIDs.isEmpty {
            let filled = await withTaskGroup(of: (Int, [Track]).self) { group in
                for id in incompleteIDs {
                    group.addTask {
                        (id, (try? await LXCatalogService.playlistPreview(platform: .wy, id: id, limit: need)) ?? [])
                    }
                }
                var byID: [Int: [Track]] = [:]
                for await (id, tracks) in group where !tracks.isEmpty {
                    byID[id] = tracks
                }
                return byID
            }
            for (id, tracks) in filled where tracks.count > (fetched[id]?.count ?? 0) {
                fetched[id] = tracks
            }
        }
        guard generation == loadGeneration else { return }
        let previews = fetched.mapValues { Array($0.prefix(need)) }
        if previews.isEmpty, !chartPreviews.isEmpty {
            refreshPartialFailure = true
        } else {
            // 逐榜合并：本轮缺失的榜保留旧预览。
            chartPreviews = chartPreviews.merging(previews) { _, new in new }
            // 同步回填榜单列表页的前三行小字（与内置路
            // /api/toplist 自带预览行同口径），其余榜单
            // 的预览行由 backfillToplistPreviewRows
            // 后台补齐；榜单后落地时在赋值处同样回填。
            toplists = applyPreviewRows(toplists, previews: previews, overwrite: true)
        }
        LXCatalogService.logSection(.wy, page: "推荐", section: "排行榜预览",
            endpoint: "coda.charts@1/getToplistPreview(官方四榜)",
            count: previews.values.reduce(0) { $0 + $1.count })
    }

    /// 「根据你喜爱的歌曲为你推荐」：取红心歌曲走官方相似
    /// 歌曲接口，汇总去重、剔除已红心的，封顶 12 首。
    /// simiSong 服务端恒 offset=0 固定窗口（fix166）：
    /// 不再传 offset>0（旧 offset=5/10 切片在窗口
    /// ≤ offset 时整批为 0，build-165 日志 count=0）。
    /// 每次下拉刷新逐批出新（fix167）：种子顺序按
    /// 「避开最近 3 批种子」重排、批内旋转步长与
    /// 窗口长度互质推进、合并优先取上一批未展示过
    /// 的候选（不足才回填）。第一窗种子合并不足
    /// 12 首且还有未用种子时，轮换下一窗种子补齐；
    /// 全部列表页可继续加载更多。没有红心歌曲时
    /// 保持空，分区不出现。
    private func loadLikedSimilarTracks(rotation: Int, generation: Int) async -> LikedFetchOutcome {
        var liked = AccountStore.shared.likedTrackIDs
        if !AccountStore.shared.likedIDsLoaded {
            // 资料先行恢复（fix168）下 bootstrap 在
            // 资料落地即返回、红心 ID 在后台续拉
            // （fix181）：等资料库真正落地再判定，
            // 不把「还没拉到」当「没有红心」清零
            // 分区。换号后旧账号红心仍在内存、落地
            // 标记已重置（复核必挂 3）：只要未落地
            // 就等，未成功落地一律走重试链，不拿
            // 旧账号种子拉取落定、不清旧内容、不标
            // 耗尽。
            let loaded = await AccountStore.shared.awaitLikedIDsLoaded()
            guard generation == loadGeneration else { return .starved }
            guard loaded else { return .starved }
            liked = AccountStore.shared.likedTrackIDs
        }
        if liked.isEmpty {
            // 假空交叉验证（fix208）：红心 ID 已标记
            // 落地却为空集时，先与同轮资料库的红心
            // 歌单曲目数和本地红心对账——插件冷启动
            // 会话未热时 likedSongs 可成功返回空集，
            // 直接按「无红心」落定会让分区整段会话
            // 缺席且快照存空、每次冷启动复现。
            let likedListCount = AccountStore.shared.userPlaylists
                .first(where: \.isLikedSongsList)?.trackCount ?? 0
            if likedListCount > 0 {
                // 云端红心歌单明示有曲目而 ID 集为空：
                // 矛盾即假空，强制重拉资料库后重读
                // 一次；重读仍空则走重试链（重试时已
                // 过 force 的 2 秒下限，能拿到新拉取）。
                await AccountStore.shared.refreshLibrary(force: true)
                guard generation == loadGeneration else { return .starved }
                liked = AccountStore.shared.likedTrackIDs
                if liked.isEmpty {
                    DiagnosticLogStore.shared.append(
                        level: .info, category: "网易云推荐",
                        message: "喜爱推荐红心ID假空·重拉仍空走重试",
                        detail: "likedListCount=\(likedListCount)",
                        runCategory: .network)
                    return .starved
                }
            }
            if liked.isEmpty {
                // 本地红心种子兜底（fix208）：云端 ID
                // 集为空但本地收藏有网易红心时，以
                // 本地红心作种子继续取数——本地红心
                // 本就是用户红心，推荐理由归属如实。
                let localSeeds = FavoritesStore.shared.tracks.filter {
                    ($0.source ?? "") == LXCatalogPlatform.wy.rawValue && $0.id > 0
                }.map(\.id)
                if !localSeeds.isEmpty {
                    liked = Set(localSeeds)
                    DiagnosticLogStore.shared.append(
                        level: .info, category: "网易云推荐",
                        message: "喜爱推荐红心ID为空·本地红心种子兜底",
                        detail: "seeds=\(localSeeds.count) likedListCount=\(likedListCount)",
                        runCategory: .network)
                }
            }
        }
        guard !liked.isEmpty else {
            // 合法为空落定行（fix208）：交叉验证全空
            // 才清零分区，日志留判据供真机对账。
            DiagnosticLogStore.shared.append(
                level: .info, category: "网易云推荐",
                message: "喜爱推荐合法为空·无红心种子",
                detail: "likedListCount=\(AccountStore.shared.userPlaylists.first(where: \.isLikedSongsList)?.trackCount ?? 0)",
                runCategory: .network)
            likedSimilarTracks = []
            likedSimilarSeedNames = [:]
            likedSimilarSeedCursor = 0
            likedSimilarShownIDs = []
            likedSimilarSeedOrder = []
            likedSimilarPreviousShownIDs = []
            likedSimilarExhausted = true
            return .legitEmpty
        }
        // 种子顺序（fix167）：种子池先按刷新代次轮换，
        // 再把最近 3 批用过的种子沉到队尾——连续下拉
        // 每批种子互不重叠（池子够大时），池子不足
        // 18 颗时靠批内旋转与未展示优先保证出新。
        let pool = likedSimilarSeedPool(liked: liked)
        let recent = Set(likedSimilarRecentSeeds)
        let rotated = LXCatalogService.rotatedWindow(
            pool, start: rotation * 6, take: pool.count)
        let order = rotated.filter { !recent.contains($0) }
            + rotated.filter { recent.contains($0) }
        let previousShown = likedSimilarPreviousShownIDs
        likedSimilarRotation = rotation
        var shown = Set<Int>()
        var merged: [Track] = []
        var reserve: [(track: Track, reason: String?)] = []
        var reasons: [String: String] = [:]
        var cursor = 0
        while merged.count < 12, cursor < order.count {
            let seeds = Array(order[cursor..<min(cursor + 6, order.count)])
            cursor += seeds.count
            let batch = await fetchLikedSimilarBatch(
                seeds: seeds, rotation: rotation, liked: liked, excluding: shown)
            guard generation == loadGeneration else { return .starved }
            for item in batch {
                shown.insert(item.track.id)
                if previousShown.contains(item.track.id) {
                    // 上一批展示过：先入储备，本轮未展示
                    // 候选不足 12 首时才回填。
                    reserve.append(item)
                } else if merged.count < 12 {
                    merged.append(item.track)
                    if let reason = item.reason {
                        reasons[item.track.playbackKey] = reason
                    }
                }
            }
        }
        var reserveFilled = 0
        for item in reserve where merged.count < 12 {
            merged.append(item.track)
            reserveFilled += 1
            if let reason = item.reason {
                reasons[item.track.playbackKey] = reason
            }
        }
        let usedSeeds = Array(order.prefix(cursor))
        if merged.isEmpty, !likedSimilarTracks.isEmpty {
            // 有红心却取到空：保留旧推荐（#123）；红心为空
            // 已在上方合法清零。失败呈现走静默重试，
            // 不在此报失败态（fix166）。种子未产出内容，
            // 不记入最近批次，静默重试仍优先未用种子。
            refreshPartialFailure = true
        } else if merged.isEmpty {
            // 有红心却取到空且无旧内容可保（fix181）：
            // 不落定、不记种子账本，走自动重试链；
            // 诊断行照常落（count=0 可对照）。
            DiagnosticLogStore.shared.append(
                level: .info, category: "网易云推荐",
                message: "推荐·根据喜爱推荐·种子轮换",
                detail: "rotation=\(rotation) pool=\(pool.count) seeds=\(usedSeeds.map { String($0) }.joined(separator: ",")) newTracks=0 reserveFilled=0",
                runCategory: .network, importance: .debug)
            LXCatalogService.logSection(.wy, page: "推荐", section: "根据喜爱推荐",
                endpoint: "/api/v1/discovery/simiSong(offset=0)", count: 0)
            return .starved
        } else {
            // 账本只在成功发布时落定（fix167 复核
            // 建议 3）：失败保旧时种子顺序/游标/已
            // 展示集保留上一成功轮，加载更多不断档。
            likedSimilarTracks = merged
            likedSimilarSeedNames = reasons
            likedSimilarSeedOrder = order
            likedSimilarSeedCursor = cursor
            likedSimilarShownIDs = Set(merged.map(\.id))
            likedSimilarExhausted = cursor >= order.count
            likedSimilarPreviousShownIDs = likedSimilarShownIDs
            recordLikedSimilarSeeds(usedSeeds)
        }
        DiagnosticLogStore.shared.append(
            level: .info, category: "网易云推荐",
            message: "推荐·根据喜爱推荐·种子轮换",
            detail: "rotation=\(rotation) pool=\(pool.count) seeds=\(usedSeeds.map { String($0) }.joined(separator: ",")) newTracks=\(merged.count - reserveFilled) reserveFilled=\(reserveFilled)",
            runCategory: .network, importance: .debug)
        LXCatalogService.logSection(.wy, page: "推荐", section: "根据喜爱推荐",
            endpoint: "/api/v1/discovery/simiSong(offset=0)", count: merged.count)
        return .landed
    }

    /// 记录最近批次种子（fix167）：保序去重后取
    /// 最近 18 颗，重复消费不稀释避让深度。
    private func recordLikedSimilarSeeds(_ seeds: [Int]) {
        let merged = likedSimilarRecentSeeds + seeds
        let deduped = merged.enumerated().filter { index, id in
            merged.lastIndex(of: id) == index
        }.map(\.element)
        likedSimilarRecentSeeds = Array(deduped.suffix(18))
    }

    /// 种子池（fix167）：红心歌曲打头、周常听补位，
    /// 去重后稳定序。常听只作红心池的补充轮换位
    /// （红心池较小时仍有新种子可换），红心为空时
    /// 分区不出现（与旧口径一致）；推荐理由只归属
    /// 红心种子，常听种子不编「因为你红心了」。
    private func likedSimilarSeedPool(liked: Set<Int>) -> [Int] {
        var pool = Array(liked).sorted()
        var seen = Set(pool)
        for track in ListeningSyncStore.shared.recentTracks where track.id > 0 {
            if seen.insert(track.id).inserted {
                pool.append(track.id)
            }
        }
        return pool
    }

    /// 「根据你喜爱的歌曲推荐」加载更多（fix166，
    /// fix167 改沿刷新落定的种子顺序续拉）：下一窗
    /// 种子续拉相似歌曲并追加去重；种子消费完一圈
    /// 即置 exhausted，按钮随之消失。用过的种子
    /// 同样记入最近批次，下一次下拉刷新避开它们。
    func loadMoreLikedSimilar() async {
        guard !likedSimilarLoadingMore, !likedSimilarExhausted else { return }
        let liked = AccountStore.shared.likedTrackIDs
        guard !liked.isEmpty else {
            likedSimilarExhausted = true
            return
        }
        likedSimilarLoadingMore = true
        defer { likedSimilarLoadingMore = false }
        let generation = loadGeneration
        if likedSimilarSeedOrder.isEmpty {
            // 快照上屏后尚未跑过本轮加载：按现行口径
            // 现建种子顺序，游标归零、靠 excluding
            // 排除快照已展示曲目。
            let pool = likedSimilarSeedPool(liked: liked)
            let recent = Set(likedSimilarRecentSeeds)
            let rotated = LXCatalogService.rotatedWindow(
                pool, start: likedSimilarRotation * 6, take: pool.count)
            likedSimilarSeedOrder = rotated.filter { !recent.contains($0) }
                + rotated.filter { recent.contains($0) }
            likedSimilarSeedCursor = 0
            likedSimilarShownIDs = Set(likedSimilarTracks.map(\.id))
        }
        let order = likedSimilarSeedOrder
        let seeds = Array(order.dropFirst(likedSimilarSeedCursor).prefix(6))
        guard !seeds.isEmpty else {
            likedSimilarExhausted = true
            return
        }
        likedSimilarSeedCursor += seeds.count
        if likedSimilarSeedCursor >= order.count {
            likedSimilarExhausted = true
        }
        let batch = await fetchLikedSimilarBatch(
            seeds: seeds, rotation: likedSimilarRotation,
            liked: liked, excluding: likedSimilarShownIDs)
        guard generation == loadGeneration else { return }
        for item in batch {
            // 同代次刷新可能已落地新批次（静默重试在
            // 点按前递增代次）：以现行已展示集去重，
            // 重叠曲目不重复追加（fix167 复核必挂 1）。
            guard likedSimilarShownIDs.insert(item.track.id).inserted else { continue }
            likedSimilarTracks.append(item.track)
            if let reason = item.reason {
                likedSimilarSeedNames[item.track.playbackKey] = reason
            }
        }
        likedSimilarPreviousShownIDs = likedSimilarShownIDs
        recordLikedSimilarSeeds(seeds)
        DiagnosticLogStore.shared.append(
            level: .info, category: "网易云推荐",
            message: "推荐·根据喜爱推荐·种子轮换",
            detail: "loadMore rotation=\(likedSimilarRotation) seeds=\(seeds.map { String($0) }.joined(separator: ",")) added=\(batch.count)",
            runCategory: .network, importance: .debug)
        LXCatalogService.logSection(.wy, page: "推荐", section: "根据喜爱推荐",
            endpoint: "/api/v1/discovery/simiSong(offset=0)", count: batch.count)
        saveSnapshot()
    }

    /// 一窗种子的相似歌曲拉取与轮流合并（fix166）：
    /// 每颗种子 simiSong 恒 offset=0，批内按 rotation
    /// 本地旋转取多样性；种子并发上限 3，种子详情
    /// 并行拉取供推荐理由归属。返回按种子轮流排序
    /// 的候选（已剔除红心、已展示与不感兴趣）。
    private func fetchLikedSimilarBatch(
        seeds: [Int], rotation: Int, liked: Set<Int>, excluding: Set<Int>
    ) async -> [(track: Track, reason: String?)] {
        // 种子歌名与相似批并行拉：推荐理由「因为你红心了《…》」
        // 只写能如实归属到种子的曲目，取不到名字的种子不编。
        async let seedDetails = (try? await LXCatalogService.songDetails(platform: .wy, ids: seeds)) ?? []
        var bySeed: [Int: [Track]] = [:]
        var chunkStart = 0
        while chunkStart < seeds.count {
            let chunk = Array(seeds[chunkStart..<min(chunkStart + 3, seeds.count)])
            chunkStart += chunk.count
            let fetched = await withTaskGroup(of: (Int, [Track]).self) { group in
                for seed in chunk {
                    group.addTask {
                        (seed, (try? await LXCatalogService.similarSongs(platform: .wy, id: seed, limit: 10, offset: 0)) ?? [])
                    }
                }
                var collected: [Int: [Track]] = [:]
                for await (seed, batch) in group { collected[seed] = batch }
                return collected
            }
            bySeed.merge(fetched) { _, new in new }
        }
        let batches: [(Int, [Track])] = seeds.enumerated().map { ordinal, seed in
            let raw = bySeed[seed] ?? []
            // 窗口内本地旋转（fix167）：每代次头部
            // 推进一位、窗内序号作种子间偏移——旧
            // rotation*5 在窗口=5 时恒为 0，头部不变。
            return (seed, LXCatalogService.rotatedWindow(
                raw, start: rotation + ordinal, take: raw.count))
        }
        let seedSongs = await seedDetails
        let seedNames = Dictionary(seedSongs.map { ($0.id, $0.name) },
                                   uniquingKeysWith: { first, _ in first })
        var seen = excluding
        var result: [(track: Track, reason: String?)] = []
        // 按种子轮流取，保证每首红心歌的相似歌都有露脸机会，
        // 而不是被第一批刷满。
        let maxBatch = batches.map { $0.1.count }.max() ?? 0
        for index in 0..<maxBatch {
            for (seed, batch) in batches where batch.indices.contains(index) {
                let track = batch[index]
                guard !liked.contains(track.id), seen.insert(track.id).inserted else { continue }
                let normalized = track.normalizedForLXPlayback()
                guard !NotInterestedStore.shared.isTrackFiltered(normalized) else { continue }
                // 推荐理由只归属红心种子（fix167 种子池
                // 含周常听补位）：常听种子不编红心归属。
                result.append((track: normalized,
                               reason: liked.contains(seed)
                                   ? seedNames[seed].map { "因为你红心了《\($0)》" }
                                   : nil))
            }
        }
        return result
    }

    /// 推荐歌单：官方推荐歌单池（personalized）单源。
    /// 每日推荐歌单（recommend/resource）是「你的专属
    /// 推荐歌单」的数据源（fix176）：此前本函数把
    /// recommend/resource 打头并入本池，展示层再按
    /// 货架去重专属，20 张每日歌单被整批滤空、专属
    /// 板块消失。两分区数据源自此独立：专属走
    /// getDailyCollections，本池走 personalized。
    /// 刷新时取 100 张大池子绕缓存并按代次窗口轮换，
    /// 不再每次都是同一批前 30 张。`loggedIn` 保留
    /// 调用口径，池本身登录与否同源。
    private func fetchRecommendPlaylists(loggedIn: Bool, variety: Bool, rotation: Int) async -> [PlaylistSummary] {
        let poolLimit = variety ? 100 : 30
        if loggedIn {
            let pool = (try? await LXCatalogService.personalizedPlaylists(
                platform: .wy, limit: poolLimit, bypassCache: variety)) ?? []
            let windowed = variety
                ? LXCatalogService.rotatedWindow(pool, start: rotation * 12, take: 30)
                : pool
            let merged = Self.dedupedByID(windowed)
            LXCatalogService.logSection(.wy, page: "推荐", section: "推荐歌单",
                endpoint: "/api/personalized/playlist",
                count: merged.count)
            return merged
        }
        let pool = (try? await LXCatalogService.personalizedPlaylists(
            platform: .wy, limit: poolLimit, bypassCache: variety)) ?? []
        let result = Self.dedupedByID(variety
            ? LXCatalogService.rotatedWindow(pool, start: rotation * 12, take: 30)
            : pool)
        LXCatalogService.logSection(.wy, page: "推荐", section: "推荐歌单",
            endpoint: "/api/personalized/playlist", count: result.count)
        return result
    }
}

/// 推荐歌单货架条目（build-165 崩溃修复）：雷达与
/// 推荐合并为单个命名空间枚举 ForEach，推荐侧剔除
/// 雷达 id——同歌单不再双卡，身份不依赖 sibling
/// ForEach 的结构隔离。卡片类型、顺序与导航目标
/// 与改造前一致，仅去掉重复卡。
private enum RecommendShelfItem: Identifiable {
    case radar(HomeViewModel.RadarPlaylist)
    case playlist(PlaylistSummary)

    var id: String {
        switch self {
        case .radar(let radar): return "radar#\(radar.id)"
        case .playlist(let playlist): return "rec#\(playlist.id)"
        }
    }
}

private func recommendShelfItems(radar: [HomeViewModel.RadarPlaylist],
                                 recommend: [PlaylistSummary],
                                 limit: Int?) -> [RecommendShelfItem] {
    let radarIDs = Set(radar.map(\.id))
    let rest = recommend.filter { !radarIDs.contains($0.id) }
    let capped = limit.map { Array(rest.prefix(max(0, $0 - radar.count))) } ?? rest
    return radar.map(RecommendShelfItem.radar) + capped.map(RecommendShelfItem.playlist)
}

struct HomeView: View {
    @Environment(AccountStore.self) private var account
    private var qqMusic: QQMusicSessionStore { QQMusicSessionStore.shared }

    private var visiblePlatforms: [LXCatalogPlatform] {
        var platforms: [LXCatalogPlatform] = []
        if account.isLoggedIn { platforms.append(.wy) }
        if qqMusic.isLoggedIn { platforms.append(.tx) }
        if platforms.isEmpty { platforms.append(.wy) }
        return platforms
    }

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                // 单个 LazyVStack 直挂 ScrollView（审计 #6）：
                // 不再 ScrollView > VStack > LazyVStack 嵌套打折。
                LazyVStack(alignment: .leading, spacing: Theme.Spacing.none) {
                    HomeMergedHeroView(platforms: visiblePlatforms, width: proxy.size.width)
                    ForEach(visiblePlatforms, id: \.self) { platform in
                        if platform != visiblePlatforms.first {
                            Divider()
                                .opacity(0.35)
                                .padding(.horizontal, Theme.Layout.contentInset)
                                .padding(.top, Theme.Spacing.xxl)
                                .padding(.bottom, Theme.Spacing.md)
                        }
                        HomePlatformSectionView(
                            platform: platform,
                            model: HomeViewModel.forPlatform(platform),
                            width: proxy.size.width,
                            showMacPicker: platform == visiblePlatforms.first,
                            displayMode: .shelvesOnly
                        )
                    }
                    PlayerClearanceSpacer()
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
            // 折叠进度状态在 TabRootHeaderModifier 内部（子树
            // 隔离），本页 body 不随滚动帧重算。
            .tabRootHeader(title: "推荐")
        }
        .task(id: visiblePlatforms) {
            await StartupTiming.waitForFirstFrame()
            await PluginManager.shared.bootstrap()
            if !AccountStore.shared.isBootstrapped {
                await AccountStore.shared.bootstrap()
            }
            let loggedIn = account.isLoggedIn
            let targets = visiblePlatforms.map { platform in
                (model: HomeViewModel.forPlatform(platform),
                 mode: platform == .wy ? HomeRecommendationMode.netease : .lx,
                 platform: platform)
            }
            await withTaskGroup(of: Void.self) { group in
                for target in targets {
                    group.addTask {
                        await target.model.load(
                            loggedIn: loggedIn,
                            mode: target.mode,
                            platform: target.platform
                        )
                    }
                }
            }
        }
        .refreshable {
            // 转圈与分区完成解耦：核心分区齐或 2s 预算
            // 即停，慢分区后台落地逐区替换等高占位，
            // 不再等补充区全部落地才停转圈。
            // 任务组子任务不继承主线程隔离：先把要喂的值
            // 在主线程取好，闭包里只捕获值/可发送模型。
            let loggedIn = account.isLoggedIn
            let targets = visiblePlatforms.map { platform in
                (model: HomeViewModel.forPlatform(platform),
                 mode: platform == .wy ? HomeRecommendationMode.netease : .lx,
                 platform: platform)
            }
            await withTaskGroup(of: Void.self) { group in
                for target in targets {
                    group.addTask {
                        await target.model.reloadForRefresh(
                            loggedIn: loggedIn,
                            mode: target.mode,
                            platform: target.platform
                        )
                    }
                }
            }
        }
    }
}

private struct HomeMergedHeroView: View {
    let platforms: [LXCatalogPlatform]
    let width: CGFloat

    @Environment(AccountStore.self) private var account
    /// 当前页的稳定 id（`HeroPageItem.id`），不用下标：第二页出现/
    /// 消失时下标会整体错位，先显示的页不该被换掉。
    @State private var heroPage: String?

    private struct HeroPageItem: Identifiable, Hashable {
        let platform: LXCatalogPlatform
        let isPageTwo: Bool
        var id: String { "\(platform.rawValue)-\(isPageTwo ? 2 : 1)" }
    }

    private func isPlatformLoaded(_ platform: LXCatalogPlatform) -> Bool {
        HomeViewModel.forPlatform(platform).state == .loaded
    }

    private func hasPageTwo(_ platform: LXCatalogPlatform) -> Bool {
        let model = HomeViewModel.forPlatform(platform)
        guard model.state == .loaded else { return false }
        switch platform {
        case .wy:
            guard account.isLoggedIn else { return false }
            let pool = model.recommendTracks.isEmpty
                ? model.likedSimilarTracks : model.recommendTracks
            // 与卡片区 similarSongsTracks 同口径（减少建议过滤后为空
            // 就不算有相似歌曲），不给出空白第二页。
            let hasSimilarSongs = !NotInterestedStore.shared.filterTracks(pool).isEmpty
            return !(model.similarArtistSettled && model.similarArtistCard == nil && !hasSimilarSongs)
        case .tx:
            guard QQMusicSessionStore.shared.isLoggedIn else { return false }
            return !(model.starMixSettled && model.starMixCard == nil
                     && model.listeningSettled && model.listeningCard == nil)
        default:
            return false
        }
    }

    private var phonePages: [HeroPageItem] {
        var result: [HeroPageItem] = []
        for platform in platforms where isPlatformLoaded(platform) {
            result.append(HeroPageItem(platform: platform, isPageTwo: false))
            if hasPageTwo(platform) {
                result.append(HeroPageItem(platform: platform, isPageTwo: true))
            }
        }
        return result
    }

    var body: some View {
        let anyLoaded = platforms.contains(where: isPlatformLoaded)
        if !anyLoaded {
            let primaryState = platforms.first.map { HomeViewModel.forPlatform($0).state }
            if primaryState == .idle || primaryState == .loading {
                phoneHeroSkeleton(width: width)
            }
        } else if UIDevice.current.userInterfaceIdiom == .pad {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 14) {
                    ForEach(platforms, id: \.self) { platform in
                        if isPlatformLoaded(platform) {
                            HomePlatformSectionView(
                                platform: platform,
                                model: HomeViewModel.forPlatform(platform),
                                width: width,
                                showMacPicker: false,
                                displayMode: .padHeroItems
                            )
                        }
                    }
                }
                .padding(.horizontal, Theme.Layout.contentInset)
                .padding(.vertical, Theme.Spacing.sm)
            }
        } else {
            let gap: CGFloat = 10
            let contentWidth = max(width - Theme.Layout.contentInset * 2, 0)
            let rowWidth = max(contentWidth - gap, 0)
            let rowHeight = min(max(rowWidth * 0.40, 136), 156)
            let dailyHeight = rowHeight + 40
            let pageHeight = dailyHeight + gap + rowHeight
            let pages = phonePages
            let activeIndex = heroPage.flatMap { id in
                pages.firstIndex(where: { $0.id == id })
            } ?? 0
            VStack(spacing: 8) {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 0) {
                        ForEach(pages, id: \.id) { item in
                            HomePlatformSectionView(
                                platform: item.platform,
                                model: HomeViewModel.forPlatform(item.platform),
                                width: width,
                                showMacPicker: false,
                                displayMode: item.isPageTwo ? .phoneHeroPageTwo : .phoneHeroPageOne
                            )
                            .containerRelativeFrame(.horizontal)
                            .id(item.id)
                        }
                    }
                    .scrollTargetLayout()
                }
                .scrollTargetBehavior(.paging)
                .scrollPosition(id: $heroPage)
                .frame(height: pageHeight)
                if pages.count > 1 {
                    HStack(spacing: 6) {
                        ForEach(pages.indices, id: \.self) { index in
                            Circle()
                                .fill(activeIndex == index
                                      ? Color.primary : Color.primary.opacity(0.25))
                                .frame(width: 6, height: 6)
                        }
                    }
                }
            }
            .padding(.vertical, Theme.Spacing.sm)
            .onChange(of: pages.map(\.id)) { _, ids in
                if let current = heroPage, !ids.contains(current) {
                    heroPage = ids.first
                }
            }
        }
    }

    private func phoneHeroSkeleton(width: CGFloat) -> some View {
        let gap: CGFloat = 10
        let contentWidth = max(width - Theme.Layout.contentInset * 2, 0)
        let rowWidth = max(contentWidth - gap, 0)
        let heartbeatWidth = min(max(rowWidth * 0.42, 136), 164)
        let rowHeight = min(max(rowWidth * 0.40, 136), 156)
        return SkeletonTimelineScope {
            VStack(spacing: gap) {
                SkeletonView(cornerRadius: Theme.Radius.large)
                    .frame(height: rowHeight + 40)
                HStack(spacing: gap) {
                    SkeletonView(cornerRadius: Theme.Radius.large)
                        .frame(width: heartbeatWidth, height: rowHeight)
                    SkeletonView(cornerRadius: Theme.Radius.large)
                        .frame(width: max(rowWidth - heartbeatWidth, 0), height: rowHeight)
                }
            }
            .padding(.horizontal, Theme.Layout.contentInset)
            .padding(.vertical, Theme.Spacing.sm)
        }
    }
}

private struct HomePlatformSectionView: View {
    enum DisplayMode: Equatable {
        case full
        case shelvesOnly
        case padHeroItems
        case phoneHeroPageOne
        case phoneHeroPageTwo
    }

    let platform: LXCatalogPlatform
    @Bindable var model: HomeViewModel
    let width: CGFloat
    let showMacPicker: Bool
    var displayMode: DisplayMode = .full

    @Environment(AccountStore.self) private var account
    @Environment(SettingsManager.self) private var settings
    /// 订阅插件注册落定（fix170）：isBootstrapped 翻转
    /// 须驱动 homeTaskID 重跑与占位/空态判定刷新，
    /// 直读 shared 单例不产生订阅。
    @ObservedObject private var pluginManager = PluginManager.shared
    /// 播放状态直读 @Observable 的 PlayerService（#139 批 4，
    /// 计算属性 player 见下）：按读追踪，progress/歌词等
    /// 未读属性变化不触发本页重算。
    private var favorites = FavoritesStore.shared
    /// 「减少建议」记录：标记后推荐区即时过滤（生成时
    /// 过滤在 HomeViewModel 落地处，展示层再过滤一层
    /// 覆盖快照恢复与即时标记）。
    private var notInterested = NotInterestedStore.shared
    private var roamCovers: [URL] {
        get { model.roamCovers }
        nonmutating set { model.roamCovers = newValue }
    }
    private var heartbeatCovers: [URL] {
        get { model.heartbeatCovers }
        nonmutating set { model.heartbeatCovers = newValue }
    }
    private var qqHeartbeatPreviewTrack: Track? {
        get { model.qqHeartbeatPreviewTrack }
        nonmutating set { model.qqHeartbeatPreviewTrack = newValue }
    }
    @State private var qqHeartbeatPreviewToken = UUID()
    @State private var coverToken = UUID()
    /// 上次功能卡封面加载的输入签名：切 tab 回来输入没变时
    /// 不再重复拉 FM/红心封面请求。
    @State private var lastCoverSignature = ""
    /// 「重温曾经你最爱听的歌」板块是否已落定且为空（perf fix 2.14
    /// 子视图拆分）：官方听歌排行拉取、过滤与占位判定全部收进
    /// HomeRevisitFavoritesSection 子视图，本页只读这一位聚合状态
    /// 供底部空态判定，不再整页重算。
    @State private var revisitEmptyAndSettled = false
    /// 推荐歌单横滑排派生缓存（LX 去重结果）。
    @State private var lxShelfPlaylists: [LXPlaylistSummary] = []
    /// 上次心动种子：心动播放中再点心动卡换种子时避开同一颗。
    @State private var lastHeartbeatSeed: Int?
    /// 顶部模式卡分页（fix171）：第一页三卡（每日/
    /// 心动/漫游），第二页随登录平台两卡（网易云
    /// 相似艺人+相似歌曲、QQ 歌手漫游+在听）。
    @State private var heroPage: Int? = 0
    private typealias StarMixCardData = HomeViewModel.StarMixCardData
    private typealias ListeningCardData = HomeViewModel.ListeningCardData
    private var similarArtistCard: LXCatalogService.LXSimilarArtistCardData? {
        get { model.similarArtistCard }
        nonmutating set { model.similarArtistCard = newValue }
    }
    private var similarArtistSettled: Bool {
        get { model.similarArtistSettled }
        nonmutating set { model.similarArtistSettled = newValue }
    }
    private var starMixCard: StarMixCardData? {
        get { model.starMixCard }
        nonmutating set { model.starMixCard = newValue }
    }
    private var starMixSettled: Bool {
        get { model.starMixSettled }
        nonmutating set { model.starMixSettled = newValue }
    }
    private var listeningCard: ListeningCardData? {
        get { model.listeningCard }
        nonmutating set { model.listeningCard = newValue }
    }
    private var listeningSettled: Bool {
        get { model.listeningSettled }
        nonmutating set { model.listeningSettled = newValue }
    }

    private var player: PlayerService { PlayerService.shared }

    private var targetMode: HomeRecommendationMode {
        platform == .wy ? .netease : .lx
    }

    private var targetPlatform: LXCatalogPlatform {
        platform
    }

    @ViewBuilder
    var body: some View {
        switch displayMode {
        case .full, .shelvesOnly:
            standardHomeBody(width: width)
                .task(id: homeTaskID) {
                    await loadCurrentHome()
                }
                .task(id: pageTwoKey) {
                    await loadPageTwoCards()
                }
                .task(id: listeningChartKey) {
                    await loadListeningCard()
                }
                .onAppear {
                    StartupTiming.markFirstFrame()
                }
                .onChange(of: lxShelfCacheKey) { _, _ in refreshLXShelfPlaylists() }
                .onChange(of: notInterested.playlistKeys) { _, _ in refreshLXShelfPlaylists() }
        case .padHeroItems:
            padHeroCardItems
                .task(id: pageTwoKey) {
                    await loadPageTwoCards()
                }
                .task(id: listeningChartKey) {
                    await loadListeningCard()
                }
        case .phoneHeroPageOne:
            let gap: CGFloat = 10
            let contentWidth = max(width - Theme.Layout.contentInset * 2, 0)
            let rowWidth = max(contentWidth - gap, 0)
            let heartbeatWidth = min(max(rowWidth * 0.42, 136), 164)
            let rowHeight = min(max(rowWidth * 0.40, 136), 156)
            let dailyHeight = rowHeight + 40
            heroPageOne(gap: gap, heartbeatWidth: heartbeatWidth,
                        rowHeight: rowHeight, dailyHeight: dailyHeight)
                .task(id: pageTwoKey) {
                    await loadPageTwoCards()
                }
                .task(id: listeningChartKey) {
                    await loadListeningCard()
                }
        case .phoneHeroPageTwo:
            let gap: CGFloat = 10
            let contentWidth = max(width - Theme.Layout.contentInset * 2, 0)
            let rowWidth = max(contentWidth - gap, 0)
            let rowHeight = min(max(rowWidth * 0.40, 136), 156)
            let dailyHeight = rowHeight + 40
            let pageHeight = dailyHeight + gap + rowHeight
            heroPageTwo(height: pageHeight, gap: gap)
                .task(id: pageTwoKey) {
                    await loadPageTwoCards()
                }
                .task(id: listeningChartKey) {
                    await loadListeningCard()
                }
        }
    }

    private var homeTaskID: String {
        // 插件在场位并入任务键（阶段4）：装/停
        // 插件回来自动重拉，不停在无插件空态。
        return "music-\(platform.rawValue)-\(account.isLoggedIn)-\(QQMusicSessionStore.shared.isLoggedIn)-\(platform.isPluginAvailable)-\(pluginManager.isBootstrapped)"
    }

    @ViewBuilder
    private func standardHomeBody(width: CGFloat) -> some View {
        switch model.state {
        case .idle, .loading:
            loadingBody(width: width)
        case .error(let message):
            ErrorStateView(message: message) {
                Task { await loadCurrentHome(force: true) }
            }
            .frame(minHeight: 400)
        case .loaded:
            loadedSections(width: width)
        case .pluginUnavailable:
            PlatformUnavailableView(
                platformName: model.pluginUnavailablePlatformName ?? "网易云音乐")
                .frame(minHeight: 400)
        }
    }

    @MainActor
    private func loadCurrentHome(force: Bool = false, forRefresh: Bool = false) async {
        if force, forRefresh {
            // 下拉刷新转圈解耦：核心分区齐或 2s 预算即
            // 停转圈，慢分区后台续跑逐区替换占位。
            await model.reloadForRefresh(loggedIn: account.isLoggedIn,
                                         mode: targetMode,
                                         platform: targetPlatform)
        } else if force {
            await model.reload(loggedIn: account.isLoggedIn,
                               mode: targetMode,
                               platform: targetPlatform)
        } else {
            // 冷启动/切回首页时先等首帧上屏再发网络请求：
            // 首帧只渲染骨架与缓存数据，刷新在帧后异步进行。
            // 下拉刷新（force）是用户主动触发，不延后。
            await StartupTiming.waitForFirstFrame()
            // 与 IOSMainWindow 启动链汇合：等插件与账号
            // 落定再按最终键加载，避免登录态翻转触发
            // 第二轮。PluginManager.bootstrap 为共享任务
            // 真幂等；AccountStore.bootstrap 完成即清
            // task、非幂等，须以 isBootstrapped 守卫，
            // 否则切 tab 回首页每次全量重跑账号恢复
            // （fix165 复核必挂 1）。account.isLoggedIn
            // 在 bootstrap 后读取，homeTaskID 首轮即为
            // 最终键。
            await PluginManager.shared.bootstrap()
            if !AccountStore.shared.isBootstrapped {
                await AccountStore.shared.bootstrap()
            }
            await model.load(loggedIn: account.isLoggedIn,
                             mode: targetMode,
                             platform: targetPlatform)
        }
        // 功能卡轮播封面是装饰性数据：后台补齐即可，
        // 不阻塞本轮加载完成。官方关注歌手由子视图在
        // 平台/加载状态变化时自拉（perf fix 2.14）。
        Task { await loadRotatingCovers() }
        // QQ 心动卡首曲随每轮数据刷新同步更新（fix217）：
        // 不走封面池签名门，刷新/切平台后卡面封面与
        // 左下歌名换新首曲、不停留在旧曲。
        Task { await loadQQHeartbeatPreview() }
        // 派生缓存首帧兜底：数据已在手时 onChange 不会再
        // 触发，加载完成后主动刷一次。
        refreshLXShelfPlaylists()
    }

    /// QQ 心动卡首曲预拉（fix217）：每轮首页数据刷新
    /// 完成都重拉心动流首批（id=99 主路），卡面封面
    /// 与左下歌名同源于 qqHeartbeatDisplayTrack、随
    /// 刷新同帧换新首曲。成功以新首曲替换（空批落
    /// 空回退封面池）；失败保留上一首不闪空。心动
    /// 播放中卡面改跟正在播曲目，本预拉只供未播态。
    private func loadQQHeartbeatPreview() async {
        guard model.activePlatform == .tx,
              QQMusicSessionStore.shared.isLoggedIn else { return }
        let token = UUID()
        qqHeartbeatPreviewToken = token
        do {
            let tracks = try await LXCatalogService.immersiveStreamTracks(platform: .tx)
            guard qqHeartbeatPreviewToken == token else { return }
            qqHeartbeatPreviewTrack = tracks.first
        } catch is CancellationError {
            return
        } catch {
            // 失败保留上一首：日志已由取数层打失败行，
            // 卡面不闪空、不编数据。
            return
        }
    }

    /// Live song art for LX 漫游 and 心动模式. Does not start playback.
    private func loadRotatingCovers() async {
        // 输入没变且封面已在手时跳过：切 tab 回来不重复拉
        // FM/红心封面请求（封面本身走图片缓存、零网络）。
        let signature = "\(targetMode.rawValue)-\(targetPlatform.rawValue)-\(model.recommendTracks.first?.id ?? 0)-\(account.likedTrackIDs.count)-\(model.recommendPlaylists.first?.id ?? 0)-\(QQMusicSessionStore.shared.isLoggedIn)"
        if signature == lastCoverSignature,
           !roamCovers.isEmpty || !heartbeatCovers.isEmpty {
            return
        }
        lastCoverSignature = signature
        let token = UUID()
        coverToken = token
        if targetMode == .lx {
            // 漫游卡封面与队列同源（fix259）：网易/QQ
            // 走各自官方私人漫游流首批封面；酷狗/酷我
            // 无官方流，维持推荐流封面。
            let pool: [URL]
            if model.activePlatform == .wy || model.activePlatform == .tx {
                let fm = (try? await LXCatalogService.personalFM(platform: model.activePlatform)) ?? []
                pool = fm.isEmpty
                    ? echoCoverURLs(from: model.recommendTracks, limit: 24)
                    : echoCoverURLs(from: fm, limit: 24)
            } else {
                pool = echoCoverURLs(from: model.recommendTracks, limit: 24)
            }
            // 漫游卡用 LX 推荐流的封面。心动模式封面：网易平台仍是
            // 网易云红心歌曲；其余平台用本地红心歌曲 + 红心相似推荐
            // 的封面。封面不能跟着清空，否则「进软件后这两张卡一直
            // 没有图，切平台回来才恢复」。
            var likedTracks: [Track] = []
            if model.activePlatform == .wy {
                let likedIDs = Array(account.likedTrackIDs.prefix(8))
                if !likedIDs.isEmpty {
                    likedTracks = (try? await LXCatalogService.songDetails(platform: .wy, ids: likedIDs)) ?? []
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
            roamCovers = pool
            heartbeatCovers = echoCoverURLs(from: likedTracks)
            return
        }

        async let fmTracks = (try? await LXCatalogService.personalFM(platform: .wy)) ?? []
        let likedIDs = Array(account.likedTrackIDs.prefix(8))
        async let likedTracks = likedIDs.isEmpty
            ? [Track]()
            : ((try? await LXCatalogService.songDetails(platform: .wy, ids: likedIDs)) ?? [])
        var fm = await fmTracks
        var liked = await likedTracks
        // 刚启动时网易云登录态/网络可能还没就绪，FM 和红心歌单会返回空；
        // 之前只能「切个平台再回来」才恢复，这里补一次短重试。
        if fm.isEmpty, account.isLoggedIn {
            try? await Task.sleep(nanoseconds: 700_000_000)
            fm = (try? await LXCatalogService.personalFM(platform: .wy)) ?? []
        }
        if liked.isEmpty, account.isLoggedIn, !account.likedTrackIDs.isEmpty {
            let retryIDs = Array(account.likedTrackIDs.prefix(8))
            liked = (try? await LXCatalogService.songDetails(platform: .wy, ids: retryIDs)) ?? []
        }
        guard coverToken == token else { return }
        roamCovers = echoCoverURLs(from: fm)
        heartbeatCovers = echoCoverURLs(from: liked)
    }

    // MARK: - 已加载四板块（#120：三卡片 / 根据你喜爱的歌曲推荐 /
    // 推荐歌单 / 关注的歌手；官方排行榜已迁发现页）

    @ViewBuilder
    private func loadedSections(width: CGFloat) -> some View {
#if os(macOS)
        if showMacPicker {
            homePlatformPicker
                .padding(.horizontal, Theme.Layout.contentInset)
        }
#endif
        if let sectionError = model.lxSectionError {
            HStack(spacing: Theme.Spacing.md) {
                Image(systemName: "exclamationmark.triangle")
                Text(sectionError)
                    .font(AppFont.font(.footnote))
                Spacer(minLength: Theme.Spacing.none)
            }
            .foregroundStyle(.secondary)
            .padding(Theme.Spacing.xl)
            .cyanStaticSurface(in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
            .padding(.horizontal, Theme.Layout.contentInset)
            .padding(.top, Theme.Spacing.sm)
        }

        if displayMode == .full {
            heroCards(width: width)
        }

        // 板块逐区落地但布局全程稳定（#123）：未落地的
        // 板块以等高占位顶住位置，数据到了原地替换，
        // 不再插入顶开下方板块、不重叠。
        if !likedSimilarDisplayTracks.isEmpty {
            LikedSimilarPagerSection(
                tracks: likedSimilarDisplayTracks,
                seedNames: model.likedSimilarSeedNames,
                currentKey: player.currentTrack?.playbackKey,
                isPlaying: player.isPlaying,
                platform: model.activePlatform
            ) { track in
                player.play(tracks: likedSimilarDisplayTracks, source: .none,
                            startAt: track, context: nil)
            }
            .padding(.top, Theme.Spacing.xxl)
        } else if likedSectionPending {
            likedSectionPlaceholder
                .padding(.top, Theme.Spacing.xxl)
        } else if model.likedSimilarFailed, likedSectionApplicable {
            // 自动重试耗尽（fix181）：板块给重试入口，
            // 不整段消失、不落整页空态文案。
            likedSectionFailure
                .padding(.top, Theme.Spacing.xxl)
        }

        // 重温曾经你最爱听的歌板块（perf fix 2.14 子视图拆分）：
        // 紧跟在「根据你喜爱的歌曲推荐」下方。
        HomeRevisitFavoritesSection(
            emptyAndSettled: $revisitEmptyAndSettled,
            platform: model.activePlatform,
            homeLoaded: model.state == .loaded)

        // 「你的专属推荐歌单」（fix170）：账号个性化
        // 歌单；与下方货架重复的歌单在展示层剔除，不双卡。
        if !personalDisplayPlaylists.isEmpty {
            personalPlaylistsSection
                .padding(.top, Theme.Spacing.xxl)
        } else if personalSectionPending {
            personalSectionPlaceholder
                .padding(.top, Theme.Spacing.xxl)
        }

        if hasRecommendPlaylists {
            recommendPlaylistsSection
                .padding(.top, Theme.Spacing.xxl)
        } else if playlistsSectionPending {
            playlistsSectionPlaceholder
                .padding(.top, Theme.Spacing.xxl)
        }

        // 整页空态只在全页落定后出现（fix170）：冷启动
        // bootstrap 与首轮加载窗口内只显示占位，不闪
        // 「暂无推荐内容」。
        if likedSimilarDisplayTracks.isEmpty, !hasRecommendPlaylists, revisitEmptyAndSettled,
           personalDisplayPlaylists.isEmpty,
           !likedSectionPending, !playlistsSectionPending, !personalSectionPending,
           !model.likedSimilarFailed,
           model.homeSettled {
            EmptyStateView(icon: "music.note.list", title: "暂无推荐内容，下拉刷新")
                .frame(minHeight: 260)
        }
    }

    private var isNetEaseHome: Bool {
        model.activeMode == .netease || model.activePlatform == .wy
    }

    // MARK: - 板块占位（#123：等高顶位，落地原地替换）

    /// 「根据你喜爱的歌曲推荐」是否适用：网易登录或 LX
    /// 有红心种子；不适用时板块永不出现、不留占位。
    private var likedSectionApplicable: Bool {
        isNetEaseHome ? account.isLoggedIn : lxHeartbeatHasSeeds
    }

    private var likedSectionPending: Bool {
        // 落定前（bootstrap/首轮加载窗口）同样占位
        // （fix170）：pending 集合在 load 启动前为空，
        // 只看 pending 会让板块在窗口内整段缺席。
        likedSectionApplicable
            && (model.isPending(.likedSimilar) || !model.homeSettled)
    }

    private var playlistsSectionPending: Bool {
        // 货架合并雷达卡：雷达后到会前插横移，占位
        // 判据一并等 .radar（fix165 复核建议 5）。
        // 落定前窗口同喜爱板块口径（fix170）。
        model.isPending(.playlists) || model.isPending(.radar)
            || !model.homeSettled
    }

    /// 专属板块展示数据（fix170，fix173 改跟随当前
    /// 平台，fix176 改专属优先）：只展示当前平台
    /// 条目，专属数据全量出数；与货架的偶发重叠由
    /// 货架侧剔除（filteredRecommendPlaylists /
    /// refreshLXShelfPlaylists），不再反向滤空专属
    /// ——两源同批时旧口径把专属整批滤没。雷达是
    /// 货架的策展头卡（至多数张），专属侧仍避开
    /// 雷达 id，避免同卡双现且不会滤空专属。
    private var personalDisplayPlaylists: [LXPlaylistSummary] {
        let radarIDs = Set(filteredRadarPlaylists.map { String($0.id) })
        return model.personalPlaylists.filter { playlist in
            playlist.source == model.personalPlatform
                && !notInterested.isPlaylistFiltered(platform: playlist.source, id: playlist.id)
                && !(playlist.source == .wy && radarIDs.contains(playlist.id))
        }
    }

    /// 专属条目的网易云 id 集（fix176 货架避让用）。
    private var personalWYIDs: Set<String> {
        Set(personalDisplayPlaylists.filter { $0.source == .wy }.map(\.id))
    }

    /// 专属条目的 compositeKey 集（fix176 货架避让用）。
    private var personalCompositeKeys: Set<String> {
        Set(personalDisplayPlaylists.map(\.compositeKey))
    }

    private var personalSectionPending: Bool {
        model.personalApplicable
            && (model.isPending(.personal) || !model.homeSettled)
    }

    /// 专属板块标题平台图标：当前登录平台一枚
    /// （fix173，与「音乐动态」同规矩）。
    private var personalSectionPlatforms: [LXCatalogPlatform] {
        [model.personalPlatform]
    }

    private var personalPlaylistsSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            HomeSectionHeader(title: "你的专属推荐歌单",
                              platforms: personalSectionPlatforms)
            HorizontalShelfRow(rowHeight: 196) {
                // Single-platform list (fix173); identity
                // stays the composite key so a platform
                // switch never reuses another platform's
                // card identity.
                ForEach(personalDisplayPlaylists, id: \.compositeKey) { playlist in
                    LXPlaylistCard(playlist: playlist).equatable()
                }
            }
            .onAppear { prefetchPersonalCovers() }
        }
    }

    private func prefetchPersonalCovers() {
        ImageCache.prefetch(
            urls: personalDisplayPlaylists.compactMap { $0.coverURL?.resizedImageURL(480) },
            maxPixelSize: 480)
    }

    private var personalSectionPlaceholder: some View {
        SkeletonTimelineScope {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            HomeSectionHeader(title: "你的专属推荐歌单",
                              platforms: personalSectionPlatforms)
            HStack(spacing: Theme.Spacing.xl) {
                ForEach(0..<3, id: \.self) { _ in
                    VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                        SkeletonView()
                            .frame(width: Theme.Layout.cardSize, height: Theme.Layout.cardSize)
                        SkeletonView(cornerRadius: Theme.Radius.badge)
                            .frame(width: 120, height: 16)
                        SkeletonView(cornerRadius: Theme.Radius.badge)
                            .frame(width: 80, height: 13)
                    }
                }
            }
            .frame(height: 196, alignment: .top)
            .clipped()
            .padding(.horizontal, Theme.Layout.contentInset)
            .padding(.vertical, Theme.Spacing.xs)
        }
        }
    }

    private var likedSectionPlaceholder: some View {
        SkeletonTimelineScope {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            HomeSectionHeader(title: "根据你喜爱的歌曲推荐", platforms: [model.activePlatform])
            SkeletonView(cornerRadius: Theme.Radius.standard)
                .frame(height: 168)
                .padding(.horizontal, Theme.Layout.contentInset)
            Color.clear.frame(height: 8)
        }
        }
    }

    /// 喜爱推荐失败态（fix181）：与占位同高顶住
    /// 位置，给明确重试入口；点按后回占位重跑。
    private var likedSectionFailure: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            HomeSectionHeader(title: "根据你喜爱的歌曲推荐", platforms: [model.activePlatform])
            VStack(spacing: Theme.Spacing.sm) {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
                Text("推荐暂时没加载出来")
                    .font(AppFont.font(.subheadline))
                    .foregroundStyle(.secondary)
                Button("重试") {
                    model.retryLikedSimilar()
                }
                .font(AppFont.font(.subheadline, weight: .semibold))
            }
            .frame(maxWidth: .infinity)
            .frame(height: 168)
            .cyanStaticSurface(in: RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))
            .padding(.horizontal, Theme.Layout.contentInset)
            Color.clear.frame(height: 8)
        }
    }

    private var playlistsSectionPlaceholder: some View {
        SkeletonTimelineScope {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            HomeSectionHeader(title: "推荐歌单", platforms: [model.activePlatform])
            HStack(spacing: Theme.Spacing.xl) {
                ForEach(0..<3, id: \.self) { _ in
                    VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                        SkeletonView()
                            .frame(width: Theme.Layout.cardSize, height: Theme.Layout.cardSize)
                        SkeletonView(cornerRadius: Theme.Radius.badge)
                            .frame(width: 120, height: 16)
                        SkeletonView(cornerRadius: Theme.Radius.badge)
                            .frame(width: 80, height: 13)
                    }
                }
            }
            .frame(height: 196, alignment: .top)
            .clipped()
            .padding(.horizontal, Theme.Layout.contentInset)
            .padding(.vertical, Theme.Spacing.xs)
        }
        }
    }

    private var revisitSectionPlaceholder: some View {
        HomeRevisitFavoritesSection.placeholder(platform: model.activePlatform)
    }

    private var likedSimilarDisplayTracks: [Track] {
        notInterested.filterTracks(
            isNetEaseHome ? model.likedSimilarTracks : model.lxLikedSimilarTracks)
    }

    /// 推荐歌单展示口径：生成时已过滤，展示层再过滤
    /// 一层使「减少建议」标记后即时消失。
    private var filteredRadarPlaylists: [HomeViewModel.RadarPlaylist] {
        model.radarPlaylists.filter {
            !notInterested.isPlaylistFiltered(platform: .wy, id: String($0.id))
        }
    }

    private var filteredRecommendPlaylists: [PlaylistSummary] {
        let base = model.recommendPlaylists.filter {
            !notInterested.isPlaylistFiltered(platform: .wy, id: String($0.id))
        }
        // 专属优先（fix176，复核建议）：与专属重叠
        // 的条目在货架侧剔除；整批重叠（旧快照同
        // 池或插件每日能力回退同源）时货架让位
        // 隐藏，不再保留原货架与专属整批重复——
        // 独立池补拉由 snapshotNeedsDeferredLoad
        // 的同池判定触发。
        let personalIDs = personalWYIDs
        guard !personalIDs.isEmpty else { return base }
        return base.filter { !personalIDs.contains(String($0.id)) }
    }

    private var hasRecommendPlaylists: Bool {
        if isNetEaseHome {
            return !filteredRadarPlaylists.isEmpty || !filteredRecommendPlaylists.isEmpty
        }
        return !lxShelfPlaylists.isEmpty
    }

    private var lxShelfCacheKey: String {
        // 专属落地也要重算货架避让（fix176）：专属
        // compositeKey 并入缓存键。
        model.lxHotPlaylists.map(\.id).joined(separator: ",")
            + "|" + model.lxRecommendPlaylists.map(\.id).joined(separator: ",")
            + "|" + model.personalPlaylists.map(\.compositeKey).joined(separator: ",")
    }

    private func refreshLXShelfPlaylists() {
        var seen = Set<String>()
        let base = (model.lxHotPlaylists + model.lxRecommendPlaylists)
            .filter { seen.insert($0.id).inserted }
            .filter {
                !NotInterestedStore.shared.isPlaylistFiltered(
                    platform: $0.source, id: $0.id)
            }
        // 专属优先（fix176，复核建议）：货架剔除与
        // 专属重叠的条目；插件无分类能力、货架退回
        // 同源整批重叠时货架让位隐藏，不与专属整
        // 批重复（专属仍全量出数，独立池补拉由
        // 快照同池判定触发）。
        let personalKeys = personalCompositeKeys
        let trimmed = personalKeys.isEmpty
            ? base
            : base.filter { !personalKeys.contains($0.compositeKey) }
        lxShelfPlaylists = Array(trimmed.prefix(16))
    }

    // MARK: - 三卡片

    @ViewBuilder
    private func heroCards(width: CGFloat) -> some View {
        if UIDevice.current.userInterfaceIdiom == .pad {
            padHeroCardsRail
        } else {
            phoneHeroCards(width: width)
        }
    }

    @ViewBuilder
    private var padHeroCardItems: some View {
        let cardWidth: CGFloat = 224
        let cardHeight: CGFloat = 288
        dailyHeroCard(height: cardHeight)
            .frame(width: cardWidth)
        heartbeatHeroCard(height: cardHeight)
            .frame(width: cardWidth)
        roamHeroCard(height: cardHeight)
            .frame(width: cardWidth)
        if pageTwoPlatform == .wy {
            if similarArtistCard != nil || !similarArtistSettled {
                similarArtistCardView(height: cardHeight)
                    .frame(width: cardWidth)
            }
            if !similarSongsTracks.isEmpty {
                similarSongsCardView(height: cardHeight)
                    .frame(width: cardWidth)
            }
        } else if pageTwoPlatform == .tx {
            if starMixCard != nil || !starMixSettled {
                starMixCardView(height: cardHeight)
                    .frame(width: cardWidth)
            }
            if listeningCard != nil || !listeningSettled {
                listeningCardView(height: cardHeight)
                    .frame(width: cardWidth)
            }
        }
    }

    private var padHeroCardsRail: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: 14) {
                padHeroCardItems
            }
            .padding(.horizontal, Theme.Layout.contentInset)
            .padding(.vertical, Theme.Spacing.sm)
        }
    }

    private func phoneHeroCards(width: CGFloat) -> some View {
        let gap: CGFloat = 10
        let contentWidth = max(width - Theme.Layout.contentInset * 2, 0)
        // 心动卡缩小为较窄卡、LX 漫游拉伸成长方形补齐
        // 整行（#121 追加定版）：两卡同高，心动约占行宽
        // 42%、LX 占剩余宽度，整行排满。
        let rowWidth = max(contentWidth - gap, 0)
        let heartbeatWidth = min(max(rowWidth * 0.42, 136), 164)
        let rowHeight = min(max(rowWidth * 0.40, 136), 156)
        // 每日卡加高（#122）：恒比心动/LX 行高 40pt，
        // 全宽不变；三卡区在滚动内容内排版，加高只向下
        // 延伸，不盖大标题、不压下方板块。
        let dailyHeight = rowHeight + 40
        let pageHeight = dailyHeight + gap + rowHeight
        // 横向滑动分页（fix171）：第一页三卡，第二页
        // 随登录平台两卡，带页指示；第二页不适用时
        // 只有一页、无指示点。
        return VStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 0) {
                    heroPageOne(gap: gap, heartbeatWidth: heartbeatWidth,
                                rowHeight: rowHeight, dailyHeight: dailyHeight)
                        .containerRelativeFrame(.horizontal)
                        .id(0)
                    if pageTwoAvailable {
                        heroPageTwo(height: pageHeight, gap: gap)
                            .containerRelativeFrame(.horizontal)
                            .id(1)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.paging)
            .scrollPosition(id: $heroPage)
            .frame(height: pageHeight)
            if pageTwoAvailable {
                HStack(spacing: 6) {
                    ForEach(0..<2, id: \.self) { index in
                        Circle()
                            .fill((heroPage ?? 0) == index
                                  ? Color.primary : Color.primary.opacity(0.25))
                            .frame(width: 6, height: 6)
                    }
                }
            }
        }
        .padding(.vertical, Theme.Spacing.sm)
        // 第二页/在听卡加载任务已统一挂在 body（full/shelvesOnly 分支），
        // 这里不再重复挂，避免 .full 模式双份请求。
        .onChange(of: model.activePlatform) { _, _ in
            heroPage = 0
        }
        .onChange(of: pageTwoAvailable) { _, available in
            // 第二页消失时页码归零（fix171 复核 S2），
            // 避免 scrollPosition 指向已消失的 id 后
            // 再出现时跳页。
            if !available { heroPage = 0 }
        }
    }

    private func heroPageOne(gap: CGFloat, heartbeatWidth: CGFloat,
                             rowHeight: CGFloat, dailyHeight: CGFloat) -> some View {
        VStack(spacing: gap) {
            dailyHeroCard(height: dailyHeight)
            HStack(alignment: .top, spacing: gap) {
                heartbeatHeroCard(height: rowHeight)
                    .frame(width: heartbeatWidth)
                roamHeroCard(height: rowHeight)
            }
        }
        .padding(.horizontal, Theme.Layout.contentInset)
    }

    // MARK: - 第二页模式卡（fix171）

    /// 第二页归属平台：随当前登录平台（网易云登录
    /// → 相似艺人+相似歌曲；QQ 登录 → 歌手漫游+
    /// 在听），不串数据。
    private var pageTwoPlatform: LXCatalogPlatform? {
        if isNetEaseHome {
            return account.isLoggedIn ? .wy : nil
        }
        if model.activePlatform == .tx, QQMusicSessionStore.shared.isLoggedIn {
            return .tx
        }
        return nil
    }

    private var pageTwoAvailable: Bool {
        guard let platform = pageTwoPlatform else { return false }
        switch platform {
        case .wy:
            return !(similarArtistSettled && similarArtistCard == nil
                     && similarSongsTracks.isEmpty)
        case .tx:
            return !(starMixSettled && starMixCard == nil
                     && listeningSettled && listeningCard == nil)
        default:
            return false
        }
    }

    private var pageTwoKey: String {
        // 猜你喜欢/相似艺人一路不依赖榜单（fix173）：
        // 榜单 id 不进本键，避免榜单落地重启任务把
        // 在途的猜你喜欢请求取消掉（日志 16:26:53
        // CancellationError 误报失败）。「在听」卡
        // 单独按榜单键加载（listeningChartKey）。
        "\(pageTwoPlatform?.rawValue ?? "-")|\(model.refreshGeneration)"
            + "|\(pluginManager.isBootstrapped)"
    }

    private var listeningChartKey: String {
        "\(pageTwoPlatform?.rawValue ?? "-")|\(listeningChart?.id ?? "-")"
            + "|\(model.refreshGeneration)"
    }

    /// 相似歌曲卡曲目：喜爱推荐 simiSong 轮换批次
    /// （recommendTracks），缺失时红心相似批次兜底。
    private var similarSongsTracks: [Track] {
        let pool = model.recommendTracks.isEmpty
            ? model.likedSimilarTracks : model.recommendTracks
        return notInterested.filterTracks(pool)
    }

    private var listeningChart: LXPlaylistSummary? {
        // 只认 QQ 热歌榜（fix171 复核 S1）：平台切换
        // 瞬态 lxToplists 可能残留他平台榜单，无热歌
        // 榜时卡隐藏，不拿别的榜冒充「大家都在听的
        // 热歌」。
        model.lxToplists.first { $0.source == .tx && $0.name.contains("热歌") }
    }

    private func loadPageTwoCards() async {
        guard let platform = pageTwoPlatform else { return }
        switch platform {
        case .wy:
            // 切平台清对侧卡片状态（fix171 复核 S2），
            // 回切时不闪旧平台数据。
            starMixCard = nil
            listeningCard = nil
            similarArtistSettled = false
            let card = await LXCatalogService.similarArtistCardData()
            guard !Task.isCancelled else { return }
            similarArtistCard = card
            similarArtistSettled = true
        case .tx:
            similarArtistCard = nil
            starMixSettled = false
            // 歌手漫游优先官方 AI Mix（fix265）：账号
            // 名下官方 Mix 歌单发现+取曲，卡面/起播形态
            // 不变；发现或取曲失败回退猜你喜欢流 id=99
            // （fix172），失败原因已记名日志，不冒充
            // 官方 Mix。「在听」卡由 listeningChartKey
            // 任务单独加载（fix173），榜单未落地时不
            // 取消本路请求。
            if let mix = await LXCatalogService.qqSingerMix(),
               let first = mix.tracks.first {
                guard !Task.isCancelled else { return }
                starMixCard = StarMixCardData(
                    radio: LXCatalogService.LXRadioSummary(
                        id: "mix:\(mix.playlistID)", title: mix.name,
                        coverURL: mix.coverURL
                            ?? first.album.picUrl?.resizedImageURL(1024)),
                    tracks: mix.tracks,
                    mixPlaylistID: mix.playlistID,
                    mixName: mix.name)
            } else {
                let guessTracks = (try? await LXCatalogService.qqGuessTracks(first: true)) ?? []
                guard !Task.isCancelled else { return }
                if let first = guessTracks.first {
                    starMixCard = StarMixCardData(
                        radio: LXCatalogService.LXRadioSummary(
                            id: "99", title: "猜你喜欢",
                            coverURL: first.album.picUrl?.resizedImageURL(1024)),
                        tracks: guessTracks)
                } else {
                    starMixCard = nil
                }
            }
            starMixSettled = true
        default:
            break
        }
    }

    /// 「在听」卡（fix173 从 loadPageTwoCards 拆出）：
    /// 依赖 QQ 热歌榜落地，单独按榜单键触发；榜单
    /// 未到时保持未落定占位，不拿别的榜冒充。
    private func loadListeningCard() async {
        guard pageTwoPlatform == .tx else {
            listeningCard = nil
            listeningSettled = true
            return
        }
        listeningSettled = false
        guard let chart = listeningChart else { return }
        let chartID = chart.id.hasPrefix("top:")
            ? String(chart.id.dropFirst(4)) : chart.id
        let detail = try? await LXCatalogService.toplistDetail(
            source: .tx, id: chartID)
        guard !Task.isCancelled, pageTwoPlatform == .tx else { return }
        let tracks = detail?.tracks ?? model.lxChartPreviews[chart.id] ?? []
        listeningCard = tracks.isEmpty
            ? nil : ListeningCardData(
                chartID: chart.id, chartName: chart.name, tracks: tracks)
        listeningSettled = true
    }

    private func heroPageTwo(height: CGFloat, gap: CGFloat) -> some View {
        HStack(alignment: .top, spacing: gap) {
            if pageTwoPlatform == .wy {
                if similarArtistCard != nil || !similarArtistSettled {
                    similarArtistCardView(height: height)
                }
                if !similarSongsTracks.isEmpty {
                    similarSongsCardView(height: height)
                }
            } else if pageTwoPlatform == .tx {
                if starMixCard != nil || !starMixSettled {
                    starMixCardView(height: height)
                }
                if listeningCard != nil || !listeningSettled {
                    listeningCardView(height: height)
                }
            }
        }
        .padding(.horizontal, Theme.Layout.contentInset)
        .frame(height: height)
    }

    // MARK: 第二页卡片视图

    /// 第二页卡通用骨架：标题左上、文案左下（fix171
    /// 定版），平台标识右上；文字走 ModeCardFont。
    private func pageTwoCardChrome<Artwork: View>(
        platform: LXCatalogPlatform,
        topLines: [(String, CGFloat)],
        bottomText: String,
        bottomTrailingPadding: CGFloat = 58,
        background: Color,
        @ViewBuilder artwork: @escaping (CGSize) -> Artwork
    ) -> some View {
        GeometryReader { geometry in
            ZStack(alignment: .bottomLeading) {
                background
                artwork(geometry.size)
                VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                    ForEach(Array(topLines.enumerated()), id: \.offset) { _, line in
                        Text(ModeCardFont.attributed(line.0, size: line.1))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                    }
                }
                .transaction { $0.animation = nil }
                .padding(.leading, Theme.Spacing.xxl)
                .padding(.trailing, 58)
                .padding(.top, Theme.Spacing.xl)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                Text(ModeCardFont.attributed(bottomText, size: 12.5))
                    .foregroundStyle(.white.opacity(0.85))
                    .lineLimit(1)
                    .transaction { $0.animation = nil }
                    .padding(.leading, Theme.Spacing.xxl)
                    .padding(.trailing, bottomTrailingPadding)
                    .padding(.bottom, Theme.Spacing.xl)
                    .frame(maxWidth: .infinity, alignment: .leading)
                PlatformGlyph(platform: platform, size: 18)
                    .foregroundStyle(.white)
                    .padding(Theme.Spacing.xl)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipped()
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous)
                    .strokeBorder(.white.opacity(0.12), lineWidth: 0.5)
            )
            .contentShape(Rectangle())
            .shadow(color: .black.opacity(0.16), radius: 10, y: 4)
        }
    }

    private func circleAvatar(url: URL?, diameter: CGFloat) -> some View {
        ZStack {
            Circle().fill(.white.opacity(0.22))
            if let url {
                CachedAsyncImage(url: url, maxPixelSize: 512)
                    .frame(width: diameter, height: diameter)
                    .clipShape(Circle())
            } else {
                Image(systemName: "person.fill")
                    .font(.system(size: diameter * 0.4))
                    .foregroundStyle(.white.opacity(0.7))
            }
        }
        .frame(width: diameter, height: diameter)
    }

    private func stackedCover(url: URL?, size: CGFloat, opacity: Double) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(.white.opacity(0.18))
            if let url {
                CachedAsyncImage(url: url, maxPixelSize: 512)
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
        }
        .frame(width: size, height: size)
        .opacity(opacity)
    }

    private func similarArtistCardView(height: CGFloat) -> some View {
        Button {
            playSimilarArtistRoam()
        } label: {
            pageTwoCardChrome(
                platform: .wy,
                topLines: [("相似艺人", 20)],
                bottomText: "从你喜欢的艺人听起",
                background: Color(red: 0.66, green: 0.72, blue: 0.70)
            ) { size in
                let center = min(size.width * 0.56, size.height * 0.34)
                let side = center * 0.62
                ZStack {
                    circleAvatar(
                        url: similarArtistCard?.similars.first
                            .flatMap { $0.avatarURL.flatMap { URL(string: $0) } },
                        diameter: side)
                        .offset(x: -size.width * 0.36)
                    circleAvatar(
                        url: similarArtistCard?.similars.dropFirst().first
                            .flatMap { $0.avatarURL.flatMap { URL(string: $0) } },
                        diameter: side)
                        .offset(x: size.width * 0.36)
                    circleAvatar(
                        url: similarArtistCard?.seedAvatarURL
                            ?? similarArtistCard?.similars.first
                                .flatMap { $0.avatarURL.flatMap { URL(string: $0) } },
                        diameter: center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .offset(y: -size.height * 0.06)
            }
        }
        .buttonStyle(.interactiveCard)
        // 数据未落定时占位卡不可点（fix171 复核 S3），
        // 不静默吞点按。
        .disabled(similarArtistCard == nil)
        .frame(maxWidth: .infinity)
        .frame(height: height)
    }

    private func similarSongsCardView(height: CGFloat) -> some View {
        Button {
            playSimilarSongs()
        } label: {
            pageTwoCardChrome(
                platform: .wy,
                topLines: [("相似歌曲", 20)],
                bottomText: "从你喜欢的歌听起",
                background: Color(red: 0.23, green: 0.14, blue: 0.13)
            ) { size in
                let cover = size.width * 0.5
                ZStack {
                    stackedCover(
                        url: similarSongsTracks.dropFirst().first?.album.picUrl?.resizedImageURL(512),
                        size: cover * 0.92, opacity: 0.35)
                        .offset(x: -size.width * 0.18)
                        .rotationEffect(.degrees(-4))
                    stackedCover(
                        url: similarSongsTracks.dropFirst(2).first?.album.picUrl?.resizedImageURL(512),
                        size: cover * 0.92, opacity: 0.35)
                        .offset(x: size.width * 0.18)
                        .rotationEffect(.degrees(4))
                    stackedCover(
                        url: similarSongsTracks.first?.album.picUrl?.resizedImageURL(512),
                        size: cover, opacity: 1)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .offset(y: -size.height * 0.06)
            }
        }
        .buttonStyle(.interactiveCard)
        .frame(maxWidth: .infinity)
        .frame(height: height)
    }

    /// 卡面曲目是否正在播：猜你喜欢流认电台 id，
    /// 官方 Mix 认当前曲在卡面队列内（fix265）。
    private var starMixIsCurrentQueue: Bool {
        guard let card = starMixCard else { return false }
        if card.mixPlaylistID != nil {
            guard let current = player.currentTrack else { return false }
            return card.tracks.contains { $0.playbackKey == current.playbackKey }
        }
        return player.starMixRadioID == card.radio.id
    }

    private var starMixCurrentLine: String {
        guard let card = starMixCard else { return "" }
        if starMixIsCurrentQueue, let track = player.currentTrack {
            return "\(track.name)-\(track.artists.first?.name ?? "")"
        }
        guard let track = card.tracks.first else { return card.radio.title }
        return "\(track.name)-\(track.artists.first?.name ?? "")"
    }

    /// 歌手漫游卡（fix265）：卡身点进官方 Mix 详情页，
    /// 卡上播放键直接起播不进详情（每日卡同形态：
    /// NavigationLink 卡身 + 独立播放键叠层）。
    private func starMixCardView(height: CGFloat) -> some View {
        ZStack(alignment: .bottomTrailing) {
            NavigationLink(value: Destination.qqSingerMix) {
                pageTwoCardChrome(
                    platform: .tx,
                    topLines: [("Star Mix", 23), ("歌手漫游", 14.5)],
                    bottomText: starMixCurrentLine,
                    bottomTrailingPadding: 72,
                    background: Color(red: 0.30, green: 0.28, blue: 0.30)
                ) { size in
                    ZStack {
                        if let url = starMixCard?.radio.coverURL
                            ?? starMixCard?.tracks.first?.album.picUrl?.resizedImageURL(1024) {
                            CachedAsyncImage(url: url, maxPixelSize: 1024)
                                .frame(width: size.width, height: size.height)
                                .clipped()
                        }
                        LinearGradient(
                            colors: [.black.opacity(0.45), .clear],
                            startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.4))
                        LinearGradient(
                            colors: [.clear, .black.opacity(0.55)],
                            startPoint: UnitPoint(x: 0.5, y: 0.55), endPoint: .bottom)
                    }
                    .frame(width: size.width, height: size.height)
                }
                .libraryZoomSource(Destination.qqSingerMix.zoomSourceID)
            }
            .buttonStyle(.interactiveCard)

            Button {
                playStarMix()
            } label: {
                Circle()
                    .fill(.white)
                    .frame(width: 44, height: 44)
                    .overlay(
                        Image(systemName: starMixIsCurrentQueue
                              && player.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(.black)
                    )
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(starMixCard == nil)
            .accessibilityLabel(Text(verbatim: starMixIsCurrentQueue && player.isPlaying
                                     ? "暂停歌手漫游" : "播放歌手漫游"))
            .padding(.trailing, Theme.Spacing.xl)
            .padding(.bottom, Theme.Spacing.xl)
        }
        .frame(maxWidth: .infinity)
        .frame(height: height)
    }

    /// 「在听」卡（fix265）：点进在听热度榜详情页
    /// （宿主自组榜，日榜/总榜胶囊分区），不再点卡
    /// 直接起播 QQ 热歌榜；卡面封面仍取热歌榜前列。
    private func listeningCardView(height: CGFloat) -> some View {
        NavigationLink(value: Destination.qqListeningHeat) {
            pageTwoCardChrome(
                platform: .tx,
                topLines: [("Listening", 23), ("在听", 14.5)],
                bottomText: "大家都在听的热歌",
                background: Color(red: 0.49, green: 0.49, blue: 0.49)
            ) { size in
                let cover = size.width * 0.6
                ZStack {
                    stackedCover(
                        url: listeningCard?.tracks.dropFirst(2).first?.album.picUrl?.resizedImageURL(512),
                        size: cover, opacity: 0.85)
                        .offset(x: size.width * 0.22)
                        .rotationEffect(.degrees(8))
                    stackedCover(
                        url: listeningCard?.tracks.dropFirst().first?.album.picUrl?.resizedImageURL(512),
                        size: cover, opacity: 0.95)
                        .offset(x: size.width * 0.11)
                        .rotationEffect(.degrees(4))
                    stackedCover(
                        url: listeningCard?.tracks.first?.album.picUrl?.resizedImageURL(512),
                        size: cover, opacity: 1)
                        .offset(x: -size.width * 0.06)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .offset(y: -size.height * 0.04)
            }
            .libraryZoomSource(Destination.qqListeningHeat.zoomSourceID)
        }
        .buttonStyle(.interactiveCard)
        .frame(maxWidth: .infinity)
        .frame(height: height)
    }

    // MARK: 第二页卡片播放

    private func playSimilarArtistRoam() {
        guard let card = similarArtistCard else { return }
        Task {
            let tracks = await LXCatalogService.similarArtistRoamTracks(card: card)
            guard !tracks.isEmpty else {
                FeedbackCenter.shared.show(
                    String(localized: "相似艺人暂时没有可播放的歌曲"), kind: .failure)
                return
            }
            player.play(tracks: tracks, source: .artist(Int(card.seedID) ?? 0),
                        context: nil)
        }
    }

    private func playSimilarSongs() {
        let tracks = similarSongsTracks
        guard !tracks.isEmpty else {
            FeedbackCenter.shared.show(
                String(localized: "相似歌曲暂时没有可播放的歌曲"), kind: .failure)
            return
        }
        player.play(tracks: tracks, source: .none, context: nil)
    }

    private func playStarMix() {
        guard let card = starMixCard else { return }
        if starMixIsCurrentQueue {
            player.togglePlayPause()
            return
        }
        if let mixPlaylistID = card.mixPlaylistID {
            // 官方 Mix 为有限歌单（fix265）：歌单上下文
            // 起播，不挂电台续拉，避免队尾混入猜你喜欢流。
            player.play(tracks: card.tracks, source: .none,
                        context: .lxPlaylist(platform: .tx, id: mixPlaylistID,
                                             name: card.mixName ?? "歌手漫游"))
        } else {
            player.play(tracks: card.tracks, source: .none,
                        context: .qqStarMix(radioID: card.radio.id, name: "歌手漫游"))
        }
    }

    /// 每日卡左上第二行日期（fix170）：沿现有卡片
    /// 日期样式「M月D日」。
    private var dailyDateText: String {
        let calendar = Calendar.current
        let month = calendar.component(.month, from: .now)
        let day = calendar.component(.day, from: .now)
        return "\(month)月\(day)日"
    }

    private var showsDailyPlayButton: Bool {
        if isNetEaseHome { return account.isLoggedIn }
        // QQ 每日 30 首已落地时播放键作用于每日曲目
        // （fix170）；其余 LX 平台沿用推荐流口径。
        if model.activePlatform == .tx, !model.dailyTracks.isEmpty { return true }
        return !model.recommendTracks.isEmpty
    }

    private func dailyHeroCard(height: CGFloat) -> some View {
        let dailyDest = Destination.daily(platform: model.activePlatform)
        return ZStack(alignment: .bottomTrailing) {
            NavigationLink(value: dailyDest) {
                HeroPlayCard(
                    eyebrow: nil,
                    title: "Daily 30",
                    subtitle: "今日限定好歌推荐",
                    topLines: ["Daily 30", dailyDateText],
                    coverURL: model.dailyFirstCover?.resizedImageURL(1024),
                    fallbackGradient: [Color(red: 0.16, green: 0.20, blue: 0.42),
                                       Color(red: 0.36, green: 0.24, blue: 0.62)],
                    platform: model.activePlatform,
                    height: height,
                    showsPlayGlyph: showsDailyPlayButton
                )
                .libraryZoomSource(dailyDest.zoomSourceID)
            }
            .buttonStyle(.plain)
            if showsDailyPlayButton {
                // 裸播放键：字形由卡面绘制，这里只叠透明点击区，
                // 点按播放全部每日推荐、不进详情页。
                Button {
                    playDaily()
                } label: {
                    Color.clear
                        .frame(width: 56, height: 56)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.trailing, Theme.Spacing.micro)
                .padding(.bottom, Theme.Spacing.none)
                .accessibilityLabel(Text(verbatim: "播放每日推荐"))
            }
        }
    }

    private func playDaily() {
        if isNetEaseHome || model.activePlatform == .tx {
            // 每日卡播放本平台官方每日曲目（fix170：
            // 网易云 dailySongs / QQ 每日 30 首）。
            Task {
                let tracks = await model.dailyTracksForPlayback()
                guard !tracks.isEmpty else {
                    FeedbackCenter.shared.show(String(localized: "每日推荐暂时不可用"), kind: .failure)
                    return
                }
                player.play(tracks: tracks, source: .daily,
                            context: .daily(platform: model.activePlatform))
            }
        } else if !model.recommendTracks.isEmpty {
            // 播放时现读过滤：标记「减少建议」后即时生效。
            let pool = notInterested.filterTracks(model.recommendTracks)
            if !pool.isEmpty {
                player.play(tracks: pool, source: .none, context: .daily)
            }
        }
    }

    private var lxHeartbeatHasSeeds: Bool {
        !model.lxLikedSimilarTracks.isEmpty
            || favorites.tracks.contains { ($0.source ?? "") == model.activePlatform.rawValue }
    }

    private var heartbeatSubtitle: String {
        if isNetEaseHome {
            return account.isLoggedIn ? "你的红心歌曲和相似推荐" : "登录后开启"
        }
        // QQ 心动走官方沉浸刷歌流（fix170），不需红心
        // 种子：按 QQ 登录态门控；酷狗/酷我无官方个
        // 性化流，维持种子口径。
        if model.activePlatform == .tx {
            return QQMusicSessionStore.shared.isLoggedIn
                ? "官方猜你喜欢沉浸刷歌" : "登录后开启"
        }
        return lxHeartbeatHasSeeds ? "你的红心歌曲和相似推荐" : "先红心几首歌吧"
    }

    private var showsHeartbeatPlayGlyph: Bool {
        if isNetEaseHome { return account.isLoggedIn }
        if model.activePlatform == .tx {
            return QQMusicSessionStore.shared.isLoggedIn
        }
        return lxHeartbeatHasSeeds
    }

    /// QQ 心动卡展示曲（fix217）：心动播放中跟随正在
    /// 播曲目（切歌即更新），未播时用预拉的心动流
    /// 首曲，与官方 For You 卡同口径（Star Mix 卡
    /// starMixCurrentLine 同形态）。
    private var qqHeartbeatDisplayTrack: Track? {
        if player.isQQHeartbeatActive, let current = player.currentTrack {
            return current
        }
        return qqHeartbeatPreviewTrack
    }

    private func heartbeatHeroCard(height: CGFloat) -> some View {
        Button {
            // 心动播放中再点 = 换种子重播（start 内部每次
            // 重新取种子）；未播时点按开播。
            if isNetEaseHome {
                startHeartbeatMode()
            } else {
                startLXHeartbeatMode()
            }
        } label: {
            if model.activePlatform == .tx {
                // QQ 心动卡改版（fix217）：照官方 For You
                // 卡——左上「For You / 猜你喜欢-沉浸刷歌」
                // 两行，封面作底图取展示曲封面，左下
                // 歌名+歌手小字（封面与歌名同源于展示
                // 曲，刷新/切歌同帧更新）；未登录左下
                // 保留「登录后开启」。
                HeroPlayCard(
                    eyebrow: nil,
                    title: "心动模式",
                    subtitle: QQMusicSessionStore.shared.isLoggedIn ? "" : "登录后开启",
                    topLines: ["For You", "猜你喜欢-沉浸刷歌"],
                    coverURL: qqHeartbeatDisplayTrack?.album.picUrl?.resizedImageURL(1024)
                        ?? heartbeatCovers.first
                        ?? likedSimilarDisplayTracks.first?.album.picUrl?.resizedImageURL(512),
                    fallbackGradient: [Color(red: 0.85, green: 0.19, blue: 0.41),
                                       Color(red: 0.98, green: 0.42, blue: 0.34)],
                    platform: model.activePlatform,
                    height: height,
                    showsPlayGlyph: showsHeartbeatPlayGlyph,
                    captionTitle: qqHeartbeatDisplayTrack?.name,
                    captionSubtitle: qqHeartbeatDisplayTrack?.artistNames
                )
            } else {
                HeroPlayCard(
                    eyebrow: nil,
                    title: "心动模式",
                    subtitle: heartbeatSubtitle,
                    topLines: ["心动模式"],
                    // 冷启动首帧封面兜底（fix208）：轮换
                    // 封面池要等 loadRotatingCovers 网络补齐
                    // 才有值，快照喜爱曲目自带封面 URL，
                    // 首帧先用它出图、轮换池落地后替换。
                    coverURL: heartbeatCovers.first
                        ?? likedSimilarDisplayTracks.first?.album.picUrl?.resizedImageURL(512),
                    fallbackGradient: [Color(red: 0.85, green: 0.19, blue: 0.41),
                                       Color(red: 0.98, green: 0.42, blue: 0.34)],
                    platform: model.activePlatform,
                    height: height,
                    showsPlayGlyph: showsHeartbeatPlayGlyph
                )
            }
        }
        .buttonStyle(.interactiveCard)
    }

    private func roamHeroCard(height: CGFloat) -> some View {
        Button {
            player.startFM()
        } label: {
            HeroPlayCard(
                eyebrow: nil,
                title: "漫游",
                subtitle: "多样频道无限畅听",
                topLines: ["漫游"],
                // 冷启动首帧封面兜底（fix208）：与心动
                // 卡同口径，轮换池未落地时先用推荐流
                // 首曲封面出图。
                coverURL: roamCovers.first
                    ?? model.recommendTracks.first?.album.picUrl?.resizedImageURL(512),
                fallbackGradient: [Color(red: 0.16, green: 0.20, blue: 0.42),
                                   Color(red: 0.36, green: 0.24, blue: 0.62)],
                platform: model.activePlatform,
                height: height,
                showsPlayGlyph: true
            )
        }
        .buttonStyle(.interactiveCard)
    }

    private func startHeartbeatMode() {
        guard LXCatalogPlatform.wy.isPluginAvailable else {
            FeedbackCenter.shared.show(String(localized: "网易云插件未启用"), kind: .failure)
            return
        }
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
            // 换种子口径：避开上一颗种子（红心数 > 1 时），
            // 播放中再点心动卡能听出换了种子。
            let seedPool = account.likedTrackIDs.filter { $0 != lastHeartbeatSeed }
            guard let seed = (seedPool.isEmpty ? account.likedTrackIDs : seedPool).randomElement() else {
                FeedbackCenter.shared.show(String(localized: "先收藏一些喜欢的歌曲吧"), kind: .info)
                return
            }
            lastHeartbeatSeed = seed
            do {
                let tracks = try await LXCatalogService.intelligenceList(platform: .wy, songID: seed, playlistID: likedList.id)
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

    private func startLXHeartbeatMode() {
        // QQ 心动模式（fix170）：起播队列拉 QQ 官方
        // 沉浸刷歌流（插件个性化电台/猜你喜欢连续
        // 流），听完由播放链续拉下一批；不再本地
        // 拼凑红心+相似队列。酷狗/酷我无官方个性化
        // 流能力，维持既有本地种子队列。
        if model.activePlatform == .tx {
            guard QQMusicSessionStore.shared.isLoggedIn else {
                FeedbackCenter.shared.show(String(localized: "登录 QQ 后即可使用心动模式"), kind: .failure)
                return
            }
            Task {
                do {
                    let tracks = try await LXCatalogService.immersiveStreamTracks(platform: .tx)
                    guard !tracks.isEmpty else {
                        FeedbackCenter.shared.show(String(localized: "心动模式暂时不可用"), kind: .failure)
                        return
                    }
                    player.play(tracks: tracks, source: .none, context: .qqHeartbeat)
                    FeedbackCenter.shared.show(String(localized: "已开启心动模式"), kind: .success)
                } catch {
                    FeedbackCenter.shared.show(error.localizedDescription, kind: .failure)
                }
            }
            return
        }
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

    // MARK: - 推荐歌单（私人雷达打头）

    private var recommendPlaylistsSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            HomeSectionHeader(title: "推荐歌单", platforms: [model.activePlatform]) {
                NavigationLink(value: Destination.homePlaylistsAll(platform)) {
                    Text("查看全部")
                        .font(AppFont.font(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
            HorizontalShelfRow(rowHeight: 196) {
                if isNetEaseHome {
                    ForEach(recommendShelfItems(radar: filteredRadarPlaylists,
                                                recommend: filteredRecommendPlaylists,
                                                limit: 16)) { item in
                        switch item {
                        case .radar(let radar):
                            RadarPlaylistCard(radar: radar).equatable()
                        case .playlist(let playlist):
                            NetEasePlaylistCard(playlist: playlist).equatable()
                        }
                    }
                } else {
                    ForEach(lxShelfPlaylists) { playlist in
                        LXPlaylistCard(playlist: playlist).equatable()
                    }
                }
            }
            .onAppear { prefetchHomePlaylistCovers() }
        }
    }

    /// 推荐歌单货架封面预取（#137）：货架至多 16 张，
    /// 出现时整架预热（内存命中自动跳过），横滑不闪块。
    private func prefetchHomePlaylistCovers() {
        var urls: [URL] = []
        urls += filteredRadarPlaylists.compactMap { $0.coverURL?.resizedImageURL(480) }
        urls += filteredRecommendPlaylists.prefix(16).compactMap { $0.coverURL?.resizedImageURL(480) }
        urls += lxShelfPlaylists.compactMap { $0.coverURL?.resizedImageURL(480) }
        ImageCache.prefetch(urls: urls, maxPixelSize: 480)
    }

    // 关注歌手板块（预取/横滑排/菜单/官方拉取/派生）
    // 已拆为 HomeFollowedArtistsSection 子视图（perf
    // fix 2.14），见文件后部。

#if os(macOS)
    private var homePlatformPicker: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            Text("首页推荐平台")
                .font(AppFont.font(.subheadline, weight: .medium))
                .foregroundStyle(.secondary)

            HStack(spacing: Theme.Spacing.lg) {
                ForEach(homePlatforms) { platform in
                    Button {
                        selectHomePlatform(platform)
                    } label: {
                        HStack(spacing: Theme.Spacing.sm) {
                            PlatformGlyph(platform: platform, size: 16)
                            // 选中态不用对勾：胶囊变强调色 +
                            // 文字加粗区分（图标随前景色变白）。
                            Text(platform.displayName)
                                .font(AppFont.font(size: 13, weight: isHomePlatform(platform) ? .bold : .medium))
                        }
                        .font(AppFont.font(size: 13, weight: .medium))
                        .foregroundStyle(isHomePlatform(platform) ? .white : .primary)
                        .padding(.horizontal, Theme.Spacing.xxl)
                        .padding(.vertical, Theme.Spacing.md)
                        .background(isHomePlatform(platform) ? Theme.accent : Color.secondary.opacity(0.12))
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .frame(minHeight: 32)
                }
            }
        }
        .padding(.top, Theme.Spacing.xs)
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

    private func loadingBody(width: CGFloat) -> some View {
        // 骨架与 loadedSections 同构同高（#123）：三卡区同
        // 公式，下方三板块用与落地后等高的占位，骨架→内容
        // 切换全程不跳动、不重叠。
        let gap: CGFloat = 10
        let contentWidth = max(width - Theme.Layout.contentInset * 2, 0)
        let rowWidth = max(contentWidth - gap, 0)
        let heartbeatWidth = min(max(rowWidth * 0.42, 136), 164)
        let rowHeight = min(max(rowWidth * 0.40, 136), 156)
        return SkeletonTimelineScope {
        VStack(alignment: .leading, spacing: Theme.Spacing.none) {
            if displayMode == .full {
                VStack(spacing: gap) {
                    SkeletonView(cornerRadius: Theme.Radius.large)
                        .frame(height: rowHeight + 40)
                    HStack(spacing: gap) {
                        SkeletonView(cornerRadius: Theme.Radius.large)
                            .frame(width: heartbeatWidth, height: rowHeight)
                        SkeletonView(cornerRadius: Theme.Radius.large)
                            .frame(width: max(rowWidth - heartbeatWidth, 0), height: rowHeight)
                    }
                }
                .padding(.horizontal, Theme.Layout.contentInset)
                .padding(.vertical, Theme.Spacing.sm)
            }

            if likedSectionApplicable {
                likedSectionPlaceholder
                    .padding(.top, Theme.Spacing.xxl)
            }

            revisitSectionPlaceholder
                .padding(.top, Theme.Spacing.xxl)

            if model.personalApplicable {
                personalSectionPlaceholder
                    .padding(.top, Theme.Spacing.xxl)
            }

            playlistsSectionPlaceholder
                .padding(.top, Theme.Spacing.xxl)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// 「重温曾经你最爱听的歌」板块子视图（perf fix 2.14 整页重绘收窄）：
/// 拉取网易云音乐 / QQ 音乐官方听歌排行数据流（总榜/历史优先），
/// 分页横滑展示与占位判定全部收在本子视图内。父页只经 emptyAndSettled
/// 一位绑定读「已落定且为空」供底部空态判定，不再整页重算。
private struct HomeRevisitFavoritesSection: View {
    @Binding var emptyAndSettled: Bool
    let platform: LXCatalogPlatform
    let homeLoaded: Bool

    private var player: PlayerService { PlayerService.shared }
    private var notInterested = NotInterestedStore.shared
    @Environment(AccountStore.self) private var account

    @State private var rawRecords: [PlayRecordItem] = []
    @State private var playCountsByKey: [String: Int] = [:]
    @State private var settled = false
    @State private var currentPage: Int? = 0
    @State private var pages: [[Track]] = []
    @State private var renderedKeys: [String] = []

    init(emptyAndSettled: Binding<Bool>, platform: LXCatalogPlatform, homeLoaded: Bool) {
        self._emptyAndSettled = emptyAndSettled
        self.platform = platform
        self.homeLoaded = homeLoaded
    }

    private var displayTracks: [Track] {
        let normalized = rawRecords.map { $0.song.normalizedForLXPlayback() }
        let filtered = notInterested.filterTracks(normalized)
        return Array(HomeTrackDedupe.unique(filtered).prefix(24))
    }

    private var displayPages: [[Track]] {
        pages.isEmpty ? Self.chunked(displayTracks) : pages
    }

    private static func chunked(_ tracks: [Track]) -> [[Track]] {
        stride(from: 0, to: tracks.count, by: 3).map { start in
            Array(tracks[start..<min(start + 3, tracks.count)])
        }
    }

    var body: some View {
        Group {
            if !displayTracks.isEmpty {
                section
                    .padding(.top, Theme.Spacing.xxl)
            } else if !settled {
                Self.placeholder(platform: platform)
                    .padding(.top, Theme.Spacing.xxl)
            }
        }
        .task(id: "\(platform.rawValue)|\(homeLoaded)|\(OfficialCollectionsService.isLoggedIn(platform))|\(account.profile?.userId ?? 0)|\(LXCatalogPlatform.wy.isPluginAvailable)|\(LXCatalogPlatform.tx.isPluginAvailable)") {
            await loadRevisitFavorites()
        }
        .task(id: displayTracks.map(\.playbackKey)) {
            reconcilePages()
        }
        .onChange(of: platform) { _, _ in
            settled = false
            rawRecords = []
            playCountsByKey = [:]
            pages = []
            renderedKeys = []
            currentPage = 0
        }
        .onChange(of: displayTracks.isEmpty && settled) { _, value in
            emptyAndSettled = value
        }
    }

    private var section: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            HomeSectionHeader(title: "重温曾经你最爱听的歌", platforms: [platform]) {
                NavigationLink(value: Destination.listeningRank(platform)) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .background(Color.secondary.opacity(0.12), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(verbatim: "查看全部听歌排行"))
            }
            pager
        }
    }

    @ViewBuilder
    private var pager: some View {
        GeometryReader { geo in
            let isPad = UIDevice.current.userInterfaceIdiom == .pad
            let rawWidth = max(geo.size.width - Theme.Layout.contentInset * 2 - 28, 220)
            let pageWidth = isPad ? min(rawWidth, 320) : rawWidth
            if #available(iOS 17.0, macOS 14.0, *) {
                ScrollView(.horizontal, showsIndicators: false) {
                    pageStack(pageWidth: pageWidth, spacing: isPad ? Theme.Spacing.md : Theme.Spacing.xl)
                        .scrollTargetLayout()
                }
                .scrollTargetBehavior(.viewAligned)
                .scrollPosition(id: $currentPage)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    pageStack(pageWidth: pageWidth, spacing: isPad ? Theme.Spacing.md : Theme.Spacing.xl)
                }
            }
        }
        .frame(height: 168)
    }

    private func pageStack(pageWidth: CGFloat, spacing: CGFloat) -> some View {
        let queue = displayTracks
        let currentKey = player.currentTrack?.playbackKey
        let isPlaying = player.isPlaying
        return LazyHStack(alignment: .top, spacing: spacing) {
            ForEach(Array(displayPages.enumerated()), id: \.offset) { index, pageTracks in
                VStack(spacing: Theme.Spacing.none) {
                    ForEach(pageTracks, id: \.playbackKey) { track in
                        LikedSimilarTrackRow(
                            track: track,
                            reason: subtitle(for: track),
                            isCurrent: track.playbackKey == currentKey,
                            isPlayingCurrent: track.playbackKey == currentKey && isPlaying
                        ) {
                            PlayerService.shared.play(
                                tracks: queue, source: .none,
                                startAt: track, context: nil)
                        }
                        .equatable()
                        if track.playbackKey != pageTracks.last?.playbackKey {
                            Divider().padding(.leading, 54)
                        }
                    }
                }
                .frame(width: pageWidth)
                .id(index)
            }
        }
        .padding(.horizontal, Theme.Layout.contentInset)
        .padding(.vertical, Theme.Spacing.micro)
    }

    private func subtitle(for track: Track) -> String? {
        guard let count = playCountsByKey[track.playbackKey], count > 0 else {
            return nil
        }
        let artist = track.artistNames
        return artist.isEmpty ? "听过 \(count) 次" : "\(artist) · 听过 \(count) 次"
    }

    private func reconcilePages() {
        let newKeys = displayTracks.map(\.playbackKey)
        let newPages = Self.chunked(displayTracks)
        let oldKeys = renderedKeys
        let page = currentPage ?? 0
        let anchorKey = pages.indices.contains(page) ? pages[page].first?.playbackKey : nil
        pages = newPages
        renderedKeys = newKeys
        guard !oldKeys.isEmpty, !newPages.isEmpty else {
            currentPage = 0
            return
        }
        if let anchorKey, let anchorIndex = newKeys.firstIndex(of: anchorKey) {
            currentPage = anchorIndex / 3
            return
        }
        let overlap = Set(oldKeys).intersection(Set(newKeys)).count
        if overlap * 2 >= oldKeys.count {
            currentPage = min(page, newPages.count - 1)
        } else {
            currentPage = 0
        }
    }

    static func placeholder(platform: LXCatalogPlatform) -> some View {
        SkeletonTimelineScope {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            HomeSectionHeader(title: "重温曾经你最爱听的歌", platforms: [platform])
            SkeletonView(cornerRadius: Theme.Radius.standard)
                .frame(height: 168)
                .padding(.horizontal, Theme.Layout.contentInset)
            Color.clear.frame(height: 8)
        }
        }
    }

    private func loadRevisitFavorites() async {
        let targetPlatform = platform
        guard OfficialCollectionsService.hasOfficialAccount(targetPlatform),
              OfficialCollectionsService.isLoggedIn(targetPlatform) else {
            if !rawRecords.isEmpty {
                rawRecords = []
                playCountsByKey = [:]
            }
            settled = true
            return
        }

        let loaded: [PlayRecordItem]
        switch targetPlatform {
        case .wy:
            let uid = account.profile?.userId ?? 0
            let allTime = (try? await LXCatalogService.playRanking(
                platform: .wy, uid: uid, week: false)) ?? []
            if !allTime.isEmpty {
                loaded = allTime
            } else {
                loaded = (try? await LXCatalogService.playRanking(
                    platform: .wy, uid: uid, week: true)) ?? []
            }
        case .tx:
            loaded = await loadQQOfficialRevisitRecords()
        case .kg, .kw, .aggregate:
            loaded = []
        }

        guard !Task.isCancelled, self.platform == targetPlatform else { return }
        var counts: [String: Int] = [:]
        for item in loaded {
            let key = item.song.normalizedForLXPlayback().playbackKey
            if counts[key] == nil, item.playCount > 0 {
                counts[key] = item.playCount
            }
        }
        rawRecords = loaded
        playCountsByKey = counts
        settled = true
    }

    private func loadQQOfficialRevisitRecords() async -> [PlayRecordItem] {
        let periods = LXCatalogService.rankingPeriods(platform: .tx)
        if let preferred = periods.first(where: { period in
            let t = period.title
            return t.contains("总") || t.contains("全")
                || t.contains("历史") || t.contains("累计") || t.contains("年")
        }) ?? periods.last {
            if let records = try? await LXCatalogService.listeningRank(
                platform: .tx, period: preferred.value),
               !records.isEmpty {
                return records
            }
        }
        // 兜底直拉 QQ 官方 ListenReportSvr.GetRank（年/总 -> 月 -> 周）。
        for rankType in [4, 3, 2] {
            if Task.isCancelled { return [] }
            guard let data = try? await QQDurationReporter.shared.hostMusicuData(
                module: "music.individuation.ListenReportSvr",
                method: "GetRank",
                param: ["type": rankType, "uin": "", "version": "v2", "token": ""]
            ) else { continue }
            guard let rows = data["rank"] as? [[String: Any]], !rows.isEmpty else { continue }
            let parsed: [PlayRecordItem] = rows.compactMap { row in
                let rawTrack = (row["track"] as? [String: Any]) ?? row
                guard let track = QQGuessStreamClient.track(
                    fromQQSongObject: QQGuessStreamClient.unwrap(rawTrack)) else {
                    return nil
                }
                let count = (row["listenCnt"] as? Int)
                    ?? (row["listenCnt"] as? NSNumber)?.intValue
                    ?? 0
                return PlayRecordItem(playCount: count, score: 0, song: track)
            }
            if !parsed.isEmpty {
                return parsed
            }
        }
        return []
    }
}

/// 关注歌手条目（推荐页横滑排与合并口径共用）。
struct FollowedArtistEntry: Identifiable {
    let id: String
    let name: String
    let avatarURL: String?
    let subtitle: String
    let destination: Destination

    /// 关注歌手合并口径（推荐页板块与全量页共用）：官方在前、
    /// 本地在后、待删意图不显示、按平台|id 去重；排序按最近
    /// 播放的歌手顺序。
    @MainActor
    static func merged(platform: LXCatalogPlatform,
                       official: [OfficialCollectionsService.ArtistItem],
                       favoriteItems: [FavoriteCollection],
                       recentNames: [String]) -> [FollowedArtistEntry] {
        var entries: [FollowedArtistEntry] = []
        var seen = Set<String>()
        for artist in official {
            guard PendingFavoriteSyncStore.shared.intent(
                kind: .artist, source: platform.rawValue, providerID: artist.id) != false
            else { continue }
            let key = "\(platform.rawValue)|\(artist.id)"
            guard seen.insert(key).inserted else { continue }
            entries.append(FollowedArtistEntry(
                id: "official|\(key)",
                name: artist.name,
                avatarURL: artist.avatarURL,
                subtitle: platform.displayName,
                destination: artist.source == .wy && Int(artist.id) != nil
                    ? .artist(Int(artist.id) ?? 0, seedName: artist.name, seedAvatarURL: artist.avatarURL?.resizedImageURL(512))
                    : .lxArtist(source: artist.source, name: artist.name,
                                avatarURL: artist.avatarURL, artistID: artist.id)))
        }
        for item in favoriteItems where item.kind == .artist && item.source == platform.rawValue {
            let artistID = item.providerID.hasPrefix("name:") ? nil : item.providerID
            let key = "\(platform.rawValue)|\(artistID ?? "name:\(item.name)")"
            guard seen.insert(key).inserted else { continue }
            entries.append(FollowedArtistEntry(
                id: "favorite|\(item.id)",
                name: item.name,
                avatarURL: item.coverURL,
                subtitle: "本地收藏",
                destination: platform == .wy && Int(item.providerID) != nil
                    ? .artist(Int(item.providerID) ?? 0, seedName: item.name, seedAvatarURL: item.coverURL?.resizedImageURL(512))
                    : .lxArtist(source: platform, name: item.name,
                                avatarURL: item.coverURL, artistID: artistID)))
        }
        var recentRank: [String: Int] = [:]
        for (index, name) in recentNames.enumerated() {
            recentRank[name] = index
        }
        return entries.enumerated().sorted { lhs, rhs in
            let lRank = recentRank[lhs.element.name] ?? Int.max
            let rRank = recentRank[rhs.element.name] ?? Int.max
            return lRank == rRank ? lhs.offset < rhs.offset : lRank < rRank
        }.map(\.element)
    }

    /// 关注歌手长按菜单模型（推荐页板块与全量页共用）：
    /// toggle 后回调 reload 刷新官方列表，本地意图由
    /// FavoritesStore 变化驱动界面重算。
    @MainActor
    static func menuModel(entry: FollowedArtistEntry, platform: LXCatalogPlatform,
                          reload: @escaping () async -> Void) -> ArtistMenuModel {
        let artistID: String?
        switch entry.destination {
        case .artist(let id, _, _):
            artistID = String(id)
        case .lxArtist(_, _, _, let id):
            artistID = id
        default:
            artistID = nil
        }
        let providerID = artistID ?? "name:\(entry.name)"
        return ArtistMenuModel(
            name: entry.name,
            avatarURL: entry.avatarURL?.resizedImageURL(256),
            destination: entry.destination,
            platform: platform,
            artistID: artistID,
            isFollowed: {
                OfficialCollectionsService.entityDisplayCollected(
                    kind: .artist, platform: platform, providerID: providerID,
                    officialState: true)
            },
            toggleFollow: {
                let target = !OfficialCollectionsService.entityDisplayCollected(
                    kind: .artist, platform: platform, providerID: providerID,
                    officialState: true)
                OfficialCollectionsService.setEntityCollected(
                    kind: .artist, platform: platform, providerID: providerID,
                    name: entry.name, coverURL: entry.avatarURL,
                    subtitle: platform.displayName, collected: target)
                Task { await reload() }
            },
            fetchHotTracks: {
                await ArtistHotTracks.fetch(
                    platform: platform, name: entry.name, artistID: artistID)
            },
            shareContent: OfficialShareLinkBuilder.artistContent(
                platform: platform, id: artistID ?? "", name: entry.name,
                coverURL: entry.avatarURL?.resizedImageURL(512)),
            playSource: platform == .wy
                ? (artistID.flatMap(Int.init).map { PlaySource.artist($0) } ?? .none)
                : .none,
            playContext: platform == .wy
                ? artistID.flatMap(Int.init).map { PlayContext.artist(id: $0, name: entry.name) }
                : nil)
    }
}

// MARK: - 三卡片与发现页热议大卡共用的卡面语言（#120）

/// 封面背景 + 底部渐隐交界 + 文字左下 + 裸播放键右下 +
/// 平台标识右上。播放字形只是视觉：整卡点按由调用方
/// 决定（心动/漫游整卡按钮；每日/热议叠透明播放点击区）。
struct HeroPlayCard: View {
    var eyebrow: String?
    let title: String
    let subtitle: String
    /// 模式卡版式（fix170）：左上两行文字（每日卡
    /// 「Daily 30」+ 日期、心动/漫游单行标题），
    /// 左下只留 subtitle 一行；三卡文字走
    /// ModeCardFont 规定字体。空数组为原版式
    /// （发现页热议大卡等沿用）。
    var topLines: [String] = []
    var coverURL: URL?
    var fallbackGradient: [Color]
    let platform: LXCatalogPlatform
    /// 卡片确切高度：由调用方定死（每日卡恒高于心动/
    /// 漫游行、心动/漫游同高）。卡面内部以 GeometryReader
    /// 按此高度约束封面图，绝不依赖父级 proposal——
    /// NavigationLink 标签拿到的是 ideal-size 提议，
    /// 只靠 frame(maxHeight:) 时方形封面会按宽度推出
    /// 等高、溢出卡片盖住页面大标题（#121 根因）。
    let height: CGFloat
    var showsPlayGlyph: Bool = true
    /// 左下曲目题注（fix217 QQ 心动卡）：歌名+歌手
    /// 小字，与封面同源于展示曲、随刷新/切歌同步
    /// 更新；nil 不显示（其余卡面不变）。
    var captionTitle: String? = nil
    var captionSubtitle: String? = nil
    /// 封面自恢复计数（fix224）：自恢复拉取成功后
    /// 递增，CachedAsyncImage 以新身份重建、init
    /// 同步种子内存命中直接上屏（无占位闪烁）。
    @State private var coverRecoveryNonce = 0

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .bottomLeading) {
                if let coverURL {
                    CachedAsyncImage(url: coverURL, maxPixelSize: 1024)
                        .id("\(coverURL.absoluteString)#\(coverRecoveryNonce)")
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .clipped()
                } else {
                    LinearGradient(colors: fallbackGradient, startPoint: .topLeading, endPoint: .bottomTrailing)
                        .frame(width: geometry.size.width, height: geometry.size.height)
                    RadialGradient(colors: [.white.opacity(0.18), .clear],
                                   center: .topLeading, startRadius: 0, endRadius: 220)
                        .frame(width: geometry.size.width, height: geometry.size.height)
                }
            // 渐隐交界：上部透明、底部压暗，文字与封面自然交界。
            LinearGradient(colors: [.clear, .black.opacity(0.78)],
                           startPoint: UnitPoint(x: 0.5, y: 0.35), endPoint: .bottom)
            if !topLines.isEmpty {
                // 模式卡顶部压暗（fix170）：左上文字落在
                // 封面上部，顶部渐隐保证亮色封面下可读。
                LinearGradient(colors: [.black.opacity(0.42), .clear],
                               startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.42))
                VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                    ForEach(Array(topLines.enumerated()), id: \.offset) { index, line in
                        Text(ModeCardFont.attributed(line, size: index == 0 ? 18 : 12))
                            .foregroundStyle(index == 0 ? .white : .white.opacity(0.85))
                            .lineLimit(1)
                    }
                }
                .transaction { $0.animation = nil }
                .padding(.leading, Theme.Spacing.xxl)
                .padding(.trailing, 58)
                .padding(.top, Theme.Spacing.xl)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                if topLines.isEmpty {
                    if let eyebrow {
                        Text(verbatim: eyebrow)
                            .font(AppFont.font(size: 11, weight: .medium))
                            .foregroundStyle(.white.opacity(0.85))
                            .lineLimit(1)
                    }
                    Text(verbatim: title)
                        .font(AppFont.font(size: 18, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(verbatim: subtitle)
                        .font(AppFont.font(size: 11.5))
                        .foregroundStyle(.white.opacity(0.8))
                        .lineLimit(1)
                } else if !subtitle.isEmpty {
                    Text(ModeCardFont.attributed(subtitle, size: 11.5))
                        .foregroundStyle(.white.opacity(0.8))
                        .lineLimit(1)
                }
            }
            // 卡内文字更新直接替换（#123）：占位文案切到
            // 真实文案时不交叉淡化、不叠影（每日卡标题、
            // 心动副标题同口径）。
            .transaction { $0.animation = nil }
            .padding(.leading, Theme.Spacing.xxl)
            .padding(.trailing, 58)
            .padding(.bottom, Theme.Spacing.xl)
            .frame(maxWidth: .infinity, alignment: .leading)
            PlatformGlyph(platform: platform, size: 18)
                .foregroundStyle(.white)
                .padding(Theme.Spacing.xl)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            if showsPlayGlyph {
                Image(systemName: "play.fill")
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.trailing, Theme.Spacing.page)
                    .padding(.bottom, Theme.Spacing.xxl)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
            }
            if let captionTitle {
                // 左下题注（fix217）：歌名+歌手左下小字，
                // 与封面同源于展示曲、刷新/切歌同帧更
                // 新；底部渐隐保证深浅两模式封面上可
                // 读，更新直接替换不淡化（#123 同口径）。
                VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                    // 字体定版（fix217）：左下歌名/歌手走
                    // ModeCardFont 分段——中文 MiSans
                    // Medium 500、拉丁 Poppins ExtraBold
                    // （包内静态字实际 800 档）、数字
                    // Poppins Bold 700，与左上两行同体系。
                    Text(ModeCardFont.attributed(captionTitle, size: 12))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if let captionSubtitle, !captionSubtitle.isEmpty {
                        Text(ModeCardFont.attributed(captionSubtitle, size: 10.5))
                            .foregroundStyle(.white.opacity(0.8))
                            .lineLimit(1)
                    }
                }
                .transaction { $0.animation = nil }
                .padding(.leading, Theme.Spacing.xxl)
                .padding(.trailing, 58)
                .padding(.bottom, Theme.Spacing.xl)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipped()
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous)
                    .strokeBorder(.white.opacity(0.12), lineWidth: 0.5)
            )
            .contentShape(Rectangle())
            .shadow(color: .black.opacity(0.16), radius: 10, y: 4)
        }
        .frame(height: height)
        // 封面自恢复（fix224）：CachedAsyncImage 的
        // 加载任务单发失败后身份不变、视图不重现
        // 即永不重试（冷启动网络拥塞期真机复现：
        // 每日卡封面一直不出、手动刷新才出）。卡
        // 面自带有界恢复环：3s/10s/30s/90s/240s
        // 逐轮先查内存（视图任务已上屏即退出），
        // 未命中则主动拉取，成功后递增计数重建
        // 图片视图拾取内存图；coverURL 变化或视图
        // 消失即取消。正常路径首轮即内存命中退出，
        // 不增加请求（与在途拉取合并同键）。
        .task(id: coverURL) {
            guard let coverURL else { return }
            let delays: [Duration] = [.seconds(3), .seconds(10), .seconds(30), .seconds(90), .seconds(240)]
            for delay in delays {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
                if ImageCache.shared.cachedImage(for: coverURL, maxPixelSize: 1024) != nil {
                    return
                }
                if await ImageCache.shared.image(for: coverURL, maxPixelSize: 1024) != nil {
                    guard !Task.isCancelled else { return }
                    coverRecoveryNonce += 1
                    return
                }
            }
        }
    }
}

/// 两页统一分区头：平台图标 + 文字标题 + 右侧入口
/// （圆箭头/查看全部）。平台图标（build130）用全软件
/// 同源的 PlatformGlyph 模板字形（网易云螺旋音符 /
/// QQ 圆内镂空八分音符），.primary 着色随 App 内深浅
/// 切换；单平台分区传当前平台一枚，双平台混合分区
/// （官方音乐动态）传两枚并排。空数组不显示图标。
struct HomeSectionHeader<Trailing: View>: View {
    let title: LocalizedStringKey
    var platforms: [LXCatalogPlatform] = []
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(alignment: .center, spacing: Theme.Spacing.md) {
            if !platforms.isEmpty {
                HStack(spacing: Theme.Spacing.xs) {
                    ForEach(platforms) { platform in
                        PlatformGlyph(platform: platform, size: 20)
                            .foregroundStyle(.primary)
                    }
                }
            }
            Text(title)
                .font(AppFont.font(.title2, weight: .semibold))
                .foregroundStyle(.primary)
            Spacer(minLength: Theme.Spacing.none)
            trailing()
        }
        .padding(.horizontal, Theme.Layout.contentInset)
    }
}

extension HomeSectionHeader where Trailing == EmptyView {
    init(title: LocalizedStringKey) {
        self.init(title: title) { EmptyView() }
    }

    init(title: LocalizedStringKey, platforms: [LXCatalogPlatform]) {
        self.init(title: title, platforms: platforms) { EmptyView() }
    }
}

/// 两页横滑排：LazyHStack 真懒加载、行高固定（审计 #6），
/// 两端留白与 Shelf 同口径。
struct HorizontalShelfRow<Content: View>: View {
    var rowHeight: CGFloat
    @ViewBuilder var content: () -> Content

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: Theme.Spacing.xl) {
                edgeInset
                content()
                edgeInset
            }
            .frame(height: rowHeight)
            .padding(.vertical, Theme.Spacing.xs)
        }
        .compatScrollClipDisabled()
    }

    private var edgeInset: some View {
        Color.clear.frame(width: max(0, Theme.Layout.contentInset - 12), height: 1)
    }
}

// MARK: - 根据你喜爱的歌曲推荐（每列 3 首横滑翻列）

/// 推荐理由行：Equatable 只比 key + 展示字段（审计 #3），
/// 播放状态以值传入，未变化的行不重绘。
struct LikedSimilarTrackRow: View, Equatable {
    var fontVersion: Int = AppFont.version
    let track: Track
    var reason: String?
    var isCurrent = false
    var isPlayingCurrent = false
    let action: () -> Void

    static func == (lhs: LikedSimilarTrackRow, rhs: LikedSimilarTrackRow) -> Bool {
        lhs.fontVersion == rhs.fontVersion
            && lhs.track.playbackKey == rhs.track.playbackKey
            && lhs.track.name == rhs.track.name
            && lhs.track.artistNames == rhs.track.artistNames
            && lhs.track.album == rhs.track.album
            && lhs.track.artists == rhs.track.artists
            && lhs.reason == rhs.reason
            && lhs.isCurrent == rhs.isCurrent
            && lhs.isPlayingCurrent == rhs.isPlayingCurrent
    }

    var body: some View {
        // 2026-12-28 紧凑改版：去掉行首空白声波槽位（正在
        // 播放时仍保持歌名主题色高亮），行尾补 ••• 菜单键；
        // 行间细分割线由宿主按列补（对齐文字左缘）。
        HStack(spacing: Theme.Spacing.sm) {
            Button(action: action) {
                HStack(spacing: Theme.Spacing.lg) {
                    CachedAsyncImage(url: track.album.picUrl?.resizedImageURL(160))
                        .frame(width: 44, height: 44)
                        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.thumb, style: .continuous))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(track.name)
                            .font(AppFont.font(size: 15, weight: .medium))
                            .foregroundStyle(isCurrent ? Theme.accent : .primary)
                            .lineLimit(1)
                        Text(reason ?? track.artistNames)
                            .font(AppFont.font(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: Theme.Spacing.none)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: "播放 \(track.name)"))
            TrackEllipsisMenuButton(track: track)
        }
        .frame(height: 52)
        .trackContextMenu(track: track)
    }
}

/// 分页状态（currentPage）收在本子树内（审计 #1 口径）：
/// 横滑翻列只重算本区，页面 body 不随滚动帧重算。
struct LikedSimilarPagerSection: View {
    let tracks: [Track]
    let seedNames: [String: String]
    let currentKey: String?
    let isPlaying: Bool
    /// 分区标题平台图标（build130）：当前平台字形。
    let platform: LXCatalogPlatform
    let onPlay: (Track) -> Void

    @State private var currentPage: Int? = 0
    /// 分组结果缓存：曲目变化时重算，不在 body 内现算。
    @State private var pages: [[Track]] = []
    /// 上一轮已渲染的曲目键序：页码重置只认集合实质
    /// 变化（#137 A3），后台小更新不踢回第一页。
    @State private var renderedKeys: [String] = []

    /// 首帧缓存未落地时直接按当前曲目分组渲染，分页区
    /// 不先空白一帧（#137 A3）；缓存落地后以缓存为准。
    private var displayPages: [[Track]] {
        pages.isEmpty ? Self.chunked(tracks) : pages
    }

    private static func chunked(_ tracks: [Track]) -> [[Track]] {
        // 去重（build-164 崩溃修复）：插件供数可能带重复
        // playbackKey，ForEach 重复 id 会触发 SwiftUI 图断言。
        var seen = Set<String>()
        let unique = tracks.filter { seen.insert($0.playbackKey).inserted }
        return stride(from: 0, to: unique.count, by: 3).map { start in
            Array(unique[start..<min(start + 3, unique.count)])
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            HomeSectionHeader(title: "根据你喜爱的歌曲推荐", platforms: [platform]) {
                NavigationLink(value: Destination.likedSimilarAll(platform)) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .background(Color.secondary.opacity(0.12), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(verbatim: "查看全部推荐歌曲"))
            }
            pager
        }
        .task(id: tracks.map(\.playbackKey)) {
            reconcilePages()
        }
    }

    /// 曲目变化时对齐分页与页码（#137 A3）：当前页锚点
    /// 曲目仍在新集合时跟随锚点落页；锚点消失但集合
    /// 重叠过半（后台小更新）时钳制页码不回第一页；
    /// 重叠不足半（刷新换批等实质变化）才重置第一页。
    private func reconcilePages() {
        // 与 chunked 同步去重（复核 S-d）：锚点页码按去重后
        // 序列计算，避免重复项使页码越界。
        let newKeys = HomeTrackDedupe.unique(tracks).map(\.playbackKey)
        let newPages = Self.chunked(tracks)
        let oldKeys = renderedKeys
        let page = currentPage ?? 0
        let anchorKey = pages.indices.contains(page) ? pages[page].first?.playbackKey : nil
        pages = newPages
        renderedKeys = newKeys
        guard !oldKeys.isEmpty, !newPages.isEmpty else {
            currentPage = 0
            return
        }
        if let anchorKey, let anchorIndex = newKeys.firstIndex(of: anchorKey) {
            currentPage = anchorIndex / 3
            return
        }
        let overlap = Set(oldKeys).intersection(Set(newKeys)).count
        if overlap * 2 >= oldKeys.count {
            currentPage = min(page, newPages.count - 1)
        } else {
            currentPage = 0
        }
    }

    @ViewBuilder
    private var pager: some View {
        GeometryReader { geo in
            let isPad = UIDevice.current.userInterfaceIdiom == .pad
            let rawWidth = max(geo.size.width - Theme.Layout.contentInset * 2 - 28, 220)
            let pageWidth = isPad ? min(rawWidth, 320) : rawWidth
            if #available(iOS 17.0, macOS 14.0, *) {
                ScrollView(.horizontal, showsIndicators: false) {
                    pageStack(pageWidth: pageWidth, spacing: isPad ? Theme.Spacing.md : Theme.Spacing.xl)
                        .scrollTargetLayout()
                }
                .scrollTargetBehavior(.viewAligned)
                .scrollPosition(id: $currentPage)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    pageStack(pageWidth: pageWidth, spacing: isPad ? Theme.Spacing.md : Theme.Spacing.xl)
                }
            }
        }
        .frame(height: 168)
    }

    private func pageStack(pageWidth: CGFloat, spacing: CGFloat) -> some View {
        LazyHStack(alignment: .top, spacing: spacing) {
            ForEach(Array(displayPages.enumerated()), id: \.offset) { index, pageTracks in
                VStack(spacing: Theme.Spacing.none) {
                    ForEach(pageTracks, id: \.playbackKey) { track in
                        LikedSimilarTrackRow(
                            track: track,
                            reason: seedNames[track.playbackKey],
                            isCurrent: track.playbackKey == currentKey,
                            isPlayingCurrent: track.playbackKey == currentKey && isPlaying
                        ) {
                            onPlay(track)
                        }
                        .equatable()
                        if track.playbackKey != pageTracks.last?.playbackKey {
                            Divider().padding(.leading, 54)
                        }
                    }
                }
                .frame(width: pageWidth)
                .id(index)
            }
        }
        .padding(.horizontal, Theme.Layout.contentInset)
        .padding(.vertical, Theme.Spacing.micro)
    }
}

/// 「根据你喜爱的歌曲推荐」全部列表（圆箭头入口）。
/// 2026-12-28 重构：改成与歌单详情页同视觉架构——
/// ArtistFusedBackground + 沉浸式封面 Hero + 顶栏（返回/
/// 搜索/•••，不显分享键）+ 三功能一排（随机播放/播放/
/// 切换音乐平台，••• 菜单不含收藏）+ 紧凑分隔线单曲行。
struct LikedSimilarAllView: View {
    @State private var platform: LXCatalogPlatform
    @State private var model: HomeViewModel
    private var player = PlayerService.shared
    private var notInterested = NotInterestedStore.shared
    @Environment(AccountStore.self) private var account
    @Environment(SettingsManager.self) private var settings
    @Environment(\.dismiss) private var dismiss
    @State private var filter = ""
    @State private var searchExpanded = false
    @State private var immersiveIsLight = false
    @State private var scrollTopInset: CGFloat = 0
    #if os(iOS)
    @State private var showBatchDownload = false
    #endif

    init(platform: LXCatalogPlatform = .wy) {
        _platform = State(initialValue: platform)
        _model = State(initialValue: HomeViewModel.forPlatform(platform))
    }

    /// 加载更多只适用网易云种子轮换路径（fix166）；
    /// 非网易 LX 分区走同歌手汇总，无种子游标。
    private var isNetEaseLikedSimilar: Bool {
        !(model.activeMode == .lx && model.activePlatform != .wy)
    }

    private var tracks: [Track] {
        notInterested.filterTracks(
            model.activeMode == .lx && model.activePlatform != .wy
                ? model.lxLikedSimilarTracks
                : model.likedSimilarTracks)
    }

    private var allTracks: [Track] {
        HomeTrackDedupe.unique(tracks)
    }

    private var trimmedFilter: String {
        filter.trimmingCharacters(in: .whitespaces)
    }

    private var filteredTracks: [Track] {
        let query = trimmedFilter.lowercased()
        guard !query.isEmpty else { return allTracks }
        return allTracks.filter {
            $0.name.lowercased().contains(query)
                || $0.artistNames.lowercased().contains(query)
                || $0.album.name.lowercased().contains(query)
        }
    }

    /// 相似推荐属补充区：核心区或补充区任一未落地
    /// 都算加载中，不先闪空态（#137 A4）。idle 为
    /// 首页尚未启动加载，同样按加载中呈现。
    private var isLoading: Bool {
        model.state == .idle || model.state == .loading
            || model.isPending(.likedSimilar)
    }

    private var errorMessage: String? {
        if case .error(let message) = model.state { return message }
        return model.lxSectionError
    }

    private var heroCoverURL: URL? {
        allTracks.first?.album.picUrl?.resizedImageURL(1024)
    }

    private var metadataLine: String {
        let count = allTracks.count
        return count > 0 ? "\(platform.displayName) · \(count) 首" : platform.displayName
    }

    var body: some View {
        GeometryReader { geometry in
            let topBarMenuItems = menuItems
            ZStack(alignment: .top) {
                ArtistFusedBackground(imageURL: heroCoverURL, isLight: $immersiveIsLight)

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: Theme.Spacing.section) {
                        ImmersiveCoverHero(
                            coverURL: heroCoverURL,
                            pageWidth: geometry.size.width,
                            title: "根据你喜爱的歌曲推荐",
                            metadataLine: metadataLine,
                            padActionRow: DetailActionRow(
                                isPlayEnabled: !allTracks.isEmpty,
                                isFavorite: false,
                                onShuffle: { playAll(shuffled: true) },
                                onPlay: { playAll(shuffled: false) },
                                onToggleFavorite: {},
                                switchPlatformCurrent: platform,
                                onSwitchPlatform: { switchPlatform(to: $0) },
                                padInline: true
                            )
                        )
                        // iPad regular：播放行已收进 Hero 右栏，
                        // 此处不再重复渲染。
                        if !DetailPadLayout.isRegular(pageWidth: geometry.size.width) {
                            DetailActionRow(
                                isPlayEnabled: !allTracks.isEmpty,
                                isFavorite: false,
                                onShuffle: { playAll(shuffled: true) },
                                onPlay: { playAll(shuffled: false) },
                                onToggleFavorite: {},
                                switchPlatformCurrent: platform,
                                onSwitchPlatform: { switchPlatform(to: $0) }
                            )
                        }
                        listSection
                        PlayerClearanceSpacer()
                    }
                    .frame(width: geometry.size.width)
                    .padding(.top, -scrollTopInset)
                }
                .detailFullBleedScroll(topInset: $scrollTopInset)
                .detailTopBarCollapseHost(pageWidth: geometry.size.width, safeAreaTop: geometry.safeAreaInsets.top) { progress in
                    ArtistTopBar(
                        searchQuery: $filter,
                        searchExpanded: $searchExpanded,
                        pageWidth: geometry.size.width,
                        title: "根据你喜爱的歌曲推荐",
                        collapseProgress: progress,
                        showsActions: true,
                        shareContent: nil,
                        menuItems: topBarMenuItems,
                        onBack: { dismiss() },
                        searchPlaceholder: "搜索推荐歌曲",
                        searchAccessibilityLabel: "搜索推荐歌曲"
                    )
                }
            }
        }
        .environment(\.colorScheme, immersiveIsLight ? .light : .dark)
        .environment(\.detailInk, immersiveIsLight ? .black : .white)
        .publishDetailBackdrop(isLight: immersiveIsLight)
        .detailScrollAuraHost()
        .artistNavigationChromeHidden()
        // 切平台后若目标模型尚未加载（idle）由这里补拉；
        // 首次进入时共享模型通常已加载，不重复请求。
        .task(id: platform) {
            if model.state == .idle {
                await reloadHome()
            }
        }
        #if os(iOS)
        .sheet(isPresented: $showBatchDownload) {
            DownloadOptionsSheet(tracks: filteredTracks)
        }
        #endif
    }

    @ViewBuilder
    private var listSection: some View {
        if !allTracks.isEmpty {
            VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                DetailTracksHeader(count: filteredTracks.count)
                if filteredTracks.isEmpty {
                    EmptyStateView(icon: "magnifyingglass", title: "没有找到相关歌曲")
                        .frame(maxWidth: .infinity, minHeight: 220)
                } else {
                    TrackListView(
                        tracks: filteredTracks,
                        queueTracks: allTracks,
                        style: .playlist,
                        source: .none,
                        showsSummary: false,
                        showsBatchDownload: false,
                        progressiveBatchSize: 80,
                        subtitleProvider: { model.likedSimilarSeedNames[$0.playbackKey] }
                    )
                    .padding(.horizontal, Theme.Spacing.sm)
                }
                if trimmedFilter.isEmpty, isNetEaseLikedSimilar, !model.likedSimilarExhausted {
                    Button {
                        Task { await model.loadMoreLikedSimilar() }
                    } label: {
                        HStack(spacing: Theme.Spacing.sm) {
                            if model.likedSimilarLoadingMore {
                                ProgressView()
                            }
                            Text("加载更多")
                                .font(AppFont.font(.subheadline))
                        }
                        .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.plain)
                    .disabled(model.likedSimilarLoadingMore)
                }
            }
        } else if model.state == .pluginUnavailable {
            PlatformUnavailableView(
                platformName: model.pluginUnavailablePlatformName ?? "网易云音乐")
                .frame(maxWidth: .infinity, minHeight: 300)
        } else if isLoading {
            VStack(spacing: Theme.Spacing.xl) {
                ProgressView()
                Text("正在为你挑选歌曲…")
                    .font(AppFont.font(.subheadline))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 300)
        } else if let errorMessage {
            ErrorStateView(message: errorMessage) {
                Task { await reloadHome() }
            }
            .frame(maxWidth: .infinity, minHeight: 300)
        } else {
            EmptyStateView(icon: "heart.text.square",
                           title: "暂无推荐歌曲",
                           subtitle: "多听几首喜欢的歌，这里会根据你的喜好推荐相似歌曲")
                .frame(maxWidth: .infinity, minHeight: 300)
        }
    }

    /// ••• 菜单（2026-12-28）：去掉收藏/分享，保留
    /// 播放全部、随机播放、下一首播放、批量下载与刷新。
    private var menuItems: [ArtistMenuItem] {
        var items: [ArtistMenuItem] = [
            ArtistMenuItem(id: "playAll", title: "播放全部", systemImage: "play.fill") {
                playAll(shuffled: false)
            },
            ArtistMenuItem(id: "shuffle", title: "随机播放", systemImage: "shuffle") {
                playAll(shuffled: true)
            },
            ArtistMenuItem(id: "playNext", title: "下一首播放",
                           systemImage: "text.line.first.and.arrowtriangle.forward") {
                guard !allTracks.isEmpty else {
                    FeedbackCenter.shared.show(String(localized: "暂无可播放歌曲"), kind: .failure)
                    return
                }
                player.playNext(allTracks, source: .none, context: nil,
                                collectionTitle: "根据你喜爱的歌曲推荐")
            }
        ]
        #if os(iOS)
        items.append(ArtistMenuItem(id: "batchDownload", title: "批量下载",
                                    systemImage: "arrow.down.circle") {
            if filteredTracks.isEmpty {
                FeedbackCenter.shared.show(String(localized: "暂无可下载歌曲"), kind: .failure)
            } else {
                showBatchDownload = true
            }
        })
        #endif
        items.append(ArtistMenuItem(id: "refresh", title: "刷新",
                                    systemImage: "arrow.clockwise",
                                    showsDividerBefore: true) {
            Task {
                await reloadHome()
                FeedbackCenter.shared.show("已刷新", kind: .success)
            }
        })
        return items
    }

    private func playAll(shuffled: Bool) {
        guard !allTracks.isEmpty else {
            FeedbackCenter.shared.show(String(localized: "暂无可播放歌曲"), kind: .failure)
            return
        }
        player.play(tracks: allTracks, source: .none, startAtIndex: nil,
                    context: nil, shuffleOrder: shuffled)
    }

    private func switchPlatform(to newPlatform: LXCatalogPlatform) {
        guard newPlatform != platform else { return }
        FeedbackCenter.shared.show("已切换到\(newPlatform.displayName)", kind: .info)
        platform = newPlatform
        model = HomeViewModel.forPlatform(newPlatform)
        filter = ""
        if model.state != .idle {
            Task { await reloadHome() }
        }
    }

    @MainActor
    private func reloadHome() async {
        await model.reload(loggedIn: account.isLoggedIn,
                           mode: platform == .wy ? .netease : .lx,
                           platform: platform)
    }
}

// MARK: - 推荐歌单卡（Equatable 只比展示字段，审计 #3）

@MainActor
func playNetEasePlaylist(id: Int) {
    Task {
        do {
            let content = try await LXCatalogService.playlistTracks(platform: .wy, id: id)
            guard !content.tracks.isEmpty else {
                FeedbackCenter.shared.show(String(localized: "暂无可播放歌曲"), kind: .failure)
                return
            }
            PlayerService.shared.play(tracks: content.tracks, source: .playlist(id),
                                      context: .playlist(id: id, name: content.name))
        } catch {
            // 无插件时点卡给不可用提示（阶段4），
            // 不再静默无反应。
            if let catalogError = error as? LXCatalogError,
               catalogError == .platformUnavailable {
                FeedbackCenter.shared.show(String(localized: "网易云插件未启用"), kind: .failure)
            } else {
                FeedbackCenter.shared.show(error.localizedDescription, kind: .failure)
            }
        }
    }
}

struct NetEasePlaylistCard: View, Equatable {
    var fontVersion: Int = AppFont.version
    let playlist: PlaylistSummary

    static func == (lhs: NetEasePlaylistCard, rhs: NetEasePlaylistCard) -> Bool {
        lhs.fontVersion == rhs.fontVersion
            && lhs.playlist.id == rhs.playlist.id
            && lhs.playlist.name == rhs.playlist.name
            && lhs.playlist.copywriter == rhs.playlist.copywriter
            && lhs.playlist.playCount == rhs.playlist.playCount
            && lhs.playlist.coverURL == rhs.playlist.coverURL
    }

    var body: some View {
        NavigationLink(value: Destination.playlist(playlist.id)) {
            CoverCardBody(
                coverURL: playlist.coverURL?.resizedImageURL(480),
                title: playlist.name,
                subtitle: playlist.copywriter,
                playCount: playlist.playCount,
                compactText: true,
                zoomSourceID: Destination.playlist(playlist.id).zoomSourceID
            ) {
                playNetEasePlaylist(id: playlist.id)
            }
        }
        .buttonStyle(.plain)
        .collectionContextMenu(.netEasePlaylist(playlist))
    }
}

extension CollectionMenuModel {
    /// 私人雷达卡菜单：官方歌单实体，与网易云歌单同口径。
    @MainActor
    static func radarPlaylist(_ radar: HomeViewModel.RadarPlaylist) -> CollectionMenuModel {
        netEasePlaylist(id: radar.id, name: radar.title, coverURL: radar.coverURL,
                        subtitle: radar.subtitle, detail: nil,
                        creatorUserID: nil, creatorName: nil,
                        officialSubscribed: nil)
    }
}

struct RadarPlaylistCard: View, Equatable {
    var fontVersion: Int = AppFont.version
    let radar: HomeViewModel.RadarPlaylist

    static func == (lhs: RadarPlaylistCard, rhs: RadarPlaylistCard) -> Bool {
        lhs.fontVersion == rhs.fontVersion
            && lhs.radar == rhs.radar
    }

    var body: some View {
        NavigationLink(value: Destination.playlist(radar.id)) {
            CoverCardBody(
                coverURL: radar.coverURL?.resizedImageURL(480),
                title: radar.title,
                subtitle: radar.subtitle,
                compactText: true,
                zoomSourceID: Destination.playlist(radar.id).zoomSourceID
            ) {
                playNetEasePlaylist(id: radar.id)
            }
        }
        .buttonStyle(.plain)
        .collectionContextMenu(.radarPlaylist(radar))
    }
}

struct LXPlaylistCard: View, Equatable {
    var fontVersion: Int = AppFont.version
    let playlist: LXPlaylistSummary

    static func == (lhs: LXPlaylistCard, rhs: LXPlaylistCard) -> Bool {
        lhs.fontVersion == rhs.fontVersion
            && lhs.playlist.id == rhs.playlist.id
            && lhs.playlist.source == rhs.playlist.source
            && lhs.playlist.name == rhs.playlist.name
            && lhs.playlist.author == rhs.playlist.author
            && lhs.playlist.playCount == rhs.playlist.playCount
            && lhs.playlist.coverURL == rhs.playlist.coverURL
    }

    var body: some View {
        let destination = Destination.lxPlaylist(source: playlist.source, id: playlist.id)
        return NavigationLink(value: destination) {
            CoverCardBody(
                coverURL: playlist.coverURL?.resizedImageURL(480),
                title: playlist.name,
                subtitle: playlist.author ?? "",
                playCount: playlist.playCount,
                compactText: true,
                zoomSourceID: destination.zoomSourceID
            )
        }
        .buttonStyle(.plain)
        .collectionContextMenu(.lxPlaylist(playlist))
    }
}

/// 「推荐歌单」查看全部：雷达打头 + 推荐歌单全量网格。
struct HomePlaylistsAllView: View {
    let platform: LXCatalogPlatform
    @State private var model: HomeViewModel
    private var notInterested = NotInterestedStore.shared
    @Environment(AccountStore.self) private var account
    @Environment(SettingsManager.self) private var settings

    init(platform: LXCatalogPlatform = .wy) {
        self.platform = platform
        _model = State(initialValue: HomeViewModel.forPlatform(platform))
    }

    private var isNetEaseHome: Bool {
        model.activeMode == .netease || model.activePlatform == .wy
    }

    private var visibleRadarPlaylists: [HomeViewModel.RadarPlaylist] {
        model.radarPlaylists.filter {
            !notInterested.isPlaylistFiltered(platform: .wy, id: String($0.id))
        }
    }

    private var visibleRecommendPlaylists: [PlaylistSummary] {
        let base = model.recommendPlaylists.filter {
            !notInterested.isPlaylistFiltered(platform: .wy, id: String($0.id))
        }
        // 与首页货架同口径（fix176，复核建议）：专属
        // 优先，查看全部页同样避让专属条目，整批
        // 重叠时让位隐藏不重复。
        let personalIDs = Set(model.personalPlaylists
            .filter { $0.source == .wy }.map(\.id))
        guard !personalIDs.isEmpty else { return base }
        return base.filter { !personalIDs.contains(String($0.id)) }
    }

    private var lxPlaylists: [LXPlaylistSummary] {
        var seen = Set<String>()
        let base = (model.lxHotPlaylists + model.lxRecommendPlaylists)
            .filter { seen.insert($0.id).inserted }
            .filter {
                !notInterested.isPlaylistFiltered(platform: $0.source, id: $0.id)
            }
        let personalKeys = Set(model.personalPlaylists.map(\.compositeKey))
        guard !personalKeys.isEmpty else { return base }
        return base.filter { !personalKeys.contains($0.compositeKey) }
    }

    private var hasPlaylists: Bool {
        if isNetEaseHome {
            return !visibleRadarPlaylists.isEmpty || !visibleRecommendPlaylists.isEmpty
        }
        return !lxPlaylists.isEmpty
    }

    /// 推荐歌单属核心区：核心未落地前不闪空态
    /// （#137 A4）。idle 为首页尚未启动加载，
    /// 同样按加载中呈现。
    private var isLoading: Bool {
        model.state == .idle || model.state == .loading
            || model.isPending(.playlists) || model.isPending(.radar)
    }

    private var errorMessage: String? {
        if case .error(let message) = model.state { return message }
        return model.lxSectionError
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.Spacing.xl) {
                if hasPlaylists {
                    if isNetEaseHome {
                        CardGrid {
                            ForEach(recommendShelfItems(radar: visibleRadarPlaylists,
                                                        recommend: visibleRecommendPlaylists,
                                                        limit: nil)) { item in
                                switch item {
                                case .radar(let radar):
                                    RadarPlaylistCard(radar: radar).equatable()
                                case .playlist(let playlist):
                                    NetEasePlaylistCard(playlist: playlist).equatable()
                                }
                            }
                        }
                    } else {
                        CardGrid {
                            ForEach(lxPlaylists) { playlist in
                                LXPlaylistCard(playlist: playlist).equatable()
                            }
                        }
                    }
                } else if model.state == .pluginUnavailable {
                    PlatformUnavailableView(
                        platformName: model.pluginUnavailablePlatformName ?? "网易云音乐")
                        .frame(minHeight: 300)
                } else if isLoading {
                    VStack(spacing: Theme.Spacing.xl) {
                        ProgressView()
                        Text("正在加载推荐歌单…")
                            .font(AppFont.font(.subheadline))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 300)
                } else if let errorMessage {
                    ErrorStateView(message: errorMessage) {
                        Task { await reloadHome() }
                    }
                    .frame(minHeight: 300)
                } else {
                    EmptyStateView(icon: "square.stack",
                                   title: "暂无推荐歌单",
                                   subtitle: "下拉刷新，或稍后再来看看")
                        .frame(minHeight: 300)
                }
                PlayerClearanceSpacer()
            }
            .padding(.horizontal, Theme.Layout.contentInset)
            .padding(.vertical, Theme.Spacing.md)
        }
        .navigationTitle("推荐歌单")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await reloadHome() }
    }

    @MainActor
    private func reloadHome() async {
        await model.reload(loggedIn: account.isLoggedIn,
                           mode: platform == .wy ? .netease : .lx,
                           platform: platform)
    }
}

/// 「关注的歌手」查看全部：只有歌手的列表页（#121）。
/// 数据与推荐页关注歌手板块同源（官方+本地合并、最近
/// 播放排序，经绑定跟随板块刷新）；行点按进歌手详情
/// （zoom 形变保留），长按走现行歌手菜单。
/// 关注的歌手全量页（Destination.followedArtistsAll）：
/// 自包含加载（官方关注 + 本地收藏合并，口径与推荐页
/// 板块一致），不再依赖推荐页的 Binding 传入。
struct FollowedArtistsAllView: View {
    let platform: LXCatalogPlatform

    @State private var officialFollowedArtists: [OfficialCollectionsService.ArtistItem] = []
    /// 派生缓存（#137 A5）：合并/排序只在输入变化
    /// 时重算，body 直接读缓存（与推荐页关注板块
    /// refreshFollowedEntries 同口径）。
    @State private var cachedEntries: [FollowedArtistEntry] = []
    /// 官方关注是否已落地：未落地前空列表显示
    /// 加载态，不先闪「暂无关注的歌手」。
    @State private var settled = false
    @State private var loadFailed = false
    private var favorites = FavoritesStore.shared
    private var player = PlayerService.shared
    private var pendingSync = PendingFavoriteSyncStore.shared

    init(platform: LXCatalogPlatform) {
        self.platform = platform
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.Spacing.none) {
                if !cachedEntries.isEmpty {
                    ForEach(cachedEntries) { entry in
                        FollowedArtistRow(entry: entry, menuModel: { entry in
                            FollowedArtistEntry.menuModel(entry: entry, platform: platform) {
                                await loadOfficial()
                            }
                        })
                        .equatable()
                    }
                } else if !settled {
                    VStack(spacing: Theme.Spacing.xl) {
                        ProgressView()
                        Text("正在加载关注的歌手…")
                            .font(AppFont.font(.subheadline))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 300)
                } else if loadFailed {
                    ErrorStateView(message: "关注歌手读取失败，请检查网络后重试") {
                        Task { await loadOfficial() }
                    }
                    .frame(minHeight: 300)
                } else {
                    EmptyStateView(icon: "person.crop.circle",
                                   title: "暂无关注的歌手",
                                   subtitle: "关注歌手后会显示在这里")
                        .frame(minHeight: 300)
                }
                PlayerClearanceSpacer()
            }
            .padding(.horizontal, Theme.Layout.contentInset)
            .padding(.vertical, Theme.Spacing.md)
        }
        .navigationTitle("关注的歌手")
        .navigationBarTitleDisplayMode(.inline)
        .task { await loadOfficial() }
        .onChange(of: favorites.items) { _, _ in refreshEntries() }
        .onChange(of: player.recentArtistNames) { _, _ in refreshEntries() }
        .onChange(of: pendingSync.entries.map { "\($0.entityKey)|\($0.liked)" }) { _, _ in
            refreshEntries()
        }
    }

    @MainActor
    private func refreshEntries() {
        cachedEntries = FollowedArtistEntry.merged(
            platform: platform,
            official: officialFollowedArtists,
            favoriteItems: favorites.items,
            recentNames: player.recentArtistNames)
    }

    private func loadOfficial() async {
        loadFailed = false
        if cachedEntries.isEmpty { settled = false }
        refreshEntries()
        guard OfficialCollectionsService.hasOfficialAccount(platform),
              OfficialCollectionsService.isLoggedIn(platform) else {
            if !officialFollowedArtists.isEmpty { officialFollowedArtists = [] }
            refreshEntries()
            settled = true
            return
        }
        let loaded = try? await OfficialCollectionsService.loadCollections(platform: platform)
        guard !Task.isCancelled else { return }
        loadFailed = loaded == nil
        officialFollowedArtists = loaded?.artists ?? []
        refreshEntries()
        settled = true
    }
}

/// 关注歌手列表行：头像 + 歌手名/灰注紧凑两行，
/// Equatable 只比条目展示字段。
private struct FollowedArtistRow: View, Equatable {
    var fontVersion: Int = AppFont.version
    let entry: FollowedArtistEntry
    let menuModel: @MainActor (FollowedArtistEntry) -> ArtistMenuModel

    static func == (lhs: FollowedArtistRow, rhs: FollowedArtistRow) -> Bool {
        lhs.fontVersion == rhs.fontVersion
            && lhs.entry.id == rhs.entry.id
            && lhs.entry.name == rhs.entry.name
            && lhs.entry.avatarURL == rhs.entry.avatarURL
            && lhs.entry.subtitle == rhs.entry.subtitle
            && lhs.entry.destination == rhs.entry.destination
    }

    var body: some View {
        VStack(spacing: Theme.Spacing.none) {
            NavigationLink(value: entry.destination) {
                HStack(spacing: Theme.Spacing.xl) {
                    CachedAsyncImage(url: entry.avatarURL?.resizedImageURL(256), maxPixelSize: 256)
                        .frame(width: 84, height: 84)
                        .clipShape(Circle())
                        .overlay(Circle().strokeBorder(.primary.opacity(0.08), lineWidth: 0.5))
                        .libraryZoomSource(entry.destination.zoomSourceID)
                    VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                        Text(entry.name)
                            .font(AppFont.font(size: 15, weight: .medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text(entry.subtitle)
                            .font(AppFont.font(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: Theme.Spacing.none)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                .frame(height: 96)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .artistContextMenu(menuModel(entry))
            Divider()
                .padding(.leading, 96)
        }
    }
}

// MARK: - 圆头像歌手格（关注的歌手 / 热门歌手共用）

struct ArtistCircleCell: View, Equatable {
    var fontVersion: Int = AppFont.version
    let name: String
    var avatarURL: URL?
    var subtitle: String?
    var zoomSourceID: String?
    /// 圆头像边长：默认 72；关注的歌手板块加大一档传 84
    /// （#121 追加定版），发现页热门歌手保持默认。
    var avatarSize: CGFloat = 72

    static func == (lhs: ArtistCircleCell, rhs: ArtistCircleCell) -> Bool {
        lhs.fontVersion == rhs.fontVersion
            && lhs.name == rhs.name
            && lhs.avatarURL == rhs.avatarURL
            && lhs.subtitle == rhs.subtitle
            && lhs.zoomSourceID == rhs.zoomSourceID
            && lhs.avatarSize == rhs.avatarSize
    }

    var body: some View {
        VStack(spacing: Theme.Spacing.sm) {
            CachedAsyncImage(url: avatarURL, maxPixelSize: 256)
                .frame(width: avatarSize, height: avatarSize)
                .clipShape(Circle())
                .overlay(Circle().strokeBorder(.primary.opacity(0.08), lineWidth: 0.5))
                .libraryZoomSource(zoomSourceID)
            VStack(spacing: Theme.Spacing.micro) {
                Text(name)
                    .font(AppFont.font(size: 12, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(subtitle?.isEmpty == false ? subtitle! : " ")
                    .font(AppFont.font(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(width: avatarSize + 12)
        .contentShape(Rectangle())
    }
}

// MARK: - 榜单预览单曲行（发现页榜单卡共用）

/// 2026-12-28 改版（图 2 样式）：去名次序号，封面 + 歌名/
/// 歌手两行 + 行尾 ••• 菜单键；点整行主体直接播放
/// 该榜歌曲，行间分割线由宿主按行补（对齐文字左缘）。
struct RankedTrackRow: View, Equatable {
    var fontVersion: Int = AppFont.version
    let track: Track
    var coverSize: CGFloat = 48
    var isCurrent = false
    var isPlayingCurrent = false
    let action: () -> Void

    static func == (lhs: RankedTrackRow, rhs: RankedTrackRow) -> Bool {
        lhs.fontVersion == rhs.fontVersion
            && lhs.track.playbackKey == rhs.track.playbackKey
            && lhs.track.name == rhs.track.name
            && lhs.track.artistNames == rhs.track.artistNames
            && lhs.track.album == rhs.track.album
            && lhs.track.artists == rhs.track.artists
            && lhs.coverSize == rhs.coverSize
            && lhs.isCurrent == rhs.isCurrent
            && lhs.isPlayingCurrent == rhs.isPlayingCurrent
    }

    var body: some View {
        HStack(spacing: Theme.Spacing.sm) {
            Button(action: action) {
                HStack(spacing: Theme.Spacing.lg) {
                    CachedAsyncImage(url: track.album.picUrl?.resizedImageURL(160), maxPixelSize: 160)
                        .frame(width: coverSize, height: coverSize)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(track.name)
                            .font(AppFont.font(size: 15, weight: .medium))
                            .foregroundStyle(isCurrent ? Theme.accent : .primary)
                            .lineLimit(1)
                        Text(track.artistNames)
                            .font(AppFont.font(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: Theme.Spacing.none)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: "播放 \(track.name)"))
            TrackEllipsisMenuButton(track: track)
        }
        .frame(height: 54)
        .trackContextMenu(track: track)
    }
}

// MARK: - Cover card

/// Card body without its own Button wrapper (for use inside NavigationLink).
struct CoverCardBody: View {
    let coverURL: URL?
    let title: String
    var subtitle: String?
    var playCount: Int = 0
    var size: CGFloat = Theme.Layout.cardSize
    var covers: [URL] = []
    /// 紧凑两行文字（#120 两页口径）：歌单名一行截断、
    /// 与灰注行距收紧；默认关，其他页面版式不变。
    var compactText = false
    /// zoom 转场源 ID：登记在封面图上（形变只动封面、不带
    /// 标题文字）；nil 时不登记。声明在 onPlay 之前，调用处
    /// 可同时传 zoomSourceID 与尾随 onPlay 闭包。
    var zoomSourceID: String? = nil
    var onPlay: (() -> Void)?

    @State private var isHovering = false
    @Environment(\.flexibleCardWidth) private var flexibleWidth

    var body: some View {
        VStack(alignment: .leading, spacing: compactText ? 5 : 8) {
            ZStack(alignment: .bottomLeading) {
                artwork
                    // 封面加载中给明确占位底色（#123）：卡片
                    // 不再「隐形」，播放量胶囊与歌单名不悬空。
                    .background(Color.secondary.opacity(0.14))
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous)
                            .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
                    )
                    // zoom 源只登记封面本体（#123 形变口径）：
                    // 播放量胶囊/播放键是覆盖层，不参与形变，
                    // 形变开始即被目标页覆盖、返回落地时露出。
                    .libraryZoomSource(zoomSourceID)
                if playCount > 0 {
                    PlayCountBadge(count: playCount)
                        .padding(Theme.Spacing.sm)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                }
                if let onPlay {
                    PlayOverlayButton(visible: isHovering, action: onPlay)
                        .padding(Theme.Spacing.md)
                }
            }

            // Fixed-height text block: every card is exactly the same height, so cards
            // line up on the shelf no matter how many title lines or whether there is a subtitle.
            Text(title)
                .font(AppFont.font(size: 13, weight: .medium))
                .lineLimit(compactText ? 1 : 2)
                .multilineTextAlignment(.leading)
                .foregroundStyle(.primary)
                .frame(maxWidth: flexibleWidth ? .infinity : size,
                       minHeight: compactText ? 16 : 34, maxHeight: compactText ? 16 : 34,
                       alignment: .topLeading)
            Text((subtitle?.isEmpty == false) ? subtitle! : " ")
                .font(AppFont.font(size: 11))
                .lineLimit(1)
                .foregroundStyle(.secondary)
                .frame(maxWidth: flexibleWidth ? .infinity : size,
                       minHeight: compactText ? 13 : 14, maxHeight: compactText ? 13 : 14,
                       alignment: .topLeading)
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
            CachedAsyncImage(url: coverURL, maxPixelSize: 480)
                .aspectRatio(1, contentMode: .fit)
                .frame(maxWidth: .infinity)
        } else {
            CachedAsyncImage(url: coverURL, maxPixelSize: 480)
                .frame(width: size, height: size)
        }
    }
}

private struct RotatingCover: View {
    let urls: [URL]
    /// Shared 4 s phase (heat fix H05): every rotating
    /// cover advances on the one CoverRotationClock timer
    /// instead of running its own sleep loop per card.
    @State private var rotationClock = CoverRotationClock.shared
    @State private var rotationRetained = false

    var body: some View {
        let index = urls.isEmpty ? 0 : rotationClock.phase % urls.count
        CachedAsyncImage(url: urls.indices.contains(index) ? urls[index] : urls.first, maxPixelSize: 512)
            .id(index)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            .animation(Theme.Animation.emphasis, value: index)
            .onAppear {
                if urls.count > 1, !rotationRetained {
                    rotationRetained = true
                    rotationClock.retain()
                }
            }
            .onDisappear {
                if rotationRetained {
                    rotationRetained = false
                    rotationClock.release()
                }
            }
            .onChange(of: urls.count > 1) { _, rotates in
                // 封面数在屏上跨过 1 时同步 retain 配对。
                if rotates, !rotationRetained {
                    rotationRetained = true
                    rotationClock.retain()
                } else if !rotates, rotationRetained {
                    rotationRetained = false
                    rotationClock.release()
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


/// 首页曲目去重（build-164）：按 playbackKey 保首现，
/// 防插件供数重复 id 触发 SwiftUI 图断言崩溃。
enum HomeTrackDedupe {
    static func unique(_ tracks: [Track]) -> [Track] {
        var seen = Set<String>()
        return tracks.filter { seen.insert($0.playbackKey).inserted }
    }
}

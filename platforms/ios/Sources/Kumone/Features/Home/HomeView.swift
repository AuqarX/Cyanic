import Combine
import Observation
import SwiftUI

/// 轻量播放快照核心面（#120 建、#137 按消费面续拆）：
/// 只含列表型页面与迷你栏真正需要的字段（当前曲、
/// 播放/缓冲状态、播放页呈现、当前行音质徽标）。
/// PlayerService 的 progress（约 2Hz）与歌词高亮发布
/// 不再触发任何列表页整页重算；队列、播放页控件与
/// 最近播放字段已拆到各自的快照（见下方三类），
/// 切歌与队列编辑不再陪跑无关观察者。各页的播放
/// 动作直接调 PlayerService.shared，不观察其全量
/// 发布。
@MainActor
final class PlaybackSnapshot: ObservableObject {
    static let shared = PlaybackSnapshot()

    @Published private(set) var currentKey: String?
    @Published private(set) var currentTrack: Track?
    @Published private(set) var isPlaying = false
    /// 缓冲态镜像（迷你栏用）：只在翻转时发布，避免
    /// 迷你栏为读 isBuffering 而观察 PlayerService 全量
    /// 发布（progress 约 2Hz、歌词行发布都会陪跑）。
    @Published private(set) var isBuffering = false
    @Published private(set) var showNowPlaying = false
    /// 当前曲实播音质（列表当前行徽标用）：只在音质
    /// 落定变化时发布。
    @Published private(set) var servedQuality: String?

    var hasCurrentTrack: Bool { currentTrack != nil }

    private var cancellables: Set<AnyCancellable> = []
    private var currentTrackRefreshTask: Task<Void, Never>?

    private init() {
        let player = PlayerService.shared
        // 初始同步赋值：首帧即与播放器一致，不等第一次发布。
        currentTrack = player.currentTrack
        currentKey = player.currentTrack?.playbackKey
        isPlaying = player.isPlaying
        isBuffering = player.isBuffering
        showNowPlaying = player.showNowPlaying
        servedQuality = player.servedQuality

        player.$currentTrack
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.scheduleCurrentTrackRefresh() }
            }
            .store(in: &cancellables)
        player.$isPlaying
            .removeDuplicates()
            .sink { [weak self] playing in
                Task { @MainActor [weak self] in self?.isPlaying = playing }
            }
            .store(in: &cancellables)
        player.$showNowPlaying
            .removeDuplicates()
            .sink { [weak self] showing in
                Task { @MainActor [weak self] in self?.showNowPlaying = showing }
            }
            .store(in: &cancellables)
        player.$isBuffering
            .removeDuplicates()
            .sink { [weak self] buffering in
                Task { @MainActor [weak self] in self?.isBuffering = buffering }
            }
            .store(in: &cancellables)
        player.$servedQuality
            .removeDuplicates()
            .sink { [weak self] quality in
                Task { @MainActor [weak self] in self?.servedQuality = quality }
            }
            .store(in: &cancellables)
    }

    /// 切歌连发多次 currentTrack 赋值时合并为一次刷新
    /// （取消上一未执行任务），刷新时现读播放器终态。
    private func scheduleCurrentTrackRefresh() {
        currentTrackRefreshTask?.cancel()
        currentTrackRefreshTask = Task { @MainActor [weak self] in
            guard !Task.isCancelled else { return }
            self?.refreshCurrentTrack()
        }
    }

    private func refreshCurrentTrack() {
        let track = PlayerService.shared.currentTrack
        let key = track?.playbackKey
        if key != currentKey {
            currentKey = key
            currentTrack = track
        } else if track != currentTrack {
            currentTrack = track
        }
    }
}

/// 队列面快照（#137 续拆）：完整队列与当前生效序
/// 位置只供队列面板消费。队列数组随切歌、加歌与
/// 排序高频变化，独立发布后列表页与迷你栏不再陪跑
/// 队列刷新。原 upcomingEntries 镜像全仓无消费方，
/// 已删除（PlayerService.upcomingEntries 计算属性
/// 保留供播放器内部使用）。
@MainActor
final class PlaybackQueueSnapshot: ObservableObject {
    static let shared = PlaybackQueueSnapshot()

    /// 完整队列（含已播段）：队列面板全量渲染用
    /// （#125 不限量）。
    @Published private(set) var queueEntries: [QueueEntry] = []
    @Published private(set) var currentQueuePosition: Int = -1

    private var cancellables: Set<AnyCancellable> = []
    private var queueRefreshTask: Task<Void, Never>?

    private init() {
        let player = PlayerService.shared
        queueEntries = player.queueEntries
        currentQueuePosition = player.currentIndex

        // 队列三元组任一变化都刷新（位置+曲目序）。
        // 一次加歌连发多次赋值时合并为一次刷新
        // （取消上一未执行任务），不再排多个 O(n)
        // 任务在主线程叠加。
        Publishers.Merge3(
            player.$queue.map { _ in () },
            player.$effectiveOrder.map { _ in () },
            player.$currentIndex.map { _ in () }
        )
        .sink { [weak self] _ in
            Task { @MainActor [weak self] in self?.scheduleQueueRefresh() }
        }
        .store(in: &cancellables)
    }

    private func scheduleQueueRefresh() {
        queueRefreshTask?.cancel()
        queueRefreshTask = Task { @MainActor [weak self] in
            guard !Task.isCancelled else { return }
            self?.refreshQueue()
        }
    }

    /// 队列条目等价判定（build130）：位置 + playbackKey
    /// （含歌名/歌手名）+ 封面 URL，覆盖行内可见
    /// 字段；不再逐项深比较 Track 全字段（含
    /// sourceMetadata 字典），千首队列单次刷新从
    /// 数千次深比较降为字符串短路比较。
    private static func queueEntriesEqual(_ lhs: [QueueEntry], _ rhs: [QueueEntry]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        return zip(lhs, rhs).allSatisfy { pair in
            pair.0.position == pair.1.position
                && pair.0.track.playbackKey == pair.1.track.playbackKey
                && pair.0.track.album.picUrl == pair.1.track.album.picUrl
        }
    }

    private func refreshQueue() {
        let player = PlayerService.shared
        let all = player.queueEntries
        if !Self.queueEntriesEqual(all, queueEntries) {
            queueEntries = all
        }
        if currentQueuePosition != player.currentIndex {
            currentQueuePosition = player.currentIndex
        }
    }
}

/// 播放页控件面快照（#137 续拆）：时长、模式、音质
/// 派生、面板与歌词门控等只供播放页、根视图门控
/// 与少数控件消费的字段。派生量（音质档/提示/徽标/
/// 自动续播可用性）由单一合并刷新重算：切歌时多路
/// 输入连发只重算一次，不再逐 sink 各跑一遍。
@MainActor
final class PlaybackChromeSnapshot: ObservableObject {
    static let shared = PlaybackChromeSnapshot()

    /// 根视图门控用（灵动岛环/搜索武装/待导航）：三者
    /// 均为低频变化，镜像后根视图不观察
    /// PlayerService 全量发布。
    @Published private(set) var duration: TimeInterval = 0
    @Published private(set) var userPlayBeganToken = 0
    @Published private(set) var pendingDestination: Destination?
    @Published private(set) var shuffleEnabled = false
    @Published private(set) var repeatMode: RepeatMode = .off
    @Published private(set) var isFMMode = false
    @Published private(set) var trackQualityOverride: AudioQuality?
    @Published private(set) var currentQuality: AudioQuality = .standard
    @Published private(set) var qualityPlaybackNotice: String?
    @Published private(set) var activePanel: RightPanel?
    /// 音质胶囊文案镜像（播放页 Scrubber 用）：派生自
    /// servedQuality/servedQualityTrackKey/currentTrack，
    /// 在派生刷新内同步，只在文案变化时发布。
    @Published private(set) var servedQualityBadgeText = "检测中"
    /// 播放模式镜像（播放页队列胶囊/模式菜单/队列
    /// 徽标用）：只在翻转时发布。
    @Published private(set) var autoPlayEnabled = false
    @Published private(set) var crossfadeEnabled = false
    /// 自动续播可用性（派生：FM 态与队列尾曲平台
    /// 决定），在派生刷新内重算，只在变化时发布。
    @Published private(set) var autoPlayAvailable = false
    /// 音量镜像（macOS 音量条用；iOS 走系统
    /// MPVolumeView，不读本值）。
    @Published private(set) var volume: Float = 1
    /// 歌词网易云解析 id 镜像（歌词宿主构造 Song
    /// 用）：随切歌后的解析落地更新，只在变化时发布。
    @Published private(set) var resolvedNeteaseLyricID: Int?
    /// 歌词列门控镜像（播放页横屏/宽屏版式用）：有
    /// 歌词或加载中为真。LyricsStore 为 @Observable
    /// 无 Combine 发布者，经 withObservationTracking
    /// 续订，只在门控翻转时发布。
    @Published private(set) var lyricsGateOpen = false

    private var cancellables: Set<AnyCancellable> = []
    private var derivedRefreshTask: Task<Void, Never>?

    private init() {
        let player = PlayerService.shared
        duration = player.duration
        userPlayBeganToken = player.userPlayBeganToken
        pendingDestination = player.pendingDestination
        shuffleEnabled = player.shuffleEnabled
        repeatMode = player.repeatMode
        isFMMode = player.isFMMode
        trackQualityOverride = player.trackQualityOverride
        activePanel = player.activePanel
        servedQualityBadgeText = player.servedQualityBadgeText
        autoPlayEnabled = player.autoPlayEnabled
        crossfadeEnabled = player.crossfadeEnabled
        autoPlayAvailable = player.autoPlayAvailable
        volume = player.volume
        resolvedNeteaseLyricID = player.resolvedNeteaseLyricID
        lyricsGateOpen = !player.lyricsStore.lyrics.isEmpty || player.lyricsStore.isLoading
        refreshDerived()

        player.$duration
            .removeDuplicates()
            .sink { [weak self] duration in
                Task { @MainActor [weak self] in self?.duration = duration }
            }
            .store(in: &cancellables)
        player.$userPlayBeganToken
            .sink { [weak self] token in
                Task { @MainActor [weak self] in self?.userPlayBeganToken = token }
            }
            .store(in: &cancellables)
        player.$pendingDestination
            .sink { [weak self] destination in
                Task { @MainActor [weak self] in
                    guard let self, self.pendingDestination != destination else { return }
                    self.pendingDestination = destination
                }
            }
            .store(in: &cancellables)
        player.$shuffleEnabled
            .removeDuplicates()
            .sink { [weak self] enabled in
                Task { @MainActor [weak self] in self?.shuffleEnabled = enabled }
            }
            .store(in: &cancellables)
        player.$repeatMode
            .removeDuplicates()
            .sink { [weak self] mode in
                Task { @MainActor [weak self] in self?.repeatMode = mode }
            }
            .store(in: &cancellables)
        player.$isFMMode
            .removeDuplicates()
            .sink { [weak self] fm in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.isFMMode = fm
                    self.scheduleDerivedRefresh()
                }
            }
            .store(in: &cancellables)
        player.$autoPlayEnabled
            .removeDuplicates()
            .sink { [weak self] enabled in
                Task { @MainActor [weak self] in self?.autoPlayEnabled = enabled }
            }
            .store(in: &cancellables)
        player.$crossfadeEnabled
            .removeDuplicates()
            .sink { [weak self] enabled in
                Task { @MainActor [weak self] in self?.crossfadeEnabled = enabled }
            }
            .store(in: &cancellables)
        player.$volume
            .removeDuplicates()
            .sink { [weak self] volume in
                Task { @MainActor [weak self] in self?.volume = volume }
            }
            .store(in: &cancellables)
        player.$resolvedNeteaseLyricID
            .removeDuplicates()
            .sink { [weak self] lyricID in
                Task { @MainActor [weak self] in self?.resolvedNeteaseLyricID = lyricID }
            }
            .store(in: &cancellables)
        player.$activePanel
            .sink { [weak self] panel in
                Task { @MainActor [weak self] in
                    guard let self, self.activePanel != panel else { return }
                    self.activePanel = panel
                }
            }
            .store(in: &cancellables)
        // 派生量（音质档/菜单提示/徽标/自动续播可用性）
        // 的全部输入：切歌、播放状态、实播音质、五路
        // 音质输入、队列三元组与设置变化都汇入同一
        // 合并刷新，连发只重算一次。五路音质输入的
        // 发布者上游类型各异，MergeMany 要求同型
        // 发布者，逐路擦除为 AnyPublisher<Void, Never>。
        Publishers.MergeMany([
            player.$currentTrack.map { _ in () }.eraseToAnyPublisher(),
            player.$isPlaying.map { _ in () }.eraseToAnyPublisher(),
            player.$servedQuality.map { _ in () }.eraseToAnyPublisher(),
            player.$servedQualityTrackKey.map { _ in () }.eraseToAnyPublisher(),
            player.$qualitySelectionTier.map { _ in () }.eraseToAnyPublisher(),
            player.$requestedQualityTier.map { _ in () }.eraseToAnyPublisher(),
            player.$qualityCappedForProcessing.map { _ in () }.eraseToAnyPublisher(),
            player.$trackQualityOverride.map { _ in () }.eraseToAnyPublisher(),
            player.$queue.map { _ in () }.eraseToAnyPublisher(),
            player.$effectiveOrder.map { _ in () }.eraseToAnyPublisher(),
            player.$currentIndex.map { _ in () }.eraseToAnyPublisher(),
        ])
        .sink { [weak self] _ in
            Task { @MainActor [weak self] in self?.scheduleDerivedRefresh() }
        }
        .store(in: &cancellables)
        SettingsManager.shared.objectWillChange
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.scheduleDerivedRefresh() }
            }
            .store(in: &cancellables)
        observeLyricsGate()
    }

    private func scheduleDerivedRefresh() {
        derivedRefreshTask?.cancel()
        derivedRefreshTask = Task { @MainActor [weak self] in
            guard !Task.isCancelled else { return }
            self?.refreshDerived()
        }
    }

    private func refreshDerived() {
        let player = PlayerService.shared
        if trackQualityOverride != player.trackQualityOverride {
            trackQualityOverride = player.trackQualityOverride
        }
        let quality = player.currentQuality
        if currentQuality != quality {
            currentQuality = quality
        }
        let notice = player.qualityPlaybackNotice
        if qualityPlaybackNotice != notice {
            qualityPlaybackNotice = notice
        }
        let badge = player.servedQualityBadgeText
        if servedQualityBadgeText != badge {
            servedQualityBadgeText = badge
        }
        let available = player.autoPlayAvailable
        if autoPlayAvailable != available {
            autoPlayAvailable = available
        }
    }

    private func refreshLyricsGate() {
        let store = PlayerService.shared.lyricsStore
        let open = !store.lyrics.isEmpty || store.isLoading
        if lyricsGateOpen != open {
            lyricsGateOpen = open
        }
    }

    /// LyricsStore 为 @Observable（无 Combine 发布者）：
    /// withObservationTracking 订阅门控两字段，变化后
    /// 跳主线程刷新镜像并续订。onChange 在属性将变时
    /// 触发，跳线程后读到的是新值。
    private func observeLyricsGate() {
        withObservationTracking {
            let store = PlayerService.shared.lyricsStore
            _ = store.lyrics.isEmpty
            _ = store.isLoading
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.refreshLyricsGate()
                self.observeLyricsGate()
            }
        }
    }
}

/// 最近播放面快照（#137 续拆）：最近播放数组随
/// 每次起播变化，只供最近播放页与关注歌手排序
/// 消费，独立发布后不再陪跑其他观察者。
@MainActor
final class PlaybackRecentSnapshot: ObservableObject {
    static let shared = PlaybackRecentSnapshot()

    @Published private(set) var recentTracks: [Track] = []
    /// 最近播放的歌手名（按最近出现顺序去重）：关注歌手排序用。
    @Published private(set) var recentArtistNames: [String] = []

    private var cancellables: Set<AnyCancellable> = []

    private init() {
        recentTracks = PlayerService.shared.recentTracks
        refreshRecentArtistNames()

        PlayerService.shared.$recentTracks
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let tracks = PlayerService.shared.recentTracks
                    // 全等比较（非仅 key）：同 key 元数据更新
                    // （封面/歌手名补全）也要刷新。
                    if tracks != self.recentTracks {
                        self.recentTracks = tracks
                    }
                    self.refreshRecentArtistNames()
                }
            }
            .store(in: &cancellables)
    }

    private func refreshRecentArtistNames() {
        var seen = Set<String>()
        var names: [String] = []
        for track in recentTracks {
            for artist in track.artists where seen.insert(artist.name).inserted {
                names.append(artist.name)
            }
        }
        if names != recentArtistNames {
            recentArtistNames = names
        }
    }
}


@MainActor
final class HomeViewModel: ObservableObject {
    /// Shared so the loaded page survives sidebar switches (no skeleton flash).
    static let shared = HomeViewModel()

    enum State: Equatable {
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
    /// Today's daily-recommend tracks (NetEase), kept so the hero
    /// card can play the full set without a second request.
    @Published var dailyTracks: [Track] = []
    /// "Because you liked X" attribution for liked-similar tracks,
    /// keyed by `Track.playbackKey`. Empty when no seed can be
    /// attributed truthfully.
    @Published var likedSimilarSeedNames: [String: String] = [:]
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
    /// 分页/窗口轮换。
    @Published private(set) var refreshGeneration = 0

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

    /// 核心区/补充区是否仍在落地（#123）：视图据此给未
    /// 落地板块留等高占位，数据到了原地替换、不顶开
    /// 下方内容。
    @Published private(set) var corePending = false
    @Published private(set) var deferredPending = false

    /// 本轮刷新是否有分区取到空结果而保留了旧内容。
    private var refreshPartialFailure = false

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

    /// 部分失败提示：整轮全失败的回滚提示优先（已置位
    /// 时不覆盖）。
    private func surfacePartialFailureIfNeeded() {
        if refreshPartialFailure, lxSectionError == nil {
            lxSectionError = "部分内容刷新失败，已保留上次内容"
        }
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
        chartURLs += chartPreviews.values.flatMap { $0 }.prefix(12).compactMap { $0.album.picUrl?.resizedImageURL(128) }
        chartURLs += lxChartPreviews.values.flatMap { $0 }.prefix(12).compactMap { $0.album.picUrl?.resizedImageURL(128) }
        ImageCache.prefetch(urls: chartURLs, maxPixelSize: 128)

        if let dailyFirstCover, let url = dailyFirstCover.resizedImageURL(1024) {
            ImageCache.prefetch(urls: [url], maxPixelSize: 1024)
        }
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
        lxSectionError = nil
    }

    private func apply(_ snapshot: HomeRecommendationCache.Snapshot) {
        recommendPlaylists = snapshot.recommendPlaylists
        radarPlaylists = snapshot.radarPlaylists
        toplists = snapshot.toplists
        newAlbums = snapshot.newAlbums
        topArtists = snapshot.topArtists
        dailyFirstCover = snapshot.dailyFirstCover
        // Snapshots carry no daily track list or seed attribution;
        // both are refetched by the load that follows.
        dailyTracks = []
        likedSimilarSeedNames = [:]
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
              platform: LXCatalogPlatform) async {
        let request = LoadRequest(loggedIn: loggedIn, mode: mode, platform: platform)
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
        refreshPartialFailure = false
        lxSectionError = nil
        corePending = true
        deferredPending = false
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
                recommendTracks = keptIfEmpty(
                    NotInterestedStore.shared.filterTracks(tracks), recommendTracks)
                dailyFirstCover = recommendTracks.first?.album.picUrl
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
                        lxToplists = keptIfEmpty(charts, lxToplists)
                    case .content(let playlists, let tracks):
                        contentPlaylists = playlists
                        contentTracks = tracks
                        contentSettled = true
                        lxRecommendPlaylists = keptIfEmpty(playlists.filter {
                            !NotInterestedStore.shared.isPlaylistFiltered(
                                platform: $0.source, id: $0.id)
                        }, lxRecommendPlaylists)
                    case .liveTracks(let tracks):
                        liveTracks = tracks
                        liveSettled = true
                    }
                    assignTracksIfReady()
                    markCoreReadyIfNeeded()
                }
            }
            guard generation == loadGeneration else { return }

            corePending = false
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
            surfacePartialFailureIfNeeded()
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
                    recommendPlaylists = keptIfEmpty(playlists.filter {
                        !NotInterestedStore.shared.isPlaylistFiltered(
                            platform: .wy, id: String($0.id))
                    }, recommendPlaylists)
                case .tracks(let tracks):
                    // Never replace a live recommendation feed with a fixed keyword
                    // search. An empty response is shown as an empty state and can be
                    // retried with pull-to-refresh.
                    recommendTracks = keptIfEmpty(
                        NotInterestedStore.shared.filterTracks(tracks), recommendTracks)
                    LXCatalogService.logSection(.wy, page: "推荐", section: "推荐歌曲",
                        endpoint: "/api/v6/playlist/detail(热歌榜3778678,offset=\(rotation * 30))",
                        count: recommendTracks.count)
                case .toplists(let charts):
                    toplists = keptIfEmpty(charts, toplists)
                    LXCatalogService.logSection(.wy, page: "推荐", section: "官方排行榜",
                        endpoint: "/api/toplist", count: toplists.count)
                case .albums(let albums):
                    newAlbums = keptIfEmpty(albums, newAlbums)
                    LXCatalogService.logSection(.wy, page: "推荐", section: "新碟上架",
                        endpoint: "/api/album/new(offset=\(variety ? (rotation * 20) % 40 : 0))",
                        count: newAlbums.count)
                case .artists(let artists):
                    topArtists = keptIfEmpty(artists, topArtists)
                    LXCatalogService.logSection(.wy, page: "推荐", section: "推荐歌手",
                        endpoint: "/api/toplist/artist", count: topArtists.count)
                }
                markCoreReadyIfNeeded()
            }
        }
        corePending = false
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
        surfacePartialFailureIfNeeded()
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
        deferredPending = true
        deferredExtrasTask = Task { @MainActor [weak self] in
            await work()
            guard let self, generation == self.loadGeneration else { return }
            self.deferredPending = false
            self.surfacePartialFailureIfNeeded()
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
        if !daily.isEmpty {
            dailyFirstCover = daily.first?.album.picUrl
        }
        dailyTracks = keptIfEmpty(daily, dailyTracks)
        LXCatalogService.logSection(.wy, page: "推荐", section: "每日推荐",
            endpoint: "/api/v3/discovery/recommend/songs(afresh=\(variety ? 1 : 0))",
            count: daily.count)
    }

    /// Full daily-recommend set for hero-card playback: returns the
    /// already-loaded tracks, fetching once when the snapshot path
    /// left them empty.
    func dailyTracksForPlayback() async -> [Track] {
        if !dailyTracks.isEmpty { return dailyTracks }
        let fetched = (try? await NeteaseAPI.dailyRecommendSongs()) ?? []
        if !fetched.isEmpty {
            dailyTracks = fetched
            dailyFirstCover = fetched.first?.album.picUrl
        }
        return fetched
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
                platform: LXCatalogPlatform) async {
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
        await load(loggedIn: loggedIn, mode: mode, platform: platform)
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
        // 显式标注结果与闭包返回类型：多语句闭包内含
        // guard return nil、三元 nil 分支与嵌套类型成员
        // 初始化，且 let 绑定无上下文类型，推断器无法
        // 唯一确定 compactMap 的 ElementOfResult（#123
        // Codemagic 编译失败），标注后推断无歧义。
        let freshRadar: [RadarPlaylist] = Self.radarPlaylistIDs.compactMap { id -> RadarPlaylist? in
            guard !NotInterestedStore.shared.isPlaylistFiltered(
                platform: .wy, id: String(id)) else { return nil }
            guard let brief = briefs[id] else { return nil }
            // Names arrive as "今天从《…》听起|私人雷达" — split into title/subtitle.
            let parts = (brief.name ?? "").components(separatedBy: "|")
            let title = parts.count > 1 ? parts.last! : (brief.name ?? String(localized: "雷达歌单"))
            let subtitle: String? = parts.count > 1 ? parts.dropLast().joined(separator: "|") : nil
            return RadarPlaylist(id: id, title: title, subtitle: subtitle, coverURL: brief.coverImgUrl)
        }
        radarPlaylists = keptIfEmpty(freshRadar, radarPlaylists)
        // 雷达是固定 10 个官方全局歌单 id，但歌单内容由官方按
        // 登录账号实时生成（标题/封面每次现拉），不是本地固定内容。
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
                    recommendPlaylists = keptIfEmpty(playlists.filter {
                        !NotInterestedStore.shared.isPlaylistFiltered(
                            platform: .wy, id: String($0.id))
                    }, recommendPlaylists)
                case .toplists(let charts):
                    toplists = keptIfEmpty(charts, toplists)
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
        // LX 网易分支与网易模式同口径：每日推荐、新碟上架与
        // 热门歌手一并补齐（发现页三区靠它们供数）。
        async let daily: Void = loadDailyFirstCover(loggedIn: loggedIn, variety: variety,
                                                    generation: generation)
        async let albums: Void = loadNewAlbumsExtra(variety: variety, rotation: rotation,
                                                    generation: generation)
        async let artists: Void = loadTopArtistsExtra(variety: variety, rotation: rotation,
                                                      generation: generation)
        _ = await (previews, radar, liked, daily, albums, artists)
    }

    private func loadNewAlbumsExtra(variety: Bool, rotation: Int, generation: Int) async {
        let albums = await fetchNewAlbums(variety: variety, rotation: rotation)
        guard generation == loadGeneration else { return }
        newAlbums = keptIfEmpty(albums, newAlbums)
    }

    private func loadTopArtistsExtra(variety: Bool, rotation: Int, generation: Int) async {
        let artists = (try? await NeteaseAPI.topArtists(limit: 30)) ?? []
        guard generation == loadGeneration else { return }
        topArtists = keptIfEmpty(
            LXCatalogService.rotatedWindow(artists, start: rotation * 10, take: 15), topArtists)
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

        if failures > 0 {
            lxSectionError = "部分推荐内容加载失败，下拉可重试"
        } else if refreshPartialFailure {
            lxSectionError = "部分内容刷新失败，已保留上次内容"
        } else {
            lxSectionError = nil
        }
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
        guard generation == loadGeneration else { return 0 }
        guard !charts.isEmpty else {
            // 榜单源本轮为空：保留已有预览/新歌速递（#123），
            // 不整区清空。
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
            if !lxChartPreviews.isEmpty || !lxNewSongs.isEmpty {
                refreshPartialFailure = true
            }
            return 1
        }
        // 预览逐榜合并：本轮缺失的榜保留旧预览，不整区消失。
        lxChartPreviews = lxChartPreviews.merging(
            fetched.mapValues { Array($0.prefix(3)) }) { _, new in new }
        LXCatalogService.logSection(platform, page: "推荐", section: "排行榜预览",
            endpoint: "musicToplist.ToplistInfoServer/GetDetail",
            count: fetched.values.reduce(0) { $0 + min($1.count, 3) })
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
        lxHotPlaylists = keptIfEmpty(playlists.filter {
            !NotInterestedStore.shared.isPlaylistFiltered(platform: $0.source, id: $0.id)
        }, lxHotPlaylists)
        LXCatalogService.logSection(platform, page: "推荐", section: "最新歌单",
            endpoint: "playlist.PlayListPlazaServer/get_playlist_by_tag(order=2,page=\(hotPage))",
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
        lxNewAlbums = keptIfEmpty(albums, lxNewAlbums)
        if artists.isEmpty {
            // 官方歌手列表为空时：从本轮官方推荐歌曲的
            // 歌手派生，数据仍是该平台真实目录。
            artists = Self.derivedArtists(from: recommendTracks, platform: platform)
            LXCatalogService.logSection(platform, page: "推荐", section: "推荐歌手",
                endpoint: "无官方接口,派生自官方推荐歌曲歌手", count: artists.count)
        }
        lxHotArtists = keptIfEmpty(artists, lxHotArtists)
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
        } else {
            lxLikedSimilarTracks = NotInterestedStore.shared.filterTracks(tracks)
            likedSimilarSeedNames = reasons
        }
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
        if previews.isEmpty, !chartPreviews.isEmpty {
            refreshPartialFailure = true
        } else {
            // 逐榜合并：本轮缺失的榜保留旧预览。
            chartPreviews = chartPreviews.merging(previews) { _, new in new }
        }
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
            likedSimilarSeedNames = [:]
            return
        }
        let likedList = Array(liked)
        let seeds = LXCatalogService.rotatedWindow(likedList, start: rotation * 3, take: 6)
        let offset = (rotation % 3) * 5
        // 种子歌名与相似批并行拉：推荐理由「因为你红心了《…》」
        // 只写能如实归属到种子的曲目，取不到名字的种子不编。
        async let seedDetails = (try? await NeteaseAPI.songDetails(ids: seeds))?.songs ?? []
        let batches = await withTaskGroup(of: (Int, [Track]).self) { group in
            for seed in seeds {
                group.addTask {
                    (seed, (try? await NeteaseAPI.similarSongs(id: seed, limit: 10, offset: offset)) ?? [])
                }
            }
            var bySeed: [Int: [Track]] = [:]
            for await (seed, batch) in group { bySeed[seed] = batch }
            return seeds.map { ($0, bySeed[$0] ?? []) }
        }
        let seedSongs = await seedDetails
        guard generation == loadGeneration else { return }
        let seedNames = Dictionary(seedSongs.map { ($0.id, $0.name) },
                                   uniquingKeysWith: { first, _ in first })
        var seen = Set<Int>()
        var merged: [Track] = []
        var reasons: [String: String] = [:]
        // 按种子轮流取，保证每首红心歌的相似歌都有露脸机会，
        // 而不是被第一批刷满。
        let maxBatch = batches.map { $0.1.count }.max() ?? 0
        for index in 0..<maxBatch {
            for (seed, batch) in batches where batch.indices.contains(index) {
                let track = batch[index]
                guard !liked.contains(track.id), seen.insert(track.id).inserted else { continue }
                let normalized = track.normalizedForLXPlayback()
                guard !NotInterestedStore.shared.isTrackFiltered(normalized) else { continue }
                merged.append(normalized)
                if let seedName = seedNames[seed] {
                    reasons[normalized.playbackKey] = "因为你红心了《\(seedName)》"
                }
                if merged.count >= 12 { break }
            }
            if merged.count >= 12 { break }
        }
        if merged.isEmpty, !likedSimilarTracks.isEmpty {
            // 有红心却取到空：保留旧推荐（#123）；红心为空
            // 已在上方合法清零。
            refreshPartialFailure = true
        } else {
            likedSimilarTracks = merged
            likedSimilarSeedNames = reasons
        }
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
    @EnvironmentObject private var settings: SettingsManager
    @StateObject private var model = HomeViewModel.shared
    /// 播放状态只观察轻量快照（审计 #2）：progress/歌词
    /// 发布不触发本页重算；播放动作直接调 PlayerService.shared。
    @ObservedObject private var playback = PlaybackSnapshot.shared
    /// 最近播放面独立观察（#137 续拆）：起播引发的
    /// 最近播放变化只刷新关注歌手排序，不陪跑整页。
    @ObservedObject private var recent = PlaybackRecentSnapshot.shared
    @ObservedObject private var favorites = FavoritesStore.shared
    /// 「减少建议」记录：标记后推荐区即时过滤（生成时
    /// 过滤在 HomeViewModel 落地处，展示层再过滤一层
    /// 覆盖快照恢复与即时标记）。
    @ObservedObject private var notInterested = NotInterestedStore.shared
    @State private var roamCovers: [URL] = []
    @State private var heartbeatCovers: [URL] = []
    @State private var coverToken = UUID()
    /// 上次功能卡封面加载的输入签名：切 tab 回来输入没变时
    /// 不再重复拉 FM/红心封面请求。
    @State private var lastCoverSignature = ""
    @State private var officialFollowedArtists: [OfficialCollectionsService.ArtistItem] = []
    /// 关注歌手首轮派生是否完成（#123）：完成前板块以
    /// 等高占位顶位，完成且无关注时板块收起。
    @State private var followedSettled = false
    /// 关注歌手派生结果缓存（审计 #4 口径）：输入变化时
    /// 重算，body 不现算合并/排序。
    @State private var followedEntries: [FollowedArtistEntry] = []
    /// 推荐歌单横滑排派生缓存（LX 去重结果）。
    @State private var lxShelfPlaylists: [LXPlaylistSummary] = []
    /// 上次心动种子：心动播放中再点心动卡换种子时避开同一颗。
    @State private var lastHeartbeatSeed: Int?

    private var player: PlayerService { PlayerService.shared }

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                // 单个 LazyVStack 直挂 ScrollView（审计 #6）：
                // 不再 ScrollView > VStack > LazyVStack 嵌套打折。
                LazyVStack(alignment: .leading, spacing: Theme.Spacing.none) {
                    standardHomeBody(width: proxy.size.width)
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
            // 首帧即派生关注歌手（本地收藏同步可算），
            // 关注板块首帧有数据、不等加载完成才出现。
            refreshFollowedEntries()
            // 从「我的」页登录回来时官方关注歌手可能已变化：
            // 出现时补拉一次（内部按平台校验、失败只用本地）。
            Task { await loadOfficialFollowedArtists() }
        }
        .refreshable {
            await loadCurrentHome(force: true)
            // 转圈待补充区落地再停（#137 A22）：核心分区
            // 先行上屏，补充区（榜单预览/每日封面/雷达/
            // 红心相似）全部落地后转圈才结束，不再转圈
            // 停后分区跳变。
            await model.awaitDeferredExtras()
        }
        .onChange(of: favorites.items) { _, _ in refreshFollowedEntries() }
        .onChange(of: officialFollowedArtists) { _, _ in refreshFollowedEntries() }
        .onChange(of: recent.recentArtistNames) { _, _ in refreshFollowedEntries() }
        .onChange(of: model.activePlatform) { _, _ in
            // 切平台后关注板块回到 pending：官方关注落地前
            // 以等高占位顶位，不先收起后插入跳动。
            followedSettled = false
            refreshFollowedEntries()
        }
        .onChange(of: lxShelfCacheKey) { _, _ in refreshLXShelfPlaylists() }
        .onChange(of: notInterested.playlistKeys) { _, _ in refreshLXShelfPlaylists() }
    }

    private var homeTaskID: String {
        return "music-\(account.isLoggedIn)-\(settings.homeRecommendationMode.rawValue)-\(settings.homeRecommendationPlatform.rawValue)"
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
        }
    }

    @MainActor
    private func loadCurrentHome(force: Bool = false) async {
        if force {
            await model.reload(loggedIn: account.isLoggedIn,
                               mode: settings.homeRecommendationMode,
                               platform: settings.homeRecommendationPlatform)
        } else {
            // 冷启动/切回首页时先等首帧上屏再发网络请求：
            // 首帧只渲染骨架与缓存数据，刷新在帧后异步进行。
            // 下拉刷新（force）是用户主动触发，不延后。
            await StartupTiming.waitForFirstFrame()
            await model.load(loggedIn: account.isLoggedIn,
                             mode: settings.homeRecommendationMode,
                             platform: settings.homeRecommendationPlatform)
        }
        // 功能卡轮播封面与官方关注歌手是装饰性/分区数据：
        // 后台补齐即可，不阻塞本轮加载完成。
        Task { await loadRotatingCovers() }
        Task { await loadOfficialFollowedArtists() }
        // 派生缓存首帧兜底：数据已在手时 onChange 不会再
        // 触发，加载完成后主动刷一次。
        refreshLXShelfPlaylists()
        refreshFollowedEntries()
    }

    /// Live song art for LX 漫游 and 心动模式. Does not start playback.
    private func loadRotatingCovers() async {
        // 输入没变且封面已在手时跳过：切 tab 回来不重复拉
        // FM/红心封面请求（封面本身走图片缓存、零网络）。
        let signature = "\(settings.homeRecommendationMode.rawValue)-\(model.activePlatform.rawValue)-\(model.recommendTracks.first?.id ?? 0)-\(account.likedTrackIDs.count)-\(model.recommendPlaylists.first?.id ?? 0)"
        if signature == lastCoverSignature,
           !roamCovers.isEmpty || !heartbeatCovers.isEmpty {
            return
        }
        lastCoverSignature = signature
        let token = UUID()
        coverToken = token
        if settings.homeRecommendationMode == .lx {
            let pool = echoCoverURLs(from: model.recommendTracks, limit: 24)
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
    }

    // MARK: - 已加载四板块（#120：三卡片 / 根据你喜爱的歌曲推荐 /
    // 推荐歌单 / 关注的歌手；官方排行榜已迁发现页）

    @ViewBuilder
    private func loadedSections(width: CGFloat) -> some View {
#if os(macOS)
        homePlatformPicker
            .padding(.horizontal, Theme.Layout.contentInset)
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

        heroCards(width: width)

        // 板块逐区落地但布局全程稳定（#123）：未落地的
        // 板块以等高占位顶住位置，数据到了原地替换，
        // 不再插入顶开下方板块、不重叠。
        if !likedSimilarDisplayTracks.isEmpty {
            LikedSimilarPagerSection(
                tracks: likedSimilarDisplayTracks,
                seedNames: model.likedSimilarSeedNames,
                currentKey: playback.currentKey,
                isPlaying: playback.isPlaying,
                platform: model.activePlatform
            ) { track in
                player.play(tracks: likedSimilarDisplayTracks, source: .none,
                            startAt: track, context: nil)
            }
            .padding(.top, Theme.Spacing.xxl)
        } else if likedSectionPending {
            likedSectionPlaceholder
                .padding(.top, Theme.Spacing.xxl)
        }

        if hasRecommendPlaylists {
            recommendPlaylistsSection
                .padding(.top, Theme.Spacing.xxl)
        } else if playlistsSectionPending {
            playlistsSectionPlaceholder
                .padding(.top, Theme.Spacing.xxl)
        }

        if !followedEntries.isEmpty {
            followedArtistsSection
                .padding(.top, Theme.Spacing.xxl)
        } else if followedSectionPending {
            followedSectionPlaceholder
                .padding(.top, Theme.Spacing.xxl)
        }

        if likedSimilarDisplayTracks.isEmpty, !hasRecommendPlaylists, followedEntries.isEmpty,
           !likedSectionPending, !playlistsSectionPending, !followedSectionPending {
            EmptyStateView(icon: "music.note.list", title: "暂无推荐内容，下拉刷新")
                .frame(minHeight: 260)
        }

        PlayerClearanceSpacer()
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
        likedSectionApplicable
            && (model.state != .loaded || model.corePending || model.deferredPending)
    }

    private var playlistsSectionPending: Bool {
        model.state != .loaded || model.corePending || model.deferredPending
    }

    private var followedSectionPending: Bool {
        !followedSettled
    }

    private var likedSectionPlaceholder: some View {
        SkeletonTimelineScope {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            HomeSectionHeader(title: "根据你喜爱的歌曲推荐", platforms: [model.activePlatform])
            SkeletonView(cornerRadius: Theme.Radius.standard)
                .frame(height: 196)
                .padding(.horizontal, Theme.Layout.contentInset)
            Color.clear.frame(height: 8)
        }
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

    private var followedSectionPlaceholder: some View {
        SkeletonTimelineScope {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            HomeSectionHeader(title: "关注的歌手", platforms: [model.activePlatform])
            HStack(spacing: Theme.Spacing.xl) {
                ForEach(0..<4, id: \.self) { _ in
                    VStack(spacing: Theme.Spacing.sm) {
                        SkeletonView(cornerRadius: 42)
                            .frame(width: 84, height: 84)
                        SkeletonView(cornerRadius: Theme.Radius.badge)
                            .frame(width: 56, height: 12)
                    }
                }
            }
            .frame(height: 122, alignment: .top)
            .clipped()
            .padding(.horizontal, Theme.Layout.contentInset)
            .padding(.vertical, Theme.Spacing.xs)
        }
        }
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
        model.recommendPlaylists.filter {
            !notInterested.isPlaylistFiltered(platform: .wy, id: String($0.id))
        }
    }

    private var hasRecommendPlaylists: Bool {
        if isNetEaseHome {
            return !filteredRadarPlaylists.isEmpty || !filteredRecommendPlaylists.isEmpty
        }
        return !lxShelfPlaylists.isEmpty
    }

    private var lxShelfCacheKey: String {
        model.lxHotPlaylists.map(\.id).joined(separator: ",")
            + "|" + model.lxRecommendPlaylists.map(\.id).joined(separator: ",")
    }

    private func refreshLXShelfPlaylists() {
        var seen = Set<String>()
        lxShelfPlaylists = Array((model.lxHotPlaylists + model.lxRecommendPlaylists)
            .filter { seen.insert($0.id).inserted }
            .filter {
                !NotInterestedStore.shared.isPlaylistFiltered(
                    platform: $0.source, id: $0.id)
            }
            .prefix(16))
    }

    // MARK: - 三卡片

    private func heroCards(width: CGFloat) -> some View {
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
        return VStack(spacing: gap) {
            dailyHeroCard(height: dailyHeight)
            HStack(alignment: .top, spacing: gap) {
                heartbeatHeroCard(height: rowHeight)
                    .frame(width: heartbeatWidth)
                roamHeroCard(height: rowHeight)
            }
        }
        .padding(.horizontal, Theme.Layout.contentInset)
        .padding(.vertical, Theme.Spacing.sm)
    }

    private var dailyEyebrow: String {
        let calendar = Calendar.current
        let month = calendar.component(.month, from: .now)
        let day = calendar.component(.day, from: .now)
        return "\(month)月\(day)日 · 每日推荐"
    }

    private var dailyTitle: String {
        model.dailyTracks.isEmpty ? "每日推荐" : "今天的 \(model.dailyTracks.count) 首"
    }

    private var showsDailyPlayButton: Bool {
        isNetEaseHome ? account.isLoggedIn : !model.recommendTracks.isEmpty
    }

    private func dailyHeroCard(height: CGFloat) -> some View {
        ZStack(alignment: .bottomTrailing) {
            NavigationLink(value: Destination.daily) {
                HeroPlayCard(
                    eyebrow: dailyEyebrow,
                    title: dailyTitle,
                    subtitle: isNetEaseHome && !account.isLoggedIn
                        ? "登录后查看每日推荐" : "根据你的口味生成",
                    coverURL: model.dailyFirstCover?.resizedImageURL(1024),
                    fallbackGradient: [Color(red: 0.16, green: 0.20, blue: 0.42),
                                       Color(red: 0.36, green: 0.24, blue: 0.62)],
                    platform: model.activePlatform,
                    height: height,
                    showsPlayGlyph: showsDailyPlayButton
                )
                .libraryZoomSource(Destination.daily.zoomSourceID)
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
        if isNetEaseHome {
            Task {
                let tracks = await model.dailyTracksForPlayback()
                guard !tracks.isEmpty else {
                    FeedbackCenter.shared.show(String(localized: "每日推荐暂时不可用"), kind: .failure)
                    return
                }
                player.play(tracks: tracks, source: .daily, context: .daily)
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
        return lxHeartbeatHasSeeds ? "你的红心歌曲和相似推荐" : "先红心几首歌吧"
    }

    private var showsHeartbeatPlayGlyph: Bool {
        isNetEaseHome ? account.isLoggedIn : lxHeartbeatHasSeeds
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
            HeroPlayCard(
                eyebrow: nil,
                title: "心动模式",
                subtitle: heartbeatSubtitle,
                coverURL: heartbeatCovers.first,
                fallbackGradient: [Color(red: 0.85, green: 0.19, blue: 0.41),
                                   Color(red: 0.98, green: 0.42, blue: 0.34)],
                platform: model.activePlatform,
                height: height,
                showsPlayGlyph: showsHeartbeatPlayGlyph
            )
        }
        .buttonStyle(.interactiveCard)
    }

    private func roamHeroCard(height: CGFloat) -> some View {
        Button {
            player.startFM()
        } label: {
            HeroPlayCard(
                eyebrow: nil,
                title: "LX 漫游",
                subtitle: "按首页平台生成漫游队列",
                coverURL: roamCovers.first,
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

    // MARK: - 推荐歌单（私人雷达打头）

    private var recommendPlaylistsSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            HomeSectionHeader(title: "推荐歌单", platforms: [model.activePlatform]) {
                NavigationLink(value: Destination.homePlaylistsAll) {
                    Text("查看全部")
                        .font(AppFont.font(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
            HorizontalShelfRow(rowHeight: 196) {
                if isNetEaseHome {
                    ForEach(filteredRadarPlaylists) { radar in
                        RadarPlaylistCard(radar: radar).equatable()
                    }
                    ForEach(Array(filteredRecommendPlaylists.prefix(max(0, 16 - filteredRadarPlaylists.count)))) { playlist in
                        NetEasePlaylistCard(playlist: playlist).equatable()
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

    /// 关注歌手头像窗口预取（#137）：当前格之后 16 个
    /// 头像提前进缓存，横滑到下一屏不闪块。
    private func prefetchFollowedAvatars(from index: Int) {
        let window = followedEntries.dropFirst(index + 1).prefix(16)
        let urls = window.compactMap { $0.avatarURL?.resizedImageURL(256) }
        ImageCache.prefetch(urls: urls, maxPixelSize: 256)
    }

    // MARK: - 关注的歌手

    private var followedArtistsSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            HomeSectionHeader(title: "关注的歌手", platforms: [model.activePlatform]) {
                NavigationLink(value: Destination.followedArtistsAll(model.activePlatform)) {
                    Text("查看全部")
                        .font(AppFont.font(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
            HorizontalShelfRow(rowHeight: 122) {
                ForEach(Array(followedEntries.enumerated()), id: \.element.id) { index, entry in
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
                    .artistContextMenu(followedArtistMenuModel(entry))
                    .onAppear { prefetchFollowedAvatars(from: index) }
                }
            }
        }
    }

    /// 关注歌手长按菜单（歌手菜单统一轮）：内容与歌手
    /// 详情 ••• 一致，关注状态现读本地优先快照。
    private func followedArtistMenuModel(_ entry: FollowedArtistEntry) -> ArtistMenuModel {
        FollowedArtistEntry.menuModel(entry: entry, platform: model.activePlatform) {
            await loadOfficialFollowedArtists()
        }
    }

    private func loadOfficialFollowedArtists() async {
        let platform = model.activePlatform
        guard OfficialCollectionsService.hasOfficialAccount(platform),
              OfficialCollectionsService.isLoggedIn(platform) else {
            if !officialFollowedArtists.isEmpty { officialFollowedArtists = [] }
            followedSettled = true
            return
        }
        let loaded = try? await OfficialCollectionsService.loadCollections(platform: platform)
        guard model.activePlatform == platform else { return }
        officialFollowedArtists = loaded?.artists ?? []
        followedSettled = true
    }

    /// 关注歌手合并口径与资料库歌手段一致（官方在前、本地
    /// 在后、待删意图不显示、按平台|id 去重），只取当前
    /// 平台；排序按最近播放的歌手顺序。结果缓存在
    /// followedEntries，输入变化时由 onChange 重算。
    private func refreshFollowedEntries() {
        followedEntries = FollowedArtistEntry.merged(
            platform: model.activePlatform,
            official: officialFollowedArtists,
            favoriteItems: favorites.items,
            recentNames: recent.recentArtistNames)
    }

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

            if likedSectionApplicable {
                likedSectionPlaceholder
                    .padding(.top, Theme.Spacing.xxl)
            }

            playlistsSectionPlaceholder
                .padding(.top, Theme.Spacing.xxl)

            followedSectionPlaceholder
                .padding(.top, Theme.Spacing.xxl)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        }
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

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .bottomLeading) {
                if let coverURL {
                    CachedAsyncImage(url: coverURL, maxPixelSize: 1024)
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
            VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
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
/// 播放状态经快照以值传入，未变化的行不重绘。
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
        Button(action: action) {
            HStack(spacing: Theme.Spacing.lg) {
                CachedAsyncImage(url: track.album.picUrl?.resizedImageURL(160))
                    .frame(width: 52, height: 52)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.thumb, style: .continuous))
                VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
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
                if isCurrent {
                    Image(systemName: isPlayingCurrent ? "speaker.wave.2.fill" : "pause.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Theme.accent)
                }
            }
            .frame(height: 64)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .trackContextMenu(track: track)
        .accessibilityLabel(Text(verbatim: "播放 \(track.name)"))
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
        stride(from: 0, to: tracks.count, by: 3).map { start in
            Array(tracks[start..<min(start + 3, tracks.count)])
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            HomeSectionHeader(title: "根据你喜爱的歌曲推荐", platforms: [platform]) {
                NavigationLink(value: Destination.likedSimilarAll) {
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
            if displayPages.count > 1 {
                HStack(spacing: Theme.Spacing.sm) {
                    ForEach(displayPages.indices, id: \.self) { index in
                        Circle()
                            .fill(index == (currentPage ?? 0) ? Color.primary : Color.secondary.opacity(0.35))
                            .frame(width: 6, height: 6)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.top, Theme.Spacing.micro)
            }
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
        let newKeys = tracks.map(\.playbackKey)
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
            let pageWidth = max(geo.size.width - Theme.Layout.contentInset * 2 - 28, 220)
            if #available(iOS 17.0, macOS 14.0, *) {
                ScrollView(.horizontal, showsIndicators: false) {
                    pageStack(pageWidth: pageWidth)
                        .scrollTargetLayout()
                }
                .scrollTargetBehavior(.viewAligned)
                .scrollPosition(id: $currentPage)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    pageStack(pageWidth: pageWidth)
                }
            }
        }
        .frame(height: 196)
    }

    private func pageStack(pageWidth: CGFloat) -> some View {
        LazyHStack(alignment: .top, spacing: Theme.Spacing.xl) {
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
struct LikedSimilarAllView: View {
    @StateObject private var model = HomeViewModel.shared
    @ObservedObject private var playback = PlaybackSnapshot.shared
    @ObservedObject private var notInterested = NotInterestedStore.shared
    @EnvironmentObject private var account: AccountStore
    @EnvironmentObject private var settings: SettingsManager

    private var tracks: [Track] {
        notInterested.filterTracks(
            model.activeMode == .lx && model.activePlatform != .wy
                ? model.lxLikedSimilarTracks
                : model.likedSimilarTracks)
    }

    /// 相似推荐属补充区：核心区或补充区任一未落地
    /// 都算加载中，不先闪空态（#137 A4）。idle 为
    /// 首页尚未启动加载，同样按加载中呈现。
    private var isLoading: Bool {
        model.state == .idle || model.state == .loading
            || model.corePending || model.deferredPending
    }

    private var errorMessage: String? {
        if case .error(let message) = model.state { return message }
        return model.lxSectionError
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: Theme.Spacing.none) {
                if !tracks.isEmpty {
                    ForEach(tracks, id: \.playbackKey) { track in
                        LikedSimilarTrackRow(
                            track: track,
                            reason: model.likedSimilarSeedNames[track.playbackKey],
                            isCurrent: track.playbackKey == playback.currentKey,
                            isPlayingCurrent: track.playbackKey == playback.currentKey && playback.isPlaying
                        ) {
                            PlayerService.shared.play(tracks: tracks, source: .none,
                                                      startAt: track, context: nil)
                        }
                        .equatable()
                    }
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
                    .frame(minHeight: 300)
                } else {
                    EmptyStateView(icon: "heart.text.square",
                                   title: "暂无推荐歌曲",
                                   subtitle: "多听几首喜欢的歌，这里会根据你的喜好推荐相似歌曲")
                        .frame(minHeight: 300)
                }
                PlayerClearanceSpacer()
            }
            .padding(.horizontal, Theme.Layout.contentInset)
            .padding(.vertical, Theme.Spacing.md)
        }
        .navigationTitle("根据你喜爱的歌曲推荐")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await reloadHome() }
    }

    @MainActor
    private func reloadHome() async {
        await model.reload(loggedIn: account.isLoggedIn,
                           mode: settings.homeRecommendationMode,
                           platform: settings.homeRecommendationPlatform)
    }
}

// MARK: - 推荐歌单卡（Equatable 只比展示字段，审计 #3）

@MainActor
func playNetEasePlaylist(id: Int) {
    Task {
        guard let detail = try? await NeteaseAPI.playlistDetail(id: id) else { return }
        var tracks = detail.playlist.tracks
        if tracks.isEmpty {
            let ids = detail.playlist.trackIds.map(\.id)
            tracks = (try? await NeteaseAPI.songDetails(ids: Array(ids.prefix(500))))?.songs ?? []
        }
        guard !tracks.isEmpty else { return }
        PlayerService.shared.play(tracks: tracks, source: .playlist(id),
                                  context: .playlist(id: id, name: detail.playlist.name))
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
    @StateObject private var model = HomeViewModel.shared
    @ObservedObject private var notInterested = NotInterestedStore.shared
    @EnvironmentObject private var account: AccountStore
    @EnvironmentObject private var settings: SettingsManager

    private var isNetEaseHome: Bool {
        model.activeMode == .netease || model.activePlatform == .wy
    }

    private var visibleRadarPlaylists: [HomeViewModel.RadarPlaylist] {
        model.radarPlaylists.filter {
            !notInterested.isPlaylistFiltered(platform: .wy, id: String($0.id))
        }
    }

    private var visibleRecommendPlaylists: [PlaylistSummary] {
        model.recommendPlaylists.filter {
            !notInterested.isPlaylistFiltered(platform: .wy, id: String($0.id))
        }
    }

    private var lxPlaylists: [LXPlaylistSummary] {
        var seen = Set<String>()
        return (model.lxHotPlaylists + model.lxRecommendPlaylists)
            .filter { seen.insert($0.id).inserted }
            .filter {
                !notInterested.isPlaylistFiltered(platform: $0.source, id: $0.id)
            }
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
        model.state == .idle || model.state == .loading || model.corePending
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
                            ForEach(visibleRadarPlaylists) { radar in
                                RadarPlaylistCard(radar: radar).equatable()
                            }
                            ForEach(visibleRecommendPlaylists) { playlist in
                                NetEasePlaylistCard(playlist: playlist).equatable()
                            }
                        }
                    } else {
                        CardGrid {
                            ForEach(lxPlaylists) { playlist in
                                LXPlaylistCard(playlist: playlist).equatable()
                            }
                        }
                    }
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
                           mode: settings.homeRecommendationMode,
                           platform: settings.homeRecommendationPlatform)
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
    @ObservedObject private var favorites = FavoritesStore.shared
    @ObservedObject private var recent = PlaybackRecentSnapshot.shared
    @ObservedObject private var pendingSync = PendingFavoriteSyncStore.shared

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
        .onChange(of: recent.recentArtistNames) { _, _ in refreshEntries() }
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
            recentNames: recent.recentArtistNames)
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

// MARK: - 带名次的歌曲行（发现页榜单卡共用）

struct RankedTrackRow: View, Equatable {
    var fontVersion: Int = AppFont.version
    let track: Track
    let rank: Int
    var coverSize: CGFloat = 36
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
            && lhs.rank == rhs.rank
            && lhs.coverSize == rhs.coverSize
            && lhs.isCurrent == rhs.isCurrent
            && lhs.isPlayingCurrent == rhs.isPlayingCurrent
    }

    var body: some View {
        // 参考图行布局（#121 定版）：封面 → 名次 → 歌名/
        // 歌手两行 → 行尾播放键。行主体与播放键同为播放
        // 该行歌曲（队列为该榜曲目），长按菜单挂整行。
        HStack(spacing: Theme.Spacing.lg) {
            Button(action: action) {
                HStack(spacing: Theme.Spacing.lg) {
                    CachedAsyncImage(url: track.album.picUrl?.resizedImageURL(256), maxPixelSize: 256)
                        .frame(width: coverSize, height: coverSize)
                        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))
                    // 序号数字用 OPPO Sans 4.0 粗体子集
                    // （build126，与详情页序号同口径），
                    // 字高约歌名的 0.84 倍。
                    Text("\(rank)")
                        .font(RankNumeralFont.font(size: 16))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(width: 28)
                    VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                        Text(track.name)
                            .font(AppFont.font(size: 16, weight: .medium))
                            .foregroundStyle(isCurrent ? Theme.accent : .primary)
                            .lineLimit(1)
                        Text(track.artistNames)
                            .font(AppFont.font(size: 13))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: Theme.Spacing.none)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: "播放 \(track.name)"))
            Button(action: action) {
                Image(systemName: isCurrent ? (isPlayingCurrent ? "speaker.wave.2.fill" : "pause.fill") : "play.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(isCurrent ? Theme.accent : .secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: "播放 \(track.name)"))
        }
        .frame(height: coverSize + 12)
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
    @Environment(\.scenePhase) private var scenePhase
    @State private var index = 0

    var body: some View {
        CachedAsyncImage(url: urls.indices.contains(index) ? urls[index] : urls.first, maxPixelSize: 512)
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
                    withAnimation(Theme.Animation.emphasis) {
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

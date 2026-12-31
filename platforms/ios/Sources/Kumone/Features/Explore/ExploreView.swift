import SwiftUI
import Observation
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// 发现页（照 MeloX「发现」的形态重写）：顶部横滑分类
/// （推荐歌单 / 排行榜 / 精品歌单 / 全部 / 各曲风），下面
/// 是精选横滑大卡，再下面是同分类的歌单网格。网易云分类
/// 与 MeloX `playlists(category:limit:)` 一致：推荐走
/// personalized、排行榜走 toplist、精品走 highquality/list、
/// 其余走 playlist/list 的 cat 分类；QQ 走 Echo 现有
/// 接口层（推荐、官方榜、歌单搜索）。
@MainActor
@Observable
final class DiscoverViewModel {
    static let shared = DiscoverViewModel()

    static let categories = [
        "推荐歌单", "排行榜", "精品歌单", "全部", "华语", "欧美", "流行",
        "摇滚", "民谣", "电子", "轻音乐", "影视原声", "ACG",
    ]

    /// 一级分类（build130）：分类玻璃横条直接露出的
    /// 常用项；其余分类收进「更多」菜单。官方→精品
    /// 歌单（官方精品位），与现有 13 分类命名对齐。
    static let primaryCategories = ["推荐歌单", "精品歌单", "华语", "流行", "摇滚", "民谣"]
    static let moreCategories = ["排行榜", "全部", "欧美", "电子", "轻音乐", "影视原声", "ACG"]

    /// 一级分类在横条上的短标签（横条宽度有限）。
    static func shortLabel(for category: String) -> String {
        switch category {
        case "推荐歌单": return "推荐"
        case "精品歌单": return "精品"
        default: return category
        }
    }

    /// 广场排序（build130 两档、build131 全分区）：
    /// 最新/最热两档全部分区都显示；有官方排序参数
    /// 的分区走官方（网易云 order new/hot、QQ order
    /// 2/5），无官方参数的分区走客户端排序（最热按
    /// 播放量、最新按创建/更新时间，取不到时间回退
    /// 接口原始顺序）。收藏最多两平台均无排序参数、
    /// 摘要模型也无收藏数，不显示、不本地冒充。
    enum PlazaSort: String, CaseIterable {
        case newest
        case hottest

        var displayName: String {
            switch self {
            case .newest: return "最新"
            case .hottest: return "最热"
            }
        }
    }

    /// 官方排序参数适用面（build131）：网易云曲风/
    /// 全部走 playlist/list order，推荐（个性化）、
    /// 排行榜（固定榜单）、精品（lasttime 游标按更新
    /// 时间走）无官方排序参数；QQ 推荐/精品/曲风走
    /// 广场 order，排行榜（GetAll 固定列表）无参数。
    /// 不适用官方参数的分区改走客户端排序，排序控件
    /// 全部分区都显示。
    static func officialSortApplicable(_ category: String,
                                       platform: LXCatalogPlatform) -> Bool {
        switch platform {
        case .wy:
            return category != "推荐歌单" && category != "排行榜" && category != "精品歌单"
        case .tx:
            // QQ 插件分类路带官方排序参数（广场
            // order 5/2）；宿主分类内容路无排序
            // 参数，是否客户端排序由路线判定
            // （routeClientSorts，fix182 复核
            // 必挂 5），不在此一刀切。
            return category != "排行榜"
        case .aggregate, .qs, .kg, .kw:
            return false
        }
    }

    /// QQ 插件当前是否注册分类能力（fix182）：
    /// 每次 load 前刷新（插件启停即时生效），
    /// 决定 QQ 分类走官方序还是客户端序。
    @ObservationIgnored private var qqBrowseCapable = false

    /// QQ 本分类的实际供数路线是否客户端排序
    /// （fix182 复核必挂 5）：插件有分类能力
    /// 时全部分类走官方序（切排序重拉）；宿主
    /// 供数时只有广场全部（推荐/全部）带官方
    /// order，精品与各分类走客户端排序。
    private func routeClientSorts(_ category: String) -> Bool {
        guard platform == .tx, !qqBrowseCapable else { return false }
        return category != "推荐歌单" && category != "全部"
    }

    /// 当前平台下该分区是否走客户端排序
    /// （build131，fix182 路线感知）。
    private func usesClientSort(_ category: String) -> Bool {
        routeClientSorts(category)
            || !Self.officialSortApplicable(category, platform: platform)
    }

    /// 客户端排序（build131）：最热按播放量降序、
    /// 同量按更新时间降序；最新按创建/更新时间降序、
    /// 同时刻按播放量降序，全集取不到时间时回退
    /// 接口原始顺序（不编时间）。同键保持基础序
    /// （offset 稳定），续页追加后对已加载全集重排。
    private static func clientSorted(_ items: [Item], sort: PlazaSort) -> [Item] {
        let indexed = Array(items.enumerated())
        switch sort {
        case .hottest:
            return indexed.sorted { lhs, rhs in
                if lhs.element.playCount != rhs.element.playCount {
                    return lhs.element.playCount > rhs.element.playCount
                }
                if lhs.element.sortTime != rhs.element.sortTime {
                    return lhs.element.sortTime > rhs.element.sortTime
                }
                return lhs.offset < rhs.offset
            }.map(\.element)
        case .newest:
            guard indexed.contains(where: { $0.element.sortTime > 0 }) else {
                return items
            }
            return indexed.sorted { lhs, rhs in
                if lhs.element.sortTime != rhs.element.sortTime {
                    return lhs.element.sortTime > rhs.element.sortTime
                }
                if lhs.element.playCount != rhs.element.playCount {
                    return lhs.element.playCount > rhs.element.playCount
                }
                return lhs.offset < rhs.offset
            }.map(\.element)
        }
    }

    /// 基础序 → 展示序（build131）：官方排序分区
    /// 基础序即官方序；客户端排序分区按当前排序
    /// 对基础序重排。缓存与分页游标只认基础序，
    /// 切排序不冲分页深度。
    private func displayItems(from baseItems: [Item], category: String,
                              paginationOverride: PaginationState? = nil) -> [Item] {
        let effective = paginationOverride ?? pagination
        let clientSorts = usesClientSort(category) || effective.qqSearchFallback
        return clientSorts ? Self.clientSorted(baseItems, sort: sort) : baseItems
    }

    private static let categoryStorageKey = "discover.plaza.category"
    private static let sortStorageKey = "discover.plaza.sort"

    init() {
        // build130：记住上次选的分类与排序，冷启动直接
        // 停在该分类（数据按该分类加载）。QQ 官方
        // 分类名不在静态表内（fix182）：先原样恢复，
        // 平台归一在 followHome 按当前平台映射/
        // 回退，不在此丢弃。
        if let saved = UserDefaults.standard.string(forKey: Self.categoryStorageKey),
           !saved.isEmpty {
            category = saved
        }
        if let savedSort = UserDefaults.standard.string(forKey: Self.sortStorageKey),
           let restored = PlazaSort(rawValue: savedSort) {
            sort = restored
        }
    }

    enum Item: Identifiable {
        case playlist(LXPlaylistSummary)
        case toplist(ToplistItem)

        var id: String {
            switch self {
            case .playlist(let playlist): "playlist-\(playlist.source.rawValue)-\(playlist.id)"
            case .toplist(let toplist): "toplist-\(toplist.id)"
            }
        }

        var name: String {
            switch self {
            case .playlist(let playlist): playlist.name
            case .toplist(let toplist): toplist.name
            }
        }

        var coverURL: URL? {
            switch self {
            case .playlist(let playlist): playlist.coverURL?.resizedImageURL(512)
            case .toplist(let toplist): toplist.coverImgUrl?.resizedImageURL(512)
            }
        }

        var subtitle: String {
            switch self {
            case .playlist(let playlist): playlist.author ?? ""
            case .toplist(let toplist): toplist.updateFrequency ?? ""
            }
        }

        var playCount: Int {
            switch self {
            case .playlist(let playlist): playlist.playCount
            case .toplist(let toplist): toplist.playCount
            }
        }

        /// 客户端最新排序键（build131）：歌单取摘要
        /// sortTime；网易云榜单摘要无更新时间字段，
        /// 恒 0 走原始顺序回退。
        var sortTime: Int {
            switch self {
            case .playlist(let playlist): playlist.sortTime
            case .toplist: 0
            }
        }

        var destination: Destination {
            switch self {
            case .playlist(let playlist):
                .lxPlaylist(source: playlist.source, id: playlist.id)
            case .toplist(let toplist):
                .toplist(toplist.id)
            }
        }
    }

    /// MeloX ExploreView 的 LoadingPhase：空状态只在 `.loaded`
    /// 且结果确为空时出现，失败只在重试耗尽后以 `.failed` 出现，
    /// 加载中绝不闪「暂无歌单」或失败文案。
    enum Phase: Equatable {
        case loading
        case loaded
        case failed(String)
        /// 阶段4：当前平台无启用插件的广场空态，
        /// 与加载失败分开（不进重试环、不读缓存）。
        case pluginUnavailable
    }

    /// 落无插件空态（阶段4）：清展示内容与分页，
    /// 缓存不读不写；切到有插件平台或插件装回后
    /// 由 load 正常重拉。
    private func enterPluginUnavailable() {
        // Stage 4 review H2: pre-bootstrap unavailability is
        // "still loading"; the task-id bootstrap bit re-runs
        // the load once registration lands.
        guard PluginManager.shared.isBootstrapped else { return }
        items = []
        loadedBaseItems = []
        tracks = []
        pagination = PaginationState()
        publishPagination()
        loadedKey = nil
        phase = .pluginUnavailable
    }

    var platform: LXCatalogPlatform = .wy
    var category = "推荐歌单"

    /// QQ 官方分类树（fix182）：宿主直连
    /// get_all_categories 全量分组（热门/主题/
    /// 场景/心情/年代/流派/语种），分类条「更多」
    /// 按组展开。未拉到时回退静态分类表（别名
    /// 在目录层映射到官方 id）。
    var qqCategoryGroups: [LXCatalogService.QQPlazaCategoryGroup] = []
    @ObservationIgnored private var qqCategoriesTask: Task<Void, Never>?

    /// 当前平台广场分类全集：网易云静态 13 类；
    /// QQ 为推荐/排行榜/精品/全部 + 官方分类树
    /// 全量（精品与广场「精品歌单」同指官方
    /// 精品分类，不重复列）。
    var plazaCategories: [String] {
        guard platform == .tx, !qqCategoryGroups.isEmpty else {
            return Self.categories
        }
        var names = ["推荐歌单", "排行榜", "精品歌单", "全部"]
        var seen = Set(names)
        for group in qqCategoryGroups {
            for category in group.categories where category.name != "精品" {
                if seen.insert(category.name).inserted {
                    names.append(category.name)
                }
            }
        }
        return names
    }

    /// 分类条一级项：QQ 按官方名（国语即华语
    /// 官方分类），网易云不变。
    var plazaPrimaryCategories: [String] {
        platform == .tx
            ? ["推荐歌单", "精品歌单", "国语", "流行", "摇滚", "民谣"]
            : Self.primaryCategories
    }

    /// 「更多」菜单分组：QQ 按官方分类组展开
    /// 全分类（排行榜/全部置顶无组名），网易云
    /// 静态更多表。
    var plazaMoreGroups: [(title: String?, names: [String])] {
        guard platform == .tx, !qqCategoryGroups.isEmpty else {
            return [(nil, Self.moreCategories)]
        }
        var groups: [(title: String?, names: [String])] = [(nil, ["排行榜", "全部"])]
        for group in qqCategoryGroups {
            let names = group.categories.map(\.name).filter { $0 != "精品" }
            if !names.isEmpty {
                groups.append((group.name, names))
            }
        }
        return groups
    }

    var plazaMoreCategories: [String] {
        plazaMoreGroups.flatMap(\.names)
    }

    /// 拉 QQ 官方分类树（fix182）：单飞、失败
    /// 静默保留静态表，下次进页再试。
    func loadQQCategoriesIfNeeded() {
        guard platform == .tx, qqCategoryGroups.isEmpty,
              qqCategoriesTask == nil else { return }
        qqCategoriesTask = Task { @MainActor [weak self] in
            let groups = await LXCatalogService.qqPlazaCategoryGroups()
            guard let self else { return }
            self.qqCategoriesTask = nil
            guard self.platform == .tx, !groups.isEmpty else { return }
            self.qqCategoryGroups = groups
            // 树到达先别名归一再判定（fix182 复核
            // 必挂 4）：树未到时静态菜单选的欧美/
            // 影视原声归一到英语/影视仍在官方
            // 全集，不被 yank 回推荐。
            let normalized = Self.normalizedCategory(self.category, for: .tx)
            if normalized != self.category {
                // 走 select 同步缓存键与加载（直接
                // 改名会让 loadedKey 与新键错位、
                // 续页被守卫挡住）。
                self.select(normalized)
                return
            }
            // 当前分类不在官方全集内时回推荐。
            if !self.plazaCategories.contains(self.category) {
                self.select("推荐歌单")
            }
        }
    }

    /// 切平台分类名归一（fix182）：QQ 官方名与
    /// 网易云分类名互转（华语↔国语、欧美↔英语、
    /// 影视原声↔影视），QQ 独有分类切回网易云
    /// 时回推荐歌单。
    private static func normalizedCategory(
        _ category: String, for platform: LXCatalogPlatform
    ) -> String {
        switch platform {
        case .tx:
            switch category {
            case "华语": return "国语"
            case "欧美": return "英语"
            case "影视原声": return "影视"
            default: return category
            }
        case .wy:
            switch category {
            case "国语": return "华语"
            case "英语": return "欧美"
            case "影视": return "影视原声"
            default:
                return Self.categories.contains(category) ? category : "推荐歌单"
            }
        default:
            return category
        }
    }
    /// 广场排序偏好（build130）：全局记一份、重启
    /// 保留；默认最新（#123 定版口径不变）。
    var sort: PlazaSort = .newest
    var items: [Item] = []
    /// 分页加载更多状态（build130）：底部转圈/重试行
    /// 据此呈现；hasMorePages 为假时不再触发。
    var isLoadingMore = false
    var loadMoreFailed = false
    var hasMorePages = false
    /// 曲风分类的歌曲结果（歌单为空时出歌曲）。
    var tracks: [Track] = []
    var phase: Phase = .loading
    /// 每次新数据落地递增：视图据此做淡入过渡，保证刷新后
    /// 内容变化肉眼可见，而不是瞬间替换看不出动静。
    var contentGeneration = 0
    /// 下拉刷新进行中（新数据未落地）：旧内容原样保留
    /// （#123 不再整页灰化），转圈持续到 refresh() 真正
    /// await 到数据才停。
    var isRefreshing = false

    /// 每板块的轮换状态（按 cacheKey 分开记，切换分类后刷新
    /// 仍有效）：刷新时用它算下一批参数，成功后才提交，失败
    /// 不推进，下次刷新重试同一批。首屏 generation=0 保持原样。
    private struct RotationState {
        var generation = 0
        var highQualityBefore = 0
        var highQualityNextBefore = 0
        var topOffset = 0
        var topTotal: Int?
        var lxPage = 1
        /// 本轮换周期内已展示过的 id：刷新优先取没出现过的，
        /// 连刷多轮尽量不重叠；周期回绕后重置。
        var shownItemIDs: Set<String> = []
        var previousItemIDs: Set<String> = []
        var shownTrackIDs: Set<String> = []
        var previousTrackIDs: Set<String> = []
        /// 本次取数是否已回绕到新周期（池子/窗口到头）。
        var cycleReset = false
    }

    /// 分页游标（build130）：与轮换状态分开记——轮换管
    /// 刷新换批，分页管下滑续拉。按 cacheKey 存，
    /// 切分类回来时与缓存条目同深度恢复；首屏重拉
    /// （刷新/重验证落地）时由 fetch 结果重置。
    private struct PaginationState {
        var hasMore = false
        /// 网易云曲风/全部：下一页 offset 与首屏实际
        /// 生效的排序（new 回空兜底 hot 时续页同走
        /// hot，避免两页排序不一致）。
        var wyOffset = 0
        var wyOrder = "new"
        /// 网易云精品：下一页 lasttime 游标。
        var wyHQBefore = 0
        /// QQ：下一页页码（sin/cur_page 口径）。
        var qqPage = 1
        /// QQ 曲风走了关键词搜索回退路（无官方排序
        /// 参数）：展示序对已加载全集客户端排序，
        /// 分页游标仍按搜索基础序推进（build131
        /// 复核 P1-15）。
        var qqSearchFallback = false
    }

    @ObservationIgnored private var pagination = PaginationState()
    @ObservationIgnored private var paginationByKey: [String: PaginationState] = [:]
    @ObservationIgnored private var loadMoreTask: Task<Void, Never>?

    @ObservationIgnored private var rotationByKey: [String: RotationState] = [:]
    @ObservationIgnored private var cache: [String: [Item]] = [:]
    @ObservationIgnored private var trackCache: [String: [Track]] = [:]
    /// 缓存键上限（fix223 item X9）：键空间为
    /// 平台×分类×排序，会话内有界但长时浏览多
    /// 平台多分类仍可累积全量榜单数组；四表共用
    /// 同一键序，超限时整键淘汰最旧（当前键豁免）。
    @ObservationIgnored private var cacheKeyOrder: [String] = []
    private static let cacheKeyCapacity = 24

    private func noteCacheKey(_ key: String) {
        cacheKeyOrder.removeAll { $0 == key }
        cacheKeyOrder.append(key)
        while cacheKeyOrder.count > Self.cacheKeyCapacity {
            let evicted = cacheKeyOrder.removeFirst()
            if evicted == key { continue }
            cache[evicted] = nil
            trackCache[evicted] = nil
            paginationByKey[evicted] = nil
            rotationByKey[evicted] = nil
        }
    }
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var requestGeneration = 0
    /// 正在执行的 load 的 generation：.task 与 loadTask 两条入口
    /// 同代只放行一个，避免先完成者清掉加载态、后完成者覆盖，
    /// 造成「失败→成功」的闪烁。
    @ObservationIgnored private var inFlightGeneration: Int?
    /// 当前展示内容对应的 cacheKey（MeloX 的 loadedCategory）。
    @ObservationIgnored private var loadedKey: String?
    /// 当前展示内容的基础序（build131）：缓存与
    /// 分页游标都按基础序记，items 是基础序经
    /// displayItems 派生的展示序；客户端排序分区
    /// 切排序只重派生展示序、不动基础序与游标。
    @ObservationIgnored private var loadedBaseItems: [Item] = []
    @ObservationIgnored private var lastHomeKey: String?

    private func cacheKey(_ category: String) -> String {
        // build131：官方排序分区的缓存按排序分开记
        // （不同官方序/分页不串数据）；客户端排序
        // 分区恒用 "-" 段共享同一份基础序缓存，
        // 切排序不冲掉已加载分页深度。
        let sortSegment = usesClientSort(category) ? "-" : sort.rawValue
        return "\(platform.rawValue)|\(category)|\(sortSegment)"
    }

    /// 缓存基础序上屏（build131）：统一派生展示序
    /// 并恢复分页游标，切分类/切平台/切官方排序/
    /// load 缓存命中四处共用，避免各处派生口径漂移。
    private func presentCached(_ baseItems: [Item], category: String, key: String) {
        loadedBaseItems = baseItems
        let restoredPagination = paginationByKey[key] ?? PaginationState()
        items = displayItems(from: baseItems, category: category,
                             paginationOverride: restoredPagination)
        tracks = trackCache[key] ?? []
        pagination = restoredPagination
        publishPagination()
        loadedKey = key
        phase = .loaded
        contentGeneration += 1
    }

    /// 当前展示内容的分页状态同步到发布字段（视图
    /// 底部状态行只读这三个）。
    private func publishPagination() {
        hasMorePages = pagination.hasMore
    }

    /// 切分类/切排序/切平台时分页 UI 状态复位：游标
    /// 由缓存恢复或首屏结果重置，这里只清进行中与
    /// 失败标记并取消在途续拉。
    private func resetPaginationUI() {
        loadMoreTask?.cancel()
        loadMoreTask = nil
        isLoadingMore = false
        loadMoreFailed = false
    }

    /// 发现页跟随首页选的平台（与原精选页一致）：首页平台
    /// 变了才同步，不在每次出现时冲掉本页选的分类。
    func followHome(platform: LXCatalogPlatform, mode: String) {
        let key = "\(mode)-\(platform.rawValue)"
        guard key != lastHomeKey else { return }
        lastHomeKey = key
        // 分类名先归一再判平台变化（fix182 复核
        // 必挂 3）：冷启动平台与默认值相同也会
        // 早退，存量异平台分类名（如 QQ 粤语在
        // 网易云首屏）必须先映射/回退。
        category = Self.normalizedCategory(category, for: platform)
        guard platform != self.platform else {
            loadQQCategoriesIfNeeded()
            return
        }
        self.platform = platform
        loadQQCategoriesIfNeeded()
        requestGeneration += 1
        loadTask?.cancel()
        resetPaginationUI()
        if !platform.isPluginAvailable {
            enterPluginUnavailable()
            return
        }
        // 同步进入加载态（MeloX selectCategory 的做法）：先置
        // isLoading=false 再等 Task 置 true 会闪一帧「暂无歌单」。
        if let cached = cache[cacheKey(category)] {
            presentCached(cached, category: category, key: cacheKey(category))
            // 切平台后广场真重拉最新（#123）：先呈现该平台
            // 缓存（不闪旧平台数据），后台重验证拉官方最新
            // 第一页，落地后替换；失败保留缓存内容。
            let target = category
            loadTask = Task { await load(category: target, force: true) }
            return
        }
        items = []
        loadedBaseItems = []
        tracks = []
        pagination = PaginationState()
        publishPagination()
        loadedKey = nil
        phase = .loading
        loadTask = Task { await load(category: category) }
    }

    func select(_ newCategory: String) {
        guard newCategory != category else { return }
        category = newCategory
        // build130：记住上次分类，下次进发现页停在该
        // 分类（冷启动恢复见 init）。无插件时同样
        // 持久化，插件装回后停在所选分类。
        UserDefaults.standard.set(newCategory, forKey: Self.categoryStorageKey)
        if !platform.isPluginAvailable {
            requestGeneration += 1
            loadTask?.cancel()
            resetPaginationUI()
            enterPluginUnavailable()
            return
        }
        requestGeneration += 1
        loadTask?.cancel()
        resetPaginationUI()
        if let cached = cache[cacheKey(newCategory)] {
            presentCached(cached, category: newCategory, key: cacheKey(newCategory))
            // 切分类同口径后台重验证（#123）：缓存先上屏，
            // 官方最新第一页落地后替换，失败保留缓存。
            loadTask = Task { await load(category: newCategory, force: true) }
            return
        }
        items = []
        loadedBaseItems = []
        tracks = []
        pagination = PaginationState()
        publishPagination()
        loadedKey = nil
        phase = .loading
        loadTask = Task { await load(category: newCategory) }
    }

    /// 切排序（build130 偏好、build131 全分区）：
    /// 偏好全局记一份、重启保留，回顶部由视图
    /// onChange(sort) 触发（#130 口径不变）。
    /// 官方排序分区按新排序重拉第一页（缓存命中
    /// 先上屏再后台重验证，与切分类同口径）；
    /// 客户端排序分区只对已加载基础序重派生展示
    /// 序，不重拉、不冲分页游标与已加载深度；
    /// 加载中切排序不打断在途请求，落地时按新
    /// 排序派生。
    func selectSort(_ newSort: PlazaSort) {
        guard newSort != sort else { return }
        sort = newSort
        UserDefaults.standard.set(newSort.rawValue, forKey: Self.sortStorageKey)
        if !platform.isPluginAvailable {
            requestGeneration += 1
            loadTask?.cancel()
            resetPaginationUI()
            enterPluginUnavailable()
            return
        }
        if usesClientSort(category) {
            if loadedKey == cacheKey(category) {
                withAnimation(Theme.Animation.smooth) {
                    items = displayItems(from: loadedBaseItems, category: category)
                    contentGeneration += 1
                }
            }
            return
        }
        requestGeneration += 1
        loadTask?.cancel()
        resetPaginationUI()
        if let cached = cache[cacheKey(category)] {
            presentCached(cached, category: category, key: cacheKey(category))
            loadTask = Task { await load(category: category, force: true) }
            return
        }
        items = []
        loadedBaseItems = []
        tracks = []
        pagination = PaginationState()
        publishPagination()
        loadedKey = nil
        phase = .loading
        loadTask = Task { await load(category: category) }
    }

    func refresh() async {
        if !platform.isPluginAvailable {
            requestGeneration += 1
            loadTask?.cancel()
            resetPaginationUI()
            enterPluginUnavailable()
            return
        }
        cache[cacheKey(category)] = nil
        trackCache[cacheKey(category)] = nil
        paginationByKey[cacheKey(category)] = nil
        requestGeneration += 1
        loadTask?.cancel()
        resetPaginationUI()
        phase = .loading
        // rotating=true：绕开一切缓存、真发请求并轮换到下一批；
        // await 到新数据落地（或失败兜底）才返回，转圈因此
        // 持续到内容真正更新为止。
        await load(category: category, force: true, rotating: true)
    }

    /// 失败页的重试：真正重发请求（绕过缓存与已加载短路），
    /// 并按刷新轮换取新一批。
    func retry() {
        requestGeneration += 1
        loadTask?.cancel()
        resetPaginationUI()
        if !platform.isPluginAvailable {
            enterPluginUnavailable()
            return
        }
        phase = .loading
        loadTask = Task { await load(category: category, force: true, rotating: true) }
    }

    func load(category requested: String, force: Bool = false, rotating: Bool = false) async {
        // 可用性门（阶段4）：缓存短路之前判定——
        // 无插件不读缓存、不进三轮重试环。
        if !platform.isPluginAvailable {
            enterPluginUnavailable()
            return
        }
        // QQ 排序路线能力先行刷新（fix182）：缓存
        // 键的排序段按路线算，能力变化（插件
        // 启停/换插件）不沿用旧路线键。
        if platform == .tx {
            qqBrowseCapable = await LXCatalogService.qqBrowseCategoryCapable()
        }
        let key = cacheKey(requested)
        if !force {
            // 已在展示这一分类的结果时直接返回（MeloX 的
            // loadedCategory 短路），避免 .task 重入重复请求。
            if loadedKey == key, phase != .loading { return }
            if let cached = cache[key] {
                presentCached(cached, category: requested, key: key)
                return
            }
        }
        // 已取消的旧 Task 直接退出，不抢占 inFlightGeneration
        // （#123 复核修正：否则新 Task 被去重吞掉，广场停在
        // 缓存永不重验证）。代次在入口捕获，落地前再以
        // generation == requestGeneration 双守卫。
        if Task.isCancelled { return }
        let generation = requestGeneration
        guard inFlightGeneration != generation else { return }
        inFlightGeneration = generation
        defer {
            if inFlightGeneration == generation { inFlightGeneration = nil }
        }
        // 已有内容上屏时后台重验证不切加载态（#123）：内容
        // 保持原样，新数据落地再替换，不闪骨架/空态。
        if items.isEmpty, tracks.isEmpty {
            phase = .loading
        }
        if rotating { isRefreshing = true }
        defer { if rotating { isRefreshing = false } }

        // 服务端间歇回空包有两种形态：零字节空体（传输层抛
        // emptyResponse，eapi 无重试）与 code=200 但列表为空。
        // 两者都在这里统一重试，重试耗尽才落到空/失败状态。
        var lastError: Error?
        for attempt in 0..<3 {
            if attempt > 0 {
                do {
                    try await Task.sleep(nanoseconds: 600_000_000 * UInt64(attempt))
                } catch {
                    return
                }
                guard generation == requestGeneration, category == requested else { return }
            }
            do {
                let priorState = rotationByKey[key] ?? RotationState()
                let result = try await fetch(category: requested, rotating: rotating)
                guard generation == requestGeneration, category == requested else { return }
                if result.items.isEmpty, result.tracks.isEmpty, attempt < 2 {
                    continue
                }
                // 去重保 ForEach id 唯一，轮换批次重叠也不错乱。
                var newItems = Self.deduped(result.items)
                var newTracks = Self.dedupedTracks(result.tracks)
                let hadContent = !items.isEmpty || !tracks.isEmpty
                // 刷新取到空批（游标/offset 已到尾）：保留旧内容
                // 并提示，游标已回绕，下拉一次即回第一批。轮换
                // 状态提交回绕结果，已展示集合保持不变。
                if newItems.isEmpty, newTracks.isEmpty, rotating, hadContent {
                    if var nextRotation = result.nextRotation {
                        nextRotation.cycleReset = false
                        rotationByKey[key] = nextRotation
                    }
                    phase = .loaded
                    FeedbackCenter.shared.show("刷新未取到新内容，已保留当前内容", kind: .info)
                    return
                }
                // 尽量别和上一轮重复：没出现过的排前面（精选位
                // 先换新），重复的打散顺序排后面；整批都是重复
                // 时整批播种洗牌，绝不原样重现。仅网易云推荐
                // 歌单（个性化大池换批）走这套打散；其余分类
                // 已按官方最新排序拉取（#123），保持官方序、
                // 新的在上，不再洗牌。
                var cycleReset = result.nextRotation?.cycleReset ?? false
                if rotating, platform == .wy, requested == "推荐歌单" {
                    let seed = Self.rotationSeed(
                        key: key, generation: priorState.generation + 1)
                    let unseenItems = newItems.filter { !priorState.shownItemIDs.contains($0.id) }
                    let seenItems = newItems.filter { priorState.shownItemIDs.contains($0.id) }
                    if !unseenItems.isEmpty, !seenItems.isEmpty {
                        newItems = unseenItems + Self.seededShuffle(seenItems, seed: seed)
                    } else if unseenItems.isEmpty, newItems.count > 1 {
                        newItems = Self.seededShuffle(newItems, seed: seed)
                        cycleReset = true
                    }
                    let trackKey: (Track) -> String = { "\($0.source ?? "")-\($0.id)" }
                    let unseenTracks = newTracks.filter { !priorState.shownTrackIDs.contains(trackKey($0)) }
                    let seenTracks = newTracks.filter { priorState.shownTrackIDs.contains(trackKey($0)) }
                    if !unseenTracks.isEmpty, !seenTracks.isEmpty {
                        newTracks = unseenTracks + Self.seededShuffle(seenTracks, seed: seed &+ 7)
                    } else if unseenTracks.isEmpty, newTracks.count > 1 {
                        newTracks = Self.seededShuffle(newTracks, seed: seed &+ 7)
                        cycleReset = true
                    }
                }
                // 服务端短时间回同一批时兜底：仅网易云推荐歌单
                // 把首项轮到末尾，保证换批顺序肉眼可见地变化；
                // 最新优先分类保持官方序（相同即「已是最新」）。
                if rotating, platform == .wy, requested == "推荐歌单" {
                    // build131：同批判定比基础序（展示序
                    // 可能已被客户端排序重排）。
                    if newItems.count > 1, newItems.map(\.id) == loadedBaseItems.map(\.id) {
                        newItems.append(newItems.removeFirst())
                    }
                    if newTracks.count > 1, newTracks.map(\.id) == tracks.map(\.id) {
                        newTracks.append(newTracks.removeFirst())
                    }
                }
                // 轮换状态只在拿到结果后提交：失败不推进，下次
                // 刷新仍取同一批。已展示集合随新批更新，回绕
                // 时重置为当前批（上一批仍单独记着避开）。
                if var committed = result.nextRotation {
                    if requested != "排行榜" {
                        let itemIDs = Set(newItems.map(\.id))
                        let trackIDs = Set(newTracks.map { "\($0.source ?? "")-\($0.id)" })
                        if cycleReset {
                            committed.shownItemIDs = itemIDs
                            committed.shownTrackIDs = trackIDs
                        } else {
                            committed.shownItemIDs.formUnion(itemIDs)
                            committed.shownTrackIDs.formUnion(trackIDs)
                            if committed.shownItemIDs.count > 600 {
                                committed.shownItemIDs = committed.previousItemIDs.union(itemIDs)
                            }
                            if committed.shownTrackIDs.count > 600 {
                                committed.shownTrackIDs = committed.previousTrackIDs.union(trackIDs)
                            }
                        }
                        committed.previousItemIDs = itemIDs
                        committed.previousTrackIDs = trackIDs
                    }
                    committed.cycleReset = false
                    rotationByKey[key] = committed
                }
                // 后台重验证只取首屏：首屏与当前深分页
                // 基础序前缀一致时保留已加载的深页与
                // 游标，不塌回第一页（build130 复核
                // P2-5；build131 前缀判定改比基础序，
                // 客户端排序的展示序不参与判定）。
                let preservesDeepPages = !rotating
                    && newTracks.isEmpty && tracks.isEmpty
                    && loadedBaseItems.count > newItems.count
                    && Array(loadedBaseItems.prefix(newItems.count)).map(\.id)
                        == newItems.map(\.id)
                if preservesDeepPages {
                    cache[key] = loadedBaseItems
                    noteCacheKey(key)
                    paginationByKey[key] = pagination
                    items = displayItems(from: loadedBaseItems, category: requested)
                    loadedKey = key
                    phase = .loaded
                    return
                }
                // 空结果不进缓存：偶发空包不该在切回来时继续
                // 冒充「暂无歌单」，下次进入会重新请求。
                // 缓存存基础序（build131），展示序落地时派生。
                if !newItems.isEmpty || !newTracks.isEmpty {
                    cache[key] = newItems
                    noteCacheKey(key)
                    trackCache[key] = newTracks
                    paginationByKey[key] = result.pagination
                }
                let displayNewItems = displayItems(from: newItems, category: requested,
                                                   paginationOverride: result.pagination)
                let identical = displayNewItems.map(\.id) == items.map(\.id)
                    && newTracks.map(\.id) == tracks.map(\.id)
                if identical, !rotating {
                    // 后台重验证展示结果与当前一致：不递增
                    // contentGeneration，避免网格重建闪烁；
                    // 基础序同步为新取数（后续切排序派生
                    // 用新基础序），分页游标不动。
                    loadedBaseItems = newItems
                    loadedKey = key
                    phase = .loaded
                    return
                }
                // 数据替换带动画落地：卡片淡入/移位，刷新结果
                // 一眼可见；排行榜内容本就稳定时靠淡入+提示反馈。
                // 首屏落地同时重置分页游标（build130）。
                pagination = result.pagination
                publishPagination()
                loadMoreFailed = false
                withAnimation(Theme.Animation.smooth) {
                    loadedBaseItems = newItems
                    items = displayNewItems
                    tracks = newTracks
                    loadedKey = key
                    phase = .loaded
                    contentGeneration += 1
                }
                if rotating, requested == "排行榜" {
                    // 榜单本身稳定：以更新时间作为刷新反馈，
                    // 榜单歌曲在详情页实时取最新。
                    FeedbackCenter.shared.show("榜单已更新 · \(Formatters.clockTime(Date()))", kind: .success)
                } else if rotating, hadContent, identical {
                    FeedbackCenter.shared.show("已是最新内容", kind: .success)
                }
                return
            } catch {
                if error is CancellationError || (error as? URLError)?.code == .cancelled { return }
                guard generation == requestGeneration, category == requested else { return }
                // 插件中途停用/崩溃（阶段4）：不进
                // 重试环、不保留旧内容，落无插件空态。
                if let catalogError = error as? LXCatalogError,
                   catalogError == .platformUnavailable {
                    enterPluginUnavailable()
                    return
                }
                lastError = error
                // A 405 means the server asked for a pause: retrying
                // inside the window only extends it. Stop here and
                // let the failure state (or the kept content) stand;
                // the transport gate holds later requests back.
                if LXCatalogService.isRateLimited(error) { break }
            }
        }

        guard generation == requestGeneration, category == requested else { return }
        // 非抛错入口在无插件时回空（阶段4）：整轮
        // 空结果且平台已不可用时落空态，不报
        // 「暂无歌单」或保留旧内容。
        if !platform.isPluginAvailable {
            enterPluginUnavailable()
            return
        }
        // 已有内容时刷新失败不打断展示（与 MeloX 一致：phase
        // 虽失败但列表非空仍显示列表）；无内容才显示失败+重试。
        // 有旧内容时必须提示，不再静默装作「刷了但没变」。
        if items.isEmpty && tracks.isEmpty {
            phase = .failed(Self.failureMessage(for: lastError))
        } else {
            phase = .loaded
            if rotating {
                FeedbackCenter.shared.show("刷新失败，已保留当前内容", kind: .failure)
            }
        }
    }

    private static func deduped(_ items: [Item]) -> [Item] {
        var seen = Set<String>()
        return items.filter { seen.insert($0.id).inserted }
    }

    private static func dedupedTracks(_ tracks: [Track]) -> [Track] {
        var seen = Set<String>()
        return tracks.filter { seen.insert("\($0.source ?? "")-\($0.id)").inserted }
    }

    /// 按刷新代次播种的确定性洗牌：连刷两次子集/顺序必然
    /// 不同，同一代次内结果稳定，不靠随机碰运气。
    private static func seededShuffle<T>(_ array: [T], seed: UInt64) -> [T] {
        var result = array
        guard result.count > 1 else { return result }
        var state = seed &* 6364136223846793005 &+ 1442695040888963407
        func nextRandom() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return state >> 33
        }
        for index in stride(from: result.count - 1, through: 1, by: -1) {
            let other = Int(nextRandom() % UInt64(index + 1))
            result.swapAt(index, other)
        }
        return result
    }

    private static func rotationSeed(key: String, generation: Int) -> UInt64 {
        var hash: UInt64 = 1469598103934665603
        for byte in key.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        return hash &+ UInt64(bitPattern: Int64(generation)) &* 2654435761
    }

    /// 失败文案用用户语言（fix182）：只说发生了
    /// 什么、怎么办，不暴露插件方法名、错误码
    /// 与服务端原文（细节进诊断日志）。限流单
    /// 独保留「操作频繁」口径。
    private static func failureMessage(for error: Error?) -> String {
        guard let error else { return "歌单广场暂时加载失败，请稍后重试" }
        if let catalogError = error as? LXCatalogError {
            if catalogError == .platformUnavailable {
                return "该平台插件未启用"
            }
            if catalogError == .rateLimited {
                return "加载失败（操作频繁），请稍后再试"
            }
            return "歌单广场暂时加载失败，请稍后重试"
        }
        if let pluginError = error as? PluginError, pluginError.code == "405" {
            return "加载失败（操作频繁），请稍后再试"
        }
        if error is URLError {
            return "网络连接失败，请检查网络后重试"
        }
        return "歌单广场暂时加载失败，请稍后重试"
    }

    private func fetch(category: String, rotating: Bool) async throws
        -> (items: [Item], tracks: [Track], nextRotation: RotationState?, pagination: PaginationState) {
        let state = rotationByKey[cacheKey(category)] ?? RotationState()
        if platform == .wy {
            return try await fetchNetease(category: category, rotating: rotating, state: state)
        }
        switch category {
        case "推荐歌单":
            return try await fetchRecommended(rotating: rotating, state: state)
        case "排行榜":
            return try await fetchToplists(rotating: rotating, state: state)
        case "精品歌单":
            return try await fetchFeatured(rotating: rotating, state: state)
        case "全部":
            return try await fetchGenre(keyword: "热门", rotating: rotating, state: state)
        default:
            return try await fetchGenre(keyword: category, rotating: rotating, state: state)
        }
    }

    /// 网易云分类与 MeloX `playlists(category:limit:)` 逐项一致
    /// （Explore 固定 limit 50）：推荐走 personalized、排行榜走
    /// toplist、精品走 highquality/list、其余（含「全部」）走
    /// playlist/list 的 cat + order=new（#123 最新优先）。错误
    /// 直接上抛，不再用 try? 吞成空数组冒充「没有内容」。
    ///
    /// 刷新口径（#123）：精品游标归零取最新一批、分类重拉
    /// order=new 第一页，新的在上；推荐取 limit 100 大池子按
    /// 代次播种洗牌抽 50（个性化推荐无最新排序参数，保持
    /// 换批）；排行榜保持原样。
    private func fetchNetease(category: String, rotating: Bool, state: RotationState) async throws
        -> (items: [Item], tracks: [Track], nextRotation: RotationState?, pagination: PaginationState) {
        let effectiveGeneration = rotating ? state.generation + 1 : state.generation
        var next = state
        next.generation = effectiveGeneration
        // 个性化推荐与榜单无分页概念（build130）：
        // personalized 无 offset、toplist 是固定列表，
        // 分页恒耗尽；精品走 lasttime 游标、曲风走
        // offset，见各分支。
        var page = PaginationState()
        switch category {
        case "推荐歌单":
            if effectiveGeneration == 0 {
                let playlists = try await LXCatalogService.personalizedPlaylists(
                    platform: .wy, limit: 50, bypassCache: rotating)
                LXCatalogService.logSection(.wy, page: "发现", section: "推荐歌单",
                    endpoint: "/api/personalized/playlist", count: playlists.count)
                return (playlists.map { Item.playlist(Self.summary(from: $0)) }, [], next, page)
            }
            let pool = try await LXCatalogService.personalizedPlaylists(
                platform: .wy, limit: 100, bypassCache: true)
            // 大池子抽样排除已展示：没出现过的优先，其次是
            // 出现过但不在紧邻上一轮的，最后才轮到上一轮的；
            // 各档内按代次播种洗牌，连刷三轮尽量两两不重叠，
            // 池子不够回绕时也避开紧邻上一轮整批重现。
            let poolItems = Self.deduped(pool.map { Item.playlist(Self.summary(from: $0)) })
            let seed = Self.rotationSeed(key: cacheKey(category), generation: effectiveGeneration)
            let unseen = poolItems.filter { !state.shownItemIDs.contains($0.id) }
            let seenNotPrevious = poolItems.filter {
                state.shownItemIDs.contains($0.id) && !state.previousItemIDs.contains($0.id)
            }
            let previous = poolItems.filter { state.previousItemIDs.contains($0.id) }
            var picked: [Item] = []
            picked += Self.seededShuffle(unseen, seed: seed)
            if picked.count < 50 {
                picked += Self.seededShuffle(seenNotPrevious, seed: seed &+ 1)
            }
            if picked.count < 50 {
                picked += Self.seededShuffle(previous, seed: seed &+ 2)
            }
            next.cycleReset = unseen.count < 50
            LXCatalogService.logSection(.wy, page: "发现", section: "推荐歌单",
                endpoint: "/api/personalized/playlist(limit=100池轮换)", count: min(picked.count, 50))
            return (Array(picked.prefix(50)), [], next, page)
        case "排行榜":
            let toplists = try await LXCatalogService.toplists(platform: .wy, bypassCache: rotating)
            LXCatalogService.logSection(.wy, page: "发现", section: "排行榜",
                endpoint: "/api/toplist", count: toplists.count)
            return (toplists.map(Item.toplist), [], next, page)
        case "精品歌单":
            // 精品官方按更新时间倒序：刷新回到第一批（游标
            // 归零）取最新更新的精品，新的在上（#123）；非刷新
            // 重载用当前展示批的游标，保持内容稳定。
            let before = rotating ? 0 : state.highQualityBefore
            let response = try await LXCatalogService.highQualityPlaylists(
                platform: .wy, category: "全部", limit: 50, before: before, bypassCache: rotating)
            next.highQualityBefore = before
            next.cycleReset = false
            if response.more == true, let lasttime = response.lasttime, lasttime > 0 {
                next.highQualityNextBefore = lasttime
                // build130 分页：精品续页走同一 lasttime
                // 游标（接口既有能力），more 为假即耗尽。
                page.hasMore = true
                page.wyHQBefore = lasttime
            } else {
                next.highQualityNextBefore = 0
            }
            LXCatalogService.logSection(.wy, page: "发现", section: "精品歌单",
                endpoint: "/api/playlist/highquality/list(lasttime=\(before))",
                count: response.playlists.count)
            return (response.playlists.map { Item.playlist(Self.summary(from: $0)) }, [], next, page)
        default:
            // 分类广场排序（build130）：默认最新
            // （order=new，#123 定版）；用户切最热走
            // order=hot。刷新真重拉第一页。
            let requestedOrder = sort == .hottest ? "hot" : "new"
            var response = try await LXCatalogService.topPlaylists(
                platform: .wy, category: category, order: requestedOrder, limit: 50, offset: 0,
                bypassCache: rotating)
            var effectiveOrder = requestedOrder
            if response.playlists.isEmpty, requestedOrder == "new" {
                // 最新路线偶发回空时回退最热保数据（#125）：
                // 广场不能因排序参数问题整页空白；回退只在本
                // 次取数生效，下次刷新仍先试最新。续页与
                // 首屏同走实际生效排序（见分页游标）。
                response = try await LXCatalogService.topPlaylists(
                    platform: .wy, category: category, order: "hot", limit: 50, offset: 0,
                    bypassCache: rotating)
                effectiveOrder = "hot"
            }
            next.topOffset = 0
            next.topTotal = response.total ?? state.topTotal
            next.cycleReset = false
            // build130 分页：offset 按实际返回条数推进
            // （索引口径），more 标志优先判耗尽，取不到
            // 时以满页（50）推断还有下一页。
            page.wyOffset = response.playlists.count
            page.wyOrder = effectiveOrder
            page.hasMore = response.more ?? (response.playlists.count >= 50)
            LXCatalogService.logSection(.wy, page: "发现", section: "分类歌单·\(category)",
                endpoint: "/api/playlist/list(cat=\(category),order=\(effectiveOrder),offset=0)",
                count: response.playlists.count)
            return (response.playlists.map { Item.playlist(Self.summary(from: $0)) }, [], next, page)
        }
    }

    private static func summary(from playlist: PlaylistSummary) -> LXPlaylistSummary {
        LXPlaylistSummary(id: String(playlist.id), name: playlist.name, coverURL: playlist.coverURL,
                          playCount: playlist.playCount, trackCount: playlist.trackCount,
                          description: playlist.copywriter, author: playlist.creator?.nickname,
                          source: .wy, sortTime: playlist.updateTime)
    }

    private func fetchRecommended(rotating: Bool, state: RotationState) async throws
        -> (items: [Item], tracks: [Track], nextRotation: RotationState?, pagination: PaginationState) {
        // 空结果的重试统一在 load() 里做，这里只取一次。
        // 刷新时把轮换代次传给目录层：官方广场分页/官方日推
        // 窗口都按代次推进，连刷不重复同一批。
        var next = state
        next.generation = rotating ? state.generation + 1 : state.generation
        // 广场推荐走官方排序（#123 最新优先、
        // build131 全分区排序）：QQ 最新 order=2、
        // 最热 order=5。换一批按广场分页推进到
        // 下一窗（fix182），到尾回绕第一页；直走
        // 广场歌单接口（recommendedContent 的
        // 歌曲拼装在广场不消费，不再白拉详情）。
        var batchPage = rotating ? state.lxPage + 1 : 1
        var playlists = try await LXCatalogService.recommendedSonglists(
            platform: platform, limit: 30, page: batchPage,
            preferNewest: sort == .newest)
        if playlists.isEmpty, batchPage > 1 {
            playlists = try await LXCatalogService.recommendedSonglists(
                platform: platform, limit: 30, page: 1,
                preferNewest: sort == .newest)
            batchPage = 1
            next.cycleReset = true
        }
        next.lxPage = batchPage
        LXCatalogService.logSection(platform, page: "发现", section: "推荐歌单",
            endpoint: platform == .qs ? "插件 recommendations@1/getRecommendedCollections(page=\(batchPage))" : "playlist.PlayListPlazaServer/get_playlist_by_tag(order=\(sort == .newest ? 2 : 5),page=\(batchPage))",
            count: playlists.count)
        // build130 分页：QQ 推荐续页走广场同接口
        // page 推进（recommendedSonglists 既有分页
        // 参数）；满页才推断还有下一页。
        var page = PaginationState()
        page.qqPage = batchPage + 1
        page.hasMore = playlists.count >= 30
        return (playlists.map(Item.playlist), [], next, page)
    }

    private func fetchToplists(rotating: Bool, state: RotationState) async throws
        -> (items: [Item], tracks: [Track], nextRotation: RotationState?, pagination: PaginationState) {
        // 刷新时绕过榜单列表缓存真发请求；榜单列表本身更新
        // 慢，内容不变属官方行为（榜单歌曲在详情页实时拉）。
        // 榜单是固定列表，无分页（build130）。
        let charts = await LXCatalogService.officialToplists(platform: platform, fresh: rotating)
        var next = state
        next.generation = rotating ? state.generation + 1 : state.generation
        return (charts.map(Item.playlist), [], next, PaginationState())
    }

    private func fetchFeatured(rotating: Bool, state: RotationState) async throws
        -> (items: [Item], tracks: [Track], nextRotation: RotationState?, pagination: PaginationState) {
        // QQ 精品走官方「精品」分类（fix182，
        // get_all_categories 主题组精品 id）：
        // 分类内容无官方排序参数，展示序走客户
        // 端排序（最热播放量、最新更新时间）；
        // 换一批按分类分页推进、到尾回绕。
        var batchPage = rotating ? state.lxPage + 1 : 1
        var routed = try await LXCatalogService.tagSonglistsWithRoute(
            platform: platform, category: "精品歌单", page: batchPage, limit: 30,
            preferNewest: sort == .newest)
        var next = state
        next.generation = rotating ? state.generation + 1 : state.generation
        if routed.playlists.isEmpty, batchPage > 1 {
            routed = try await LXCatalogService.tagSonglistsWithRoute(
                platform: platform, category: "精品歌单", page: 1, limit: 30,
                preferNewest: sort == .newest)
            batchPage = 1
            next.cycleReset = true
        }
        next.lxPage = batchPage
        LXCatalogService.logSection(platform, page: "发现", section: "精品歌单",
            endpoint: platform == .qs ? "插件 coda.browse@1/getCategoryPlaylists(精品歌单,page=\(batchPage))" : "QQ 官方精品分类(page=\(batchPage))",
            count: routed.playlists.count)
        // build130 分页：QQ 精品续页走同分类
        // page 推进。
        var page = PaginationState()
        page.qqPage = batchPage + 1
        page.hasMore = routed.playlists.count >= 30
        page.qqSearchFallback = routed.searchFallback
        return (routed.playlists.map(Item.playlist), [], next, page)
    }

    private func fetchGenre(keyword: String, rotating: Bool, state: RotationState) async throws
        -> (items: [Item], tracks: [Track], nextRotation: RotationState?, pagination: PaginationState) {
        var next = state
        next.generation = rotating ? state.generation + 1 : state.generation
        // 曲风分类排序（build130）：默认最新（QQ 广场
        // order=2，#123 定版），用户切最热走 order=5；
        // tagSonglists 的 preferNewest 即该开关（标签
        // 缺失退回官方搜索时搜索无排序概念、保持
        // 搜索序）。首屏合并前两页（官方序不变），
        // 刷新真重拉第一页。
        let preferNewest = sort == .newest
        var page = PaginationState()
        if !rotating, state.generation == 0 {
            var merged: [LXPlaylistSummary] = []
            var seen = Set<String>()
            var lastBatchFull = false
            for pageIndex in 1...2 {
                let routed = try await LXCatalogService.tagSonglistsWithRoute(
                    platform: platform, category: keyword, page: pageIndex, limit: 30,
                    preferNewest: preferNewest)
                if routed.searchFallback { page.qqSearchFallback = true }
                let batch = routed.playlists
                for playlist in batch where seen.insert("\(playlist.source.rawValue)|\(playlist.id)").inserted {
                    merged.append(playlist)
                }
                lastBatchFull = batch.count >= 30
                if batch.count < 30 { break }
            }
            // 首屏已合并两页：续页从第 3 页起，第二页
            // 不满即已耗尽；换一批自第 3 页起推进
            // （fix182，不与首屏合并批重叠）。
            page.qqPage = 3
            page.hasMore = lastBatchFull
            next.lxPage = 2
            LXCatalogService.logSection(platform, page: "发现", section: "分类歌单·\(keyword)",
                endpoint: "QQ 分类歌单（标签广场优先，实际路线见目录层日志）",
                count: merged.count)
            return (merged.map(Item.playlist), [], next, page)
        }
        // 换一批按分类分页推进到下一窗（fix182），
        // 到尾回绕第一页。
        var batchPage = rotating ? state.lxPage + 1 : 1
        var routed = try await LXCatalogService.tagSonglistsWithRoute(
            platform: platform, category: keyword, page: batchPage, limit: 30,
            preferNewest: preferNewest)
        if routed.playlists.isEmpty, batchPage > 1 {
            routed = try await LXCatalogService.tagSonglistsWithRoute(
                platform: platform, category: keyword, page: 1, limit: 30,
                preferNewest: preferNewest)
            batchPage = 1
            next.cycleReset = true
        }
        page.qqSearchFallback = routed.searchFallback
        let batch = routed.playlists
        next.lxPage = batchPage
        page.qqPage = batchPage + 1
        page.hasMore = batch.count >= 30
        LXCatalogService.logSection(platform, page: "发现", section: "分类歌单·\(keyword)",
            endpoint: "QQ 分类歌单（标签广场优先，实际路线见目录层日志）",
            count: batch.count)
        return (batch.map(Item.playlist), [], next, page)
    }

    // MARK: - 分页加载更多（build130）

    /// 下滑到底部续拉下一页：新页去重追加到基础
    /// 序、展示序对已加载全集重派生（build131
    /// 客户端排序口径：排序作用于已加载全集，分页
    /// 游标按官方基础序推进、不因排序重置），不动
    /// contentGeneration（网格不重建）；失败停加
    /// 并置 loadMoreFailed，底部行给重试入口。
    /// 歌曲结果形态（tracks 非空）无分页概念，
    /// 不触发。
    func loadMore() {
        guard phase == .loaded, !isLoadingMore, pagination.hasMore,
              tracks.isEmpty, loadedKey == cacheKey(category) else { return }
        isLoadingMore = true
        loadMoreFailed = false
        let generation = requestGeneration
        let targetCategory = category
        let key = cacheKey(category)
        loadMoreTask = Task {
            do {
                let batch = try await fetchNextPage(category: targetCategory)
                guard generation == requestGeneration, category == targetCategory,
                      loadedKey == key else {
                    isLoadingMore = false
                    return
                }
                pagination = batch.pagination
                publishPagination()
                let mergedBase = Self.deduped(loadedBaseItems + batch.items)
                loadedBaseItems = mergedBase
                items = displayItems(from: mergedBase, category: targetCategory)
                cache[key] = mergedBase
                noteCacheKey(key)
                paginationByKey[key] = pagination
                isLoadingMore = false
                LXCatalogService.logSection(platform, page: "发现",
                    section: "分类歌单·\(targetCategory)·续页",
                    endpoint: "分页续拉", count: batch.items.count)
            } catch {
                if error is CancellationError || (error as? URLError)?.code == .cancelled {
                    isLoadingMore = false
                    return
                }
                guard generation == requestGeneration, category == targetCategory else {
                    isLoadingMore = false
                    return
                }
                // 失败停加：已加载内容原样保留，底部
                // 重试行可再触发同一页（游标未推进）。
                isLoadingMore = false
                loadMoreFailed = true
            }
        }
    }

    /// 按当前游标取下一页。只调用接口既有分页参数
    /// （网易云 offset/lasttime、QQ page），不改
    /// 接口层结构与解析。
    private func fetchNextPage(category: String) async throws
        -> (items: [Item], pagination: PaginationState) {
        var next = pagination
        if platform == .wy {
            switch category {
            case "精品歌单":
                let response = try await LXCatalogService.highQualityPlaylists(
                    platform: .wy, category: "全部", limit: 50, before: pagination.wyHQBefore,
                    bypassCache: true)
                if response.more == true, let lasttime = response.lasttime,
                   lasttime > 0, lasttime != pagination.wyHQBefore {
                    next.wyHQBefore = lasttime
                    next.hasMore = true
                } else {
                    next.hasMore = false
                }
                return (response.playlists.map { Item.playlist(Self.summary(from: $0)) }, next)
            case "推荐歌单", "排行榜":
                next.hasMore = false
                return ([], next)
            default:
                let response = try await LXCatalogService.topPlaylists(
                    platform: .wy, category: category, order: pagination.wyOrder, limit: 50,
                    offset: pagination.wyOffset, bypassCache: true)
                next.wyOffset = pagination.wyOffset + response.playlists.count
                next.hasMore = !response.playlists.isEmpty
                    && (response.more ?? (response.playlists.count >= 50))
                return (response.playlists.map { Item.playlist(Self.summary(from: $0)) }, next)
            }
        }
        switch category {
        case "推荐歌单":
            let batch = try await LXCatalogService.recommendedSonglists(
                platform: platform, limit: 30, page: pagination.qqPage,
                preferNewest: sort == .newest)
            next.qqPage = pagination.qqPage + 1
            next.hasMore = batch.count >= 30
            return (batch.map(Item.playlist), next)
        case "精品歌单":
            let routed = try await LXCatalogService.tagSonglistsWithRoute(
                platform: platform, category: "精品歌单",
                page: pagination.qqPage, limit: 30,
                preferNewest: sort == .newest)
            next.qqSearchFallback = pagination.qqSearchFallback || routed.searchFallback
            next.qqPage = pagination.qqPage + 1
            next.hasMore = routed.playlists.count >= 30
            return (routed.playlists.map(Item.playlist), next)
        case "排行榜":
            next.hasMore = false
            return ([], next)
        default:
            let keyword = category == "全部" ? "热门" : category
            let routed = try await LXCatalogService.tagSonglistsWithRoute(
                platform: platform, category: keyword, page: pagination.qqPage,
                limit: 30, preferNewest: sort == .newest)
            next.qqSearchFallback = pagination.qqSearchFallback || routed.searchFallback
            next.qqPage = pagination.qqPage + 1
            next.hasMore = routed.playlists.count >= 30
            return (routed.playlists.map(Item.playlist), next)
        }
    }
}

/// 广场分类玻璃横条（build130）：与资料库分段横条
/// 同款液态玻璃（compatGlass + 选中滑块滑动），一级
/// 只露常用分类、其余收进「更多」菜单；右侧排序
/// 菜单（最新/最热，官方接口真实档位）仅在可排序
/// 分类出现。内嵌与吸顶浮动两处共用本视图，状态
/// 全在模型里、两处同步。
struct PlazaCategoryBar: View {
    var model: DiscoverViewModel
    @Namespace private var thumbNamespace

    private var selectedInMore: Bool {
        model.plazaMoreCategories.contains(model.category)
    }

    var body: some View {
        HStack(spacing: Theme.Spacing.lg) {
            segmentedBar
            // build131：全部分区都显示排序切换（官方
            // 参数分区走官方序、无参数分区走客户端
            // 排序，见 DiscoverViewModel 口径）。
            sortMenu
        }
    }

    private var segmentedBar: some View {
        HStack(spacing: Theme.Spacing.micro) {
            ForEach(model.plazaPrimaryCategories, id: \.self) { category in
                segmentButton(
                    label: DiscoverViewModel.shortLabel(for: category),
                    selected: model.category == category
                ) {
                    Haptics.tap()
                    withAnimation(Theme.Animation.springStandard) {
                        model.select(category)
                    }
                }
                .accessibilityLabel(Text(verbatim: category))
                .accessibilityAddTraits(model.category == category ? [.isButton, .isSelected] : [.isButton])
            }
            moreSegment
        }
        .padding(Theme.Spacing.xs)
        .compatGlass(in: Capsule())
    }

    private func segmentButton(label: String, selected: Bool,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(AppFont.font(size: 13, weight: selected ? .semibold : .medium))
                .foregroundStyle(selected ? Color.primary : Color.secondary)
                .frame(maxWidth: .infinity)
                .frame(height: 32)
                .background {
                    if selected {
                        Capsule()
                            .fill(Theme.Glass.staticMaterial)
                            .shadow(color: .black.opacity(0.12), radius: 3, y: 1)
                            .matchedGeometryEffect(id: "plazaThumb", in: thumbNamespace)
                    }
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func moreMenuItems(_ names: [String]) -> some View {
        ForEach(names, id: \.self) { category in
            Button {
                Haptics.tap()
                withAnimation(Theme.Animation.springStandard) {
                    model.select(category)
                }
            } label: {
                // build131：更多菜单不带对号（旧版
                // Label 图标对每项都渲染、透明度
                // 切换在菜单里不生效、每项都带红
                // 对号）；选中态由分类条滑块表达，
                // 菜单内当前项只加粗区分。
                Text(category)
                    .fontWeight(model.category == category ? .semibold : .regular)
            }
        }
    }

    /// 「更多」段：点按展开其余分类菜单；当前分类在
    /// 更多内时段面显示该分类名并带滑块，选定后
    /// 菜单收起、段面保留分类名（横条不跳变）。
    private var moreSegment: some View {
        Menu {
            // QQ 按官方分类组展开全分类（fix182）；
            // 网易云单组静态表（组名为空不加头）。
            ForEach(Array(model.plazaMoreGroups.enumerated()), id: \.offset) { _, group in
                if let title = group.title {
                    Section(title) {
                        moreMenuItems(group.names)
                    }
                } else {
                    moreMenuItems(group.names)
                }
            }
        } label: {
            HStack(spacing: Theme.Spacing.xs) {
                Text(selectedInMore ? model.category : "更多")
                    .font(AppFont.font(size: 13, weight: selectedInMore ? .semibold : .medium))
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
            }
            .foregroundStyle(selectedInMore ? Color.primary : Color.secondary)
            .frame(maxWidth: .infinity)
            .frame(height: 32)
            .background {
                if selectedInMore {
                    Capsule()
                        .fill(Theme.Glass.staticMaterial)
                        .shadow(color: .black.opacity(0.12), radius: 3, y: 1)
                        .matchedGeometryEffect(id: "plazaThumb", in: thumbNamespace)
                }
            }
            .contentShape(Capsule())
        }
        .accessibilityLabel(selectedInMore ? "更多分类，当前\(model.category)" : "更多分类")
        .accessibilityAddTraits(selectedInMore ? [.isButton, .isSelected] : [.isButton])
    }

    /// 排序菜单：最新/最热两档全部分区显示
    /// （build131）；收藏最多两平台均无参数，
    /// 不显示。对号只给当前生效排序（build131：
    /// 旧版 Label 图标对每项都渲染、透明度切换
    /// 在菜单里不生效，两项都带对号；改条件渲染
    /// 后对号随切换移动）。
    private var sortMenu: some View {
        Menu {
            ForEach(DiscoverViewModel.PlazaSort.allCases, id: \.self) { option in
                Button {
                    Haptics.tap()
                    withAnimation(Theme.Animation.springStandard) {
                        model.selectSort(option)
                    }
                } label: {
                    if model.sort == option {
                        Label(option.displayName, systemImage: "checkmark")
                    } else {
                        Text(option.displayName)
                    }
                }
            }
        } label: {
            HStack(spacing: Theme.Spacing.xs) {
                Text(model.sort.displayName)
                    .font(AppFont.font(size: 13, weight: .semibold))
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9, weight: .semibold))
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, Theme.Spacing.xl)
            .frame(height: 38)
            .compatGlass(in: Capsule())
            .contentShape(Capsule())
        }
        .accessibilityLabel("排序，当前\(model.sort.displayName)")
    }
}

/// 内嵌分类条在页面坐标系中的位置上报（吸顶判定
/// 用）：只报 minY 变化，浮动条子树单独重算，
/// 页面 body 不随滚动帧重跑（#120 口径，与
/// TabRootHeader 同模式）。
private struct PlazaBarFrameKey: PreferenceKey {
    static let defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        value = nextValue()
    }
}

/// 广场分类条吸顶（build130，悬浮玻璃条路线）：
/// 内嵌条滚到折叠标题栏下沿时，同款玻璃条在栏
/// 下方浮现钉住；滚回广场上方（内嵌条重新露出）
/// 时浮动条消失。不用系统吸顶 Section，避免与
/// 自绘折叠标题栏叠放打架；钉住位置按
/// TabRootHeader 同款 statusTop/phantom 推导，
/// 顶栏几何不动。
struct PlazaStickyBarModifier: ViewModifier {
    var model: DiscoverViewModel
    @State private var inlineBarFrame: CGRect = .zero
    @Environment(\.detailTopBarInset) private var statusBarInset

    /// 折叠标题栏行高（与 TabRootHeader.barHeight
    /// 同值）：浮动条钉在其下沿 +8。
    private let collapsedBarHeight: CGFloat = 44
    private let pinGap: CGFloat = 8

    init(model: DiscoverViewModel) {
        self.model = model
    }

    func body(content: Content) -> some View {
        GeometryReader { proxy in
            let statusTop = statusBarInset ?? proxy.safeAreaInsets.top
            let phantom = max(0, proxy.safeAreaInsets.top - statusTop)
            let pinTop = collapsedBarHeight - phantom + pinGap
            let pinned = inlineBarFrame != .zero && inlineBarFrame.minY < pinTop
            ZStack(alignment: .top) {
                content
                PlazaCategoryBar(model: model)
                    .padding(.horizontal, Theme.Layout.contentInset)
                    .offset(y: pinTop + (pinned ? 0 : -10))
                    .opacity(pinned ? 1 : 0)
                    .allowsHitTesting(pinned)
                    .accessibilityHidden(!pinned)
                    .gatedAnimation(Theme.Animation.standard, value: pinned)
            }
            .coordinateSpace(name: "discoverRoot")
            .onPreferenceChange(PlazaBarFrameKey.self) { frame in
                if abs(frame.minY - inlineBarFrame.minY) > 0.5
                    || (frame == .zero) != (inlineBarFrame == .zero) {
                    inlineBarFrame = frame
                }
            }
        }
    }
}

@MainActor
private final class DiscoverColdStartTopGate {
    static let shared = DiscoverColdStartTopGate()
    var didScrollToTop = false
}

struct DiscoverView: View {
    @State private var model = DiscoverViewModel.shared
    @State private var wyHome = HomeViewModel.shared
    @State private var txHome = HomeViewModel.txShared
    @State private var qsHome = HomeViewModel.qsShared
    /// 订阅插件 bootstrap 翻转（与推荐页同口径）：task id
    /// 里的 isBootstrapped 读数靠此订阅在落定时重算，
    /// 冷启动落定后自动重跑加载、不等其他失效顺带。
    @ObservedObject private var pluginManager = PluginManager.shared
    @Environment(AccountStore.self) private var account
    private var qqMusic: QQMusicSessionStore { QQMusicSessionStore.shared }
    @State private var plazaPlatformInitialized = false
    /// 播放状态直读 @Observable 的 PlayerService（#139 批 4，
    /// 计算属性 player 见下）；按读追踪，未读属性变化不陪跑。
    private var favorites = FavoritesStore.shared
    private var cloudFavorites = CloudFavoriteStore.shared
    private var pendingSync = PendingFavoriteSyncStore.shared
    /// 「减少建议」标记后发现页各区即时过滤（与推荐页同口径）。
    private var notInterested = NotInterestedStore.shared

    /// 榜单派生缓存（审计 #4 口径）：数据变化时重算，
    /// body 不现算筛选。
    @State private var netEaseCharts: [ToplistItem] = []
    @State private var lxCharts: [LXPlaylistSummary] = []
    @State private var qsCharts: [LXPlaylistSummary] = []
    /// 官方榜全量歌曲缓存（点行播放时拉一次，之后直接用）。
    @State private var chartFullTracks: [Int: [Track]] = [:]
    @State private var lxChartFullTracks: [String: [Track]] = [:]
    /// 广场歌曲行的收藏快照（审计 #3）：行构造 O(1) 查找。
    @State private var localFavoriteKeys: Set<String> = []
    @State private var cloudFavoriteKeys: Set<String> = []
    /// 首帧轻量化（#123）：首次切到发现页时先渲染等高
    /// 占位，下一帧再挂载重板块（榜单卡/广场网格），
    /// 切 tab 不再等整页层级构建完才换页、两页不叠影。
    @State private var sectionsMounted = false
    /// 排行榜板块实际内容宽度（onGeometryChange 量取）：
    /// 榜单卡不再包在定高 GeometryReader 里，用它算列宽。
    @State private var chartRailWidth: CGFloat = 0
    /// 广场回顶触发（build130）：「换一批」点按时递增，
    /// ScrollViewReader 子树据此滚回广场顶部（切分类/
    /// 切排序由模型状态变化直接触发）。
    @State private var plazaScrollTick = 0

    private static let plazaTopAnchor = "discover-plaza-top"
    private static let pageTopAnchor = "discover-page-top"
    /// 动态加载代次：后完成的旧轮次不得覆盖新轮次结果。
    @State private var dynamicsGeneration = 0

    private var player: PlayerService { PlayerService.shared }

    private var visiblePlatforms: [LXCatalogPlatform] {
        var platforms: [LXCatalogPlatform] = []
        if account.isLoggedIn { platforms.append(.wy) }
        if qqMusic.isLoggedIn { platforms.append(.tx) }
        if OfficialCollectionsService.isLoggedIn(.qs) { platforms.append(.qs) }
        if platforms.isEmpty { platforms.append(.wy) }
        return platforms
    }

    private var showsNetEase: Bool { visiblePlatforms.contains(.wy) }
    private var showsQQ: Bool { visiblePlatforms.contains(.tx) }
    private var showsQishui: Bool { visiblePlatforms.contains(.qs) }

    // 分区级占位判据：各板块只等已登录平台里自己分区的 pending。
    private var chartsPending: Bool {
        !sectionsMounted
            || (showsNetEase && (wyHome.isPending(.toplists) || wyHome.isPending(.chartPreviews)))
            || (showsQQ && (txHome.isPending(.toplists) || txHome.isPending(.chartPreviews)))
            || (showsQishui && (qsHome.isPending(.toplists) || qsHome.isPending(.chartPreviews)))
    }

    private var newReleasesPending: Bool {
        !sectionsMounted
            || (showsNetEase && wyHome.isPending(.albums))
            || (showsQQ && txHome.isPending(.chartPreviews))
    }

    private var hotArtistsPending: Bool {
        !sectionsMounted
            || (showsNetEase && wyHome.isPending(.artists))
            || (showsQQ && txHome.isPending(.artists))
    }

    /// 与真实板块等高的占位（#123）：标题用真实文案，内容区
    /// 骨架高度与真实板块一致，数据落地原地替换不跳动。
    private func shelfPlaceholder(title: LocalizedStringKey, contentHeight: CGFloat) -> some View {
        SkeletonTimelineScope {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            HomeSectionHeader(title: title, platforms: visiblePlatforms)
            SkeletonView(cornerRadius: Theme.Radius.standard)
                .frame(height: contentHeight - 8)
                .padding(.horizontal, Theme.Layout.contentInset)
                .padding(.vertical, Theme.Spacing.xs)
        }
        }
    }

    private var chartsPlaceholder: some View {
        SkeletonTimelineScope {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            HomeSectionHeader(title: "排行榜", platforms: visiblePlatforms)
            SkeletonView(cornerRadius: Theme.Radius.standard)
                .frame(height: Self.chartRailEstimatedHeight - Theme.Spacing.xs * 2)
                .padding(.horizontal, Theme.Layout.contentInset)
                .padding(.vertical, Theme.Spacing.xs)
        }
        }
    }

    /// 榜单卡内容估算高度（仅用于加载骨架占位）：榜名行（约
    /// 26）+ 标题下间距(6) + 5 行×54 + 4 条 Divider(约 2) +
    /// 卡内上下内边距(8) + 轨道上下留白(8)。真实卡片由内容
    /// 自适应高度，不再写死 360/352。
    private static let chartRailEstimatedHeight: CGFloat = 318

    private var plazaPlaceholder: some View {
        SkeletonTimelineScope {
        VStack(alignment: .leading, spacing: Theme.Spacing.xl) {
            HomeSectionHeader(title: "歌单广场", platforms: [model.platform])
            // build130：占位与新分类玻璃横条同形（整条
            // 胶囊 + 右侧排序圆），落地不跳变。
            HStack(spacing: Theme.Spacing.lg) {
                SkeletonView(cornerRadius: Theme.Radius.panel)
                    .frame(height: 38)
                SkeletonView(cornerRadius: Theme.Radius.panel)
                    .frame(width: 72, height: 38)
            }
            .padding(.horizontal, Theme.Layout.contentInset)
            .padding(.vertical, Theme.Spacing.micro)
            SkeletonView(cornerRadius: Theme.Radius.standard)
                .frame(height: 200)
                .padding(.horizontal, Theme.Layout.contentInset)
        }
        }
    }

    var body: some View {
        ScrollViewReader { proxy in
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.Spacing.none) {
                Color.clear
                    .frame(height: 1)
                    .id(Self.pageTopAnchor)

                dynamicsSection
                    .padding(.top, Theme.Spacing.sm)

                // 板块占位与真实板块等高（#123）：数据逐区
                // 落地时原地替换，不再插入顶开下方内容。
                if hasCharts, sectionsMounted {
                    chartsSection
                        .padding(.top, Theme.Spacing.page)
                } else if chartsPending {
                    chartsPlaceholder
                        .padding(.top, Theme.Spacing.page)
                }

                if hasNewReleases, sectionsMounted {
                    newReleasesSection
                        .padding(.top, Theme.Spacing.page)
                } else if newReleasesPending {
                    shelfPlaceholder(title: "新歌首发", contentHeight: 204)
                        .padding(.top, Theme.Spacing.page)
                }

                // 热门歌手在歌单广场上方（#125 用户定版）：
                // 动态→排行榜→新歌首发→热门歌手→歌单广场。
                if hasHotArtists, sectionsMounted {
                    hotArtistsSection
                        .padding(.top, Theme.Spacing.page)
                } else if hotArtistsPending {
                    shelfPlaceholder(title: "热门歌手", contentHeight: 116)
                        .padding(.top, Theme.Spacing.page)
                }

                if sectionsMounted {
                    plazaSection
                        .padding(.top, Theme.Spacing.page)
                        .id(Self.plazaTopAnchor)
                } else {
                    plazaPlaceholder
                        .padding(.top, Theme.Spacing.page)
                }

                PlayerClearanceSpacer()
            }
            .padding(.bottom, Theme.Spacing.wide)
        }
        // 广场分类条吸顶（build130）：悬浮玻璃条在
        // 折叠标题栏下方钉住，判定状态在修饰符子树
        // 内、本页 body 不随滚动帧重算。
        .modifier(PlazaStickyBarModifier(model: model))
        .onChange(of: model.category) { _, _ in
            scrollToPlazaTop(proxy)
        }
        .onChange(of: model.sort) { _, _ in
            scrollToPlazaTop(proxy)
        }
        .onChange(of: plazaScrollTick) { _, _ in
            scrollToPlazaTop(proxy)
        }
        .onChange(of: sectionsMounted) { _, mounted in
            if mounted { scrollToPageTopOnce(proxy) }
        }
        }
        // 自绘大标题头：标题贴状态栏下方，滚动折叠为居中小
        // 标题栏（折叠状态在修饰符子树内，本页 body 不随
        // 滚动帧重算）。
        .tabRootHeader(title: "发现")
        .refreshable {
            // 多平台与广场/动态并行刷新。
            // 任务组子任务不继承主线程隔离：模型、账号态、平台开关
            // 先在主线程取好；动态刷新走 async let（与改造前同口径）。
            let plazaModel = model
            let wyModel = wyHome
            let txModel = txHome
            let loggedIn = account.isLoggedIn
            let includeWY = showsNetEase
            let includeTX = showsQQ
            let includeQS = showsQishui
            let qsModel = qsHome
            async let dynamics: Void = loadDynamics(force: true)
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await plazaModel.refresh() }
                if includeWY {
                    group.addTask {
                        await wyModel.reloadForRefresh(loggedIn: loggedIn,
                                                       mode: .netease,
                                                       platform: .wy)
                    }
                }
                if includeTX {
                    group.addTask {
                        await txModel.reloadForRefresh(loggedIn: loggedIn,
                                                       mode: .lx,
                                                       platform: .tx)
                    }
                }
                if includeQS {
                    group.addTask {
                        await qsModel.reloadForRefresh(loggedIn: loggedIn,
                                                       mode: .lx,
                                                       platform: .qs)
                    }
                }
            }
            await dynamics
        }
        .task(id: "\(account.isLoggedIn)-\(qqMusic.isLoggedIn)-\(OfficialCollectionsService.isLoggedIn(.qs))-\(LXCatalogPlatform.wy.isPluginAvailable)-\(LXCatalogPlatform.tx.isPluginAvailable)-\(LXCatalogPlatform.qs.isPluginAvailable)-\(pluginManager.isBootstrapped)") {
            // 首帧只渲染占位，下一帧挂载重板块（#123）：
            // 切 tab 时旧页即时让位，不等整页构建。
            await Task.yield()
            sectionsMounted = true
            if !plazaPlatformInitialized {
                plazaPlatformInitialized = true
                if !visiblePlatforms.contains(model.platform),
                   let fallback = visiblePlatforms.first {
                    model.followHome(platform: fallback,
                                     mode: fallback == .wy ? "netease" : "lx")
                }
            }
            model.loadQQCategoriesIfNeeded()
            // 任务组子任务不继承主线程隔离：先在主线程取好模型与参数。
            let plazaModel = model
            let plazaCategory = model.category
            let wyModel = wyHome
            let txModel = txHome
            let loggedIn = account.isLoggedIn
            let includeWY = showsNetEase
            let includeTX = showsQQ
            let includeQS = showsQishui
            let qsModel = qsHome
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await plazaModel.load(category: plazaCategory) }
                if includeWY {
                    group.addTask {
                        await wyModel.load(loggedIn: loggedIn,
                                           mode: .netease,
                                           platform: .wy)
                    }
                }
                if includeTX {
                    group.addTask {
                        await txModel.load(loggedIn: loggedIn,
                                           mode: .lx,
                                           platform: .tx)
                    }
                }
                if includeQS {
                    group.addTask {
                        await qsModel.load(loggedIn: loggedIn,
                                           mode: .lx,
                                           platform: .qs)
                    }
                }
            }
            refreshChartCaches()
            refreshFavoriteSnapshots()
            await loadDynamics(force: dynamics.isEmpty)
        }
        .modifier(ChartCacheRefreshModifier(
            wyToplists: wyHome.toplists, wyPreviews: wyHome.chartPreviews,
            txToplists: txHome.lxToplists, txPreviews: txHome.lxChartPreviews,
            qsToplists: qsHome.lxToplists, qsPreviews: qsHome.lxChartPreviews,
            playlistKeys: notInterested.playlistKeys,
            refresh: { refreshChartCaches() }))
        .onChange(of: model.contentGeneration) { _, _ in
            refreshFavoriteSnapshots()
            prefetchPlazaCovers()
        }
        .onChange(of: model.items.count) { _, _ in
            // 续页落地（build130）：新一批封面提前
            // 进缓存，滑到时直接上屏。
            // 内存治理 fix166：续页预取 24 → 12 张
            // （512 档单张约 1MB），其余靠卡片出现时
            // 的窗口预取与行内加载接续。
            ImageCache.prefetch(
                urls: model.items.suffix(12).compactMap(\.coverURL),
                maxPixelSize: 512)
        }
        .onChange(of: favorites.tracks) { _, _ in refreshFavoriteSnapshots() }
        .onChange(of: cloudFavorites.keys) { _, _ in refreshFavoriteSnapshots() }
        .onChange(of: pendingSync.entries.map { "\($0.entityKey)|\($0.liked)" }) { _, _ in
            refreshFavoriteSnapshots()
        }
    }

    // MARK: - 音乐动态

    /// 动态条目：当前登录平台官方新专辑/新歌流（#121
    /// 定版，取代本周热议大卡；fix171 改版：标题与
    /// 平台标识、数据均跟随当前登录平台，不再双平
    /// 台混合）。数据全部来自该平台官方接口，取不
    /// 到不出现、不编造。
    private struct MusicDynamicItem: Identifiable {
        enum Kind {
            case album
            case song

            var label: String { self == .album ? "新专辑" : "新歌" }
        }

        enum Menu {
            case netEaseAlbum(AlbumSummary)
            case lxAlbum(LXCatalogService.LXAlbumSummary)
            case track(Track)
        }

        let id: String
        let platform: LXCatalogPlatform
        let kind: Kind
        let title: String
        let subtitle: String
        /// 两平台源头封面均为 String?（AlbumSummary.picUrl /
        /// Track.album.picUrl / LXAlbumSummary.coverURL），模型同存
        /// String?，显示与预取时经 String.resizedImageURL 转 URL?。
        let coverURL: String?
        let timeText: String?
        let destination: Destination?
        let track: Track?
        let menu: Menu
    }

    @State private var dynamics: [MusicDynamicItem] = []
    @State private var dynamicsLoaded = false

    /// 动态归属平台（fix171）：跟随当前登录平台——
    /// QQ 平台显示 QQ 标识与 QQ 动态，其余（网易
    /// 云模式/网易云平台/搜索源平台）显示网易云。
    /// 两平台数据仍一并加载，切平台即时切换展示，
    /// 不串数据。
    private var filteredDynamics: [MusicDynamicItem] {
        dynamics.filter { visiblePlatforms.contains($0.platform) }.filter { item in
            switch item.menu {
            case .netEaseAlbum(let album):
                return !notInterested.isAlbumFiltered(platform: .wy, id: String(album.id))
            case .lxAlbum(let album):
                let id = album.id.isEmpty ? "name:\(album.name)" : album.id
                return !notInterested.isAlbumFiltered(platform: album.source, id: id)
            case .track(let track):
                return !notInterested.isTrackFiltered(track)
            }
        }
    }

    /// 「音乐动态」竖卡尺寸：iPhone 与首页 Hero 同款竖卡
    /// （HeroRailMetrics）；iPad 保持 240×300。加载占位与
    /// 真实卡片同尺寸，避免加载前后跳动。
    private var dynamicsCardSize: CGSize {
        if UIDevice.current.userInterfaceIdiom == .pad {
            return CGSize(width: 240, height: 300)
        }
        return HeroRailMetrics.cardSize(for: UIScreen.main.bounds.width)
    }

    private var dynamicsSection: some View {
        let cardSize = dynamicsCardSize
        return VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            HomeSectionHeader(title: "音乐动态", platforms: visiblePlatforms)
            if !dynamicsLoaded {
                HStack(spacing: Theme.Spacing.md) {
                    ProgressView()
                    Text("正在获取动态")
                        .font(AppFont.font(size: 13))
                        .foregroundStyle(.secondary)
                }
                .frame(width: cardSize.width, height: cardSize.height)
                .padding(.leading, Theme.Layout.contentInset)
                .padding(.vertical, Theme.Spacing.xs)
            } else if filteredDynamics.isEmpty {
                Text(!visiblePlatforms.contains(where: \.isPluginAvailable)
                    ? "启用音乐平台插件后显示动态"
                    : "暂时没有获取到新歌与新专辑动态")
                    .font(AppFont.font(size: 13))
                    .foregroundStyle(.secondary)
                    .frame(width: cardSize.width, height: cardSize.height)
                    .padding(.leading, Theme.Layout.contentInset)
                    .padding(.vertical, Theme.Spacing.xs)
            } else {
                dynamicsRail
            }
        }
    }

    /// 动态竖卡轨（2026-12-29 改版）：与首页 Hero 同款竖卡，
    /// 横滑吸附对齐；卡宽卡高由卡面 HeroRailMetrics 定死。
    /// 边距走 contentMargins：每卡吸附后左距恒为 contentInset。
    private var dynamicsRail: some View {
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        return ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: isPad ? 14 : HeroRailMetrics.spacing) {
                ForEach(Array(filteredDynamics.enumerated()), id: \.element.id) { index, item in
                    dynamicCard(item)
                        .onAppear { prefetchDynamicsWindow(from: index) }
                }
            }
            .scrollTargetLayout()
            .padding(.vertical, Theme.Spacing.xs)
        }
        .scrollTargetBehavior(.viewAligned)
        .contentMargins(.horizontal, Theme.Layout.contentInset, for: .scrollContent)
        .compatScrollClipDisabled()
    }

    /// 动态横幅窗口预取（#137）：横幅近一屏一卡，
    /// 当前卡之后 4 张提前进缓存，横滑不闪块。
    private func prefetchDynamicsWindow(from index: Int) {
        let window = filteredDynamics.dropFirst(index + 1).prefix(4)
        let urls = window.compactMap { $0.coverURL?.resizedImageURL(1024) }
        ImageCache.prefetch(urls: urls, maxPixelSize: 1024, urgent: true)
    }

    @ViewBuilder
    private func dynamicCard(_ item: MusicDynamicItem) -> some View {
        let body = DynamicCardBody(item: item)
        Group {
            // 点按去向与卡面类型标一致（#137 A10）：新歌
            // 卡直接播放、新专辑卡进专辑页。此前单曲卡
            // 带专辑 destination 几乎恒走导航，少数才播放。
            if item.kind == .song, let track = item.track {
                Button {
                    player.play(tracks: filteredDynamics.compactMap(\.track),
                                source: .none, startAt: track, context: nil)
                } label: { body }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(verbatim: "播放 \(item.title)"))
            } else if let destination = item.destination {
                NavigationLink(value: destination) { body }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(verbatim: "专辑 \(item.title)"))
            }
        }
        .modifier(DynamicCardMenu(item: item))
    }

    private struct DynamicCardMenu: ViewModifier {
        let item: MusicDynamicItem

        func body(content: Content) -> some View {
            switch item.menu {
            case .netEaseAlbum(let album):
                content.collectionContextMenu(.netEaseAlbum(album))
            case .lxAlbum(let album):
                content.collectionContextMenu(.lxAlbum(
                    source: album.source, id: album.id, name: album.name,
                    artistName: album.artistName, coverURL: album.coverURL))
            case .track(let track):
                content.trackContextMenu(track: track)
            }
        }
    }

    /// 动态横幅卡（#122）：封面铺满全宽横幅，底部渐隐
    /// 叠标题/类型/歌手/时间，平台标识右上。宽高比照
    /// 官方横幅参考图实测约 1.77:1；卡宽为屏宽减边距
    /// 再留露边，宽屏上限 560pt 不无限拉高。
    private struct DynamicCardBody: View {
        let item: MusicDynamicItem

        var body: some View {
            GeometryReader { geometry in
                ZStack(alignment: .bottomLeading) {
                    CachedAsyncImage(url: item.coverURL?.resizedImageURL(1024), maxPixelSize: 1024)
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .clipped()
                        .libraryZoomSource(item.destination?.zoomSourceID)
                    LinearGradient(colors: [.clear, .black.opacity(0.78)],
                                   startPoint: UnitPoint(x: 0.5, y: 0.42), endPoint: .bottom)
                    VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                        Text(item.title)
                            .font(AppFont.font(size: 17, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        HStack(spacing: Theme.Spacing.sm) {
                            Text(item.kind.label)
                                .font(AppFont.font(size: 12, weight: .semibold))
                                .foregroundStyle(.white)
                            Text(item.subtitle)
                                .font(AppFont.font(size: 12))
                                .foregroundStyle(.white.opacity(0.85))
                                .lineLimit(1)
                        }
                        if let timeText = item.timeText {
                            Text(timeText)
                                .font(AppFont.font(size: 11.5))
                                .foregroundStyle(.white.opacity(0.75))
                                .lineLimit(1)
                        }
                    }
                    .padding(Theme.Spacing.xxl)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    PlatformGlyph(platform: item.platform, size: 18)
                        .foregroundStyle(.white)
                        .padding(Theme.Spacing.sm)
                        .background(.black.opacity(0.35), in: Circle())
                        .padding(Theme.Spacing.lg)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    // 新歌卡点按即播放（#137 A10）：右下播放
                    // 徽标明示去向，与新专辑卡的导航去向区分。
                    if item.kind == .song {
                        Image(systemName: "play.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(Theme.Spacing.md)
                            .background(.black.opacity(0.35), in: Circle())
                            .padding(Theme.Spacing.lg)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                            .accessibilityHidden(true)
                    }
                }
                .frame(width: geometry.size.width, height: geometry.size.height)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                        .strokeBorder(.white.opacity(0.12), lineWidth: 0.5)
                )
                .contentShape(Rectangle())
                .shadow(color: .black.opacity(0.14), radius: 8, y: 3)
            }
            .modifier(DynamicCardFrameModifier())
        }
    }

    private struct DynamicCardFrameModifier: ViewModifier {
        func body(content: Content) -> some View {
            if UIDevice.current.userInterfaceIdiom == .pad {
                content.frame(width: 240, height: 300)
            } else {
                // 2026-12-29：与首页 Hero 同款竖卡尺寸。
                let size = HeroRailMetrics.cardSize(for: UIScreen.main.bounds.width)
                content.frame(width: size.width, height: size.height)
            }
        }
    }

    /// 动态加载（#123 修复刷新丢失）：代次守卫防竞态覆盖；
    /// 逐平台独立落地——某平台本轮失败/为空时保留该平台
    /// 已有条目，一平台失败不拖垮整批；全平台失败时保留
    /// 旧动态并提示。首载与刷新区分：已有数据时刷新全程
    /// 不闪空态/加载文案（dynamicsLoaded 只在首轮完成后
    /// 置真，刷新不重置）。
    private func loadDynamics(force: Bool = false) async {
        if dynamicsLoaded && !force { return }
        dynamicsGeneration += 1
        let generation = dynamicsGeneration
        async let netEaseAlbumsTask: [AlbumSummary]? = try? await LXCatalogService.newAlbums(platform: .wy, limit: 8, offset: 0)
        async let netEaseSongsTask: [Track]? = try? await LXCatalogService.personalizedNewSongs(platform: .wy, limit: 8)
        async let qqAlbumsTask = LXCatalogService.newAlbums(platform: .tx, limit: 8, generation: 0)
        async let qqSongsTask = Self.newChartSongs(platform: .tx)
        let netEaseAlbumsResult = await netEaseAlbumsTask
        let netEaseSongsResult = await netEaseSongsTask
        let qqAlbums = await qqAlbumsTask
        let qqSongs = await qqSongsTask
        guard generation == dynamicsGeneration else { return }
        let netEaseAlbums = netEaseAlbumsResult ?? []
        let netEaseSongs = netEaseSongsResult ?? []
        // 网易云任一路抛错且本轮无新条目即算该平台失败
        // （单路失败不整平台清空）；QQ 接口不抛错、空即
        // 失败（无动态的平台旧条目为空，保留逻辑自然
        // 不出现）。
        let wyAnySourceFailed = netEaseAlbumsResult == nil || netEaseSongsResult == nil
        let wySucceeded = LXCatalogPlatform.wy.isPluginAvailable
            && (!wyAnySourceFailed
                || !netEaseAlbums.isEmpty || !netEaseSongs.isEmpty)
        let txSucceeded = LXCatalogPlatform.tx.isPluginAvailable
            && (!qqAlbums.isEmpty || !qqSongs.isEmpty)

        var wyItems: [MusicDynamicItem] = []
        for index in 0..<max(netEaseAlbums.count, netEaseSongs.count) {
            if index < netEaseAlbums.count {
                let album = netEaseAlbums[index]
                wyItems.append(MusicDynamicItem(
                    id: "wy-album-\(album.id)", platform: .wy, kind: .album,
                    title: album.name, subtitle: album.artistName,
                    coverURL: album.picUrl, timeText: albumReleaseText(album),
                    destination: .album(album.id), track: nil,
                    menu: .netEaseAlbum(album)))
            }
            if index < netEaseSongs.count {
                let track = netEaseSongs[index]
                wyItems.append(MusicDynamicItem(
                    id: "wy-song-\(track.playbackKey)", platform: .wy, kind: .song,
                    title: track.name, subtitle: track.artistNames,
                    coverURL: track.album.picUrl, timeText: nil,
                    destination: TrackMenuDestinations.albumDestination(for: track),
                    track: track, menu: .track(track)))
            }
        }
        var txItems: [MusicDynamicItem] = []
        for index in 0..<max(qqAlbums.count, qqSongs.count) {
            if index < qqAlbums.count {
                let album = qqAlbums[index]
                txItems.append(MusicDynamicItem(
                    id: "tx-album-\(album.id)", platform: .tx, kind: .album,
                    title: album.name, subtitle: album.artistName,
                    coverURL: album.coverURL, timeText: nil,
                    destination: .lxAlbum(source: album.source, id: album.id,
                                          name: album.name, artistName: album.artistName,
                                          coverURL: album.coverURL),
                    track: nil, menu: .lxAlbum(album)))
            }
            if index < qqSongs.count {
                let track = qqSongs[index]
                txItems.append(MusicDynamicItem(
                    id: "tx-song-\(track.playbackKey)", platform: .tx, kind: .song,
                    title: track.name, subtitle: track.artistNames,
                    coverURL: track.album.picUrl, timeText: nil,
                    destination: TrackMenuDestinations.albumDestination(for: track),
                    track: track, menu: .track(track)))
            }
        }
        // 逐平台独立落地：本轮失败的平台保留其已有条目，
        // 成功平台用新数据替换；记录保留了旧条目的平台
        // 用于刷新提示。
        var retainedPlatforms: [LXCatalogPlatform] = []
        func resolved(_ fresh: [MusicDynamicItem], platform: LXCatalogPlatform,
                      succeeded: Bool) -> [MusicDynamicItem] {
            // 无插件平台不保留旧条目（阶段4），也不
            // 计入「部分平台刷新失败」提示。
            guard platform.isPluginAvailable else { return [] }
            if succeeded { return fresh }
            let kept = dynamics.filter { $0.platform == platform }
            if !kept.isEmpty { retainedPlatforms.append(platform) }
            return kept
        }
        let resolvedWY = resolved(wyItems, platform: .wy, succeeded: wySucceeded)
        let resolvedTX = resolved(txItems, platform: .tx, succeeded: txSucceeded)

        // 两平台数据一并落地（fix171）：展示层按当前
        // 登录平台过滤，切平台即时切换、不串数据。
        var merged: [MusicDynamicItem] = []
        var queues = [resolvedWY, resolvedTX]
        while merged.count < 24 {
            var progressed = false
            for index in queues.indices where !queues[index].isEmpty {
                merged.append(queues[index].removeFirst())
                progressed = true
                if merged.count >= 24 { break }
            }
            if !progressed { break }
        }
        guard generation == dynamicsGeneration else { return }
        let hadDynamics = !dynamics.isEmpty
        if merged.isEmpty, hadDynamics {
            // 两平台皆无插件（阶段4）：旧动态不保留
            // 冒充可用，落空态文案、不报刷新失败。
            guard LXCatalogPlatform.wy.isPluginAvailable
                || LXCatalogPlatform.tx.isPluginAvailable else {
                dynamics = []
                dynamicsLoaded = true
                return
            }
            // 全平台本轮无数据：保留旧动态，不闪空态；
            // 已禁用插件平台的旧条目不保留（fix171 复
            // 核 S6，与 resolved 口径一致）。
            dynamics = dynamics.filter { $0.platform.isPluginAvailable }
            dynamicsLoaded = true
            if force {
                FeedbackCenter.shared.show("动态刷新失败，已保留原动态", kind: .failure)
            }
            return
        }
        // 按 id 去重保首现（build-165 崩溃修复）：四路
        // 来源均未去重，插件重复条目会让同一动态 id
        // 双现进 ForEach。
        var seenDynamicIDs = Set<String>()
        dynamics = merged.filter { seenDynamicIDs.insert($0.id).inserted }
        dynamicsLoaded = true
        if force, hadDynamics, !retainedPlatforms.isEmpty {
            FeedbackCenter.shared.show("部分平台动态刷新失败，已保留原动态", kind: .info)
        }
        // 内存治理 fix166：动态横幅首批预取 12 → 4
        // 张（1024 档单张约 4.2MB，12 张约 50MB
        // 解码需求）；横滑时 prefetchDynamicsWindow
        // 逐卡补后续 4 张，首屏观感不变。
        // 首批预取只取当前展示平台（fix171 复核 S6），
        // 不预取隐藏平台封面。
        ImageCache.prefetch(urls: filteredDynamics.prefix(4).compactMap { $0.coverURL?.resizedImageURL(1024) },
                            maxPixelSize: 1024)
    }

    /// 官方新歌榜前 8 首（QQ 的新歌动态来源，
    /// 与推荐页新歌速递同口径）；无新歌榜的平台返回空。
    private static func newChartSongs(platform: LXCatalogPlatform) async -> [Track] {
        let charts = await LXCatalogService.officialToplists(platform: platform)
        guard let chart = charts.first(where: { $0.name.contains("新歌") }) else { return [] }
        let bareID = chart.id.hasPrefix("top:") ? String(chart.id.dropFirst(4)) : chart.id
        let detail = try? await LXCatalogService.toplistDetail(source: platform, id: bareID)
        return Array((detail?.tracks ?? []).prefix(8))
    }

    // MARK: - 排行榜（三卡横滑）

    private var hasCharts: Bool {
        (showsNetEase && !netEaseCharts.isEmpty) || (showsQQ && !lxCharts.isEmpty) || (showsQishui && !qsCharts.isEmpty)
    }

    private var chartsSection: some View {
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        let columnWidth = chartColumnWidth(
            containerWidth: chartRailWidth > 0 ? chartRailWidth : UIScreen.main.bounds.width)
        return VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            HomeSectionHeader(title: "排行榜", platforms: visiblePlatforms) {
                if !visiblePlatforms.isEmpty {
                    NavigationLink(value: Destination.toplists) {
                        Text("查看全部")
                            .font(AppFont.font(size: 13, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            // 参考图布局（#121 定版）：每榜占屏宽约 86%，
            // 下一榜在右侧露边；无卡片/玻璃背景，榜名与
            // 前五名直接排在页面背景上（2026-12-28 预览
            // 由 3 首增至 5 首，去序号、紧凑行 + 分割线）。
            // 2026-12-29 改版：与 dynamicsRail 完全同口径的
            // contentMargins + scrollTargetLayout + viewAligned，
            // 去掉首尾假占位与卡内水平外边距，使每一张榜
            // 单滑停时左缘（榜名与封面）都与上方「排行榜」
            // 小标题左缘严格对齐；同时不再用定高 GeometryReader，
            // 轴内卡片高度由内容自适应，消掉下方多余空白。
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: isPad ? 14 : HeroRailMetrics.spacing) {
                    if showsNetEase {
                        ForEach(netEaseCharts) { chart in
                            netEaseChartCard(chart, width: columnWidth)
                        }
                    }
                    if showsQQ {
                        ForEach(lxCharts, id: \.compositeKey) { chart in
                            lxChartCard(chart, width: columnWidth)
                        }
                    }
                    if showsQishui {
                        ForEach(qsCharts, id: \.compositeKey) { chart in
                            lxChartCard(chart, width: columnWidth)
                        }
                    }
                }
                .scrollTargetLayout()
                .padding(.vertical, Theme.Spacing.xs)
            }
            .scrollTargetBehavior(.viewAligned)
            .contentMargins(.horizontal, Theme.Layout.contentInset, for: .scrollContent)
            .compatScrollClipDisabled()
        }
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { newWidth in
            chartRailWidth = newWidth
        }
    }

    /// 单张榜单卡宽度：卡内容直接贴齐 ScrollView 的 contentMargins
    /// （与「排行榜」小标题左缘严格对齐），卡内不再带水平内边距，
    /// 因此从原 0.86 屏宽里扣掉两侧卡内边距 12×2。
    private func chartColumnWidth(containerWidth: CGFloat) -> CGFloat {
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        let raw = isPad
            ? min(containerWidth * 0.86, max(260, (containerWidth - Theme.Layout.contentInset * 2 - 28) / 3))
            : containerWidth * 0.86
        return max(raw - Theme.Spacing.xl * 2, 0)
    }

    @MainActor
    private func netEaseChartCard(_ chart: ToplistItem, width: CGFloat) -> some View {
        let previews = Array((wyHome.chartPreviews[chart.id] ?? []).prefix(5))
        let currentKey = player.currentTrack?.playbackKey
        return VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            NavigationLink(value: Destination.toplist(chart.id)) {
                HStack(spacing: Theme.Spacing.xs) {
                    Text(chart.name)
                        .font(AppFont.font(size: 20, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.primary)
                    Spacer(minLength: Theme.Spacing.none)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .collectionContextMenu(.toplist(chart))
            VStack(spacing: Theme.Spacing.none) {
                ForEach(Array(previews.enumerated()), id: \.offset) { index, track in
                    RankedTrackRow(
                        track: track, coverSize: 48,
                        isCurrent: track.playbackKey == currentKey,
                        isPlayingCurrent: track.playbackKey == currentKey && player.isPlaying
                    ) {
                        playNetEaseChartTrack(chart: chart, track: track)
                    }
                    .equatable()
                    if index < previews.count - 1 {
                        Divider().padding(.leading, 58)
                    }
                }
            }
        }
        .padding(.horizontal, Theme.Spacing.none)
        .padding(.vertical, Theme.Spacing.xs)
        .frame(width: width, alignment: .topLeading)
    }

    private func lxChartCard(_ chart: LXPlaylistSummary, width: CGFloat) -> some View {
        let previews = Array(((chart.source == .qs ? qsHome : txHome).lxChartPreviews[chart.id] ?? []).prefix(5))
        let currentKey = player.currentTrack?.playbackKey
        return VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            NavigationLink(value: Destination.lxPlaylist(source: chart.source, id: chart.id)) {
                HStack(spacing: Theme.Spacing.xs) {
                    Text(chart.name)
                        .font(AppFont.font(size: 20, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.primary)
                    Spacer(minLength: Theme.Spacing.none)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .collectionContextMenu(.lxPlaylist(chart))
            VStack(spacing: Theme.Spacing.none) {
                ForEach(Array(previews.enumerated()), id: \.offset) { index, track in
                    RankedTrackRow(
                        track: track, coverSize: 48,
                        isCurrent: track.playbackKey == currentKey,
                        isPlayingCurrent: track.playbackKey == currentKey && player.isPlaying
                    ) {
                        playLXChartTrack(chart: chart, track: track)
                    }
                    .equatable()
                    if index < previews.count - 1 {
                        Divider().padding(.leading, 58)
                    }
                }
            }
        }
        .padding(.horizontal, Theme.Spacing.none)
        .padding(.vertical, Theme.Spacing.xs)
        .frame(width: width, alignment: .topLeading)
    }

    private func refreshChartCaches() {
        let wanted: [Int] = [3_778_678, 19_723_756, 3_779_629]
        var charts = wanted.compactMap { id in wyHome.officialCharts.first { $0.id == id } }
        if charts.isEmpty {
            charts = Array(wyHome.officialCharts.prefix(3))
        }
        netEaseCharts = charts
        lxCharts = Array(txHome.lxOfficialCharts.prefix(3))
        qsCharts = Array(qsHome.lxOfficialCharts.prefix(3))
        prefetchChartCovers()
    }

    private func prefetchChartCovers() {
        var rowURLs: [URL] = []
        rowURLs += wyHome.chartPreviews.values.flatMap { $0 }.prefix(15).compactMap { $0.album.picUrl?.resizedImageURL(256) }
        rowURLs += txHome.lxChartPreviews.values.flatMap { $0 }.prefix(15).compactMap { $0.album.picUrl?.resizedImageURL(256) }
        rowURLs += qsHome.lxChartPreviews.values.flatMap { $0 }.prefix(15).compactMap { $0.album.picUrl?.resizedImageURL(256) }
        ImageCache.prefetch(urls: rowURLs, maxPixelSize: 256)
    }

    /// 点榜单行：拉全榜歌曲后从所点歌曲开始播（只播 3 首
    /// 预览队列太短）；拉取失败时退回预览队列。
    private func playNetEaseChartTrack(chart: ToplistItem, track: Track) {
        Task {
            let tracks = await netEaseChartTracks(chart: chart)
            guard !tracks.isEmpty else { return }
            player.play(tracks: tracks, source: .playlist(chart.id), startAt: track,
                        context: .playlist(id: chart.id, name: chart.name))
        }
    }

    private func netEaseChartTracks(chart: ToplistItem) async -> [Track] {
        if let cached = chartFullTracks[chart.id], !cached.isEmpty { return cached }
        var tracks: [Track] = []
        if let content = try? await LXCatalogService.playlistTracks(platform: .wy, id: chart.id) {
            tracks = content.tracks
        }
        if !tracks.isEmpty {
            chartFullTracks[chart.id] = tracks
        }
        return tracks.isEmpty ? (wyHome.chartPreviews[chart.id] ?? []) : tracks
    }

    private func playLXChartTrack(chart: LXPlaylistSummary, track: Track) {
        Task {
            let tracks = await lxChartTracks(chart: chart)
            guard !tracks.isEmpty else { return }
            player.play(tracks: tracks, source: .none, startAt: track, context: nil)
        }
    }

    private func lxChartTracks(chart: LXPlaylistSummary) async -> [Track] {
        if let cached = lxChartFullTracks[chart.id], !cached.isEmpty { return cached }
        var tracks: [Track] = []
        let bareID = chart.id.hasPrefix("top:") ? String(chart.id.dropFirst(4)) : chart.id
        if chart.source == .qs {
            if let detail = try? await LXCatalogService.playlistDetail(source: .qs, id: bareID) {
                tracks = detail.tracks
            }
        } else if let detail = try? await LXCatalogService.toplistDetail(source: chart.source, id: bareID) {
            tracks = detail.tracks
        }
        if !tracks.isEmpty {
            lxChartFullTracks[chart.id] = tracks
        }
        return tracks.isEmpty ? ((chart.source == .qs ? qsHome : txHome).lxChartPreviews[chart.id] ?? []) : tracks
    }

    // MARK: - 新歌首发

    private var filteredNewAlbums: [AlbumSummary] {
        wyHome.newAlbums.filter {
            !notInterested.isAlbumFiltered(platform: .wy, id: String($0.id))
        }
    }

    private var filteredLXNewAlbums: [LXCatalogService.LXAlbumSummary] {
        txHome.lxNewAlbums.filter { album in
            let id = album.id.isEmpty ? "name:\(album.name)" : album.id
            return !notInterested.isAlbumFiltered(platform: album.source, id: id)
        }
    }

    private var filteredLXNewSongs: [Track] {
        notInterested.filterTracks(txHome.lxNewSongs)
    }

    private var hasNewReleases: Bool {
        (showsNetEase && !filteredNewAlbums.isEmpty)
            || (showsQQ && (!filteredLXNewAlbums.isEmpty || !filteredLXNewSongs.isEmpty))
    }

    private var newReleasesSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            HomeSectionHeader(title: "新歌首发", platforms: visiblePlatforms)
            HorizontalShelfRow(rowHeight: 196) {
                if showsNetEase {
                    ForEach(Array(filteredNewAlbums.enumerated()), id: \.element.id) { index, album in
                        netEaseAlbumCard(album)
                            .onAppear { prefetchNewReleaseWindow(from: index, isNetEase: true) }
                    }
                }
                if showsQQ {
                    if !filteredLXNewAlbums.isEmpty {
                        ForEach(Array(filteredLXNewAlbums.enumerated()), id: \.element.id) { index, album in
                            lxAlbumCard(album)
                                .onAppear { prefetchNewReleaseWindow(from: index, isNetEase: false) }
                        }
                    } else {
                        ForEach(Array(filteredLXNewSongs.enumerated()), id: \.offset) { index, track in
                            lxNewSongCard(track)
                                .onAppear { prefetchNewReleaseWindow(from: index, isNetEase: false) }
                        }
                    }
                }
            }
        }
    }

    /// 新歌首发窗口预取（#137）：当前卡之后 12 张
    /// 封面提前进缓存，横滑不闪块。
    private func prefetchNewReleaseWindow(from index: Int, isNetEase: Bool) {
        if isNetEase {
            let urls = filteredNewAlbums.dropFirst(index + 1).prefix(12)
                .compactMap { $0.picUrl?.resizedImageURL(480) }
            ImageCache.prefetch(urls: urls, maxPixelSize: 480, urgent: true)
        } else if !filteredLXNewAlbums.isEmpty {
            let urls = filteredLXNewAlbums.dropFirst(index + 1).prefix(12)
                .compactMap { $0.coverURL?.resizedImageURL(480) }
            ImageCache.prefetch(urls: urls, maxPixelSize: 480, urgent: true)
        } else {
            let urls = filteredLXNewSongs.dropFirst(index + 1).prefix(12)
                .compactMap { $0.album.picUrl?.resizedImageURL(480) }
            ImageCache.prefetch(urls: urls, maxPixelSize: 480, urgent: true)
        }
    }

    private func albumReleaseText(_ album: AlbumSummary) -> String? {
        guard album.publishTime > 0 else { return nil }
        let date = Date(timeIntervalSince1970: TimeInterval(album.publishTime) / 1000)
        let calendar = Calendar.current
        return "\(calendar.component(.month, from: date))月\(calendar.component(.day, from: date))日上线"
    }

    private func netEaseAlbumCard(_ album: AlbumSummary) -> some View {
        NavigationLink(value: Destination.album(album.id)) {
            CoverCardBody(
                coverURL: album.picUrl?.resizedImageURL(480),
                title: album.name,
                subtitle: albumReleaseText(album) ?? album.artistName,
                compactText: true,
                zoomSourceID: Destination.album(album.id).zoomSourceID
            ) {
                Task {
                    if let songs = try? await LXCatalogService.albumSongs(platform: .wy, id: album.id) {
                        player.play(tracks: songs, source: .album(album.id),
                                    context: .album(id: album.id, name: album.name))
                    }
                }
            }
        }
        .buttonStyle(.plain)
        .collectionContextMenu(.netEaseAlbum(album))
    }

    private func lxAlbumCard(_ album: LXCatalogService.LXAlbumSummary) -> some View {
        let destination = Destination.lxAlbum(
            source: album.source, id: album.id, name: album.name,
            artistName: album.artistName, coverURL: album.coverURL)
        return NavigationLink(value: destination) {
            CoverCardBody(
                coverURL: album.coverURL?.resizedImageURL(480),
                title: album.name,
                subtitle: album.artistName,
                compactText: true,
                zoomSourceID: destination.zoomSourceID
            )
        }
        .buttonStyle(.plain)
        .collectionContextMenu(.lxAlbum(
            source: album.source, id: album.id, name: album.name,
            artistName: album.artistName, coverURL: album.coverURL))
    }

    private func lxNewSongCard(_ track: Track) -> some View {
        Button {
            player.play(tracks: filteredLXNewSongs, source: .none,
                        startAt: track, context: nil)
        } label: {
            CoverCardBody(
                coverURL: track.album.picUrl?.resizedImageURL(480),
                title: track.name,
                subtitle: track.artistNames,
                compactText: true
            )
        }
        .buttonStyle(.plain)
        .trackContextMenu(track: track)
        .accessibilityLabel(Text(verbatim: "播放 \(track.name)"))
    }

    /// 冷启动首帧挂载后仅进程一次无动画回到整页顶部。
    /// 进程级一次性门：冷启动新进程自然重置，
    /// tab 切走再切回不强制回顶。
    private func scrollToPageTopOnce(_ proxy: ScrollViewProxy) {
        guard !DiscoverColdStartTopGate.shared.didScrollToTop else { return }
        DiscoverColdStartTopGate.shared.didScrollToTop = true
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            proxy.scrollTo(Self.pageTopAnchor, anchor: .top)
        }
    }

    /// 切分类/切排序/换一批后滚回广场顶部
    /// （build130）：不带动画（与资料库切段回顶同
    /// 口径），避免头部折叠进度逐帧经过中间值出
    /// 现大/小标题同框。
    private func scrollToPlazaTop(_ proxy: ScrollViewProxy) {
        guard sectionsMounted else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            proxy.scrollTo(Self.plazaTopAnchor, anchor: .top)
        }
    }

    // MARK: - 歌单广场（分类原地切换）

    private var plazaSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xl) {
            HomeSectionHeader(title: "歌单广场", platforms: [model.platform]) {
                HStack(spacing: Theme.Spacing.md) {
                    if !filteredPlazaTracks.isEmpty {
                        Text("\(filteredPlazaTracks.count) 首")
                            .font(AppFont.font(.caption))
                            .foregroundStyle(.secondary)
                    } else if !filteredPlazaItems.isEmpty {
                        Text("\(filteredPlazaItems.count) 个歌单")
                            .font(AppFont.font(.caption))
                            .foregroundStyle(.secondary)
                    }
                    plazaPlatformSwitchButton
                    shuffleButton
                }
            }
            PlazaCategoryBar(model: model)
                .padding(.horizontal, Theme.Layout.contentInset)
                // 内嵌条位置上报（吸顶判定）：坐标系
                // 与 PlazaStickyBarModifier 的 ZStack
                // 同名，帧变化只驱动浮动条子树。
                .background {
                    GeometryReader { geometry in
                        Color.clear.preference(
                            key: PlazaBarFrameKey.self,
                            value: geometry.frame(in: .named("discoverRoot")))
                    }
                }
            plazaContent
        }
    }

    private var plazaPlatformSwitchButton: some View {
        // 三平台轮换（汽水已登录才入轮，未登录不假装）。
        let cycle: [LXCatalogPlatform] = [.wy, .tx]
            + (OfficialCollectionsService.isLoggedIn(.qs) ? [.qs] : [])
        let nextPlatform: LXCatalogPlatform = cycle[
            ((cycle.firstIndex(of: model.platform) ?? -1) + 1) % cycle.count]
        return Button {
            Haptics.tap()
            let nextMode = nextPlatform == .wy ? "netease" : "lx"
            model.followHome(platform: nextPlatform, mode: nextMode)
        } label: {
            HStack(spacing: 4) {
                PlatformGlyph(platform: nextPlatform, size: 11)
                Text("切\(nextPlatform == .tx ? " QQ" : nextPlatform == .qs ? "汽水" : "网易")")
                    .font(AppFont.font(size: 12.5, weight: .medium))
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(.primary.opacity(0.06), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("切换歌单广场平台")
    }

    /// 「换一批」（build130）：复用模型轮换刷新
    /// （推荐按代次抽样避开上一批、曲风重拉当前
    /// 排序第一页），转圈到新数据落地才停、失败
    /// 走模型既有提示；点按即回广场顶部。
    private var shuffleButton: some View {
        Button {
            Haptics.tap()
            plazaScrollTick += 1
            Task { await model.refresh() }
        } label: {
            HStack(spacing: Theme.Spacing.xs) {
                if model.isRefreshing {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.system(size: 11, weight: .semibold))
                }
                Text("换一批")
                    .font(AppFont.font(size: 13, weight: .medium))
            }
            .foregroundStyle(Theme.accent)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(model.isRefreshing)
        .accessibilityLabel("换一批歌单")
    }

    private var filteredPlazaTracks: [Track] {
        notInterested.filterTracks(model.tracks)
    }

    private var filteredPlazaItems: [DiscoverViewModel.Item] {
        model.items.filter { item in
            switch item {
            case .playlist(let playlist):
                return !notInterested.isPlaylistFiltered(
                    platform: playlist.source, id: playlist.id)
            case .toplist(let toplist):
                return !notInterested.isPlaylistFiltered(
                    platform: .wy, id: String(toplist.id))
            }
        }
    }

    @ViewBuilder
    private var plazaContent: some View {
        if !filteredPlazaTracks.isEmpty {
            // 曲风歌曲结果：没有歌单时直接出歌曲列表。
            // contentGeneration 变化时整块淡入，刷新结果可见；
            // 刷新进行中旧内容原样保留（#123 不整页灰化），
            // 只靠下拉转圈表示进行中。
            TrackListView(tracks: filteredPlazaTracks, showsSummary: false, showsBatchDownload: false,
                          localFavoriteKeys: localFavoriteKeys,
                          cloudFavoriteKeys: cloudFavoriteKeys)
                .padding(.horizontal, Theme.Layout.contentInset - 10)
                .id(model.contentGeneration)
                .transition(.opacity)
                .gatedAnimation(Theme.Animation.smooth, value: model.contentGeneration)
        } else if !filteredPlazaItems.isEmpty {
            CardGrid {
                // build130 分页：滑到尾部 8 张内预取
                // 下一页并预加载下一屏封面，快速下滑
                // 不白块；续页追加不递增
                // contentGeneration，网格不重建。
                ForEach(Array(filteredPlazaItems.enumerated()), id: \.element.id) { index, item in
                    NavigationLink(value: item.destination) {
                        CoverCardBody(
                            coverURL: item.coverURL,
                            title: item.name,
                            subtitle: item.subtitle,
                            playCount: item.playCount,
                            compactText: true,
                            zoomSourceID: item.destination.zoomSourceID
                        )
                    }
                    .buttonStyle(.plain)
                    .collectionContextMenu(plazaMenuModel(item))
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                    .onAppear {
                        prefetchPlazaCovers(from: index)
                        if index >= filteredPlazaItems.count - 8 {
                            model.loadMore()
                        }
                    }
                }
            }
            .padding(.horizontal, Theme.Layout.contentInset)
            .id(model.contentGeneration)
            .transition(.opacity)
            .gatedAnimation(Theme.Animation.smooth, value: model.contentGeneration)

            if model.phase == .loading {
                ProgressView()
                    .frame(maxWidth: .infinity)
            } else if model.isLoadingMore {
                HStack(spacing: Theme.Spacing.md) {
                    ProgressView()
                    Text("加载更多…")
                        .font(AppFont.font(.footnote))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, Theme.Spacing.lg)
            } else if model.loadMoreFailed {
                Button {
                    model.loadMore()
                } label: {
                    HStack(spacing: Theme.Spacing.sm) {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11, weight: .semibold))
                        Text("加载失败，点击重试")
                            .font(AppFont.font(.footnote, weight: .medium))
                    }
                    .foregroundStyle(Theme.accent)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity)
                .padding(.vertical, Theme.Spacing.lg)
            }
        } else {
            switch model.phase {
            case .loading:
                ProgressView()
                    .frame(maxWidth: .infinity, minHeight: 200)
            case .pluginUnavailable:
                PlatformUnavailableView(platformName: model.platform.displayName)
                    .frame(minHeight: 200)
            case .failed(let message):
                ErrorStateView(message: message) {
                    model.retry()
                }
                .frame(minHeight: 200)
            case .loaded:
                VStack(spacing: Theme.Spacing.lg) {
                    Image(systemName: "music.note.list")
                        .font(.system(size: 34))
                        .foregroundStyle(.secondary)
                    Text("暂无歌单")
                        .font(AppFont.font(size: 15, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 200)
            }
        }
    }

    private func refreshFavoriteSnapshots() {
        localFavoriteKeys = Set(model.tracks.filter { favorites.contains($0) }.map(\.playbackKey))
        cloudFavoriteKeys = Set(model.tracks.filter { cloudFavorites.displayContains($0) }.map(\.playbackKey))
    }

    private func prefetchPlazaCovers() {
        // 首屏一屏半量（build130，fix223 F10 24→12）：
        // 网格双列，一屏约 8 张，预取 12 张覆盖首屏
        // 加半屏，后续靠滚动窗口接续。按展示口径
        // （过滤后）取，与网格下标同源。
        ImageCache.prefetch(urls: filteredPlazaItems.prefix(12).compactMap(\.coverURL), maxPixelSize: 512)
    }

    /// 滚动窗口预取（#137，fix223 F10 窗口 24→12）：
    /// 每格出现时把后续 12 张封面提前进缓存（图
    /// 片管线自带并发上限、在途合并与内存跳过），
    /// 走 urgent 车道，中段快速下滑也不白块。
    private func prefetchPlazaCovers(from index: Int) {
        let upcoming = filteredPlazaItems.dropFirst(index + 1).prefix(12)
        ImageCache.prefetch(urls: upcoming.compactMap(\.coverURL), maxPixelSize: 512, urgent: true)
    }

    // MARK: - 热门歌手

    private var hasHotArtists: Bool {
        (showsNetEase && !wyHome.topArtists.isEmpty) || (showsQQ && !txHome.lxHotArtists.isEmpty)
    }

    private var hotArtistsSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            HomeSectionHeader(title: "热门歌手", platforms: visiblePlatforms)
            HorizontalShelfRow(rowHeight: 108) {
                if showsNetEase {
                    ForEach(Array(wyHome.topArtists.enumerated()), id: \.element.id) { index, artist in
                        NavigationLink(value: Destination.artist(artist.id, seedName: artist.name, seedAvatarURL: artist.picUrl?.resizedImageURL(512))) {
                            ArtistCircleCell(
                                name: artist.name,
                                avatarURL: artist.picUrl?.resizedImageURL(256),
                                subtitle: artist.musicSize > 0 ? "\(artist.musicSize) 首歌曲" : nil,
                                zoomSourceID: Destination.artist(artist.id, seedName: nil, seedAvatarURL: nil).zoomSourceID
                            )
                            .equatable()
                        }
                        .buttonStyle(.plain)
                        .artistContextMenu(netEaseArtistMenuModel(artist))
                        .onAppear { prefetchHotArtistWindow(from: index, isNetEase: true) }
                    }
                }
                if showsQQ {
                    ForEach(Array(txHome.lxHotArtists.enumerated()), id: \.element.id) { index, artist in
                        let destination = Destination.lxArtist(
                            source: artist.source, name: artist.name,
                            avatarURL: artist.avatarURL,
                            artistID: artist.id.isEmpty || artist.id.hasPrefix("name:") ? nil : artist.id)
                        NavigationLink(value: destination) {
                            ArtistCircleCell(
                                name: artist.name,
                                avatarURL: artist.avatarURL?.resizedImageURL(256),
                                subtitle: artist.source.displayName,
                                zoomSourceID: destination.zoomSourceID
                            )
                            .equatable()
                        }
                        .buttonStyle(.plain)
                        .artistContextMenu(lxArtistMenuModel(artist, destination: destination))
                        .onAppear { prefetchHotArtistWindow(from: index, isNetEase: false) }
                    }
                }
            }
        }
    }

    /// 热门歌手窗口预取（#137）：当前格之后 12 个
    /// 头像提前进缓存，横滑不闪块。
    private func prefetchHotArtistWindow(from index: Int, isNetEase: Bool) {
        if isNetEase {
            let urls = wyHome.topArtists.dropFirst(index + 1).prefix(12)
                .compactMap { $0.picUrl?.resizedImageURL(256) }
            ImageCache.prefetch(urls: urls, maxPixelSize: 256, urgent: true)
        } else {
            let urls = txHome.lxHotArtists.dropFirst(index + 1).prefix(12)
                .compactMap { $0.avatarURL?.resizedImageURL(256) }
            ImageCache.prefetch(urls: urls, maxPixelSize: 256, urgent: true)
        }
    }

    // MARK: - 长按菜单模型（统一轮）

    @MainActor
    private func plazaMenuModel(_ item: DiscoverViewModel.Item) -> CollectionMenuModel {
        switch item {
        case .playlist(let playlist):
            return .lxPlaylist(playlist)
        case .toplist(let toplist):
            return .toplist(toplist)
        }
    }

    private func netEaseArtistMenuModel(_ artist: ArtistSummary) -> ArtistMenuModel {
        ArtistMenuModel(
            name: artist.name,
            avatarURL: artist.picUrl?.resizedImageURL(256),
            destination: .artist(artist.id, seedName: artist.name, seedAvatarURL: artist.picUrl?.resizedImageURL(512)),
            platform: .wy,
            artistID: String(artist.id),
            isFollowed: {
                OfficialCollectionsService.entityDisplayCollected(
                    kind: .artist, platform: .wy, providerID: String(artist.id),
                    officialState: artist.followed)
            },
            toggleFollow: {
                let target = !OfficialCollectionsService.entityDisplayCollected(
                    kind: .artist, platform: .wy, providerID: String(artist.id),
                    officialState: artist.followed)
                OfficialCollectionsService.setEntityCollected(
                    kind: .artist, platform: .wy, providerID: String(artist.id),
                    name: artist.name, coverURL: artist.picUrl,
                    subtitle: LXCatalogPlatform.wy.displayName, collected: target)
            },
            fetchHotTracks: {
                await ArtistHotTracks.fetch(
                    platform: .wy, name: artist.name, artistID: String(artist.id))
            },
            shareContent: OfficialShareLinkBuilder.artistContent(
                platform: .wy, id: String(artist.id), name: artist.name,
                coverURL: artist.picUrl?.resizedImageURL(512)),
            playSource: .artist(artist.id),
            playContext: .artist(id: artist.id, name: artist.name))
    }

    private func lxArtistMenuModel(
        _ artist: LXCatalogService.LXArtistSummary, destination: Destination
    ) -> ArtistMenuModel {
        let artistID = artist.id.isEmpty || artist.id.hasPrefix("name:") ? nil : artist.id
        let providerID = artistID ?? "name:\(artist.name)"
        return ArtistMenuModel(
            name: artist.name,
            avatarURL: artist.avatarURL?.resizedImageURL(256),
            destination: destination,
            platform: artist.source,
            artistID: artistID,
            isFollowed: {
                OfficialCollectionsService.entityDisplayCollected(
                    kind: .artist, platform: artist.source, providerID: providerID,
                    officialState: nil)
            },
            toggleFollow: {
                let target = !OfficialCollectionsService.entityDisplayCollected(
                    kind: .artist, platform: artist.source, providerID: providerID,
                    officialState: nil)
                OfficialCollectionsService.setEntityCollected(
                    kind: .artist, platform: artist.source, providerID: providerID,
                    name: artist.name, coverURL: artist.avatarURL,
                    subtitle: artist.source.displayName, collected: target)
            },
            fetchHotTracks: {
                await ArtistHotTracks.fetch(
                    platform: artist.source, name: artist.name, artistID: artistID)
            },
            shareContent: OfficialShareLinkBuilder.artistContent(
                platform: artist.source, id: artistID ?? "", name: artist.name,
                coverURL: artist.avatarURL?.resizedImageURL(512)))
    }
}
struct ToplistGrid: View {
    let toplists: [ToplistItem]

    private static let officialIDs: Set<Int> = [19723756, 3779629, 2884035, 3778678]
    private static let officialNameKeywords = ["飙升榜", "新歌榜", "原创榜", "热歌榜"]

    private var official: [ToplistItem] {
        toplists.filter { item in
            Self.officialIDs.contains(item.id)
                || Self.officialNameKeywords.contains { item.name.contains($0) }
        }
    }

    private var global: [ToplistItem] {
        let officialIDs = Set(official.map(\.id))
        return toplists.filter { !officialIDs.contains($0.id) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.wide) {
            if !official.isEmpty {
                section(title: "官方榜", items: official)
            }
            if !global.isEmpty {
                section(title: "全球榜", items: global)
            }
        }
    }

    private func section(title: String, items: [ToplistItem]) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xxl) {
            HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.md) {
                Text(title)
                    .font(AppFont.font(size: 20, weight: .bold))
                Text("\(items.count)")
                    .font(AppFont.font(size: 13))
                    .foregroundStyle(.secondary)
                Spacer()
            }

            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 160, maximum: 220), spacing: Theme.Spacing.page)],
                alignment: .leading, spacing: Theme.Spacing.section
            ) {
                ForEach(items) { toplist in
                    ToplistCard(toplist: toplist)
                }
            }
        }
    }
}

private struct ToplistCard: View {
    let toplist: ToplistItem

    var body: some View {
        NavigationLink(value: Destination.toplist(toplist.id)) {
            VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                GeometryReader { geometry in
                    CachedAsyncImage(url: toplist.coverImgUrl?.resizedImageURL(384))
                        .frame(width: geometry.size.width, height: geometry.size.width)
                        .clipped()
                }
                .aspectRatio(1, contentMode: .fit)
                .libraryZoomSource(Destination.toplist(toplist.id).zoomSourceID)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.8)
                )

                Text(toplist.name)
                    .font(AppFont.font(size: 14, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                if let frequency = toplist.updateFrequency, !frequency.isEmpty {
                    Text(frequency)
                        .font(AppFont.font(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                if !toplist.tracks.isEmpty {
                    VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                        ForEach(Array(toplist.tracks.prefix(3).enumerated()), id: \.offset) { i, preview in
                            Text("\(i + 1). \(preview.first) - \(preview.second)")
                                .font(AppFont.font(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .collectionContextMenu(.toplist(toplist))
    }
}

struct ToplistsView: View {
    @ObservedObject private var pluginManager = PluginManager.shared
    @State private var toplists: [ToplistItem] = []
    @State private var qqCharts: [LXPlaylistSummary] = []
    @State private var qishuiCharts: [LXPlaylistSummary] = []
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var hasLoaded = false
    @State private var pluginUnavailable = false

    var body: some View {
        ScrollView {
            VStack(spacing: Theme.Spacing.none) {
                // 加载/错误/空态兜底（#137 A11）：接口
                // 失败不再整页空白，错误态给重试入口。
                if !toplists.isEmpty || !qqCharts.isEmpty || !qishuiCharts.isEmpty {
                    VStack(alignment: .leading, spacing: Theme.Spacing.wide) {
                        if !toplists.isEmpty {
                            platformHeader("网易云音乐")
                            ToplistGrid(toplists: toplists)
                        }
                        if !qqCharts.isEmpty {
                            platformHeader("QQ 音乐")
                            lxChartGrid(qqCharts)
                        }
                        if !qishuiCharts.isEmpty {
                            platformHeader("汽水音乐")
                            lxChartGrid(qishuiCharts)
                        }
                    }
                    .padding(Theme.Layout.contentInset)
                } else if isLoading || !hasLoaded {
                    VStack(spacing: Theme.Spacing.xl) {
                        ProgressView()
                        Text("正在加载排行榜…")
                            .font(AppFont.font(.subheadline))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 300)
                } else if pluginUnavailable {
                    PlatformUnavailableView(platformName: "网易云音乐")
                        .frame(minHeight: 300)
                } else if let errorMessage {
                    ErrorStateView(message: errorMessage) {
                        Task { await loadToplists() }
                    }
                    .frame(minHeight: 300)
                } else {
                    EmptyStateView(icon: "chart.bar",
                                   title: "暂无排行榜",
                                   subtitle: "下拉刷新，或稍后再来看看")
                        .frame(minHeight: 300)
                }
                PlayerClearanceSpacer()
            }
        }
        .navigationTitle("排行榜")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task(id: "\(LXCatalogPlatform.wy.isPluginAvailable)-\(LXCatalogPlatform.tx.isPluginAvailable)-\(LXCatalogPlatform.qs.isPluginAvailable)-\(pluginManager.isBootstrapped)") {
            await loadToplists()
        }
        .refreshable { await loadToplists() }
    }

    private func platformHeader(_ title: String) -> some View {
        Text(title)
            .font(AppFont.font(size: 22, weight: .bold))
    }

    private func lxChartGrid(_ charts: [LXPlaylistSummary]) -> some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 160, maximum: 220), spacing: Theme.Spacing.page)],
            alignment: .leading, spacing: Theme.Spacing.section
        ) {
            ForEach(charts, id: \.compositeKey) { chart in
                NavigationLink(value: Destination.lxPlaylist(source: chart.source, id: chart.id)) {
                    VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                        CachedAsyncImage(url: chart.coverURL?.resizedImageURL(384)) { Color.secondary.opacity(0.15) }
                            .aspectRatio(1, contentMode: .fit)
                            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous))
                        Text(chart.name)
                            .font(AppFont.font(size: 14, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if chart.trackCount > 0 {
                            Text("\(chart.trackCount) 首")
                                .font(AppFont.font(size: 11))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    @MainActor
    private func loadToplists() async {
        // 无插件空态（阶段4）：不发请求、不报
        // 「暂无排行榜」；插件在场但榜单真空时
        // 保留「暂无排行榜」。
        guard PluginManager.shared.isBootstrapped else { return }
        pluginUnavailable = false
        isLoading = true
        errorMessage = nil
        async let qqTask = LXCatalogService.officialToplists(platform: .tx)
        async let qsTask = LXCatalogService.officialToplists(platform: .qs)
        qqCharts = await qqTask
        qishuiCharts = await qsTask
        guard LXCatalogPlatform.wy.isPluginAvailable else {
            pluginUnavailable = qqCharts.isEmpty && qishuiCharts.isEmpty
            toplists = []
            hasLoaded = true
            isLoading = false
            return
        }
        do {
            toplists = try await LXCatalogService.toplists(platform: .wy)
        } catch is CancellationError {
            isLoading = false
            return
        } catch {
            if Task.isCancelled {
                isLoading = false
                return
            }
            if let catalogError = error as? LXCatalogError,
               catalogError == .platformUnavailable,
               PluginManager.shared.isBootstrapped {
                pluginUnavailable = true
                toplists = []
            } else {
                errorMessage = error.localizedDescription
            }
        }
        hasLoaded = true
        isLoading = false
    }
}


/// 榜单缓存刷新观察拆分（#442 类型检查超时修复）：
/// 七路 onChange 从 DiscoverView.body 长链移出，
/// body 表达式分段推断。
private struct ChartCacheRefreshModifier: ViewModifier {
    let wyToplists: [ToplistItem]
    let wyPreviews: [Int: [Track]]
    let txToplists: [LXPlaylistSummary]
    let txPreviews: [String: [Track]]
    let qsToplists: [LXPlaylistSummary]
    let qsPreviews: [String: [Track]]
    let playlistKeys: Set<String>
    let refresh: () -> Void

    func body(content: Content) -> some View {
        content
            .onChange(of: wyToplists) { _, _ in refresh() }
            .onChange(of: wyPreviews) { _, _ in refresh() }
            .onChange(of: txToplists) { _, _ in refresh() }
            .onChange(of: txPreviews) { _, _ in refresh() }
            .onChange(of: qsToplists) { _, _ in refresh() }
            .onChange(of: qsPreviews) { _, _ in refresh() }
            .onChange(of: playlistKeys) { _, _ in refresh() }
    }
}

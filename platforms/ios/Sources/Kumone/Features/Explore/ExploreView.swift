import SwiftUI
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
/// 其余走 playlist/list 的 cat 分类；其他平台走 Echo 现有
/// 接口层（各平台推荐、官方榜、歌单搜索）；汽水没有歌单
/// 广场，曲风分类直接出歌曲列表。
@MainActor
final class DiscoverViewModel: ObservableObject {
    static let shared = DiscoverViewModel()

    static let categories = [
        "推荐歌单", "排行榜", "精品歌单", "全部", "华语", "欧美", "流行",
        "摇滚", "民谣", "电子", "轻音乐", "影视原声", "ACG",
    ]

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
    }

    @Published var platform: LXCatalogPlatform = .wy
    @Published var category = "推荐歌单"
    @Published var items: [Item] = []
    /// 汽水曲风分类的歌曲结果（没有歌单广场时出歌曲）。
    @Published var tracks: [Track] = []
    @Published var phase: Phase = .loading
    /// 每次新数据落地递增：视图据此做淡入过渡，保证刷新后
    /// 内容变化肉眼可见，而不是瞬间替换看不出动静。
    @Published var contentGeneration = 0
    /// 下拉刷新进行中（新数据未落地）：旧内容原样保留
    /// （#123 不再整页灰化），转圈持续到 refresh() 真正
    /// await 到数据才停。
    @Published var isRefreshing = false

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
        var qishuiOffset = 0
        /// 本轮换周期内已展示过的 id：刷新优先取没出现过的，
        /// 连刷多轮尽量不重叠；周期回绕后重置。
        var shownItemIDs: Set<String> = []
        var previousItemIDs: Set<String> = []
        var shownTrackIDs: Set<String> = []
        var previousTrackIDs: Set<String> = []
        /// 本次取数是否已回绕到新周期（池子/窗口到头）。
        var cycleReset = false
    }

    private var rotationByKey: [String: RotationState] = [:]
    private var cache: [String: [Item]] = [:]
    private var trackCache: [String: [Track]] = [:]
    private var loadTask: Task<Void, Never>?
    private var requestGeneration = 0
    /// 正在执行的 load 的 generation：.task 与 loadTask 两条入口
    /// 同代只放行一个，避免先完成者清掉加载态、后完成者覆盖，
    /// 造成「失败→成功」的闪烁。
    private var inFlightGeneration: Int?
    /// 当前展示内容对应的 cacheKey（MeloX 的 loadedCategory）。
    private var loadedKey: String?
    private var lastHomeKey: String?

    private func cacheKey(_ category: String) -> String {
        "\(platform.rawValue)|\(category)"
    }

    /// 发现页跟随首页选的平台（与原精选页一致）：首页平台
    /// 变了才同步，不在每次出现时冲掉本页选的分类。
    func followHome(platform: LXCatalogPlatform, mode: String) {
        let key = "\(mode)-\(platform.rawValue)"
        guard key != lastHomeKey else { return }
        lastHomeKey = key
        guard platform != self.platform else { return }
        self.platform = platform
        requestGeneration += 1
        loadTask?.cancel()
        // 同步进入加载态（MeloX selectCategory 的做法）：先置
        // isLoading=false 再等 Task 置 true 会闪一帧「暂无歌单」。
        if let cached = cache[cacheKey(category)] {
            items = cached
            tracks = trackCache[cacheKey(category)] ?? []
            loadedKey = cacheKey(category)
            phase = .loaded
            contentGeneration += 1
            // 切平台后广场真重拉最新（#123）：先呈现该平台
            // 缓存（不闪旧平台数据），后台重验证拉官方最新
            // 第一页，落地后替换；失败保留缓存内容。
            let target = category
            loadTask = Task { await load(category: target, force: true) }
            return
        }
        items = []
        tracks = []
        loadedKey = nil
        phase = .loading
        loadTask = Task { await load(category: category) }
    }

    func select(_ newCategory: String) {
        guard newCategory != category else { return }
        category = newCategory
        requestGeneration += 1
        loadTask?.cancel()
        if let cached = cache[cacheKey(newCategory)] {
            items = cached
            tracks = trackCache[cacheKey(newCategory)] ?? []
            loadedKey = cacheKey(newCategory)
            phase = .loaded
            contentGeneration += 1
            // 切分类同口径后台重验证（#123）：缓存先上屏，
            // 官方最新第一页落地后替换，失败保留缓存。
            loadTask = Task { await load(category: newCategory, force: true) }
            return
        }
        items = []
        tracks = []
        loadedKey = nil
        phase = .loading
        loadTask = Task { await load(category: newCategory) }
    }

    func refresh() async {
        cache[cacheKey(category)] = nil
        trackCache[cacheKey(category)] = nil
        requestGeneration += 1
        loadTask?.cancel()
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
        phase = .loading
        loadTask = Task { await load(category: category, force: true, rotating: true) }
    }

    func load(category requested: String, force: Bool = false, rotating: Bool = false) async {
        let key = cacheKey(requested)
        if !force {
            // 已在展示这一分类的结果时直接返回（MeloX 的
            // loadedCategory 短路），避免 .task 重入重复请求。
            if loadedKey == key, phase != .loading { return }
            if let cached = cache[key] {
                items = cached
                tracks = trackCache[key] ?? []
                loadedKey = key
                phase = .loaded
                contentGeneration += 1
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
                    if newItems.count > 1, newItems.map(\.id) == items.map(\.id) {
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
                // 空结果不进缓存：偶发空包不该在切回来时继续
                // 冒充「暂无歌单」，下次进入会重新请求。
                if !newItems.isEmpty || !newTracks.isEmpty {
                    cache[key] = newItems
                    trackCache[key] = newTracks
                }
                let identical = newItems.map(\.id) == items.map(\.id)
                    && newTracks.map(\.id) == tracks.map(\.id)
                if identical, !rotating {
                    // 后台重验证结果与当前一致：不递增
                    // contentGeneration，避免网格重建闪烁。
                    loadedKey = key
                    phase = .loaded
                    return
                }
                // 数据替换带动画落地：卡片淡入/移位，刷新结果
                // 一眼可见；排行榜内容本就稳定时靠淡入+提示反馈。
                withAnimation(.easeInOut(duration: 0.35)) {
                    items = newItems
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
                lastError = error
                // A 405 means the server asked for a pause: retrying
                // inside the window only extends it. Stop here and
                // let the failure state (or the kept content) stand;
                // the transport gate holds later requests back.
                if NeteaseAPI.isRateLimited(error) { break }
            }
        }

        guard generation == requestGeneration, category == requested else { return }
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

    /// 失败文案带服务端 code/message，不再只报笼统描述。
    private static func failureMessage(for error: Error?) -> String {
        guard let error else { return "加载失败，请稍后重试" }
        if let apiError = error as? NeteaseAPIError {
            switch apiError {
            case .business(let code, let message):
                if let message, !message.isEmpty {
                    return "加载失败（\(code)）：\(message)"
                }
                return "加载失败（接口错误 \(code)）"
            case .http(let status):
                return "加载失败（网络错误 \(status)）"
            case .needLogin:
                return "需要登录后查看"
            case .emptyResponse(let status):
                return "加载失败（服务器返回空数据 \(status)），请重试"
            case .decoding:
                return "加载失败（数据解析失败），请重试"
            }
        }
        if let urlError = error as? URLError {
            return "加载失败（\(urlError.code.rawValue)）：\(urlError.localizedDescription)"
        }
        return "加载失败：\(error.localizedDescription)"
    }

    private func fetch(category: String, rotating: Bool) async throws
        -> (items: [Item], tracks: [Track], nextRotation: RotationState?) {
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
        -> (items: [Item], tracks: [Track], nextRotation: RotationState?) {
        let effectiveGeneration = rotating ? state.generation + 1 : state.generation
        var next = state
        next.generation = effectiveGeneration
        switch category {
        case "推荐歌单":
            if effectiveGeneration == 0 {
                let playlists = try await NeteaseAPI.personalizedPlaylists(
                    limit: 50, bypassCache: rotating)
                LXCatalogService.logSection(.wy, page: "发现", section: "推荐歌单",
                    endpoint: "/api/personalized/playlist", count: playlists.count)
                return (playlists.map { Item.playlist(Self.summary(from: $0)) }, [], next)
            }
            let pool = try await NeteaseAPI.personalizedPlaylists(
                limit: 100, bypassCache: true)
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
            return (Array(picked.prefix(50)), [], next)
        case "排行榜":
            let toplists = try await NeteaseAPI.toplists(bypassCache: rotating)
            LXCatalogService.logSection(.wy, page: "发现", section: "排行榜",
                endpoint: "/api/toplist", count: toplists.count)
            return (toplists.map(Item.toplist), [], next)
        case "精品歌单":
            // 精品官方按更新时间倒序：刷新回到第一批（游标
            // 归零）取最新更新的精品，新的在上（#123）；非刷新
            // 重载用当前展示批的游标，保持内容稳定。
            let before = rotating ? 0 : state.highQualityBefore
            let response = try await NeteaseAPI.highQualityPlaylists(
                category: "全部", limit: 50, before: before, bypassCache: rotating)
            next.highQualityBefore = before
            next.cycleReset = false
            if response.more == true, let lasttime = response.lasttime, lasttime > 0 {
                next.highQualityNextBefore = lasttime
            } else {
                next.highQualityNextBefore = 0
            }
            LXCatalogService.logSection(.wy, page: "发现", section: "精品歌单",
                endpoint: "/api/playlist/highquality/list(lasttime=\(before))",
                count: response.playlists.count)
            return (response.playlists.map { Item.playlist(Self.summary(from: $0)) }, [], next)
        default:
            // 分类广场走官方最新排序（order=new）：刷新真重拉
            // 第一页，最新更新的歌单在上（#123）；不再用最热
            // 排序 + offset 深挖旧批。
            var response = try await NeteaseAPI.topPlaylists(
                category: category, order: "new", limit: 50, offset: 0,
                bypassCache: rotating)
            var effectiveOrder = "new"
            if response.playlists.isEmpty {
                // 最新路线偶发回空时回退最热保数据（#125）：
                // 广场不能因排序参数问题整页空白；回退只在本
                // 次取数生效，下次刷新仍先试最新。
                response = try await NeteaseAPI.topPlaylists(
                    category: category, order: "hot", limit: 50, offset: 0,
                    bypassCache: rotating)
                effectiveOrder = "hot（new 回空兜底）"
            }
            next.topOffset = 0
            next.topTotal = response.total ?? state.topTotal
            next.cycleReset = false
            LXCatalogService.logSection(.wy, page: "发现", section: "分类歌单·\(category)",
                endpoint: "/api/playlist/list(cat=\(category),order=\(effectiveOrder),offset=0)",
                count: response.playlists.count)
            return (response.playlists.map { Item.playlist(Self.summary(from: $0)) }, [], next)
        }
    }

    private static func summary(from playlist: PlaylistSummary) -> LXPlaylistSummary {
        LXPlaylistSummary(id: String(playlist.id), name: playlist.name, coverURL: playlist.coverURL,
                          playCount: playlist.playCount, trackCount: playlist.trackCount,
                          description: playlist.copywriter, author: playlist.creator?.nickname,
                          source: .wy)
    }

    private func fetchRecommended(rotating: Bool, state: RotationState) async throws
        -> (items: [Item], tracks: [Track], nextRotation: RotationState?) {
        // 空结果的重试统一在 load() 里做，这里只取一次。
        // 刷新时把轮换代次传给目录层：官方广场分页/官方日推
        // 窗口/汽水场景都按代次推进，连刷不重复同一批。
        var next = state
        next.generation = rotating ? state.generation + 1 : state.generation
        // 广场推荐走官方最新排序第一页（#123）：QQ order=2、
        // 酷狗 t=7，刷新真重拉、新的在上；汽水场景卡保持
        // 官方顺序，推荐流走 fresh。
        let content = await LXCatalogService.recommendedContent(
            platform: platform, limit: 30, variety: rotating, generation: next.generation,
            preferNewest: true)
        if content.playlists.isEmpty, platform == .sd {
            let feed = (try? await QishuiCatalogService.feed(
                preference: rotating ? "fresh" : nil, limit: 30,
                sessionCount: next.generation + 1)) ?? []
            return ([], feed.isEmpty ? content.tracks : feed, next)
        }
        let playlists = content.playlists
        LXCatalogService.logSection(platform, page: "发现", section: "推荐歌单",
            endpoint: platform == .sd ? "/luna/pc/feed/mode"
                : platform == .tx ? "playlist.PlayListPlazaServer/get_playlist_by_tag(order=2,page=1)"
                : "yueku/v9/special/getSpecial(t=7,p=1)",
            count: playlists.count)
        return (playlists.map(Item.playlist), [], next)
    }

    private func fetchToplists(rotating: Bool, state: RotationState) async throws
        -> (items: [Item], tracks: [Track], nextRotation: RotationState?) {
        // 刷新时绕过榜单列表缓存真发请求；榜单列表本身更新
        // 慢，内容不变属官方行为（榜单歌曲在详情页实时拉）。
        let charts = await LXCatalogService.officialToplists(platform: platform, fresh: rotating)
        var next = state
        next.generation = rotating ? state.generation + 1 : state.generation
        return (charts.map(Item.playlist), [], next)
    }

    private func fetchFeatured(rotating: Bool, state: RotationState) async throws
        -> (items: [Item], tracks: [Track], nextRotation: RotationState?) {
        if platform == .sd {
            // 汽水没有精品歌单广场：精品位用官方发现页热歌
            // （discover_top_song_list），保持官方顺序，刷新
            // 真重拉第一批（#123），不再窗口轮换到旧批。
            var next = state
            next.generation = rotating ? state.generation + 1 : state.generation
            let pool = await QishuiCatalogService.discoverTopTracks(limit: 90)
            if pool.isEmpty {
                return try await fetchGenre(keyword: "精品", rotating: rotating, state: state)
            }
            let windowed = Array(pool.prefix(30))
            next.cycleReset = false
            LXCatalogService.logSection(.sd, page: "发现", section: "精品歌单",
                endpoint: "/luna/pc/discover(discover_top_song_list)", count: windowed.count)
            return ([], windowed, next)
        }
        // QQ/酷狗没有网易云式精品歌单官方分类：精品位派生自
        // 官方歌单广场最新排序第一页（#123），刷新真重拉、
        // 新的在上，不再分页轮换到旧批。
        let sorted = try await LXCatalogService.sortedSonglists(
            platform: platform, category: "最新", page: 1, limit: 30,
            preferNewest: true)
        var next = state
        next.generation = rotating ? state.generation + 1 : state.generation
        next.lxPage = 1
        next.cycleReset = false
        LXCatalogService.logSection(platform, page: "发现", section: "精品歌单",
            endpoint: platform == .tx
                ? "playlist.PlayListPlazaServer/get_playlist_by_tag(order=2,page=1)"
                : "yueku/v9/special/getSpecial(t=7,p=1)",
            count: sorted.count)
        return (sorted.map(Item.playlist), [], next)
    }

    private func fetchGenre(keyword: String, rotating: Bool, state: RotationState) async throws
        -> (items: [Item], tracks: [Track], nextRotation: RotationState?) {
        var next = state
        next.generation = rotating ? state.generation + 1 : state.generation
        if platform == .sd {
            // 汽水曲风走官方搜索：刷新真重拉第一批（#123），
            // 不再 offset 轮换到旧批。
            // 失败上抛走 load() 的重试/失败提示，不吞成空列表
            // 静默冒充「暂无内容」（#125）。
            let songs = try await QishuiCatalogService.search(
                keyword, limit: 30, offset: 0)
            next.qishuiOffset = 0
            next.cycleReset = false
            LXCatalogService.logSection(.sd, page: "发现", section: "分类歌曲·\(keyword)",
                endpoint: "/luna/pc/search/track(q=\(keyword),cursor=0)", count: songs.count)
            return ([], songs, next)
        }
        // 曲风分类走官方分类数据最新排序（#123）：QQ 按官方
        // 歌单标签走广场 order=2（tagSonglists，标签缺失时
        // 退回官方搜索），酷狗走官方歌单搜索第一页。首屏
        // 合并前两页（官方序不变），刷新真重拉第一页。
        if !rotating, state.generation == 0 {
            var merged: [LXPlaylistSummary] = []
            var seen = Set<String>()
            for page in 1...2 {
                let batch = try await LXCatalogService.tagSonglists(
                    platform: platform, category: keyword, page: page, limit: 30,
                    preferNewest: true)
                for playlist in batch where seen.insert("\(playlist.source.rawValue)|\(playlist.id)").inserted {
                    merged.append(playlist)
                }
                if batch.count < 30 { break }
            }
            LXCatalogService.logSection(platform, page: "发现", section: "分类歌单·\(keyword)",
                endpoint: platform == .tx ? "QQ 分类歌单（标签广场优先，实际路线见目录层日志）" : "酷狗分类歌单（乐库广场分类优先，实际路线见目录层日志）",
                count: merged.count)
            return (merged.map(Item.playlist), [], next)
        }
        let batch = try await LXCatalogService.tagSonglists(
            platform: platform, category: keyword, page: 1, limit: 30,
            preferNewest: true)
        next.lxPage = 1
        next.cycleReset = false
        LXCatalogService.logSection(platform, page: "发现", section: "分类歌单·\(keyword)",
            endpoint: platform == .tx ? "QQ 分类歌单（标签广场优先，实际路线见目录层日志）" : "酷狗分类歌单（乐库广场分类优先，实际路线见目录层日志）",
            count: batch.count)
        return (batch.map(Item.playlist), [], next)
    }
}

struct DiscoverView: View {
    @StateObject private var model = DiscoverViewModel.shared
    @StateObject private var home = HomeViewModel.shared
    @EnvironmentObject private var settings: SettingsManager
    @EnvironmentObject private var account: AccountStore
    /// 播放状态只观察轻量快照（审计 #2）；动作走 shared。
    @ObservedObject private var playback = PlaybackSnapshot.shared
    @ObservedObject private var favorites = FavoritesStore.shared
    @ObservedObject private var cloudFavorites = CloudFavoriteStore.shared
    @ObservedObject private var pendingSync = PendingFavoriteSyncStore.shared
    /// 「减少建议」标记后发现页各区即时过滤（与推荐页同口径）。
    @ObservedObject private var notInterested = NotInterestedStore.shared

    /// 榜单派生缓存（审计 #4 口径）：数据变化时重算，
    /// body 不现算筛选。
    @State private var netEaseCharts: [ToplistItem] = []
    @State private var lxCharts: [LXPlaylistSummary] = []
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
    /// 动态加载代次：后完成的旧轮次不得覆盖新轮次结果。
    @State private var dynamicsGeneration = 0

    private var player: PlayerService { PlayerService.shared }
    private var isNetEaseCharts: Bool {
        home.activeMode == .netease || home.activePlatform == .wy
    }

    /// 首页数据是否仍在落地（核心区或补充区未跑完）：发现页
    /// 板块据此决定占位还是收起，避免数据到了才插入顶开
    /// 下方内容（#123）。
    private var homeDataPending: Bool {
        // 只认加载中/未开始为 pending：首页 .error 终态时
        // 板块收起，不让骨架永驻（#123 复核修正）。
        home.state == .loading || home.state == .idle
            || home.corePending || home.deferredPending
    }

    private var chartsPending: Bool { !sectionsMounted || homeDataPending }
    private var newReleasesPending: Bool { !sectionsMounted || homeDataPending }
    private var hotArtistsPending: Bool { !sectionsMounted || homeDataPending }

    /// 与真实板块等高的占位（#123）：标题用真实文案，内容区
    /// 骨架高度与真实板块一致，数据落地原地替换不跳动。
    private func shelfPlaceholder(title: LocalizedStringKey, contentHeight: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HomeSectionHeader(title: title)
            SkeletonView(cornerRadius: Theme.Radius.standard)
                .frame(height: contentHeight - 8)
                .padding(.horizontal, Theme.Layout.contentInset)
                .padding(.vertical, 4)
        }
    }

    private var chartsPlaceholder: some View {
        VStack(alignment: .leading, spacing: 4) {
            HomeSectionHeader(title: "排行榜")
            SkeletonView(cornerRadius: Theme.Radius.standard)
                .frame(height: 240)
                .padding(.horizontal, Theme.Layout.contentInset)
                .padding(.vertical, 4)
        }
    }

    private var plazaPlaceholder: some View {
        VStack(alignment: .leading, spacing: 12) {
            HomeSectionHeader(title: "歌单广场")
            HStack(spacing: 8) {
                ForEach(0..<4, id: \.self) { _ in
                    SkeletonView(cornerRadius: 17)
                        .frame(width: 64, height: 34)
                }
            }
            .padding(.horizontal, Theme.Layout.contentInset)
            .padding(.vertical, 2)
            SkeletonView(cornerRadius: Theme.Radius.standard)
                .frame(height: 200)
                .padding(.horizontal, Theme.Layout.contentInset)
        }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                dynamicsSection
                    .padding(.top, 6)

                // 板块占位与真实板块等高（#123）：数据逐区
                // 落地时原地替换，不再插入顶开下方内容。
                if hasCharts, sectionsMounted {
                    chartsSection
                        .padding(.top, 18)
                } else if chartsPending {
                    chartsPlaceholder
                        .padding(.top, 18)
                }

                if hasNewReleases, sectionsMounted {
                    newReleasesSection
                        .padding(.top, 18)
                } else if newReleasesPending {
                    shelfPlaceholder(title: "新歌首发", contentHeight: 204)
                        .padding(.top, 18)
                }

                // 热门歌手在歌单广场上方（#125 用户定版）：
                // 动态→排行榜→新歌首发→热门歌手→歌单广场。
                if hasHotArtists, sectionsMounted {
                    hotArtistsSection
                        .padding(.top, 18)
                } else if hotArtistsPending {
                    shelfPlaceholder(title: "热门歌手", contentHeight: 116)
                        .padding(.top, 18)
                }

                if sectionsMounted {
                    plazaSection
                        .padding(.top, 18)
                } else {
                    plazaPlaceholder
                        .padding(.top, 18)
                }

                PlayerClearanceSpacer()
            }
            .padding(.bottom, 28)
        }
        // 自绘大标题头：标题贴状态栏下方，滚动折叠为居中小
        // 标题栏（折叠状态在修饰符子树内，本页 body 不随
        // 滚动帧重算）。
        .tabRootHeader(title: "发现")
        .refreshable {
            async let plaza: Void = model.refresh()
            await home.reload(loggedIn: account.isLoggedIn,
                              mode: settings.homeRecommendationMode,
                              platform: settings.homeRecommendationPlatform,
                              qishuiSessionRevision: 0)
            await plaza
            await loadDynamics(force: true)
        }
        .task(id: "\(settings.homeRecommendationMode.rawValue)-\(settings.homeRecommendationPlatform.rawValue)") {
            // 首帧只渲染占位，下一帧挂载重板块（#123）：
            // 切 tab 时旧页即时让位，不等整页构建。
            await Task.yield()
            sectionsMounted = true
            model.followHome(platform: settings.homeRecommendationPlatform,
                             mode: settings.homeRecommendationMode.rawValue)
            async let plaza: Void = model.load(category: model.category)
            await home.load(loggedIn: account.isLoggedIn,
                            mode: settings.homeRecommendationMode,
                            platform: settings.homeRecommendationPlatform,
                            qishuiSessionRevision: 0)
            await plaza
            refreshChartCaches()
            refreshFavoriteSnapshots()
            await loadDynamics()
        }
        .onChange(of: home.toplists) { _, _ in refreshChartCaches() }
        .onChange(of: home.chartPreviews) { _, _ in refreshChartCaches() }
        .onChange(of: home.lxToplists) { _, _ in refreshChartCaches() }
        .onChange(of: home.lxChartPreviews) { _, _ in refreshChartCaches() }
        .onChange(of: notInterested.playlistKeys) { _, _ in refreshChartCaches() }
        .onChange(of: model.contentGeneration) { _, _ in
            refreshFavoriteSnapshots()
            prefetchPlazaCovers()
        }
        .onChange(of: favorites.tracks) { _, _ in refreshFavoriteSnapshots() }
        .onChange(of: cloudFavorites.keys) { _, _ in refreshFavoriteSnapshots() }
        .onChange(of: pendingSync.entries.map { "\($0.entityKey)|\($0.liked)" }) { _, _ in
            refreshFavoriteSnapshots()
        }
    }

    // MARK: - 官方各平台音乐动态

    /// 动态条目：四平台官方新专辑/新歌混合流（#121 定版，
    /// 取代本周热议大卡）。数据全部来自各平台官方接口，
    /// 取不到的平台不出现、不编造。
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
        /// 四平台源头封面均为 String?（AlbumSummary.picUrl /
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

    private var filteredDynamics: [MusicDynamicItem] {
        dynamics.filter { item in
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

    private var dynamicsSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            HomeSectionHeader(title: "官方音乐动态")
            if !dynamicsLoaded {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("正在获取各平台动态")
                        .font(AppFont.font(size: 13))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .aspectRatio(1.77, contentMode: .fit)
                .containerRelativeFrame(.horizontal) { length, _ in
                    min(max(length - Theme.Layout.contentInset * 2 - 20, 0), 560)
                }
                .padding(.leading, Theme.Layout.contentInset)
                .padding(.vertical, 4)
            } else if filteredDynamics.isEmpty {
                Text("暂时没有获取到各平台的新歌与新专辑动态")
                    .font(AppFont.font(size: 13))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .aspectRatio(1.77, contentMode: .fit)
                    .containerRelativeFrame(.horizontal) { length, _ in
                        min(max(length - Theme.Layout.contentInset * 2 - 20, 0), 560)
                    }
                    .padding(.leading, Theme.Layout.contentInset)
                    .padding(.vertical, 4)
            } else {
                dynamicsRail
            }
        }
    }

    /// 动态横幅轨（#122）：一卡近一屏宽、下一卡露边，
    /// 横滑吸附对齐；卡高由卡面 1.77:1 宽高比决定。
    /// 边距走 contentMargins：每卡吸附后左距恒为 contentInset。
    private var dynamicsRail: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: 12) {
                ForEach(filteredDynamics) { item in
                    dynamicCard(item)
                }
            }
            .scrollTargetLayout()
            .padding(.vertical, 4)
        }
        .scrollTargetBehavior(.viewAligned)
        .contentMargins(.horizontal, Theme.Layout.contentInset, for: .scrollContent)
        .compatScrollClipDisabled()
    }

    @ViewBuilder
    private func dynamicCard(_ item: MusicDynamicItem) -> some View {
        let body = DynamicCardBody(item: item)
        Group {
            if let destination = item.destination {
                NavigationLink(value: destination) { body }
                    .buttonStyle(.plain)
            } else if let track = item.track {
                Button {
                    player.play(tracks: filteredDynamics.compactMap(\.track),
                                source: .none, startAt: track, context: nil)
                } label: { body }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(verbatim: "播放 \(item.title)"))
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
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.title)
                            .font(AppFont.font(size: 17, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        HStack(spacing: 5) {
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
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    PlatformGlyph(platform: item.platform, size: 18)
                        .foregroundStyle(.white)
                        .padding(6)
                        .background(.black.opacity(0.35), in: Circle())
                        .padding(10)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                }
                .frame(width: geometry.size.width, height: geometry.size.height)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(.white.opacity(0.12), lineWidth: 0.5)
                )
                .contentShape(Rectangle())
                .shadow(color: .black.opacity(0.14), radius: 8, y: 3)
            }
            .aspectRatio(1.77, contentMode: .fit)
            .containerRelativeFrame(.horizontal) { length, _ in
                // length 已扣除轨的 contentMargins，再留 20pt 给下一卡露边。
                min(max(length - 20, 0), 560)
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
        async let netEaseAlbumsTask: [AlbumSummary]? = try? await NeteaseAPI.newAlbums(limit: 8)
        async let netEaseSongsTask: [Track]? = try? await NeteaseAPI.personalizedNewSongs(limit: 8)
        async let qqAlbumsTask = LXCatalogService.newAlbums(platform: .tx, limit: 8)
        async let qqSongsTask = Self.newChartSongs(platform: .tx)
        async let kgSongsTask = Self.newChartSongs(platform: .kg)
        async let sdSongsTask = Self.newChartSongs(platform: .sd)
        let netEaseAlbumsResult = await netEaseAlbumsTask
        let netEaseSongsResult = await netEaseSongsTask
        let qqAlbums = await qqAlbumsTask
        let qqSongs = await qqSongsTask
        let kgSongs = await kgSongsTask
        let sdSongs = await sdSongsTask
        guard generation == dynamicsGeneration else { return }
        let netEaseAlbums = netEaseAlbumsResult ?? []
        let netEaseSongs = netEaseSongsResult ?? []
        // 网易云任一路抛错且本轮无新条目即算该平台失败
        // （单路失败不整平台清空）；QQ/酷狗/汽水接口不抛
        // 错、空即失败（无动态的平台旧条目为空，保留逻辑
        // 自然不出现）。
        let wyAnySourceFailed = netEaseAlbumsResult == nil || netEaseSongsResult == nil
        let wySucceeded = !wyAnySourceFailed
            || !netEaseAlbums.isEmpty || !netEaseSongs.isEmpty
        let txSucceeded = !qqAlbums.isEmpty || !qqSongs.isEmpty
        let kgSucceeded = !kgSongs.isEmpty
        let sdSucceeded = !sdSongs.isEmpty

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
        let kgItems = kgSongs.map { track in
            MusicDynamicItem(
                id: "kg-song-\(track.playbackKey)", platform: .kg, kind: .song,
                title: track.name, subtitle: track.artistNames,
                coverURL: track.album.picUrl, timeText: nil,
                destination: TrackMenuDestinations.albumDestination(for: track),
                track: track, menu: .track(track))
        }
        let sdItems = sdSongs.map { track in
            MusicDynamicItem(
                id: "sd-song-\(track.playbackKey)", platform: .sd, kind: .song,
                title: track.name, subtitle: track.artistNames,
                coverURL: track.album.picUrl, timeText: nil,
                destination: TrackMenuDestinations.albumDestination(for: track),
                track: track, menu: .track(track))
        }
        // 逐平台独立落地：本轮失败的平台保留其已有条目，
        // 成功平台用新数据替换；记录保留了旧条目的平台
        // 用于刷新提示。
        var retainedPlatforms: [LXCatalogPlatform] = []
        func resolved(_ fresh: [MusicDynamicItem], platform: LXCatalogPlatform,
                      succeeded: Bool) -> [MusicDynamicItem] {
            if succeeded { return fresh }
            let kept = dynamics.filter { $0.platform == platform }
            if !kept.isEmpty { retainedPlatforms.append(platform) }
            return kept
        }
        let resolvedWY = resolved(wyItems, platform: .wy, succeeded: wySucceeded)
        let resolvedTX = resolved(txItems, platform: .tx, succeeded: txSucceeded)
        let resolvedKG = resolved(kgItems, platform: .kg, succeeded: kgSucceeded)
        let resolvedSD = resolved(sdItems, platform: .sd, succeeded: sdSucceeded)

        // 四平台轮转混合：每轮各平台取一条，卡上平台标识
        // 区分来源。
        var merged: [MusicDynamicItem] = []
        var queues = [resolvedWY, resolvedTX, resolvedKG, resolvedSD]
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
            // 全平台本轮无数据：保留旧动态，不闪空态。
            dynamicsLoaded = true
            if force {
                FeedbackCenter.shared.show("动态刷新失败，已保留原动态", kind: .failure)
            }
            return
        }
        dynamics = merged
        dynamicsLoaded = true
        if force, hadDynamics, !retainedPlatforms.isEmpty {
            FeedbackCenter.shared.show("部分平台动态刷新失败，已保留原动态", kind: .info)
        }
        ImageCache.prefetch(urls: merged.prefix(12).compactMap { $0.coverURL?.resizedImageURL(1024) },
                            maxPixelSize: 1024)
    }

    /// 官方新歌榜前 8 首（QQ/酷狗/汽水的新歌动态来源，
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
        isNetEaseCharts ? !netEaseCharts.isEmpty : !lxCharts.isEmpty
    }

    private var chartsSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            HomeSectionHeader(title: "排行榜") {
                if isNetEaseCharts {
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
            // 前三名直接排在页面背景上。
            GeometryReader { geometry in
                let columnWidth = geometry.size.width * 0.86
                if #available(iOS 17.0, macOS 14.0, *) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        chartCardStack(columnWidth: columnWidth).scrollTargetLayout()
                    }
                    .scrollTargetBehavior(.viewAligned)
                    .compatScrollClipDisabled()
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        chartCardStack(columnWidth: columnWidth)
                    }
                    .compatScrollClipDisabled()
                }
            }
            .frame(height: 248)
        }
    }

    private func chartCardStack(columnWidth: CGFloat) -> some View {
        LazyHStack(alignment: .top, spacing: 12) {
            Color.clear.frame(width: max(0, Theme.Layout.contentInset - 12), height: 1)
            if isNetEaseCharts {
                ForEach(netEaseCharts) { chart in
                    netEaseChartCard(chart, width: columnWidth)
                }
            } else {
                ForEach(lxCharts) { chart in
                    lxChartCard(chart, width: columnWidth)
                }
            }
            Color.clear.frame(width: max(0, Theme.Layout.contentInset - 12), height: 1)
        }
        .frame(height: 248)
        .padding(.vertical, 4)
    }

    @MainActor
    private func netEaseChartCard(_ chart: ToplistItem, width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            NavigationLink(value: Destination.toplist(chart.id)) {
                HStack(spacing: 4) {
                    Text(chart.name)
                        .font(AppFont.font(size: 20, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.primary)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .collectionContextMenu(.toplist(chart))
            ForEach(Array((home.chartPreviews[chart.id] ?? []).prefix(3).enumerated()),
                    id: \.element.playbackKey) { index, track in
                RankedTrackRow(
                    track: track, rank: index + 1, coverSize: 48,
                    isCurrent: track.playbackKey == playback.currentKey,
                    isPlayingCurrent: track.playbackKey == playback.currentKey && playback.isPlaying
                ) {
                    playNetEaseChartTrack(chart: chart, track: track)
                }
                .equatable()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(width: width, alignment: .topLeading)
    }

    private func lxChartCard(_ chart: LXPlaylistSummary, width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            NavigationLink(value: Destination.lxPlaylist(source: chart.source, id: chart.id)) {
                HStack(spacing: 4) {
                    Text(chart.name)
                        .font(AppFont.font(size: 20, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.primary)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .collectionContextMenu(.lxPlaylist(chart))
            ForEach(Array((home.lxChartPreviews[chart.id] ?? []).prefix(3).enumerated()),
                    id: \.element.playbackKey) { index, track in
                RankedTrackRow(
                    track: track, rank: index + 1, coverSize: 48,
                    isCurrent: track.playbackKey == playback.currentKey,
                    isPlayingCurrent: track.playbackKey == playback.currentKey && playback.isPlaying
                ) {
                    playLXChartTrack(chart: chart, track: track)
                }
                .equatable()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(width: width, alignment: .topLeading)
    }

    private func refreshChartCaches() {
        let wanted: [Int] = [3_778_678, 19_723_756, 3_779_629]
        var charts = wanted.compactMap { id in home.officialCharts.first { $0.id == id } }
        if charts.isEmpty {
            charts = Array(home.officialCharts.prefix(3))
        }
        netEaseCharts = charts
        lxCharts = Array(home.lxOfficialCharts.prefix(3))
        prefetchChartCovers()
    }

    private func prefetchChartCovers() {
        var rowURLs: [URL] = []
        rowURLs += home.chartPreviews.values.flatMap { $0 }.prefix(9).compactMap { $0.album.picUrl?.resizedImageURL(256) }
        rowURLs += home.lxChartPreviews.values.flatMap { $0 }.prefix(9).compactMap { $0.album.picUrl?.resizedImageURL(256) }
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
        if let detail = try? await NeteaseAPI.playlistDetail(id: chart.id) {
            tracks = detail.playlist.tracks
            if tracks.isEmpty {
                let ids = detail.playlist.trackIds.map(\.id)
                tracks = (try? await NeteaseAPI.songDetails(ids: Array(ids.prefix(500))))?.songs ?? []
            }
        }
        if !tracks.isEmpty {
            chartFullTracks[chart.id] = tracks
        }
        return tracks.isEmpty ? (home.chartPreviews[chart.id] ?? []) : tracks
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
        if let detail = try? await LXCatalogService.toplistDetail(source: chart.source, id: bareID) {
            tracks = detail.tracks
        }
        if !tracks.isEmpty {
            lxChartFullTracks[chart.id] = tracks
        }
        return tracks.isEmpty ? (home.lxChartPreviews[chart.id] ?? []) : tracks
    }

    // MARK: - 新歌首发

    private var filteredNewAlbums: [AlbumSummary] {
        home.newAlbums.filter {
            !notInterested.isAlbumFiltered(platform: .wy, id: String($0.id))
        }
    }

    private var filteredLXNewAlbums: [LXCatalogService.LXAlbumSummary] {
        home.lxNewAlbums.filter { album in
            let id = album.id.isEmpty ? "name:\(album.name)" : album.id
            return !notInterested.isAlbumFiltered(platform: album.source, id: id)
        }
    }

    private var filteredLXNewSongs: [Track] {
        notInterested.filterTracks(home.lxNewSongs)
    }

    private var hasNewReleases: Bool {
        isNetEaseCharts
            ? !filteredNewAlbums.isEmpty
            : (!filteredLXNewAlbums.isEmpty || !filteredLXNewSongs.isEmpty)
    }

    private var newReleasesSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            HomeSectionHeader(title: "新歌首发")
            HorizontalShelfRow(rowHeight: 196) {
                if isNetEaseCharts {
                    ForEach(filteredNewAlbums) { album in
                        netEaseAlbumCard(album)
                    }
                } else if !filteredLXNewAlbums.isEmpty {
                    ForEach(filteredLXNewAlbums) { album in
                        lxAlbumCard(album)
                    }
                } else {
                    ForEach(filteredLXNewSongs, id: \.playbackKey) { track in
                        lxNewSongCard(track)
                    }
                }
            }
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
                    if let detail = try? await NeteaseAPI.album(id: album.id) {
                        player.play(tracks: detail.songs, source: .album(album.id),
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

    // MARK: - 歌单广场（分类原地切换）

    private var plazaSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HomeSectionHeader(title: "歌单广场") {
                if !filteredPlazaTracks.isEmpty {
                    Text("\(filteredPlazaTracks.count) 首")
                        .font(AppFont.font(.caption))
                        .foregroundStyle(.secondary)
                } else if !filteredPlazaItems.isEmpty {
                    Text("\(filteredPlazaItems.count) 个歌单")
                        .font(AppFont.font(.caption))
                        .foregroundStyle(.secondary)
                }
            }
            categoryChips
            plazaContent
        }
    }

    private var categoryChips: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(DiscoverViewModel.categories, id: \.self) { category in
                        let selected = category == model.category
                        Button {
                            Haptics.tap()
                            withAnimation(.spring(response: 0.35, dampingFraction: 0.9)) {
                                model.select(category)
                            }
                        } label: {
                            Text(category)
                                .font(AppFont.font(size: 14, weight: .semibold))
                                .foregroundStyle(selected ? Color.white : Color.primary.opacity(0.8))
                                .padding(.horizontal, 14)
                                .frame(height: 34)
                                .background(
                                    selected ? Theme.accent : Color.secondary.opacity(0.12),
                                    in: Capsule()
                                )
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .id(category)
                        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : [.isButton])
                    }
                }
                .padding(.horizontal, Theme.Layout.contentInset)
                .padding(.vertical, 2)
            }
            .onChange(of: model.category) { _, category in
                withAnimation(.spring(response: 0.4, dampingFraction: 0.9)) {
                    proxy.scrollTo(category, anchor: .center)
                }
            }
        }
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
            // 汽水曲风：没有歌单广场，直接出歌曲列表。
            // contentGeneration 变化时整块淡入，刷新结果可见；
            // 刷新进行中旧内容原样保留（#123 不整页灰化），
            // 只靠下拉转圈表示进行中。
            TrackListView(tracks: filteredPlazaTracks, showsSummary: false, showsBatchDownload: false,
                          localFavoriteKeys: localFavoriteKeys,
                          cloudFavoriteKeys: cloudFavoriteKeys)
                .padding(.horizontal, Theme.Layout.contentInset - 10)
                .id(model.contentGeneration)
                .transition(.opacity)
                .animation(.easeInOut(duration: 0.35), value: model.contentGeneration)
        } else if !filteredPlazaItems.isEmpty {
            CardGrid {
                ForEach(filteredPlazaItems) { item in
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
                }
            }
            .padding(.horizontal, Theme.Layout.contentInset)
            .id(model.contentGeneration)
            .transition(.opacity)
            .animation(.easeInOut(duration: 0.35), value: model.contentGeneration)

            if model.phase == .loading {
                ProgressView()
                    .frame(maxWidth: .infinity)
            }
        } else {
            switch model.phase {
            case .loading:
                ProgressView()
                    .frame(maxWidth: .infinity, minHeight: 200)
            case .failed(let message):
                ErrorStateView(message: message) {
                    model.retry()
                }
                .frame(minHeight: 200)
            case .loaded:
                VStack(spacing: 10) {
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
        ImageCache.prefetch(urls: model.items.prefix(12).compactMap(\.coverURL), maxPixelSize: 512)
    }

    // MARK: - 热门歌手

    private var hasHotArtists: Bool {
        isNetEaseCharts ? !home.topArtists.isEmpty : !home.lxHotArtists.isEmpty
    }

    private var hotArtistsSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            HomeSectionHeader(title: "热门歌手")
            HorizontalShelfRow(rowHeight: 108) {
                if isNetEaseCharts {
                    ForEach(home.topArtists) { artist in
                        NavigationLink(value: Destination.artist(artist.id)) {
                            ArtistCircleCell(
                                name: artist.name,
                                avatarURL: artist.picUrl?.resizedImageURL(256),
                                subtitle: artist.musicSize > 0 ? "\(artist.musicSize) 首歌曲" : nil,
                                zoomSourceID: Destination.artist(artist.id).zoomSourceID
                            )
                            .equatable()
                        }
                        .buttonStyle(.plain)
                        .artistContextMenu(netEaseArtistMenuModel(artist))
                    }
                } else {
                    ForEach(home.lxHotArtists) { artist in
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
                    }
                }
            }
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
            destination: .artist(artist.id),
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
        VStack(alignment: .leading, spacing: 28) {
            if !official.isEmpty {
                section(title: "官方榜", items: official)
            }
            if !global.isEmpty {
                section(title: "全球榜", items: global)
            }
        }
    }

    private func section(title: String, items: [ToplistItem]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(title)
                    .font(AppFont.font(size: 20, weight: .bold))
                Text("\(items.count)")
                    .font(AppFont.font(size: 13))
                    .foregroundStyle(.secondary)
                Spacer()
            }

            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 160, maximum: 220), spacing: 16)],
                alignment: .leading, spacing: 20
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
            VStack(alignment: .leading, spacing: 8) {
                GeometryReader { geometry in
                    CachedAsyncImage(url: toplist.coverImgUrl?.resizedImageURL(384))
                        .frame(width: geometry.size.width, height: geometry.size.width)
                        .clipped()
                }
                .aspectRatio(1, contentMode: .fit)
                .libraryZoomSource(Destination.toplist(toplist.id).zoomSourceID)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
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
                    VStack(alignment: .leading, spacing: 3) {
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
    @State private var toplists: [ToplistItem] = []

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                ToplistGrid(toplists: toplists)
                    .padding(Theme.Layout.contentInset)
                PlayerClearanceSpacer()
            }
        }
        .navigationTitle("排行榜")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task {
            if toplists.isEmpty {
                toplists = (try? await NeteaseAPI.toplists()) ?? []
            }
        }
    }
}

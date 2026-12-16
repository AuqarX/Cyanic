import Foundation
import Combine

/// 云端收藏索引：把各音乐平台账号里的歌单（「我喜欢的音乐」+ 自己收藏/创建的歌单）
/// 以及已经同步到本地的平台歌单汇总成一组歌曲 key，供歌曲列表显示红心。
/// 只用于界面标记，不参与播放。
@MainActor
final class CloudFavoriteStore: ObservableObject {
    static let shared = CloudFavoriteStore()

    @Published private(set) var keys: Set<String> = []

    private let storageKey = "moumusic.cloudFavorites.v1"
    private let refreshInterval: TimeInterval = 600
    private var lastRefreshAt: Date?
    private var isRefreshing = false
    /// 本次运行内已成功回读过的平台：星星状态只对这些平台
    /// 把 contains 当官方事实，未回读过的平台状态未知。
    private var loadedPlatforms: Set<LXCatalogPlatform> = []

    private init() {
        if let saved = UserDefaults.standard.stringArray(forKey: storageKey) {
            keys = Set(saved)
        }
    }

    func contains(_ track: Track) -> Bool {
        let key = Self.key(for: track)
        if keys.contains(key) { return true }
        // QQ 某些读路线只回数字 songId：以数字 ID 兜底匹配。
        if key.hasPrefix("tx|") {
            let numeric = track.sourceMetadata["id"] ?? (track.id > 0 ? String(track.id) : "")
            if !numeric.isEmpty, keys.contains("tx|id:\(numeric)") { return true }
        }
        return false
    }

    /// 显示口径的官方镜像命中：待删意图优先，官方列表
    /// 暂时还在也不许把红心顶回来。contains 本身保持
    /// 官方事实口径（写后回读验证用）。
    func displayContains(_ track: Track) -> Bool {
        if PendingFavoriteSyncStore.shared.intent(for: track) == false { return false }
        return contains(track)
    }

    /// 行已算好 playbackKey 时的 O(1) 显示口径：云端 key
    /// 由 playbackKey 直接派生（与 key(for:) 同源），省去
    /// 每行重复构造 playbackKey（拆分仍在派生内做）。
    func displayContains(playbackKey: String, track: Track) -> Bool {
        if PendingFavoriteSyncStore.shared.intent(playbackKey: playbackKey) == false {
            return false
        }
        let key = Self.key(playbackKey: playbackKey, hash: track.sourceMetadata["hash"])
        if keys.contains(key) { return true }
        if key.hasPrefix("tx|") {
            let numeric = track.sourceMetadata["id"] ?? (track.id > 0 ? String(track.id) : "")
            if !numeric.isEmpty, keys.contains("tx|id:\(numeric)") { return true }
        }
        return false
    }

    /// 该平台的官方喜欢索引是否已回读（本次运行刷新过，
    /// 或持久化索引里已有该平台的 key）。
    func hasLoaded(_ platform: LXCatalogPlatform) -> Bool {
        if loadedPlatforms.contains(platform) { return true }
        let prefix = "\(platform.rawValue)|"
        return keys.contains { $0.hasPrefix(prefix) }
    }

    /// 官方写入回读确认后，把单曲状态直接并入索引，
    /// 列表红心与星星立即跟随，不等下一轮全量刷新。
    func applyTrack(_ track: Track, liked: Bool) {
        let key = Self.key(for: track)
        if liked {
            keys.insert(key)
        } else {
            keys.remove(key)
        }
        UserDefaults.standard.set(Array(keys), forKey: storageKey)
    }

    /// 只回读一个平台的官方「我喜欢」并替换该平台的索引
    /// 分片（星星官方写入后的回读验证用）。回读失败时
    /// 抛错且不改索引，调用方据此判定写入未生效。
    func refreshPlatform(_ platform: LXCatalogPlatform) async throws {
        var collected = Set<String>()
        let readSucceeded: Bool
        switch platform {
        case .wy:
            await AccountStore.shared.refreshLibrary()
            await collectNetease(&collected)
            readSucceeded = true
        case .sd:
            guard QishuiSessionStore.shared.credential != nil else {
                throw OfficialCollectionsService.ServiceError.message("请先登录汽水音乐")
            }
            readSucceeded = await collectQishui(&collected)
        case .tx:
            guard QQMusicSessionStore.shared.isLoggedIn else {
                throw OfficialCollectionsService.ServiceError.message("请先登录 QQ 音乐")
            }
            // 抛错版带回真实 code（如 80105 的凭证提示），
            // 不吞成通用回读失败。
            collected = try await collectQQKeys()
            readSucceeded = true
        case .kg:
            guard KugouSessionStore.shared.isLoggedIn else {
                throw OfficialCollectionsService.ServiceError.message("请先登录酷狗音乐")
            }
            readSucceeded = await collectKugou(&collected)
        case .aggregate:
            return
        }
        guard readSucceeded else {
            throw OfficialCollectionsService.ServiceError.message("\(platform.displayName)收藏状态回读失败，请稍后重试")
        }
        let prefix = "\(platform.rawValue)|"
        keys = keys.filter { !$0.hasPrefix(prefix) }.union(collected)
        loadedPlatforms.insert(platform)
        UserDefaults.standard.set(Array(keys), forKey: storageKey)
        // 回读成功后重试该平台待同步收藏（静默）。
        Task { await PendingFavoriteSyncStore.shared.retry(platform: platform) }
    }

    /// 与 `Track.playbackKey` 同源，只保留「来源 + 平台 ID」，因此同一首歌在
    /// 不同歌单里名称带后缀（Live、伴奏版等）也能匹配上。
    static func key(for track: Track) -> String {
        key(playbackKey: track.playbackKey, hash: track.sourceMetadata["hash"])
    }

    static func key(playbackKey: String, hash: String?) -> String {
        let parts = playbackKey.split(separator: ":", maxSplits: 2,
                                      omittingEmptySubsequences: false)
        let source = parts.first.map(String.init) ?? ""
        // 酷狗同一首歌在不同接口里的 audio_id 可能缺失，hash 才是稳定标识。
        if source == "kg", let hash, !hash.isEmpty {
            return "kg|\(hash.lowercased())"
        }
        return parts.prefix(2).joined(separator: "|")
    }

    func refreshIfNeeded(force: Bool = false) async {
        guard !isRefreshing else { return }
        if !force, let lastRefreshAt,
           Date().timeIntervalSince(lastRefreshAt) < refreshInterval {
            // 回前台等轻触发：索引不刷新也重试待同步队列。
            Task { await PendingFavoriteSyncStore.shared.retryQueued() }
            return
        }
        isRefreshing = true
        defer { isRefreshing = false }

        var collected = Set<String>()
        var succeeded: Set<LXCatalogPlatform> = []

        // 这里只收集「我喜欢的音乐」里的歌曲。此前把账号里每个歌单的曲目都
        // 塞进索引，导致「我的」页面里普通歌单的歌曲也全部显示红心。
        await collectNetease(&collected)
        // 网易云分片只在官方喜欢 ID 真正回读成功后才替换，
        // 未加载完成时保留旧分片（星星不误报）。
        if AccountStore.shared.isLoggedIn, AccountStore.shared.likedIDsLoaded {
            succeeded.insert(.wy)
            loadedPlatforms.insert(.wy)
        }
        if await collectQishui(&collected) { succeeded.insert(.sd); loadedPlatforms.insert(.sd) }
        if await collectQQ(&collected) { succeeded.insert(.tx); loadedPlatforms.insert(.tx) }
        if await collectKugou(&collected) { succeeded.insert(.kg); loadedPlatforms.insert(.kg) }

        // 没有任何平台读成功时保留旧索引（星星保持上次已知
        // 状态）；读失败的平台分片不清空，只替换读成功的。
        guard !succeeded.isEmpty else { return }
        let preserved = keys.filter { key in
            !succeeded.contains { key.hasPrefix("\($0.rawValue)|") }
        }
        keys = preserved.union(collected)
        lastRefreshAt = Date()
        UserDefaults.standard.set(Array(keys), forKey: storageKey)
        // 全量回读后对账重试待同步收藏（静默）。
        Task { await PendingFavoriteSyncStore.shared.retryAll() }
    }

    // MARK: - Platforms

    /// 网易云：只取「我喜欢的音乐」。
    private func collectNetease(_ collected: inout Set<String>) async {
        for id in AccountStore.shared.likedTrackIDs {
            collected.insert("wy|\(id)")
        }
    }

    /// 汽水音乐：只取账号里的「喜欢」歌单。返回是否读成功
    /// （读失败与空列表必须分开，写入回读验证靠它）。
    @discardableResult
    private func collectQishui(_ collected: inout Set<String>) async -> Bool {
        guard let credential = QishuiSessionStore.shared.credential,
              let lists = try? await QishuiCatalogService.myPlaylists(credential: credential),
              let liked = lists.first(where: { $0.isLiked }) ?? lists.first(where: { $0.name.contains("喜欢") })
        else { return false }
        guard let page = try? await QishuiCatalogService.playlistDetail(
            id: liked.id, ownerId: liked.ownerId, limit: 1000, offset: 0,
            credential: credential, playlistType: 1
        ) else { return false }
        for track in page.tracks {
            collected.insert(Self.key(for: track))
        }
        return true
    }

    /// QQ 音乐：只取账号里的「我喜欢」歌单。走带登录态的
    /// 专用读路线（此前借公开详情的匿名路线读私有歌单，
    /// 恒空/失败）。抛错版供写后回读带回真实 code。
    private func collectQQKeys() async throws -> Set<String> {
        guard QQMusicSessionStore.shared.isLoggedIn,
              let cookie = QQMusicSessionStore.shared.cookie else {
            throw OfficialCollectionsService.ServiceError.message("请先登录 QQ 音乐")
        }
        let rows = try await QQMusicAPI.shared.likedSongRows(cookie: cookie)
        var collected = Set<String>()
        for row in rows {
            if let track = LXCatalogService.parseTrack(row, source: .tx) {
                collected.insert(Self.key(for: track))
            }
            // 数字 songId 兜底键（读路线只回 songId 时用）。
            let numeric = (row["songId"] as? Int) ?? (row["songid"] as? Int)
                ?? (row["id"] as? Int)
                ?? Int((row["songId"] as? String) ?? "")
            if let numeric, numeric > 0 {
                collected.insert("tx|id:\(numeric)")
            }
        }
        return collected
    }

    @discardableResult
    private func collectQQ(_ collected: inout Set<String>) async -> Bool {
        guard let qqKeys = try? await collectQQKeys() else { return false }
        collected.formUnion(qqKeys)
        return true
    }

    /// 酷狗音乐：只取账号里的「我喜欢」歌单。
    @discardableResult
    private func collectKugou(_ collected: inout Set<String>) async -> Bool {
        guard KugouSessionStore.shared.isLoggedIn,
              let cookie = await KugouSessionStore.shared.cookieWithDevice(),
              let lists = try? await KugouAPI.shared.userPlaylists(cookie: cookie),
              let liked = lists.first(where: { $0.name.contains("喜欢") })
        else { return false }
        guard let rows = try? await KugouAPI.shared.cloudPlaylistSongs(id: liked.id,
                                                                       cookie: cookie) else { return false }
        for row in rows {
            if let track = Self.kugouTrack(row) {
                collected.insert(Self.key(for: track))
            }
        }
        return true
    }

    /// 云端歌单行把歌曲写成「歌手 - 歌名」，解析前先拆开。
    private static func kugouTrack(_ raw: [String: Any]) -> Track? {
        var item = raw
        if item["songname"] == nil, let full = (raw["name"] ?? raw["filename"]) as? String {
            let parts = full.components(separatedBy: " - ")
            if parts.count >= 2 {
                item["singername"] = item["singername"] ?? parts[0]
                item["songname"] = parts.dropFirst().joined(separator: " - ")
            } else {
                item["songname"] = full
            }
        }
        if item["timelength"] == nil, let seconds = raw["timelen"] as? Int {
            item["timelength"] = seconds
        }
        return LXCatalogService.parseTrack(item, source: .kg)
    }
}

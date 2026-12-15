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
        keys.contains(Self.key(for: track))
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
            readSucceeded = await collectQQ(&collected)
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
    }

    /// 与 `Track.playbackKey` 同源，只保留「来源 + 平台 ID」，因此同一首歌在
    /// 不同歌单里名称带后缀（Live、伴奏版等）也能匹配上。
    static func key(for track: Track) -> String {
        let parts = track.playbackKey.split(separator: ":", maxSplits: 2,
                                           omittingEmptySubsequences: false)
        let source = parts.first.map(String.init) ?? ""
        // 酷狗同一首歌在不同接口里的 audio_id 可能缺失，hash 才是稳定标识。
        if source == "kg", let hash = track.sourceMetadata["hash"], !hash.isEmpty {
            return "kg|\(hash.lowercased())"
        }
        return parts.prefix(2).joined(separator: "|")
    }

    func refreshIfNeeded(force: Bool = false) async {
        guard !isRefreshing else { return }
        if !force, let lastRefreshAt,
           Date().timeIntervalSince(lastRefreshAt) < refreshInterval {
            return
        }
        isRefreshing = true
        defer { isRefreshing = false }

        var collected = Set<String>()

        // 这里只收集「我喜欢的音乐」里的歌曲。此前把账号里每个歌单的曲目都
        // 塞进索引，导致「我的」页面里普通歌单的歌曲也全部显示红心。
        await collectNetease(&collected)
        loadedPlatforms.insert(.wy)
        if await collectQishui(&collected) { loadedPlatforms.insert(.sd) }
        if await collectQQ(&collected) { loadedPlatforms.insert(.tx) }
        if await collectKugou(&collected) { loadedPlatforms.insert(.kg) }

        // 账号信息还没加载完时先不写缓存，下次进入前台会再试一次。
        guard !collected.isEmpty else { return }
        keys = collected
        lastRefreshAt = Date()
        UserDefaults.standard.set(Array(collected), forKey: storageKey)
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

    /// QQ 音乐：只取账号里的「我喜欢」歌单。
    @discardableResult
    private func collectQQ(_ collected: inout Set<String>) async -> Bool {
        guard QQMusicSessionStore.shared.isLoggedIn,
              let cookie = QQMusicSessionStore.shared.cookie,
              let lists = try? await QQMusicAPI.shared.userPlaylists(cookie: cookie),
              let liked = lists.first(where: { $0.name.contains("喜欢") })
        else { return false }
        guard let detail = try? await LXCatalogService.playlistDetail(source: .tx, id: liked.id) else { return false }
        for track in detail.tracks {
            collected.insert(Self.key(for: track))
        }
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

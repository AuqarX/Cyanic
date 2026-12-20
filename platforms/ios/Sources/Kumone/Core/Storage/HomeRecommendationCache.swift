import Foundation

/// Keeps the last successful homepage snapshot per recommendation source.
///
/// Two tiers: an in-memory map for instant tab returns, plus a JSON file
/// per source key on disk so a cold start renders the previous session's
/// page on the first frame and refreshes in the background
/// (stale-while-revalidate) instead of showing a skeleton while the
/// network round-trips run. Disk writes are fire-and-forget; reads decode
/// synchronously on a memory miss (snapshots are tens of KB).
@MainActor
final class HomeRecommendationCache {
    static let shared = HomeRecommendationCache()

    struct Key: Hashable {
        let loggedIn: Bool
        let mode: String
        let platform: String

        /// Stable file-name-safe identity for the disk tier.
        var storageID: String {
            "\(loggedIn ? 1 : 0)-\(mode)-\(platform)"
        }
    }

    struct Snapshot {
        let savedAt: Date
        let recommendPlaylists: [PlaylistSummary]
        let radarPlaylists: [HomeViewModel.RadarPlaylist]
        let toplists: [ToplistItem]
        let newAlbums: [AlbumSummary]
        let topArtists: [ArtistSummary]
        let dailyFirstCover: String?
        let recommendTracks: [Track]
        let lxRecommendPlaylists: [LXPlaylistSummary]
        /// nil in snapshots saved before the official charts existed.
        let lxToplists: [LXPlaylistSummary]?
        /// 官方排行榜分页区的前 3 首预览，按榜单 id 索引。
        let chartPreviews: [Int: [Track]]
        /// 「根据你喜爱的歌曲为你推荐」的相似歌曲。
        let likedSimilarTracks: [Track]
        /// LX 官方排行榜分页区预览（榜单 id → 前 3 首）。
        var lxChartPreviews: [String: [Track]] = [:]
        /// LX 雷达等价分区（最新/更多歌单）。
        var lxHotPlaylists: [LXPlaylistSummary] = []
        /// LX 新碟上架（QQ）。
        var lxNewAlbums: [LXCatalogService.LXAlbumSummary] = []
        /// LX 新歌速递（新歌榜前 8 首）。
        var lxNewSongs: [Track] = []
        var lxNewSongsFromChart: Bool = false
        /// LX 推荐歌手。
        var lxHotArtists: [LXCatalogService.LXArtistSummary] = []
        /// LX 红心相似推荐。
        var lxLikedSimilarTracks: [Track] = []
        /// 「你的专属推荐歌单」（fix170，fix173 改跟随
        /// 当前登录平台）：当前平台账号个性化歌单的
        /// 快照；旧版双平台合并快照在 apply 时按当前
        /// 平台过滤。
        var personalPlaylists: [LXPlaylistSummary] = []

        var hasContent: Bool {
            !recommendPlaylists.isEmpty || !toplists.isEmpty || !newAlbums.isEmpty
                || !topArtists.isEmpty || !recommendTracks.isEmpty
                || !lxRecommendPlaylists.isEmpty
        }
    }

    /// Homepage feeds are live, but a short TTL avoids refetching while the
    /// user is moving between tabs. Explicit pull-to-refresh bypasses it.
    /// With stale-while-revalidate the TTL only gates the background
    /// refresh, never first paint, so ten minutes costs no freshness
    /// perception while halving tab-return traffic.
    let ttl: TimeInterval = 10 * 60

    private var entries: [Key: Snapshot] = [:]
    private let directory: URL
    private static let lastKeyDefaultsKey = "moumusic.home.cache.lastKey.v1"

    private init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory,
                                               in: .userDomainMask)[0]
        directory = support.appendingPathComponent("CyanicHomeCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory,
                                                 withIntermediateDirectories: true)
    }

    func snapshot(for key: Key) -> Snapshot? {
        if let cached = entries[key] {
            return cached
        }
        guard let loaded = loadFromDisk(key) else { return nil }
        entries[key] = loaded
        return loaded
    }

    /// The snapshot saved most recently (any source). The home model
    /// applies it during init so the first frame after a cold start
    /// already shows content; `load()` then reconciles it with the
    /// actual request key.
    func lastSnapshot() -> (key: Key, snapshot: Snapshot)? {
        guard let storageID = UserDefaults.standard.string(forKey: Self.lastKeyDefaultsKey),
              let key = Self.key(fromStorageID: storageID),
              let snapshot = snapshot(for: key) else { return nil }
        return (key, snapshot)
    }

    func save(_ snapshot: Snapshot, for key: Key) {
        entries[key] = snapshot
        UserDefaults.standard.set(key.storageID, forKey: Self.lastKeyDefaultsKey)
        persistToDisk(snapshot, for: key)
    }

    func invalidate(_ key: Key) {
        entries[key] = nil
        try? FileManager.default.removeItem(at: fileURL(for: key))
    }

    func clear() {
        entries.removeAll(keepingCapacity: false)
        UserDefaults.standard.removeObject(forKey: Self.lastKeyDefaultsKey)
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.createDirectory(at: directory,
                                                 withIntermediateDirectories: true)
    }

    func isFresh(_ snapshot: Snapshot, now: Date = Date()) -> Bool {
        now.timeIntervalSince(snapshot.savedAt) < ttl
    }

    // MARK: - Disk tier

    private func fileURL(for key: Key) -> URL {
        directory.appendingPathComponent(key.storageID + ".json")
    }

    private static func key(fromStorageID storageID: String) -> Key? {
        let parts = storageID.split(separator: "-").map(String.init)
        // 数据兼容：旧格式带第 4 段会话修订号，解析时忽略；
        // 平台已不在枚举内（已移除平台的旧快照）直接丢弃，
        // 不把旧平台的首页快照画到新平台上。
        guard parts.count == 3 || parts.count == 4,
              LXCatalogPlatform(rawValue: parts[2]) != nil else { return nil }
        return Key(loggedIn: parts[0] == "1", mode: parts[1],
                   platform: parts[2])
    }

    private func loadFromDisk(_ key: Key) -> Snapshot? {
        guard let data = try? Data(contentsOf: fileURL(for: key)),
              let dto = try? JSONDecoder().decode(SnapshotDTO.self, from: data) else {
            return nil
        }
        return dto.snapshot
    }

    private func persistToDisk(_ snapshot: Snapshot, for key: Key) {
        let dto = SnapshotDTO(snapshot: snapshot)
        let url = fileURL(for: key)
        Task.detached(priority: .utility) {
            guard let data = try? JSONEncoder().encode(dto) else { return }
            try? data.write(to: url, options: .atomic)
        }
    }
}

// MARK: - Disk DTOs
//
// Mirror types so the disk format stays decoupled from the API models'
// Decodable shapes (several models decode tolerantly from multiple
// endpoint key spellings; re-encoding through those keys would lose
// fields). Every field the home page renders or navigates with is kept.

private struct SnapshotDTO: Codable {
    let savedAt: TimeInterval
    let recommendPlaylists: [PlaylistDTO]
    let radarPlaylists: [RadarDTO]
    let toplists: [ToplistDTO]
    let newAlbums: [AlbumDTO]
    let topArtists: [ArtistDTO]
    let dailyFirstCover: String?
    let recommendTracks: [Track]
    let lxRecommendPlaylists: [LXPlaylistDTO]
    let lxToplists: [LXPlaylistDTO]?
    let chartPreviews: [String: [Track]]
    let likedSimilarTracks: [Track]
    let lxChartPreviews: [String: [Track]]
    let lxHotPlaylists: [LXPlaylistDTO]
    let lxNewAlbums: [LXAlbumDTO]
    let lxNewSongs: [Track]
    let lxNewSongsFromChart: Bool
    let lxHotArtists: [LXArtistDTO]
    let lxLikedSimilarTracks: [Track]
    /// fix170 新字段：可选形态使旧版落盘快照缺键时
    /// 合成解码走 decodeIfPresent，不整份快照报废。
    let personalPlaylists: [LXPlaylistDTO]?

    init(snapshot: HomeRecommendationCache.Snapshot) {
        savedAt = snapshot.savedAt.timeIntervalSince1970
        recommendPlaylists = snapshot.recommendPlaylists.map(PlaylistDTO.init)
        radarPlaylists = snapshot.radarPlaylists.map(RadarDTO.init)
        toplists = snapshot.toplists.map(ToplistDTO.init)
        newAlbums = snapshot.newAlbums.map(AlbumDTO.init)
        topArtists = snapshot.topArtists.map(ArtistDTO.init)
        dailyFirstCover = snapshot.dailyFirstCover
        recommendTracks = snapshot.recommendTracks
        lxRecommendPlaylists = snapshot.lxRecommendPlaylists.map(LXPlaylistDTO.init)
        lxToplists = snapshot.lxToplists?.map(LXPlaylistDTO.init)
        chartPreviews = Dictionary(uniqueKeysWithValues:
            snapshot.chartPreviews.map { (String($0.key), $0.value) })
        likedSimilarTracks = snapshot.likedSimilarTracks
        lxChartPreviews = snapshot.lxChartPreviews
        lxHotPlaylists = snapshot.lxHotPlaylists.map(LXPlaylistDTO.init)
        lxNewAlbums = snapshot.lxNewAlbums.map(LXAlbumDTO.init)
        lxNewSongs = snapshot.lxNewSongs
        lxNewSongsFromChart = snapshot.lxNewSongsFromChart
        lxHotArtists = snapshot.lxHotArtists.map(LXArtistDTO.init)
        lxLikedSimilarTracks = snapshot.lxLikedSimilarTracks
        personalPlaylists = snapshot.personalPlaylists.map(LXPlaylistDTO.init)
    }

    var snapshot: HomeRecommendationCache.Snapshot {
        HomeRecommendationCache.Snapshot(
            savedAt: Date(timeIntervalSince1970: savedAt),
            recommendPlaylists: recommendPlaylists.map(\.model),
            radarPlaylists: radarPlaylists.map(\.model),
            toplists: toplists.map(\.model),
            newAlbums: newAlbums.map(\.model),
            topArtists: topArtists.map(\.model),
            dailyFirstCover: dailyFirstCover,
            recommendTracks: recommendTracks,
            lxRecommendPlaylists: lxRecommendPlaylists.compactMap(\.model),
            lxToplists: lxToplists?.compactMap(\.model),
            chartPreviews: Dictionary(uniqueKeysWithValues:
                chartPreviews.compactMap { key, value in
                    Int(key).map { ($0, value) }
                }),
            likedSimilarTracks: likedSimilarTracks,
            lxChartPreviews: lxChartPreviews,
            lxHotPlaylists: lxHotPlaylists.compactMap(\.model),
            lxNewAlbums: lxNewAlbums.compactMap(\.model),
            lxNewSongs: lxNewSongs,
            lxNewSongsFromChart: lxNewSongsFromChart,
            lxHotArtists: lxHotArtists.compactMap(\.model),
            lxLikedSimilarTracks: lxLikedSimilarTracks,
            personalPlaylists: (personalPlaylists ?? []).compactMap(\.model)
        )
    }
}

private struct PlaylistDTO: Codable {
    let id: Int
    let name: String
    let coverURL: String?
    let playCount: Int
    let trackCount: Int
    let copywriter: String?
    let creator: CreatorDTO?
    let specialType: Int
    let privacy: Int
    let subscribed: Bool
    let updateTime: Int

    init(_ model: PlaylistSummary) {
        id = model.id
        name = model.name
        coverURL = model.coverURL
        playCount = model.playCount
        trackCount = model.trackCount
        copywriter = model.copywriter
        creator = model.creator.map(CreatorDTO.init)
        specialType = model.specialType
        privacy = model.privacy
        subscribed = model.subscribed
        updateTime = model.updateTime
    }

    var model: PlaylistSummary {
        PlaylistSummary(id: id, name: name, coverURL: coverURL,
                        playCount: playCount, trackCount: trackCount,
                        copywriter: copywriter, creator: creator?.model,
                        specialType: specialType, privacy: privacy,
                        subscribed: subscribed, updateTime: updateTime)
    }
}

private struct CreatorDTO: Codable {
    let userId: Int
    let nickname: String
    let avatarUrl: String?

    init(_ model: PlaylistCreator) {
        userId = model.userId
        nickname = model.nickname
        avatarUrl = model.avatarUrl
    }

    var model: PlaylistCreator {
        PlaylistCreator(userId: userId, nickname: nickname, avatarUrl: avatarUrl)
    }
}

private struct RadarDTO: Codable {
    let id: Int
    let title: String
    let subtitle: String?
    let coverURL: String?

    init(_ model: HomeViewModel.RadarPlaylist) {
        id = model.id
        title = model.title
        subtitle = model.subtitle
        coverURL = model.coverURL
    }

    var model: HomeViewModel.RadarPlaylist {
        HomeViewModel.RadarPlaylist(id: id, title: title,
                                    subtitle: subtitle, coverURL: coverURL)
    }
}

private struct ToplistDTO: Codable {
    let id: Int
    let name: String
    let coverImgUrl: String?
    let updateFrequency: String?
    let tracks: [ToplistTrackPreview]
    let playCount: Int

    init(_ model: ToplistItem) {
        id = model.id
        name = model.name
        coverImgUrl = model.coverImgUrl
        updateFrequency = model.updateFrequency
        tracks = model.tracks
        playCount = model.playCount
    }

    var model: ToplistItem {
        ToplistItem(id: id, name: name, coverImgUrl: coverImgUrl,
                    updateFrequency: updateFrequency, tracks: tracks,
                    playCount: playCount)
    }
}

private struct AlbumDTO: Codable {
    let id: Int
    let name: String
    let picUrl: String?
    let artistName: String
    let publishTime: Int
    let size: Int
    let subType: String?
    let alias: [String]

    init(_ model: AlbumSummary) {
        id = model.id
        name = model.name
        picUrl = model.picUrl
        artistName = model.artistName
        publishTime = model.publishTime
        size = model.size
        subType = model.subType
        alias = model.alias
    }

    var model: AlbumSummary {
        AlbumSummary(id: id, name: name, picUrl: picUrl,
                     artistName: artistName, publishTime: publishTime,
                     size: size, subType: subType, alias: alias)
    }
}

private struct ArtistDTO: Codable {
    let id: Int
    let name: String
    let picUrl: String?
    let albumSize: Int
    let musicSize: Int
    let briefDesc: String?
    let alias: [String]
    let followed: Bool

    init(_ model: ArtistSummary) {
        id = model.id
        name = model.name
        picUrl = model.picUrl
        albumSize = model.albumSize
        musicSize = model.musicSize
        briefDesc = model.briefDesc
        alias = model.alias
        followed = model.followed
    }

    var model: ArtistSummary {
        ArtistSummary(id: id, name: name, picUrl: picUrl,
                      albumSize: albumSize, musicSize: musicSize,
                      briefDesc: briefDesc, alias: alias, followed: followed)
    }
}

private struct LXPlaylistDTO: Codable {
    let id: String
    let name: String
    let coverURL: String?
    let playCount: Int
    let trackCount: Int
    let description: String?
    let author: String?
    let source: String

    init(_ model: LXPlaylistSummary) {
        id = model.id
        name = model.name
        coverURL = model.coverURL
        playCount = model.playCount
        trackCount = model.trackCount
        description = model.description
        author = model.author
        source = model.source.rawValue
    }

    var model: LXPlaylistSummary? {
        guard let platform = LXCatalogPlatform(rawValue: source) else { return nil }
        return LXPlaylistSummary(id: id, name: name, coverURL: coverURL,
                                 playCount: playCount, trackCount: trackCount,
                                 description: description, author: author,
                                 source: platform)
    }
}

private struct LXAlbumDTO: Codable {
    let id: String
    let name: String
    let coverURL: String?
    let artistName: String
    let source: String

    init(_ model: LXCatalogService.LXAlbumSummary) {
        id = model.id
        name = model.name
        coverURL = model.coverURL
        artistName = model.artistName
        source = model.source.rawValue
    }

    var model: LXCatalogService.LXAlbumSummary? {
        guard let platform = LXCatalogPlatform(rawValue: source) else { return nil }
        return LXCatalogService.LXAlbumSummary(
            id: id, name: name, coverURL: coverURL, artistName: artistName,
            source: platform)
    }
}

private struct LXArtistDTO: Codable {
    let id: String
    let name: String
    let avatarURL: String?
    let source: String

    init(_ model: LXCatalogService.LXArtistSummary) {
        id = model.id
        name = model.name
        avatarURL = model.avatarURL
        source = model.source.rawValue
    }

    var model: LXCatalogService.LXArtistSummary? {
        guard let platform = LXCatalogPlatform(rawValue: source) else { return nil }
        return LXCatalogService.LXArtistSummary(
            id: id, name: name, avatarURL: avatarURL,
            source: platform)
    }
}

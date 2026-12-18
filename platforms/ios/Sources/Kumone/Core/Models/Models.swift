import CryptoKit
import Foundation

// MARK: - User

struct UserProfile: Decodable, Hashable {
    let userId: Int
    let nickname: String
    let avatarUrl: String?
    let backgroundUrl: String?
    let signature: String?
    let vipType: Int
    /// CloudMusic level. 0 when the account endpoint omits it.
    let level: Int
    let follows: Int
    let followeds: Int
    let listenSongs: Int
    let playlistBeSubscribedCount: Int

    private enum CodingKeys: String, CodingKey {
        case userId, nickname, avatarUrl, backgroundUrl, signature, vipType
        case level, follows, followeds, listenSongs, playlistBeSubscribedCount
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        userId = try c.decode(Int.self, forKey: .userId)
        nickname = (try? c.decode(String.self, forKey: .nickname)) ?? ""
        avatarUrl = try? c.decode(String.self, forKey: .avatarUrl)
        backgroundUrl = try? c.decode(String.self, forKey: .backgroundUrl)
        signature = try? c.decode(String.self, forKey: .signature)
        vipType = (try? c.decode(Int.self, forKey: .vipType)) ?? 0
        level = (try? c.decode(Int.self, forKey: .level)) ?? 0
        follows = (try? c.decode(Int.self, forKey: .follows)) ?? 0
        followeds = (try? c.decode(Int.self, forKey: .followeds)) ?? 0
        listenSongs = (try? c.decode(Int.self, forKey: .listenSongs)) ?? 0
        playlistBeSubscribedCount = (try? c.decode(Int.self, forKey: .playlistBeSubscribedCount)) ?? 0
    }

    /// `/user/detail` puts level and listen count on the response root, not inside `profile`.
    func mergingDetail(level rootLevel: Int, listenSongs rootListens: Int, follows rootFollows: Int, followeds rootFans: Int) -> UserProfile {
        UserProfile(
            userId: userId,
            nickname: nickname,
            avatarUrl: avatarUrl,
            backgroundUrl: backgroundUrl,
            signature: signature,
            vipType: vipType,
            level: max(level, rootLevel),
            follows: max(follows, rootFollows),
            followeds: max(followeds, rootFans),
            listenSongs: max(listenSongs, rootListens),
            playlistBeSubscribedCount: playlistBeSubscribedCount
        )
    }

    init(
        userId: Int,
        nickname: String,
        avatarUrl: String?,
        backgroundUrl: String?,
        signature: String?,
        vipType: Int,
        level: Int,
        follows: Int,
        followeds: Int,
        listenSongs: Int,
        playlistBeSubscribedCount: Int
    ) {
        self.userId = userId
        self.nickname = nickname
        self.avatarUrl = avatarUrl
        self.backgroundUrl = backgroundUrl
        self.signature = signature
        self.vipType = vipType
        self.level = level
        self.follows = follows
        self.followeds = followeds
        self.listenSongs = listenSongs
        self.playlistBeSubscribedCount = playlistBeSubscribedCount
    }

    /// NetEase reports zero for a non-VIP account. This is deliberately kept
    /// separate from the presence of an auth cookie: being logged in does not
    /// grant VIP-only playback tiers.
    var hasActiveVIP: Bool { vipType > 0 }
}

// MARK: - Playlist

struct PlaylistCreator: Decodable, Hashable {
    let userId: Int
    let nickname: String
    let avatarUrl: String?

    init(userId: Int, nickname: String, avatarUrl: String?) {
        self.userId = userId
        self.nickname = nickname
        self.avatarUrl = avatarUrl
    }

    private enum CodingKeys: String, CodingKey {
        case userId, nickname, avatarUrl
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        userId = (try? c.decode(Int.self, forKey: .userId)) ?? 0
        nickname = (try? c.decode(String.self, forKey: .nickname)) ?? ""
        avatarUrl = try? c.decode(String.self, forKey: .avatarUrl)
    }
}

/// A playlist as it appears in grids and sidebars. Tolerates the several cover
/// field names and numeric types NetEase uses across endpoints.
struct PlaylistSummary: Decodable, Hashable, Identifiable {
    let id: Int
    let name: String
    let coverURL: String?
    let playCount: Int
    let trackCount: Int
    let copywriter: String?
    let creator: PlaylistCreator?
    let specialType: Int
    let privacy: Int
    let subscribed: Bool
    /// Server-side playlist revision. NetEase changes this when the playlist
    /// contents are edited; it lets local mirrors skip unnecessary downloads.
    let updateTime: Int

    init(
        id: Int,
        name: String,
        coverURL: String?,
        playCount: Int,
        trackCount: Int,
        copywriter: String?,
        creator: PlaylistCreator?,
        specialType: Int,
        privacy: Int,
        subscribed: Bool,
        updateTime: Int
    ) {
        self.id = id
        self.name = name
        self.coverURL = coverURL
        self.playCount = playCount
        self.trackCount = trackCount
        self.copywriter = copywriter
        self.creator = creator
        self.specialType = specialType
        self.privacy = privacy
        self.subscribed = subscribed
        self.updateTime = updateTime
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, picUrl, coverImgUrl, playCount, playcount, trackCount
        case copywriter, creator, specialType, privacy, subscribed, updateTime
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
        coverURL = (try? c.decode(String.self, forKey: .picUrl))
            ?? (try? c.decode(String.self, forKey: .coverImgUrl))
        let count = (try? c.decode(Double.self, forKey: .playCount))
            ?? (try? c.decode(Double.self, forKey: .playcount)) ?? 0
        playCount = Int(count)
        trackCount = (try? c.decode(Int.self, forKey: .trackCount)) ?? 0
        copywriter = try? c.decode(String.self, forKey: .copywriter)
        creator = try? c.decode(PlaylistCreator.self, forKey: .creator)
        specialType = (try? c.decode(Int.self, forKey: .specialType)) ?? 0
        privacy = (try? c.decode(Int.self, forKey: .privacy)) ?? 0
        subscribed = (try? c.decode(Bool.self, forKey: .subscribed)) ?? false
        updateTime = (try? c.decode(Int.self, forKey: .updateTime)) ?? 0
    }

    /// The auto-created "我喜欢的音乐" playlist.
    var isLikedSongsList: Bool { specialType == 5 }
}

/// LX catalogue playlist. Unlike a NetEase playlist, its identifier is a
/// source-owned string and must travel with the platform that returned it.
struct LXPlaylistSummary: Hashable, Identifiable, Sendable {
    let id: String
    let name: String
    let coverURL: String?
    let playCount: Int
    let trackCount: Int
    let description: String?
    let author: String?
    let source: LXCatalogPlatform
    /// 广场客户端排序用的创建/更新时间（秒级时间戳，
    /// build131）：接口实际返回才填（网易云 updateTime、
    /// QQ modify_time/create_time、榜单 updateTime），
    /// 取不到恒 0、最新排序回退接口原始顺序，不编时间。
    var sortTime: Int = 0

    /// Cross-platform view identity (build131 review):
    /// bare platform ids collide across sources in
    /// aggregate lists (wy 123456 vs dz 123456), so
    /// aggregate ForEach keys use source|id. `id`
    /// itself stays the platform playlist id.
    var compositeKey: String { "\(source.rawValue)|\(id)" }
}

struct LXPlaylistDetail: Hashable, Sendable {
    let id: String
    let name: String
    let coverURL: String?
    let description: String?
    let author: String?
    let playCount: Int
    let tracks: [Track]
    let source: LXCatalogPlatform

    var trackCount: Int { tracks.count }
}

struct TrackIDRef: Codable, Hashable {
    let id: Int
}

struct PlaylistDetail: Decodable, Hashable {
    let id: Int
    let name: String
    let coverImgUrl: String?
    let creator: PlaylistCreator?
    let description: String?
    let trackCount: Int
    let playCount: Int
    let subscribedCount: Int
    var subscribed: Bool
    let trackIds: [TrackIDRef]
    var tracks: [Track]
    let specialType: Int
    let updateTime: Int

    init(
        id: Int,
        name: String,
        coverImgUrl: String?,
        creator: PlaylistCreator?,
        description: String?,
        trackCount: Int,
        playCount: Int,
        subscribedCount: Int,
        subscribed: Bool,
        trackIds: [TrackIDRef],
        tracks: [Track],
        specialType: Int,
        updateTime: Int
    ) {
        self.id = id
        self.name = name
        self.coverImgUrl = coverImgUrl
        self.creator = creator
        self.description = description
        self.trackCount = trackCount
        self.playCount = playCount
        self.subscribedCount = subscribedCount
        self.subscribed = subscribed
        self.trackIds = trackIds
        self.tracks = tracks
        self.specialType = specialType
        self.updateTime = updateTime
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, coverImgUrl, picUrl, creator, description, trackCount, playCount
        case subscribedCount, subscribed, trackIds, tracks, specialType, updateTime
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
        coverImgUrl = (try? c.decode(String.self, forKey: .coverImgUrl))
            ?? (try? c.decode(String.self, forKey: .picUrl))
        creator = try? c.decode(PlaylistCreator.self, forKey: .creator)
        description = try? c.decode(String.self, forKey: .description)
        trackCount = (try? c.decode(Int.self, forKey: .trackCount)) ?? 0
        playCount = Int((try? c.decode(Double.self, forKey: .playCount)) ?? 0)
        subscribedCount = (try? c.decode(Int.self, forKey: .subscribedCount)) ?? 0
        subscribed = (try? c.decode(Bool.self, forKey: .subscribed)) ?? false
        trackIds = (try? c.decode([TrackIDRef].self, forKey: .trackIds)) ?? []
        tracks = (try? c.decode([Track].self, forKey: .tracks)) ?? []
        specialType = (try? c.decode(Int.self, forKey: .specialType)) ?? 0
        updateTime = (try? c.decode(Int.self, forKey: .updateTime)) ?? 0
    }
}

// MARK: - Album / Artist

struct AlbumSummary: Decodable, Hashable, Identifiable {
    let id: Int
    let name: String
    let picUrl: String?
    let artistName: String
    let publishTime: Int
    let size: Int
    let subType: String?
    let alias: [String]

    init(
        id: Int,
        name: String,
        picUrl: String?,
        artistName: String,
        publishTime: Int,
        size: Int,
        subType: String?,
        alias: [String]
    ) {
        self.id = id
        self.name = name
        self.picUrl = picUrl
        self.artistName = artistName
        self.publishTime = publishTime
        self.size = size
        self.subType = subType
        self.alias = alias
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, picUrl, blurPicUrl, cover, picId, artist, artists, publishTime, size, subType, alia, alias
    }

    private struct ArtistName: Codable {
        let name: String?
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
        picUrl = (try? c.decode(String.self, forKey: .picUrl))
            ?? (try? c.decode(String.self, forKey: .blurPicUrl))
            ?? (try? c.decode(String.self, forKey: .cover))
            ?? neteaseArtworkURLString(picID: (try? c.decode(Int64.self, forKey: .picId)))
        if let artist = try? c.decode(ArtistName.self, forKey: .artist), let n = artist.name {
            artistName = n
        } else if let list = try? c.decode([ArtistName].self, forKey: .artists) {
            artistName = list.compactMap(\.name).joined(separator: " / ")
        } else {
            artistName = ""
        }
        publishTime = (try? c.decode(Int.self, forKey: .publishTime)) ?? 0
        size = (try? c.decode(Int.self, forKey: .size)) ?? 0
        subType = try? c.decode(String.self, forKey: .subType)
        alias = (try? c.decode([String].self, forKey: .alia))
            ?? (try? c.decode([String].self, forKey: .alias)) ?? []
    }

    /// EP/单曲分类（#137 C7）：以官方 subType 为准
    /// （网易云取值如「录音室版」「现场版」「EP」
    /// 「Single」「合辑」）；旧启发式 size<=1 把
    /// size=0（未知）误入 EP、2–3 首真 EP 误入
    /// 专辑。subType 缺失时才回退曲目数：1–3 首
    /// 归 EP/单曲，0（未知）归专辑不误报。
    var isEPOrSingle: Bool {
        if let subType {
            let normalized = subType.trimmingCharacters(in: .whitespaces).lowercased()
            if !normalized.isEmpty {
                return normalized.contains("ep") || normalized.contains("single")
            }
        }
        return (1...3).contains(size)
    }

    var publishYear: String {
        guard publishTime > 0 else { return "" }
        let date = Date(timeIntervalSince1970: TimeInterval(publishTime) / 1000)
        return String(Calendar.current.component(.year, from: date))
    }
}

struct AlbumDetailResponse: Decodable {
    let album: AlbumDetail
    let songs: [Track]
}

struct AlbumDetail: Decodable, Hashable {
    let id: Int
    let name: String
    let picUrl: String?
    let artist: ArtistSummary?
    let publishTime: Int
    let description: String?
    let company: String?
    let size: Int
    let subType: String?

    init(
        id: Int,
        name: String,
        picUrl: String?,
        artist: ArtistSummary?,
        publishTime: Int,
        description: String?,
        company: String?,
        size: Int,
        subType: String?
    ) {
        self.id = id
        self.name = name
        self.picUrl = picUrl
        self.artist = artist
        self.publishTime = publishTime
        self.description = description
        self.company = company
        self.size = size
        self.subType = subType
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, picUrl, blurPicUrl, artist, artists, publishTime, description, company, size, subType
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
        picUrl = (try? c.decode(String.self, forKey: .picUrl))
            ?? (try? c.decode(String.self, forKey: .blurPicUrl))
        artist = (try? c.decode(ArtistSummary.self, forKey: .artist))
            ?? (try? c.decode([ArtistSummary].self, forKey: .artists))?.first
        publishTime = (try? c.decode(Int.self, forKey: .publishTime)) ?? 0
        description = try? c.decode(String.self, forKey: .description)
        company = try? c.decode(String.self, forKey: .company)
        size = (try? c.decode(Int.self, forKey: .size)) ?? 0
        subType = try? c.decode(String.self, forKey: .subType)
    }
}

struct ArtistSummary: Decodable, Hashable, Identifiable {
    let id: Int
    let name: String
    let picUrl: String?
    let albumSize: Int
    let musicSize: Int
    let briefDesc: String?
    let alias: [String]
    let followed: Bool

    init(
        id: Int,
        name: String,
        picUrl: String?,
        albumSize: Int,
        musicSize: Int,
        briefDesc: String?,
        alias: [String],
        followed: Bool
    ) {
        self.id = id
        self.name = name
        self.picUrl = picUrl
        self.albumSize = albumSize
        self.musicSize = musicSize
        self.briefDesc = briefDesc
        self.alias = alias
        self.followed = followed
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, picUrl, img1v1Url, cover, avatar, albumSize, musicSize, briefDesc, alias, followed
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
        // The square img1v1Url is the reliable avatar; picUrl is sometimes a
        // landscape cover or a dead legacy address.
        picUrl = (try? c.decode(String.self, forKey: .img1v1Url))
            ?? (try? c.decode(String.self, forKey: .picUrl))
            ?? (try? c.decode(String.self, forKey: .cover))
            ?? (try? c.decode(String.self, forKey: .avatar))
        albumSize = (try? c.decode(Int.self, forKey: .albumSize)) ?? 0
        musicSize = (try? c.decode(Int.self, forKey: .musicSize)) ?? 0
        briefDesc = try? c.decode(String.self, forKey: .briefDesc)
        alias = (try? c.decode([String].self, forKey: .alias)) ?? []
        followed = (try? c.decode(Bool.self, forKey: .followed)) ?? false
    }
}

// MARK: - Toplist

struct ToplistItem: Decodable, Hashable, Identifiable {
    let id: Int
    let name: String
    let coverImgUrl: String?
    let updateFrequency: String?
    let tracks: [ToplistTrackPreview]
    let playCount: Int

    init(
        id: Int,
        name: String,
        coverImgUrl: String?,
        updateFrequency: String?,
        tracks: [ToplistTrackPreview],
        playCount: Int
    ) {
        self.id = id
        self.name = name
        self.coverImgUrl = coverImgUrl
        self.updateFrequency = updateFrequency
        self.tracks = tracks
        self.playCount = playCount
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, coverImgUrl, picUrl, updateFrequency, tracks, playCount
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
        coverImgUrl = (try? c.decode(String.self, forKey: .coverImgUrl))
            ?? (try? c.decode(String.self, forKey: .picUrl))
        updateFrequency = try? c.decode(String.self, forKey: .updateFrequency)
        tracks = (try? c.decode([ToplistTrackPreview].self, forKey: .tracks)) ?? []
        playCount = Int((try? c.decode(Double.self, forKey: .playCount)) ?? 0)
    }
}

struct ToplistTrackPreview: Codable, Hashable {
    let first: String
    let second: String
}

// MARK: - Lyrics

struct LyricResponse: Decodable {
    struct LyricBody: Decodable {
        let lyric: String?
    }

    let lrc: LyricBody?
    let tlyric: LyricBody?
    let romalrc: LyricBody?
    /// Verbatim (word-by-word) lyrics for karaoke highlighting; only present
    /// on the `/song/lyric/v1` endpoint and only for songs that have them.
    let yrc: LyricBody?
    let ytlrc: LyricBody?
    let yromalrc: LyricBody?
    let lyricUser: LyricContributor?
    let transUser: LyricContributor?
    let nolyric: Bool?
    let uncollected: Bool?
    let pureMusic: Bool?
}

struct LyricContributor: Decodable {
    let nickname: String?
}

// MARK: - Official account song URL

struct SongURLData: Decodable, Hashable, Sendable {
    let id: Int
    let url: String?
    let br: Int
    let size: Int
    let type: String?
    let level: String?
    let fee: Int
    let freeTrialInfo: FreeTrialInfo?
    let time: Int
    /// Whether the account has paid for this track (paid albums).
    let payed: Bool?

    private enum CodingKeys: String, CodingKey {
        case id, url, br, size, type, level, fee, freeTrialInfo, time, payed
    }

    init(id: Int, url: String?, br: Int, size: Int, type: String?, level: String?,
         fee: Int, freeTrialInfo: FreeTrialInfo?, time: Int, payed: Bool? = nil) {
        self.id = id
        self.url = url
        self.br = br
        self.size = size
        self.type = type
        self.level = level
        self.fee = fee
        self.freeTrialInfo = freeTrialInfo
        self.time = time
        self.payed = payed
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        url = try? c.decode(String.self, forKey: .url)
        br = (try? c.decode(Int.self, forKey: .br)) ?? 0
        size = (try? c.decode(Int.self, forKey: .size)) ?? 0
        type = try? c.decode(String.self, forKey: .type)
        level = try? c.decode(String.self, forKey: .level)
        fee = (try? c.decode(Int.self, forKey: .fee)) ?? 0
        freeTrialInfo = try? c.decode(FreeTrialInfo.self, forKey: .freeTrialInfo)
        time = (try? c.decode(Int.self, forKey: .time)) ?? 0
        payed = try? c.decode(Bool.self, forKey: .payed)
    }
}

struct FreeTrialInfo: Codable, Hashable, Sendable {
    let start: Int?
    let end: Int?
}

// MARK: - Cloud disk

/// A cloud-disk entry. The real payload nests metadata under `privateCloud`
/// and the playable track under `simpleSong`; older docs show flat fields,
/// so both shapes are tolerated.
struct CloudSongItem: Decodable, Hashable, Identifiable {
    let songId: Int
    let songName: String?
    let artist: String?
    let fileSize: Int
    let simpleSong: Track?

    var id: Int { songId }

    init(
        songId: Int,
        songName: String?,
        artist: String?,
        fileSize: Int,
        simpleSong: Track?
    ) {
        self.songId = songId
        self.songName = songName
        self.artist = artist
        self.fileSize = fileSize
        self.simpleSong = simpleSong
    }

    private enum CodingKeys: String, CodingKey {
        case songId, songName, artist, fileSize, simpleSong, privateCloud
    }

    private struct PrivateCloud: Decodable {
        let songId: Int?
        let song: String?
        let artist: String?
        let fileSize: Int?
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let nested = try? c.decode(PrivateCloud.self, forKey: .privateCloud)
        simpleSong = try? c.decode(Track.self, forKey: .simpleSong)
        songId = (try? c.decode(Int.self, forKey: .songId))
            ?? nested?.songId ?? simpleSong?.id ?? 0
        songName = (try? c.decode(String.self, forKey: .songName))
            ?? nested?.song ?? simpleSong?.name
        artist = (try? c.decode(String.self, forKey: .artist)) ?? nested?.artist
        fileSize = (try? c.decode(Int.self, forKey: .fileSize)) ?? nested?.fileSize ?? 0
    }
}

// MARK: - Play record

struct PlayRecordItem: Decodable, Hashable {
    let playCount: Int
    let score: Int
    let song: Track

    init(playCount: Int, score: Int, song: Track) {
        self.playCount = playCount
        self.score = score
        self.song = song
    }

    private enum CodingKeys: String, CodingKey {
        case playCount, score, song
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        playCount = (try? c.decode(Int.self, forKey: .playCount)) ?? 0
        score = (try? c.decode(Int.self, forKey: .score)) ?? 0
        song = try c.decode(Track.self, forKey: .song)
    }
}

// MARK: - Formatting helpers

enum Formatters {
    private static var usesChineseUnits: Bool {
        Locale.current.language.languageCode?.identifier == "zh"
    }

    static func playCount(_ count: Int) -> String {
        if usesChineseUnits {
            switch count {
            case 100_000_000...:
                return String(format: "%.1f亿", Double(count) / 100_000_000)
            case 10_000...:
                return String(format: "%.1f万", Double(count) / 10_000)
            default:
                return String(count)
            }
        }
        switch count {
        case 1_000_000_000...:
            return String(format: "%.1fB", Double(count) / 1_000_000_000)
        case 1_000_000...:
            return String(format: "%.1fM", Double(count) / 1_000_000)
        case 10_000...:
            return String(format: "%.1fK", Double(count) / 1_000)
        default:
            return String(count)
        }
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    static func longDuration(_ seconds: TimeInterval) -> String {
        let total = Int(seconds)
        if total >= 3600 {
            return String(localized: "\(total / 3600) 小时 \((total % 3600) / 60) 分钟")
        }
        return String(localized: "\(total / 60) 分钟")
    }

    /// Cached: creating a DateFormatter per row is a known scroll hitch.
    /// The formatter is never mutated after creation, so concurrent
    /// `string(from:)` calls are safe.
    private static let dayFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd"
        return fmt
    }()

    static func date(fromMS ms: Int) -> String {
        guard ms > 0 else { return "" }
        let date = Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
        return dayFormatter.string(from: date)
    }

    private static let clockFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm"
        return fmt
    }()

    static func clockTime(_ date: Date) -> String {
        clockFormatter.string(from: date)
    }
}

extension String {
    /// Memoized results for `resizedImageURL`: the transform runs a regex
    /// and view bodies call it per row per render. The mapping is a pure
    /// function of (string, size), so caching cannot change behavior.
    private static let resizedImageURLCache = ResizedImageURLCache()

    /// Applies NetEase's resize query only to NetEase URLs, and upgrades
    /// QQ's path-encoded size token for large requests. Other providers
    /// either encode the size in the path or ignore the query,
    /// and some of them reject the extra `param` item altogether.
    func resizedImageURL(_ size: Int) -> URL? {
        if let cached = Self.resizedImageURLCache.value(for: self, size: size) {
            return cached
        }
        let result = computeResizedImageURL(size)
        Self.resizedImageURLCache.store(result, for: self, size: size)
        return result
    }

    private func computeResizedImageURL(_ size: Int) -> URL? {
        var s = replacingOccurrences(of: "http://", with: "https://")
            .replacingOccurrences(of: "{size}", with: String(size))
        if s.contains("music.126.net") {
            // Idempotent: call sites may resize an already-resized URL
            // (e.g. a card resizing a URL its caller sized); replace the
            // existing param instead of stacking a second one.
            if s.range(of: "param=[0-9]+y[0-9]+", options: .regularExpression) != nil {
                s = s.replacingOccurrences(
                    of: "param=[0-9]+y[0-9]+",
                    with: "param=\(size)y\(size)",
                    options: .regularExpression
                )
            } else {
                s += s.contains("?") ? "&param=\(size)y\(size)" : "?param=\(size)y\(size)"
            }
        }
        if size >= 800, s.contains("y.gtimg.cn/music/photo_new/") {
            // QQ 封面尺寸编码在路径令牌 R{宽}x{高}M 里（曲目
            // picUrl 多为 R500x500M、专辑 R300x300M），此前对
            // QQ 链接不做任何改写，锁屏/播放页按大图请求也
            // 只拿到 300/500px 源图。QQ 图床最高标准档为
            // 800：大图请求（≥800）时把令牌升到 R800x800M；
            // 小图请求保持原样，仍由 ImageCache 解码降采样。
            if let range = s.range(of: "R[0-9]+x[0-9]+M", options: .regularExpression) {
                let token = String(s[range])
                let digits = token.dropFirst().dropLast().split(separator: "x")
                if let current = digits.first.flatMap({ Int($0) }), current < 800 {
                    s = s.replacingOccurrences(of: token, with: "R800x800M")
                }
            }
        }
        return URL(string: s)
    }
}


/// Bounded, lock-guarded memo for `String.resizedImageURL`.
private final class ResizedImageURLCache: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: URL] = [:]

    func value(for string: String, size: Int) -> URL? {
        lock.lock()
        defer { lock.unlock() }
        return storage["\(size)|\(string)"]
    }

    func store(_ url: URL?, for string: String, size: Int) {
        guard let url else { return }
        lock.lock()
        defer { lock.unlock() }
        if storage.count >= 1024 { storage.removeAll(keepingCapacity: true) }
        storage["\(size)|\(string)"] = url
    }
}

/// Builds a NetEase artwork URL from a numeric picture id, for responses
/// that carry `picId` without a ready `picUrl`. The id is XORed with a
/// fixed magic string, MD5-hashed and base64url-encoded into the CDN path.
func neteaseArtworkURLString(picID: Int64?) -> String? {
    guard let picID, picID > 0 else { return nil }
    let source = Array(String(picID).utf8)
    let magic = Array("3go8&$8*3*3h0k(2)2".utf8)
    let encrypted = Data(source.enumerated().map { index, byte in
        byte ^ magic[index % magic.count]
    })
    let digest = Data(Insecure.MD5.hash(data: encrypted))
    let encodedID = digest.base64EncodedString()
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "+", with: "-")
    return "https://p1.music.126.net/\(encodedID)/\(picID).jpg"
}

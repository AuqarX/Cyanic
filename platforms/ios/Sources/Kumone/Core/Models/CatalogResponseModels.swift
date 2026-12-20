import Foundation

/// 目录响应模型（阶段4自 NeteaseAPI 迁出）：插件供数仍以
/// 这六个结构为页面口径，LXCatalogService 插件腿直接
/// 构造它们。已删 privileges 字段（插件恒无此数据）；
/// Decodable 容错：旧缓存 JSON 中的 privileges 等未知
/// 键被忽略，缺失字段按默认值解码，不因字段增减整包
/// 失败。

struct CloudResponse: Decodable {
    let data: [CloudSongItem]?
    let hasMore: Bool?
    /// Bytes; served as a number or a numeric string depending on account age.
    let size: Int64?
    let maxSize: Int64?

    init(data: [CloudSongItem]?, hasMore: Bool?, size: Int64?, maxSize: Int64?) {
        self.data = data
        self.hasMore = hasMore
        self.size = size
        self.maxSize = maxSize
    }

    private enum CodingKeys: String, CodingKey {
        case data, hasMore, size, maxSize
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        data = try? c.decode([CloudSongItem].self, forKey: .data)
        hasMore = try? c.decode(Bool.self, forKey: .hasMore)
        size = (try? c.decode(Int64.self, forKey: .size))
            ?? (try? c.decode(String.self, forKey: .size)).flatMap(Int64.init)
        maxSize = (try? c.decode(Int64.self, forKey: .maxSize))
            ?? (try? c.decode(String.self, forKey: .maxSize)).flatMap(Int64.init)
    }
}

struct PlaylistDetailResponse: Decodable {
    var playlist: PlaylistDetail

    init(playlist: PlaylistDetail) {
        self.playlist = playlist
    }

    private enum CodingKeys: String, CodingKey {
        case playlist
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        playlist = try c.decode(PlaylistDetail.self, forKey: .playlist)
    }
}

struct SongDetailResponse: Decodable {
    let songs: [Track]

    init(songs: [Track]) {
        self.songs = songs
    }

    private enum CodingKeys: String, CodingKey {
        case songs
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        songs = (try? c.decode([Track].self, forKey: .songs)) ?? []
    }
}

struct ArtistResponse: Decodable {
    let artist: ArtistSummary
    let hotSongs: [Track]

    init(artist: ArtistSummary, hotSongs: [Track]) {
        self.artist = artist
        self.hotSongs = hotSongs
    }

    private enum CodingKeys: String, CodingKey {
        case artist, hotSongs
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        artist = try c.decode(ArtistSummary.self, forKey: .artist)
        hotSongs = (try? c.decode([Track].self, forKey: .hotSongs)) ?? []
    }
}

struct ArtistSongsResponse: Decodable {
    let tracks: [Track]
    let total: Int?
    let more: Bool?
    /// 服务端原始行数（build127）：分页偏移按原始
    /// 行数推进，解析丢弃的行不造成重复拉取。
    var rawCount: Int = 0

    init(tracks: [Track], total: Int?, more: Bool?, rawCount: Int = 0) {
        self.tracks = tracks
        self.total = total
        self.more = more
        self.rawCount = rawCount
    }

    private enum CodingKeys: String, CodingKey {
        case tracks, total, more, rawCount
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        tracks = (try? c.decode([Track].self, forKey: .tracks)) ?? []
        total = try? c.decode(Int.self, forKey: .total)
        more = try? c.decode(Bool.self, forKey: .more)
        rawCount = (try? c.decode(Int.self, forKey: .rawCount)) ?? tracks.count
    }
}

struct ArtistAlbumsResponse: Decodable {
    let hotAlbums: [AlbumSummary]
    let more: Bool?

    init(hotAlbums: [AlbumSummary], more: Bool?) {
        self.hotAlbums = hotAlbums
        self.more = more
    }

    private enum CodingKeys: String, CodingKey {
        case hotAlbums, more
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hotAlbums = (try? c.decode([AlbumSummary].self, forKey: .hotAlbums)) ?? []
        more = try? c.decode(Bool.self, forKey: .more)
    }
}

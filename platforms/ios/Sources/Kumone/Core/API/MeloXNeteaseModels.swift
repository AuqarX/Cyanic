import Foundation

/// NetEase response models ported from MeloX (`MeloX/Core/Models`).
/// Decoding follows MeloX field for field; a few extra fields MeloX does
/// not need (privileges, `specialType`, translated names, comment counts…)
/// are decoded alongside so the adapter can fill Echo's view models without
/// a second request. Type names carry a `MeloX` prefix to avoid colliding
/// with Echo's own model types.

// MARK: - Audio availability (MeloX SongAudioAvailability)

nonisolated struct MeloXSongAudioResource: Codable, Hashable, Sendable {
    let bitrate: Int?
    let fileID: Int64?
    let size: Int64?
    let volumeDelta: Double?
    let sampleRate: Int?

    enum CodingKeys: String, CodingKey {
        case bitrate = "br"
        case fileID = "fid"
        case size
        case volumeDelta = "vd"
        case sampleRate = "sr"
    }
}

nonisolated struct MeloXSongAudioAvailability: Codable, Hashable, Sendable {
    static let unknown = MeloXSongAudioAvailability()

    let standard: MeloXSongAudioResource?
    let medium: MeloXSongAudioResource?
    let high: MeloXSongAudioResource?
    let lossless: MeloXSongAudioResource?
    let hiResolution: MeloXSongAudioResource?
    let highDefinitionSurround: MeloXSongAudioResource?
    let immersiveSurround: MeloXSongAudioResource?
    let ultraClearMaster: MeloXSongAudioResource?
    let isKnown: Bool

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case standard = "l"
        case medium = "m"
        case high = "h"
        case lossless = "sq"
        case hiResolution = "hr"
        case highDefinitionSurround = "je"
        case immersiveSurround = "sk"
        case ultraClearMaster = "jm"
        case isKnown = "_meloxAudioAvailabilityKnown"
    }

    private init() {
        standard = nil
        medium = nil
        high = nil
        lossless = nil
        hiResolution = nil
        highDefinitionSurround = nil
        immersiveSurround = nil
        ultraClearMaster = nil
        isKnown = false
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        standard = try container.decodeIfPresent(
            MeloXSongAudioResource.self,
            forKey: .standard
        )
        medium = try container.decodeIfPresent(
            MeloXSongAudioResource.self,
            forKey: .medium
        )
        high = try container.decodeIfPresent(
            MeloXSongAudioResource.self,
            forKey: .high
        )
        lossless = try container.decodeIfPresent(
            MeloXSongAudioResource.self,
            forKey: .lossless
        )
        hiResolution = try container.decodeIfPresent(
            MeloXSongAudioResource.self,
            forKey: .hiResolution
        )
        highDefinitionSurround = try container.decodeIfPresent(
            MeloXSongAudioResource.self,
            forKey: .highDefinitionSurround
        )
        immersiveSurround = try container.decodeIfPresent(
            MeloXSongAudioResource.self,
            forKey: .immersiveSurround
        )
        ultraClearMaster = try container.decodeIfPresent(
            MeloXSongAudioResource.self,
            forKey: .ultraClearMaster
        )
        isKnown = try container.decodeIfPresent(
            Bool.self,
            forKey: .isKnown
        ) ?? CodingKeys.allCases
            .filter { $0 != .isKnown }
            .contains { container.contains($0) }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(standard, forKey: .standard)
        try container.encodeIfPresent(medium, forKey: .medium)
        try container.encodeIfPresent(high, forKey: .high)
        try container.encodeIfPresent(lossless, forKey: .lossless)
        try container.encodeIfPresent(hiResolution, forKey: .hiResolution)
        try container.encodeIfPresent(
            highDefinitionSurround,
            forKey: .highDefinitionSurround
        )
        try container.encodeIfPresent(
            immersiveSurround,
            forKey: .immersiveSurround
        )
        try container.encodeIfPresent(
            ultraClearMaster,
            forKey: .ultraClearMaster
        )
        if isKnown {
            try container.encode(true, forKey: .isKnown)
        }
    }

    func supports(apiLevel: String) -> Bool? {
        guard isKnown else { return nil }
        return switch apiLevel {
        case "standard":
            standard != nil
        case "exhigh":
            high != nil
        case "lossless":
            lossless != nil
        case "hires":
            hiResolution != nil
        case "jyeffect":
            highDefinitionSurround != nil
        case "sky":
            immersiveSurround != nil
        case "jymaster":
            ultraClearMaster != nil
        default:
            false
        }
    }
}

// MARK: - Playback quality (MeloX MusicQuality)

nonisolated enum MeloXMusicQuality:
    String,
    CaseIterable,
    Identifiable,
    Codable,
    Sendable
{
    case standard = "128000"
    case high = "320000"
    case lossless = "flac"
    case hiResolution = "hires"
    case highDefinitionSurround = "jyeffect"
    case immersiveSurround = "sky"
    case ultraClearMaster = "jymaster"

    var id: String { rawValue }

    var apiLevel: String {
        switch self {
        case .standard: "standard"
        case .high: "exhigh"
        case .lossless: "lossless"
        case .hiResolution: "hires"
        case .highDefinitionSurround: "jyeffect"
        case .immersiveSurround: "sky"
        case .ultraClearMaster: "jymaster"
        }
    }

    init?(apiLevel: String) {
        guard let quality = Self.allCases.first(where: {
            $0.apiLevel == apiLevel
        }) else {
            return nil
        }
        self = quality
    }

    var requiresImmersiveType: Bool {
        self == .immersiveSurround
    }

    var playbackFallbacks: [MeloXMusicQuality] {
        switch self {
        case .standard:
            [.standard]
        case .high:
            [.high, .standard]
        case .lossless:
            [.lossless, .high, .standard]
        case .hiResolution:
            [.hiResolution, .lossless, .high, .standard]
        case .highDefinitionSurround:
            [.highDefinitionSurround, .lossless, .high, .standard]
        case .immersiveSurround:
            [
                .immersiveSurround,
                .highDefinitionSurround,
                .lossless,
                .high,
                .standard,
            ]
        case .ultraClearMaster:
            [.ultraClearMaster, .hiResolution, .lossless, .high, .standard]
        }
    }

    func playbackCandidates(
        for availability: MeloXSongAudioAvailability
    ) -> [MeloXMusicQuality] {
        playbackFallbacks.filter {
            availability.supports(apiLevel: $0.apiLevel) != false
        }
    }
}

// MARK: - Music models (MeloX MusicModels)

nonisolated struct MeloXArtist: Codable, Hashable, Identifiable {
    let id: Int
    let name: String
    let picURL: String?
    let avatarURL: String?
    let aliases: [String]
    let isFollowed: Bool
    let briefDesc: String?
    let musicSize: Int?
    let albumSize: Int?
    let mvSize: Int?

    enum CodingKeys: String, CodingKey {
        case id, name, alias, picUrl, img1v1Url
        case isFollowed = "followed"
        case briefDesc, musicSize, albumSize, mvSize
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(Int.self, forKey: .id) ?? 0
        name = try container.decodeIfPresent(String.self, forKey: .name)
            ?? "未知歌手"
        picURL = try container.decodeIfPresent(String.self, forKey: .picUrl)
        avatarURL = try container.decodeIfPresent(String.self, forKey: .img1v1Url)
        aliases = try container.decodeIfPresent([String].self, forKey: .alias) ?? []
        isFollowed = try container.decodeIfPresent(
            Bool.self,
            forKey: .isFollowed
        ) ?? false
        briefDesc = try container.decodeIfPresent(String.self, forKey: .briefDesc)
        musicSize = try container.decodeIfPresent(Int.self, forKey: .musicSize)
        albumSize = try container.decodeIfPresent(Int.self, forKey: .albumSize)
        mvSize = try container.decodeIfPresent(Int.self, forKey: .mvSize)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encodeIfPresent(picURL, forKey: .picUrl)
        try container.encodeIfPresent(avatarURL, forKey: .img1v1Url)
        try container.encode(aliases, forKey: .alias)
        try container.encode(isFollowed, forKey: .isFollowed)
        try container.encodeIfPresent(briefDesc, forKey: .briefDesc)
        try container.encodeIfPresent(musicSize, forKey: .musicSize)
        try container.encodeIfPresent(albumSize, forKey: .albumSize)
        try container.encodeIfPresent(mvSize, forKey: .mvSize)
    }
}

nonisolated struct MeloXAlbum: Codable, Hashable, Identifiable {
    let id: Int
    let name: String
    let picURL: String?
    let picID: Int64?
    let artists: [MeloXArtist]
    let publishTime: Double?
    let size: Int?
    let type: String?
    let albumDescription: String?
    /// Decoded for Echo's album models; MeloX does not carry these.
    let subType: String?
    let aliases: [String]
    let company: String?

    enum CodingKeys: String, CodingKey {
        case id, name, picUrl, blurPicUrl, artists, artist
        case pic, picStr = "pic_str", picId, picIdStr = "picId_str"
        case publishTime, size, type, description
        case subType, alia, alias, company
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(Int.self, forKey: .id) ?? 0
        name = try container.decodeIfPresent(String.self, forKey: .name)
            ?? "未知专辑"
        picURL = try container.decodeIfPresent(String.self, forKey: .picUrl)
            ?? container.decodeIfPresent(String.self, forKey: .blurPicUrl)
        picID = try Self.decodePicID(from: container)
        if let decodedArtists = try container.decodeIfPresent([MeloXArtist].self, forKey: .artists) {
            artists = decodedArtists
        } else if let artist = try container.decodeIfPresent(MeloXArtist.self, forKey: .artist) {
            artists = [artist]
        } else {
            artists = []
        }
        publishTime = try container.decodeIfPresent(Double.self, forKey: .publishTime)
        size = try container.decodeIfPresent(Int.self, forKey: .size)
        type = try container.decodeIfPresent(String.self, forKey: .type)
        albumDescription = try container.decodeIfPresent(String.self, forKey: .description)
        subType = try container.decodeIfPresent(String.self, forKey: .subType)
        aliases = try container.decodeIfPresent([String].self, forKey: .alia)
            ?? container.decodeIfPresent([String].self, forKey: .alias) ?? []
        company = try container.decodeIfPresent(String.self, forKey: .company)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encodeIfPresent(picURL, forKey: .picUrl)
        try container.encodeIfPresent(picID, forKey: .pic)
        try container.encode(artists, forKey: .artists)
        try container.encodeIfPresent(publishTime, forKey: .publishTime)
        try container.encodeIfPresent(size, forKey: .size)
        try container.encodeIfPresent(type, forKey: .type)
        try container.encodeIfPresent(albumDescription, forKey: .description)
    }

    private static func decodePicID(
        from container: KeyedDecodingContainer<CodingKeys>
    ) throws -> Int64? {
        for key in [CodingKeys.pic, .picId] {
            if let value = try? container.decode(Int64.self, forKey: key) {
                return value
            }
            if let value = try? container.decode(String.self, forKey: key),
               let parsed = Int64(value) {
                return parsed
            }
        }
        for key in [CodingKeys.picStr, .picIdStr] {
            if let value = try? container.decode(String.self, forKey: key),
               let parsed = Int64(value) {
                return parsed
            }
        }
        return nil
    }
}

/// Playability flags from the parallel `privileges` arrays and the
/// `privilege` object embedded in some song payloads.
nonisolated struct MeloXTrackPrivilege: Codable, Hashable, Sendable {
    let id: Int
    let fee: Int?
    let pl: Int?
    let st: Int?
    let cs: Bool?
    let maxbr: Int?
    let payed: Int?
    let subp: Int?
    let fl: Int?

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? container.decodeIfPresent(Int.self, forKey: .id)) ?? 0
        fee = try? container.decodeIfPresent(Int.self, forKey: .fee)
        pl = try? container.decodeIfPresent(Int.self, forKey: .pl)
        st = try? container.decodeIfPresent(Int.self, forKey: .st)
        cs = try? container.decodeIfPresent(Bool.self, forKey: .cs)
        maxbr = try? container.decodeIfPresent(Int.self, forKey: .maxbr)
        payed = try? container.decodeIfPresent(Int.self, forKey: .payed)
        subp = try? container.decodeIfPresent(Int.self, forKey: .subp)
        fl = try? container.decodeIfPresent(Int.self, forKey: .fl)
    }

    private enum CodingKeys: String, CodingKey {
        case id, fee, pl, st, cs, maxbr, payed, subp, fl
    }
}

nonisolated struct MeloXSong: Codable, Hashable, Identifiable {
    let id: Int
    let name: String
    let artists: [MeloXArtist]
    let album: MeloXAlbum?
    let durationMS: Int
    let trackNumber: Int?
    let disc: String?
    let fee: Int?
    let aliases: [String]
    let popularity: Int?
    let publishTime: Double?
    let copyright: Int?
    let musicVideoID: Int?
    let audioAvailability: MeloXSongAudioAvailability
    /// Decoded for Echo's track model; MeloX does not carry these.
    let transNames: [String]
    let noCopyright: Bool
    let isCloud: Bool
    let embeddedPrivilege: MeloXTrackPrivilege?

    enum CodingKeys: String, CodingKey {
        case id, name, ar, artists, al, album, dt, duration, no, cd, fee
        case aliases = "alia"
        case transNames = "tns"
        case popularity = "pop"
        case publishTime, copyright
        case musicVideoID = "mv"
        case noCopyrightRcmd, pc, privilege
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(Int.self, forKey: .id) ?? 0
        name = try container.decodeIfPresent(String.self, forKey: .name)
            ?? "未知歌曲"
        artists = try container.decodeIfPresent([MeloXArtist].self, forKey: .ar)
            ?? container.decodeIfPresent([MeloXArtist].self, forKey: .artists)
            ?? []
        album = try container.decodeIfPresent(MeloXAlbum.self, forKey: .al)
            ?? container.decodeIfPresent(MeloXAlbum.self, forKey: .album)
        durationMS = try container.decodeIfPresent(Int.self, forKey: .dt)
            ?? container.decodeIfPresent(Int.self, forKey: .duration)
            ?? 0
        trackNumber = try container.decodeIfPresent(Int.self, forKey: .no)
        disc = try container.decodeIfPresent(String.self, forKey: .cd)
        fee = try container.decodeIfPresent(Int.self, forKey: .fee)
        aliases = try container.decodeIfPresent([String].self, forKey: .aliases) ?? []
        transNames = try container.decodeIfPresent([String].self, forKey: .transNames) ?? []
        popularity = try container.decodeIfPresent(Int.self, forKey: .popularity)
        publishTime = try container.decodeIfPresent(Double.self, forKey: .publishTime)
        copyright = try container.decodeIfPresent(Int.self, forKey: .copyright)
        musicVideoID = try container.decodeIfPresent(Int.self, forKey: .musicVideoID)
        noCopyright = container.contains(.noCopyrightRcmd)
            && (try? container.decodeNil(forKey: .noCopyrightRcmd)) == false
        isCloud = container.contains(.pc)
            && (try? container.decodeNil(forKey: .pc)) == false
        embeddedPrivilege = try? container.decodeIfPresent(
            MeloXTrackPrivilege.self,
            forKey: .privilege
        )
        audioAvailability = try MeloXSongAudioAvailability(from: decoder)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(artists, forKey: .ar)
        try container.encodeIfPresent(album, forKey: .al)
        try container.encode(durationMS, forKey: .dt)
        try container.encodeIfPresent(trackNumber, forKey: .no)
        try container.encodeIfPresent(disc, forKey: .cd)
        try container.encodeIfPresent(fee, forKey: .fee)
        try container.encode(aliases, forKey: .aliases)
        try container.encode(transNames, forKey: .transNames)
        try container.encodeIfPresent(popularity, forKey: .popularity)
        try container.encodeIfPresent(publishTime, forKey: .publishTime)
        try container.encodeIfPresent(copyright, forKey: .copyright)
        try container.encodeIfPresent(musicVideoID, forKey: .musicVideoID)
        try audioAvailability.encode(to: encoder)
    }
}

struct MeloXUserSummary: Codable, Hashable {
    let userID: Int
    let nickname: String
    /// Decoded for Echo's playlist creator model.
    let avatarURLString: String?

    enum CodingKeys: String, CodingKey {
        case userID = "userId"
        case nickname
        case avatarURLString = "avatarUrl"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        userID = try container.decodeIfPresent(Int.self, forKey: .userID) ?? 0
        nickname = try container.decodeIfPresent(String.self, forKey: .nickname)
            ?? "网易云音乐"
        avatarURLString = try container.decodeIfPresent(String.self, forKey: .avatarURLString)
    }
}

struct MeloXTrackReference: Codable, Hashable {
    let id: Int
}

struct MeloXPlaylist: Codable, Hashable, Identifiable {
    let id: Int
    let name: String
    let coverURLString: String?
    let playlistDescription: String?
    var trackCount: Int
    let playCount: Int
    let updateFrequency: String?
    let toplistType: String?
    let copywriter: String?
    let creator: MeloXUserSummary?
    var tracks: [MeloXSong]
    var trackIDs: [MeloXTrackReference]
    let subscribed: Bool
    /// Decoded for Echo's playlist models; MeloX does not carry these.
    let specialType: Int
    let privacy: Int
    let updateTime: Int
    let subscribedCount: Int

    var isOfficialToplist: Bool {
        !(toplistType?.isEmpty ?? true)
    }

    enum CodingKeys: String, CodingKey {
        case id, name, coverImgUrl, picUrl, description, trackCount, playCount
        case updateFrequency, copywriter, creator, tracks, trackIds, subscribed
        case toplistType = "ToplistType"
        case specialType, privacy, updateTime, subscribedCount
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(Int.self, forKey: .id) ?? 0
        name = try container.decodeIfPresent(String.self, forKey: .name)
            ?? "未知歌单"
        coverURLString = try container.decodeIfPresent(String.self, forKey: .coverImgUrl)
            ?? container.decodeIfPresent(String.self, forKey: .picUrl)
        playlistDescription = try container.decodeIfPresent(String.self, forKey: .description)
        trackCount = try container.decodeIfPresent(Int.self, forKey: .trackCount) ?? 0
        playCount = try container.decodeIfPresent(Int.self, forKey: .playCount) ?? 0
        updateFrequency = try container.decodeIfPresent(String.self, forKey: .updateFrequency)
        toplistType = try container.decodeIfPresent(String.self, forKey: .toplistType)
        copywriter = try container.decodeIfPresent(String.self, forKey: .copywriter)
        // Nested payloads are best-effort: one malformed creator/track
        // entry must not fail the whole playlist list decode.
        creator = (try? container.decodeIfPresent(MeloXUserSummary.self, forKey: .creator)) ?? nil
        tracks = (try? container.decodeIfPresent([MeloXSong].self, forKey: .tracks)) ?? []
        trackIDs = (try? container.decodeIfPresent([MeloXTrackReference].self, forKey: .trackIds)) ?? []
        subscribed = try container.decodeIfPresent(Bool.self, forKey: .subscribed) ?? false
        specialType = try container.decodeIfPresent(Int.self, forKey: .specialType) ?? 0
        privacy = try container.decodeIfPresent(Int.self, forKey: .privacy) ?? 0
        updateTime = try container.decodeIfPresent(Int.self, forKey: .updateTime) ?? 0
        subscribedCount = try container.decodeIfPresent(Int.self, forKey: .subscribedCount) ?? 0
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encodeIfPresent(coverURLString, forKey: .coverImgUrl)
        try container.encodeIfPresent(playlistDescription, forKey: .description)
        try container.encode(trackCount, forKey: .trackCount)
        try container.encode(playCount, forKey: .playCount)
        try container.encodeIfPresent(updateFrequency, forKey: .updateFrequency)
        try container.encodeIfPresent(toplistType, forKey: .toplistType)
        try container.encodeIfPresent(copywriter, forKey: .copywriter)
        try container.encodeIfPresent(creator, forKey: .creator)
        try container.encode(tracks, forKey: .tracks)
        try container.encode(trackIDs, forKey: .trackIds)
        try container.encode(subscribed, forKey: .subscribed)
    }
}

// MARK: - API responses (MeloX APIResponses)

struct MeloXPersonalizedResponse: Decodable {
    let result: [MeloXPlaylist]
}

struct MeloXNewAlbumsResponse: Decodable {
    let albums: [MeloXAlbum]
}

struct MeloXToplistsResponse: Decodable {
    let list: [MeloXToplistEntry]
}

/// A toplist entry: a MeloX playlist plus the three-song preview the
/// toplist payload embeds (`tracks: [{first, second}]`).
struct MeloXToplistEntry: Decodable {
    let playlist: MeloXPlaylist
    let previewTracks: [MeloXToplistPreview]

    private enum CodingKeys: String, CodingKey {
        case tracks
    }

    init(from decoder: Decoder) throws {
        playlist = try MeloXPlaylist(from: decoder)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        previewTracks = (try? container.decodeIfPresent(
            [MeloXToplistPreview].self,
            forKey: .tracks
        )) ?? []
    }
}

struct MeloXToplistPreview: Decodable, Hashable {
    let first: String
    let second: String

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        first = (try? container.decodeIfPresent(String.self, forKey: .first)) ?? ""
        second = (try? container.decodeIfPresent(String.self, forKey: .second)) ?? ""
    }

    private enum CodingKeys: String, CodingKey {
        case first, second
    }
}

struct MeloXTopPlaylistsResponse: Decodable {
    let playlists: [MeloXPlaylist]
    let more: Bool?
    /// Decoded for Echo's paged playlist responses.
    let total: Int?
    let lasttime: Int?
}

struct MeloXPlaylistDetailResponse: Decodable {
    let playlist: MeloXPlaylist
    /// Decoded for Echo's playability flags; MeloX does not carry these.
    let privileges: [MeloXTrackPrivilege]?
}

struct MeloXSongDetailResponse: Decodable {
    let songs: [MeloXSong]
    let privileges: [MeloXTrackPrivilege]?
}

struct MeloXSongURLResponse: Decodable {
    let data: [MeloXSongURL]

    private enum CodingKeys: String, CodingKey {
        case data
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        data = (try? container.decodeIfPresent([MeloXSongURL].self, forKey: .data)) ?? []
    }
}

struct MeloXSongURL: Decodable {
    let id: Int
    let url: String?
    let bitrate: Int?
    let format: String?
    let level: String?
    let freeTrialInfo: MeloXFreeTrialInfo?
    /// Decoded for Echo's song-URL model; MeloX does not carry these.
    let size: Int?
    let fee: Int?
    let time: Int?
    let payed: Bool?

    enum CodingKeys: String, CodingKey {
        case id, url, level, size, fee, time, payed
        case bitrate = "br"
        case format = "type"
        case freeTrialInfo
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? container.decodeIfPresent(Int.self, forKey: .id)) ?? 0
        url = (try? container.decodeIfPresent(String.self, forKey: .url)) ?? nil
        bitrate = (try? container.decodeIfPresent(Int.self, forKey: .bitrate)) ?? nil
        format = (try? container.decodeIfPresent(String.self, forKey: .format)) ?? nil
        level = (try? container.decodeIfPresent(String.self, forKey: .level)) ?? nil
        freeTrialInfo = (try? container.decodeIfPresent(MeloXFreeTrialInfo.self, forKey: .freeTrialInfo)) ?? nil
        size = (try? container.decodeIfPresent(Int.self, forKey: .size)) ?? nil
        fee = (try? container.decodeIfPresent(Int.self, forKey: .fee)) ?? nil
        time = (try? container.decodeIfPresent(Int.self, forKey: .time)) ?? nil
        // The server sends `payed` as 0/1, not a JSON bool; decoding it as
        // Bool throws and used to fail the whole response.
        let payedBool = (try? container.decodeIfPresent(Bool.self, forKey: .payed)) ?? nil
        let payedInt = (try? container.decodeIfPresent(Int.self, forKey: .payed)) ?? nil
        payed = payedBool ?? payedInt.map { $0 != 0 }
    }
}

struct MeloXFreeTrialInfo: Decodable {
    let start: Int?
    let end: Int?
}

struct MeloXAlbumDetailResponse: Decodable {
    let album: MeloXAlbum
    let songs: [MeloXSong]
}

struct MeloXAlbumDynamicResponse: Decodable {
    let code: Int
    let isSub: Bool?
    /// Decoded for Echo's album detail header.
    let subCount: Int?
}

struct MeloXArtistDetailResponse: Decodable {
    let artist: MeloXArtist
    let hotSongs: [MeloXSong]
}

struct MeloXArtistAlbumsResponse: Decodable {
    let hotAlbums: [MeloXAlbum]
    /// Decoded for Echo's artist album paging.
    let more: Bool?
}

struct MeloXArtistToplistResponse: Decodable {
    let list: MeloXArtistToplist
}

struct MeloXArtistToplist: Decodable {
    let artists: [MeloXArtist]
}

/// /api/v1/artist/list（歌手分类列表）响应：热门歌手
/// 兜底数据源（#125）。
struct MeloXArtistListResponse: Decodable {
    let artists: [MeloXArtist]
}

struct MeloXSearchResponse: Decodable {
    let result: MeloXSearchPayload?
    /// NetEase answers search rejections (400/-460/301…) with a bare
    /// `{"code":…}` body and no `result`. Decoding the code lets the
    /// caller surface that failure instead of an empty result page.
    let code: Int?
    let message: String?
    let msg: String?

    var serverMessage: String? { message ?? msg }
}

struct MeloXSearchPayload: Decodable {
    let songs: [MeloXSong]?
    let albums: [MeloXAlbum]?
    let artists: [MeloXArtist]?
    let playlists: [MeloXPlaylist]?
    /// Decoded for Echo's search result counts.
    let songCount: Int?
    let albumCount: Int?
    let artistCount: Int?
    let playlistCount: Int?

    enum CodingKeys: String, CodingKey {
        case songs, albums, artists, playlists
        case songCount, albumCount, artistCount, playlistCount
    }
}

struct MeloXDailySongsResponse: Decodable {
    /// New accounts with no listening history get `"data": null`.
    let data: MeloXDailySongsData?
}

struct MeloXDailySongsData: Decodable {
    let dailySongs: [MeloXSong]
}

struct MeloXSimilarSongsResponse: Decodable {
    let songs: [MeloXSong]
}

struct MeloXLyricResponse: Decodable {
    let lrc: MeloXLyricContent?
    let yrc: MeloXLyricContent?
    let tlyric: MeloXLyricContent?
    let ytlrc: MeloXLyricContent?
    let romalrc: MeloXLyricContent?
    let yromalrc: MeloXLyricContent?
    let pureMusic: Bool?
    /// Decoded for Echo's lyric sheet; MeloX does not carry these.
    let lyricUser: MeloXLyricContributor?
    let transUser: MeloXLyricContributor?
    let nolyric: Bool?
    let uncollected: Bool?
}

struct MeloXLyricContent: Decodable {
    let lyric: String?
}

struct MeloXLyricContributor: Decodable {
    let nickname: String?
}

struct MeloXAccountResponse: Decodable {
    let code: Int
    let profile: MeloXAccountProfile?
}

struct MeloXLikedSongsResponse: Decodable {
    let code: Int
    let ids: [Int]
}

struct MeloXUserPlaylistsResponse: Decodable {
    let code: Int
    let playlist: [MeloXPlaylist]
    let more: Bool?
}

struct MeloXAPIStatusResponse: Decodable {
    let code: Int
    let message: String?

    enum CodingKeys: String, CodingKey {
        case code, message
    }
}

struct MeloXSubscribedAlbumsResponse: Decodable {
    let code: Int
    let albums: [MeloXAlbum]?
    let message: String?

    enum CodingKeys: String, CodingKey {
        case code
        case albums = "data"
        case message
    }
}

struct MeloXSubscribedArtistsResponse: Decodable {
    let code: Int
    let artists: [MeloXArtist]
    let hasMore: Bool?
    let count: Int?
    let message: String?

    enum CodingKeys: String, CodingKey {
        case code
        case artists = "data"
        case hasMore, count, message
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        code = try container.decodeIfPresent(Int.self, forKey: .code) ?? 200
        artists = try container.decodeIfPresent(
            [MeloXArtist].self,
            forKey: .artists
        ) ?? []
        hasMore = try container.decodeIfPresent(Bool.self, forKey: .hasMore)
        count = try container.decodeIfPresent(Int.self, forKey: .count)
        message = try container.decodeIfPresent(String.self, forKey: .message)
    }
}

struct MeloXPlaylistCreationResponse: Decodable {
    let code: Int
    let playlist: MeloXPlaylist?
    let message: String?
    /// Some accounts answer with a bare `id` instead of the playlist object.
    let id: Int?
}

struct MeloXPersonalFMResponse: Decodable {
    let code: Int
    let data: [MeloXSong]
    let message: String?

    enum CodingKeys: String, CodingKey {
        case code, data, message, msg
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        code = try container.decodeIfPresent(Int.self, forKey: .code) ?? 200
        data = try container.decodeIfPresent(
            [MeloXSong].self,
            forKey: .data
        ) ?? []
        message =
            try container.decodeIfPresent(String.self, forKey: .message)
            ?? container.decodeIfPresent(String.self, forKey: .msg)
    }
}

struct MeloXHomePersonalizedNewSongsResponse: Decodable {
    let code: Int
    let result: [MeloXHomePersonalizedNewSong]
    let message: String?

    enum CodingKeys: String, CodingKey {
        case code, result, message, msg
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        code = try container.decodeIfPresent(Int.self, forKey: .code) ?? 200
        result = try container.decodeIfPresent(
            [MeloXHomePersonalizedNewSong].self,
            forKey: .result
        ) ?? []
        message =
            try container.decodeIfPresent(String.self, forKey: .message)
            ?? container.decodeIfPresent(String.self, forKey: .msg)
    }
}

struct MeloXHomePersonalizedNewSong: Decodable {
    let id: Int
    let song: MeloXSong?
}

struct MeloXIntelligenceModeResponse: Decodable {
    let code: Int
    let data: [MeloXIntelligenceModeItem]
    let message: String?
}

struct MeloXIntelligenceModeItem: Decodable {
    let id: Int
}

struct MeloXRecommendResourceResponse: Decodable {
    let recommend: [MeloXPlaylist]
}

struct MeloXSimilarArtistsResponse: Decodable {
    let artists: [MeloXArtist]
}

// MARK: - Account models (MeloX AccountModels)

struct MeloXAccountProfile: Codable, Hashable, Identifiable {
    let id: Int
    let nickname: String
    let avatarURLString: String?
    let backgroundURLString: String?
    let signature: String?
    let follows: Int?
    let followeds: Int?
    let eventCount: Int?
    let playlistCount: Int?
    let playlistBeSubscribedCount: Int?
    /// Decoded for Echo's membership display; MeloX does not carry it.
    let vipType: Int?
    let level: Int?
    let listenSongs: Int?

    enum CodingKeys: String, CodingKey {
        case id = "userId"
        case nickname
        case avatarURLString = "avatarUrl"
        case backgroundURLString = "backgroundUrl"
        case signature
        case follows
        case followeds
        case eventCount
        case playlistCount
        case playlistBeSubscribedCount
        case vipType
        case level
        case listenSongs
    }
}

struct MeloXAccountDetailResponse: Decodable {
    let code: Int
    let profile: MeloXAccountProfile?
    let level: Int?
    let listenSongs: Int?
    let createDays: Int?
    let message: String?
}

// MARK: - Social models (MeloX NeteaseFollowsResponse)

struct MeloXSocialUser: Decodable, Hashable, Identifiable {
    let id: Int
    let nickname: String
    let avatarURLString: String?
    let backgroundURLString: String?
    let signature: String?
    let vipType: Int?
    let follows: Int?
    let followeds: Int?

    enum CodingKeys: String, CodingKey {
        case id = "userId"
        case nickname
        case avatarURLString = "avatarUrl"
        case backgroundURLString = "backgroundUrl"
        case signature
        case vipType
        case follows
        case followeds
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(Int.self, forKey: .id) ?? 0
        nickname = try container.decodeIfPresent(String.self, forKey: .nickname) ?? ""
        avatarURLString = try container.decodeIfPresent(String.self, forKey: .avatarURLString)
        backgroundURLString = try container.decodeIfPresent(String.self, forKey: .backgroundURLString)
        signature = try container.decodeIfPresent(String.self, forKey: .signature)
        vipType = try container.decodeIfPresent(Int.self, forKey: .vipType)
        follows = try container.decodeIfPresent(Int.self, forKey: .follows)
        followeds = try container.decodeIfPresent(Int.self, forKey: .followeds)
    }
}

struct MeloXFollowsResponse: Decodable {
    let code: Int
    let follow: [MeloXSocialUser]
    let more: Bool?
    let message: String?

    enum CodingKeys: String, CodingKey {
        case code, follow, more, message
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        code = try container.decodeIfPresent(Int.self, forKey: .code) ?? 200
        follow = try container.decodeIfPresent(
            [MeloXSocialUser].self,
            forKey: .follow
        ) ?? []
        more = try container.decodeIfPresent(Bool.self, forKey: .more)
        message = try container.decodeIfPresent(String.self, forKey: .message)
    }
}

struct MeloXFollowedsResponse: Decodable {
    let code: Int
    let followeds: [MeloXSocialUser]
    let more: Bool?
    let message: String?

    enum CodingKeys: String, CodingKey {
        case code, followeds, more, message
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        code = try container.decodeIfPresent(Int.self, forKey: .code) ?? 200
        followeds = try container.decodeIfPresent(
            [MeloXSocialUser].self,
            forKey: .followeds
        ) ?? []
        more = try container.decodeIfPresent(Bool.self, forKey: .more)
        message = try container.decodeIfPresent(String.self, forKey: .message)
    }
}

// MARK: - Comment models (MeloX SongCommentModels)

struct MeloXSongCommentUser: Decodable, Hashable, Identifiable {
    let id: Int
    let nickname: String
    let avatarURLString: String?

    enum CodingKeys: String, CodingKey {
        case id = "userId"
        case nickname
        case avatarURLString = "avatarUrl"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(Int.self, forKey: .id) ?? 0
        nickname = try container.decodeIfPresent(String.self, forKey: .nickname)
            ?? "网易云用户"
        avatarURLString = try container.decodeIfPresent(String.self, forKey: .avatarURLString)
    }
}

struct MeloXSongComment: Decodable, Hashable, Identifiable {
    let id: Int64
    let user: MeloXSongCommentUser?
    let content: String
    let time: Double?
    let likedCount: Int

    enum CodingKeys: String, CodingKey {
        case id = "commentId"
        case user, content, time, likedCount
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(Int64.self, forKey: .id) ?? 0
        user = try container.decodeIfPresent(MeloXSongCommentUser.self, forKey: .user)
        content = try container.decodeIfPresent(String.self, forKey: .content) ?? ""
        time = try container.decodeIfPresent(Double.self, forKey: .time)
        likedCount = try container.decodeIfPresent(Int.self, forKey: .likedCount) ?? 0
    }
}

struct MeloXSongCommentsResponse: Decodable {
    let code: Int
    let hotComments: [MeloXSongComment]
    let comments: [MeloXSongComment]
    /// Decoded for Echo's pinned-comment section.
    let topComments: [MeloXSongComment]
    let total: Int
    let more: Bool

    enum CodingKeys: String, CodingKey {
        case code, hotComments, comments, topComments, total, more
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        code = try container.decodeIfPresent(Int.self, forKey: .code) ?? 200
        hotComments = try container.decodeIfPresent([MeloXSongComment].self, forKey: .hotComments) ?? []
        comments = try container.decodeIfPresent([MeloXSongComment].self, forKey: .comments) ?? []
        topComments = try container.decodeIfPresent([MeloXSongComment].self, forKey: .topComments) ?? []
        total = try container.decodeIfPresent(Int.self, forKey: .total) ?? comments.count
        more = try container.decodeIfPresent(Bool.self, forKey: .more) ?? false
    }
}

// MARK: - Play record models (MeloX UserPlayRecordModels)

struct MeloXUserPlayRecord: Decodable, Hashable {
    let song: MeloXSong
    let playCount: Int
    let score: Int?
}

struct MeloXUserPlayRecordsResponse: Decodable {
    let code: Int
    let weekData: [MeloXUserPlayRecord]
    let allData: [MeloXUserPlayRecord]
    let message: String?

    enum CodingKeys: String, CodingKey {
        case code, weekData, allData, message
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        code = try container.decodeIfPresent(Int.self, forKey: .code) ?? 200
        weekData = try container.decodeIfPresent(
            [MeloXUserPlayRecord].self,
            forKey: .weekData
        ) ?? []
        allData = try container.decodeIfPresent(
            [MeloXUserPlayRecord].self,
            forKey: .allData
        ) ?? []
        message = try container.decodeIfPresent(
            String.self,
            forKey: .message
        )
    }
}

// MARK: - Cloud models (MeloX CloudMusicModels)

struct MeloXCloudSong: Decodable, Hashable, Identifiable {
    let songID: Int
    let songName: String
    let artist: String
    let album: String
    let fileSize: Int64
    let bitrate: Int
    let addTime: Int64
    let simpleSong: MeloXSong?

    var id: Int { songID }

    enum CodingKeys: String, CodingKey {
        case songID = "songId"
        case songName, artist, album, fileSize, bitrate, addTime, simpleSong
        case privateCloud
    }

    private struct PrivateCloud: Decodable {
        let songId: Int?
        let song: String?
        let artist: String?
        let fileSize: Int64?

        enum CodingKeys: String, CodingKey {
            case songId, song, artist, fileSize
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            songId = container.meloLossyInt(forKey: .songId)
            song = try container.decodeIfPresent(String.self, forKey: .song)
            artist = try container.decodeIfPresent(String.self, forKey: .artist)
            fileSize = container.meloLossyInt64(forKey: .fileSize)
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let nested = try? container.decodeIfPresent(PrivateCloud.self, forKey: .privateCloud)
        simpleSong = try container.decodeIfPresent(MeloXSong.self, forKey: .simpleSong)
        songID = container.meloLossyInt(forKey: .songID)
            ?? nested?.songId
            ?? simpleSong?.id
            ?? 0
        songName = try container.decodeIfPresent(String.self, forKey: .songName)
            ?? nested?.song
            ?? simpleSong?.name
            ?? "未知歌曲"
        artist = try container.decodeIfPresent(String.self, forKey: .artist)
            ?? nested?.artist
            ?? simpleSong?.artists.map(\.name).joined(separator: " / ")
            ?? ""
        album = try container.decodeIfPresent(String.self, forKey: .album)
            ?? simpleSong?.album?.name
            ?? "未知专辑"
        fileSize = container.meloLossyInt64(forKey: .fileSize)
            ?? nested?.fileSize
            ?? 0
        bitrate = container.meloLossyInt(forKey: .bitrate) ?? 0
        addTime = container.meloLossyInt64(forKey: .addTime) ?? 0
    }
}

struct MeloXCloudMusicPage: Decodable {
    let code: Int
    let data: [MeloXCloudSong]
    let count: Int
    let size: Int64
    let maxSize: Int64
    let hasMore: Bool

    enum CodingKeys: String, CodingKey {
        case code, data, count, size, maxSize, hasMore
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        code = try container.decode(Int.self, forKey: .code)
        data = try container.decodeIfPresent([MeloXCloudSong].self, forKey: .data) ?? []
        count = container.meloLossyInt(forKey: .count) ?? data.count
        size = container.meloLossyInt64(forKey: .size) ?? 0
        maxSize = container.meloLossyInt64(forKey: .maxSize) ?? 0
        hasMore = container.meloLossyBool(forKey: .hasMore) ?? (data.count < count)
    }
}

private extension KeyedDecodingContainer {
    func meloLossyInt(forKey key: Key) -> Int? {
        if let value = try? decode(Int.self, forKey: key) {
            return value
        }
        guard let value = try? decode(String.self, forKey: key) else { return nil }
        return Int(value)
    }

    func meloLossyInt64(forKey key: Key) -> Int64? {
        if let value = try? decode(Int64.self, forKey: key) {
            return value
        }
        guard let value = try? decode(String.self, forKey: key) else { return nil }
        return Int64(value)
    }

    func meloLossyBool(forKey key: Key) -> Bool? {
        if let value = try? decode(Bool.self, forKey: key) {
            return value
        }
        if let value = meloLossyInt(forKey: key) {
            return value != 0
        }
        guard let value = try? decode(String.self, forKey: key) else { return nil }
        switch value.lowercased() {
        case "true", "yes": return true
        case "false", "no": return false
        default: return nil
        }
    }
}

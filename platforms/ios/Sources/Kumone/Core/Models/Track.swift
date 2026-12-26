import Foundation

struct ArtistRef: Codable, Hashable, Identifiable, Sendable {
    let id: Int
    let name: String
    let picUrl: String?
    /// 平台原生歌手 ID 的文本形（QQ singermid 等）。QQ 的
    /// singermid 是字母数字串、装不进
    /// Int 型 `id`，此前随歌曲一起被丢弃，导致从歌曲/搜索进
    /// 歌手页时关注解析不到歌手账号。解析歌曲时把原生 ID
    /// 存在这里，歌手页关注/简介直接用它，不再靠名字猜。
    var providerID: String? = nil

    init(id: Int, name: String, picUrl: String? = nil, providerID: String? = nil) {
        self.id = id
        self.name = name
        self.picUrl = picUrl
        self.providerID = providerID
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, picUrl, img1v1Url, avatar, cover, providerID
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(Int.self, forKey: .id)) ?? 0
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
        picUrl = (try? c.decode(String.self, forKey: .picUrl))
            ?? (try? c.decode(String.self, forKey: .img1v1Url))
            ?? (try? c.decode(String.self, forKey: .avatar))
            ?? (try? c.decode(String.self, forKey: .cover))
        // 旧缓存没有此字段，缺省为 nil，不影响解码。
        providerID = try? c.decodeIfPresent(String.self, forKey: .providerID)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encodeIfPresent(picUrl, forKey: .picUrl)
        try c.encodeIfPresent(providerID, forKey: .providerID)
    }
}

struct AlbumRef: Codable, Hashable, Identifiable, Sendable {
    let id: Int
    let name: String
    let picUrl: String?

    init(id: Int, name: String, picUrl: String?) {
        self.id = id
        self.name = name
        self.picUrl = picUrl
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, picUrl, blurPicUrl, picId
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(Int.self, forKey: .id)) ?? 0
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
        picUrl = (try? c.decode(String.self, forKey: .picUrl))
            ?? (try? c.decode(String.self, forKey: .blurPicUrl))
            ?? neteaseArtworkURLString(picID: (try? c.decode(Int64.self, forKey: .picId)))
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encodeIfPresent(picUrl, forKey: .picUrl)
    }
}

/// A unified track model that decodes both the "v3" song shape (`ar`/`al`/`dt`)
/// and the legacy shape (`artists`/`album`/`duration`).
struct Track: Codable, Hashable, Identifiable, Sendable {
    let id: Int
    let name: String
    let artists: [ArtistRef]
    let album: AlbumRef
    let durationMS: Int
    let alias: [String]
    let transNames: [String]
    let fee: Int
    let mvID: Int
    let trackNo: Int
    let disc: String?
    let noCopyright: Bool
    /// Cloud-disk song marker (`pc` field present).
    let isCloud: Bool
    /// Some endpoints (cloudsearch, FM) embed the privilege in the track itself.
    let embeddedPrivilege: TrackPrivilege?
    /// Per-tier audio resources (`l`/`m`/`h`/`sq`/`hr`/`je`/`sk`/`jm`) the
    /// catalogue reports for this song. Drives which official quality tiers
    /// are worth requesting at all.
    let audioAvailability: TrackAudioAvailability
    /// LX Music keeps source-specific identifiers next to the unified song
    /// fields.  Keeping them here means a result can be played by the same
    /// queue as a NetEase result without losing its original source key.
    var source: String?
    var sourceMetadata: [String: String]

    var artistNames: String { artists.map(\.name).joined(separator: " / ") }
    var duration: TimeInterval { TimeInterval(durationMS) / 1000 }
    /// 0 = 普通歌曲，1 = VIP，2 = SVIP。部分平台把「必须会员
    /// 才能听」的版权歌标成 SVIP，这类歌显示金色 SVIP 标识。
    var vipLevel: Int {
        if let raw = sourceMetadata["vip_level"], let value = Int(raw), value > 0 {
            return value
        }
        if sourceMetadata["vip"] == "2" { return 2 }
        if fee == 1 || sourceMetadata["vip"] == "1" { return 1 }
        return 0
    }
    /// NetEase flags VIP songs with `fee == 1`; other catalogues carry the provider's own flag in
    /// `sourceMetadata["vip"]` (set where the provider exposes one).
    var isVIP: Bool { vipLevel > 0 }
    var subtitle: String? { transNames.first ?? alias.first }

    /// Queue identity must include the catalogue platform. NetEase and QQ
    /// commonly reuse the same numeric IDs, so comparing `id` alone can
    /// make a rapid tap jump to (or keep) the wrong song.
    var playbackKey: String {
        let sourceKey = source?.lowercased() ?? sourceMetadata["source"]?.lowercased() ?? "wy"
        let providerID = sourceMetadata["songmid"]
            ?? sourceMetadata["songId"]
            ?? sourceMetadata["hash"]
            ?? sourceMetadata["copyrightId"]
            ?? String(id)
        return "\(sourceKey):\(providerID):\(name):\(artistNames)"
    }

    private enum CodingKeys: String, CodingKey {
        case id, name
        case ar, artists
        case al, album
        case dt, duration
        case alia, alias
        case tns, fee, mv, no, cd, noCopyrightRcmd, pc, privilege
        case source, sourceMetadata
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
        artists = (try? c.decode([ArtistRef].self, forKey: .ar))
            ?? (try? c.decode([ArtistRef].self, forKey: .artists)) ?? []
        album = (try? c.decode(AlbumRef.self, forKey: .al))
            ?? (try? c.decode(AlbumRef.self, forKey: .album))
            ?? AlbumRef(id: 0, name: "", picUrl: nil)
        durationMS = (try? c.decode(Int.self, forKey: .dt))
            ?? (try? c.decode(Int.self, forKey: .duration)) ?? 0
        alias = (try? c.decode([String].self, forKey: .alia))
            ?? (try? c.decode([String].self, forKey: .alias)) ?? []
        transNames = (try? c.decode([String].self, forKey: .tns)) ?? []
        fee = (try? c.decode(Int.self, forKey: .fee)) ?? 0
        mvID = (try? c.decode(Int.self, forKey: .mv)) ?? 0
        trackNo = (try? c.decode(Int.self, forKey: .no)) ?? 0
        disc = try? c.decode(String.self, forKey: .cd)
        noCopyright = c.contains(.noCopyrightRcmd)
            && (try? c.decodeNil(forKey: .noCopyrightRcmd)) == false
        isCloud = c.contains(.pc) && (try? c.decodeNil(forKey: .pc)) == false
        embeddedPrivilege = try? c.decode(TrackPrivilege.self, forKey: .privilege)
        audioAvailability = (try? TrackAudioAvailability(from: decoder)) ?? .unknown
        source = try? c.decode(String.self, forKey: .source)
        sourceMetadata = (try? c.decode([String: String].self, forKey: .sourceMetadata)) ?? [:]
    }

    /// Full-field initializer used by the MeloX adapter mapping.
    init(
        id: Int,
        name: String,
        artists: [ArtistRef],
        album: AlbumRef,
        durationMS: Int,
        alias: [String],
        transNames: [String],
        fee: Int,
        mvID: Int,
        trackNo: Int,
        disc: String?,
        noCopyright: Bool,
        isCloud: Bool,
        embeddedPrivilege: TrackPrivilege?,
        audioAvailability: TrackAudioAvailability
    ) {
        self.id = id
        self.name = name
        self.artists = artists
        self.album = album
        self.durationMS = durationMS
        self.alias = alias
        self.transNames = transNames
        self.fee = fee
        self.mvID = mvID
        self.trackNo = trackNo
        self.disc = disc
        self.noCopyright = noCopyright
        self.isCloud = isCloud
        self.embeddedPrivilege = embeddedPrivilege
        self.audioAvailability = audioAvailability
        self.source = nil
        self.sourceMetadata = [:]
    }

    init(id: Int, name: String, artists: [ArtistRef], album: AlbumRef,
         durationMS: Int, source: String? = nil,
         sourceMetadata: [String: String] = [:],
         audioAvailability: TrackAudioAvailability = .unknown) {
        self.id = id
        self.name = name
        self.artists = artists
        self.album = album
        self.durationMS = durationMS
        self.alias = []
        self.transNames = []
        self.fee = 0
        self.mvID = 0
        self.trackNo = 0
        self.disc = nil
        self.noCopyright = false
        self.isCloud = false
        self.embeddedPrivilege = nil
        self.audioAvailability = audioAvailability
        self.source = source
        self.sourceMetadata = sourceMetadata
    }

    func withSource(_ source: String, metadata: [String: String] = [:]) -> Track {
        var copy = self
        copy.source = source
        copy.sourceMetadata = metadata.isEmpty ? sourceMetadata : metadata
        return copy
    }

    /// Native NetEase catalogue endpoints return tracks without a source
    /// marker. Mark those results as WY before they enter the queue so iOS
    /// always asks the selected LX User API for the actual audio URL.
    func normalizedForLXPlayback() -> Track {
        let rawSource = source?.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? sourceMetadata["source"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let rawSource, !rawSource.isEmpty else {
            var copy = self
            copy.source = "wy"
            var metadata = sourceMetadata
            metadata["songmid"] = metadata["songmid"] ?? String(id)
            copy.sourceMetadata = metadata
            return copy
        }
        let normalized: String
        switch rawSource.lowercased() {
        case "163", "netease", "neteasecloudmusic", "netease-cloud-music", "cloudmusic": normalized = "wy"
        case "qq", "qqmusic", "qq-music": normalized = "tx"
        // 未知/已移除平台的旧存量 source 原样保留小写 raw 值，
        // 不改写、不丢弃，保证旧收藏/歌单里的曲目仍可解码与
        // 按 playbackKey 匹配（播放时走 LX 通用解析）。
        default: normalized = rawSource.lowercased()
        }
        var copy = self
        copy.source = normalized
        var metadata = sourceMetadata
        switch normalized {
        case "wy", "tx":
            metadata["songmid"] = metadata["songmid"] ?? String(id)
        default: break
        }
        copy.sourceMetadata = metadata
        return copy
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(artists, forKey: .ar)
        try c.encode(album, forKey: .al)
        try c.encode(durationMS, forKey: .dt)
        try c.encode(alias, forKey: .alia)
        try c.encode(transNames, forKey: .tns)
        try c.encode(fee, forKey: .fee)
        try c.encode(mvID, forKey: .mv)
        try c.encode(trackNo, forKey: .no)
        try c.encodeIfPresent(disc, forKey: .cd)
        try audioAvailability.encode(to: encoder)
        try c.encodeIfPresent(source, forKey: .source)
        if !sourceMetadata.isEmpty {
            try c.encode(sourceMetadata, forKey: .sourceMetadata)
        }
    }
}

/// One audio resource tier of a song, as reported in the `l`/`m`/`h`/`sq`/
/// `hr`/`je`/`sk`/`jm` fields of song-detail responses.
struct TrackAudioResource: Codable, Hashable, Sendable {
    let br: Int?
    let fid: Int64?
    let size: Int64?
    let vd: Double?
    let sr: Int?
}

/// Which official quality tiers a song actually has files for. `isKnown`
/// is false when the response carried no resource fields at all (legacy
/// search shape), in which case tier filtering must not rule anything out.
struct TrackAudioAvailability: Codable, Hashable, Sendable {
    static let unknown = TrackAudioAvailability()

    let standard: TrackAudioResource?
    let medium: TrackAudioResource?
    let high: TrackAudioResource?
    let lossless: TrackAudioResource?
    let hiResolution: TrackAudioResource?
    let highDefinitionSurround: TrackAudioResource?
    let immersiveSurround: TrackAudioResource?
    let ultraClearMaster: TrackAudioResource?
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
        case isKnown = "_echoAudioAvailabilityKnown"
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

    /// Memberwise initializer used by the MeloX adapter mapping.
    init(
        standard: TrackAudioResource?,
        medium: TrackAudioResource?,
        high: TrackAudioResource?,
        lossless: TrackAudioResource?,
        hiResolution: TrackAudioResource?,
        highDefinitionSurround: TrackAudioResource?,
        immersiveSurround: TrackAudioResource?,
        ultraClearMaster: TrackAudioResource?,
        isKnown: Bool
    ) {
        self.standard = standard
        self.medium = medium
        self.high = high
        self.lossless = lossless
        self.hiResolution = hiResolution
        self.highDefinitionSurround = highDefinitionSurround
        self.immersiveSurround = immersiveSurround
        self.ultraClearMaster = ultraClearMaster
        self.isKnown = isKnown
    }

    init(from decoder: Decoder) throws {
        guard let container = try? decoder.container(keyedBy: CodingKeys.self) else {
            self = .unknown
            return
        }
        standard = try? container.decodeIfPresent(TrackAudioResource.self, forKey: .standard) ?? nil
        medium = try? container.decodeIfPresent(TrackAudioResource.self, forKey: .medium) ?? nil
        high = try? container.decodeIfPresent(TrackAudioResource.self, forKey: .high) ?? nil
        lossless = try? container.decodeIfPresent(TrackAudioResource.self, forKey: .lossless) ?? nil
        hiResolution = try? container.decodeIfPresent(TrackAudioResource.self, forKey: .hiResolution) ?? nil
        highDefinitionSurround = try? container.decodeIfPresent(TrackAudioResource.self, forKey: .highDefinitionSurround) ?? nil
        immersiveSurround = try? container.decodeIfPresent(TrackAudioResource.self, forKey: .immersiveSurround) ?? nil
        ultraClearMaster = try? container.decodeIfPresent(TrackAudioResource.self, forKey: .ultraClearMaster) ?? nil
        let flagged = (try? container.decodeIfPresent(Bool.self, forKey: .isKnown)) ?? nil
        isKnown = flagged ?? CodingKeys.allCases
            .filter { $0 != .isKnown }
            .contains { container.contains($0) }
    }

    func encode(to encoder: Encoder) throws {
        guard isKnown else { return }
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(standard, forKey: .standard)
        try container.encodeIfPresent(medium, forKey: .medium)
        try container.encodeIfPresent(high, forKey: .high)
        try container.encodeIfPresent(lossless, forKey: .lossless)
        try container.encodeIfPresent(hiResolution, forKey: .hiResolution)
        try container.encodeIfPresent(highDefinitionSurround, forKey: .highDefinitionSurround)
        try container.encodeIfPresent(immersiveSurround, forKey: .immersiveSurround)
        try container.encodeIfPresent(ultraClearMaster, forKey: .ultraClearMaster)
        try container.encode(true, forKey: .isKnown)
    }

    /// nil when availability is unknown or the level has no resource field
    /// (Dolby), so callers only skip tiers that are positively ruled out.
    func supports(neteaseLevel: String) -> Bool? {
        guard isKnown else { return nil }
        switch neteaseLevel.lowercased() {
        case "standard": return standard != nil
        case "exhigh": return high != nil
        case "lossless": return lossless != nil
        case "hires": return hiResolution != nil
        case "jyeffect": return highDefinitionSurround != nil
        case "sky": return immersiveSurround != nil
        case "jymaster": return ultraClearMaster != nil
        default: return nil
        }
    }
}

/// Playability flags per track, returned in parallel `privileges` arrays.
struct TrackPrivilege: Codable, Hashable, Sendable {
    let id: Int
    let fee: Int?
    let pl: Int?
    let st: Int?
    let cs: Bool?
    let maxbr: Int?
    let payed: Int?
    let subp: Int?
    let fl: Int?

    init(id: Int, fee: Int? = nil, pl: Int? = nil, st: Int? = nil,
         cs: Bool? = nil, maxbr: Int? = nil, payed: Int? = nil,
         subp: Int? = nil, fl: Int? = nil) {
        self.id = id
        self.fee = fee
        self.pl = pl
        self.st = st
        self.cs = cs
        self.maxbr = maxbr
        self.payed = payed
        self.subp = subp
        self.fl = fl
    }
}

enum TrackPlayability: Hashable {
    case playable
    case vipOnly
    case paidAlbum
    case noCopyright
    case delisted

    var reason: String? {
        switch self {
        case .playable: return nil
        case .vipOnly: return String(localized: "VIP 专属")
        case .paidAlbum: return String(localized: "付费专辑")
        case .noCopyright: return String(localized: "无版权")
        case .delisted: return String(localized: "已下架")
        }
    }
}

extension Track {
    /// 是否 QQ 音乐曲目：LX 归一化后的 `tx`，以及旧数据里原样保留的
    /// `qq` / `qqmusic` / `qq-music` 写法。可播判定据此改读 QQ 会话的
    /// 登录/会员态（网易云账号态不适用于 QQ 曲目）。
    var isQQMusicTrack: Bool {
        let raw = (source ?? sourceMetadata["source"])?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return raw == "tx" || raw == "qq" || raw == "qqmusic" || raw == "qq-music"
    }

    /// Mirrors YesPlayMusic's `isTrackPlayable` decision chain,
    /// with the VIP check widened to cover 黑胶 SVIP (vipType 110 etc).
    /// Stage 4: the parallel `privileges` arrays are gone with
    /// the built-in NetEase supply, so the chain reads the
    /// track's own embedded privilege (cloudsearch / FM shapes
    /// still embed one) and the track's fee.
    func playability(isLoggedIn: Bool, vipType: Int) -> TrackPlayability {
        let privilege = embeddedPrivilege
        if let pl = privilege?.pl, pl > 0 { return .playable }
        if isLoggedIn, privilege?.cs == true { return .playable }
        let effectiveFee = privilege?.fee ?? fee
        if effectiveFee == 1 {
            return vipType > 0 ? .playable : .vipOnly
        }
        if effectiveFee == 4 { return .paidAlbum }
        if noCopyright { return .noCopyright }
        if let st = privilege?.st, st < 0, isLoggedIn { return .delisted }
        return .playable
    }
}

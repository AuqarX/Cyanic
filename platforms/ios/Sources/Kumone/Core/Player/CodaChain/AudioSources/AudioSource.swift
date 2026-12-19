#if os(iOS)
import Foundation

// CodaChain 音源层（移植自 Coda 0.1.7 `AudioSources/AudioSource.swift`，
// 按 Cyanic 的 Track / playbackKey / 平台口径适配）。
//
// 与 Coda 的差异：
// - 平台集合按 Cyanic 现行口径：登录平台网易云（wy）/ QQ（tx），
//   搜索聚合源另加酷狗（kg）/ 酷我（kw）；汽水、咪咕等已删平台不入列。
// - 歌曲身份一律用 `Track.playbackKey`（含平台前缀），不再用裸 `id`，
//   避免网易云与 QQ 数字 ID 撞车。
// - 流描述带 headers / format / expiresAt / isTrial，供契约层
//   （`CodaChainSourceResolver`）直接透传给播放链与音源优选面板。

/// Where a track's audio can come from: the user's imported LX custom
/// sources, a platform's own stream source, or a local copy (download /
/// music cache).
struct AudioSourceID: RawRepresentable, Hashable, Sendable, CustomStringConvertible {
    let rawValue: String
    init(rawValue: String) { self.rawValue = rawValue }

    /// Imported LX scripts, as one source.
    static let custom = AudioSourceID(rawValue: "custom")
    static let netease = AudioSourceID(rawValue: "netease")
    static let qq = AudioSourceID(rawValue: "qq")
    static let kugou = AudioSourceID(rawValue: "kugou")
    static let kuwo = AudioSourceID(rawValue: "kuwo")
    /// A downloaded file (`DownloadManager`).
    static let local = AudioSourceID(rawValue: "local")
    /// A music-cache file (`MusicCacheManager`).
    static let cache = AudioSourceID(rawValue: "cache")

    /// The platform's own source for an LX catalogue code
    /// (`wy` / `tx` / `kg` / `kw`); nil for anything else.
    init?(platformCode: String) {
        switch platformCode.lowercased() {
        case "wy", "163", "netease", "neteasecloudmusic", "cloudmusic": self = .netease
        case "tx", "qq", "qqmusic", "qq-music": self = .qq
        case "kg", "kugou": self = .kugou
        case "kw", "kuwo": self = .kuwo
        default: return nil
        }
    }

    /// The LX catalogue code behind the source; nil for custom / local.
    var platformCode: String? {
        switch self {
        case .netease: return "wy"
        case .qq: return "tx"
        case .kugou: return "kg"
        case .kuwo: return "kw"
        default: return nil
        }
    }

    var displayName: String {
        switch self {
        case .custom: return "自定义音源"
        case .netease: return "网易云"
        case .qq: return "QQ 音乐"
        case .kugou: return "酷狗"
        case .kuwo: return "酷我"
        case .local: return "本地下载"
        case .cache: return "音乐缓存"
        default: return rawValue
        }
    }

    var description: String { rawValue }

    /// Imported scripts: no account of their own, failures are never
    /// remembered against them (a script can be edited or recover).
    var isImported: Bool { self == .custom }

    /// Plays from disk; never needs the network or a signature.
    var isLocal: Bool { self == .local || self == .cache }
}

/// The script, platform and tier that gave an address, for a custom
/// source (Coda `CustomSourcePin`, in `DownloadSourceSearch` there).
struct CustomSourcePin: Codable, Hashable, Sendable {
    let sourceID: String
    let sourceName: String
    let platform: String
    let token: String

    /// The tier a token asks for. A token CodaChain does not know is
    /// never listed or asked; it counts as the lowest.
    static func quality(token: String) -> AudioQuality {
        LXQualityToken.named(token)?.tier ?? .standard
    }

    /// The tier by its unified name, told apart where two tokens share
    /// a tier (spatial mixes keep their product names, flac24bit is
    /// marked 24bit beside hires).
    static func tokenTitle(_ token: String) -> String {
        LXQualityToken.named(token)?.title ?? token
    }

    static func platformName(_ platform: String) -> String {
        switch platform {
        case "wy": return "网易云"
        case "tx": return "QQ 音乐"
        case "kg": return "酷狗"
        case "kw": return "酷我音乐"
        case "mg": return "咪咕音乐"
        case "qs": return "汽水音乐"
        default: return platform
        }
    }

    /// The tier this pin asks for.
    var quality: AudioQuality { Self.quality(token: token) }
    /// The tier's unified name, told apart where tokens share a tier.
    var tokenTitle: String { Self.tokenTitle(token) }
    /// The platform's display name （网易云 / QQ 音乐 / …).
    var platformName: String { Self.platformName(platform) }
}

/// A playable stream and the tier it actually serves, when known.
struct AudioSourceStream: Sendable, Equatable {
    let url: URL
    let quality: AudioQuality?
    /// The LX tier token the stream was asked / answered at
    /// (`320k`, `flac`, …), when the source speaks tokens.
    var qualityToken: String? = nil
    /// Bits per second, when the source reports it.
    var bitrate: Int? = nil
    /// The unified quality title, with the reported bitrate.
    var title: String? = nil
    /// Container / codec label (`flac`, `mp3`, `m4a`, …) when known.
    var format: String? = nil
    /// Extra request headers the stream needs (Referer / UA / cookie
    /// fragments a source returned). Empty for plain CDN links.
    var headers: [String: String] = [:]
    /// When the signed address stops working, when the source says.
    var expiresAt: Date? = nil
    /// A preview fragment, not the full track. Races treat it as a
    /// failure; it only plays when nothing full-length answered.
    var isTrial: Bool = false
    /// The script, platform and tier that gave the address.
    var pin: CustomSourcePin? = nil
}

struct ResolvedAudioSource: Sendable {
    let id: AudioSourceID
    var url: URL
    let quality: AudioQuality?
    let qualityToken: String?
    let bitrate: Int?
    let title: String?
    let format: String?
    let headers: [String: String]
    let expiresAt: Date?
    let isTrial: Bool
    let pin: CustomSourcePin?

    var displayName: String {
        pin.map { "\($0.sourceName) · \($0.platformName)" } ?? id.displayName
    }
    var isLocal: Bool { id.isLocal || url.isFileURL }

    /// Prepares the stream for playback (Coda
    /// `ContentDecryption.prepareForPlayback`, QMC subset): an
    /// encrypted file is decrypted to a playable local copy, the
    /// NetEase CDN twin steering applies to plain remote links,
    /// and a spade stream or a keyless encrypted file throws so
    /// the resolver can set this candidate aside.
    func playable() async throws -> ResolvedAudioSource {
        var copy = self
        if !url.isFileURL {
            // Coda `ContentDecryption.prepareForPlayback`: an
            // encrypted stream is verified and then played
            // streaming (the engine decrypts inline); only a
            // stream that cannot stream lands as a whole-file
            // decrypted copy.
            copy.url = try await CodaChainEncryptedAudio.prepareForPlayback(
                NeteaseCDNHost.preferred(for: url))
        }
        return copy
    }

    init(id: AudioSourceID, stream: AudioSourceStream) {
        self.id = id
        url = stream.url
        quality = stream.quality
        qualityToken = stream.qualityToken
        bitrate = stream.bitrate
        title = stream.title
        format = stream.format
        headers = stream.headers
        expiresAt = stream.expiresAt
        isTrial = stream.isTrial
        pin = stream.pin
    }
}

/// The platform-neutral description of the song being looked for.
/// Identity is `playbackKey`; the native handles a source may take
/// directly ride along from `Track.sourceMetadata`.
struct AudioSourceQuery: Sendable, Hashable {
    let playbackKey: String
    /// LX catalogue code of the track's own platform (`wy` default).
    let originCode: String
    let title: String
    let artists: [String]
    let album: String
    let durationMS: Int
    /// The NetEase song ID when the track itself comes from NetEase.
    let neteaseID: Int?
    /// Native handles, when the track carries them.
    var songmid: String? = nil
    var mediaMid: String? = nil
    /// QQ's numeric song ID, when the track carries it (Coda
    /// `platformSongID` / `qqSongId`).
    var songID: Int? = nil
    var hash: String? = nil
    var hashFlac: String? = nil
    var albumID: String? = nil
    var albumAudioID: String? = nil
    var copyrightID: String? = nil
    /// Kuwo's song ID when the track itself comes from Kuwo
    /// (Coda `kuwoID`); settable so the latency probe can carry
    /// its preset, as Coda's `latencyQuery` does.
    var kuwoID: String? = nil
    /// Qishui's track ID when the track itself carries one
    /// (Coda `qishuiID`).
    var qishuiID: String? = nil
    /// The track itself, for matchers and platform clients that take
    /// a `Track` (`LXCatalogService.matchingTrack`, NeteaseAPI).
    let track: Track

    var origin: AudioSourceID? { AudioSourceID(platformCode: originCode) }
    var duration: TimeInterval { TimeInterval(durationMS) / 1000 }

    init(track: Track) {
        let normalized = track.normalizedForLXPlayback()
        playbackKey = normalized.playbackKey
        originCode = (normalized.source ?? normalized.sourceMetadata["source"] ?? "wy")
            .lowercased()
        title = normalized.name
        artists = normalized.artists.map(\.name).filter { !$0.isEmpty }
        album = normalized.album.name
        durationMS = normalized.durationMS
        neteaseID = originCode == "wy" && normalized.id > 0 ? normalized.id : nil
        songmid = normalized.sourceMetadata["songmid"]
        mediaMid = normalized.sourceMetadata["strMediaMid"]?.isEmpty == false
            ? normalized.sourceMetadata["strMediaMid"]
            : normalized.sourceMetadata["media_mid"]
        songID = normalized.sourceMetadata["songId"].flatMap(Int.init)
            ?? (originCode == "tx" && normalized.id > 0 ? normalized.id : nil)
        hash = normalized.sourceMetadata["hash"]
        hashFlac = normalized.sourceMetadata["hashflac"]
        albumID = normalized.sourceMetadata["albumId"]
        albumAudioID = normalized.sourceMetadata["albumAudioID"]
        copyrightID = normalized.sourceMetadata["copyrightId"]
        if originCode == "kw" {
            kuwoID = songmid ?? copyrightID
                ?? (normalized.id > 0 ? String(normalized.id) : nil)
        }
        if originCode == "qs" {
            qishuiID = songmid ?? (normalized.id > 0 ? String(normalized.id) : nil)
        }
        self.track = normalized
    }

    var keyword: String {
        "\(title) \(artists.first ?? "")".trimmingCharacters(in: .whitespaces)
    }

    static func == (lhs: AudioSourceQuery, rhs: AudioSourceQuery) -> Bool {
        lhs.playbackKey == rhs.playbackKey
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(playbackKey)
    }
}

/// One search hit on another platform, reduced to what matching needs.
struct AudioSourceCandidate<Payload> {
    let title: String
    let artist: String
    let album: String
    let durationMS: Int
    let payload: Payload
}

/// One tier a source can serve for a song, for the source picker
/// （音源优选面板）, in Coda's `AudioQualityOption` shape: the tier
/// the source names, the tier the file actually holds when a
/// check measured it lower (`actual`), and the account
/// restriction that keeps the named tier from playing
/// (`restriction`). Unavailable tiers carry the reason so the
/// panel can grey them out instead of hiding them.
struct SourceQualityOption: Sendable, Identifiable, Equatable, Hashable {
    let quality: AudioQuality
    /// LX token (`320k`, `flac`, …) the tier is asked at.
    let token: String
    let title: String
    let sourceID: AudioSourceID
    var available: Bool = true
    /// Why the tier cannot play, when `available` is false.
    var unavailableKind: CodaChainResolveError.Kind? = nil
    var unavailableReason: String? = nil
    /// Bits per second, when the source reported or the file
    /// measured one.
    var bitrate: Int? = nil
    /// Container / codec label (`flac`, `mp3`, …).
    var format: String? = nil
    /// File size for local copies.
    var fileSizeBytes: Int64? = nil
    /// How long the source took to answer this row's probe.
    var responseTimeMS: Int? = nil
    /// Source facts for the row's second line （已下载 / 源名 …).
    var detail: String = ""
    /// The tier the file actually holds, when a check measured
    /// it below the named tier (Coda `actual`).
    var actual: AudioQuality? = nil
    /// The account restriction on the named tier (Coda
    /// `restriction`): shown in red, and the row does not play.
    var restriction: String? = nil
    /// The script/platform/tier identity of a custom row, so
    /// two scripts serving one token stay two rows.
    var pin: CustomSourcePin? = nil
    /// For a platform row whose file is already in the music
    /// cache: where the cached copy came from, and its tier.
    var cachedFrom: String? = nil
    var cachedQuality: AudioQuality? = nil

    var id: String {
        if let pin { return "custom|\(pin.sourceID)|\(pin.platform)|\(pin.token)" }
        return "\(sourceID.rawValue)|\(token)"
    }

    /// The tier this row really holds.
    var effectiveQuality: AudioQuality { actual ?? quality }

    /// Whether the file holds less than the tier it is named.
    var isBelow: Bool {
        AudioSourceTiers.rank(effectiveQuality) < AudioSourceTiers.rank(quality)
    }

    /// The red line: the restriction, or the measured mismatch.
    var warning: String? {
        if let restriction { return restriction }
        guard isBelow else { return nil }
        return "标称音质与实际不符：实际为\(effectiveQuality.unifiedName)"
    }

    /// The account has no permission for this tier (Coda
    /// `noTierPermission`).
    static let noTierPermission = "当前账号无此音质的播放权限"

    /// This row serving `actualTier`: the actual tier is kept
    /// only when it measures below the named one (Coda `served`).
    func served(_ actualTier: AudioQuality?) -> SourceQualityOption {
        guard let actualTier,
              AudioSourceTiers.rank(actualTier) < AudioSourceTiers.rank(quality)
        else { return self }
        var copy = self
        copy.actual = actualTier
        return copy
    }

    /// A tier named by the server is checked against its bitrate
    /// as well (Coda `checked`): a lossless-class file at or
    /// above 360 kbps keeps its name (a master file served at
    /// high resolution is master — the header probe at resolve
    /// time is the judge there); below that, a lossy-rate file
    /// is listed as what it is.
    func checked(bitrate: Int?) -> SourceQualityOption {
        guard let bitrate, bitrate > 0 else { return self }
        if AudioSourceTiers.rank(quality) >= AudioSourceTiers.rank(.lossless),
           bitrate >= 360_000 {
            return self
        }
        guard let measured = CodaChainAudioQualityCheck.lossyTier(
            bitrate: Double(bitrate)) else { return self }
        return served(measured)
    }

    /// The panel row title (Coda `unifiedTitle`): the unified
    /// tier name, its platform brand where the platform names
    /// the tier its own way, and the bitrate — measured, or
    /// estimated from size over duration (marked 约）.
    static func unifiedTitle(quality: AudioQuality, provider: String? = nil,
                             bitrate: Int? = nil, estimated: Bool = false) -> String {
        var name = quality.unifiedName
        if let brand = brand(quality: quality, provider: provider), brand != name {
            name += "（\(brand)）"
        }
        guard let bitrate, bitrate > 0 else { return name }
        let kbps = Double(bitrate) / 1000
        let text = kbps == kbps.rounded()
            ? String(Int(kbps)) : String(format: "%.1f", kbps)
        return "\(name) · \(estimated ? "约" : "")\(text) kbps"
    }

    /// Compatibility spelling for call sites that only name a
    /// tier and a reported bitrate.
    static func unifiedTitle(quality: AudioQuality, bitrate: Int?) -> String {
        unifiedTitle(quality: quality, provider: nil, bitrate: bitrate)
    }

    /// The platform's own name for a tier, where it differs from
    /// the unified one.
    static func brand(quality: AudioQuality, provider: String?) -> String? {
        // Coda `AudioQuality.brandName`: the platform's own
        // name for a tier the unified name covers for several
        // products (Cyanic `.surround` / `.dolby` are Coda
        // `.sky`).
        switch (provider ?? "").lowercased() {
        case "wy", "netease":
            if quality == .master { return "超清母带" }
            if quality == .surround || quality == .dolby { return "沉浸环绕声" }
            return nil
        case "kg", "kugou":
            if quality == .master { return "蝰蛇超清" }
            if quality == .surround || quality == .dolby { return "蝰蛇全景声" }
            return nil
        default:
            return nil
        }
    }

    /// A local file's row title (Coda `unifiedLocal`): the tier
    /// the file itself measures at, with its container bitrate
    /// when the container reports one, else the size-over-
    /// duration estimate (marked 约）.
    static func unifiedLocal(quality: AudioQuality, bitrate: Int?,
                             estimated: Bool) -> String {
        unifiedTitle(quality: quality, bitrate: bitrate, estimated: estimated)
    }

    /// Distinct served tiers in tier order (Coda `unified`):
    /// the first row of each effective tier wins.
    static func unified(_ options: [SourceQualityOption]) -> [SourceQualityOption] {
        var seen = Set<AudioQuality>()
        return options.filter { seen.insert($0.effectiveQuality).inserted }
    }
}

protocol AudioSource: Sendable {
    var id: AudioSourceID { get }
    /// Whether the source can be tried at all right now (e.g. has an account).
    func isAvailable() async -> Bool
    /// Whether a signed-in account backs this source; signed-in sources go first.
    func isSignedIn() async -> Bool
    /// A full-length stream of the same recording, or nil when there is none.
    func resolve(_ query: AudioSourceQuery, quality: AudioQuality) async throws -> AudioSourceStream?
    /// Every tier this source serves for the recording, titled like the platform menus.
    func qualityOptions(_ query: AudioSourceQuery) async throws -> [SourceQualityOption]
}
#endif

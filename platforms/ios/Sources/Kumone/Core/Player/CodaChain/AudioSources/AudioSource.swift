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
        AudioSourceID(platformCode: platform)?.displayName ?? platform
    }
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

    var displayName: String { id.displayName }
    var isLocal: Bool { id.isLocal || url.isFileURL }

    /// Prepares the stream for playback. Cyanic has no
    /// `ContentDecryption` layer: QQ's official purl and LX answers
    /// are playable as returned, so preparation is the NetEase CDN
    /// twin steering (`NeteaseCDNHost`) only. Encrypted containers
    /// (mflac / mgg without a key) are rejected by the resolver
    /// before this point and surface as `decryptFailed` — see
    /// `PlaybackSourceResolver`.
    func playable() async throws -> ResolvedAudioSource {
        var copy = self
        if !url.isFileURL {
            copy.url = NeteaseCDNHost.preferred(for: url)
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
    var hash: String? = nil
    var hashFlac: String? = nil
    var albumID: String? = nil
    var albumAudioID: String? = nil
    var copyrightID: String? = nil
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
        hash = normalized.sourceMetadata["hash"]
        hashFlac = normalized.sourceMetadata["hashflac"]
        albumID = normalized.sourceMetadata["albumId"]
        albumAudioID = normalized.sourceMetadata["albumAudioID"]
        copyrightID = normalized.sourceMetadata["copyrightId"]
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
/// （音源优选面板）. Unavailable tiers carry the reason so the panel
/// can grey them out instead of hiding them.
struct SourceQualityOption: Sendable, Identifiable, Equatable {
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
    /// Container / codec label (`flac`, `mp3`, `m4a`, …).
    var format: String? = nil
    /// File size for local copies.
    var fileSizeBytes: Int64? = nil
    /// How long the source took to answer this row's probe.
    var responseTimeMS: Int? = nil
    /// Source facts for the row's second line （已下载 / 源名 …).
    var detail: String = ""

    var id: String { "\(sourceID.rawValue)|\(token)" }

    /// The panel row title: the unified tier name plus the
    /// bitrate (`无损 · 1411 kbps`), measured when the source
    /// reported one, the tier's nominal rate otherwise.
    static func unifiedTitle(quality: AudioQuality, bitrate: Int? = nil) -> String {
        let rate = (bitrate.flatMap { $0 > 0 ? $0 : nil }) ?? quality.nominalBitrate
        guard let rate else { return quality.unifiedName }
        return "\(quality.unifiedName) · \(rate / 1000) kbps"
    }

    /// A tier named by the server is checked against its bitrate as
    /// well: a 128k file labelled lossless is listed as what it is.
    /// Bitrate alone cannot disprove a master or spatial claim —
    /// a master file served at high resolution is master (the
    /// header probe at resolve time is the judge there) — so
    /// only a lossy-rate file downgrades a lossless-class row.
    func checked(bitrate: Int?) -> SourceQualityOption {
        guard let bitrate, bitrate > 0,
              let measured = AudioSourceTiers.tier(forBitrate: bitrate),
              AudioSourceTiers.rank(measured) < AudioSourceTiers.rank(quality)
        else { return self }
        if AudioSourceTiers.rank(quality) > AudioSourceTiers.rank(.hires),
           AudioSourceTiers.rank(measured) >= AudioSourceTiers.rank(.lossless) {
            return self
        }
        return SourceQualityOption(
            quality: measured, token: measured.lxType,
            title: Self.unifiedTitle(quality: measured, bitrate: bitrate),
            sourceID: sourceID, available: available,
            unavailableKind: unavailableKind,
            unavailableReason: unavailableReason,
            bitrate: bitrate, format: format,
            fileSizeBytes: fileSizeBytes,
            responseTimeMS: responseTimeMS, detail: detail)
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

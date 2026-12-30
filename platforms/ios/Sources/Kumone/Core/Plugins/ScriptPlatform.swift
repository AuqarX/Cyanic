// ScriptPlatform.swift
//
// Adapted from Coda 0.1.7 `Sources/Coda/Core/Plugins/ScriptPlatform.swift`
// and `PluginModels.swift` (Wow-CaiCai/Coda), Copyright (C) the Coda
// authors. Coda is free software licensed under the GNU Affero General
// Public License v3.0 (AGPL-3.0); see COPYING in the Coda repository.
// The plugin capability shapes follow PluginSDK/coda.d.ts (after
// folia-major's Folium 2 source mods, AGPL-3.0).
//
// Cyanic adaptation (plugin stage 1, subtask C): the Coda
// `MusicPlatform` protocol family and `PlatformCatalogStore` do not
// exist in Cyanic, so this file defines Cyanic's own minimal platform
// protocol (`PluginPlatform`) plus the JSON ⇄ model bridge
// (`PluginModelBridge`) against Cyanic's current models
// (`Track` / `PlaylistSummary` / `AlbumSummary` / `ArtistSummary` /
// `UserProfile` / `LyricResponse` / `CloudSongItem` /
// `PlayRecordItem`). Page wiring is stage 3; nothing here touches the
// built-in NetEase/QQ implementations or the MeloX lyric chain.
//
// Host types assumed from stage-1 subtasks A/B, with Coda-identical
// signatures: `PluginRuntime` (`invoke(source:capability:member:_:timeout:)`,
// `streamTimeout(source:)`, `registerFile(_:)`, `sourceRegistrations`,
// `manifest`, `uploadTimeout`), `PluginManifest` / `PluginManifest.Source`
// (`id`, `name.localized`, `shortName`, `mark.glyph`, `mark.palette`),
// `PluginSourceRegistration` (`has(_:_:)`, `value(_:_:)`, `capabilities`,
// `hasAvailability`), `PluginError` (`code`, `message`, `host(_:_:)`,
// `notRunning`) and `JSONValue` (Coda's enum with `string` / `int` /
// `bool` / `double` / `array` / `object` accessors and literal
// conformances).

import CryptoKit
import Foundation

// MARK: - Errors

/// Failures the adapter raises itself; plugin-reported failures stay
/// `PluginError` (with its `code`) so callers can tell them apart.
enum PluginPlatformError: LocalizedError, Equatable {
    /// The plugin did not register this capability member.
    case unsupported(capability: String, member: String)
    /// The plugin answered, but the item is gone (`not-found`).
    case notFound
    /// The call needs a signed-in account (`auth-required`).
    case authRequired
    /// The account lacks the membership for this (`membership-required`).
    case membershipRequired
    /// A plugin answer could not be read as the declared shape.
    case malformed(String)

    var errorDescription: String? {
        switch self {
        case .unsupported(let capability, let member):
            return "插件不支持 \(capability).\(member)"
        case .notFound:
            return "内容不存在"
        case .authRequired:
            return "需要先登录"
        case .membershipRequired:
            return "当前账号会员权限不足"
        case .malformed(let detail):
            return "插件返回的数据无法识别：\(detail)"
        }
    }
}

// MARK: - Features

/// What a plugin platform can do, in Cyanic's terms. The interface
/// hides surfaces whose feature is absent (Coda's descriptor
/// endpoints, flattened to a set).
enum PluginPlatformFeature: String, Hashable, Sendable, CaseIterable {
    case searchSongs, searchAlbums, searchArtists, searchPlaylists, searchSuggestions
    case songDetails
    case playback, audioQualities, playbackReporting, lyrics
    case login, profile
    case userPlaylists, likedSongs, collectionAlbums, collectionArtists, recentPlays
    case playlistDetail, albumDetail, artistDetail, artistAlbums, similarArtists, personalizedSuggestions
    case dailySongs, recommendedSongs, personalFM, recommendedPlaylists, recommendationFeedback, intelligenceList
    case favoriteChanges, playlistCreation, playlistDeletion, playlistChanges, playlistSubscriptions
    case regionalSongs, toplists, comments, commentChanges
    case newAlbums, topArtists, highQualityPlaylists, radarPlaylists
    case cloud, cloudChanges, playRanking, profileStatistics, explore
}

// MARK: - Value types the Cyanic models do not cover

enum PluginSearchKind: String, Sendable {
    case songs, albums, artists, playlists
}

/// One search answer; only the requested kind's list is filled.
struct PluginSearchPage: Sendable {
    var songs: [Track]?
    var albums: [AlbumSummary]?
    var artists: [ArtistSummary]?
    var playlists: [PlaylistSummary]?
    var total: Int?
}

/// A playlist page: the detail model plus the ownership facts the
/// plugin reported (Cyanic's `PlaylistDetail` has no room for them).
struct PluginPlaylistContent: Sendable {
    var detail: PlaylistDetail
    var isOwned: Bool
    var isLiked: Bool
    var isChart: Bool
    var isRadio: Bool
}

struct PluginArtistPage: Sendable {
    var artist: ArtistSummary
    var hotSongs: [Track]
}

struct PluginRecentPlay: Sendable {
    var track: Track
    var playedAt: Date
}

/// Raw plugin lyrics. The MeloX rendering chain is untouched: plain
/// LRC / YRC convert to `LyricResponse` here, while QRC / KRC / lrcx
/// payloads (encrypted or not) travel raw so stage 3 can route them
/// through Cyanic's existing word-lyric decoders.
struct PluginLyrics: Sendable, Equatable {
    enum MainFormat: String, Sendable {
        case yrc, qrc, krc, lrcx
    }

    var instrumental: Bool = false
    var lrc: String?
    var mainFormat: MainFormat?
    var mainText: String?
    var mainEncrypted: Bool = false
    var translation: String?
    var romanization: String?

    /// The Cyanic lyric model for the formats that need no decoding;
    /// nil when the payload must go through the existing QRC/KRC/lrcx
    /// chain first.
    func lyricResponse() -> LyricResponse? {
        if instrumental {
            return LyricResponse(
                lrc: nil, tlyric: nil, romalrc: nil, yrc: nil,
                ytlrc: nil, yromalrc: nil, lyricUser: nil,
                transUser: nil, nolyric: true, uncollected: nil,
                pureMusic: true)
        }
        var yrc: String?
        if let mainText, !mainText.isEmpty {
            switch mainFormat {
            case .yrc:
                yrc = mainText
            case .qrc, .krc, .lrcx:
                return nil
            case nil:
                break
            }
        }
        let plain = lrc.flatMap { $0.isEmpty ? nil : $0 }
        guard plain != nil || yrc != nil else {
            return LyricResponse(
                lrc: nil, tlyric: nil, romalrc: nil, yrc: nil,
                ytlrc: nil, yromalrc: nil, lyricUser: nil,
                transUser: nil, nolyric: true, uncollected: nil,
                pureMusic: nil)
        }
        return LyricResponse(
            lrc: plain.map { LyricResponse.LyricBody(lyric: $0) },
            tlyric: translation.map { LyricResponse.LyricBody(lyric: $0) },
            romalrc: romanization.map { LyricResponse.LyricBody(lyric: $0) },
            yrc: yrc.map { LyricResponse.LyricBody(lyric: $0) },
            ytlrc: nil, yromalrc: nil, lyricUser: nil, transUser: nil,
            nolyric: nil, uncollected: nil, pureMusic: nil)
    }
}

struct PluginCommentUser: Sendable, Equatable {
    var id: String
    var nickname: String
    var avatarURL: String?
}

struct PluginComment: Sendable, Identifiable, Equatable {
    /// The plugin's own comment id (kept as text; Coda hashes it to
    /// an Int, Cyanic's stage-3 comment UI does not need that).
    var id: String
    var content: String
    var time: Date
    var likedCount: Int
    var liked: Bool
    var user: PluginCommentUser
    var replyToNickname: String?
    var replyToContent: String?
    /// Floor replies （楼中楼） carried inline by the
    /// source (QQ host read, fix173); empty otherwise.
    var replies: [PluginComment] = []
    var location: String? = nil
    /// Written by the signed-in account (QQ host read
    /// IsSelf / enable_delete, fix184); plugin sources
    /// leave it false and the sheet falls back to the
    /// user-id comparison.
    var isOwn: Bool = false
    /// Floor owner's id for replies (QQ rootCmID,
    /// fix184 review L5); empty for floor owners and
    /// plugin sources. Lets a rejected sub-comment
    /// reply fall back to the floor owner.
    var rootID: String = ""
}

enum PluginCommentSort: String, Sendable {
    case hot, newest, recommended
}

struct PluginCommentsPage: Sendable {
    var comments: [PluginComment]
    var hotComments: [PluginComment]
    var total: Int
    var hasMore: Bool
    /// Server row count before local filtering (QQ
    /// host read); 0 means "use comments.count".
    var rawCount: Int = 0
}

/// One home-page block a plugin declared (`coda.home@1` `blocks`).
struct PluginHomeBlock: Sendable, Equatable {
    enum Layout: Sendable { case songs, playlists }
    var slot: String
    var title: String
    var layout: Layout
    var requiresLogin: Bool
    var isOptional: Bool
}

enum PluginHomeContent: Sendable {
    case songs([Track])
    case playlists([PlaylistSummary])
}

struct PluginExploreShelf: Sendable, Equatable {
    enum Tier: String, Sendable { case recommended, popular, curated, styles }
    var id: String
    var title: String
    var tier: Tier
}

struct PluginExplorePage: Sendable {
    var playlists: [PlaylistSummary]
    var nextOffset: Int?
}

struct PluginRadarPlaylist: Sendable, Identifiable {
    var summary: PlaylistSummary
    var subtitle: String?
    var id: Int { summary.id }
}

struct PluginToplistPreview: Sendable {
    var songs: [Track]
    var previousRanks: [Int: Int]
    var growthRatios: [Int: Double]
}

struct PluginCloudPage: Sendable {
    var items: [CloudSongItem]
    var hasMore: Bool
    var size: Int64?
    var maxSize: Int64?
}

struct PluginProfileStatistics: Sendable, Equatable {
    var level: Int?
    var listenSongs: Int?
    var follows: Int?
    var followeds: Int?
    var playlistCount: Int?
}

/// A listening scene (`coda.home@1.getListeningScenes`). Cyanic has
/// no scene surface yet; the shape is kept so stage 3 can adopt it
/// without another protocol change.
struct PluginListeningScene: Sendable, Equatable {
    var title: String
    var mode: String
    var sceneID: Int?
}

struct PluginSceneFeedState: Sendable, Equatable {
    var startedAt: Int64
    var requestCount: Int
    var cursor: String
    var hasMore: Bool
}

struct PluginSceneFeedRequest: Sendable {
    enum Kind: Sendable {
        case scene(PluginListeningScene)
        case radio(id: String, flowType: Int, triggerInfo: String)
    }
    var kind: Kind
    var state: PluginSceneFeedState
    var excluding: Set<String>
    var played: [(mediaID: String, type: String, duration: Double, playedMS: Double)]
}

struct PluginSceneFeedPage: Sendable {
    var songs: [Track]
    var state: PluginSceneFeedState
}

/// One playable address as the plugin reported it, before the
/// playback chain prepares it (`ResolvedAudioSource.playable()`).
struct PluginStreamInfo: Sendable {
    var url: URL
    var quality: AudioQuality?
    var bitrate: Int?
    var size: Int?
    var format: String?
    var durationMS: Int?
}

/// A playback report event (`reports@1.reportPlayback`).
struct PluginPlaybackEvent: Sendable {
    enum Kind: Sendable { case start, end }
    var kind: Kind
    var track: Track
    var position: TimeInterval
    var progress: Double = 0
    var duration: TimeInterval = 0
    var completed: Bool = false
    var quality: String?
}

/// A saved plugin account, as stage 3 will persist it. Credentials
/// are the plugin's own cookie set; the host is their keeper.
struct PluginSavedAccount: Sendable, Equatable {
    var sourceID: String
    var userID: String
    var nickname: String
    var avatarURL: String?
    var credentials: [String: String]
}

struct PluginQRCode: Sendable {
    var key: String
    var url: String?
    var imageData: Data?
    var prompt: String?
}

enum PluginLoginState: Sendable {
    case waiting
    case scanned
    case expired
    case confirmed(PluginLoginResult)
    case error(String)
}

struct PluginLoginResult: Sendable {
    var credentials: [String: String]
    var nickname: String
}

struct PluginMembershipInfo: Sendable {
    var name: String
    var isMember: Bool?
    var profile: UserProfile?
}

enum PluginAccountValidity: Sendable {
    case valid, invalid, unknown
}

// MARK: - Descriptor

/// Everything stage 3 needs to place a plugin platform in the
/// interface without asking the plugin again.
struct PluginPlatformDescriptor: Sendable {
    var sourceID: String
    var name: String
    var shortName: String
    /// LX catalogue code (`wy` / `tx` / `kg` / `kw`), nil for a
    /// source-only plugin Cyanic has no catalogue slot for.
    var platformCode: String?
    var palette: [UInt32]
    var glyph: String?
    var features: Set<PluginPlatformFeature>
    var homeBlocks: [PluginHomeBlock]
    /// Home module order as declared (`similar` / `scenes` /
    /// `albums` / `artists` / block slots).
    var homeModules: [String]
    var dailySongsTitle: String?
    var homeDailyTitle: String?
    var dailySongsRefreshNote: String?
    var playlistSectionTitle: String?
    var followsArtistsByName: Bool = false
    var recentPlaysLimit: Int?
    var renamesPlaylists: Bool = false
    var namesOwnQualityTiers: Bool = false
    var audioSourceFetchesWholeFile: Bool = false
    var likedSongsAlwaysAvailable: Bool = false
    var listsUnmatchedCloudFiles: Bool = false
    var commentsNeedLogin: Bool = false
    var rankingPeriods: [(title: String, value: Int)] = []
    var qrChannels: [(id: String, name: String, prompt: String?, singleDeviceHint: String?)] = []
    /// The platform's own stream source (search-match + direct),
    /// when the plugin serves playback for its own songs.
    var audioSource: ScriptAudioSource?
    /// A source-only plugin's stream source (`foreignSongs: true`):
    /// handed other platforms' songs directly.
    var foreignAudioSource: ScriptAudioSource?

    func has(_ feature: PluginPlatformFeature) -> Bool { features.contains(feature) }
}

// MARK: - Cyanic's minimal platform protocol

/// The seam stage 3 wires pages against. One conformer per plugin
/// source (`ScriptPlatform`); the built-in platforms keep their own
/// paths until stage 3 decides otherwise. Methods for capabilities
/// the plugin did not register throw
/// `PluginPlatformError.unsupported` — and the matching feature is
/// absent from `descriptor`, so the interface does not ask.
@MainActor
protocol PluginPlatform: AnyObject {
    var descriptor: PluginPlatformDescriptor { get }
    var sourceID: String { get }
    var platformCode: String? { get }
    var hasSession: Bool { get }
    var sessionProfile: UserProfile? { get }
    /// The signed-in account's native user id ("" when signed out).
    var activeUserID: String { get }

    func hasCapability(_ capability: String, _ member: String) -> Bool

    // auth@1
    func restoreSession(_ account: PluginSavedAccount)
    func clearSession()
    func createQRCode(channelID: String?) async throws -> PluginQRCode
    func checkLogin(key: String) async throws -> PluginLoginState
    func cancelQRCode(key: String) async
    func sendSMSCode(phone: String) async throws -> Int
    func smsLogin(phone: String, code: String) async throws -> PluginLoginResult
    func webLogin() async throws -> PluginLoginResult
    func cancelLogin() async
    func refreshSessionProfile() async -> Bool
    func identify(credentials: [String: String], nickname: String) async throws -> PluginSavedAccount
    func validity(of account: PluginSavedAccount) async throws -> PluginAccountValidity
    func membership(of account: PluginSavedAccount) async throws -> PluginMembershipInfo
    func revokeSession(_ credentials: [String: String]) async throws
    /// Starts the plugin's session-renewal loop; `onRenewed` fires
    /// after a renewal so stage 3 can persist the fresh credentials.
    func maintainSession(onRenewed: @escaping @MainActor ([String: String]) -> Void) -> Task<Void, Never>?

    // search@1 / songs@1
    func search(_ keyword: String, kind: PluginSearchKind, limit: Int, offset: Int) async throws -> PluginSearchPage
    func searchSuggestions(_ keyword: String, limit: Int) async throws -> [String]
    func songDetails(ids: [Int]) async throws -> [Track]

    // playback.audio@1
    func stream(for track: Track, quality: AudioQuality) async throws -> PluginStreamInfo?
    func qualityOptions(for track: Track) async throws -> [SourceQualityOption]

    // lyrics@1
    func lyrics(for track: Track) async throws -> PluginLyrics

    // library@1
    func userPlaylists() async throws -> [PlaylistSummary]
    func likedSongs() async throws -> [Track]
    func savedAlbums() async throws -> [AlbumSummary]
    func followedArtists() async throws -> [ArtistSummary]
    func recentSongs(limit: Int) async throws -> [PluginRecentPlay]

    // catalog@1
    func playlistDetail(id: Int) async throws -> PluginPlaylistContent
    func albumDetail(id: Int) async throws -> AlbumDetailResponse
    func artistDetail(id: Int) async throws -> PluginArtistPage
    func artistAlbums(id: Int, limit: Int, offset: Int) async throws -> (albums: [AlbumSummary], hasMore: Bool, total: Int?)
    func artistTracks(id: Int, limit: Int, offset: Int) async throws -> (name: String, tracks: [Track], hasMore: Bool, total: Int?)
    func similarArtists(id: Int) async throws -> [ArtistSummary]
    func similarSongs(id: Int, limit: Int) async throws -> [Track]
    func artistAliases(id: Int) async throws -> [String]
    func playlistCover(id: Int) async throws -> String?

    // recommendations@1
    func dailySongs() async throws -> [Track]
    func recommendedSongs() async throws -> [Track]
    func personalFM() async throws -> [Track]
    func recommendedPlaylists(limit: Int) async throws -> [PlaylistSummary]
    /// `daily` returns a replacement song; `fm` returns nil.
    func dislikeSong(id: Int, fromDaily: Bool) async throws -> Track?
    func intelligenceList(songID: Int, playlistID: Int?) async throws -> [Track]

    // explore@1
    var exploreShelves: [PluginExploreShelf] { get }
    func refreshExploreShelves() async -> Bool?
    func explorePage(shelfID: String, offset: Int, limit: Int) async throws -> PluginExplorePage

    // mutations@1
    func setLiked(_ track: Track, liked: Bool) async throws
    func createPlaylist(name: String, isPrivate: Bool) async throws -> PlaylistSummary
    func deletePlaylist(id: Int) async throws
    func renamePlaylist(id: Int, name: String) async throws -> String
    func updatePlaylistTracks(id: Int, tracks: [Track], adding: Bool) async throws
    func setPlaylistSubscribed(id: Int, subscribed: Bool) async throws
    func setAlbumSaved(id: Int, saved: Bool) async throws
    func isAlbumSaved(id: Int) async throws -> Bool?
    func setArtistFollowed(id: Int, followed: Bool) async throws
    func isArtistFollowed(id: Int) async throws -> Bool

    // coda.home@1
    func homeFeed(refresh: Bool) async throws -> [String: PluginHomeContent]
    func homeSongs(areaID: Int) async throws -> [Track]
    func listeningScenes() async throws -> [PluginListeningScene]
    func sceneFeed(_ request: PluginSceneFeedRequest) async throws -> PluginSceneFeedPage

    // coda.charts@1
    func toplists() async throws -> [PlaylistSummary]
    func toplistPreview(id: Int, timeout: TimeInterval?) async throws -> PluginToplistPreview?

    // coda.browse@1
    func newAlbums(limit: Int, offset: Int) async throws -> [AlbumSummary]
    func topArtists(limit: Int) async throws -> [ArtistSummary]
    func categoryPlaylists(category: String, order: String, limit: Int, offset: Int) async throws -> (playlists: [PlaylistSummary], total: Int?, hasMore: Bool)
    func highQualityPlaylists(category: String, limit: Int, before: Int) async throws -> (playlists: [PlaylistSummary], before: Int?, hasMore: Bool)
    func dailyPlaylists() async throws -> [PlaylistSummary]
    func radarPlaylists() async throws -> [PluginRadarPlaylist]

    // coda.comments@1
    func comments(for track: Track, sort: PluginCommentSort, offset: Int, limit: Int, before: Double) async throws -> PluginCommentsPage
    func postComment(track: Track, content: String, replyingTo commentID: String?) async throws
    func likeComment(track: Track, commentID: String, liked: Bool) async throws
    func deleteComment(track: Track, commentID: String) async throws

    // coda.cloud@1
    func cloudTracks() async throws -> PluginCloudPage
    func uploadCloudFile(at url: URL) async throws
    func deleteCloudTrack(_ track: Track) async throws

    // coda.stats@1
    func playRanking(userID: String?, week: Bool) async throws -> [PlayRecordItem]
    func listeningRank(period: Int) async throws -> [PlayRecordItem]
    func profileStatistics(userID: String) async throws -> PluginProfileStatistics

    // reports@1
    /// True when the plugin accepted the event (its JS call
    /// completed); false when it cannot take it now, so the
    /// host's segment accounting can queue the segment instead
    /// of counting it as reported.
    func reportPlayback(_ event: PluginPlaybackEvent) async -> Bool
    func recentPlay(_ track: Track) async
}

extension PluginPlatform {
    /// 无参便利转发：协议见证不认实现侧默认值，带参
    /// 要求为正式见证，无参调用点经此转发（timeout
    /// 为 nil 时走插件运行时默认超时）。
    func toplistPreview(id: Int) async throws -> PluginToplistPreview? {
        try await toplistPreview(id: id, timeout: nil)
    }
}

// MARK: - Model bridge

/// Converts between the plugin JSON shapes (PluginSDK/coda.d.ts) and
/// Cyanic's models, both ways.
///
/// ID strategy: Cyanic models carry `Int` ids. A numeric plugin id
/// (NetEase) passes through unchanged; a textual one (QQ songmid /
/// album mid / singer mid) maps through a stable FNV-1a hash. The
/// native id always travels with the model — on `Track` in
/// `sourceMetadata["songmid"]` (which `playbackKey` already keys
/// on), on artists in `ArtistRef.providerID`, and for playlists /
/// albums / artists in this bridge's registry, because
/// `PlaylistSummary` / `AlbumSummary` / `ArtistSummary` have no
/// metadata field. The registry persists to
/// `Application Support/Cyanic/PluginBridgeRegistry.json`
/// (`PluginBridgeRegistryStore`), so a summary saved across
/// launches hands its native id back to the plugin after a cold
/// start; `Track` needs no entry (its songmid self-heals from
/// `sourceMetadata`).
final class PluginModelBridge: @unchecked Sendable {
    let sourceID: String
    /// LX catalogue code stamped on every converted track.
    let platformCode: String

    private let lock = NSLock()
    private var playlistNativeIDs: [Int: String] = [:]
    private var playlistFlags: [Int: PlaylistFlags] = [:]
    private var playlistOrder: [Int] = []
    private var albumNativeIDs: [Int: String] = [:]
    private var albumOrder: [Int] = []
    private var artistNativeIDs: [Int: String] = [:]
    private var artistOrder: [Int] = []
    private var trackCache: [Int: Track] = [:]
    private var trackCacheOrder: [Int] = []

    struct PlaylistFlags: Sendable, Codable {
        var isLiked: Bool = false
        var isDaily: Bool = false
        var isOwned: Bool?
        var isSubscribed: Bool?
        var ownerID: String?
        var kind: String = "playlist"
        var description: String?
        var data: [String: JSONValue] = [:]
        // Summary facts remembered at registration
        // (fix166): the detail call sends the playlist
        // back to the plugin, which echoes it — without
        // these the echoed playlist lost its title,
        // cover and track count, so QQ detail pages
        // rendered nameless with no immersive background.
        // Optional so older persisted registries decode.
        var name: String?
        var coverURL: String?
        var trackCount: Int?
    }

    init(sourceID: String) {
        self.sourceID = sourceID
        platformCode = Self.platformCode(for: sourceID) ?? sourceID.lowercased()
        let snapshot = PluginBridgeRegistryStore.shared.snapshot(sourceID: sourceID)
        for (key, entry) in snapshot.playlists {
            guard let intID = Int(key) else { continue }
            playlistNativeIDs[intID] = entry.nativeID
            playlistFlags[intID] = entry.flags
        }
        playlistOrder = snapshot.playlistOrder.compactMap(Int.init)
            .filter { playlistNativeIDs[$0] != nil || playlistFlags[$0] != nil }
        for (key, nativeID) in snapshot.albums {
            guard let intID = Int(key) else { continue }
            albumNativeIDs[intID] = nativeID
        }
        albumOrder = snapshot.albumOrder.compactMap(Int.init).filter { albumNativeIDs[$0] != nil }
        for (key, nativeID) in snapshot.artists {
            guard let intID = Int(key) else { continue }
            artistNativeIDs[intID] = nativeID
        }
        artistOrder = snapshot.artistOrder.compactMap(Int.init).filter { artistNativeIDs[$0] != nil }
    }

    /// Plugin source id → LX catalogue code.
    static func platformCode(for sourceID: String) -> String? {
        switch sourceID.lowercased() {
        case "netease", "163", "cloudmusic": return "wy"
        case "qq", "qqmusic": return "tx"
        case "kugou": return "kg"
        case "kuwo": return "kw"
        case "qishui": return "qs"
        default: return nil
        }
    }

    /// LX catalogue code → plugin source id (for `ForeignSong.source`).
    static func pluginSourceID(forPlatformCode code: String) -> String {
        switch code.lowercased() {
        case "wy": return "netease"
        case "tx": return "qq"
        case "kg": return "kugou"
        case "kw": return "kuwo"
        case "qs": return "qishui"
        default: return code.lowercased()
        }
    }

    /// A plugin id as a Cyanic `Int` id: numeric ids pass through,
    /// textual ids hash (FNV-1a 64, folded positive, never 0).
    static func intID(_ nativeID: String) -> Int {
        if let numeric = Int(nativeID), numeric > 0 { return numeric }
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in nativeID.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        let folded = Int(hash & 0x7fff_ffff_ffff_ffff)
        return folded == 0 ? 1 : folded
    }

    // MARK: Registry

    func remember(_ track: Track) {
        lock.lock()
        defer { lock.unlock() }
        if trackCache[track.id] == nil { trackCacheOrder.append(track.id) }
        trackCache[track.id] = track
        if trackCacheOrder.count > 2000 {
            let evict = Array(trackCacheOrder.prefix(500))
            trackCacheOrder.removeFirst(500)
            for id in evict { trackCache[id] = nil }
        }
    }

    func cachedTrack(id: Int) -> Track? {
        lock.lock()
        defer { lock.unlock() }
        return trackCache[id]
    }

    func playlistNativeID(_ id: Int) -> String {
        lock.lock()
        defer { lock.unlock() }
        return playlistNativeIDs[id] ?? String(id)
    }

    func flags(forPlaylist id: Int) -> PlaylistFlags {
        lock.lock()
        defer { lock.unlock() }
        return playlistFlags[id] ?? PlaylistFlags()
    }

    func setFlags(_ flags: PlaylistFlags, forPlaylist id: Int) {
        lock.lock()
        if playlistFlags[id] == nil, playlistNativeIDs[id] == nil { playlistOrder.append(id) }
        playlistFlags[id] = flags
        let nativeID = playlistNativeIDs[id] ?? String(id)
        evictPlaylistsIfNeeded()
        lock.unlock()
        PluginBridgeRegistryStore.shared.recordPlaylist(
            sourceID: sourceID, intID: id, nativeID: nativeID, flags: flags)
    }

    func albumNativeID(_ id: Int) -> String {
        lock.lock()
        defer { lock.unlock() }
        return albumNativeIDs[id] ?? String(id)
    }

    func artistNativeID(_ id: Int) -> String {
        lock.lock()
        defer { lock.unlock() }
        return artistNativeIDs[id] ?? String(id)
    }

    /// Registers a textual native id and returns its stable `Int`
    /// id (stage 3 catalog seam: LX string ids entering plugin
    /// catalog calls). Idempotent; the registration persists, so
    /// `playlistNativeID(_:)` recovers the native id after a cold
    /// start. Existing playlist flags are preserved.
    func playlistIntID(forNativeID nativeID: String) -> Int {
        let id = Self.intID(nativeID)
        registerPlaylist(id, nativeID: nativeID, flags: flags(forPlaylist: id))
        return id
    }

    func albumIntID(forNativeID nativeID: String) -> Int {
        let id = Self.intID(nativeID)
        registerAlbum(id, nativeID: nativeID)
        return id
    }

    func artistIntID(forNativeID nativeID: String) -> Int {
        let id = Self.intID(nativeID)
        registerArtist(id, nativeID: nativeID)
        return id
    }

    private func registerPlaylist(_ intID: Int, nativeID: String, flags: PlaylistFlags) {
        lock.lock()
        if playlistNativeIDs[intID] == nil, playlistFlags[intID] == nil { playlistOrder.append(intID) }
        playlistNativeIDs[intID] = nativeID
        playlistFlags[intID] = flags
        evictPlaylistsIfNeeded()
        lock.unlock()
        PluginBridgeRegistryStore.shared.recordPlaylist(
            sourceID: sourceID, intID: intID, nativeID: nativeID, flags: flags)
    }

    private func registerAlbum(_ intID: Int, nativeID: String) {
        lock.lock()
        if albumNativeIDs[intID] == nil { albumOrder.append(intID) }
        albumNativeIDs[intID] = nativeID
        evictAlbumsIfNeeded()
        lock.unlock()
        PluginBridgeRegistryStore.shared.recordAlbum(sourceID: sourceID, intID: intID, nativeID: nativeID)
    }

    private func registerArtist(_ intID: Int, nativeID: String) {
        lock.lock()
        if artistNativeIDs[intID] == nil { artistOrder.append(intID) }
        artistNativeIDs[intID] = nativeID
        evictArtistsIfNeeded()
        lock.unlock()
        PluginBridgeRegistryStore.shared.recordArtist(sourceID: sourceID, intID: intID, nativeID: nativeID)
    }

    // Registry caps (called with `lock` held): the persisted store
    // applies the same limits, so a cold start seeds at most
    // `entryLimit` entries per kind and source.
    private func evictPlaylistsIfNeeded() {
        guard playlistOrder.count > PluginBridgeRegistryStore.entryLimit else { return }
        let evict = Array(playlistOrder.prefix(500))
        playlistOrder.removeFirst(500)
        for id in evict {
            playlistNativeIDs[id] = nil
            playlistFlags[id] = nil
        }
    }

    private func evictAlbumsIfNeeded() {
        guard albumOrder.count > PluginBridgeRegistryStore.entryLimit else { return }
        let evict = Array(albumOrder.prefix(500))
        albumOrder.removeFirst(500)
        for id in evict { albumNativeIDs[id] = nil }
    }

    private func evictArtistsIfNeeded() {
        guard artistOrder.count > PluginBridgeRegistryStore.entryLimit else { return }
        let evict = Array(artistOrder.prefix(500))
        artistOrder.removeFirst(500)
        for id in evict { artistNativeIDs[id] = nil }
    }

    // MARK: Plugin → Cyanic

    /// A list, or a page's `items`.
    static func items(_ value: JSONValue?) -> [JSONValue] {
        value?.array ?? value?["items"]?.array ?? []
    }

    private static func credits(_ value: JSONValue?) -> [(id: String?, name: String, coverURL: String?)] {
        switch value {
        case .string(let text):
            return text.isEmpty ? [] : [(nil, text, nil)]
        case .array(let list):
            return list.compactMap { item in
                if case .string(let name) = item { return (nil, name, nil) }
                guard let name = item["name"]?.string, !name.isEmpty else { return nil }
                let id = item["id"]?.string
                return (id?.isEmpty == false ? id : nil, name, item["coverUrl"]?.string)
            }
        case .object:
            guard let name = value?["name"]?.string, !name.isEmpty else { return [] }
            return [(value?["id"]?.string, name, value?["coverUrl"]?.string)]
        default:
            return []
        }
    }

    private static func jsonString(_ value: JSONValue) -> String? {
        guard let data = try? JSONEncoder().encode(value) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    private static func jsonValue(_ string: String?) -> JSONValue? {
        guard let string, let data = string.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(JSONValue.self, from: data)
    }

    /// Plugin `Song` → `Track`. Nil without a usable `id`.
    func track(_ value: JSONValue) -> Track? {
        guard let object = value.object,
              let nativeID = object["id"]?.string, !nativeID.isEmpty else { return nil }
        let credits = Self.credits(object["artists"] ?? object["artist"])
        let artists = credits.map { credit in
            ArtistRef(
                id: credit.id.map(Self.intID) ?? 0,
                name: credit.name,
                picUrl: credit.coverURL,
                providerID: credit.id)
        }
        var albumName = ""
        var albumNativeID: String?
        switch object["album"] {
        case .string(let name):
            albumName = name
        case .object(let album):
            albumName = album["name"]?.string ?? album["title"]?.string ?? ""
            if let id = album["id"]?.string, !id.isEmpty { albumNativeID = id }
        default:
            break
        }
        let coverURL = object["coverUrl"]?.string
        let fee = object["fee"]?.int ?? (object["vip"]?.bool == true ? 1 : 0)
        let kind = object["kind"]?.string ?? "song"
        var metadata: [String: String] = [
            "songmid": nativeID,
            "source": platformCode,
            "plugin_source": sourceID,
        ]
        if let albumNativeID {
            metadata["albumId"] = albumNativeID
            registerAlbum(Self.intID(albumNativeID), nativeID: albumNativeID)
        }
        if let data = object["data"], data != .null,
           let encoded = Self.jsonString(data) {
            metadata["plugin_data"] = encoded
        }
        for credit in credits {
            if let id = credit.id { registerArtist(Self.intID(id), nativeID: id) }
        }
        let track = Track(
            id: Self.intID(nativeID),
            name: object["title"]?.string ?? object["name"]?.string ?? "",
            artists: artists,
            album: AlbumRef(
                id: albumNativeID.map(Self.intID) ?? 0,
                name: albumName,
                picUrl: coverURL),
            durationMS: object["durationMs"]?.int ?? 0,
            alias: [],
            transNames: [],
            fee: fee,
            mvID: 0,
            trackNo: 0,
            disc: nil,
            noCopyright: false,
            isCloud: kind == "cloud",
            embeddedPrivilege: nil,
            audioAvailability: .unknown
        ).withSource(platformCode, metadata: metadata)
        remember(track)
        return track
    }

    func tracks(_ value: JSONValue?) -> [Track] {
        Self.items(value).compactMap { track($0) }
    }

    /// Plugin `Playlist` → `PlaylistSummary` (flags kept aside).
    func playlistSummary(_ value: JSONValue) -> PlaylistSummary? {
        guard let object = value.object,
              let nativeID = object["id"]?.string, !nativeID.isEmpty else { return nil }
        let intID = Self.intID(nativeID)
        var flags = PlaylistFlags()
        flags.isLiked = object["isLiked"]?.bool ?? false
        flags.isDaily = object["isDaily"]?.bool ?? false
        flags.isOwned = object["isOwned"]?.bool
        flags.isSubscribed = object["isSubscribed"]?.bool
        flags.ownerID = object["ownerId"]?.string
        flags.kind = object["type"]?.string ?? "playlist"
        flags.description = object["description"]?.string
        flags.name = object["title"]?.string ?? object["name"]?.string
        flags.coverURL = object["coverUrl"]?.string
        flags.trackCount = object["trackCount"]?.int
        flags.data = object["data"]?.object ?? [:]
        registerPlaylist(intID, nativeID: nativeID, flags: flags)
        let creatorName = object["creatorName"]?.string
        let creator = creatorName.map {
            PlaylistCreator(
                userId: flags.ownerID.flatMap(Int.init) ?? 0,
                nickname: $0,
                avatarUrl: object["creatorAvatarUrl"]?.string)
        }
        return PlaylistSummary(
            id: intID,
            name: object["title"]?.string ?? object["name"]?.string ?? "",
            coverURL: object["coverUrl"]?.string,
            playCount: object["playCount"]?.int ?? 0,
            trackCount: object["trackCount"]?.int ?? 0,
            copywriter: object["copywriter"]?.string,
            creator: creator,
            specialType: flags.isLiked ? 5 : 0,
            privacy: 0,
            subscribed: flags.isSubscribed ?? false,
            updateTime: 0)
    }

    func playlistSummaries(_ value: JSONValue?) -> [PlaylistSummary] {
        Self.items(value).compactMap { playlistSummary($0) }
    }

    /// Plugin `Album` → `AlbumSummary`.
    func albumSummary(_ value: JSONValue) -> AlbumSummary? {
        guard let object = value.object,
              let nativeID = object["id"]?.string, !nativeID.isEmpty else { return nil }
        let intID = Self.intID(nativeID)
        registerAlbum(intID, nativeID: nativeID)
        let artistName = Self.credits(object["artists"] ?? object["artist"])
            .map(\.name).joined(separator: " / ")
        return AlbumSummary(
            id: intID,
            name: object["title"]?.string ?? object["name"]?.string ?? "",
            picUrl: object["coverUrl"]?.string,
            artistName: artistName,
            publishTime: object["releaseDate"]?.int ?? 0,
            size: object["trackCount"]?.int ?? 0,
            subType: object["releaseType"]?.string,
            alias: [])
    }

    func albumSummaries(_ value: JSONValue?) -> [AlbumSummary] {
        Self.items(value).compactMap { albumSummary($0) }
    }

    /// Plugin `Artist` → `ArtistSummary`.
    func artistSummary(_ value: JSONValue) -> ArtistSummary? {
        guard let object = value.object,
              let nativeID = object["id"]?.string, !nativeID.isEmpty else { return nil }
        let intID = Self.intID(nativeID)
        registerArtist(intID, nativeID: nativeID)
        return ArtistSummary(
            id: intID,
            name: object["name"]?.string ?? "",
            picUrl: object["coverUrl"]?.string,
            albumSize: object["albumCount"]?.int ?? 0,
            musicSize: object["songCount"]?.int ?? 0,
            briefDesc: object["description"]?.string,
            alias: Self.items(object["aliases"]).compactMap(\.string).filter { !$0.isEmpty },
            followed: false)
    }

    func artistSummaries(_ value: JSONValue?) -> [ArtistSummary] {
        Self.items(value).compactMap { artistSummary($0) }
    }

    /// Plugin `Profile` → `UserProfile`. Statistics fields start at
    /// 0; `coda.stats@1.getProfileStatistics` fills them in the
    /// capabilities layer, never guessed here.
    func userProfile(_ value: JSONValue) -> UserProfile? {
        guard let userID = value["userId"]?.string, !userID.isEmpty else { return nil }
        return UserProfile(
            userId: Self.intID(userID),
            nickname: value["nickname"]?.string ?? "",
            avatarUrl: value["avatarUrl"]?.string,
            backgroundUrl: nil,
            signature: nil,
            vipType: value["vipType"]?.int ?? 0,
            // Counts ride the profile payload on both
            // plugins (fix170): parse them instead of
            // zeroing — the statistics capability merges
            // over these, but a plugin whose statistics
            // call fails or is absent must not lose the
            // counts its own profile already returned.
            level: Self.countField(value, keys: ["level"]) ?? 0,
            follows: Self.countField(value, keys: [
                "follows", "follow", "following", "followNum", "followCount"]) ?? 0,
            followeds: Self.countField(value, keys: [
                "followeds", "fans", "follower", "followers", "fansNum",
                "fansCount", "followerCount"]) ?? 0,
            listenSongs: Self.countField(value, keys: [
                "listenSongs", "listenCount", "listenNum", "songCount",
                "playCount"]) ?? 0,
            playlistBeSubscribedCount: Self.countField(value, keys: [
                "playlistBeSubscribedCount", "playlistCount"]) ?? 0)
    }

    /// First integer count among `keys`, searched on the
    /// payload itself and its nested statistics containers
    /// (`statistics` / `counts` / `profile` / `data`) —
    /// plugins nest the account counts differently, and a
    /// count the plugin returned must not read as absent
    /// because of the wrapper it chose.
    static func countField(_ value: JSONValue, keys: [String]) -> Int? {
        let containers: [JSONValue?] = [
            value, value["statistics"], value["counts"],
            value["profile"], value["data"],
        ]
        // 键优先序（fix170 复核）：协议键跨容器先行，
        // 顶层回退键（如 playCount）不抢嵌套协议键；
        // 数字字符串与数字同等接受。
        for key in keys {
            for container in containers {
                guard let container, let field = container[key] else { continue }
                if let count = field.int { return count }
                if let text = field.string,
                   let count = Int(text.trimmingCharacters(in: .whitespaces)) {
                    return count
                }
            }
        }
        return nil
    }

    /// Plugin `Lyrics` → raw `PluginLyrics` (no decoding here).
    func lyrics(_ value: JSONValue) -> PluginLyrics {
        var result = PluginLyrics()
        result.instrumental = value["instrumental"]?.bool ?? false
        result.lrc = value["lrc"]?.string.flatMap { $0.isEmpty ? nil : $0 }
        result.translation = value["translation"]?.string.flatMap { $0.isEmpty ? nil : $0 }
        result.romanization = value["romanization"]?.string.flatMap { $0.isEmpty ? nil : $0 }
        if let main = value["main"], let text = main["text"]?.string, !text.isEmpty {
            result.mainFormat = PluginLyrics.MainFormat(
                rawValue: (main["format"]?.string ?? "lrc").lowercased())
            result.mainText = text
            result.mainEncrypted = main["encrypted"]?.bool ?? false
            if result.mainFormat == nil {
                // An undeclared main format is plain LRC by contract.
                result.lrc = result.lrc ?? text
                result.mainText = nil
            }
        }
        // Some plugins answer with a bare `yrc` field instead of `main`.
        if result.mainText == nil, let yrc = value["yrc"]?.string, !yrc.isEmpty {
            result.mainFormat = .yrc
            result.mainText = yrc
        }
        return result
    }

    func comment(_ value: JSONValue) -> PluginComment? {
        guard let content = value["content"]?.string else { return nil }
        let user = value["user"]
        let userID = user?["id"]?.string ?? user?["id"]?.int.map(String.init) ?? ""
        return PluginComment(
            id: value["id"]?.string ?? UUID().uuidString,
            content: content,
            time: Date(timeIntervalSince1970: (value["time"]?.double ?? 0) / 1000),
            likedCount: value["likedCount"]?.int ?? 0,
            liked: value["liked"]?.bool ?? false,
            user: PluginCommentUser(
                id: userID,
                nickname: user?["nickname"]?.string ?? "",
                avatarURL: user?["avatarUrl"]?.string),
            replyToNickname: value["replyTo"]?["nickname"]?.string,
            replyToContent: value["replyTo"]?["content"]?.string)
    }

    // MARK: Cyanic → plugin

    /// A track as the plugin sees it: its native id and the `data`
    /// it attached, handed back unchanged.
    func json(_ track: Track) -> JSONValue {
        let metadata = track.sourceMetadata
        var object: [String: JSONValue] = [
            "id": .string(metadata["songmid"] ?? String(track.id)),
            "title": .string(track.name),
            "durationMs": .number(Double(track.durationMS)),
            "fee": .number(Double(track.fee)),
        ]
        object["artists"] = .array(track.artists.map { artist in
            var credit: [String: JSONValue] = ["name": .string(artist.name)]
            if let providerID = artist.providerID { credit["id"] = .string(providerID) }
            return .object(credit)
        })
        if track.album.id > 0 || metadata["albumId"] != nil {
            object["album"] = .object([
                "id": .string(metadata["albumId"] ?? String(track.album.id)),
                "name": .string(track.album.name),
            ])
        } else if !track.album.name.isEmpty {
            object["album"] = .string(track.album.name)
        }
        if let cover = track.album.picUrl { object["coverUrl"] = .string(cover) }
        if track.isCloud { object["kind"] = "cloud" }
        if let data = Self.jsonValue(metadata["plugin_data"]) {
            object["data"] = data
        }
        return .object(object)
    }

    func json(playlistID id: Int, summary: PlaylistSummary? = nil) -> JSONValue {
        let flags = flags(forPlaylist: id)
        var object: [String: JSONValue] = ["id": .string(playlistNativeID(id))]
        if let summary {
            object["title"] = .string(summary.name)
            object["trackCount"] = .number(Double(summary.trackCount))
            if let cover = summary.coverURL { object["coverUrl"] = .string(cover) }
        } else {
            // The registered summary's facts (fix166): the
            // plugin echoes this object back as the detail's
            // playlist, so title/cover/count must ride along
            // or the detail page loses all three.
            if let name = flags.name { object["title"] = .string(name) }
            if let cover = flags.coverURL { object["coverUrl"] = .string(cover) }
            if let count = flags.trackCount { object["trackCount"] = .number(Double(count)) }
        }
        if let owner = flags.ownerID { object["ownerId"] = .string(owner) }
        if let owned = flags.isOwned { object["isOwned"] = .bool(owned) }
        if let subscribed = flags.isSubscribed { object["isSubscribed"] = .bool(subscribed) }
        if flags.isLiked { object["isLiked"] = true }
        object["type"] = .string(flags.kind)
        if !flags.data.isEmpty { object["data"] = .object(flags.data) }
        return .object(object)
    }

    func json(albumID id: Int, summary: AlbumSummary? = nil) -> JSONValue {
        var object: [String: JSONValue] = ["id": .string(albumNativeID(id))]
        if let summary {
            object["title"] = .string(summary.name)
            object["artist"] = .string(summary.artistName)
            if let cover = summary.picUrl { object["coverUrl"] = .string(cover) }
        }
        return .object(object)
    }

    func json(artistID id: Int, summary: ArtistSummary? = nil) -> JSONValue {
        var object: [String: JSONValue] = ["id": .string(artistNativeID(id))]
        if let summary {
            object["name"] = .string(summary.name)
            if let cover = summary.picUrl { object["coverUrl"] = .string(cover) }
        }
        return .object(object)
    }

    // MARK: Quality tiers

    /// Cyanic tier → plugin `Quality` string (coda.d.ts). Cyanic's
    /// `.dolby` and `.surround` both ask for Coda's `sky`.
    static func pluginQuality(_ quality: AudioQuality) -> String {
        switch quality {
        case .standard: return "standard"
        case .higher: return "higher"
        case .exhigh: return "exhigh"
        case .lossless: return "lossless"
        case .hires: return "hires"
        case .atmos: return "jyeffect"
        case .dolby, .surround: return "sky"
        case .master: return "jymaster"
        }
    }

    /// Plugin `Quality` string → Cyanic tier; nil for a tier name
    /// the contract does not declare.
    static func cyanicQuality(_ pluginQuality: String) -> AudioQuality? {
        switch pluginQuality.lowercased() {
        case "standard": return .standard
        case "higher": return .higher
        case "exhigh": return .exhigh
        case "lossless": return .lossless
        case "hires": return .hires
        case "jyeffect": return .atmos
        case "sky": return .surround
        case "jymaster": return .master
        default: return nil
        }
    }
}

/// On-disk home of every bridge registry:
/// `Application Support/Cyanic/PluginBridgeRegistry.json`, one
/// section per plugin source id. Bridges seed from it at init and
/// record through it on every registration; writes are debounced
/// (1s trailing) on a utility queue and atomic. A file that fails
/// to decode (older shape, corruption) loads as empty — entries
/// re-register the next time their summaries are listed, and
/// `Track` never depended on the registry.
private final class PluginBridgeRegistryStore: @unchecked Sendable {
    static let shared = PluginBridgeRegistryStore()
    /// Per-kind, per-source entry cap (oldest registrations evict).
    static let entryLimit = 5000

    struct PlaylistEntry: Codable {
        var nativeID: String
        var flags: PluginModelBridge.PlaylistFlags
    }

    struct SourceSection: Codable {
        var playlists: [String: PlaylistEntry] = [:]
        var playlistOrder: [String] = []
        var albums: [String: String] = [:]
        var albumOrder: [String] = []
        var artists: [String: String] = [:]
        var artistOrder: [String] = []
    }

    private struct RegistryFile: Codable {
        var version: Int = 1
        var sources: [String: SourceSection] = [:]
    }

    private let lock = NSLock()
    private var loaded = false
    private var file = RegistryFile()
    private var saveWork: DispatchWorkItem?
    private let saveQueue = DispatchQueue(label: "cyanics.plugin-bridge-registry", qos: .utility)

    private var fileURL: URL {
        CyanicDirectories.applicationSupport().appendingPathComponent("PluginBridgeRegistry.json")
    }

    func snapshot(sourceID: String) -> SourceSection {
        lock.lock()
        defer { lock.unlock() }
        loadIfNeededLocked()
        return file.sources[sourceID] ?? SourceSection()
    }

    func recordPlaylist(sourceID: String, intID: Int, nativeID: String,
                        flags: PluginModelBridge.PlaylistFlags) {
        lock.lock()
        loadIfNeededLocked()
        var section = file.sources[sourceID] ?? SourceSection()
        let key = String(intID)
        if section.playlists[key] == nil { section.playlistOrder.append(key) }
        section.playlists[key] = PlaylistEntry(nativeID: nativeID, flags: flags)
        if section.playlistOrder.count > Self.entryLimit {
            let evict = Array(section.playlistOrder.prefix(500))
            section.playlistOrder.removeFirst(500)
            for key in evict { section.playlists[key] = nil }
        }
        file.sources[sourceID] = section
        scheduleSaveLocked()
        lock.unlock()
    }

    func recordAlbum(sourceID: String, intID: Int, nativeID: String) {
        lock.lock()
        loadIfNeededLocked()
        var section = file.sources[sourceID] ?? SourceSection()
        let key = String(intID)
        if section.albums[key] == nil { section.albumOrder.append(key) }
        section.albums[key] = nativeID
        if section.albumOrder.count > Self.entryLimit {
            let evict = Array(section.albumOrder.prefix(500))
            section.albumOrder.removeFirst(500)
            for key in evict { section.albums[key] = nil }
        }
        file.sources[sourceID] = section
        scheduleSaveLocked()
        lock.unlock()
    }

    func recordArtist(sourceID: String, intID: Int, nativeID: String) {
        lock.lock()
        loadIfNeededLocked()
        var section = file.sources[sourceID] ?? SourceSection()
        let key = String(intID)
        if section.artists[key] == nil { section.artistOrder.append(key) }
        section.artists[key] = nativeID
        if section.artistOrder.count > Self.entryLimit {
            let evict = Array(section.artistOrder.prefix(500))
            section.artistOrder.removeFirst(500)
            for key in evict { section.artists[key] = nil }
        }
        file.sources[sourceID] = section
        scheduleSaveLocked()
        lock.unlock()
    }

    /// Writes the current registry synchronously (debounce bypass).
    func flush() {
        lock.lock()
        loadIfNeededLocked()
        let snapshot = file
        saveWork?.cancel()
        saveWork = nil
        lock.unlock()
        write(snapshot)
    }

    private func loadIfNeededLocked() {
        guard !loaded else { return }
        loaded = true
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode(RegistryFile.self, from: data) {
            file = decoded
        }
    }

    private func scheduleSaveLocked() {
        saveWork?.cancel()
        let snapshot = file
        let work = DispatchWorkItem { [weak self] in self?.write(snapshot) }
        saveWork = work
        saveQueue.asyncAfter(deadline: .now() + 1, execute: work)
    }

    private func write(_ snapshot: RegistryFile) {
        if let data = try? JSONEncoder().encode(snapshot) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}

// MARK: - ScriptPlatform

/// A platform served by a plugin: one generic adapter for every
/// plugin source. Each Cyanic capability maps to the plugin's
/// standard capability; features the plugin did not register stay
/// out of the descriptor, so the interface hides them.
@MainActor
final class ScriptPlatform: PluginPlatform {
    let runtime: PluginRuntime
    let source: PluginManifest.Source
    let manifest: PluginManifest
    private(set) var registration: PluginSourceRegistration
    private(set) var descriptor: PluginPlatformDescriptor
    let bridge: PluginModelBridge

    // Session
    private var credentials: [String: String] = [:]
    private var profile: UserProfile?
    private var nativeUserID: String = ""
    /// The plugin's own id for each cloud-drive entry, by track id.
    var cloudEntries: [Int: JSONValue] = [:]
    /// Explore shelves loaded dynamically via `explore@1.getShelves`.
    var dynamicExploreShelves: [PluginExploreShelf]?
    /// Session changes the plugin has yet to see; every call waits.
    private var sessionUpdate: Task<Void, Never>?

    var sourceID: String { source.id }
    var platformCode: String? { PluginModelBridge.platformCode(for: source.id) }
    var hasSession: Bool { !credentials.isEmpty }
    var sessionProfile: UserProfile? { profile }
    var activeUserID: String {
        if !nativeUserID.isEmpty { return nativeUserID }
        return Self.platformUserID(credentials)
    }
    var sessionCredentials: [String: String] { credentials }

    init(runtime: PluginRuntime, source: PluginManifest.Source, registration: PluginSourceRegistration) {
        self.runtime = runtime
        self.source = source
        manifest = runtime.manifest
        self.registration = registration
        bridge = PluginModelBridge(sourceID: source.id)
        descriptor = Self.makeDescriptor(
            source: source, registration: registration,
            runtime: runtime, platform: nil)
        // The descriptor's audio sources probe this platform's
        // session; rebuild once `self` exists to wire the probe.
        descriptor = Self.makeDescriptor(
            source: source, registration: registration,
            runtime: runtime, platform: self)
    }

    /// The plugin registered again (`handle.changed()`).
    func update(_ registration: PluginSourceRegistration) {
        self.registration = registration
        descriptor = Self.makeDescriptor(
            source: source, registration: registration,
            runtime: runtime, platform: self)
    }

    // MARK: - Calling the plugin

    func hasCapability(_ capability: String, _ member: String) -> Bool {
        registration.has(capability, member)
    }

    func has(_ capability: String, _ member: String) -> Bool {
        registration.has(capability, member)
    }

    func call(_ capability: String, _ member: String, _ arguments: JSONValue...,
              timeout: TimeInterval? = nil) async throws -> JSONValue {
        guard has(capability, member) else {
            throw PluginPlatformError.unsupported(capability: capability, member: member)
        }
        if let sessionUpdate { await sessionUpdate.value }
        do {
            return try await runtime.invoke(
                source: source.id, capability: capability,
                member: member, arguments, timeout: timeout)
        } catch let error as PluginError {
            throw Self.mapped(error, capability: capability, member: member)
        }
    }

    static func mapped(_ error: PluginError, capability: String, member: String) -> Error {
        // 取消静默（build-164）：插件以 cancelled 码回取消时
        // 映射为 CancellationError，消费面既有取消分支直接
        // 上抛，不回退内置、不报读取失败。
        if error.code == "cancelled" || error.code == "canceled" {
            return CancellationError()
        }
        switch error.code {
        case "unsupported":
            return PluginPlatformError.unsupported(capability: capability, member: member)
        case "not-found":
            return PluginPlatformError.notFound
        case "auth-required":
            return PluginPlatformError.authRequired
        case "membership-required":
            return PluginPlatformError.membershipRequired
        default:
            return error
        }
    }

    /// The credential set's own user id (`userid` / `userId` / `uin`).
    static func platformUserID(_ credentials: [String: String]) -> String {
        for key in ["userid", "userId", "uin", "uid"] {
            if let value = credentials[key], !value.isEmpty { return value }
        }
        return ""
    }

    static func credentials(_ value: JSONValue?) -> [String: String] {
        (value?.object ?? [:]).compactMapValues(\.string)
    }

    // MARK: - Descriptor

    private static let featureTable: [(capability: String, member: String, features: [PluginPlatformFeature])] = [
        ("search@1", "searchSongs", [.searchSongs]), ("search@1", "searchAlbums", [.searchAlbums]),
        ("search@1", "searchArtists", [.searchArtists]), ("search@1", "searchPlaylists", [.searchPlaylists]),
        ("search@1", "suggestions", [.searchSuggestions]),
        ("songs@1", "getSongs", [.songDetails]),
        ("playback.audio@1", "getAudioSource", [.playback]), ("playback.audio@1", "qualityOptions", [.audioQualities]),
        ("reports@1", "reportPlayback", [.playbackReporting]), ("reports@1", "recentPlay", [.playbackReporting]),
        ("lyrics@1", "getLyrics", [.lyrics]),
        ("auth@1", "createQr", [.login]), ("auth@1", "smsLogin", [.login]), ("auth@1", "webLogin", [.login]),
        ("auth@1", "getProfile", [.profile]),
        ("library@1", "getUserPlaylists", [.userPlaylists]), ("library@1", "getLikedSongs", [.likedSongs]),
        ("library@1", "getUserAlbums", [.collectionAlbums]), ("library@1", "getFollowedArtists", [.collectionArtists]),
        ("library@1", "getRecentSongs", [.recentPlays]),
        ("catalog@1", "getPlaylistDetail", [.playlistDetail]), ("catalog@1", "getAlbumDetail", [.albumDetail]),
        ("catalog@1", "getArtistDetail", [.artistDetail]), ("catalog@1", "getArtistAlbums", [.artistAlbums]),
        ("catalog@1", "getSimilarArtists", [.similarArtists]), ("catalog@1", "getSimilarSongs", [.personalizedSuggestions]),
        ("recommendations@1", "getDailySongs", [.dailySongs]), ("recommendations@1", "getRecommendedSongs", [.recommendedSongs]),
        ("recommendations@1", "getPersonalFm", [.personalFM]),
        ("recommendations@1", "getRecommendedCollections", [.recommendedPlaylists]),
        ("recommendations@1", "dislikeSong", [.recommendationFeedback]),
        ("recommendations@1", "getIntelligenceList", [.intelligenceList]),
        ("mutations@1", "likeSong", [.favoriteChanges]), ("mutations@1", "createPlaylist", [.playlistCreation]),
        ("mutations@1", "deletePlaylist", [.playlistDeletion]),
        ("mutations@1", "updatePlaylistTracks", [.playlistChanges]),
        ("mutations@1", "subscribePlaylist", [.playlistSubscriptions]),
        ("coda.home@1", "getHomeSongs", [.regionalSongs]),
        ("coda.charts@1", "getToplists", [.toplists]),
        ("coda.comments@1", "getComments", [.comments]), ("coda.comments@1", "postComment", [.commentChanges]),
        ("coda.browse@1", "getNewAlbums", [.newAlbums]), ("coda.browse@1", "getTopArtists", [.topArtists]),
        ("coda.browse@1", "getHighQualityPlaylists", [.highQualityPlaylists]),
        ("coda.browse@1", "getRadarPlaylists", [.radarPlaylists]),
        ("coda.cloud@1", "getCloudTracks", [.cloud]), ("coda.cloud@1", "uploadCloudFile", [.cloudChanges]),
        ("coda.stats@1", "getPlayRanking", [.playRanking]), ("coda.stats@1", "getListeningRank", [.playRanking]),
        ("coda.stats@1", "getProfileStatistics", [.profileStatistics]),
        ("explore@1", "getSectionItems", [.explore]),
    ]

    private static func makeDescriptor(
        source: PluginManifest.Source,
        registration: PluginSourceRegistration,
        runtime: PluginRuntime,
        platform: ScriptPlatform?
    ) -> PluginPlatformDescriptor {
        var features = Set<PluginPlatformFeature>()
        for entry in featureTable where registration.has(entry.capability, entry.member) {
            features.formUnion(entry.features)
        }
        // Login needs both a way in and a way to restore the session.
        if registration.has("auth@1", "webLogin") || registration.has("auth@1", "submitLoginForm") {
            features.insert(.login)
        }
        let palette = (source.mark?.palette ?? []).compactMap {
            UInt32($0.trimmingCharacters(in: CharacterSet(charactersIn: "#")), radix: 16)
        }
        let home = registration.capabilities["coda.home@1"]
        let blocks: [PluginHomeBlock] = (home?.values["blocks"]?.array ?? []).compactMap { block in
            guard let slot = block["slot"]?.string, let title = block["title"]?.string else { return nil }
            return PluginHomeBlock(
                slot: slot, title: title,
                layout: block["layout"]?.string == "songs" ? .songs : .playlists,
                requiresLogin: block["requiresLogin"]?.bool ?? false,
                isOptional: block["optional"]?.bool ?? true)
        }
        let modules: [String]
        if let names = home?.values["modules"]?.array {
            modules = names.compactMap(\.string)
        } else {
            modules = (features.contains(.personalizedSuggestions) ? ["similar"] : [])
                + blocks.map(\.slot)
                + (features.contains(.newAlbums) ? ["albums"] : [])
                + (features.contains(.topArtists) ? ["artists"] : [])
        }
        var descriptor = PluginPlatformDescriptor(
            sourceID: source.id,
            name: source.name.localized,
            shortName: (source.shortName ?? source.name).localized,
            platformCode: PluginModelBridge.platformCode(for: source.id),
            palette: palette.count >= 4 ? Array(palette.prefix(4)) : [0x8E8E93, 0xAEAEB2, 0x636366, 0xC7C7CC],
            glyph: source.mark?.glyph,
            features: features,
            homeBlocks: blocks,
            homeModules: modules)
        let recommendationValues = registration.capabilities["recommendations@1"]?.values ?? [:]
        descriptor.dailySongsTitle = recommendationValues["dailyTitle"]?.string
        descriptor.homeDailyTitle = home?.values["dailyTitle"]?.string
        descriptor.dailySongsRefreshNote = recommendationValues["dailyRefreshNote"]?.string
        let libraryValues = registration.capabilities["library@1"]?.values ?? [:]
        descriptor.playlistSectionTitle = libraryValues["playlistSectionTitle"]?.string
        descriptor.followsArtistsByName = libraryValues["followsArtistsByName"]?.bool ?? false
        if let limit = libraryValues["recentPlaysLimit"]?.int, limit > 0 {
            descriptor.recentPlaysLimit = limit
        }
        descriptor.renamesPlaylists = registration.has("mutations@1", "renamePlaylist")
        let playbackValues = registration.capabilities["playback.audio@1"]?.values ?? [:]
        descriptor.namesOwnQualityTiers = playbackValues["namesOwnTiers"]?.bool ?? false
        descriptor.audioSourceFetchesWholeFile = playbackValues["wholeFile"]?.bool ?? false
        descriptor.likedSongsAlwaysAvailable = libraryValues["likedSongsAlwaysAvailable"]?.bool ?? false
        descriptor.listsUnmatchedCloudFiles =
            registration.capabilities["coda.cloud@1"]?.values["listsUnmatchedFiles"]?.bool ?? false
        descriptor.commentsNeedLogin =
            registration.capabilities["coda.comments@1"]?.values["needsLogin"]?.bool
            ?? (source.id == "netease")
        descriptor.rankingPeriods =
            (registration.capabilities["coda.stats@1"]?.values["periods"]?.array ?? []).compactMap { period in
                guard let title = period["title"]?.string, let value = period["value"]?.int else { return nil }
                return (title, value)
            }
        descriptor.qrChannels =
            (registration.value("auth@1", "qrChannels")?.array ?? []).compactMap { item in
                guard let id = item["id"]?.string, let name = item["name"]?.string else { return nil }
                return (id, name, item["prompt"]?.string, item["singleDeviceHint"]?.string)
            }
        // Stream sources. A plugin taking other platforms' songs
        // directly serves them through its foreign source instead of
        // the platform one; a match-only registration (stage 3)
        // registers only the audio source and no platform pages.
        let sessionProbe: @Sendable () async -> Bool = { [weak platform] in
            await MainActor.run { platform?.hasSession ?? false }
        }
        if registration.has("playback.audio@1", "getAudioSource") {
            if playbackValues["foreignSongs"]?.bool == true {
                descriptor.foreignAudioSource = ScriptAudioSource(
                    runtime: runtime, sourceID: source.id,
                    mode: .foreign, sessionProbe: sessionProbe)
            } else if registration.has("search@1", "searchSongs") {
                descriptor.audioSource = ScriptAudioSource(
                    runtime: runtime, sourceID: source.id,
                    mode: .platform, sessionProbe: sessionProbe)
            }
        }
        return descriptor
    }

    // MARK: - Session

    private func pushSession(_ member: String, _ arguments: JSONValue...) {
        let previous = sessionUpdate
        let runtime = runtime
        let id = source.id
        let supported = has("auth@1", member)
        sessionUpdate = Task {
            await previous?.value
            guard supported else { return }
            _ = try? await runtime.invoke(
                source: id, capability: "auth@1", member: member, arguments)
        }
    }

    func restoreSession(_ account: PluginSavedAccount) {
        credentials = Self.credentials(of: account)
        nativeUserID = account.userID
        profile = UserProfile(
            userId: PluginModelBridge.intID(account.userID),
            nickname: account.nickname,
            avatarUrl: account.avatarURL,
            backgroundUrl: nil,
            signature: nil,
            vipType: 0,
            level: 0,
            follows: 0,
            followeds: 0,
            listenSongs: 0,
            playlistBeSubscribedCount: 0)
        pushSession("restoreSession", .from(credentials))
    }

    /// Re-pushes the held credentials into the plugin
    /// runtime (fix173): the push is queued behind the
    /// session-update chain, so a runtime that restarted
    /// (plugin re-enable, runtime crash recovery) can
    /// briefly hold no plugin-side session while the host
    /// already counts the account signed in — write calls
    /// then fail auth-required against a logged-in user.
    /// Write paths call this before acting.
    func repushSession() {
        guard hasSession else { return }
        pushSession("restoreSession", .from(credentials))
    }

    /// An account's credentials with its user id: accounts saved
    /// before plugins (NetEase cookies) never carried `userid`.
    static func credentials(of account: PluginSavedAccount) -> [String: String] {
        var credentials = account.credentials
        if platformUserID(credentials).isEmpty, !account.userID.isEmpty, !credentials.isEmpty {
            credentials["userid"] = account.userID
        }
        return credentials
    }

    /// Keeps the account identity across a same-device renewal: the
    /// loaded profile and library stay the same.
    func adoptRenewedSession(_ renewed: [String: String]) {
        guard hasSession, !renewed.isEmpty, renewed != credentials else { return }
        credentials = renewed
        pushSession("restoreSession", .from(renewed))
    }

    /// Identifies a saved session across snapshot checks. NetEase
    /// hashes `MUSIC_U` to stay compatible with pre-plugin snapshots.
    static func sessionFingerprint(sourceID: String, credentials: [String: String]) -> String? {
        guard !credentials.isEmpty else { return nil }
        if sourceID == "netease",
           let token = credentials["MUSIC_U"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !token.isEmpty {
            return SHA256.hash(data: Data(token.utf8))
                .map { String(format: "%02x", $0) }.joined()
        }
        let canonical = credentials.keys.sorted()
            .map { "\($0)=\(credentials[$0] ?? "")" }.joined(separator: "&")
        return SHA256.hash(data: Data(canonical.utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    var sessionFingerprint: String? {
        Self.sessionFingerprint(sourceID: source.id, credentials: credentials)
    }

    func clearSession() {
        credentials = [:]
        nativeUserID = ""
        profile = nil
        pushSession("logout")
    }

    /// fix267: current session credentials for host
    /// write-back after a renewal this platform
    /// performed outside the bridge maintenance loop
    /// (which persists through its own callback).
    var sessionCredentialsSnapshot: [String: String] { credentials }

    func prepareSession() async {
        // fix267 proactive renewal: do not wait for the
        // server to answer an expired code. When the
        // credential's own expiry fields say renewal is
        // near (or are missing and the last successful
        // renewal is stale), force one now. prepareSession
        // runs on cold-start restore, scene-active
        // coordinator passes and every freshCookie read
        // (including each QQ report probe), so this is
        // the single choke point; the staleness check
        // itself is local and cheap.
        let outcome = await proactivelyRenewSessionIfStale()
        if outcome == .notDue {
            _ = await renewSessionIfNeeded()
        }
    }

    /// fix267: classified renewal outcome. Only
    /// `authDead` may surface a re-login prompt;
    /// transient failures back off and retry, and
    /// `unchanged` (plugin answered but handed back
    /// the same credentials) is ambiguous on its own —
    /// after a server expired-code it means the
    /// refresh credential is dead, proactively it can
    /// just mean the plugin saw nothing to renew.
    enum SessionRenewalOutcome: Equatable {
        case renewed
        case notDue
        case unsupported
        case unchanged
        case transientFailure(String)
        case authDead(String)
    }

    private var lastRenewedDefaultsKey: String {
        "plugin.session.lastRenewed.\(source.id)"
    }

    private var lastRenewalAttemptDefaultsKey: String {
        "plugin.session.lastRenewalAttempt.\(source.id)"
    }

    private func recordRenewalSuccess() {
        UserDefaults.standard.set(
            Date().timeIntervalSince1970, forKey: lastRenewedDefaultsKey)
    }

    /// Credential expiry from its own fields when the
    /// plugin carries them (`musickeyCreateTime` +
    /// `keyExpiresIn`, seconds; a millisecond create
    /// time is normalised). Nil when absent/unparsable
    /// — the caller falls back to the locally recorded
    /// last-successful-renewal time.
    private var credentialExpiryDate: Date? {
        guard let createdRaw = credentials["musickeyCreateTime"]
                ?? credentials["psrf_musickey_createtime"],
              let created = Double(createdRaw), created > 0,
              let expiresRaw = credentials["keyExpiresIn"],
              let expires = Double(expiresRaw), expires > 0
        else { return nil }
        let createdSeconds = created > 10_000_000_000 ? created / 1000 : created
        return Date(timeIntervalSince1970: createdSeconds + expires)
    }

    /// fix267 proactive forced renewal. Due when the
    /// credential expires within 6 hours (the plugin's
    /// own lead window), or expiry fields are missing
    /// and the last successful renewal is over 12 hours
    /// old / never recorded. A failed attempt backs
    /// off for an hour so a dead network does not turn
    /// every cookie read into a renewal storm; the
    /// expired-code path (`forceRenewSession`) ignores
    /// the backoff.
    @discardableResult
    func proactivelyRenewSessionIfStale() async -> SessionRenewalOutcome {
        guard hasSession, has("auth@1", "refreshSession") else {
            return .unsupported
        }
        let now = Date()
        let due: Bool
        if let expiry = credentialExpiryDate {
            due = expiry.timeIntervalSince(now) < 6 * 3600
        } else {
            let last = UserDefaults.standard.double(
                forKey: lastRenewedDefaultsKey)
            due = last == 0
                || now.timeIntervalSince1970 - last >= 12 * 3600
        }
        guard due else { return .notDue }
        let lastAttempt = UserDefaults.standard.double(
            forKey: lastRenewalAttemptDefaultsKey)
        if lastAttempt > 0,
           now.timeIntervalSince1970 - lastAttempt < 3600 {
            return .notDue
        }
        return await forceRenewSessionOutcome()
    }

    private static func classifyRenewalError(
        _ error: Error
    ) -> SessionRenewalOutcome {
        if let platformError = error as? PluginPlatformError,
           platformError == .authRequired {
            return .authDead("插件要求重新登录")
        }
        if let pluginError = error as? PluginError {
            let code = pluginError.code.lowercased()
            let deadCodes = ["auth-required", "expired",
                             "invalid-token", "unauthorized",
                             "token-expired", "session-expired"]
            if deadCodes.contains(code) {
                return .authDead(pluginError.message)
            }
            return .transientFailure(
                "\(pluginError.code)：\(pluginError.message)")
        }
        return .transientFailure(error.localizedDescription)
    }

    /// Forced renewal (fix266): the server can expire a
    /// session before the plugin's own expiry clock says
    /// it is due (2026-12-24 21:01 QQ: every host call
    /// answered code=1000 while `refreshSession` kept
    /// returning the same credentials, because the
    /// plugin only renews inside its renewal-lead
    /// window — and never when the stored credentials
    /// lack `musickeyCreateTime` / `keyExpiresIn`).
    /// `auth@1.refreshSession` has no force flag, so the
    /// snapshot handed to it carries backdated expiry
    /// fields, which makes the plugin's own due-check
    /// fire its real renewal (`renewCredential`) now.
    /// The renewed credentials replace the snapshot
    /// wholesale, fake fields included; when renewal
    /// fails the plugin keeps the backdated fields, so
    /// the next check retries instead of waiting out a
    /// clock the server no longer honours. Returns
    /// whether fresh credentials landed. A plugin
    /// without `refreshSession` returns false — the
    /// caller names that gap, never substitutes.
    @discardableResult
    func forceRenewSession() async -> Bool {
        await forceRenewSessionOutcome() == .renewed
    }

    /// fix267 classified forced renewal (see
    /// `forceRenewSession` for why the snapshot is
    /// backdated). Records attempt/success times for
    /// the proactive staleness check.
    @discardableResult
    func forceRenewSessionOutcome() async -> SessionRenewalOutcome {
        guard hasSession, has("auth@1", "refreshSession") else {
            return .unsupported
        }
        UserDefaults.standard.set(
            Date().timeIntervalSince1970,
            forKey: lastRenewalAttemptDefaultsKey)
        var snapshot = credentials
        let now = Int(Date().timeIntervalSince1970)
        snapshot["musickeyCreateTime"] = String(now - 3600)
        snapshot["keyExpiresIn"] = "3600"
        let value: JSONValue
        do {
            value = try await call(
                "auth@1", "refreshSession", .from(snapshot))
        } catch {
            return Self.classifyRenewalError(error)
        }
        let renewed = Self.credentials(value["credentials"])
        guard !renewed.isEmpty, renewed != credentials else {
            return .unchanged
        }
        credentials = renewed
        pushSession("restoreSession", .from(renewed))
        recordRenewalSuccess()
        return .renewed
    }

    func maintainSession(
        onRenewed: @escaping @MainActor ([String: String]) -> Void
    ) -> Task<Void, Never>? {
        guard has("auth@1", "refreshSession") else { return nil }
        return Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.hasSession else { return }
                // fix267: the loop also runs the proactive
                // staleness check, so a long background
                // playback session renews before the
                // server expires it, not after.
                let proactive = await self.proactivelyRenewSessionIfStale()
                if proactive == .renewed { onRenewed(self.credentials) }
                let result = await self.renewSessionIfNeeded()
                if result.renewed { onRenewed(self.credentials) }
                guard let delay = result.nextCheckSeconds, delay > 0 else { return }
                // fix223 B5: background floor 300 s
                // (foreground unchanged at 60 s). A
                // plugin returning the 60 s minimum
                // no longer wakes the renewal loop
                // 60×/hour per plugin during
                // background playback; session expiry
                // horizons are hour-scale, so 300 s
                // granularity cannot drop a login.
                #if os(iOS)
                let renewalFloor: Double = JSAppActivityMonitor.shared.isInBackground ? 300 : 60
                #else
                let renewalFloor: Double = 60
                #endif
                try? await Task.sleep(for: .seconds(min(max(delay, renewalFloor), 3600)))
            }
        }
    }

    @discardableResult
    private func renewSessionIfNeeded() async -> (renewed: Bool, nextCheckSeconds: Double?) {
        guard hasSession, has("auth@1", "refreshSession") else { return (false, nil) }
        let snapshot = credentials
        guard let value = try? await call("auth@1", "refreshSession", .from(snapshot)) else {
            return (false, 300)
        }
        guard credentials == snapshot else { return (false, nil) }
        let nextDelay = value["nextCheckSeconds"]?.double
        let renewed = Self.credentials(value["credentials"])
        guard !renewed.isEmpty, renewed != snapshot else { return (false, nextDelay) }
        credentials = renewed
        pushSession("restoreSession", .from(renewed))
        recordRenewalSuccess()
        return (true, nextDelay)
    }

    func refreshSessionProfile() async -> Bool {
        guard hasSession,
              let value = try? await call("auth@1", "getProfile", .from(credentials)),
              let next = bridge.userProfile(value) else { return false }
        let changed = next != profile
        profile = next
        if let userID = value["userId"]?.string { nativeUserID = userID }
        return changed
    }

    func revokeSession(_ credentials: [String: String]) async throws {
        if has("auth@1", "revoke") {
            _ = try await call("auth@1", "revoke", .from(credentials))
        }
    }

    func identify(credentials: [String: String], nickname: String) async throws -> PluginSavedAccount {
        // The plugin checks the credentials here; a rejection stands.
        if has("auth@1", "getProfile") {
            let value = try await call("auth@1", "getProfile", .from(credentials))
            if let userID = value["userId"]?.string, !userID.isEmpty {
                let resolvedNickname = value["nickname"]?.string ?? ""
                return PluginSavedAccount(
                    sourceID: source.id,
                    userID: userID,
                    nickname: resolvedNickname.isEmpty ? nickname : resolvedNickname,
                    avatarURL: value["avatarUrl"]?.string,
                    credentials: credentials)
            }
        }
        let id = Self.platformUserID(credentials)
        guard !id.isEmpty else { throw PluginPlatformError.authRequired }
        return PluginSavedAccount(
            sourceID: source.id,
            userID: id,
            nickname: credentials["nickname"] ?? nickname,
            avatarURL: credentials["avatar"],
            credentials: credentials)
    }

    func acceptsImported(_ account: PluginSavedAccount) -> Bool {
        !account.credentials.isEmpty && !account.userID.isEmpty
            && Self.platformUserID(Self.credentials(of: account)) == account.userID
    }

    func validity(of account: PluginSavedAccount) async throws -> PluginAccountValidity {
        guard has("auth@1", "validate") else { return .unknown }
        let value = try await call("auth@1", "validate", .from(Self.credentials(of: account)))
        return switch value.string ?? value["status"]?.string {
        case "valid": .valid
        case "invalid": .invalid
        default: .unknown
        }
    }

    func membership(of account: PluginSavedAccount) async throws -> PluginMembershipInfo {
        guard has("auth@1", "getMembership") else {
            return PluginMembershipInfo(name: "", isMember: nil, profile: nil)
        }
        let value = try await call("auth@1", "getMembership", .from(Self.credentials(of: account)))
        return PluginMembershipInfo(
            name: value.string ?? value["name"]?.string ?? "",
            isMember: value["isMember"]?.bool,
            profile: value["profile"].flatMap { bridge.userProfile($0) })
    }

    // MARK: - Sign-in flows

    /// Sending a text and signing in may stop at a check of the
    /// platform's own, which the user takes their time over.
    private static let formTimeout: TimeInterval = 10 * 60

    var signInMethods: (qr: Bool, sms: Bool, web: Bool) {
        (has("auth@1", "createQr"),
         has("auth@1", "sendSmsCode") && has("auth@1", "smsLogin"),
         has("auth@1", "webLogin"))
    }

    func createQRCode(channelID: String?) async throws -> PluginQRCode {
        let value: JSONValue
        if let channelID {
            value = try await call("auth@1", "createQr", .string(channelID))
        } else {
            value = try await call("auth@1", "createQr")
        }
        guard let key = value["key"]?.string, !key.isEmpty else {
            throw PluginPlatformError.malformed("createQr returned no key")
        }
        let imageData = value["imageBase64"]?.string.flatMap { Data(base64Encoded: $0) }
        return PluginQRCode(
            key: key,
            url: value["url"]?.string,
            imageData: imageData,
            prompt: value["prompt"]?.string)
    }

    func checkLogin(key: String) async throws -> PluginLoginState {
        let value = try await call("auth@1", "checkLogin", .string(key))
        switch value["status"]?.string {
        case "scanned":
            return .scanned
        case "expired":
            return .expired
        case "error":
            return .error(value["message"]?.string ?? "登录失败")
        case "confirmed":
            return .confirmed(try Self.loginResult(value, fallbackName: descriptor.name))
        default:
            return .waiting
        }
    }

    func cancelQRCode(key: String) async {
        guard has("auth@1", "cancelQr") else { return }
        _ = try? await call("auth@1", "cancelQr", .string(key))
    }

    func sendSMSCode(phone: String) async throws -> Int {
        let value = try await call(
            "auth@1", "sendSmsCode",
            .object(["phone": .string(phone), "countryCode": .string("86")]),
            timeout: Self.formTimeout)
        return Int(value["resendSeconds"]?.double ?? 60)
    }

    func smsLogin(phone: String, code: String) async throws -> PluginLoginResult {
        let value = try await call(
            "auth@1", "smsLogin",
            .object([
                "phone": .string(phone),
                "countryCode": .string("86"),
                "code": .string(code),
            ]),
            timeout: Self.formTimeout)
        return try Self.loginResult(value, fallbackName: descriptor.name)
    }

    func webLogin() async throws -> PluginLoginResult {
        let value = try await call("auth@1", "webLogin", timeout: Self.formTimeout)
        return try Self.loginResult(value, fallbackName: descriptor.name)
    }

    func cancelLogin() async {
        guard has("auth@1", "cancelLogin") else { return }
        _ = try? await call("auth@1", "cancelLogin")
    }

    private static func loginResult(_ value: JSONValue, fallbackName: String) throws -> PluginLoginResult {
        let credentials = credentials(value["credentials"])
        guard !credentials.isEmpty else {
            throw PluginPlatformError.malformed("平台没有返回登录凭证")
        }
        return PluginLoginResult(
            credentials: credentials,
            nickname: value["nickname"]?.string ?? credentials["nickname"] ?? fallbackName)
    }
}

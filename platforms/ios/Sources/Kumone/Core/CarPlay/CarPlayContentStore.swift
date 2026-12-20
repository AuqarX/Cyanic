// CarPlayContentStore.swift — CarPlay data loading layer.
// Pure data logic with no CarPlay framework dependencies, so it can be unit tested standalone.

#if os(iOS)
import Foundation

/// Backs the CarPlay templates with playlist / toplist / track data.
/// 数据全部经 LXCatalogService 网易云入口（阶段4 插件单路）：
/// 网易云插件供给全部分区；插件未启用/停用时入口抛
/// `platformUnavailable`，各 fetcher 以 `try?` 落空数组，
/// 分区呈空态（Connector 侧以 emptyViewTitleVariants 明示
/// 「网易云插件未启用」），不回退任何内置供给。
/// Each fetcher has a built-in ~5-minute TTL so we don't pound the API on every tab switch.
@MainActor
final class CarPlayContentStore {

    // MARK: - Cached data

    private(set) var recommendPlaylists: [PlaylistSummary] = []
    private(set) var highQualityPlaylists: [PlaylistSummary] = []
    private(set) var hotPlaylists: [PlaylistSummary] = []
    private(set) var officialPlaylists: [PlaylistSummary] = []
    private(set) var chinesePlaylists: [PlaylistSummary] = []
    private(set) var toplists: [ToplistItem] = []
    private(set) var dailyTracks: [Track] = []
    private(set) var recentsTracks: [Track] = []
    private(set) var cloudTracks: [Track] = []
    private(set) var radarPlaylists: [CarPlayRadarPlaylist] = []
    private(set) var newAlbums: [AlbumSummary] = []
    private(set) var topArtists: [ArtistSummary] = []

    // MARK: - TTL management

    /// Cache lifetime in seconds.
    private let ttl: TimeInterval

    private var recommendFetchedAt: Date = .distantPast
    private var curatedFetchedAt: Date = .distantPast
    private var officialFetchedAt: Date = .distantPast
    private var chineseFetchedAt: Date = .distantPast
    private var toplistsFetchedAt: Date = .distantPast
    private var dailyFetchedAt: Date = .distantPast
    private var recentsFetchedAt: Date = .distantPast
    private var cloudFetchedAt: Date = .distantPast
    private var radarFetchedAt: Date = .distantPast
    private var albumsFetchedAt: Date = .distantPast
    private var artistsFetchedAt: Date = .distantPast

    /// Custom TTL constructor (defaults to 5 minutes; tests can pass a shorter value).
    init(ttl: TimeInterval = 300) {
        self.ttl = ttl
    }

    // MARK: - Recommend

    /// Loads the Recommend tab's playlists. Login-aware behavior mirrors
    /// `HomeViewModel.fetchRecommendPlaylists` exactly so the two stay in sync.
    func fetchRecommendPlaylists(loggedIn: Bool, force: Bool = false) async {
        // TTL check
        if !force, Date().timeIntervalSince(recommendFetchedAt) < ttl, !recommendPlaylists.isEmpty { return }

        if loggedIn {
            async let recommend = try? LXCatalogService.recommendResourcePlaylists()
            async let personalized = try? LXCatalogService.personalizedPlaylists(limit: 30)
            let head = await recommend ?? []
            let tail = await personalized ?? []
            var seen = Set<Int>()
            recommendPlaylists = (head + tail).filter { seen.insert($0.id).inserted }
        } else {
            recommendPlaylists = (try? await LXCatalogService.personalizedPlaylists(limit: 30)) ?? []
        }
        recommendFetchedAt = Date()
    }

    // MARK: - Curated

    /// Loads the Curated tab's two main buckets: high-quality and hot playlists.
    func fetchCuratedPlaylists(force: Bool = false) async {
        if !force, Date().timeIntervalSince(curatedFetchedAt) < ttl,
           !highQualityPlaylists.isEmpty, !hotPlaylists.isEmpty { return }

        async let hq = (try? await LXCatalogService.highQualityPlaylists(limit: 50))?.playlists ?? []
        async let hot = (try? await LXCatalogService.topPlaylists(category: "全部", limit: 50))?.playlists ?? []
        highQualityPlaylists = await hq
        hotPlaylists = await hot
        curatedFetchedAt = Date()
    }

    // MARK: - Curated sub-categories (mirror App ExploreView's chips)

    /// Official playlists — backs the "Official" chip in the App's Curated tab.
    func fetchOfficialPlaylists(force: Bool = false) async {
        if !force, Date().timeIntervalSince(officialFetchedAt) < ttl, !officialPlaylists.isEmpty { return }
        officialPlaylists = (try? await LXCatalogService.topPlaylists(category: "官方", limit: 30))?.playlists ?? []
        officialFetchedAt = Date()
    }

    /// Chinese playlists — backs the "Chinese" chip in the App's Curated tab.
    func fetchChinesePlaylists(force: Bool = false) async {
        if !force, Date().timeIntervalSince(chineseFetchedAt) < ttl, !chinesePlaylists.isEmpty { return }
        chinesePlaylists = (try? await LXCatalogService.topPlaylists(category: "华语", limit: 30))?.playlists ?? []
        chineseFetchedAt = Date()
    }

    // MARK: - Toplists

    /// Loads the toplist (chart) list.
    func fetchToplists(force: Bool = false) async {
        if !force, Date().timeIntervalSince(toplistsFetchedAt) < ttl, !toplists.isEmpty { return }

        toplists = (try? await LXCatalogService.toplists()) ?? []
        toplistsFetchedAt = Date()
    }

    // MARK: - Daily recommend

    /// Loads the daily-recommend tracks. Login-only — logged-out callers get an
    /// empty array right away so we don't waste a request on a guaranteed 401.
    func fetchDailyTracks(loggedIn: Bool, force: Bool = false) async {
        guard loggedIn else { dailyTracks = []; return }
        if !force, Date().timeIntervalSince(dailyFetchedAt) < ttl, !dailyTracks.isEmpty { return }
        dailyTracks = (try? await LXCatalogService.dailySongs()) ?? []
        dailyFetchedAt = Date()
    }

    // MARK: - Recently played

    /// Loads the all-time recently-played tracks. We unwrap `.song` on each
    /// `PlayRecordItem` so callers get a plain `[Track]`.
    func fetchRecentsTracks(loggedIn: Bool, force: Bool = false) async {
        guard loggedIn, let uid = AccountStore.shared.profile?.userId else {
            recentsTracks = []
            return
        }
        if !force, Date().timeIntervalSince(recentsFetchedAt) < ttl, !recentsTracks.isEmpty { return }
        recentsTracks = (try? await LXCatalogService.playRecords(userID: uid, week: true))?.map(\.song) ?? []
        recentsFetchedAt = Date()
    }

    // MARK: - Cloud disk

    /// Loads cloud-disk tracks, capped at 300 to match the upper bound that
    /// `trackListTemplate` renders anyway (no point pulling more).
    func fetchCloudTracks(loggedIn: Bool, force: Bool = false) async {
        guard loggedIn else { cloudTracks = []; return }
        if !force, Date().timeIntervalSince(cloudFetchedAt) < ttl, !cloudTracks.isEmpty { return }
        // 云盘经漏斗 cloudSongs(limit:offset:)（插件
        // cloudTracks 映射 CloudResponse；无插件/缺能力时
        // 入口抛错，此处落空态）。
        cloudTracks = (try? await LXCatalogService.cloudSongs(limit: 300, offset: 0))?
            .data?.compactMap(\.simpleSong) ?? []
        cloudFetchedAt = Date()
    }

    // MARK: - Radar playlists

    /// Loads the four fixed-ID personalized radar playlists (login-only).
    /// NetEase names the radar playlists in the form "<seed-track intro>|Personal Radar", so we split on `|`
    /// to peel off the "Personal Radar" subtitle and keep the rest as the title.
    func fetchRadarPlaylists(loggedIn: Bool, force: Bool = false) async {
        guard loggedIn else { radarPlaylists = []; return }
        if !force, Date().timeIntervalSince(radarFetchedAt) < ttl, !radarPlaylists.isEmpty { return }
        // 雷达经入口（插件 radarPlaylists()，入口内归一为
        // PluginRadarPlaylist；无插件时入口抛错落空态）。
        let radars = (try? await LXCatalogService.radarPlaylists(fallbackIDs: CarPlayRadarPlaylist.ids)) ?? []
        radarPlaylists = radars.map { radar in
            let parts = radar.summary.name.components(separatedBy: "|")
            let title = parts.count > 1 ? parts.last! : radar.summary.name
            let subtitle = radar.subtitle
                ?? (parts.count > 1 ? parts.dropLast().joined(separator: "|") : nil)
            return CarPlayRadarPlaylist(id: radar.id, title: title, subtitle: subtitle,
                                        coverURL: radar.summary.coverURL)
        }
        radarFetchedAt = Date()
    }

    // MARK: - New albums

    /// Loads the latest albums (first 20).
    func fetchNewAlbums(force: Bool = false) async {
        if !force, Date().timeIntervalSince(albumsFetchedAt) < ttl, !newAlbums.isEmpty { return }
        newAlbums = (try? await LXCatalogService.newAlbums(limit: 20)) ?? []
        albumsFetchedAt = Date()
    }

    // MARK: - Top artists

    /// Loads the trending artists and picks 6 at random. We shuffle so the
    /// lineup changes between sessions, matching the App's HomeView which does
    /// the same — otherwise the same faces show up every time the user opens CarPlay.
    func fetchTopArtists(force: Bool = false) async {
        if !force, Date().timeIntervalSince(artistsFetchedAt) < ttl, !topArtists.isEmpty { return }
        let artists = (try? await LXCatalogService.topArtists()) ?? []
        topArtists = Array(artists.shuffled().prefix(6))
        artistsFetchedAt = Date()
    }

    // MARK: - Playlist detail

    /// Fetches the full track list for a playlist (with pagination baked into
    /// `PlayerService.resolve`, so we just hand off to it).
    func fetchPlaylistTracks(id: Int, name: String) async -> [Track] {
        guard let resolved = try? await PlayerService.shared.resolve(
            .playlist(id: id, name: name)
        ) else { return [] }
        return resolved.tracks
    }
}
#endif

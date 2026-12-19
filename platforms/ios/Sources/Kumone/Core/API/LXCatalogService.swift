import Foundation
import CommonCrypto
import CoreFoundation

/// LX Music's catalogue side. Search, songlists and hot words come from the
/// selected catalogue platform; an imported User API script is kept for
/// playback, lyrics and artwork resolution.
enum LXCatalogPlatform: String, CaseIterable, Identifiable, Sendable {
    case aggregate
    case tx
    case wy
    /// Search-only aggregate sources: Kugou and Kuwo join
    /// search + playback resolution only. They are not
    /// account platforms: no login, no library sync, and
    /// they never appear in the catalogue platform
    /// switchers (home / explore / library / profile).
    /// (Apple Music / Deezer / YouTube Music sources were
    /// removed in build132 after device testing.)
    case kg
    case kw

    /// Full catalogue platforms with account surfaces. The
    /// search-only sources stay out so home, explore, library
    /// and profile platform switching keeps its wy/tx scope.
    static var catalogueCases: [LXCatalogPlatform] {
        [.tx, .wy]
    }

    /// Search-page sources in display order: aggregate first
    /// (the default), then the full platforms, then the
    /// search-only sources.
    static var searchCases: [LXCatalogPlatform] {
        [.aggregate, .wy, .tx, .kg, .kw]
    }

    /// Sources the aggregate search fans out to.
    static var aggregateLegs: [LXCatalogPlatform] {
        [.wy, .tx, .kg, .kw]
    }

    /// True for the search-only sources (no account surface).
    var isSearchOnly: Bool {
        switch self {
        case .kg, .kw: return true
        case .aggregate, .tx, .wy: return false
        }
    }

    /// True when this source can stream full tracks itself
    /// (official account chain, anonymous direct link or LX
    /// script resolution). Aggregate ranking prefers
    /// playable sources for the same recording.
    var isPlayableSource: Bool {
        switch self {
        case .wy, .tx, .kg, .kw: return true
        case .aggregate: return false
        }
    }

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .aggregate: return "聚合"
        case .tx: return "QQ 音乐"
        case .wy: return "网易云音乐"
        case .kg: return "酷狗音乐"
        case .kw: return "酷我音乐"
        }
    }
    var sourceID: String? {
        switch self {
        case .aggregate: return nil
        case .tx: return "tx"
        case .wy: return "wy"
        case .kg: return "kg"
        case .kw: return "kw"
        }
    }

    /// User-provided LX sources may expose additional platforms that are not
    /// part of the built-in catalogue adapters. Keep those names readable in
    /// playback, comments, and source-health messages.
    static func displayName(for rawValue: String?) -> String {
        let value = rawValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        switch value {
        case "wy", "163", "netease", "neteasecloudmusic", "netease-cloud-music", "cloudmusic":
            return "网易云"
        case "tx", "qq", "qqmusic", "qq-music": return "QQ 音乐"
        case "kg", "kugou": return "酷狗"
        case "kw", "kuwo": return "酷我"
        // Legacy names (build132): stored tracks from the
        // removed am/dz/ytm sources keep a readable label.
        case "am", "apple", "applemusic", "apple-music": return "Apple Music"
        case "dz", "deezer": return "Deezer"
        case "ytm", "youtube", "youtube-music", "youtubemusic": return "YouTube Music"
        case "": return "未知"
        default: return rawValue ?? "未知"
        }
    }
}

enum LXCatalogError: LocalizedError {
    case invalidResponse
    case unsupported
    case unavailable
    /// Every platform failed and at least one of them (NetEase) was
    /// rate-limited. Kept distinct from `unavailable` so the search
    /// UI's 405 backoff engages for aggregate searches too.
    case rateLimited

    var errorDescription: String? {
        switch self {
        case .invalidResponse: return "平台返回了无法识别的结果"
        case .unsupported: return "当前平台暂不支持此功能"
        case .unavailable: return "搜索服务暂时不可用"
        case .rateLimited: return "操作频繁，请稍候再试 (接口错误 405)"
        }
    }

    var isRateLimited: Bool { self == .rateLimited }
}

enum LXCatalogService {
    private static let browserUserAgent =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
        + "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 30
        return URLSession(configuration: configuration)
    }()

    // MARK: - Plugin platform routing (stage 3 batch C)

    /// LX catalogue platform → plugin provider. Only the two
    /// account platforms can be plugin-served; kg/kw stay on
    /// their built-in search-only clients.
    private static func pluginProvider(for platform: LXCatalogPlatform) -> MusicProvider? {
        switch platform {
        case .wy: return .netease
        case .tx: return .qq
        case .kg, .kw, .aggregate: return nil
        }
    }

    /// The enabled plugin platform for a catalogue platform,
    /// looked up fresh on every call (stage 3 switching
    /// semantics: never cache the platform instance, so an
    /// enable/disable/crash takes effect on the next call).
    /// Nil means the built-in implementation serves.
    private static func pluginPlatform(for platform: LXCatalogPlatform) async -> ScriptPlatform? {
        guard let provider = pluginProvider(for: platform) else { return nil }
        return await MainActor.run { PluginManager.shared.platform(for: provider) }
    }

    /// 插件榜单列表的短时缓存（fix165 性能 A1-4）：核心区
    /// 榜单分区与 hotSongs 并发问同一张列表时合并为一次
    /// invoke，60 秒内复用；按插件实例标识区分，插件
    /// 启停/更换后不串旧实例的结果。读写只在 MainActor。
    private struct PluginToplistsCacheEntry {
        let pluginID: ObjectIdentifier
        let token: UUID
        let at: Date
        let task: Task<[PlaylistSummary], Error>
    }

    @MainActor private static var pluginToplistsCache: PluginToplistsCacheEntry?

    /// 插件榜单列表（in-flight 合并 + 60s TTL）。
    /// `bypassCache` 时强制新拉并刷新缓存；失败清缓存，
    /// 下一轮重试不吃失败结果。
    private static func pluginToplists(_ plugin: ScriptPlatform,
                                       bypassCache: Bool = false) async throws -> [PlaylistSummary] {
        let entry: PluginToplistsCacheEntry = await MainActor.run {
            if !bypassCache, let cached = pluginToplistsCache,
               cached.pluginID == ObjectIdentifier(plugin),
               Date().timeIntervalSince(cached.at) < 60 {
                return cached
            }
            let fresh = PluginToplistsCacheEntry(
                pluginID: ObjectIdentifier(plugin),
                token: UUID(),
                at: Date(),
                task: Task { try await plugin.toplists() })
            pluginToplistsCache = fresh
            return fresh
        }
        do {
            return try await entry.task.value
        } catch is CancellationError {
            // 插件自报 cancelled 也清缓存：否则 60s 内
            // 后续调用吃同一失败 task（fix165 复核建议 3）。
            await MainActor.run {
                if pluginToplistsCache?.token == entry.token {
                    pluginToplistsCache = nil
                }
            }
            throw CancellationError()
        } catch {
            await MainActor.run {
                if pluginToplistsCache?.token == entry.token {
                    pluginToplistsCache = nil
                }
            }
            throw error
        }
    }

    /// Read-path fallback journal: a plugin call threw, the
    /// same call retries on the built-in implementation once.
    /// One line per fallback, under the 插件 category.
    private static func logPluginFallback(platform: LXCatalogPlatform, surface: String, error: Error) {
        // 取消静默（build-164）：取消不是读取失败，不记回退日志。
        if error is CancellationError { return }
        if let pluginError = error as? PluginError,
           pluginError.code == "cancelled" || pluginError.code == "canceled" { return }
        let detail = "platform=\(platform.rawValue) surface=\(surface) error=\(String(describing: error))"
        // An unregistered capability is not a read failure:
        // the built-in path serves by design (info line only).
        let unsupported: Bool = {
            if let platformError = error as? PluginPlatformError,
               case .unsupported = platformError { return true }
            return false
        }()
        Task { @MainActor in
            DiagnosticLogStore.shared.append(
                level: unsupported ? .info : .warning, category: "插件",
                message: unsupported ? "目录·插件未声明该能力，已用内置供数" : "目录·插件回退内置",
                detail: detail, runCategory: .network)
        }
    }

    /// Plugin tracks enriched to the built-in metadata shape:
    /// the bridge stamps `songmid`/`albumId`/`plugin_data`;
    /// QQ consumers (dynamic cover, artist resolution, album
    /// matching) also read `albumMid`/`singerMid`/`coverURL`,
    /// which the built-in QQ adapter writes. Fill the aliases
    /// so plugin rows behave identically downstream.
    private static func pluginTracks(_ tracks: [Track], platform: LXCatalogPlatform) -> [Track] {
        tracks.map { track in
            var copy = track
            var metadata = copy.sourceMetadata
            if metadata["source"] == nil, let code = platform.sourceID {
                metadata["source"] = code
            }
            if platform == .tx {
                if metadata["albumMid"] == nil, let albumID = metadata["albumId"], !albumID.isEmpty {
                    metadata["albumMid"] = albumID
                }
                if metadata["singerMid"] == nil,
                   let singerMid = copy.artists.compactMap(\.providerID).first(where: { !$0.isEmpty }) {
                    metadata["singerMid"] = singerMid
                }
                if metadata["coverURL"] == nil, let cover = copy.album.picUrl {
                    metadata["coverURL"] = cover
                }
            }
            copy.sourceMetadata = metadata
            if copy.source == nil { copy.source = platform.sourceID }
            return copy
        }
    }

    /// The platform's model bridge, fetched on the main
    /// actor once per call. The bridge itself is lock-guarded
    /// and safe to use synchronously afterwards; reaching it
    /// through the @MainActor platform from a nonisolated
    /// context is what needs the hop.
    private static func pluginBridge(_ plugin: ScriptPlatform) async -> PluginModelBridge {
        await MainActor.run { plugin.bridge }
    }

    /// Plugin `PlaylistSummary` → LX summary. The LX id is the
    /// platform-native id recovered through the bridge
    /// registry, so detail routing and the built-in fallback
    /// both keep working with the same string.
    private static func lxPlaylistSummary(_ summary: PlaylistSummary, bridge: PluginModelBridge,
                                          platform: LXCatalogPlatform) -> LXPlaylistSummary {
        LXPlaylistSummary(
            id: bridge.playlistNativeID(summary.id),
            name: summary.name, coverURL: summary.coverURL,
            playCount: summary.playCount, trackCount: summary.trackCount,
            description: bridge.flags(forPlaylist: summary.id).description ?? summary.copywriter,
            author: summary.creator?.nickname, source: platform,
            sortTime: summary.updateTime)
    }

    private static func lxArtistSummary(_ summary: ArtistSummary, bridge: PluginModelBridge,
                                        platform: LXCatalogPlatform) -> LXArtistSummary {
        LXArtistSummary(
            id: bridge.artistNativeID(summary.id),
            name: summary.name, avatarURL: summary.picUrl, source: platform)
    }

    private static func lxArtistAlbum(_ summary: AlbumSummary, bridge: PluginModelBridge,
                                      platform: LXCatalogPlatform) -> LXArtistAlbum {
        LXArtistAlbum(
            id: bridge.albumNativeID(summary.id),
            name: summary.name, coverURL: summary.picUrl,
            songCount: summary.size > 0 ? summary.size : nil,
            artistName: summary.artistName, source: platform,
            typeText: summary.subType)
    }

    /// LX string id → the `Int` id plugin catalog calls take.
    /// NetEase ids and QQ dissids are numeric and pass
    /// through; textual QQ ids (album/singer mids) register
    /// with the bridge so the plugin call can recover the
    /// native id (batch A bridge API, see BATCH-REPORT).
    private static func pluginPlaylistIntID(_ id: String, bridge: PluginModelBridge) -> Int {
        if let numeric = Int(id), numeric > 0 { return numeric }
        return bridge.playlistIntID(forNativeID: id)
    }

    private static func pluginAlbumIntID(_ id: String, bridge: PluginModelBridge) -> Int {
        if let numeric = Int(id), numeric > 0 { return numeric }
        return bridge.albumIntID(forNativeID: id)
    }

    private static func pluginArtistIntID(_ id: String, bridge: PluginModelBridge) -> Int {
        if let numeric = Int(id), numeric > 0 { return numeric }
        return bridge.artistIntID(forNativeID: id)
    }

    static func search(_ keyword: String, platform: LXCatalogPlatform,
                       page: Int = 1, limit: Int = 30) async throws -> [Track] {
        try await searchWithTotal(keyword, platform: platform, page: page, limit: limit).tracks
    }

    /// 单曲搜索 + 官方总量（build127 搜索数量行）：
    /// total 取各平台官方字段（网易云 songCount、QQ meta.sum），
    /// 取不到为 nil，上层显示已加载数不编总数。
    static func searchWithTotal(_ keyword: String, platform: LXCatalogPlatform,
                                page: Int = 1, limit: Int = 30)
        async throws -> (tracks: [Track], total: Int?, hasMore: Bool) {
        let keyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return ([], nil, false) }

        if platform == .aggregate {
            // build132: four-leg aggregate (wy/tx/kg/kw)
            // with per-leg timeout, circuit breaking,
            // cross-source dedupe and original-first ranking
            // in AggregateSearchService. The empty-result
            // contract is unchanged: an empty aggregate is a
            // real "no matches" only when no leg hard-failed;
            // a NetEase 405 stays recognizable for UI backoff.
            let aggregateStartedAt = ContinuousClock.now
            let outcome = await AggregateSearchService.searchSongs(
                keyword: keyword, page: page, limit: limit)
            SearchRequestLog.log(
                platform: "aggregate", keyword: keyword, type: "songs",
                elapsedMS: SearchRequestLog.milliseconds(aggregateStartedAt.duration(to: ContinuousClock.now)),
                outcome: outcome.tracks.isEmpty && outcome.failures > 0
                    ? (outcome.rateLimited ? "405" : "unavailable") : "200",
                cacheState: "miss", gateWaitMS: 0, attempt: 0)
            if outcome.tracks.isEmpty, outcome.failures > 0 {
                // Cancelled legs count as failures in the
                // outcome; a cancelled search must surface
                // as cancellation, not "service unavailable"
                // (build132 review P1-3).
                if Task.isCancelled { throw CancellationError() }
                throw outcome.rateLimited ? LXCatalogError.rateLimited : LXCatalogError.unavailable
            }
            return (outcome.tracks, nil, outcome.hasMoreLegs)
        }

        // QQ's mobile endpoint rejects large pages; keep the page cap
        // at the catalogue boundary so every caller (songs, artists,
        // albums and cross-source matching) gets the same behavior.
        let requestLimit = max(1, min(limit, platform == .tx ? 50 : 100))
        // NetEase rate-limits search aggressively (405): a blind second
        // attempt doubles every empty result and re-fires into the limit
        // window. NeteaseAPI.search is single-shot like MeloX, with its
        // own 405 cooldown gate; recovery is the search UI's delayed
        // backoff retry, not this wrapper. QQ already retries inside
        // its adapter (the 3-send loop), so this wrapper also runs
        // once — stacking both layers multiplied one search into
        // 9–12 sends.
        let attemptStartedAt = ContinuousClock.now
        do {
            let result = try await searchOnceWithTotal(keyword, platform: platform,
                                                       page: page, limit: requestLimit)
            logSearchAttempt(platform: platform, keyword: keyword, type: "songs",
                             startedAt: attemptStartedAt, outcome: "200", attempt: 0)
            let hasMore = result.total.map { page * requestLimit < $0 }
                ?? (result.tracks.count >= requestLimit)
            return (result.tracks, result.total, hasMore)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logSearchAttempt(platform: platform, keyword: keyword, type: "songs",
                             startedAt: attemptStartedAt,
                             outcome: SearchRequestLog.outcomeCode(for: error), attempt: 0)
            throw error
        }
    }

    /// NetEase legs already log inside `NeteaseAPI.search` (with gate
    /// wait and coalesce state); the other platforms log here.
    private static func logSearchAttempt(platform: LXCatalogPlatform, keyword: String,
                                         type: String, startedAt: ContinuousClock.Instant,
                                         outcome: String, attempt: Int) {
        guard platform != .wy else { return }
        SearchRequestLog.log(
            platform: platform.rawValue, keyword: keyword, type: type,
            elapsedMS: SearchRequestLog.milliseconds(startedAt.duration(to: ContinuousClock.now)),
            outcome: outcome, cacheState: "miss", gateWaitMS: 0, attempt: attempt)
    }

    private static func searchOnceWithTotal(_ keyword: String, platform: LXCatalogPlatform,
                                            page: Int, limit: Int)
        async throws -> (tracks: [Track], total: Int?) {
        if let plugin = await pluginPlatform(for: platform) {
            do {
                let startedAt = ContinuousClock.now
                let result = try await plugin.search(
                    keyword, kind: .songs, limit: limit,
                    offset: max(0, page - 1) * limit)
                if platform == .wy {
                    // The wrapper skips NetEase legs (the
                    // built-in API logs itself); the plugin
                    // leg logs here so search diagnostics
                    // keep one line per request.
                    SearchRequestLog.log(
                        platform: "wy", keyword: keyword, type: "songs",
                        elapsedMS: SearchRequestLog.milliseconds(
                            startedAt.duration(to: ContinuousClock.now)),
                        outcome: "200", cacheState: "miss", gateWaitMS: 0, attempt: 0)
                }
                return (pluginTracks(result.songs ?? [], platform: platform),
                        (result.total ?? 0) > 0 ? result.total : nil)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logPluginFallback(platform: platform, surface: "searchSongs", error: error)
            }
        }
        switch platform {
        case .tx: return try await searchQQWithTotal(keyword, page: page, limit: limit)
        case .wy:
            let result = try await NeteaseAPI.search(keyword, type: .songs,
                                                     limit: limit, offset: max(0, page - 1) * limit)
            return ((result.songs ?? []).map { $0.withSource("wy") },
                    (result.songCount ?? 0) > 0 ? result.songCount : nil)
        case .kg:
            return try await KugouCatalogClient.searchSongs(
                keyword: keyword, page: page, limit: limit)
        case .kw:
            return try await KuwoCatalogClient.searchSongs(
                keyword: keyword, page: page, limit: limit)
        case .aggregate: throw LXCatalogError.unsupported
        }
    }

    /// Find the same song on another catalogue platform before asking the LX
    /// User API to resolve it. Reusing the original platform's ID is unsafe:
    /// a QQ mid is not a NetEase song ID, and doing so
    /// is what makes a cross-platform fallback return the wrong song.
    static func matchingTrack(_ sourceTrack: Track, on platform: String) async -> Track? {
        guard let platform = LXCatalogPlatform(rawValue: platform), platform != .aggregate else {
            return nil
        }
        let keyword = [sourceTrack.name, sourceTrack.artistNames]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !keyword.isEmpty else { return nil }

        // Plugin matching search (stage 3): enabled and
        // matchOnly plugins both serve cross-platform
        // matching through PluginManager.searchSongs, whose
        // ProviderSong rows are converted with the bridge's
        // id strategy (FNV int id + songmid metadata) so the
        // matched track keeps a stable playback identity.
        if let provider = pluginProvider(for: platform) {
            let manager = await MainActor.run { PluginManager.shared }
            if await manager.canSearchSongs(provider: provider) {
                do {
                    let songs = try await manager.searchSongs(
                        provider: provider, keyword: keyword, limit: 12)
                    let candidates = songs.compactMap {
                        track(fromProviderSong: $0, platform: platform)
                    }
                    if !candidates.isEmpty {
                        return NeteaseTrackMatcher.bestCandidate(
                            for: sourceTrack, in: candidates)
                    }
                } catch is CancellationError {
                    return nil
                } catch {
                    logPluginFallback(platform: platform, surface: "matchingSearch", error: error)
                }
            }
        }

        guard let candidates = try? await search(keyword, platform: platform, page: 1, limit: 12),
              !candidates.isEmpty else { return nil }

        return NeteaseTrackMatcher.bestCandidate(for: sourceTrack, in: candidates)
    }

    /// PluginManager.searchSongs row → Track, mirroring
    /// PluginModelBridge.track: the native id becomes the
    /// FNV int id and travels in `songmid` metadata; the
    /// plugin's own `data` (minus PluginModels' internal
    /// underscore keys) round-trips as `plugin_data` so a
    /// later plugin stream/lyrics call sees the same song.
    private static func track(fromProviderSong song: ProviderSong,
                              platform: LXCatalogPlatform) -> Track? {
        let nativeID = song.platformHandle
        guard !nativeID.isEmpty, nativeID != "0" else { return nil }
        var metadata: [String: String] = [
            "songmid": nativeID,
            "source": platform.sourceID ?? "",
            "plugin_source": platform == .wy ? "netease" : "qq",
        ]
        var resolvedArtists = artists(from: song.artists)
        var albumID = 0
        var albumName = song.album
        var isCloud = false
        if let data = song.reference.pluginData {
            if let credits = data[PluginModels.artistsKey]?.array {
                let refs: [ArtistRef] = credits.compactMap { item in
                    guard let name = item["name"]?.string, !name.isEmpty else { return nil }
                    let providerID = item["id"]?.string.flatMap { $0.isEmpty ? nil : $0 }
                    return ArtistRef(id: providerID.map(PluginModelBridge.intID) ?? 0,
                                     name: name, picUrl: nil, providerID: providerID)
                }
                if !refs.isEmpty { resolvedArtists = refs }
            }
            if let album = data[PluginModels.albumKey] {
                if let nativeAlbumID = album["id"]?.string, !nativeAlbumID.isEmpty {
                    albumID = PluginModelBridge.intID(nativeAlbumID)
                    metadata["albumId"] = nativeAlbumID
                    if platform == .tx { metadata["albumMid"] = nativeAlbumID }
                }
                albumName = album["name"]?.string ?? albumName
            }
            isCloud = data[PluginModels.kindKey]?.string == "cloud"
            let pluginData = data.filter { !$0.key.hasPrefix("_") }
            if !pluginData.isEmpty,
               let encoded = try? JSONEncoder().encode(pluginData) {
                metadata["plugin_data"] = String(decoding: encoded, as: UTF8.self)
            }
        }
        if platform == .tx,
           let singerMid = resolvedArtists.compactMap(\.providerID).first(where: { !$0.isEmpty }) {
            metadata["singerMid"] = singerMid
        }
        if let cover = song.coverURL?.absoluteString, platform == .tx {
            metadata["coverURL"] = cover
        }
        let track = Track(
            id: PluginModelBridge.intID(nativeID),
            name: song.name,
            artists: resolvedArtists,
            album: AlbumRef(id: albumID, name: albumName, picUrl: song.coverURL?.absoluteString),
            durationMS: Int((song.duration * 1000).rounded()),
            alias: [], transNames: [], fee: song.fee, mvID: 0, trackNo: 0,
            disc: nil, noCopyright: false, isCloud: isCloud,
            embeddedPrivilege: nil, audioAvailability: .unknown)
        return track.withSource(platform.sourceID ?? "", metadata: metadata)
    }

    /// Loads an album as a source-owned detail page. LX sources do not share
    /// NetEase's numeric album IDs, so the page first uses the source ID from
    /// the search result and then falls back to an album-name search when a
    /// provider omits that ID or changes its detail envelope.
    static func albumTracks(source: LXCatalogPlatform, albumID: String?,
                            name: String, artistName: String) async throws -> [Track] {
        // .aggregate is allowed (build132): legacy album
        // bookmarks from removed sources open through the
        // aggregate search path below (official switch
        // breaks, name+artist matching drives), instead
        // of dead-ending on unsupported.
        let albumName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !albumName.isEmpty else { throw LXCatalogError.invalidResponse }

        // 官方专辑曲目优先（build128）：有平台专辑 ID 时
        // 先拉官方完整曲目表（QQ fcg_v8_album_info 的
        // list、网易云 /v1/album 的 songs），顺序与总数
        // 均为官方口径；官方路失败再走下方搜索过滤路，
        // 不因官方接口抖动丢掉整页。
        if let albumID, !albumID.isEmpty {
            if let plugin = await pluginPlatform(for: source) {
                do {
                    let bridge = await pluginBridge(plugin)
                    let detail = try await plugin.albumDetail(
                        id: pluginAlbumIntID(albumID, bridge: bridge))
                    if !detail.songs.isEmpty {
                        return pluginTracks(detail.songs, platform: source)
                    }
                    throw LXCatalogError.invalidResponse
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    logPluginFallback(platform: source, surface: "albumDetail", error: error)
                }
            }
            switch source {
            case .tx:
                if let official = await qqAlbumOfficialTracks(albumMid: albumID),
                   !official.tracks.isEmpty {
                    return official.tracks
                }
            case .wy:
                if let numericID = Int(albumID),
                   let detail = try? await NeteaseAPI.album(id: numericID),
                   !detail.songs.isEmpty {
                    return detail.songs
                }
            case .kg:
                let tracks = (try? await KugouCatalogClient.albumTracks(albumID: albumID)) ?? []
                if !tracks.isEmpty { return tracks }
            case .kw:
                let tracks = (try? await KuwoCatalogClient.albumTracks(albumID: albumID)) ?? []
                if !tracks.isEmpty { return tracks }
            case .aggregate:
                break
            }
        }
        let requestLimit = source == .tx ? 50 : 100
        let query = [albumName, artistName.trimmingCharacters(in: .whitespacesAndNewlines)]
            .filter { !$0.isEmpty }
            .joined(separator: " ")

        var candidates = try await search(query, platform: source, page: 1, limit: requestLimit)
        if let albumID, !albumID.isEmpty {
            let idMatches = candidates.filter {
                sourceAlbumIdentifier($0, source: source) == albumID
            }
            if !idMatches.isEmpty { return idMatches }
        }

        var matches = candidates.filter {
            albumMatches($0, albumName: albumName, artistName: artistName)
        }
        if !matches.isEmpty { return matches }

        // A combined album/artist query can be ranked too narrowly by QQ.
        // A second album-only request keeps the detail page source
        // native without falling back to an unrelated global search screen.
        if !artistName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            candidates = try await search(albumName, platform: source, page: 1, limit: requestLimit)
            if let albumID, !albumID.isEmpty {
                let idMatches = candidates.filter {
                    sourceAlbumIdentifier($0, source: source) == albumID
                }
                if !idMatches.isEmpty { return idMatches }
            }
            matches = candidates.filter {
                albumMatches($0, albumName: albumName, artistName: artistName)
            }
            if !matches.isEmpty { return matches }
        }

        throw LXCatalogError.invalidResponse
    }

    /// QQ 官方专辑信息（build128，用户下令最小例外）：
    /// c.y.qq.com fcg_v8_album_info_cp 返回完整曲目表与
    /// 官方总数 total_song_num。2026-12-17 实测周杰伦
    /// 三张专辑：十一月的萧邦 12、叶惠美 11、七里香
    /// 10，list 长度与 total_song_num 一致；GetAlbumList
    /// 行内 totalNum 恒 0、GetAlbumDetail basicInfo 无
    /// 曲目数字段，均不可作曲目数。总数取不到返回
    /// nil，上层不显示假数。
    static func qqAlbumOfficialTracks(albumMid: String)
        async -> (tracks: [Track], total: Int)? {
        let mid = albumMid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !mid.isEmpty else { return nil }
        var components = URLComponents(
            string: "https://c.y.qq.com/v8/fcg-bin/fcg_v8_album_info_cp.fcg")!
        components.queryItems = [
            URLQueryItem(name: "albummid", value: mid),
            URLQueryItem(name: "format", value: "json"),
        ]
        guard let url = components.url,
              let root = try? await fetchObject(
                url, headers: ["Referer": "https://y.qq.com/"]) as? [String: Any],
              let data = root["data"] as? [String: Any] else { return nil }
        let tracks = qqTracks(from: data)
        let officialTotal = firstInt(data["total_song_num"], data["total"])
        guard let officialTotal, officialTotal > 0 else { return nil }
        let total = max(officialTotal, tracks.count)
        await qqAlbumCountGate.store(mid, total)
        return (tracks, total)
    }

    /// 专辑真实曲目总数（build128）：QQ 走官方专辑
    /// 信息 total_song_num（缓存 + 并发闸门 ≤4）；网易
    /// 云走官方专辑详情（NeteaseAPI.albumSongCount，
    /// 自带缓存）。取不到返回 nil，调用方不显示数字，
    /// 绝不以已加载下限冒充总数。
    static func albumSongCount(source: LXCatalogPlatform,
                               albumID: String) async -> Int? {
        let id = albumID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return nil }
        if let plugin = await pluginPlatform(for: source) {
            do {
                let bridge = await pluginBridge(plugin)
                let detail = try await plugin.albumDetail(
                    id: pluginAlbumIntID(id, bridge: bridge))
                let total = max(detail.songs.count, detail.album.size)
                if total > 0 { return total }
            } catch is CancellationError {
                return nil
            } catch {
                logPluginFallback(platform: source, surface: "albumSongCount", error: error)
            }
        }
        switch source {
        case .tx:
            // albumMid 为字母数字串；派生兜底的专辑名
            // 形态 id 直接放弃，不拿名字去打官方接口。
            guard id.range(of: "^[A-Za-z0-9]+$",
                           options: .regularExpression) != nil else { return nil }
            if let cached = await qqAlbumCountGate.cached(id) { return cached }
            await qqAlbumCountGate.acquire()
            if let cached = await qqAlbumCountGate.cached(id) {
                await qqAlbumCountGate.release()
                return cached
            }
            let total = await qqAlbumOfficialTracks(albumMid: id)?.total
            await qqAlbumCountGate.release()
            return total
        case .wy:
            guard let numericID = Int(id) else { return nil }
            return await NeteaseAPI.albumSongCount(id: numericID)
        case .kg, .kw:
            // No cheap official count endpoint: the count is
            // the official track list length (one lookup),
            // cached per album. A failed lookup stays nil so
            // cards never show a fabricated number.
            if let cached = await searchAlbumCountCache.cached(source, id) { return cached }
            let tracks: [Track]
            switch source {
            case .kg: tracks = (try? await KugouCatalogClient.albumTracks(albumID: id)) ?? []
            case .kw: tracks = (try? await KuwoCatalogClient.albumTracks(albumID: id)) ?? []
            case .aggregate, .tx, .wy: tracks = []
            }
            guard !tracks.isEmpty else { return nil }
            await searchAlbumCountCache.store(source, id, tracks.count)
            return tracks.count
        case .aggregate:
            return nil
        }
    }

    private static func sourceAlbumIdentifier(_ track: Track,
                                               source: LXCatalogPlatform) -> String? {
        switch source {
        case .tx:
            return firstText(track.sourceMetadata["albumMid"], track.sourceMetadata["albumId"])
        case .kg, .kw:
            return track.sourceMetadata["albumId"]
        case .wy, .aggregate:
            return track.album.id > 0 ? String(track.album.id) : nil
        }
    }

    private static func albumMatches(_ track: Track, albumName: String,
                                     artistName: String) -> Bool {
        let targetAlbum = normalizedSearchText(albumName)
        let valueAlbum = normalizedSearchText(track.album.name)
        guard !targetAlbum.isEmpty, !valueAlbum.isEmpty,
              valueAlbum == targetAlbum || valueAlbum.contains(targetAlbum)
                || targetAlbum.contains(valueAlbum) else { return false }

        let targetArtist = normalizedSearchText(artistName)
        guard !targetArtist.isEmpty else { return true }
        return track.artists.contains { artist in
            let value = normalizedSearchText(artist.name)
            return !value.isEmpty && (value == targetArtist || value.contains(targetArtist)
                                      || targetArtist.contains(value))
        }
    }

    private static func normalizedSearchText(_ value: String) -> String {
        value
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .lowercased()
            .filter { $0.isLetter || $0.isNumber }
    }

    private static func searchQQWithTotal(_ keyword: String, page: Int, limit: Int)
        async throws -> (tracks: [Track], total: Int?) {
        var lastRoot: [String: Any]?
        var lastError: Error?

        // 官方总量：req.data.meta.sum（桌面/移动搜索
        // 同信封）；body.song.totalnum 系变体兜底。
        func total(in root: [String: Any]) -> Int? {
            let data = (root["req"] as? [String: Any])?["data"] as? [String: Any]
            let meta = data?["meta"] as? [String: Any]
            if let sum = int(meta?["sum"]), sum > 0 { return sum }
            let body = data?["body"] as? [String: Any]
            for key in ["song", "album", "songlist", "singer"] {
                let section = body?[key] as? [String: Any]
                if let value = firstInt(section?["totalnum"], section?["totalNum"],
                                        section?["total"], section?["count"]),
                   value > 0 { return value }
            }
            return nil
        }

        for attempt in 0..<3 {
            let searchID = (0..<16).map { _ in String(Int.random(in: 0...9)) }.joined()
            let request: [String: Any] = [
                "comm": ["ct": "11", "cv": "14090508", "v": "14090508",
                         "tmeAppID": "qqmusic", "phonetype": "EBG-AN10",
                         "deviceScore": "553.47", "devicelevel": "50",
                         "newdevicelevel": "20", "rom": "HuaWei/EMOTION/EmotionUI_14.2.0",
                         "os_ver": "12", "OpenUDID": "0", "OpenUDID2": "0",
                         "QIMEI36": "0", "udid": "0", "chid": "0", "aid": "0",
                         "oaid": "0", "taid": "0", "tid": "0", "wid": "0",
                         "uid": "0", "sid": "0", "modeSwitch": "6", "teenMode": "0",
                         "ui_mode": "2", "nettype": "1020", "v4ip": ""],
                "req": ["module": "music.search.SearchCgiService",
                        "method": "DoSearchForQQMusicMobile",
                        "param": ["search_type": 0, "searchid": searchID,
                                  "query": keyword, "page_num": page, "num_per_page": min(limit, 50),
                                  "highlight": 0, "nqc_flag": 0, "multi_zhida": 0,
                                  // grp:0 不折叠同录音其他发行
                                  // （#97 全面性：grp:1 折叠版
                                  // 歌曲在客户端直接消失）。
                                  "cat": 2, "grp": 0, "sin": 0, "sem": 0]],
            ]
            do {
                let body = try JSONSerialization.data(withJSONObject: request)
                // The LX JavaScript implementation ignores an out-of-range hash
                // index when Array.join() converts undefined to an empty string.
                // Swift's String.Index traps instead, so signing must fail safely.
                guard let sign = zzcSign(body) else { throw LXCatalogError.invalidResponse }
                var urlComponents = URLComponents(string: "https://u.y.qq.com/cgi-bin/musics.fcg")!
                urlComponents.queryItems = [URLQueryItem(name: "sign", value: sign)]
                guard let url = urlComponents.url else { throw LXCatalogError.invalidResponse }
                var requestObject = URLRequest(url: url)
                requestObject.httpMethod = "POST"
                requestObject.httpBody = body
                requestObject.setValue("application/json", forHTTPHeaderField: "Content-Type")
                requestObject.setValue("https://y.qq.com", forHTTPHeaderField: "Origin")
                requestObject.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
                requestObject.setValue("zh-CN,zh;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")
                requestObject.setValue("QQMusic 14090508(android 12)", forHTTPHeaderField: "User-Agent")
                let (data, response) = try await session.data(for: requestObject)
                guard (response as? HTTPURLResponse)?.statusCode == 200,
                      let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    throw LXCatalogError.invalidResponse
                }
                lastRoot = root
                let songs = qqTracks(from: root)
                if !songs.isEmpty || attempt == 2 { return (songs, total(in: root)) }
            } catch is CancellationError {
                // 取消穿透（#97）：快速改词时旧查询立即停，
                // 不再继续重试发送。
                throw CancellationError()
            } catch {
                lastError = error
            }
            if attempt < 2 { try? await Task.sleep(for: .milliseconds(220 * (attempt + 1))) }
        }

        if let lastRoot { return (qqTracks(from: lastRoot), total(in: lastRoot)) }
        if let lastError { throw lastError }
        return ([], nil)
    }

    private static func qqTracks(from root: [String: Any]) -> [Track] {
        // QQ has returned both `body.item_song` and `body.song.list` for the
        // same mobile API over time. Walk only these song aliases; the old
        // single-path cast made a valid response look empty when QQ changed
        // the envelope for a region.
        let songs = dictionaryArray(root, keys: ["item_song", "song", "songlist", "list"])
        return songs.compactMap { item in
            // id 守卫放宽（#97 全面性）：只有 mid 无数字 id
            // 的行不再丢弃，数字 id 用稳定 FNV 派生（与
            // track(from:.tx) 同口径，播放键走 songmid）。
            let mid = firstText(item["mid"], item["songmid"], item["song_mid"])
            let numericID = firstInt(item["id"], item["songid"], item["songId"], item["song_id"])
            guard let id = numericID ?? mid.map(stableNumericID), id > 0 else { return nil }
            let album = (item["album"] as? [String: Any])
                ?? (item["album_info"] as? [String: Any])
            let file = (item["file"] as? [String: Any])
                ?? (item["file_info"] as? [String: Any])
            let albumMid = firstText(album?["mid"], album?["album_mid"], item["albummid"]) ?? ""
            let mediaMid = firstText(file?["media_mid"], item["media_mid"], item["strMediaMid"]) ?? ""
            let image = albumMid.isEmpty ? nil : "https://y.gtimg.cn/music/photo_new/T002R500x500M000\(albumMid).jpg"
            // songmid 只取真 mid，绝不回退 media_mid（F4）：
            // mediaMid 是文件标识，拿它查歌曲详情恒失败，
            // 锁屏真动态封面永远查不到。mid 缺失时留数字
            // id，封面链路按数字 ID 反查真 songmid。
            var metadata = ["songmid": mid ?? String(id),
                            "id": String(id),
                            "strMediaMid": mediaMid,
                            "media_mid": mediaMid,
                            "albumMid": albumMid,
                            "albumId": albumMid]
            // 官方收藏歌曲写入需要歌曲 type，随歌曲带走。
            if let songType = firstInt(item["type"]) {
                metadata["songType"] = String(songType)
            }
            addQualityMetadata(&metadata, from: item, source: .tx)
            let trackArtists = qqArtists(item["singer"] ?? item["singers"] ?? item["artist"])
            if let singerMid = trackArtists.compactMap(\.providerID).first,
               !singerMid.isEmpty {
                metadata["singerMid"] = singerMid
            }
            return Track(id: id, name: firstText(item["title"], item["songname"], item["songName"], item["name"]) ?? "",
                         artists: trackArtists,
                         album: AlbumRef(id: firstInt(album?["id"], album?["albumid"], item["albumid"]) ?? 0,
                                        name: firstText(album?["name"], album?["title"], item["albumname"]) ?? "", picUrl: image),
                         durationMS: seconds(item["interval"] ?? item["duration"]) * 1000,
                          source: "tx",
                          sourceMetadata: metadata)
        }
    }

    private static func fetchObject(_ url: URL, method: String = "GET", body: Data? = nil,
                                    headers: [String: String] = [:]) async throws -> Any {
        var request = URLRequest(url: secureURL(url))
        // 目录类 GET 必须拿实时数据：绕开本地缓存，避免下拉
        // 刷新时旧响应被复用、内容看起来没变。
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpMethod = method
        request.httpBody = body
        request.setValue(browserUserAgent, forHTTPHeaderField: "User-Agent")
        headers.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw LXCatalogError.invalidResponse
        }
        if let object = try? JSONSerialization.jsonObject(with: data) {
            return object
        }

        // A few legacy catalogue endpoints occasionally ignore the requested
        // JSON format and wrap the payload in JSONP. Strip only the outer
        // callback so the provider-specific parsers can still inspect the
        // response. No executable content is evaluated.
        guard let body = String(data: data, encoding: .utf8),
              let start = body.firstIndex(where: { $0 == "{" || $0 == "[" }),
              let end = body.lastIndex(where: { $0 == "}" || $0 == "]" }),
              start <= end else {
            throw LXCatalogError.invalidResponse
        }
        let json = String(body[start...end])
        return try JSONSerialization.jsonObject(with: Data(json.utf8))
    }

    private static func fetchText(_ url: URL) async throws -> String {
        var request = URLRequest(url: secureURL(url))
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue(browserUserAgent, forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let text = String(data: data, encoding: .utf8) else {
            throw LXCatalogError.invalidResponse
        }
        return text
    }

    /// iOS App Transport Security rejects plain HTTP before a request reaches
    /// the provider. Prefer the HTTPS endpoint when a legacy catalogue URL
    /// still advertises `http`.
    private static func secureURL(_ url: URL) -> URL {
        guard url.scheme?.lowercased() == "http",
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url
        }

        components.scheme = "https"
        return components.url ?? url
    }

    private static func normalizedImageURL(_ value: String?, size: Int = 500) -> String? {
        guard var value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }
        if value.hasPrefix("//") { value = "https:" + value }
        value = value.replacingOccurrences(of: "http://", with: "https://")
        value = value.replacingOccurrences(of: "{size}", with: String(size))
        return URL(string: value) == nil ? nil : value
    }

    /// Preserve only concrete per-song file sizes for the LX bridge. A
    /// provider-level `qualitys` list is not proof that this particular song
    /// has that format; empty and zero values must not become Hi-Res.
    private static func addQualityMetadata(_ metadata: inout [String: String],
                                           from item: [String: Any],
                                           source: LXCatalogPlatform) {
        func set(_ quality: String, _ value: Any?) {
            guard let value = qualitySize(value) else { return }
            metadata["lx.quality.\(quality).size"] = value
        }

        // VIP marker, only where the provider's own data says so: QQ
        // `pay.pay_month/pay_play`. Platforms without a usable marker
        // get no badge rather than a guessed one.
        switch source {
        case .tx:
            let pay = item["pay"] as? [String: Any]
            if int(pay?["pay_month"]) == 1 || int(pay?["pay_play"]) == 1 { metadata["vip"] = "1" }
        default: break
        }

        switch source {
        case .tx:
            let file = item["file"] as? [String: Any]
            set("128k", file?["size_128mp3"] ?? file?["size_128"] ?? item["size_128mp3"])
            set("320k", file?["size_320mp3"] ?? file?["size_320"] ?? item["size_320mp3"])
            set("flac", file?["size_flac"] ?? file?["size_lossless"] ?? item["size_flac"])
            set("flac24bit", file?["size_hires"] ?? file?["size_flac24"] ?? item["size_hires"])
        case .wy, .kg, .kw, .aggregate: break
        }
    }

    private static func qualitySize(_ value: Any?) -> String? {
        guard let value = text(value), !value.isEmpty else { return nil }
        guard let rawNumber = firstCapture(#"^\s*([0-9]+(?:\.[0-9]+)?)"#, in: value),
              let number = Double(rawNumber),
              number > 0 else { return nil }
        return value
    }

    private static func text(_ value: Any?) -> String? {
        switch value {
        case let value as String:
            return value
                .replacingOccurrences(of: "&nbsp;", with: " ")
                .replacingOccurrences(of: "&#39;", with: "'")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        case let value as NSNumber: return value.stringValue
        case let value as [String: Any]:
            if let name = value["name"] { return text(name) }
            return value.values.compactMap { text($0) }.joined(separator: " / ")
        case let value as [[String: Any]]:
            return value.compactMap { text($0) }.joined(separator: " / ")
        default: return nil
        }
    }

    private static func firstText(_ values: Any?...) -> String? {
        values.compactMap { text($0) }.first { !$0.isEmpty }
    }

    /// LX-compatible catalogue endpoints are not consistent about whether
    /// their result array is at `data.list`, `data.data`, `result`, or a
    /// provider-specific key. Walk only the response object and accept the
    /// first non-empty array under the known aliases. This keeps a provider's
    /// own IDs intact while tolerating harmless envelope changes.
    private static func dictionaryArray(_ value: Any?, keys: [String]) -> [[String: Any]] {
        if let dictionaries = value as? [[String: Any]], !dictionaries.isEmpty {
            return dictionaries
        }
        if let values = value as? [Any], !values.isEmpty {
            let dictionaries = values.compactMap { $0 as? [String: Any] }
            if !dictionaries.isEmpty { return dictionaries }
        }
        guard let object = value as? [String: Any] else { return [] }

        for key in keys {
            guard let child = object[key] else { continue }
            let result = dictionaryArray(child, keys: keys)
            if !result.isEmpty { return result }
        }
        for child in object.values {
            let result = dictionaryArray(child, keys: keys)
            if !result.isEmpty { return result }
        }
        return []
    }

    private static func int(_ value: Any?) -> Int? {
        if let value = value as? Int { return value }
        if let value = value as? NSNumber { return value.intValue }
        if let value = value as? String { return Int(value.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return nil
    }

    private static func firstInt(_ values: Any?...) -> Int? {
        values.compactMap(int).first
    }

    /// 广场客户端排序时间键（build131）：取第一个
    /// 正时间值——秒级时间戳（QQ 广场 modify_time/
    /// create_time/commit_time）或日期串（QQ 搜索
    /// modifytime/createtime、榜单 updateTime，
    /// yyyy-MM-dd[ HH:mm:ss]，按 Asia/Shanghai
    /// 解析只作相对排序）；全取不到回 0，上层
    /// 最新排序回退接口原始顺序，不编时间。
    private static func playlistSortTime(_ values: Any?...) -> Int {
        for value in values {
            if let stamp = int(value), stamp > 0 { return stamp }
            guard let raw = text(value)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty else { continue }
            if let stamp = Int(raw), stamp > 0 { return stamp }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .current
            for format in ["yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd"] {
                formatter.dateFormat = format
                if let date = formatter.date(from: raw) {
                    return Int(date.timeIntervalSince1970)
                }
            }
        }
        return 0
    }

    private static func seconds(_ value: Any?) -> Int {
        if let value = int(value) { return value }
        guard let value = text(value) else { return 0 }
        let parts = value.split(separator: ":").compactMap { Int($0) }
        if parts.count == 2 { return parts[0] * 60 + parts[1] }
        return Int(Double(value) ?? 0)
    }

    private static func artists(from value: String?) -> [ArtistRef] {
        guard let value, !value.isEmpty else { return [] }
        return value.components(separatedBy: CharacterSet(charactersIn: "/,&、;"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .enumerated()
            .map { ArtistRef(id: -($0.offset + 1), name: $0.element) }
    }

    private static func qqArtists(_ value: Any?) -> [ArtistRef] {
        if let list = value as? [[String: Any]] {
            return list.enumerated().map { offset, element in
                // QQ 歌手对象同时带数字 id 与 singermid；关注/简介
                // 只认 mid，必须随歌曲带走，不能只留数字 id。
                let mid = firstText(element["mid"], element["singermid"],
                                    element["singer_mid"], element["singerMid"], element["MID"])
                let pic = normalizedImageURL(firstText(element["picurl"], element["picUrl"], element["avatar"]))
                    ?? mid.flatMap { normalizedImageURL("https://y.gtimg.cn/music/photo_new/T001R300x300M000\($0).jpg") }
                return ArtistRef(id: int(element["id"]) ?? -(offset + 1),
                                 name: firstText(element["name"], element["title"], element["singername"]) ?? "",
                                 picUrl: pic,
                                 providerID: mid)
            }
        }
        if let object = value as? [String: Any] {
            return qqArtists(object["list"] ?? object["singer"] ?? object["items"])
        }
        return artists(from: text(value))
    }

    private static func zzcSign(_ data: Data) -> String? {
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
        data.withUnsafeBytes { buffer in
            _ = CC_SHA1(buffer.baseAddress, CC_LONG(data.count), &digest)
        }

        // Keep the hash as ASCII bytes.  Indexing a Swift String by scalar or
        // character offsets is unnecessary here and was the source of the
        // iOS 27 crash (the LX-compatible part-1 table contains index 40,
        // while a SHA-1 hex digest has valid offsets 0...39).
        let hexDigits = Array("0123456789abcdef".utf8)
        let hash = digest.flatMap { byte in
            [hexDigits[Int(byte >> 4)], hexDigits[Int(byte & 0x0f)]]
        }
        guard hash.count == 40 else { return nil }

        let part1Indexes = [23, 14, 6, 36, 16, 40, 7, 19]
        let part2Indexes = [16, 1, 32, 12, 19, 27, 8, 5]
        // `hash[40]` is undefined in the original JavaScript and disappears
        // when joined, so filtering it matches LX's output exactly.
        let part1 = part1Indexes
            .filter { hash.indices.contains($0) }
            .map { String(decoding: [hash[$0]], as: UTF8.self) }
            .joined()
        let part2 = part2Indexes
            .filter { hash.indices.contains($0) }
            .map { String(decoding: [hash[$0]], as: UTF8.self) }
            .joined()
        let scramble = [89, 39, 179, 150, 218, 82, 58, 252, 177, 52, 186, 123, 120, 64, 242, 133, 143, 161, 121, 179]
        var bytes: [UInt8] = []
        for (index, value) in scramble.enumerated() {
            let high = hexNibble(hash[index * 2])
            let low = hexNibble(hash[index * 2 + 1])
            guard let high, let low else { return nil }
            bytes.append(UInt8(value) ^ ((high << 4) | low))
        }
        let base64 = Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "/", with: "")
            .replacingOccurrences(of: "\\", with: "")
            .replacingOccurrences(of: "+", with: "")
            .replacingOccurrences(of: "=", with: "")
        return "zzc\(part1)\(base64)\(part2)".lowercased()
    }

    private static func hexNibble(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 48...57: return byte - 48
        case 65...70: return byte - 55
        case 97...102: return byte - 87
        default: return nil
        }
    }

    /// 推荐页/发现页分区日志：来源接口 + 返回条数，分类沿用各
    /// 平台既有诊断分类（网易云推荐 / QQ 音乐）。
    static func logSection(_ platform: LXCatalogPlatform, page: String, section: String,
                           endpoint: String, count: Int) {
        let category: String
        switch platform {
        case .wy: category = "网易云推荐"
        case .tx: category = "QQ 音乐"
        case .kg: category = "酷狗"
        case .kw: category = "酷我"
        case .aggregate: category = "推荐"
        }
        Task { @MainActor in
            DiagnosticLogStore.shared.append(
                level: count > 0 ? .info : .warning, category: category,
                message: "\(page)·\(section)",
                detail: "interface=\(endpoint) count=\(count)", runCategory: .network, importance: .debug)
        }
    }

    /// 搜索真接口解析落空诊断（#98）：记接口名与响应
    /// 顶层键名，解析失败静默回退派生结果时能定位是
    /// 形状变了还是平台真无结果。不弹任何用户提示。
    static func logSearchParseMiss(platform: LXCatalogPlatform, endpoint: String,
                                   root: [String: Any], keyword: String) {
        let category: String
        switch platform {
        case .wy: category = "网易云推荐"
        case .tx: category = "QQ 音乐"
        case .kg: category = "酷狗"
        case .kw: category = "酷我"
        case .aggregate: category = "推荐"
        }
        let dataKeys = (root["data"] as? [String: Any])?.keys.sorted().joined(separator: ",")
            ?? (root["data"] is [Any] ? "array" : "-")
        // body 层分类的内层键（fix165）：rootKeys 只到分类名，
        // 形状变化发生在分类内部时靠这一段定位。
        let sectionKeys = ["singer", "album", "songlist", "song"].compactMap { key -> String? in
            if let section = root[key] as? [String: Any] {
                return "\(key)={\(section.keys.sorted().joined(separator: ","))}"
            }
            if let list = root[key] as? [Any] { return "\(key)=[\(list.count)]" }
            return nil
        }.joined(separator: " ")
        // detail 在隔离域外拼好：Task 只捕获 String，
        // 不把非 Sendable 的 [String: Any] 带进
        // @MainActor 闭包（Swift 6 并发检查）。
        let detail = "interface=\(endpoint) keyword=\(keyword) rootKeys=\(root.keys.sorted().joined(separator: ",")) dataKeys=\(dataKeys) \(sectionKeys)"
        Task { @MainActor in
            DiagnosticLogStore.shared.append(
                level: .warning, category: category,
                message: "搜索·真搜索解析落空",
                detail: detail, runCategory: .network)
        }
    }

    /// 官方列表的窗口轮换：从 `start` 起取 `take` 个、尾部回绕。
    /// 刷新时按代次推进 start，连续刷新拿到不重叠的批次；
    /// 列表本身仍是官方接口的实时返回，不是本地固定循环。
    static func rotatedWindow<T>(_ items: [T], start: Int, take: Int) -> [T] {
        guard !items.isEmpty, take > 0 else { return [] }
        let count = items.count
        let wanted = min(take, count)
        let from = ((start % count) + count) % count
        if from + wanted <= count { return Array(items[from..<(from + wanted)]) }
        return Array(items[from..<count] + items[0..<(wanted - (count - from))])
    }

    /// 各平台推荐内容：歌单走官方广场/推荐接口，歌曲优先走官方
    /// 推荐歌曲接口（QQ 每日30首；网易云热歌榜在页面层另拉），
    /// 官方歌曲接口无结果时才退回「官方推荐歌单的歌曲轮流拼装」。
    ///
    /// `generation` 是下拉刷新代次（0=首屏）：刷新时用它推进
    /// 官方分页（广场页码/窗口/场景），连续刷新尽量不重复；
    /// 不再靠本地 shuffled 碰运气。
    /// `preferNewest`（#123 广场口径）：歌单走官方最新排序
    /// 第一页、不按代次轮换分页；默认关，推荐页口径不变。
    /// 推荐歌单（LX 首页核心分区）：官方推荐歌单池，
    /// 与推荐歌曲的每日/派生腿无数据依赖，独立成路
    /// 供首页先发布歌单、后补歌曲（fix166 冷启动：
    /// 原 recommendedContent 把歌单扣到歌曲腿跑完
    /// 才返回，歌单实测 452ms 就绪却 1411ms 才上屏）。
    static func recommendedPlaylists(platform: LXCatalogPlatform, limit: Int = 30,
                                     variety: Bool = false, generation: Int = 0,
                                     preferNewest: Bool = false) async -> [LXPlaylistSummary] {
        guard platform != .aggregate else { return [] }
        let rotation = variety ? max(generation, 1) : generation
        let page = preferNewest ? 1 : 1 + (rotation % 5)
        let playlists = (try? await recommendedSonglists(platform: platform, limit: limit, page: page,
                                                         preferNewest: preferNewest)) ?? []
        logSection(platform, page: "推荐", section: "推荐歌单",
                   endpoint: songlistEndpoint(platform), count: playlists.count)
        return playlists
    }

    /// 官方每日推荐歌曲腿（插件 dailySongs / QQ 每日
    /// 30 首）：与歌单池无依赖，可并行启动。返回空
    /// 表示官方腿无货，调用方走歌单派生兜底。
    static func recommendedDailyTracks(platform: LXCatalogPlatform, limit: Int = 30,
                                       variety: Bool = false, generation: Int = 0) async -> [Track] {
        guard platform != .aggregate else { return [] }
        let rotation = variety ? max(generation, 1) : generation
        var officialTracks: [Track] = []
        var officialEndpoint = ""
        if let plugin = await pluginPlatform(for: platform) {
            officialEndpoint = "插件 recommendations@1/getDailySongs"
            do {
                officialTracks = pluginTracks(try await plugin.dailySongs(), platform: platform)
            } catch is CancellationError {
                officialTracks = []
            } catch {
                logPluginFallback(platform: platform, surface: "dailySongs", error: error)
                officialTracks = []
            }
        }
        if officialTracks.isEmpty, platform == .tx {
            officialEndpoint = "music.srfDissInfo.aiDissInfo/uniform_get_Dissinfo(dirid=202)"
            if let cookie = await MainActor.run(body: { QQMusicSessionStore.shared.cookie }), !cookie.isEmpty {
                officialTracks = await QQMusicAPI.shared.dailyRecommendTracks(cookie: cookie)
            }
        }
        guard !officialTracks.isEmpty else { return [] }
        // 每日推荐本身按天更新、批内稳定：刷新时窗口轮换
        // 展示顺序，内容仍是官方当日推荐。
        let windowed = rotatedWindow(officialTracks, start: rotation * 10, take: limit)
        logSection(platform, page: "推荐", section: "推荐歌曲",
                   endpoint: officialEndpoint, count: windowed.count)
        return windowed
    }

    /// 歌单派生兜底：官方推荐歌单的歌曲轮流拼装（候选
    /// 歌单按代次轮换窗口、歌曲按歌单轮流取，避免第一
    /// 张歌单刷满）。只在每日腿无货时调用。
    static func derivedRecommendedTracks(platform: LXCatalogPlatform,
                                         playlists: [LXPlaylistSummary], limit: Int = 30,
                                         variety: Bool = false, generation: Int = 0) async -> [Track] {
        let rotation = variety ? max(generation, 1) : generation
        let candidates = rotatedWindow(playlists, start: rotation * 3, take: 3)
        let groups = await withTaskGroup(of: [Track].self, returning: [[Track]].self) { group in
            for playlist in candidates {
                group.addTask {
                    (try? await playlistDetail(source: platform, id: playlist.id))?.tracks ?? []
                }
            }
            var output: [[Track]] = []
            for await tracks in group { output.append(tracks) }
            return output
        }
        var seen = Set<String>()
        var tracks: [Track] = []
        var round = 0
        while tracks.count < limit {
            var advanced = false
            for groupTracks in groups where round < groupTracks.count {
                advanced = true
                let track = groupTracks[round]
                if seen.insert("\(track.name.lowercased())|\(track.artistNames.lowercased())").inserted {
                    tracks.append(track)
                }
                if tracks.count >= limit { break }
            }
            if !advanced { break }
            round += 1
        }
        logSection(platform, page: "推荐", section: "推荐歌曲",
                   endpoint: "派生自官方推荐歌单歌曲(\(songlistEndpoint(platform)))", count: tracks.count)
        return tracks
    }

    static func recommendedContent(platform: LXCatalogPlatform, limit: Int = 30, variety: Bool = false,
                                   generation: Int = 0, preferNewest: Bool = false)
        async -> (playlists: [LXPlaylistSummary], tracks: [Track]) {
        guard platform != .aggregate else { return ([], []) }
        // 歌单池与每日腿并行（fix166）：原串行链在每日
        // 腿失败时还要再等派生三路详情，歌单与歌曲
        // 双双被拖到链尾；两腿无依赖，并行后总耗时取
        // 慢腿而非两腿之和。派生兜底仍等歌单（候选
        // 歌单来自歌单池），语义不变。
        async let playlistsTask = recommendedPlaylists(
            platform: platform, limit: limit, variety: variety,
            generation: generation, preferNewest: preferNewest)
        async let dailyTask = recommendedDailyTracks(
            platform: platform, limit: limit, variety: variety,
            generation: generation)
        let playlists = await playlistsTask
        let daily = await dailyTask
        if !daily.isEmpty {
            return (playlists: playlists, tracks: daily)
        }
        let tracks = await derivedRecommendedTracks(
            platform: platform, playlists: playlists, limit: limit,
            variety: variety, generation: generation)
        return (playlists: playlists, tracks: tracks)
    }

    /// 各平台推荐歌单的官方端点名（日志用）。
    private static func songlistEndpoint(_ platform: LXCatalogPlatform) -> String {
        switch platform {
        case .wy: return "/api/personalized/playlist"
        case .tx: return "playlist.PlayListPlazaServer/get_playlist_by_tag"
        case .kg, .kw, .aggregate: return "-"
        }
    }

    static func recommendedTracks(platform: LXCatalogPlatform, limit: Int = 30) async throws -> [Track] {
        guard platform != .aggregate else { throw LXCatalogError.unsupported }
        let content = await recommendedContent(platform: platform, limit: limit)
        return content.tracks
    }

    struct NativeLyrics {
        let lyric: String
        let tlyric: String?
        let rlyric: String?
        let lxlyric: String?
    }

    /// LX Mobile ships lyric adapters with the catalogue SDK rather than the
    /// user source API. Keep the same separation on iOS: imported sources
    /// resolve audio URLs, while the selected catalogue platform resolves
    /// lyrics. This is important because LX's online source capabilities only
    /// advertise `musicUrl`; treating them as lyric providers always returns
    /// an empty panel.
    static func nativeLyrics(for track: Track) async throws -> NativeLyrics {
        let source = (track.source ?? track.sourceMetadata["source"] ?? "")
            .lowercased()
        switch source {
        case "tx", "qq", "qqmusic": return try await nativeQQLyrics(for: track)
        case "wy", "netease", "163": return try await nativeNeteaseLyrics(for: track)
        case "kg", "kugou":
            // KRC word-timed lyrics converted to the YRC
            // shape the lyric pipeline already parses.
            let result = try await KugouCatalogClient.lyricKRC(
                hash: track.sourceMetadata["hash"] ?? "",
                durationMS: track.durationMS)
            guard result.wordLyric != nil || result.lineLyric != nil else {
                throw LXCatalogError.invalidResponse
            }
            return NativeLyrics(lyric: result.lineLyric ?? "", tlyric: nil,
                                rlyric: nil, lxlyric: result.wordLyric)
        case "kw", "kuwo":
            guard let line = try await KuwoCatalogClient.lyricLine(
                rid: track.sourceMetadata["copyrightId"]
                    ?? track.sourceMetadata["songmid"] ?? ""),
                  !line.isEmpty else {
                throw LXCatalogError.invalidResponse
            }
            return NativeLyrics(lyric: line, tlyric: nil, rlyric: nil, lxlyric: nil)
        default: throw LXCatalogError.unsupported
        }
    }

    private static func nativeNeteaseLyrics(for track: Track) async throws -> NativeLyrics {
        // Plugin lyrics leg (stage 3): PluginManager.lyrics
        // serves enabled and matchOnly plugins and returns
        // the normalized LyricResponse (YRC decoded). A nil
        // answer means no plugin serves lyrics here; a throw
        // falls back to the built-in lyric call below.
        let manager = await MainActor.run { PluginManager.shared }
        do {
            if let response = try await manager.lyrics(
                provider: .netease, song: providerSong(for: track)),
               response.lrc?.lyric?.isEmpty == false || response.yrc?.lyric?.isEmpty == false {
                return NativeLyrics(lyric: response.lrc?.lyric ?? response.yrc?.lyric ?? "",
                                    tlyric: response.tlyric?.lyric,
                                    rlyric: response.romalrc?.lyric,
                                    lxlyric: response.yrc?.lyric)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logPluginFallback(platform: .wy, surface: "nativeLyrics", error: error)
        }
        let response = try await NeteaseAPI.lyric(id: track.id)
        guard response.lrc?.lyric?.isEmpty == false || response.yrc?.lyric?.isEmpty == false else {
            throw LXCatalogError.invalidResponse
        }
        return NativeLyrics(lyric: response.lrc?.lyric ?? response.yrc?.lyric ?? "",
                            tlyric: response.tlyric?.lyric,
                            rlyric: response.romalrc?.lyric,
                            lxlyric: response.yrc?.lyric)
    }

    /// Track → the ProviderSong PluginManager.lyrics takes:
    /// the native id rides in the plugin data handle, and a
    /// bridge-stamped `plugin_data` payload round-trips so
    /// the plugin sees the same song it returned.
    private static func providerSong(for track: Track) -> ProviderSong {
        let nativeID = track.sourceMetadata["songmid"] ?? String(track.id)
        var data: PluginData = [PluginData.handleKey: .string(nativeID)]
        if let encoded = track.sourceMetadata["plugin_data"],
           let parsed = try? JSONDecoder().decode(JSONValue.self, from: Data(encoded.utf8)),
           let object = parsed.object {
            for (key, value) in object { data[key] = value }
        }
        return ProviderSong(
            id: track.id, name: track.name, artists: track.artistNames,
            album: track.album.name,
            coverURL: track.album.picUrl.flatMap(URL.init(string:)),
            duration: track.duration,
            reference: .plugin(.netease, data), fee: track.fee)
    }

    private static func nativeQQLyrics(for track: Track) async throws -> NativeLyrics {
        let mid = track.sourceMetadata["songmid"] ?? String(track.id)
        var components = URLComponents(string: "https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg")!
        components.queryItems = [
            URLQueryItem(name: "songmid", value: mid),
            URLQueryItem(name: "g_tk", value: "5381"),
            URLQueryItem(name: "loginUin", value: "0"),
            URLQueryItem(name: "hostUin", value: "0"),
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "inCharset", value: "utf8"),
            URLQueryItem(name: "outCharset", value: "utf-8"),
            URLQueryItem(name: "platform", value: "yqq"),
        ]
        let root = try await fetchObject(components.url!, headers: ["Referer": "https://y.qq.com/portal/player.html"]) as? [String: Any]
        guard int(root?["code"]) == 0, let raw = text(root?["lyric"]),
              let data = Data(base64Encoded: raw, options: .ignoreUnknownCharacters),
              let lyric = String(data: data, encoding: .utf8), !lyric.isEmpty else {
            throw LXCatalogError.invalidResponse
        }
        let translation: String?
        if let rawTranslation = text(root?["trans"]),
           let translationData = Data(base64Encoded: rawTranslation,
                                      options: .ignoreUnknownCharacters) {
            translation = String(data: translationData, encoding: .utf8)
        } else {
            translation = nil
        }
        return NativeLyrics(lyric: lyric, tlyric: translation, rlyric: nil, lxlyric: nil)
    }

    // MARK: - Songlists

    /// Returns source-native recommended song lists.  This mirrors the
    /// `songList.getList()` calls in LX Mobile instead of turning a hot-search
    /// keyword into fake recommendations.
    /// 官方推荐歌单。`page` 是刷新轮换页码：QQ 走广场 sin 分页、
    /// 网易云取 100 张大池子按页窗口轮换。
    /// `preferNewest`（#123 广场口径）：走各平台官方最新排序
    /// （QQ order=2）且只取第一页，新的在上；默认
    /// 关，保持推荐页既有最热轮换口径不变。
    static func recommendedSonglists(platform: LXCatalogPlatform, limit: Int = 30, page: Int = 1,
                                     preferNewest: Bool = false)
        async throws -> [LXPlaylistSummary] {
        guard platform != .aggregate else { throw LXCatalogError.unsupported }
        let safePage = max(1, page)

        if let plugin = await pluginPlatform(for: platform) {
            do {
                let bridge = await pluginBridge(plugin)
                switch platform {
                case .wy:
                    let poolLimit = safePage > 1 ? 100 : limit
                    let items = try await plugin.recommendedPlaylists(limit: poolLimit)
                    let mapped = items.map { lxPlaylistSummary($0, bridge: bridge, platform: platform) }
                    return safePage > 1
                        ? rotatedWindow(mapped, start: (safePage - 1) * 12, take: limit)
                        : mapped
                case .tx:
                    if safePage == 1, !preferNewest {
                        let items = try await plugin.recommendedPlaylists(limit: limit)
                        return items.map { lxPlaylistSummary($0, bridge: bridge, platform: platform) }
                    }
                    let result = try await plugin.categoryPlaylists(
                        category: "全部", order: preferNewest ? "new" : "hot",
                        limit: limit, offset: (safePage - 1) * limit)
                    return result.playlists.map { lxPlaylistSummary($0, bridge: bridge, platform: platform) }
                case .kg, .kw, .aggregate:
                    break
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logPluginFallback(platform: platform, surface: "recommendedPlaylists", error: error)
            }
        }

        switch platform {
        case .tx:
            return (try? await recommendedQQSonglists(limit: limit,
                                                      order: preferNewest ? 2 : 5,
                                                      page: safePage)) ?? []
        case .wy:
            let poolLimit = safePage > 1 ? 100 : limit
            let items = try await NeteaseAPI.personalizedPlaylists(
                limit: poolLimit, bypassCache: safePage > 1)
            let mapped = items.map {
                LXPlaylistSummary(id: String($0.id), name: $0.name, coverURL: $0.coverURL,
                                  playCount: $0.playCount, trackCount: $0.trackCount,
                                  description: $0.copywriter, author: $0.creator?.nickname,
                                  source: .wy, sortTime: $0.updateTime)
            }
            return safePage > 1
                ? rotatedWindow(mapped, start: (safePage - 1) * 12, take: limit)
                : mapped
        case .kg, .kw, .aggregate:
            // Search-only sources have no recommendation
            // surface; home/explore never select them.
            throw LXCatalogError.unsupported
        }
    }

    /// Loads the two real sorting feeds exposed by LX Mobile. Searching for
    /// the words “热门” or “最新” is not equivalent to sorting a provider's
    /// songlists and is the reason the old Discover page returned malformed or
    /// unrelated results on non-NetEase platforms.
    /// `preferNewest`（#123 广场口径）：不论分类名，走官方
    /// 最新排序（QQ order=2）第一页；默认关，
    /// 分类名「最新」仍按原口径走最新排序。
    static func sortedSonglists(platform: LXCatalogPlatform, category: String,
                                page: Int = 1, limit: Int = 30,
                                preferNewest: Bool = false) async throws -> [LXPlaylistSummary] {
        guard platform != .aggregate else { throw LXCatalogError.unsupported }
        let newest = preferNewest || category == "最新"
        let effectivePage = page
        if let plugin = await pluginPlatform(for: platform) {
            do {
                let bridge = await pluginBridge(plugin)
                let result = try await plugin.categoryPlaylists(
                    category: category == "最新" ? "全部" : category,
                    order: newest ? "new" : "hot",
                    limit: limit, offset: (effectivePage - 1) * limit)
                let mapped = result.playlists.map {
                    lxPlaylistSummary($0, bridge: bridge, platform: platform)
                }
                if !mapped.isEmpty { return mapped }
                return try await searchSonglists(
                    category, platform: platform, page: effectivePage, limit: limit)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logPluginFallback(platform: platform, surface: "categoryPlaylists", error: error)
            }
        }
        switch platform {
        case .tx:
            let order = newest ? 2 : 5
            let result = try await recommendedQQSonglists(limit: limit, order: order, page: effectivePage)
            return result.isEmpty
                ? try await searchSonglists(category, platform: platform, page: effectivePage, limit: limit)
                : result
        case .wy:
            return try await searchSonglists(category, platform: platform, page: effectivePage, limit: limit)
        case .kg, .kw, .aggregate:
            throw LXCatalogError.unsupported
        }
    }

    /// QQ 官方歌单广场（get_playlist_by_tag）：`tagID` 是官方
    /// 分类标签 id（10000000=全部），`order` 5=最热/推荐、2=最新，
    /// sin/cur_page 分页。发现页曲风分类走这里按标签取歌单，
    /// 不再用关键词搜索冒充分类。
    private static func recommendedQQSonglists(limit: Int, order: Int = 5,
                                               page: Int = 1, tagID: Int = 10000000) async throws -> [LXPlaylistSummary] {
        // Match LX Mobile's GET form. QQ accepts the same JSON envelope via
        // the `data` query item; posting the envelope returns HTTP 200 but an
        // empty playlist object on some regions.
        let request: [String: Any] = [
            "comm": ["cv": 1602, "ct": 20],
            "playlist": [
                "method": "get_playlist_by_tag",
                "param": ["id": tagID, "sin": limit * max(0, page - 1), "size": limit, "order": order, "cur_page": page],
                "module": "playlist.PlayListPlazaServer",
            ],
        ]
        let encoded = try JSONSerialization.data(withJSONObject: request)
        var components = URLComponents(string: "https://u.y.qq.com/cgi-bin/musicu.fcg")!
        components.queryItems = [
            URLQueryItem(name: "loginUin", value: "0"),
            URLQueryItem(name: "hostUin", value: "0"),
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "inCharset", value: "utf-8"),
            URLQueryItem(name: "outCharset", value: "utf-8"),
            URLQueryItem(name: "notice", value: "0"),
            URLQueryItem(name: "platform", value: "wk_v15.json"),
            URLQueryItem(name: "needNewCode", value: "0"),
            URLQueryItem(name: "data", value: String(data: encoded, encoding: .utf8)),
        ]
        let root = try await fetchObject(components.url!) as? [String: Any]
        let items = dictionaryArray(root, keys: ["v_playlist", "playlist", "list", "data"])
        return items.prefix(limit).compactMap { item in
            guard let id = int(item["tid"]) else { return nil }
            let creator = (item["creator_info"] as? [String: Any]).flatMap { text($0["nick"]) }
            return LXPlaylistSummary(id: String(id),
                                      name: firstText(item["title"], item["name"], item["dissname"]) ?? "",
                                      coverURL: normalizedImageURL(firstText(item["cover_url_medium"], item["cover_url"], item["logo"])),
                                     playCount: int(item["access_num"]) ?? 0,
                                     trackCount: (item["song_ids"] as? [Any])?.count ?? 0,
                                     description: firstText(item["desc"], item["description"]), author: creator, source: .tx,
                                     sortTime: playlistSortTime(item["modify_time"], item["create_time"], item["commit_time"]))
        }
    }

    /// QQ 官方歌单分类标签（名称 → 标签 id）。标签树整进程只拉
    /// 一次并缓存：先走 musicu `get_playlist_tags`，失败再走
    /// 网页版旧标签配置 fcg_get_diss_tag_conf，两路都失败返回
    /// 空表，分类歌单退回官方关键词搜索。
    private actor QQPlaylistTagCache {
        var tags: [String: Int]?
        func cached() -> [String: Int]? { tags }
        func store(_ value: [String: Int]) { tags = value }
    }

    private static let qqTagCache = QQPlaylistTagCache()

    /// 专辑真实曲目数缓存 + 并发闸门（build128）：按
    /// 专辑 mid 缓存官方总数，进程内有效；同时最多 4 个
    /// 官方专辑信息请求在飞，其余排队，避免专辑墙一屏
    /// 几十张卡同时打官方接口。
    private actor QQAlbumSongCountGate {
        private var counts: [String: Int] = [:]
        private var running = 0
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func cached(_ mid: String) -> Int? { counts[mid] }

        func store(_ mid: String, _ value: Int) { counts[mid] = value }

        func acquire() async {
            if running < 4 {
                running += 1
                return
            }
            await withCheckedContinuation { waiters.append($0) }
            running += 1
        }

        func release() {
            running -= 1
            if !waiters.isEmpty {
                waiters.removeFirst().resume()
            }
        }
    }

    private static let qqAlbumCountGate = QQAlbumSongCountGate()

    /// Album track-count cache for the search-only sources
    /// (build131): counts come from the official track list
    /// length, cached per source+album for the process.
    private actor SearchAlbumCountCache {
        private var counts: [String: Int] = [:]

        func cached(_ source: LXCatalogPlatform, _ id: String) -> Int? {
            counts["\(source.rawValue)|\(id)"]
        }

        func store(_ source: LXCatalogPlatform, _ id: String, _ value: Int) {
            if counts.count > 500 { counts.removeAll() }
            counts["\(source.rawValue)|\(id)"] = value
        }
    }

    private static let searchAlbumCountCache = SearchAlbumCountCache()

    private static func qqPlaylistTags() async -> [String: Int] {
        if let cached = await qqTagCache.cached(), !cached.isEmpty { return cached }
        var tags: [String: Int] = [:]
        // musicu 标签树：data.v_group[].v_item[] {id, name}。
        let request: [String: Any] = [
            "comm": ["cv": 1602, "ct": 20],
            "tags": [
                "method": "get_playlist_tags",
                "param": ["uin": 0],
                "module": "playlist.PlayListPlazaServer",
            ],
        ]
        if let encoded = try? JSONSerialization.data(withJSONObject: request) {
            var components = URLComponents(string: "https://u.y.qq.com/cgi-bin/musicu.fcg")!
            components.queryItems = [
                URLQueryItem(name: "format", value: "json"),
                URLQueryItem(name: "inCharset", value: "utf-8"),
                URLQueryItem(name: "outCharset", value: "utf-8"),
                URLQueryItem(name: "platform", value: "wk_v15.json"),
                URLQueryItem(name: "data", value: String(data: encoded, encoding: .utf8)),
            ]
            if let root = try? await fetchObject(components.url!) as? [String: Any] {
                collectQQTags(from: root, into: &tags)
            }
        }
        // 网页版旧标签配置：data.categories[].items[] {categoryId, categoryName}。
        if tags.isEmpty,
           let url = URL(string: "https://c.y.qq.com/splcloud/fcgi-bin/fcg_get_diss_tag_conf.fcg?format=json&inCharset=utf8&outCharset=utf-8"),
           let root = try? await fetchObject(url, headers: ["Referer": "https://y.qq.com/"]) as? [String: Any] {
            collectQQTags(from: root, into: &tags)
        }
        if !tags.isEmpty { await qqTagCache.store(tags) }
        logSection(.tx, page: "发现", section: "歌单分类标签",
                   endpoint: "playlist.PlayListPlazaServer/get_playlist_tags", count: tags.count)
        return tags
    }

    /// 递归收集标签 id/名称对（兼容 v_item 与 items 两种树形）。
    private static func collectQQTags(from value: Any, into tags: inout [String: Int]) {
        if let dict = value as? [String: Any] {
            let name = firstText(dict["name"], dict["categoryName"], dict["tag_name"])
            let id = firstInt(dict["id"], dict["categoryId"], dict["tag_id"])
            if let name, !name.isEmpty, let id, id > 0, tags[name] == nil {
                tags[name] = id
            }
            for child in dict.values { collectQQTags(from: child, into: &tags) }
        } else if let array = value as? [Any] {
            for child in array { collectQQTags(from: child, into: &tags) }
        }
    }

    /// 按官方分类标签取歌单（发现页曲风分类）。QQ 走歌单广场
    /// 标签分页；标签缺失或广场无结果时退回官方关键词搜索，
    /// 保证分类页永远有真实目录数据。其他平台无等价公开标签
    /// 广场，直接走官方歌单搜索。
    /// `preferNewest`（#123 广场口径）：QQ 广场走官方最新
    /// 排序 order=2 第一页。默认关。
    static func tagSonglists(platform: LXCatalogPlatform, category: String,
                             page: Int = 1, limit: Int = 30,
                             preferNewest: Bool = false) async throws -> [LXPlaylistSummary] {
        try await tagSonglistsWithRoute(
            platform: platform, category: category, page: page,
            limit: limit, preferNewest: preferNewest).playlists
    }

    /// Tag songlists with route disclosure (build131
    /// review P1-15): the QQ keyword-search fallback has
    /// no official sort parameter, so it returns the
    /// search base order and flags `searchFallback`;
    /// Explore then client-sorts the whole loaded set
    /// instead of each page independently.
    static func tagSonglistsWithRoute(platform: LXCatalogPlatform, category: String,
                                      page: Int = 1, limit: Int = 30,
                                      preferNewest: Bool = false)
        async throws -> (playlists: [LXPlaylistSummary], searchFallback: Bool) {
        let effectivePage = page
        if let plugin = await pluginPlatform(for: platform) {
            do {
                let bridge = await pluginBridge(plugin)
                let result = try await plugin.categoryPlaylists(
                    category: category, order: preferNewest ? "new" : "hot",
                    limit: limit, offset: (effectivePage - 1) * limit)
                let mapped = result.playlists.map {
                    lxPlaylistSummary($0, bridge: bridge, platform: platform)
                }
                if !mapped.isEmpty {
                    logSection(platform, page: "发现", section: "分类歌单·\(category)",
                               endpoint: "插件 coda.browse@1/getCategoryPlaylists",
                               count: mapped.count)
                    return (mapped, false)
                }
                let searched = try await searchSonglists(
                    category, platform: platform, page: effectivePage, limit: limit)
                return (searched, true)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logPluginFallback(platform: platform, surface: "categoryPlaylists", error: error)
            }
        }
        guard platform == .tx else {
            return (try await searchSonglists(category, platform: platform, page: effectivePage, limit: limit), false)
        }
        let plazaOrder = preferNewest ? 2 : 5
        if category == "全部" || category == "热门" {
            let plaza = try await recommendedQQSonglists(limit: limit, order: plazaOrder, page: effectivePage, tagID: 10000000)
            if !plaza.isEmpty { return (plaza, false) }
            return (try await searchSonglists(category, platform: platform, page: effectivePage, limit: limit), true)
        }
        let tags = await qqPlaylistTags()
        // 界面分类名与 QQ 标签树命名不一致（#125 实测官方
        // 标签树：语种只有国语/英语/粤语…，无「华语/欧美」；
        // 影视标签名为「影视」）：先按别名映射到官方标签名，
        // 再精确/模糊匹配；标签树拉取失败时用官方
        // fcg_get_diss_tag_conf 的 id 兜底（2026-12-16 实测：
        // 国语 165、英语 167、流行 6、摇滚 11、民谣 28、
        // 电子 24、轻音乐 15、影视 133、ACG 39），保证分类
        // 始终走广场标签路线，搜索只作广场失败的最后手段。
        let aliases = ["华语": "国语", "欧美": "英语", "影视原声": "影视"]
        let builtinIDs = ["华语": 165, "欧美": 167, "流行": 6, "摇滚": 11,
                          "民谣": 28, "电子": 24, "轻音乐": 15,
                          "影视原声": 133, "ACG": 39]
        let tagName = aliases[category] ?? category
        let tagID = tags[tagName]
            ?? tags.first { $0.key.contains(tagName) || tagName.contains($0.key) }?.value
            ?? builtinIDs[category]
        if let tagID {
            let plaza = (try? await recommendedQQSonglists(limit: limit, order: plazaOrder, page: effectivePage, tagID: tagID)) ?? []
            if !plaza.isEmpty {
                logSection(.tx, page: "发现", section: "分类歌单·\(category)",
                           endpoint: "playlist.PlayListPlazaServer/get_playlist_by_tag(id=\(tagID),order=\(plazaOrder))",
                           count: plaza.count)
                return (plaza, false)
            }
        }
        let searched = try await searchSonglists(category, platform: platform, page: effectivePage, limit: limit)
        logSection(.tx, page: "发现", section: "分类歌单·\(category)",
                   endpoint: "music.search.SearchCgiService/DoSearchForQQMusicDesktop(search_type=3)",
                   count: searched.count)
        // 搜索回退路无官方排序参数：回基础序并标记
        // searchFallback，Explore 对已加载全集客户端
        // 排序（分页游标按基础序推进）。
        return (searched, true)
    }

    /// LX Search has two catalogue types: music and songlists. Songlists are
    /// intentionally not delegated to NetEase except for the WY adapter.
    static func searchSonglists(_ keyword: String, platform: LXCatalogPlatform,
                                page: Int = 1, limit: Int = 30) async throws -> [LXPlaylistSummary] {
        try await searchSonglistsWithTotal(keyword, platform: platform, page: page, limit: limit).playlists
    }

    /// Plugin songlist search; nil when no plugin serves
    /// the platform or the plugin call failed (journaled),
    /// so the caller falls through to the built-in leg.
    private static func pluginSearchSonglists(keyword: String, page: Int, limit: Int,
                                              platform: LXCatalogPlatform)
        async throws -> (playlists: [LXPlaylistSummary], total: Int?)? {
        guard let plugin = await pluginPlatform(for: platform) else { return nil }
        do {
            let bridge = await pluginBridge(plugin)
            let result = try await plugin.search(
                keyword, kind: .playlists, limit: limit,
                offset: max(0, page - 1) * limit)
            return ((result.playlists ?? []).map {
                lxPlaylistSummary($0, bridge: bridge, platform: platform)
            }, (result.total ?? 0) > 0 ? result.total : nil)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logPluginFallback(platform: platform, surface: "searchPlaylists", error: error)
            return nil
        }
    }

    /// 歌单搜索 + 官方总量（build127）：网易云
    /// playlistCount、QQ meta.sum/soso totalnum；取不到 nil。
    static func searchSonglistsWithTotal(_ keyword: String, platform: LXCatalogPlatform,
                                         page: Int = 1, limit: Int = 30)
        async throws -> (playlists: [LXPlaylistSummary], total: Int?, hasMore: Bool) {
        if platform == .aggregate {
            // build132: four-leg aggregate via
            // AggregateSearchService; the empty-result
            // contract matches aggregate song search.
            let aggregateStartedAt = ContinuousClock.now
            let outcome = await AggregateSearchService.searchSonglists(
                keyword: keyword, page: page, limit: limit)
            SearchRequestLog.log(
                platform: "aggregate", keyword: keyword, type: "playlists",
                elapsedMS: SearchRequestLog.milliseconds(aggregateStartedAt.duration(to: ContinuousClock.now)),
                outcome: outcome.playlists.isEmpty && outcome.failures > 0
                    ? (outcome.rateLimited ? "405" : "unavailable") : "200",
                cacheState: "miss", gateWaitMS: 0, attempt: 0)
            if outcome.playlists.isEmpty, outcome.failures > 0 {
                if Task.isCancelled { throw CancellationError() }
                throw outcome.rateLimited ? LXCatalogError.rateLimited : LXCatalogError.unavailable
            }
            return (outcome.playlists, nil, outcome.hasMoreLegs)
        }

        let startedAt = ContinuousClock.now
        do {
            if let pluginResult = try await pluginSearchSonglists(
                keyword: keyword, page: page, limit: limit, platform: platform) {
                if platform == .wy {
                    SearchRequestLog.log(
                        platform: "wy", keyword: keyword, type: "playlists",
                        elapsedMS: SearchRequestLog.milliseconds(
                            startedAt.duration(to: ContinuousClock.now)),
                        outcome: "200", cacheState: "miss", gateWaitMS: 0, attempt: 0)
                }
                logSearchAttempt(platform: platform, keyword: keyword, type: "playlists",
                                 startedAt: startedAt, outcome: "200", attempt: 0)
                let hasMore = pluginResult.total.map { page * limit < $0 }
                    ?? (pluginResult.playlists.count >= limit)
                return (pluginResult.playlists, pluginResult.total, hasMore)
            }
            let result: (playlists: [LXPlaylistSummary], total: Int?)
            switch platform {
            case .tx: result = try await searchQQSonglistsWithTotal(keyword, page: page, limit: limit)
            case .wy:
                let searchResult = try await NeteaseAPI.search(
                    keyword, type: .playlists, limit: limit, offset: max(0, page - 1) * limit)
                result = ((searchResult.playlists ?? []).map {
                    LXPlaylistSummary(id: String($0.id), name: $0.name, coverURL: $0.coverURL,
                                      playCount: $0.playCount, trackCount: $0.trackCount,
                                      description: $0.copywriter, author: $0.creator?.nickname, source: .wy,
                                      sortTime: $0.updateTime)
                }, (searchResult.playlistCount ?? 0) > 0 ? searchResult.playlistCount : nil)
            case .kg:
                result = try await KugouCatalogClient.searchSonglists(
                    keyword: keyword, page: page, limit: limit)
            case .kw:
                result = try await KuwoCatalogClient.searchSonglists(
                    keyword: keyword, page: page, limit: limit)
            case .aggregate: throw LXCatalogError.unsupported
            }
            logSearchAttempt(platform: platform, keyword: keyword, type: "playlists",
                             startedAt: startedAt, outcome: "200", attempt: 0)
            let hasMore = result.total.map { page * limit < $0 }
                ?? (result.playlists.count >= limit)
            return (result.playlists, result.total, hasMore)
        } catch {
            logSearchAttempt(platform: platform, keyword: keyword, type: "playlists",
                             startedAt: startedAt,
                             outcome: SearchRequestLog.outcomeCode(for: error), attempt: 0)
            throw error
        }
    }

    /// Single-source songlist search for aggregate legs;
    /// the aggregate case itself returns empty so legs can
    /// never recurse into the aggregate path.
    static func searchSonglistsSingleSource(_ keyword: String, platform: LXCatalogPlatform,
                                            page: Int, limit: Int)
        async throws -> (playlists: [LXPlaylistSummary], total: Int?, hasMore: Bool) {
        guard platform != .aggregate else { return ([], nil, false) }
        return try await searchSonglistsWithTotal(keyword, platform: platform, page: page, limit: limit)
    }

    /// QQ's songlist search through the same gateway the web player uses (search_type 3).
    private static func searchQQSonglistsMusicu(_ keyword: String, page: Int, limit: Int)
        async -> (playlists: [LXPlaylistSummary], total: Int?) {
        let payload: [String: Any] = [
            "comm": ["ct": 19, "cv": 1859, "uin": "0"],
            "req": ["method": "DoSearchForQQMusicDesktop", "module": "music.search.SearchCgiService",
                    "param": ["grp": 1, "num_per_page": limit, "page_num": max(1, page), "query": keyword, "search_type": 3]]
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return ([], nil) }
        var request = URLRequest(url: URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg")!)
        // 与 QQ 单曲共用同一会话连接池（#97 提速，省一次
        // TLS 建连）；ephemeral 无磁盘缓存，不吃旧响应。
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpMethod = "POST"
        request.httpBody = body
        request.timeoutInterval = 20
        request.setValue("https://y.qq.com", forHTTPHeaderField: "Origin")
        request.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")
        guard let (data, _) = try? await session.data(for: request),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let req = root["req"] as? [String: Any],
              let payloadData = req["data"] as? [String: Any],
              let bodyObject = payloadData["body"] as? [String: Any],
              let songlist = bodyObject["songlist"] as? [String: Any],
              let items = songlist["list"] as? [[String: Any]] else { return ([], nil) }
        // 官方总量在 data.meta.sum。
        let meta = payloadData["meta"] as? [String: Any]
        let total = int(meta?["sum"])
        let playlists: [LXPlaylistSummary] = items.compactMap { item -> LXPlaylistSummary? in
            guard let id = text(item["dissid"]), !id.isEmpty else { return nil }
            let creator = (item["creator"] as? [String: Any])?["name"]
            return LXPlaylistSummary(id: id,
                                     name: firstText(item["dissname"], item["name"]) ?? "",
                                     coverURL: normalizedImageURL(firstText(item["imgurl"], item["logo"])),
                                     playCount: int(item["listennum"]) ?? 0,
                                     trackCount: int(item["song_count"]) ?? 0,
                                     description: firstText(item["introduction"], item["desc"]),
                                     author: firstText(creator, item["nickname"]), source: .tx,
                                     sortTime: playlistSortTime(item["modifytime"], item["createtime"]))
        }
        return (playlists, (total ?? 0) > 0 ? total : nil)
    }

    private static func searchQQSonglistsWithTotal(_ keyword: String, page: Int, limit: Int)
        async throws -> (playlists: [LXPlaylistSummary], total: Int?) {
        // 去掉 30 封顶（#97 分页）：页大小由上层分页控制。
        let limit = min(limit, 50)
        let modern = await searchQQSonglistsMusicu(keyword, page: page, limit: limit)
        if !modern.playlists.isEmpty { return modern }
        var components = URLComponents(string: "https://c.y.qq.com/soso/fcgi-bin/client_music_search_songlist")!
        components.queryItems = [
            URLQueryItem(name: "page_no", value: String(max(0, page - 1))),
            URLQueryItem(name: "num_per_page", value: String(limit)),
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "query", value: keyword),
            URLQueryItem(name: "remoteplace", value: "txt.yqq.playlist"),
        ]
        let root = try await fetchObject(components.url!, headers: [
            "Origin": "https://y.qq.com",
            "Referer": "https://y.qq.com/portal/search.html",
        ]) as? [String: Any]
        let items = dictionaryArray(root, keys: ["list", "playlist", "songlist", "data"])
        let playlists: [LXPlaylistSummary] = items.compactMap { item -> LXPlaylistSummary? in
            guard let id = text(item["dissid"]) else { return nil }
            return LXPlaylistSummary(id: id,
                                      name: firstText(item["dissname"], item["name"], item["title"]) ?? "",
                                      coverURL: normalizedImageURL(firstText(item["imgurl"], item["logo"], item["cover_url"])),
                                     playCount: int(item["listennum"]) ?? 0,
                                     trackCount: int(item["song_count"]) ?? 0,
                                     description: firstText(item["introduction"], item["desc"], item["description"]),
                                     author: firstText(item["creator"], item["nickname"]), source: .tx,
                                     sortTime: playlistSortTime(item["modifytime"], item["createtime"]))
        }
        // soso 回退路官方总量在 data.totalnum。
        let data = root?["data"] as? [String: Any]
        let total = firstInt(data?["totalnum"], data?["totalNum"], data?["total"],
                             root?["totalnum"], root?["total"])
        return (playlists, (total ?? 0) > 0 ? total : nil)
    }

    // MARK: - QQ dynamic cover (lock screen)

    /// Dynamic-cover video IDs for one QQ track. `portraitVID` feeds the
    /// 3:4 lock-screen variant, `squareVID` the 1:1 variant; either may
    /// be nil when QQ only published one shape. `songVSCount` and
    /// `albumChecked` describe how conclusive a nil result is, for
    /// diagnostics.
    struct QQDynamicCoverVIDs {
        let portraitVID: String?
        let squareVID: String?
        let albumMid: String?
        let songVSCount: Int
        let albumChecked: Bool
        /// Non-empty `vs` indices on the song detail, for diagnostics:
        /// distinguishes "vs truly empty" from "vs carries VIDs at
        /// indices this chain does not read".
        let vsNonEmptyIndices: [Int]
        /// Where each VID came from ("歌曲级 vs[25]", "专辑级
        /// dynamicCoverVid", …), for the per-track decision log.
        let portraitSource: String?
        let squareSource: String?
        /// How the album MID was located ("曲目元数据" / "歌曲详情" /
        /// "数字ID反查" / "未定位").
        let albumMidSource: String
        /// Whether the song-level detail was actually read. A
        /// detail failure that fell through to the album level
        /// leaves this false, so the caller never records a
        /// definitive song-level "no cover" verdict (F4).
        let songChecked: Bool
        /// Where the effective songmid came from ("曲目元数据" /
        /// "数字ID反查"), for the per-track decision log.
        let songMidSource: String
    }

    /// A QQ dynamic-cover lookup failure pinned to the stage that
    /// failed, so the diagnostic log can tell "song detail rejected"
    /// apart from "album detail rejected" instead of one generic
    /// unrecognizable-response message.
    struct QQDynamicCoverLookupError: LocalizedError {
        let stage: String
        let code: Int?
        var detail: String? = nil

        var errorDescription: String? {
            "QQ \(stage)查询失败" + (code.map { "（code \($0)）" } ?? "")
                + (detail.map { "：\($0)" } ?? "")
        }
    }

    /// Resolves a QQ track's dynamic-cover VIDs. The song-level lookup
    /// (`vs[25]` full-size / `vs[10]` square) wins over the album-level
    /// one (`dynamicCoverVid` / `headVideoVid`) per variant; the album
    /// lookup only fills variants the song level left empty, and is
    /// skipped entirely when `includeAlbum` is false (album negative
    /// cache). Throws when a request fails — or when the album could
    /// not be located at all — so callers can tell "lookup failed /
    /// inconclusive" apart from a definitive "no dynamic cover" (both
    /// VIDs nil) and never negative-cache an inconclusive answer.
    /// Anonymous: no QQ login state is involved.
    /// Stage 3: the dynamic-cover chain stays built-in
    /// (the plugin protocol has no dynamic-cover surface);
    /// only its QQ candidate search routes through
    /// `searchOnceWithTotal`, whose tx leg is plugin-served
    /// when the QQ plugin is enabled. VID and video-URL
    /// lookups below remain host QQ endpoints.
    static func qqDynamicCoverVIDs(songMid: String, songID: Int, albumMid: String?,
                                   includeAlbum: Bool) async throws -> QQDynamicCoverVIDs {
        var portrait: String?
        var square: String?
        var portraitSource: String?
        var squareSource: String?
        var resolvedAlbumMid = firstText(albumMid)
        var albumMidSource = resolvedAlbumMid == nil ? "未定位" : "曲目元数据"
        var songVSCount = 0
        var vsNonEmptyIndices: [Int] = []
        var albumChecked = false
        var songChecked = false
        var songMidSource = "曲目元数据"

        // F4: a purely numeric songMid is a polluted key (the
        // catalogue row carried no mid, so the numeric id was
        // stored in its place). Reverse-lookup the true songmid
        // by numeric id before querying the detail endpoint —
        // querying with the numeric id fails track_info every
        // play and the cover never resolves.
        var effectiveSongMid = songMid
        // A numeric songMid is by construction the track's own
        // QQ numeric id (qqTracks / track(from:) store it only
        // when no mid exists), so it outranks the caller's
        // songID — for an aggregate alternate the caller's id
        // is the representative's (possibly another platform's)
        // id, and reverse-looking that up could resolve a
        // different song's cover (P1).
        let songMidIsNumeric = !songMid.isEmpty && songMid.allSatisfy(\.isNumber)
        let numericSongID = songMidIsNumeric ? (Int(songMid) ?? songID) : songID
        if songMidIsNumeric, numericSongID > 0,
           let info = try? await qqTrackInfoByID(songID: numericSongID) {
            if let trueMid = info.songMid {
                effectiveSongMid = trueMid
                songMidSource = "数字ID反查"
            }
            if resolvedAlbumMid == nil, let foundAlbum = info.albumMid {
                resolvedAlbumMid = foundAlbum
                albumMidSource = "数字ID反查"
            }
        }

        // Song level first: it is the cover published for this exact
        // song. The detail payload carries the track under
        // `track_info` (verified against the live endpoint 2026-12-13:
        // `data.track_info.vs[25]` is the portrait VID, `vs[10]` the
        // square one, and `track_info.album.mid` the album MID); the
        // older `songList` shape is kept as a fallback. A detail
        // failure (transport, missing track_info, drifted vs) no
        // longer aborts the whole lookup when the album is known:
        // the album level still gets its chance, and the result
        // stays inconclusive at song level (F4).
        var detailError: Error?
        var trackInfo: [String: Any]?
        do {
            let songData = try await qqMusicuData(
                module: "music.pf_song_detail_svr", method: "get_song_detail_yqq",
                param: ["song_mid": effectiveSongMid, "songMid": effectiveSongMid], stage: "歌曲详情")
            trackInfo = (songData?["track_info"] as? [String: Any])
                ?? (songData?["songList"] as? [[String: Any]])?.first
            if trackInfo == nil {
                throw QQDynamicCoverLookupError(stage: "歌曲详情", code: nil)
            }
            // A missing or non-array `vs` is the same class of schema
            // drift as a missing track_info: inconclusive, never proof
            // of "no dynamic cover".
            guard trackInfo?["vs"] is [Any] else {
                throw QQDynamicCoverLookupError(stage: "歌曲详情", code: nil,
                                                detail: "vs 字段缺失或形态不识别")
            }
        } catch {
            detailError = error
            trackInfo = nil
        }
        if let trackInfo {
            songChecked = true
            let vs = qqVideoIDList(trackInfo["vs"])
            songVSCount = vs.count
            vsNonEmptyIndices = vs.enumerated().compactMap { index, vid in
                (vid?.isEmpty == false) ? index : nil
            }
            if vs.indices.contains(25), let vid = vs[25], !vid.isEmpty {
                portrait = vid
                portraitSource = "歌曲级 vs[25]"
            }
            if vs.indices.contains(10), let vid = vs[10], !vid.isEmpty {
                square = vid
                squareSource = "歌曲级 vs[10]"
            }
            if resolvedAlbumMid == nil {
                let album = trackInfo["album"] as? [String: Any]
                resolvedAlbumMid = firstText(album?["mid"], album?["album_mid"], trackInfo["albummid"])
                if resolvedAlbumMid != nil { albumMidSource = "歌曲详情" }
            }
        } else if resolvedAlbumMid == nil, numericSongID > 0 {
            // Detail failed and the album is still unknown: one
            // reverse lookup by numeric id may still locate it.
            if let info = try? await qqTrackInfoByID(songID: numericSongID),
               let foundAlbum = info.albumMid {
                resolvedAlbumMid = foundAlbum
                albumMidSource = "数字ID反查"
            }
        }

        if includeAlbum, portrait == nil || square == nil {
            if resolvedAlbumMid == nil, numericSongID > 0 {
                // The reverse lookup answers req code 103901 under the
                // anonymous profile (verified live 2026-12-13); treat
                // its failure as "album unknown", never as a lookup
                // failure that discards song-level results.
                resolvedAlbumMid = (try? await qqTrackInfoByID(songID: numericSongID))?.albumMid
                if resolvedAlbumMid != nil { albumMidSource = "数字ID反查" }
            }
            if let albumMid = resolvedAlbumMid {
                do {
                    let albumData = try await qqMusicuData(
                        module: "music.musichallAlbum.AlbumInfoServer", method: "GetAlbumDetail",
                        param: ["albumMid": albumMid], stage: "专辑详情")
                    guard let basic = albumData?["basicInfo"] as? [String: Any] else {
                        throw QQDynamicCoverLookupError(stage: "专辑详情", code: nil)
                    }
                    albumChecked = true
                    if portrait == nil {
                        if let vid = qqVIDText(basic["dynamicCoverVid"]) {
                            portrait = vid
                            portraitSource = "专辑级 dynamicCoverVid"
                        } else if let vid = qqHeadMediaVID(basic["headMediaList"], excluding: square) {
                            portrait = vid
                            portraitSource = "专辑级 headMediaList"
                        }
                    }
                    if square == nil {
                        if let vid = qqVIDText(basic["headVideoVid"]) {
                            square = vid
                            squareSource = "专辑级 headVideoVid"
                        } else if let vid = qqHeadMediaVID(basic["headMediaList"], excluding: portrait) {
                            square = vid
                            squareSource = "专辑级 headMediaList"
                        }
                    }
                } catch {
                    // Keep any song-level VID already found; only a
                    // fully empty result stays inconclusive.
                    if portrait == nil && square == nil { throw error }
                }
            } else if portrait == nil && square == nil {
                // Album unknown and nothing found: surface the
                // song-detail failure when there was one (the
                // lookup is inconclusive either way).
                if let detailError { throw detailError }
                throw QQDynamicCoverLookupError(stage: "专辑定位", code: nil)
            }
        } else if !songChecked, portrait == nil, square == nil, let detailError {
            // Album level skipped by the caller's negative cache
            // and the song detail failed: inconclusive.
            throw detailError
        }

        // `vs` carries VIDs but neither cover slot (25/10) is among
        // them. When the album was located and checked (or is
        // negative-cached by the caller), both levels were read
        // conclusively: the song simply has no dynamic cover
        // published in the cover slots, so return the empty
        // verdict and let the caller cache it. Only when the
        // album could not be located at all is the answer
        // inconclusive — throw then, so no wrong "no cover"
        // verdict is cached. The non-empty indices ride along
        // for the diagnostic log either way.
        if portrait == nil, square == nil, !vsNonEmptyIndices.isEmpty,
           resolvedAlbumMid == nil {
            throw QQDynamicCoverLookupError(
                stage: "歌曲详情", code: nil,
                detail: "vs 非空下标 \(vsNonEmptyIndices)，但 25/10 槽位为空且专辑未定位")
        }

        return QQDynamicCoverVIDs(portraitVID: portrait, squareVID: square,
                                  albumMid: resolvedAlbumMid,
                                  songVSCount: songVSCount,
                                  albumChecked: albumChecked,
                                  vsNonEmptyIndices: vsNonEmptyIndices,
                                  portraitSource: portraitSource,
                                  squareSource: squareSource,
                                  albumMidSource: albumMidSource,
                                  songChecked: songChecked,
                                  songMidSource: songMidSource)
    }

    /// Resolves a dynamic-cover VID to downloadable MP4 URL
    /// candidates: every `code == 0` tier that fits `maxBytes`
    /// (tiers without a reported size are accepted and left to the
    /// download cap), highest `filetype` first, and within a tier
    /// every address element in order. Returning all candidates lets
    /// the caller fall through to the next address when a download
    /// fails (expired signature, dead CDN node) instead of abandoning
    /// the cover. Empty when no tier is usable; throws only when the
    /// lookup request itself fails.
    static func qqDynamicCoverURLs(vid: String, maxBytes: Int64) async throws -> [URL] {
        guard !vid.isEmpty else { return [] }
        let data = try await qqMusicuData(
            module: "music.stream.MvUrlProxy", method: "GetMvUrls",
            param: ["vids": [vid], "request_type": 10003, "addrtype": 3, "format": 264],
            stage: "封面视频地址")
        guard let entry = data?[vid] as? [String: Any],
              let tiers = entry["mp4"] as? [[String: Any]] else { return [] }
        let usable = tiers
            .filter { int($0["code"]) == 0 }
            .sorted { (int($0["filetype"]) ?? 0) > (int($1["filetype"]) ?? 0) }
        var candidates: [URL] = []
        for tier in usable {
            if let size = qqTierSize(tier), size > maxBytes { continue }
            for key in ["freeflow_url", "url", "comm_url"] {
                collectTierURLs(tier[key], into: &candidates)
            }
        }
        return candidates
    }

    /// Collects every usable URL string among `GetMvUrls` tier
    /// fields. The endpoint returns each address field as an array
    /// of strings (verified live 2026-12-13: `freeflow_url` is
    /// `["https://…"]`); dictionaries carrying the URL under a
    /// url-ish key and one level of nesting are unwrapped too.
    private static func collectTierURLs(_ value: Any?, into urls: inout [URL]) {
        switch value {
        case let raw as String:
            if let url = normalizedImageURL(raw).flatMap(URL.init(string:)) {
                urls.append(url)
            }
        case let list as [Any]:
            for item in list { collectTierURLs(item, into: &urls) }
        case let dict as [String: Any]:
            for key in ["url", "freeflow_url", "comm_url", "src"] {
                collectTierURLs(dict[key], into: &urls)
            }
        default:
            break
        }
    }

    /// One anonymous musicu.fcg call for the dynamic-cover chain. The
    /// cover endpoints answer the `ct: 24` client profile; the envelope
    /// and headers otherwise match the catalogue's other QQ calls.
    /// Returns the `data` object, or nil when the call succeeded with an
    /// empty payload; throws a stage-pinned
    /// `QQDynamicCoverLookupError` (with the business code when QQ
    /// sent one) on transport or business failure.
    private static func qqMusicuData(module: String, method: String,
                                     param: [String: Any],
                                     stage: String) async throws -> [String: Any]? {
        do {
            return try await qqMusicuDataOnce(module: module, method: method,
                                              param: param, stage: stage)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as QQDynamicCoverLookupError where error.code != nil {
            // A business rejection is an answer, not a transient
            // failure; retrying the identical request cannot help.
            throw error
        } catch {
            // One retry for transport-level transients (timeout, lost
            // connection, HTTP 5xx) so a single network hiccup does
            // not cost the cover for this play.
            try await Task.sleep(nanoseconds: 800_000_000)
            return try await qqMusicuDataOnce(module: module, method: method,
                                              param: param, stage: stage)
        }
    }

    private static func qqMusicuDataOnce(module: String, method: String,
                                         param: [String: Any],
                                         stage: String) async throws -> [String: Any]? {
        let payload: [String: Any] = [
            "comm": ["ct": 24, "cv": 1859, "uin": "0"],
            "req": ["module": module, "method": method, "param": param],
        ]
        let body = try JSONSerialization.data(withJSONObject: payload)
        var request = URLRequest(url: URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg")!)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpMethod = "POST"
        request.httpBody = body
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("https://y.qq.com", forHTTPHeaderField: "Origin")
        request.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        request.setValue(browserUserAgent, forHTTPHeaderField: "User-Agent")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw QQDynamicCoverLookupError(stage: stage, code: nil,
                                            detail: "网络请求失败")
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            throw QQDynamicCoverLookupError(stage: stage, code: nil,
                                            detail: "HTTP \(status)")
        }
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw QQDynamicCoverLookupError(stage: stage, code: nil,
                                            detail: "响应不是 JSON 对象")
        }
        if let code = int(root["code"]), code != 0 {
            throw QQDynamicCoverLookupError(stage: stage, code: code)
        }
        guard let req = (root["req"] as? [String: Any]) ?? (root["req_1"] as? [String: Any]) else {
            throw QQDynamicCoverLookupError(stage: stage, code: nil)
        }
        if let code = int(req["code"]), code != 0 {
            throw QQDynamicCoverLookupError(stage: stage, code: code)
        }
        // A present but non-object `data` is schema drift, not an
        // empty answer: throw so no caller mistakes it for "no
        // cover". Absent or null data stays a plain nil.
        if let rawData = req["data"], !(rawData is NSNull), !(rawData is [String: Any]) {
            throw QQDynamicCoverLookupError(stage: stage, code: nil,
                                            detail: "data 形态不识别")
        }
        return req["data"] as? [String: Any]
    }

    /// Reverse-looks-up a QQ track's true songmid and album MID
    /// from the numeric song id (F4): catalogue rows without a
    /// mid stored the numeric id as songmid, which the detail
    /// endpoint rejects. One CgiGetTrackInfo call answers both.
    private static func qqTrackInfoByID(songID: Int) async throws -> (songMid: String?, albumMid: String?)? {
        let data = try await qqMusicuData(
            module: "music.trackInfo.UniformRuleCtrl", method: "CgiGetTrackInfo",
            param: ["ids": [songID]], stage: "专辑定位")
        let tracks = (data?["tracks"] as? [[String: Any]]) ?? []
        guard let track = tracks.first else { return nil }
        let album = track["album"] as? [String: Any]
        return (songMid: firstText(track["mid"], track["songmid"], track["song_mid"]),
                albumMid: firstText(album?["mid"], album?["album_mid"], track["albummid"]))
    }

    /// The song detail `vs` list mixes VID strings with empty slots (and
    /// occasionally objects); keep positions intact so index 25 / 10
    /// keep their meaning.
    private static func qqVideoIDList(_ value: Any?) -> [String?] {
        guard let list = value as? [Any] else { return [] }
        return list.map { qqVIDText($0) }
    }

    /// Extracts a VID from the shapes QQ uses for cover fields: a
    /// plain string, a dictionary carrying it under a vid-ish key,
    /// or an array whose first usable element holds it. Unlike the
    /// generic `text` helper this never concatenates dictionary
    /// values, which would fabricate a garbage VID.
    private static func qqVIDText(_ value: Any?) -> String? {
        switch value {
        case let raw as String:
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        case let dict as [String: Any]:
            for key in ["vid", "id", "videoVid", "v_id"] {
                if let vid = qqVIDText(dict[key]) { return vid }
            }
            return nil
        case let list as [Any]:
            for item in list {
                if let vid = qqVIDText(item) { return vid }
            }
            return nil
        default:
            return nil
        }
    }

    private static func qqHeadMediaVID(_ value: Any?, excluding excluded: String?) -> String? {
        guard let list = value as? [[String: Any]] else { return nil }
        for item in list {
            if let vid = qqVIDText(item), vid != excluded { return vid }
        }
        return nil
    }

    private static func qqTierSize(_ tier: [String: Any]) -> Int64? {
        guard let size = firstInt(tier["fileSize"], tier["size"], tier["filesize"]),
              size > 0 else { return nil }
        return Int64(size)
    }

    // MARK: - Hot search

    static func hotKeywords(platform: LXCatalogPlatform) async throws -> [String] {
        if platform == .aggregate {
            let results = await withTaskGroup(of: [String].self, returning: [[String]].self) { group in
                for item in LXCatalogPlatform.catalogueCases where item != .aggregate {
                    group.addTask { (try? await hotKeywords(platform: item)) ?? [] }
                }
                var all: [[String]] = []
                for await result in group { all.append(result) }
                return all
            }
            var seen = Set<String>()
            return results.flatMap { $0 }.filter { seen.insert($0.lowercased()).inserted }
        }

        if let plugin = await pluginPlatform(for: platform) {
            do {
                let suggestions = try await plugin.searchSuggestions("", limit: 30)
                if !suggestions.isEmpty { return suggestions }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logPluginFallback(platform: platform, surface: "searchSuggestions", error: error)
            }
        }

        switch platform {
        case .tx:
            let request: [String: Any] = [
                "comm": ["ct": "19", "cv": "1803", "tmeAppID": "qqmusic", "uin": "0"],
                "hotkey": ["method": "GetHotkeyForQQMusicPC", "module": "tencent_musicsoso_hotkey.HotkeyService", "param": ["search_id": "", "uin": 0]],
            ]
            let body = try JSONSerialization.data(withJSONObject: request)
            let root = try await fetchObject(URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg")!, method: "POST", body: body,
                                              headers: ["Content-Type": "application/json", "Referer": "https://y.qq.com/portal/player.html"]) as? [String: Any]
            let hotkey = (root?["hotkey"] as? [String: Any])?["data"] as? [String: Any]
            return (hotkey?["vec_hotkey"] as? [[String: Any]])?.compactMap { text($0["query"]) } ?? []
        case .wy:
            let result = try await NeteaseAPI.searchDefaultKeyword()
            return result.map { [$0] } ?? []
        case .kg, .kw:
            // Search-only sources expose no hot-keyword
            // endpoint in this build; the hot section keeps
            // its NetEase/QQ switcher scope.
            return []
        case .aggregate: throw LXCatalogError.unsupported
        }
    }

    // MARK: - Songlist details

    static func playlistDetail(source: LXCatalogPlatform, id: String) async throws -> LXPlaylistDetail {
        if id.hasPrefix("top:") { return try await toplistDetail(source: source, id: String(id.dropFirst(4))) }
        if let plugin = await pluginPlatform(for: source) {
            do {
                let bridge = await pluginBridge(plugin)
                let content = try await plugin.playlistDetail(
                    id: pluginPlaylistIntID(id, bridge: bridge))
                let detail = content.detail
                guard !detail.tracks.isEmpty else { throw LXCatalogError.invalidResponse }
                var tracks = pluginTracks(detail.tracks, platform: source)
                var coverURL = detail.coverImgUrl
                var name = detail.name
                // QQ plugin truncation guard (fix166): the
                // plugin's first getcdinfo page can come
                // back short of the playlist's real total
                // (its paging assumes a 300-song first page
                // the endpoint does not promise), and its
                // echoed playlist can lack the cover. When
                // the plugin answer is short or coverless,
                // the built-in QQ detail (song_num=1000,
                // dirinfo cover) completes it; equal counts
                // keep the plugin tracks with their
                // plugin_data intact.
                if source == .tx,
                   detail.trackCount > detail.tracks.count || coverURL == nil || name.isEmpty,
                   let builtin = try? await qqPlaylistDetail(id: id) {
                    if builtin.tracks.count > tracks.count {
                        tracks = builtin.tracks
                    }
                    if coverURL == nil { coverURL = builtin.coverURL }
                    if name.isEmpty { name = builtin.name }
                }
                if coverURL == nil { coverURL = tracks.first?.album.picUrl }
                return LXPlaylistDetail(
                    id: id,
                    name: name.isEmpty && source == .tx ? "QQ 音乐歌单" : name,
                    coverURL: coverURL,
                    description: detail.description,
                    author: detail.creator?.nickname,
                    playCount: detail.playCount,
                    tracks: tracks,
                    source: source)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logPluginFallback(platform: source, surface: "playlistDetail", error: error)
            }
        }
        switch source {
        case .wy:
            guard let neteaseID = Int(id) else { throw LXCatalogError.invalidResponse }
            let response = try await NeteaseAPI.playlistDetail(id: neteaseID)
            var tracks = response.playlist.tracks
            if tracks.isEmpty {
                tracks = (try? await NeteaseAPI.songDetails(ids: response.playlist.trackIds.map(\.id))).map { $0.songs } ?? []
            }
            return LXPlaylistDetail(id: id, name: response.playlist.name,
                                    coverURL: response.playlist.coverImgUrl,
                                    description: response.playlist.description,
                                    author: response.playlist.creator?.nickname,
                                    playCount: response.playlist.playCount,
                                    tracks: tracks.map { $0.withSource("wy") }, source: .wy)
        case .tx:
            let url = URL(string: "https://c.y.qq.com/qzone/fcg-bin/fcg_ucc_getcdinfo_byids_cp.fcg?type=1&json=1&utf8=1&onlysong=0&new_format=1&disstid=\(id)&loginUin=0&hostUin=0&format=json&inCharset=utf8&outCharset=utf-8&notice=0&platform=yqq.json&needNewCode=0")!
            let root = try await fetchObject(url, headers: [
                "Origin": "https://y.qq.com",
                "Referer": "https://y.qq.com/n/yqq/playsquare/\(id).html",
            ]) as? [String: Any]
            let cd = dictionaryArray(root, keys: ["cdlist", "playlist"]).first
            let rawTracks = dictionaryArray(cd, keys: ["songlist", "songList", "tracks", "list"])
            // Newer QQ playlists (ids starting 709...) answer this old endpoint with "blacklist uin" and no songs:
            // ask the newer one instead of reporting an unreadable result.
            guard !rawTracks.isEmpty else { return try await qqPlaylistDetail(id: id) }
            let tracks = rawTracks.compactMap { track(from: $0, source: .tx) }
            guard !tracks.isEmpty else { return try await qqPlaylistDetail(id: id) }
            return LXPlaylistDetail(id: id, name: text(cd?["dissname"]) ?? "QQ 音乐歌单",
                                    coverURL: normalizedImageURL(text(cd?["logo"])), description: text(cd?["desc"]),
                                    author: text(cd?["nickname"]), playCount: int(cd?["visitnum"]) ?? 0,
                                    tracks: tracks, source: .tx)
        case .kg:
            return try await KugouCatalogClient.playlistTracks(id: id)
        case .kw:
            return try await KuwoCatalogClient.playlistTracks(id: id)
        case .aggregate: throw LXCatalogError.unsupported
        }
    }

    /// Normalises a provider song dictionary into a Track (used for account playlists).
    static func parseTrack(_ item: [String: Any], source: LXCatalogPlatform) -> Track? {
        track(from: item, source: source)
    }

    private static func track(from item: [String: Any], source: LXCatalogPlatform) -> Track? {
        let nestedAlbum = item["album"] as? [String: Any]
        let nestedFile = item["file"] as? [String: Any]
        let rawID: String?
        let name: String
        let artistText: String?
        let albumID: Int
        let albumName: String
        let durationValue: Any?
        let albumImageURL: String?
        var metadata: [String: String] = [:]
        // 带平台原生歌手 ID 的歌手引用（QQ mid）；
        // 为空时退回按名字拆分的老路。
        var resolvedArtists: [ArtistRef] = []

        switch source {
        case .tx:
            rawID = text(item["mid"]) ?? text(item["songmid"]) ?? text(item["id"])
            name = text(item["title"]) ?? text(item["name"]) ?? ""
            artistText = text(item["singer"]) ?? text(item["singername"])
            albumID = int(nestedAlbum?["id"]) ?? int(nestedAlbum?["mid"]) ?? 0
            albumName = text(nestedAlbum?["name"]) ?? text(item["albumname"]) ?? ""
            durationValue = item["interval"] ?? item["duration"]
            let albumMid = text(nestedAlbum?["mid"]) ?? ""
            albumImageURL = albumMid.isEmpty ? nil
                : normalizedImageURL("https://y.gtimg.cn/music/photo_new/T002R500x500M000\(albumMid).jpg")
            if let rawID { metadata["songmid"] = rawID }
            if let id = text(item["id"]) { metadata["id"] = id }
            // 官方收藏歌曲写入需要歌曲 type，随歌曲带走。
            if let songType = int(item["type"]) { metadata["songType"] = String(songType) }
            metadata["strMediaMid"] = text(nestedFile?["media_mid"]) ?? ""
            if metadata["strMediaMid"]?.isEmpty == true {
                metadata["strMediaMid"] = text(item["media_mid"]) ?? ""
            }
            metadata["albumMid"] = albumMid
            metadata["albumId"] = albumMid
            addQualityMetadata(&metadata, from: item, source: source)
            if let albumImageURL { metadata["coverURL"] = albumImageURL }
            // singer 是歌手对象数组时按对象解析（带 mid）；老接口
            // 给纯文本时 qqArtists 内部退回按名字拆分。
            resolvedArtists = qqArtists(item["singer"] ?? item["singers"] ?? item["artist"])
            if let singerMid = resolvedArtists.compactMap(\.providerID).first,
               !singerMid.isEmpty {
                metadata["singerMid"] = singerMid
            }
        case .aggregate, .wy, .kg, .kw:
            // Search-only clients build Track values
            // themselves; this dictionary normalizer only
            // serves the QQ account-playlist shapes.
            return nil
        }

        guard let rawID, !rawID.isEmpty else { return nil }
        // `hashValue` is randomized by Swift for every process. It cannot be
        // used as a queue identity: a persisted item would change IDs
        // after relaunch and could be resolved as another song. Keep numeric
        // provider ids, otherwise derive a stable positive FNV-1a value.
        let numericID = Int(rawID) ?? stableNumericID(rawID)
        guard numericID > 0 else { return nil }
        return Track(id: numericID, name: name,
                     artists: resolvedArtists.isEmpty ? artists(from: artistText) : resolvedArtists,
                     album: AlbumRef(id: albumID, name: albumName, picUrl: albumImageURL),
                     durationMS: seconds(durationValue) * 1000,
                     source: source.sourceID, sourceMetadata: metadata)
    }

    private static func stableNumericID(_ value: String) -> Int {
        var hash: UInt64 = 14695981039346656037
        for byte in value.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        return Int(hash & 0x3fff_ffff_ffff_ffff) + 1
    }

    private static func firstCapture(_ pattern: String, in text: String) -> String? {
        guard let expression = try? NSRegularExpression(pattern: pattern),
              let match = expression.firstMatch(in: text, range: NSRange(location: 0, length: text.utf16.count)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }
}

// MARK: - Official toplists

extension LXCatalogService {
    /// Each platform's own chart list (QQ 巅峰榜, 网易云榜单). Ids are prefixed with `top:` so
    /// `playlistDetail` can tell them from ordinary playlists.
    /// 官方榜单列表。`fresh`（下拉刷新）时绕过各平台榜单列表
    /// 缓存真发请求；榜单歌曲在详情/预览时实时拉取。榜单列表
    /// 本身更新慢，刷新后列表不变属官方行为。
    static func officialToplists(platform: LXCatalogPlatform, fresh: Bool = false) async -> [LXPlaylistSummary] {
        let result = await fetchOfficialToplists(platform: platform, fresh: fresh)
        logSection(platform, page: "推荐/发现", section: "官方排行榜",
                   endpoint: toplistEndpoint(platform), count: result.count)
        return result
    }

    private static func toplistEndpoint(_ platform: LXCatalogPlatform) -> String {
        switch platform {
        case .wy: return "/api/toplist"
        case .tx: return "musicToplist.ToplistInfoServer/GetAll"
        case .kg, .kw, .aggregate: return "-"
        }
    }

    private static func fetchOfficialToplists(platform: LXCatalogPlatform, fresh: Bool) async -> [LXPlaylistSummary] {
        if let plugin = await pluginPlatform(for: platform) {
            do {
                let bridge = await pluginBridge(plugin)
                let charts = try await plugin.toplists()
                if !charts.isEmpty {
                    return charts.map { summary in
                        var mapped = lxPlaylistSummary(summary, bridge: bridge, platform: platform)
                        if platform == .tx {
                            // QQ chart ids route through the
                            // top: prefix into toplistDetail,
                            // same as the built-in chart list.
                            mapped = LXPlaylistSummary(
                                id: "top:\(mapped.id)", name: mapped.name,
                                coverURL: mapped.coverURL, playCount: mapped.playCount,
                                trackCount: mapped.trackCount, description: mapped.description,
                                author: mapped.author, source: .tx, sortTime: mapped.sortTime)
                        }
                        return mapped
                    }
                }
            } catch is CancellationError {
                return []
            } catch {
                logPluginFallback(platform: platform, surface: "toplists", error: error)
            }
        }
        switch platform {
        case .wy:
            let lists = (try? await NeteaseAPI.toplists(bypassCache: fresh)) ?? []
            return lists.map {
                LXPlaylistSummary(id: String($0.id), name: $0.name, coverURL: $0.coverImgUrl, playCount: $0.playCount,
                                  trackCount: 0, description: $0.updateFrequency, author: nil, source: .wy)
            }
        case .tx:
            let body = try? JSONSerialization.data(withJSONObject: [
                "comm": ["ct": 24, "cv": 0],
                "toplist": ["module": "musicToplist.ToplistInfoServer", "method": "GetAll", "param": [String: Any]()],
            ] as [String: Any])
            guard let root = try? await fetchObject(URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg")!, method: "POST",
                                                    body: body, headers: ["Content-Type": "application/json",
                                                                          "Referer": "https://y.qq.com/"]) as? [String: Any],
                  let groups = ((root["toplist"] as? [String: Any])?["data"] as? [String: Any])?["group"] as? [[String: Any]]
            else { return [] }
            return groups.flatMap { $0["toplist"] as? [[String: Any]] ?? [] }.compactMap { item in
                guard let id = firstInt(item["topId"]), let title = text(item["title"]), !title.isEmpty else { return nil }
                return LXPlaylistSummary(id: "top:\(id)", name: title,
                                         coverURL: normalizedImageURL(firstText(item["headPicUrl"], item["frontPicUrl"])),
                                         playCount: int(item["listenNum"]) ?? 0, trackCount: 0,
                                         description: text(item["updateTips"]), author: nil, source: .tx,
                                         sortTime: playlistSortTime(item["updateTime"]))
            }
        case .kg, .kw, .aggregate:
            return []
        }
    }

    /// Songs of one official chart (`id` without the `top:` prefix).
    static func toplistDetail(source: LXCatalogPlatform, id: String) async throws -> LXPlaylistDetail {
        if source == .tx, let plugin = await pluginPlatform(for: source) {
            do {
                let bridge = await pluginBridge(plugin)
                let chartID = pluginPlaylistIntID(id, bridge: bridge)
                let detail = try await plugin.playlistDetail(id: chartID).detail
                if !detail.tracks.isEmpty {
                    return LXPlaylistDetail(
                        id: "top:\(id)",
                        name: detail.name.isEmpty ? "QQ 音乐榜单" : detail.name,
                        coverURL: detail.coverImgUrl,
                        description: detail.description, author: nil,
                        playCount: detail.playCount,
                        tracks: pluginTracks(detail.tracks, platform: .tx), source: .tx)
                }
                if let preview = try await plugin.toplistPreview(id: chartID),
                   !preview.songs.isEmpty {
                    return LXPlaylistDetail(
                        id: "top:\(id)", name: "QQ 音乐榜单",
                        coverURL: preview.songs.first?.album.picUrl,
                        description: nil, author: nil, playCount: 0,
                        tracks: pluginTracks(preview.songs, platform: .tx), source: .tx)
                }
                throw LXCatalogError.invalidResponse
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logPluginFallback(platform: source, surface: "toplistDetail", error: error)
            }
        }
        switch source {
        case .tx:
            guard let topID = Int(id) else { throw LXCatalogError.invalidResponse }
            let body = try JSONSerialization.data(withJSONObject: [
                "comm": ["ct": 24, "cv": 0],
                "detail": ["module": "musicToplist.ToplistInfoServer", "method": "GetDetail",
                           "param": ["topId": topID, "offset": 0, "num": 100, "period": ""] as [String: Any]],
            ] as [String: Any])
            let root = try await fetchObject(URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg")!, method: "POST", body: body,
                                             headers: ["Content-Type": "application/json", "Referer": "https://y.qq.com/"]) as? [String: Any]
            let data = ((root?["detail"] as? [String: Any])?["data"] as? [String: Any])
            let songs = data?["songInfoList"] as? [[String: Any]] ?? []
            let tracks = qqTracks(from: ["songlist": songs])
            guard !tracks.isEmpty else { throw LXCatalogError.invalidResponse }
            let inner = data?["data"] as? [String: Any]
            return LXPlaylistDetail(id: "top:\(id)", name: firstText(inner?["title"], data?["title"]) ?? "QQ 音乐榜单",
                                    coverURL: normalizedImageURL(firstText(inner?["headPicUrl"], inner?["frontPicUrl"], data?["headPicUrl"])),
                                    description: firstText(inner?["intro"], inner?["titleDetail"]), author: nil,
                                    playCount: int(inner?["listenNum"]) ?? 0, tracks: tracks, source: .tx)
        case .wy, .kg, .kw, .aggregate:
            throw LXCatalogError.unsupported
        }
    }

    // MARK: - 歌手 ID 解析 / 新碟 / 热门歌手（推荐页与关注同步用）

    struct LXAlbumSummary: Identifiable, Hashable, Sendable {
        let id: String
        let name: String
        let coverURL: String?
        let artistName: String
        let source: LXCatalogPlatform
    }

    struct LXArtistSummary: Identifiable, Hashable, Sendable {
        let id: String
        let name: String
        let avatarURL: String?
        let source: LXCatalogPlatform
    }

    /// 歌手专辑条目（#97 歌手页专辑/EP 与单曲分区、搜索
    /// 专辑真搜索共用）。songCount 为列表接口返回的曲目
    /// 数字段，仅供 EP/单曲分区归类参考；卡面显示的
    /// 曲目数走 albumSongCount 官方解析（build128），
    /// 不以此字段冒充真实总数。
    struct LXArtistAlbum: Identifiable, Hashable, Sendable {
        let id: String
        let name: String
        let coverURL: String?
        let songCount: Int?
        let artistName: String
        let source: LXCatalogPlatform
        /// 平台专辑类型文案（如 QQ album_type）；EP/单曲
        /// 分区优先按文案判，取不到再按曲目数判。
        var typeText: String? = nil

        var isEPOrSingle: Bool {
            if let typeText, !typeText.isEmpty {
                let lowered = typeText.lowercased()
                if lowered.contains("ep") || lowered.contains("single")
                    || typeText.contains("单曲") {
                    return true
                }
                return false
            }
            return (songCount ?? 2) <= 1
        }
    }

    /// Resolves a singer name to the platform's official artist id
    /// (QQ singermid / NetEase numeric id). Routes, in order: the
    /// platform's official singer
    /// search, then the platform's official song search (song rows
    /// carry the singer id). A candidate is accepted only on a
    /// normalized exact-name match, or a unique partial match —
    /// never the first row blindly, so follow can never land on the
    /// wrong singer. Returns nil when no route identifies the singer.
    static func resolveArtistID(source: LXCatalogPlatform, name: String) async -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let plugin = await pluginPlatform(for: source) {
            do {
                let bridge = await pluginBridge(plugin)
                let result = try await plugin.search(
                    trimmed, kind: .artists, limit: 20, offset: 0)
                let candidates = (result.artists ?? []).map {
                    (id: bridge.artistNativeID($0.id), name: $0.name)
                }
                if let id = pickArtistCandidate(candidates, target: trimmed) {
                    logSection(source, page: "歌手页", section: "歌手ID解析",
                               endpoint: "插件 search@1/searchArtists", count: 1)
                    return id
                }
            } catch is CancellationError {
                return nil
            } catch {
                logPluginFallback(platform: source, surface: "resolveArtistID", error: error)
            }
        }
        let resolved: (id: String, route: String)?
        switch source {
        case .tx:
            if let id = await qqSingerSearchID(name: trimmed) {
                resolved = (id, "musicu DoSearchForQQMusicDesktop(search_type=1)")
            } else if let id = await songSearchArtistID(source: .tx, name: trimmed) {
                resolved = (id, "QQ 歌曲搜索 singer.mid")
            } else {
                resolved = nil
            }
        case .wy:
            if let id = await neteaseArtistSearchID(name: trimmed) {
                resolved = (id, "网易云歌手搜索(type=100)")
            } else if let id = await songSearchArtistID(source: .wy, name: trimmed) {
                resolved = (id, "网易云歌曲搜索 artist.id")
            } else {
                resolved = nil
            }
        case .kg, .kw:
            // Search-only sources resolve through their own
            // artist search with the same exact-name rule.
            let artists = await searchArtistsSingleSource(trimmed, platform: source, limit: 20).artists
            let candidates = artists.map { (id: $0.id, name: $0.name) }
            if let id = pickArtistCandidate(candidates, target: trimmed) {
                resolved = (id, "\(source.displayName)歌手搜索")
            } else if let id = await songSearchArtistID(source: source, name: trimmed) {
                resolved = (id, "\(source.displayName)歌曲搜索歌手ID")
            } else {
                resolved = nil
            }
        case .aggregate:
            resolved = nil
        }
        logSection(source, page: "歌手页", section: "歌手ID解析",
                   endpoint: resolved?.route ?? "全部路线未命中",
                   count: resolved == nil ? 0 : 1)
        return resolved?.id
    }

    /// Normalized comparison key for singer names (case/diacritic/
    /// whitespace insensitive), shared by every resolution route.
    private static func normalizedArtistName(_ value: String) -> String {
        let simplified = value.applyingTransform(
            StringTransform(rawValue: "Hant-Hans"), reverse: false) ?? value
        return simplified
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .filter { !$0.isWhitespace }
    }

    /// Picks the candidate whose name matches exactly (normalized);
    /// failing that, a unique partial match. Multiple partial
    /// matches are ambiguous and resolve to nil.
    private static func pickArtistCandidate(_ candidates: [(id: String, name: String)],
                                            target: String) -> String? {
        let key = normalizedArtistName(target)
        guard !key.isEmpty else { return nil }
        if let exact = candidates.first(where: { normalizedArtistName($0.name) == key }) {
            return exact.id
        }
        let partials = candidates.filter {
            let name = normalizedArtistName($0.name)
            return !name.isEmpty && (name.contains(key) || key.contains(name))
        }
        return partials.count == 1 ? partials[0].id : nil
    }

    /// QQ official singer search (mobile search_type=1, the
    /// signed route `searchQQWithTotal` uses; the desktop route
    /// returns an empty shell, fix165). Parses every singer-list
    /// envelope QQ has used for this route.
    private static func qqSingerSearchID(name: String) async -> String? {
        guard let bodyObject = await qqMobileSearchBody(keyword: name, searchType: 1,
                                                        limit: 10) else { return nil }
        let singer = bodyObject["singer"] as? [String: Any] ?? [:]
        var rows: [[String: Any]] = []
        rows += singer["list"] as? [[String: Any]] ?? []
        rows += singer["item_singer"] as? [[String: Any]] ?? []
        rows += bodyObject["item_singer"] as? [[String: Any]] ?? []
        // 移动路歌手行直挂 body.singer 数组（fix165）。
        rows += bodyObject["singer"] as? [[String: Any]] ?? []
        // 直达歌手（zhida）有时直接带单个歌手对象。
        if let zhidaSinger = (bodyObject["zhida"] as? [String: Any])?["singer"] as? [String: Any] {
            rows.append(zhidaSinger)
        }
        let candidates: [(id: String, name: String)] = rows.compactMap { row in
            guard let mid = firstText(row["mid"], row["singerMID"], row["singer_mid"],
                                      row["singermid"], row["singerMid"]),
                  !mid.isEmpty else { return nil }
            return (mid, firstText(row["name"], row["singerName"], row["singer_name"],
                                   row["singername"]) ?? "")
        }
        return pickArtistCandidate(candidates, target: name)
    }

    // MARK: - 歌手/专辑真搜索与歌手详情官方数据（#97）

    /// 歌手真搜索（搜索歌手分类页）：QQ search_type=1；
    /// 网易云由 SearchView 走 NeteaseAPI type=100。返回空表示平台
    /// 未命中或解析失败，上层以单曲派生兜底。聚合走
    /// AggregateSearchService 四源合并（build132）。
    static func searchArtists(_ keyword: String, platform: LXCatalogPlatform,
                              limit: Int = 50) async -> [LXArtistSummary] {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        if platform == .aggregate {
            return await AggregateSearchService.searchArtists(keyword: trimmed, limit: limit)
        }
        return await searchArtistsSingleSource(trimmed, platform: platform, limit: limit).artists
    }

    /// Single-source artist search for aggregate legs.
    /// `success` distinguishes a hard failure (network /
    /// parse envelope missing) from a legitimately empty
    /// result so the aggregate circuit breaker can count
    /// failures (build131 review P1-10).
    static func searchArtistsSingleSource(_ keyword: String, platform: LXCatalogPlatform,
                                          limit: Int = 50)
        async -> (artists: [LXArtistSummary], success: Bool) {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ([], true) }
        if let plugin = await pluginPlatform(for: platform) {
            do {
                let bridge = await pluginBridge(plugin)
                let result = try await plugin.search(
                    trimmed, kind: .artists, limit: limit, offset: 0)
                let output = (result.artists ?? []).map {
                    lxArtistSummary($0, bridge: bridge, platform: platform)
                }
                if platform == .tx {
                    logSection(.tx, page: "搜索", section: "歌手真搜索",
                               endpoint: "插件 search@1/searchArtists", count: output.count)
                }
                return (output, true)
            } catch is CancellationError {
                return ([], false)
            } catch {
                logPluginFallback(platform: platform, surface: "searchArtists", error: error)
            }
        }
        switch platform {
        case .tx:
            guard let body = await qqMobileSearchBody(keyword: trimmed, searchType: 1,
                                                      limit: limit) else { return ([], false) }
            let singer = body["singer"] as? [String: Any] ?? [:]
            var rows: [[String: Any]] = []
            rows += singer["list"] as? [[String: Any]] ?? []
            rows += singer["item_singer"] as? [[String: Any]] ?? []
            rows += body["item_singer"] as? [[String: Any]] ?? []
            // 移动路歌手行直挂 body.singer 数组（fix165）。
            rows += body["singer"] as? [[String: Any]] ?? []
            if let zhidaSinger = (body["zhida"] as? [String: Any])?["singer"] as? [String: Any] {
                rows.append(zhidaSinger)
            }
            var seen = Set<String>()
            let output: [LXArtistSummary] = rows.compactMap { row in
                guard let mid = firstText(row["mid"], row["singerMID"], row["singer_mid"],
                                          row["singermid"], row["singerMid"]),
                      !mid.isEmpty, seen.insert(mid).inserted else { return nil }
                let pic = firstText(row["pic"], row["singerPic"], row["avatar"], row["picUrl"])
                    ?? "https://y.gtimg.cn/music/photo_new/T001R300x300M000\(mid).jpg"
                return LXArtistSummary(
                    id: mid,
                    name: firstText(row["name"], row["singerName"], row["singer_name"],
                                    row["singername"]) ?? "QQ 歌手",
                    avatarURL: pic, source: .tx)
            }
            if output.isEmpty, !rows.isEmpty {
                logSearchParseMiss(platform: .tx, endpoint: "musicu search_type=1",
                                   root: body, keyword: trimmed)
            }
            logSection(.tx, page: "搜索", section: "歌手真搜索",
                       endpoint: "musicu search_type=1", count: output.count)
            return (output, true)
        case .wy:
            // Aggregate legs need NetEase artists here; the
            // single-platform NetEase search page still uses
            // its own NeteaseAPI route in SearchView.
            guard let result = try? await NeteaseAPI.search(
                trimmed, type: .artists, limit: limit) else { return ([], false) }
            return ((result.artists ?? []).map {
                LXArtistSummary(id: String($0.id), name: $0.name,
                                avatarURL: $0.picUrl, source: .wy)
            }, true)
        case .kg:
            do {
                return (try await KugouCatalogClient.searchArtists(keyword: trimmed, limit: limit), true)
            } catch { return ([], false) }
        case .kw:
            do {
                return (try await KuwoCatalogClient.searchArtists(keyword: trimmed, limit: limit), true)
            } catch { return ([], false) }
        case .aggregate:
            return ([], true)
        }
    }

    /// 专辑真搜索（搜索专辑分类页）：QQ search_type=2；
    /// 网易云由 SearchView 走 NeteaseAPI type=10。
    static func searchAlbums(_ keyword: String, platform: LXCatalogPlatform,
                             limit: Int = 50) async -> [LXArtistAlbum] {
        await searchAlbumsWithTotal(keyword, platform: platform, limit: limit).albums
    }

    /// 专辑搜索 + 官方总量（build127）：QQ meta.sum；
    /// 取不到为 nil。聚合走四源合并（build132），总量
    /// 无跨源官方口径、如实 nil（上层显示已加载数）。
    static func searchAlbumsWithTotal(_ keyword: String, platform: LXCatalogPlatform,
                                      page: Int = 1, limit: Int = 50)
        async -> (albums: [LXArtistAlbum], total: Int?) {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ([], nil) }
        if platform == .aggregate {
            let albums = await AggregateSearchService.searchAlbums(
                keyword: trimmed, page: page, limit: limit)
            return (albums, nil)
        }
        let single = await searchAlbumsSingleSource(trimmed, platform: platform, page: page, limit: limit)
        return (single.albums, single.total)
    }

    /// Single-source album search for aggregate legs.
    /// `success` distinguishes hard failures from legit
    /// empty results for the aggregate circuit breaker.
    static func searchAlbumsSingleSource(_ keyword: String, platform: LXCatalogPlatform,
                                         page: Int, limit: Int)
        async -> (albums: [LXArtistAlbum], total: Int?, success: Bool) {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ([], nil, true) }
        if let plugin = await pluginPlatform(for: platform) {
            do {
                let bridge = await pluginBridge(plugin)
                let result = try await plugin.search(
                    trimmed, kind: .albums, limit: limit,
                    offset: max(0, page - 1) * limit)
                let output = (result.albums ?? []).map {
                    lxArtistAlbum($0, bridge: bridge, platform: platform)
                }
                if platform == .tx {
                    logSection(.tx, page: "搜索", section: "专辑真搜索",
                               endpoint: "插件 search@1/searchAlbums", count: output.count)
                }
                return (output, (result.total ?? 0) > 0 ? result.total : nil, true)
            } catch is CancellationError {
                return ([], nil, false)
            } catch {
                logPluginFallback(platform: platform, surface: "searchAlbums", error: error)
            }
        }
        switch platform {
        case .tx:
            guard let result = await qqMobileSearchBodyWithTotal(keyword: trimmed, searchType: 2,
                                                                  page: page,
                                                                  limit: limit) else { return ([], nil, false) }
            let body = result.body
            let album = body["album"] as? [String: Any] ?? [:]
            var rows: [[String: Any]] = []
            rows += album["list"] as? [[String: Any]] ?? []
            rows += album["item_album"] as? [[String: Any]] ?? []
            rows += body["item_album"] as? [[String: Any]] ?? []
            let output = rows.compactMap { qqAlbum(from: $0) }
            if output.isEmpty, !rows.isEmpty {
                logSearchParseMiss(platform: .tx, endpoint: "musicu search_type=2",
                                   root: body, keyword: trimmed)
            }
            logSection(.tx, page: "搜索", section: "专辑真搜索",
                       endpoint: "musicu search_type=2 total=\(result.total.map(String.init) ?? "-")", count: output.count)
            return (output, result.total, true)
        case .wy:
            // Aggregate legs need NetEase albums here; the
            // single-platform NetEase search page keeps its
            // own NeteaseAPI route in SearchView.
            guard let result = try? await NeteaseAPI.search(
                trimmed, type: .albums, limit: limit,
                offset: max(0, page - 1) * limit) else { return ([], nil, false) }
            let albums = (result.albums ?? []).map { album in
                LXArtistAlbum(id: String(album.id), name: album.name,
                              coverURL: album.picUrl,
                              songCount: album.size > 0 ? album.size : nil,
                              artistName: album.artistName,
                              source: .wy)
            }
            return (albums, (result.albumCount ?? 0) > 0 ? result.albumCount : nil, true)
        case .kg:
            do {
                let result = try await KugouCatalogClient.searchAlbums(
                    keyword: trimmed, page: page, limit: limit)
                return (result.albums, result.total, true)
            } catch { return ([], nil, false) }
        case .kw:
            do {
                let result = try await KuwoCatalogClient.searchAlbums(
                    keyword: trimmed, page: page, limit: limit)
                return (result.albums, result.total, true)
            } catch { return ([], nil, false) }
        case .aggregate:
            return ([], nil, true)
        }
    }

    /// 歌手热门歌曲（歌手详情页）：QQ SingerSongInter。
    /// 返回空表示官方路线未命中，上层回退按名字搜索。
    static func artistHotSongs(source: LXCatalogPlatform, artistID: String,
                               limit: Int = 100) async -> [Track] {
        let id = artistID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return [] }
        if let plugin = await pluginPlatform(for: source) {
            do {
                let bridge = await pluginBridge(plugin)
                let page = try await plugin.artistDetail(
                    id: pluginArtistIntID(id, bridge: bridge))
                let tracks = Array(pluginTracks(page.hotSongs, platform: source).prefix(max(1, limit)))
                logSection(source, page: "歌手页", section: "热门歌曲",
                           endpoint: "插件 catalog@1/getArtistDetail", count: tracks.count)
                return tracks
            } catch is CancellationError {
                return []
            } catch {
                logPluginFallback(platform: source, surface: "artistDetail", error: error)
            }
        }
        switch source {
        case .tx:
            // 主路线（2026-12-17 实测确证）：song_list_server
            // GetSingerSongList，order 须为整数（1=热度序，
            // 字符串 "hot" 回 code 10006 全量失败，正是
            // #126 歌手页回退名字搜索、总数不全的根因）；
            // 页大小参数名为 num（number 被忽略、恒回
            // 默认 30 条），num 上限 100。
            var tracks: [Track] = []
            var endpoint = "song_list_server/GetSingerSongList"
            if let data = await qqMusicuAnonymous(
                module: "musichall.song_list_server",
                method: "GetSingerSongList",
                param: ["singerMid": id, "order": 1,
                        "num": min(limit, 100), "begin": 0]) {
                var rows = dictionaryArray(data, keys: ["song_list", "songList", "songlist", "list", "song"])
                rows = rows.map { ($0["songInfo"] as? [String: Any]) ?? ($0["musicData"] as? [String: Any]) ?? $0 }
                tracks = qqTracks(from: ["list": rows])
            }
            if tracks.isEmpty,
               let data = await qqMusicuAnonymous(
                module: "music.musichallSinger.SingerSongInter",
                method: "GetSingerSongList",
                param: ["singermid": id, "order": 0, "begin": 0,
                        "num": min(limit, 100), "exstatus": 1]) {
                endpoint = "SingerSongInter/GetSingerSongList"
                var rows = dictionaryArray(data, keys: ["songList", "songlist", "list", "song"])
                rows = rows.map { ($0["songInfo"] as? [String: Any]) ?? ($0["musicData"] as? [String: Any]) ?? $0 }
                tracks = qqTracks(from: ["list": rows])
            }
            logSection(.tx, page: "歌手页", section: "热门歌曲",
                       endpoint: endpoint, count: tracks.count)
            return tracks
        case .kg, .kw:
            return await artistSongsPage(source: source, artistID: id,
                                         offset: 0, limit: limit).tracks
        case .wy, .aggregate:
            return []
        }
    }

    /// 歌手全部歌曲分页（build126）：与热门歌曲同官方
    /// 接口、按 begin/page 续拉至平台耗尽，并带回官方
    /// 总量（分页 total）。total 为 nil 表示该平台本次
    /// 响应未带总量，上层如实标注已加载数、不编数。
    static func artistSongsPage(source: LXCatalogPlatform, artistID: String,
                                offset: Int, limit: Int = 50)
        async -> (tracks: [Track], total: Int?, rawCount: Int) {
        let id = artistID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, offset >= 0, limit > 0 else { return ([], nil, 0) }
        if let plugin = await pluginPlatform(for: source) {
            do {
                let bridge = await pluginBridge(plugin)
                let result = try await plugin.artistTracks(
                    id: pluginArtistIntID(id, bridge: bridge),
                    limit: limit, offset: offset)
                let tracks = pluginTracks(result.tracks, platform: source)
                logSection(source, page: "歌手页", section: "全部歌曲",
                           endpoint: "插件 catalog@1/getArtistTracks offset=\(offset)",
                           count: tracks.count)
                return (tracks, nil, tracks.count)
            } catch is CancellationError {
                return ([], nil, 0)
            } catch {
                logPluginFallback(platform: source, surface: "artistTracks", error: error)
            }
        }
        switch source {
        case .tx:
            // 实测口径（2026-12-17）：order 整数 1=热度序
            // （字符串 "hot" 回 10006）；页大小用 num
            // （number 被忽略恒回 30 条）；总量在
            // data.totalNum；begin 逐页推进至 totalNum
            // 原始条数与唯一 songmid 均与总量对齐。
            // rawCount 为接口原始行数，分页偏移按它推进
            // （解析丢行不使偏移错位）。
            var tracks: [Track] = []
            var total: Int?
            var rawCount = 0
            var endpoint = "song_list_server/GetSingerSongList"
            if let data = await qqMusicuAnonymous(
                module: "musichall.song_list_server",
                method: "GetSingerSongList",
                param: ["singerMid": id, "order": 1,
                        "num": min(limit, 100), "begin": offset]) {
                var rows = dictionaryArray(data, keys: ["song_list", "songList", "songlist", "list", "song"])
                rawCount = rows.count
                rows = rows.map { ($0["songInfo"] as? [String: Any]) ?? ($0["musicData"] as? [String: Any]) ?? $0 }
                tracks = qqTracks(from: ["list": rows])
                total = qqSingerTotal(in: data, songs: true, pageCount: rawCount)
            }
            if tracks.isEmpty,
               let data = await qqMusicuAnonymous(
                module: "music.musichallSinger.SingerSongInter",
                method: "GetSingerSongList",
                param: ["singermid": id, "order": 0, "begin": offset,
                        "num": min(limit, 100), "exstatus": 1]) {
                endpoint = "SingerSongInter/GetSingerSongList"
                var rows = dictionaryArray(data, keys: ["songList", "songlist", "list", "song"])
                rawCount = rows.count
                rows = rows.map { ($0["songInfo"] as? [String: Any]) ?? ($0["musicData"] as? [String: Any]) ?? $0 }
                tracks = qqTracks(from: ["list": rows])
                total = qqSingerTotal(in: data, songs: true, pageCount: rawCount) ?? total
            }
            logSection(.tx, page: "歌手页", section: "全部歌曲",
                       endpoint: "\(endpoint) begin=\(offset) total=\(total.map(String.init) ?? "-") raw=\(rawCount)",
                       count: tracks.count)
            return (tracks, total, rawCount)
        case .kg:
            let page = offset / limit + 1
            // Explicit labeled type: `??` against an
            // unlabeled tuple literal otherwise infers
            // an unlabeled tuple and member access
            // (result.tracks) fails to compile.
            let result: (tracks: [Track], total: Int?, rawCount: Int) =
                (try? await KugouCatalogClient.artistSongs(
                    artistID: id, page: page, limit: limit))
                ?? (tracks: [], total: nil, rawCount: 0)
            return (result.tracks, result.total, result.rawCount)
        case .kw:
            let page = offset / limit + 1
            let result: (tracks: [Track], total: Int?, rawCount: Int) =
                (try? await KuwoCatalogClient.artistSongs(
                    artistID: id, page: page, limit: limit))
                ?? (tracks: [], total: nil, rawCount: 0)
            return (result.tracks, result.total, result.rawCount)
        case .wy, .aggregate:
            return ([], nil, 0)
        }
    }

    /// QQ 歌手歌曲/专辑官方总量：musicu 响应在 data 顶层
    /// 或 singerInfo 内带 total 系字段，键名多变体容错；
    /// 取不到返回 nil（上层如实标注已加载数）。歌曲与
    /// 专辑键序分开（build126 复核）：共用键序会让专辑
    /// 响应落到嵌套 singerInfo 时取到歌曲总量冒充专辑
    /// 数；裸 count 只在本页条数之外采信（页内 count
    /// 不是总量，正是「50 首」误报的来源）。
    private static func qqSingerTotal(in data: [String: Any],
                                      songs: Bool, pageCount: Int) -> Int? {
        let songKeys = ["totalSongNum", "total_song_num", "totalSongCount",
                        "singerSongNum", "songNum"]
        let albumKeys = ["totalAlbumNum", "total_album_num", "totalAlbumCount",
                         "albumNum", "albumCount"]
        let sharedKeys = ["totalNum", "total_num", "total"]
        let keys = (songs ? songKeys : albumKeys) + sharedKeys
        func pick(_ dict: [String: Any]) -> Int? {
            for key in keys {
                if let value = int(dict[key]), value > 0 { return value }
            }
            if let count = int(dict["count"]), count > pageCount { return count }
            return nil
        }
        if let value = pick(data) { return value }
        for key in ["singerInfo", "singer_info", "singer", "info"] {
            if let nested = data[key] as? [String: Any],
               let value = pick(nested) {
                return value
            }
        }
        return nil
    }

    /// 歌手专辑列表（歌手详情页专辑/EP 与单曲分区）：
    /// QQ SingerAlbumInter。返回空由上层以歌曲派生兜底。
    static func artistAlbums(source: LXCatalogPlatform, artistID: String,
                             limit: Int = 100) async -> [LXArtistAlbum] {
        await artistAlbumsPage(source: source, artistID: artistID,
                               offset: 0, limit: limit).albums
    }

    /// 歌手专辑分页 + 官方总量（build126）：头部「M 张
    /// 专辑」取官方 total，取不到时上层如实标注已加载数。
    static func artistAlbumsPage(source: LXCatalogPlatform, artistID: String,
                                 offset: Int, limit: Int = 100)
        async -> (albums: [LXArtistAlbum], total: Int?, rawCount: Int) {
        let id = artistID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, offset >= 0, limit > 0 else { return ([], nil, 0) }
        if let plugin = await pluginPlatform(for: source) {
            do {
                let bridge = await pluginBridge(plugin)
                let result = try await plugin.artistAlbums(
                    id: pluginArtistIntID(id, bridge: bridge),
                    limit: limit, offset: offset)
                let albums = result.albums.map {
                    lxArtistAlbum($0, bridge: bridge, platform: source)
                }
                logSection(source, page: "歌手页", section: "专辑",
                           endpoint: "插件 catalog@1/getArtistAlbums offset=\(offset)",
                           count: albums.count)
                return (albums, nil, albums.count)
            } catch is CancellationError {
                return ([], nil, 0)
            } catch {
                logPluginFallback(platform: source, surface: "artistAlbums", error: error)
            }
        }
        switch source {
        case .tx:
            // 主路线（2026-12-17 实测确证）：AlbumListServer
            // GetAlbumList，页大小参数名为 num（number 被
            // 忽略恒回 30 条，正是专辑只出 30 张的根因）；
            // 总量在 data.total（周杰伦 43/林俊杰 76），
            // 行内 albumType 供 EP/单曲分区、totalNum
            // 恒 0 不作曲目数。未命中再试 SingerAlbumInter。
            var output: [LXArtistAlbum] = []
            var total: Int?
            var rawCount = 0
            var endpoint = "AlbumListServer/GetAlbumList"
            if let data = await qqMusicuAnonymous(
                module: "music.musichallAlbum.AlbumListServer",
                method: "GetAlbumList",
                param: ["singerMid": id, "order": 0,
                        "num": min(limit, 100), "begin": offset]) {
                let rows = dictionaryArray(data, keys: ["album_list", "albumList", "albumlist", "list", "album"])
                rawCount = rows.count
                output = rows.compactMap { qqAlbum(from: $0) }
                total = qqSingerTotal(in: data, songs: false, pageCount: rawCount)
            }
            if output.isEmpty,
               let data = await qqMusicuAnonymous(
                module: "music.musichallSinger.SingerAlbumInter",
                method: "GetSingerAlbumList",
                param: ["singermid": id, "order": 0, "begin": offset,
                        "num": min(limit, 100), "exstatus": 1]) {
                endpoint = "SingerAlbumInter/GetSingerAlbumList"
                let rows = dictionaryArray(data, keys: ["albumList", "albumlist", "list", "album"])
                rawCount = rows.count
                output = rows.compactMap { qqAlbum(from: $0) }
                total = qqSingerTotal(in: data, songs: false, pageCount: rawCount) ?? total
            }
            logSection(.tx, page: "歌手页", section: "专辑",
                       endpoint: "\(endpoint) begin=\(offset) total=\(total.map(String.init) ?? "-") raw=\(rawCount)",
                       count: output.count)
            return (output, total, rawCount)
        case .kg:
            let page = offset / limit + 1
            let result = await KugouCatalogClient.artistAlbums(
                artistID: id, page: page, limit: limit)
            return (result.albums, result.total, result.rawCount)
        case .kw:
            let page = offset / limit + 1
            let result = await KuwoCatalogClient.artistAlbums(
                artistID: id, page: page, limit: limit)
            return (result.albums, result.total, result.rawCount)
        case .wy, .aggregate:
            return ([], nil, 0)
        }
    }

    /// QQ musicu 匿名调用（与歌单搜索同一 comm 口径），
    /// 返回 req.data；code 非 0 或解析失败返回 nil 并记日志。
    private static func qqMusicuAnonymous(module: String, method: String,
                                          param: [String: Any]) async -> [String: Any]? {
        let payload: [String: Any] = [
            "comm": ["ct": 19, "cv": 1859, "uin": "0"],
            "req": ["module": module, "method": method, "param": param],
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload),
              let root = try? await fetchObject(
                URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg")!,
                method: "POST", body: body,
                headers: ["Content-Type": "application/json",
                          "Origin": "https://y.qq.com",
                          "Referer": "https://y.qq.com/"]) as? [String: Any] else {
            logSection(.tx, page: "歌手页", section: method,
                       endpoint: "musicu 请求失败", count: 0)
            return nil
        }
        let req = root["req"] as? [String: Any] ?? [:]
        let code = int(req["code"]) ?? -1
        guard code == 0, let data = req["data"] as? [String: Any] else {
            logSection(.tx, page: "歌手页", section: method,
                       endpoint: "musicu code=\(code) dataKeys=\(req.keys.sorted().joined(separator: ","))",
                       count: 0)
            return nil
        }
        return data
    }

    /// QQ 搜索 body（search_type 1=歌手 2=专辑），走与单曲
    /// 搜索同一条移动端签名路（fix165）：桌面路
    /// DoSearchForQQMusicDesktop 当前回 code=0 的空壳
    /// （body 各分类 list 全空、meta.sum=0），歌手/专辑
    /// 真搜索恒落空；移动路 body.singer 为数组直挂、
    /// body.item_album 为专辑行、meta.sum 为官方总量。
    private static func qqMobileSearchBody(keyword: String, searchType: Int,
                                           limit: Int) async -> [String: Any]? {
        await qqMobileSearchBodyWithTotal(keyword: keyword, searchType: searchType, limit: limit)?.body
    }

    /// 同上并带官方总量 data.meta.sum（build127）。
    /// 传输失败重试一次；code=0 的空结果是平台真无命中，
    /// 不重试（与单曲路「空才重试」不同：歌手/专辑空
    /// 结果合法且常见）。
    private static func qqMobileSearchBodyWithTotal(keyword: String, searchType: Int,
                                                    page: Int = 1,
                                                    limit: Int)
        async -> (body: [String: Any], total: Int?)? {
        for attempt in 0..<2 {
            let searchID = (0..<16).map { _ in String(Int.random(in: 0...9)) }.joined()
            let payload: [String: Any] = [
                "comm": ["ct": "11", "cv": "14090508", "v": "14090508",
                         "tmeAppID": "qqmusic", "phonetype": "EBG-AN10",
                         "deviceScore": "553.47", "devicelevel": "50",
                         "newdevicelevel": "20", "rom": "HuaWei/EMOTION/EmotionUI_14.2.0",
                         "os_ver": "12", "OpenUDID": "0", "OpenUDID2": "0",
                         "QIMEI36": "0", "udid": "0", "chid": "0", "aid": "0",
                         "oaid": "0", "taid": "0", "tid": "0", "wid": "0",
                         "uid": "0", "sid": "0", "modeSwitch": "6", "teenMode": "0",
                         "ui_mode": "2", "nettype": "1020", "v4ip": ""],
                "req": ["module": "music.search.SearchCgiService",
                        "method": "DoSearchForQQMusicMobile",
                        "param": ["search_type": searchType, "searchid": searchID,
                                  "query": keyword, "page_num": max(1, page),
                                  "num_per_page": min(limit, 50),
                                  "highlight": 0, "nqc_flag": 0, "multi_zhida": 0,
                                  "cat": 2, "grp": 0, "sin": 0, "sem": 0]],
            ]
            do {
                let body = try JSONSerialization.data(withJSONObject: payload)
                guard let sign = zzcSign(body) else { throw LXCatalogError.invalidResponse }
                var urlComponents = URLComponents(string: "https://u.y.qq.com/cgi-bin/musics.fcg")!
                urlComponents.queryItems = [URLQueryItem(name: "sign", value: sign)]
                guard let url = urlComponents.url else { throw LXCatalogError.invalidResponse }
                var requestObject = URLRequest(url: url)
                requestObject.httpMethod = "POST"
                requestObject.httpBody = body
                requestObject.setValue("application/json", forHTTPHeaderField: "Content-Type")
                requestObject.setValue("https://y.qq.com", forHTTPHeaderField: "Origin")
                requestObject.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
                requestObject.setValue("zh-CN,zh;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")
                requestObject.setValue("QQMusic 14090508(android 12)", forHTTPHeaderField: "User-Agent")
                let (data, response) = try await session.data(for: requestObject)
                guard (response as? HTTPURLResponse)?.statusCode == 200,
                      let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    throw LXCatalogError.invalidResponse
                }
                let req = root["req"] as? [String: Any] ?? [:]
                // code!=0 多为确定性失败，但瞬时风控码
                // 也在此列：与传输失败同路重试一次
                // （新 searchid+签名，fix165 复核建议 8）。
                guard int(req["code"]) == 0 || req["code"] == nil else {
                    if attempt == 0 {
                        try? await Task.sleep(for: .milliseconds(220))
                        continue
                    }
                    return nil
                }
                let reqData = req["data"] as? [String: Any] ?? [:]
                let meta = reqData["meta"] as? [String: Any]
                let total = int(meta?["sum"])
                return (reqData["body"] as? [String: Any] ?? [:], (total ?? 0) > 0 ? total : nil)
            } catch is CancellationError {
                return nil
            } catch {
                if attempt == 0 { try? await Task.sleep(for: .milliseconds(220)) }
            }
        }
        return nil
    }

    private static func qqAlbum(from row: [String: Any]) -> LXArtistAlbum? {
        let album = (row["album"] as? [String: Any]) ?? row
        guard let mid = firstText(album["albumMID"], album["album_mid"], album["mid"],
                                  album["albummid"]),
              !mid.isEmpty else { return nil }
        var cover = firstText(album["albumPic"], album["album_pic"], album["pic"], album["cover"], album["picUrl"])
        if let value = cover, !value.hasPrefix("http") {
            cover = "https://y.gtimg.cn/music/photo_new/T002R300x300M000\(mid).jpg"
        } else if cover == nil {
            cover = "https://y.gtimg.cn/music/photo_new/T002R300x300M000\(mid).jpg"
        }
        let singers = qqArtists(album["singer"] ?? album["singers"] ?? album["singerList"])
        // AlbumListServer 行内 totalNum 实测恒 0（非曲目
        // 数），只采信正数，避免专辑卡显示「0 首」；
        // EP/单曲分区走 albumType 文案判定。
        let parsedSongCount = firstInt(album["total_num"], album["songCount"], album["song_count"],
                                       album["count"], album["songNum"], album["totalNum"])
        return LXArtistAlbum(
            id: mid,
            name: firstText(album["albumName"], album["album_name"], album["name"], album["title"]) ?? "QQ 专辑",
            coverURL: cover,
            songCount: (parsedSongCount ?? 0) > 0 ? parsedSongCount : nil,
            artistName: singers.first?.name
                ?? firstText(album["singerName"], album["singername"]) ?? "",
            source: .tx,
            typeText: firstText(album["album_type"], album["albumType"], album["type"]))
    }

    /// NetEase official artist search (cloudsearch type=100 through
    /// the existing NeteaseAPI search path).
    private static func neteaseArtistSearchID(name: String) async -> String? {
        guard let result = try? await NeteaseAPI.search(name, type: .artists, limit: 20),
              let artists = result.artists else { return nil }
        let candidates: [(id: String, name: String)] = artists.compactMap {
            $0.id > 0 ? (String($0.id), $0.name) : nil
        }
        return pickArtistCandidate(candidates, target: name)
    }

    /// Song-search route: the platform's official song search for
    /// the singer name, reading the singer id off the returned song
    /// rows (providerID / numeric id / row metadata). The most
    /// frequent exact-name candidate wins, so one malformed row
    /// cannot hijack the resolution.
    private static func songSearchArtistID(source: LXCatalogPlatform, name: String) async -> String? {
        guard let tracks = try? await search(name, platform: source, limit: 50),
              !tracks.isEmpty else { return nil }
        return artistID(fromTracks: tracks, name: name)
    }

    /// Extracts the official singer id for `name` from loaded
    /// tracks: exact-name artist refs first (providerID, then
    /// numeric id), then per-row singer metadata. Shared by the
    /// song-search route and the artist page's loaded tracks.
    static func artistID(fromTracks tracks: [Track], name: String) -> String? {
        let key = normalizedArtistName(name)
        guard !key.isEmpty else { return nil }
        var counts: [String: Int] = [:]
        var order: [String] = []
        func note(_ candidate: String?) {
            guard let candidate, !candidate.isEmpty, candidate != "0" else { return }
            if counts[candidate] == nil { order.append(candidate) }
            counts[candidate, default: 0] += 1
        }
        for track in tracks {
            var trackMatches = false
            for artist in track.artists where normalizedArtistName(artist.name) == key {
                trackMatches = true
                // 原生 ID 优先：QQ 的数字 id 不是 singermid，
                // 拿它去关注必然失败，只在没有原生 ID 时才用。
                if let providerID = artist.providerID, !providerID.isEmpty {
                    note(providerID)
                } else if artist.id > 0 {
                    note(String(artist.id))
                }
            }
            if trackMatches {
                note(track.sourceMetadata["singerMid"])
                note(track.sourceMetadata["artistId"])
            }
        }
        // 出现次数最高者胜出；并列时取最先出现者（搜索排序靠前）。
        return order.max { (counts[$0] ?? 0) < (counts[$1] ?? 0) }
    }

    // MARK: - 歌手简介（官方详情接口 + 官方目录基本信息兜底）

    /// Singer biography for the artist page info sheet. Tries the
    /// platform's official singer-detail endpoint first; when the
    /// platform returns no biography, composes an honest basic-info
    /// block from official catalogue data already loaded (singer
    /// name, song count, representative works, albums) instead of
    /// inventing a biography. Never returns an empty string.
    static func artistBrief(source: LXCatalogPlatform, name: String,
                            artistID: String?, tracks: [Track]) async -> String {
        let official: String?
        if let artistID, !artistID.isEmpty,
           let plugin = await pluginPlatform(for: source) {
            do {
                let bridge = await pluginBridge(plugin)
                let page = try await plugin.artistDetail(
                    id: pluginArtistIntID(artistID, bridge: bridge))
                let brief = (page.artist.briefDesc ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                official = brief.isEmpty ? nil : brief
                if let official, !official.isEmpty {
                    logSection(source, page: "歌手页", section: "艺人简介",
                               endpoint: "插件 catalog@1/getArtistDetail", count: 1)
                    return official
                }
                // Plugin answered without a brief: honest
                // basic-info fallback below, no built-in
                // full text mixed into a plugin-served page.
                logSection(source, page: "歌手页", section: "艺人简介",
                           endpoint: "插件未返回简介，用官方目录基本信息兜底", count: 0)
                return basicArtistInfo(source: source, name: name, tracks: tracks)
            } catch is CancellationError {
                return basicArtistInfo(source: source, name: name, tracks: tracks)
            } catch {
                logPluginFallback(platform: source, surface: "artistBrief", error: error)
                official = await builtInArtistBrief(source: source, artistID: artistID)
            }
        } else {
            official = await builtInArtistBrief(source: source, artistID: artistID)
        }
        if let official, !official.isEmpty {
            logSection(source, page: "歌手页", section: "艺人简介",
                       endpoint: briefEndpoint(source), count: 1)
            return official
        }
        logSection(source, page: "歌手页", section: "艺人简介",
                   endpoint: "官方简介未返回，用官方目录基本信息兜底", count: 0)
        return basicArtistInfo(source: source, name: name, tracks: tracks)
    }

    private static func builtInArtistBrief(source: LXCatalogPlatform,
                                           artistID: String?) async -> String? {
        switch source {
        case .tx:
            return await qqSingerBrief(mid: artistID)
        case .wy:
            // 官方完整简介（build128）：/artist/introduction
            // 分节全文优先，取不到时接口内回退 briefDesc。
            if let artistID, let id = Int(artistID) {
                return await NeteaseAPI.artistIntroduction(id: id)
            }
            return nil
        case .kg, .kw, .aggregate:
            // Search-only sources carry no biography
            // endpoint; the honest basic-info fallback
            // covers them without inventing text.
            return nil
        }
    }

    private static func briefEndpoint(_ source: LXCatalogPlatform) -> String {
        switch source {
        case .tx: return "music.musichallSinger.SingerInfoInter/GetSingerDetail"
        case .wy: return "/api/artist/introduction"
        case .kg, .kw, .aggregate: return "-"
        }
    }

    /// Honest fallback built only from official catalogue data on
    /// the page: name, platform, loaded song count, representative
    /// works and albums. Clearly labelled as basic info, never
    /// presented as a biography. Internal so the artist page can
    /// show it while the official brief is still loading.
    static func basicArtistInfo(source: LXCatalogPlatform, name: String,
                                tracks: [Track]) -> String {
        var lines: [String] = ["\(name) · \(source.displayName)", ""]
        lines.append("官方暂未返回艺人简介，以下为官方目录基本信息：")
        if tracks.isEmpty {
            lines.append("· 歌曲：官方目录暂未返回该歌手的歌曲")
            return lines.joined(separator: "\n")
        }
        lines.append("· 歌曲：本页已收录 \(tracks.count) 首")
        var seenSongs: Set<String> = []
        let works = tracks.map(\.name).filter { !$0.isEmpty && seenSongs.insert($0).inserted }
        if !works.isEmpty {
            lines.append("· 代表作：\(works.prefix(3).map { "《\($0)》" }.joined(separator: "、"))")
        }
        var seenAlbums: Set<String> = []
        let albums = tracks.map(\.album.name).filter { !$0.isEmpty && seenAlbums.insert($0).inserted }
        if !albums.isEmpty {
            let listed = albums.prefix(3).map { "《\($0)》" }.joined(separator: "、")
            lines.append(albums.count > 3
                ? "· 专辑：\(listed)等 \(albums.count) 张"
                : "· 专辑：\(listed)")
        }
        return lines.joined(separator: "\n")
    }

    /// QQ singer biography (build128): GetSingerDetail wiki
    /// XML first (full official wiki: desc + basic info +
    /// career sections), then the legacy singer-desc XML
    /// (same wiki payload, GBK-encoded). Flag params must be
    /// integers: JSON booleans make the endpoint answer
    /// code 10006 (2026-12-17 live-verified; numeric flags
    /// return the 71KB wiki payload for Jay Chou).
    private static func qqSingerBrief(mid: String?) async -> String? {
        guard let mid, !mid.isEmpty else { return nil }
        let body = try? JSONSerialization.data(withJSONObject: [
            "comm": ["ct": 24, "cv": 0],
            "req": ["module": "music.musichallSinger.SingerInfoInter",
                    "method": "GetSingerDetail",
                    "param": ["singer_mids": [mid], "group_singer": 1,
                              "wiki_singer": 1, "ex_singer": 1,
                              "pic": 1, "photos": 0] as [String: Any]],
        ] as [String: Any])
        if let root = try? await fetchObject(URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg")!,
                                              method: "POST", body: body,
                                              headers: ["Content-Type": "application/json",
                                                        "Referer": "https://y.qq.com/"]) as? [String: Any],
           let brief = qqDetailBioText(in: root) {
            return brief
        }
        // 旧版歌手简介 XML（y.qq.com 歌手页同源 wiki 数据，
        // 响应为 GBK 编码，utf8=1 参数不改变实际编码）。
        let encoded = mid.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? mid
        if let url = URL(string: "https://c.y.qq.com/splcloud/fcgi-bin/fcg_get_singer_desc.fcg?singermid=\(encoded)&utf8=1&format=xml"),
           let xml = try? await fetchSingerDescXML(url),
           let brief = wikiBioText(fromXML: xml) {
            return brief
        }
        return nil
    }

    /// Extracts the biography from a GetSingerDetail payload:
    /// the embedded wiki XML (complete) first, then the
    /// short ex_info desc when no wiki exists.
    private static func qqDetailBioText(in root: [String: Any]) -> String? {
        let req = root["req"] as? [String: Any] ?? [:]
        let data = req["data"] as? [String: Any] ?? [:]
        let singers = data["singer_list"] as? [[String: Any]] ?? []
        guard let singer = singers.first else { return nil }
        if let wiki = singer["wiki"] as? String,
           let brief = wikiBioText(fromXML: wiki) {
            return brief
        }
        if let exInfo = singer["ex_info"] as? [String: Any],
           let desc = exInfo["desc"] as? String {
            return cleanedBioText(desc)
        }
        return nil
    }

    /// Fetches the legacy singer-desc XML, decoding GBK
    /// payloads the UTF-8-only fetchText would reject.
    private static func fetchSingerDescXML(_ url: URL) async throws -> String {
        var request = URLRequest(url: secureURL(url))
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue(browserUserAgent, forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else {
            throw LXCatalogError.invalidResponse
        }
        if let text = String(data: data, encoding: .utf8) {
            return text
        }
        let gb18030 = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(0x0632)))
        guard let text = String(data: data, encoding: gb18030) else {
            throw LXCatalogError.invalidResponse
        }
        return text
    }

    /// Composes the complete official wiki biography from
    /// singer wiki XML: the desc introduction, the basic
    /// info items and every career/other section, in
    /// official order and without truncation (a generous
    /// safety cap only guards pathological payloads).
    private static func wikiBioText(fromXML xml: String) -> String? {
        var blocks: [String] = []
        if let captured = firstCapture(
            "<desc>(?:<!\\[CDATA\\[)?([\\s\\S]*?)(?:\\]\\]>)?</desc>", in: xml),
           let desc = cleanedWikiValue(captured) {
            blocks.append(desc)
        }
        if let basic = firstCapture(
            "<basic>([\\s\\S]*?)</basic>", in: xml) {
            let lines: [String] = wikiItems(in: basic).compactMap { item in
                guard let value = cleanedWikiValue(item.value) else { return nil }
                let key = item.key.trimmingCharacters(in: .whitespacesAndNewlines)
                return key.isEmpty ? value : "\(key)：\(value)"
            }
            if !lines.isEmpty {
                blocks.append("基本资料\n" + lines.joined(separator: "\n"))
            }
        }
        if let other = firstCapture(
            "<other>([\\s\\S]*?)</other>", in: xml) {
            for item in wikiItems(in: other) {
                guard let value = cleanedWikiValue(item.value) else { continue }
                let key = item.key.trimmingCharacters(in: .whitespacesAndNewlines)
                blocks.append(key.isEmpty ? value : "\(key)\n\(value)")
            }
        }
        guard !blocks.isEmpty else { return nil }
        return String(blocks.joined(separator: "\n\n").prefix(30000))
    }

    /// All `<item><key>…</key><value>…</value></item>`
    /// pairs inside a wiki section, in document order.
    private static func wikiItems(in section: String) -> [(key: String, value: String)] {
        let pattern = "<item>\\s*<key>(?:<!\\[CDATA\\[)?([\\s\\S]*?)(?:\\]\\]>)?</key>\\s*<value>(?:<!\\[CDATA\\[)?([\\s\\S]*?)(?:\\]\\]>)?</value>\\s*</item>"
        guard let expression = try? NSRegularExpression(pattern: pattern) else {
            return []
        }
        let range = NSRange(location: 0, length: section.utf16.count)
        let items: [(key: String, value: String)] = expression.matches(
            in: section, range: range
        ).compactMap { match -> (key: String, value: String)? in
            guard match.numberOfRanges == 3,
                  let keyRange = Range(match.range(at: 1), in: section),
                  let valueRange = Range(match.range(at: 2), in: section) else {
                return nil
            }
            return (key: String(section[keyRange]),
                    value: String(section[valueRange]))
        }
        return items
    }

    /// Cleans one wiki value: strips markup, decodes
    /// entities and collapses blank lines. Unlike
    /// cleanedBioText it keeps short values (basic-info
    /// entries like a foreign name) and applies no length
    /// truncation.
    private static func cleanedWikiValue(_ raw: String) -> String? {
        var value = raw
            .replacingOccurrences(of: "<br>", with: "\n")
            .replacingOccurrences(of: "<br/>", with: "\n")
            .replacingOccurrences(of: "<br />", with: "\n")
            .replacingOccurrences(of: "</p>", with: "\n")
        if let expression = try? NSRegularExpression(pattern: "<[^>]+>") {
            value = expression.stringByReplacingMatches(
                in: value, range: NSRange(location: 0, length: value.utf16.count),
                withTemplate: "")
        }
        value = value
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
        var lines: [String] = []
        var lastWasBlank = true
        for line in value.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                if !lastWasBlank { lines.append("") }
                lastWasBlank = true
            } else {
                lines.append(trimmed)
                lastWasBlank = false
            }
        }
        while lines.last == "" { lines.removeLast() }
        let cleaned = lines.joined(separator: "\n")
        return cleaned.isEmpty ? nil : cleaned
    }

    /// Cleans a biography payload: unwraps embedded XML desc tags,
    /// strips markup, decodes entities, and rejects URLs, empty
    /// text and implausibly short fragments.
    private static func cleanedBioText(_ raw: String) -> String? {
        var value = raw
        if value.contains("<desc") || value.contains("<singer_desc") {
            if let captured = firstCapture("<(?:singer_)?desc>(?:<!\\[CDATA\\[)?([\\s\\S]*?)(?:\\]\\]>)?</(?:singer_)?desc>", in: value) {
                value = captured
            }
        }
        value = value
            .replacingOccurrences(of: "<br>", with: "\n")
            .replacingOccurrences(of: "<br/>", with: "\n")
            .replacingOccurrences(of: "<br />", with: "\n")
            .replacingOccurrences(of: "</p>", with: "\n")
        if let expression = try? NSRegularExpression(pattern: "<[^>]+>") {
            value = expression.stringByReplacingMatches(
                in: value, range: NSRange(location: 0, length: value.utf16.count),
                withTemplate: "")
        }
        value = value
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
        // 连续空行收成至多一个空行，首尾空白去掉。
        var lines: [String] = []
        var lastWasBlank = true
        for line in value.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                if !lastWasBlank { lines.append("") }
                lastWasBlank = true
            } else {
                lines.append(trimmed)
                lastWasBlank = false
            }
        }
        while lines.last == "" { lines.removeLast() }
        let cleaned = lines.joined(separator: "\n")
        guard cleaned.count >= 10,
              !cleaned.hasPrefix("http://"), !cleaned.hasPrefix("https://") else { return nil }
        return String(cleaned.prefix(4000))
    }

    /// 新碟上架。QQ 走 musicu `NewAlbumServer.get_new_album_info`，
    /// 刷新时用 sin 偏移轮换批次（偏移批为空时退回第一批）；
    /// 其余平台没有同等官方新碟接口，返回空（推荐页改用新歌
    /// 速递分区）。
    static func newAlbums(platform: LXCatalogPlatform, limit: Int = 12, generation: Int = 0) async -> [LXAlbumSummary] {
        if let plugin = await pluginPlatform(for: platform) {
            do {
                let bridge = await pluginBridge(plugin)
                let offset = (max(0, generation) * max(1, limit)) % 60
                var albums = try await plugin.newAlbums(limit: limit, offset: offset)
                if albums.isEmpty, offset > 0 {
                    albums = try await plugin.newAlbums(limit: limit, offset: 0)
                }
                let result = albums.map { summary in
                    LXAlbumSummary(
                        id: bridge.albumNativeID(summary.id),
                        name: summary.name, coverURL: summary.picUrl,
                        artistName: summary.artistName, source: platform)
                }
                logSection(platform, page: "推荐", section: "新碟上架",
                           endpoint: "插件 coda.browse@1/getNewAlbums(offset=\(offset))",
                           count: result.count)
                return result
            } catch is CancellationError {
                return []
            } catch {
                logPluginFallback(platform: platform, surface: "newAlbums", error: error)
            }
        }
        guard platform == .tx else { return [] }
        let sin = (max(0, generation) * max(1, limit)) % 60
        let albums = await qqNewAlbums(limit: limit, sin: sin)
        let result = albums.isEmpty && sin > 0 ? await qqNewAlbums(limit: limit, sin: 0) : albums
        logSection(platform, page: "推荐", section: "新碟上架",
                   endpoint: "newalbum.NewAlbumServer/get_new_album_info(sin=\(sin))", count: result.count)
        return result
    }

    private static func qqNewAlbums(limit: Int, sin: Int) async -> [LXAlbumSummary] {
        let body = try? JSONSerialization.data(withJSONObject: [
            "comm": ["ct": 24, "cv": 0],
            "req": ["module": "newalbum.NewAlbumServer", "method": "get_new_album_info",
                    "param": ["area": 1, "num": max(1, limit), "sin": sin] as [String: Any]],
        ] as [String: Any])
        guard let root = try? await fetchObject(URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg")!,
                                                method: "POST", body: body,
                                                headers: ["Content-Type": "application/json",
                                                          "Referer": "https://y.qq.com/"]) as? [String: Any] else { return [] }
        let data = ((root["req"] as? [String: Any])?["data"] as? [String: Any]) ?? [:]
        let rows = (data["albums"] as? [[String: Any]]) ?? (data["albumlist"] as? [[String: Any]]) ?? []
        return rows.compactMap { row in
            guard let mid = firstText(row["mid"], row["album_mid"], row["albummid"]), !mid.isEmpty,
                  let name = firstText(row["name"], row["album_name"], row["title"]), !name.isEmpty else { return nil }
            let singers = (row["singers"] as? [[String: Any]] ?? [])
                .compactMap { firstText($0["name"], $0["singer_name"]) }
            let artist = singers.isEmpty
                ? (firstText(row["singer_name"], row["singername"], row["artist"]) ?? "")
                : singers.joined(separator: " / ")
            return LXAlbumSummary(
                id: mid, name: name,
                coverURL: normalizedImageURL("https://y.gtimg.cn/music/photo_new/T002R500x500M000\(mid).jpg"),
                artistName: artist, source: .tx)
        }
    }

    /// 热门歌手（推荐页「推荐歌手」）。QQ 走 SingerListServer
    /// （sin 是分页起始下标，刷新时推进 sin 轮换批次，空批退回
    /// 第一批）；其余平台返回空，由页面从推荐歌曲派生。
    static func hotArtists(platform: LXCatalogPlatform, limit: Int = 12, generation: Int = 0) async -> [LXArtistSummary] {
        if let plugin = await pluginPlatform(for: platform) {
            do {
                let bridge = await pluginBridge(plugin)
                let artists = try await plugin.topArtists(limit: max(limit * 6, limit))
                let windowed = rotatedWindow(
                    artists, start: max(0, generation) * max(1, limit), take: limit)
                let result = windowed.map { lxArtistSummary($0, bridge: bridge, platform: platform) }
                logSection(platform, page: "推荐", section: "推荐歌手",
                           endpoint: "插件 coda.browse@1/getTopArtists", count: result.count)
                return result
            } catch is CancellationError {
                return []
            } catch {
                logPluginFallback(platform: platform, surface: "topArtists", error: error)
            }
        }
        switch platform {
        case .tx:
            let sin = (max(0, generation) * max(1, limit)) % 72
            var artists = await qqHotArtists(limit: limit, sin: sin)
            if artists.isEmpty, sin > 0 { artists = await qqHotArtists(limit: limit, sin: 0) }
            logSection(platform, page: "推荐", section: "推荐歌手",
                       endpoint: "c.y.qq.com/v8/fcg-bin/v8.fcg(channel=singer,key=all_all_all,sin=\(sin))",
                       count: artists.count)
            return artists
        default:
            return []
        }
    }

    private static func qqHotArtists(limit: Int, sin: Int) async -> [LXArtistSummary] {
        // 官方网页歌手列表 v8.fcg（key=all_all_all 热门序，
        // 2026-12-16 实测 code=0 返回 100 位）：SingerListServer
        // 现回 500003（#125 实测），改以 v8 为主路、musicu
        // 为兜底。v8 每页 100 位，sin 窗口在页内切片轮换。
        let page = sin / 100 + 1
        let offsetInPage = sin % 100
        var components = URLComponents(string: "https://c.y.qq.com/v8/fcg-bin/v8.fcg")!
        components.queryItems = [
            URLQueryItem(name: "channel", value: "singer"),
            URLQueryItem(name: "page", value: "list"),
            URLQueryItem(name: "key", value: "all_all_all"),
            URLQueryItem(name: "pagesize", value: "100"),
            URLQueryItem(name: "pagenum", value: String(page)),
            URLQueryItem(name: "g_tk", value: "5381"),
            URLQueryItem(name: "loginUin", value: "0"),
            URLQueryItem(name: "hostUin", value: "0"),
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "inCharset", value: "utf8"),
            URLQueryItem(name: "outCharset", value: "utf-8"),
            URLQueryItem(name: "notice", value: "0"),
            URLQueryItem(name: "platform", value: "yqq.json"),
            URLQueryItem(name: "needNewCode", value: "0"),
        ]
        if let url = components.url,
           let root = try? await fetchObject(url, headers: ["Referer": "https://y.qq.com/"]) as? [String: Any] {
            let rows = dictionaryArray(root, keys: ["list", "data"])
            var seen: Set<String> = []
            let artists: [LXArtistSummary] = rows.compactMap { row -> LXArtistSummary? in
                guard let mid = firstText(row["Fsinger_mid"], row["singer_mid"], row["mid"]),
                      !mid.isEmpty, seen.insert(mid).inserted,
                      let name = firstText(row["Fsinger_name"], row["singer_name"], row["name"]),
                      !name.isEmpty else { return nil }
                return LXArtistSummary(
                    id: mid, name: name,
                    avatarURL: normalizedImageURL(
                        "https://y.gtimg.cn/music/photo_new/T001R300x300M000\(mid).jpg"),
                    source: .tx)
            }
            if !artists.isEmpty {
                return Array(artists.dropFirst(min(offsetInPage, artists.count))
                    .prefix(max(1, limit)))
            }
        }
        let body = try? JSONSerialization.data(withJSONObject: [
            "comm": ["ct": 24, "cv": 0],
            "req": ["module": "music.musichallSinger.SingerListServer", "method": "GetSingerList",
                    "param": ["area": -100, "sex": -100, "genre": -100, "index": -100,
                              "sin": sin, "cur_page": 1] as [String: Any]],
        ] as [String: Any])
        guard let root = try? await fetchObject(URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg")!,
                                                method: "POST", body: body,
                                                headers: ["Content-Type": "application/json",
                                                          "Referer": "https://y.qq.com/"]) as? [String: Any] else { return [] }
        let data = ((root["req"] as? [String: Any])?["data"] as? [String: Any]) ?? [:]
        let rows = (data["singerlist"] as? [[String: Any]])
            ?? (data["singer_list"] as? [[String: Any]])
            ?? (data["list"] as? [[String: Any]]) ?? []
        var seen: Set<String> = []
        return Array(rows.compactMap { row -> LXArtistSummary? in
            guard let mid = firstText(row["singer_mid"], row["mid"], row["singermid"]),
                  !mid.isEmpty, seen.insert(mid).inserted,
                  let name = firstText(row["singer_name"], row["name"], row["singername"]),
                  !name.isEmpty else { return nil }
            let avatar = firstText(row["singer_pic"], row["pic"], row["avatar"])
                ?? "https://y.gtimg.cn/music/photo_new/T001R300x300M000\(mid).jpg"
            return LXArtistSummary(id: mid, name: name,
                                   avatarURL: normalizedImageURL(avatar), source: .tx)
        }.prefix(max(1, limit)))
    }

    /// 「根据你喜爱的歌曲为你推荐」的 LX 版：QQ 没有
    /// 网易云 simiSong 那种公开相似歌曲接口，以本地红心歌曲的
    /// 歌手为种子，用该平台官方搜索拉同歌手歌曲汇总（真实目录
    /// 数据，不编造）。刷新时轮换种子歌手窗口与搜索页码，
    /// 连续刷新不重复同一批。
    static func likedSimilarTracks(platform: LXCatalogPlatform, seeds: [Track], limit: Int = 12,
                                   generation: Int = 0) async -> [Track] {
        var artistNames: [String] = []
        for seed in seeds {
            for artist in seed.artists where !artist.name.isEmpty && !artistNames.contains(artist.name) {
                artistNames.append(artist.name)
            }
        }
        guard !artistNames.isEmpty else { return [] }
        let seedWindow = rotatedWindow(artistNames, start: max(0, generation) * 2, take: 4)
        let searchPage = 1 + (max(0, generation) % 3)
        let seedKeys = Set(seeds.map(\.playbackKey))
        var buckets: [[Track]] = []
        for name in seedWindow {
            var results = (try? await search(name, platform: platform, page: searchPage, limit: 10)) ?? []
            if results.isEmpty, searchPage > 1 {
                results = (try? await search(name, platform: platform, page: 1, limit: 10)) ?? []
            }
            buckets.append(results.filter { !seedKeys.contains($0.playbackKey) })
        }
        var merged: [Track] = []
        var seen: Set<String> = []
        var round = 0
        while merged.count < limit {
            var advanced = false
            for bucket in buckets where round < bucket.count {
                advanced = true
                let track = bucket[round]
                if seen.insert(track.playbackKey).inserted { merged.append(track) }
                if merged.count >= limit { break }
            }
            if !advanced { break }
            round += 1
        }
        logSection(platform, page: "推荐", section: "根据喜爱推荐",
                   endpoint: "派生自官方搜索(同歌手,page=\(searchPage))", count: merged.count)
        return merged
    }

    // MARK: - NetEase catalogue entries (stage 3 batch C)

    /// Page-facing NetEase directory entries. Pages call
    /// these instead of `NeteaseAPI` directly: an enabled
    /// plugin serves, a plugin throw falls back to the
    /// built-in implementation once (journaled), and with
    /// no plugin the built-in implementation serves. Return
    /// shapes match the `NeteaseAPI` calls they replace so
    /// page batches swap call sites one-to-one.

    private static func wyTracks(_ tracks: [Track]) -> [Track] {
        tracks.map { $0.withSource("wy") }
    }

    /// 每日推荐歌曲。插件无 afresh 语义，忽略该参数。
    static func dailySongs(afresh: Bool = false) async throws -> [Track] {
        if let plugin = await pluginPlatform(for: .wy) {
            do {
                return pluginTracks(try await plugin.dailySongs(), platform: .wy)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logPluginFallback(platform: .wy, surface: "dailySongs", error: error)
            }
        }
        return wyTracks(try await NeteaseAPI.dailyRecommendSongs(afresh: afresh))
    }

    /// 私人 FM。
    static func personalFM() async throws -> [Track] {
        if let plugin = await pluginPlatform(for: .wy) {
            do {
                return pluginTracks(try await plugin.personalFM(), platform: .wy)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logPluginFallback(platform: .wy, surface: "personalFM", error: error)
            }
        }
        return wyTracks(try await NeteaseAPI.personalFM())
    }

    /// FM 不喜欢（垃圾桶）。写操作：插件抛错不回退内置。
    static func fmTrash(track: Track) async throws {
        if let plugin = await pluginPlatform(for: .wy) {
            await pluginBridge(plugin).remember(track)
            _ = try await plugin.dislikeSong(id: track.id, fromDaily: false)
            return
        }
        try await NeteaseAPI.fmTrash(id: track.id)
    }

    /// 心动模式。内置实现要求歌单 id；插件可空。
    static func intelligenceList(track: Track, playlistID: Int?) async throws -> [Track] {
        if let plugin = await pluginPlatform(for: .wy) {
            do {
                await pluginBridge(plugin).remember(track)
                return pluginTracks(
                    try await plugin.intelligenceList(songID: track.id, playlistID: playlistID),
                    platform: .wy)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logPluginFallback(platform: .wy, surface: "intelligenceList", error: error)
            }
        }
        guard let playlistID else { throw LXCatalogError.unsupported }
        return wyTracks(try await NeteaseAPI.intelligenceList(songID: track.id, playlistID: playlistID))
    }

    /// 「根据你喜爱的歌曲为你推荐」的个性化歌曲流。
    static func recommendedSongs(limit: Int = 30) async throws -> [Track] {
        if let plugin = await pluginPlatform(for: .wy) {
            do {
                let tracks = try await plugin.recommendedSongs()
                return Array(pluginTracks(tracks, platform: .wy).prefix(max(1, limit)))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logPluginFallback(platform: .wy, surface: "recommendedSongs", error: error)
            }
        }
        return wyTracks(try await NeteaseAPI.personalizedNewSongs(limit: limit))
    }

    /// 新碟上架（网易云形态，页面现行 AlbumSummary 口径）。
    static func newAlbums(limit: Int = 30, offset: Int = 0) async throws -> [AlbumSummary] {
        if let plugin = await pluginPlatform(for: .wy) {
            do {
                return try await plugin.newAlbums(limit: limit, offset: offset)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logPluginFallback(platform: .wy, surface: "newAlbums", error: error)
            }
        }
        return try await NeteaseAPI.newAlbums(limit: limit, offset: offset)
    }

    /// 热门歌手（网易云形态）。
    static func topArtists(limit: Int = 100) async throws -> [ArtistSummary] {
        if let plugin = await pluginPlatform(for: .wy) {
            do {
                return try await plugin.topArtists(limit: limit)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logPluginFallback(platform: .wy, surface: "topArtists", error: error)
            }
        }
        return try await NeteaseAPI.topArtists(limit: limit)
    }

    /// 私人雷达歌单。插件时用插件雷达列表；无插件时按
    /// 调用方给的官方雷达 id 表逐个取简介组装（id 表仍
    /// 归页面持有，本入口不复制一份会漂移的表）。
    static func radarPlaylists(fallbackIDs: [Int]) async throws -> [PluginRadarPlaylist] {
        if let plugin = await pluginPlatform(for: .wy) {
            do {
                let radar = try await plugin.radarPlaylists()
                if !radar.isEmpty { return radar }
                throw LXCatalogError.invalidResponse
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logPluginFallback(platform: .wy, surface: "radarPlaylists", error: error)
            }
        }
        var briefs: [Int: NeteaseAPI.PlaylistBrief.Body] = [:]
        await withTaskGroup(of: (Int, NeteaseAPI.PlaylistBrief.Body?).self) { group in
            for id in fallbackIDs {
                group.addTask { (id, try? await NeteaseAPI.playlistBrief(id: id)) }
            }
            for await (id, brief) in group {
                if let brief { briefs[id] = brief }
            }
        }
        return fallbackIDs.compactMap { id in
            guard let brief = briefs[id] else { return nil }
            return PluginRadarPlaylist(
                summary: PlaylistSummary(
                    id: brief.id, name: brief.name ?? "", coverURL: brief.coverImgUrl,
                    playCount: 0, trackCount: 0, copywriter: nil, creator: nil,
                    specialType: 0, privacy: 0, subscribed: false, updateTime: 0),
                subtitle: nil)
        }
    }

    /// 热歌榜歌曲（窗口轮换口径与内置一致）。
    static func hotSongs(limit: Int = 30, offset: Int = 0) async throws -> [Track] {
        if let plugin = await pluginPlatform(for: .wy) {
            do {
                let bridge = await pluginBridge(plugin)
                let charts = try await pluginToplists(plugin)
                let hot = charts.first {
                    bridge.playlistNativeID($0.id) == "3778678" || $0.name.contains("热歌")
                }
                guard let hot else { throw LXCatalogError.invalidResponse }
                let detail = try await plugin.playlistDetail(id: hot.id).detail
                guard !detail.tracks.isEmpty else { throw LXCatalogError.invalidResponse }
                let tracks = pluginTracks(detail.tracks, platform: .wy)
                let count = tracks.count
                let take = min(max(limit, 1), count)
                let start = ((offset % count) + count) % count
                if start + take <= count {
                    return Array(tracks[start..<(start + take)])
                }
                return Array(tracks[start..<count] + tracks[0..<(take - (count - start))])
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logPluginFallback(platform: .wy, surface: "hotSongs", error: error)
            }
        }
        return wyTracks(try await NeteaseAPI.hotSongs(limit: limit, offset: offset))
    }

    /// 个性化推荐歌单。
    static func personalizedPlaylists(limit: Int = 30, bypassCache: Bool = false) async throws -> [PlaylistSummary] {
        if let plugin = await pluginPlatform(for: .wy) {
            do {
                return try await plugin.recommendedPlaylists(limit: limit)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logPluginFallback(platform: .wy, surface: "personalizedPlaylists", error: error)
            }
        }
        return try await NeteaseAPI.personalizedPlaylists(limit: limit, bypassCache: bypassCache)
    }

    /// 登录态每日推荐歌单（recommend/resource）。
    static func recommendResourcePlaylists() async throws -> [PlaylistSummary] {
        if let plugin = await pluginPlatform(for: .wy) {
            do {
                return try await plugin.dailyPlaylists()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logPluginFallback(platform: .wy, surface: "dailyPlaylists", error: error)
            }
        }
        return try await NeteaseAPI.recommendResource()
    }

    /// 批量歌曲详情。返回曲目表本身（内置响应的
    /// privileges 不随本入口返回，需要 privileges 的
    /// 调用点保持内置直连或另加入口）。
    static func songDetails(ids: [Int]) async throws -> [Track] {
        guard !ids.isEmpty else { return [] }
        if let plugin = await pluginPlatform(for: .wy) {
            do {
                let tracks = try await plugin.songDetails(ids: ids)
                if !tracks.isEmpty { return pluginTracks(tracks, platform: .wy) }
                throw LXCatalogError.invalidResponse
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logPluginFallback(platform: .wy, surface: "songDetails", error: error)
            }
        }
        return wyTracks(try await NeteaseAPI.songDetails(ids: ids).songs)
    }

    /// 批量歌曲详情（带 privileges 的响应形）。插件供数时
    /// privileges 为 nil（插件协议无此面），内置透传原响应。
    static func songDetailsResponse(ids: [Int]) async throws -> NeteaseAPI.SongDetailResponse {
        guard !ids.isEmpty else {
            return NeteaseAPI.SongDetailResponse(songs: [], privileges: [])
        }
        if let plugin = await pluginPlatform(for: .wy) {
            do {
                let tracks = try await plugin.songDetails(ids: ids)
                if !tracks.isEmpty {
                    return NeteaseAPI.SongDetailResponse(
                        songs: pluginTracks(tracks, platform: .wy), privileges: nil)
                }
                throw LXCatalogError.invalidResponse
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logPluginFallback(platform: .wy, surface: "songDetailsResponse", error: error)
            }
        }
        return try await NeteaseAPI.songDetails(ids: ids)
    }

    /// 云盘歌曲。插件供数时以 cloudTracks 全量页按
    /// offset/limit 切片（插件协议无分页参数），缺能力或
    /// 抛错回退内置。
    static func cloudSongs(limit: Int = 1000, offset: Int = 0) async throws -> NeteaseAPI.CloudResponse {
        if let plugin = await pluginPlatform(for: .wy) {
            do {
                let page = try await plugin.cloudTracks()
                let slice = Array(page.items.dropFirst(max(0, offset)).prefix(max(0, limit)))
                return NeteaseAPI.CloudResponse(
                    data: slice,
                    hasMore: page.hasMore || offset + slice.count < page.items.count,
                    size: page.size, maxSize: page.maxSize)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logPluginFallback(platform: .wy, surface: "cloudSongs", error: error)
            }
        }
        return try await NeteaseAPI.cloudSongs(limit: limit, offset: offset)
    }

    /// 歌单全量曲目（官方顺序）。详情曲目不足 trackIds
    /// 时按缺失 id 分片补齐（按出现次数配对，不按位置
    /// 切片，中间不可解析的 id 不错位其余曲目）。
    static func fullPlaylistTracks(source: LXCatalogPlatform, id: String) async throws -> [Track] {
        guard source == .wy, let playlistID = Int(id) else {
            return try await playlistDetail(source: source, id: id).tracks
        }
        let response = try await playlistDetail(playlistID: playlistID)
        var tracks = response.playlist.tracks
        let allIDs = response.playlist.trackIds.map(\.id)
        guard tracks.count < allIDs.count else { return tracks }
        var loadedOccurrences: [Int: Int] = [:]
        for track in tracks { loadedOccurrences[track.id, default: 0] += 1 }
        var missing: [Int] = []
        for trackID in allIDs {
            if let count = loadedOccurrences[trackID], count > 0 {
                loadedOccurrences[trackID] = count - 1
            } else {
                missing.append(trackID)
            }
        }
        var fetched: [Track] = []
        for chunkStart in stride(from: 0, to: missing.count, by: 100) {
            let chunk = Array(missing.dropFirst(chunkStart).prefix(100))
            fetched += (try? await songDetailsResponse(ids: chunk))?.songs ?? []
        }
        guard !fetched.isEmpty else { return tracks }
        var pool: [Int: [Track]] = [:]
        for track in tracks + fetched { pool[track.id, default: []].append(track) }
        tracks = allIDs.compactMap { trackID in
            guard var bucket = pool[trackID], !bucket.isEmpty else { return nil }
            let track = bucket.removeFirst()
            pool[trackID] = bucket
            return track
        }
        return tracks
    }

    /// 相似歌曲本地轮换切片（fix166）：simiSong 服务端
    /// 固定窗口且忽略 limit/offset，dropFirst(offset) 在
    /// 窗口 ≤ offset 时整批为 0（build-165 日志 offset=5
    /// count=0）。改为窗口内旋转：offset 只决定起点，
    /// 超过窗口长度回绕，窗口非空时永不返回空。
    private static func rotatedSimilarSlice(_ tracks: [Track],
                                            limit: Int, offset: Int) -> [Track] {
        guard !tracks.isEmpty else { return [] }
        let start = max(0, offset) % tracks.count
        let rotated = Array(tracks[start...]) + Array(tracks[..<start])
        return Array(rotated.prefix(max(1, limit)))
    }

    /// 相似歌曲。插件无 offset，按 limit+offset 拉取后
    /// 客户端轮换切片（服务端请求不带 offset）。
    static func similarSongs(track: Track, limit: Int = 30, offset: Int = 0) async throws -> [Track] {
        if let plugin = await pluginPlatform(for: .wy) {
            do {
                await pluginBridge(plugin).remember(track)
                let tracks = try await plugin.similarSongs(
                    id: track.id, limit: limit + max(0, offset))
                return rotatedSimilarSlice(pluginTracks(tracks, platform: .wy),
                                           limit: limit, offset: offset)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logPluginFallback(platform: .wy, surface: "similarSongs", error: error)
            }
        }
        return wyTracks(try await NeteaseAPI.similarSongs(id: track.id, limit: limit, offset: offset))
    }

    /// 歌手简介。插件时走 artistDetail 的 briefDesc
    /// （插件无全文，不编造）；无插件走官方全文。
    static func artistIntroduction(artistID: Int) async -> String? {
        if let plugin = await pluginPlatform(for: .wy) {
            do {
                let page = try await plugin.artistDetail(id: artistID)
                let brief = (page.artist.briefDesc ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return brief.isEmpty ? nil : brief
            } catch is CancellationError {
                return nil
            } catch {
                logPluginFallback(platform: .wy, surface: "artistIntroduction", error: error)
            }
        }
        return await NeteaseAPI.artistIntroduction(id: artistID)
    }

    /// 专辑动态信息（收藏数等）。插件无此能力：插件
    /// 接管时返回 nil，页面隐藏动态信息；无插件走内置。
    static func albumDynamic(albumID: Int) async -> NeteaseAPI.AlbumDynamicResponse? {
        if await pluginPlatform(for: .wy) != nil { return nil }
        return try? await NeteaseAPI.albumDynamic(id: albumID)
    }

    /// 歌单详情（网易云原生形态）。插件响应的
    /// privileges 为 nil（插件不提供特权表）。
    static func playlistDetail(playlistID: Int) async throws -> NeteaseAPI.PlaylistDetailResponse {
        if let plugin = await pluginPlatform(for: .wy) {
            do {
                var detail = try await plugin.playlistDetail(id: playlistID).detail
                detail.tracks = pluginTracks(detail.tracks, platform: .wy)
                return NeteaseAPI.PlaylistDetailResponse(playlist: detail, privileges: nil)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logPluginFallback(platform: .wy, surface: "playlistDetail", error: error)
            }
        }
        return try await NeteaseAPI.playlistDetail(id: playlistID)
    }

    /// 歌单前几首预览（轮换封面用）。插件无预览成员，
    /// 以详情曲目截取（成本为一次详情拉取）。
    static func playlistPreview(playlistID: Int, limit: Int = 8) async throws -> [Track] {
        if let plugin = await pluginPlatform(for: .wy) {
            do {
                let detail = try await plugin.playlistDetail(id: playlistID).detail
                return Array(pluginTracks(detail.tracks, platform: .wy).prefix(max(1, limit)))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logPluginFallback(platform: .wy, surface: "playlistPreview", error: error)
            }
        }
        return wyTracks(try await NeteaseAPI.playlistPreview(id: playlistID, limit: limit))
    }

    /// 歌单轻量简介（名称 + 封面）。
    static func playlistBrief(playlistID: Int) async throws -> NeteaseAPI.PlaylistBrief.Body {
        if let plugin = await pluginPlatform(for: .wy) {
            do {
                let detail = try await plugin.playlistDetail(id: playlistID).detail
                return NeteaseAPI.PlaylistBrief.Body(
                    id: detail.id, name: detail.name, coverImgUrl: detail.coverImgUrl)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logPluginFallback(platform: .wy, surface: "playlistBrief", error: error)
            }
        }
        return try await NeteaseAPI.playlistBrief(id: playlistID)
    }

    /// 官方榜单（页面现行 ToplistItem 口径）。插件路只拉榜单列表：
    /// 预览行（前三歌名/歌手）改由 toplistPreviews 按需并行补齐，
    /// 不再对全部榜单串行逐张 invoke（66 张 × 单次往返曾达 11s）。
    static func toplists(bypassCache: Bool = false) async throws -> [ToplistItem] {
        if let plugin = await pluginPlatform(for: .wy) {
            do {
                let charts = try await pluginToplists(plugin, bypassCache: bypassCache)
                let items = await plugin.toplistItems(summaries: charts)
                if !items.isEmpty { return items }
                throw LXCatalogError.invalidResponse
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logPluginFallback(platform: .wy, surface: "toplists", error: error)
            }
        }
        return try await NeteaseAPI.toplists(bypassCache: bypassCache)
    }

    /// 官方榜预览批量拉取：有界并发（上限 4，JS 队列串行执行 CPU
    /// 切片、网络等待重叠），单张 4s 超时丢弃不拖整批；返回
    /// id → 真实曲目（调用方取前 3 做分页预览、同步回填
    /// ToplistItem.tracks 字符串行）。插件无 getToplistPreview
    /// 能力时返回空字典，调用方回退 playlistPreview 全量详情路。
    static func toplistPreviews(ids: [Int]) async -> [Int: [Track]] {
        guard let plugin = await pluginPlatform(for: .wy), !ids.isEmpty else { return [:] }
        let cap = 4
        return await withTaskGroup(of: (Int, [Track]).self) { group in
            var nextIndex = 0
            for _ in 0..<min(cap, ids.count) {
                let id = ids[nextIndex]
                nextIndex += 1
                group.addTask {
                    let preview = try? await plugin.toplistPreview(id: id, timeout: 4)
                    return (id, (preview ?? nil)?.songs ?? [])
                }
            }
            var byID: [Int: [Track]] = [:]
            for await (id, tracks) in group {
                if !tracks.isEmpty { byID[id] = pluginTracks(tracks, platform: .wy) }
                if nextIndex < ids.count {
                    let nextID = ids[nextIndex]
                    nextIndex += 1
                    group.addTask {
                        let preview = try? await plugin.toplistPreview(id: nextID, timeout: 4)
                        return (nextID, (preview ?? nil)?.songs ?? [])
                    }
                }
            }
            return byID
        }
    }

    /// 歌单广场分类分页。
    static func topPlaylists(category: String, order: String = "hot",
                             limit: Int = 50, offset: Int = 0,
                             bypassCache: Bool = false)
        async throws -> (playlists: [PlaylistSummary], total: Int?, hasMore: Bool) {
        if let plugin = await pluginPlatform(for: .wy) {
            do {
                return try await plugin.categoryPlaylists(
                    category: category, order: order, limit: limit, offset: offset)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logPluginFallback(platform: .wy, surface: "categoryPlaylists", error: error)
            }
        }
        let response = try await NeteaseAPI.topPlaylists(
            category: category, order: order, limit: limit, offset: offset,
            bypassCache: bypassCache)
        return (response.playlists, response.total,
                response.more ?? (response.playlists.count >= limit))
    }

    /// 精品歌单（游标分页）。
    static func highQualityPlaylists(category: String = "全部", limit: Int = 50,
                                     before: Int = 0, bypassCache: Bool = false)
        async throws -> (playlists: [PlaylistSummary], before: Int?, hasMore: Bool) {
        if let plugin = await pluginPlatform(for: .wy) {
            do {
                return try await plugin.highQualityPlaylists(
                    category: category, limit: limit, before: before)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logPluginFallback(platform: .wy, surface: "highQualityPlaylists", error: error)
            }
        }
        let response = try await NeteaseAPI.highQualityPlaylists(
            category: category, limit: limit, before: before, bypassCache: bypassCache)
        return (response.playlists, response.lasttime, response.more ?? false)
    }

    /// 歌手详情（歌手 + 热门歌曲）。
    static func artistDetail(artistID: Int) async throws -> NeteaseAPI.ArtistResponse {
        if let plugin = await pluginPlatform(for: .wy) {
            do {
                let page = try await plugin.artistDetail(id: artistID)
                return NeteaseAPI.ArtistResponse(
                    artist: page.artist,
                    hotSongs: pluginTracks(page.hotSongs, platform: .wy))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logPluginFallback(platform: .wy, surface: "artistDetail", error: error)
            }
        }
        return try await NeteaseAPI.artist(id: artistID)
    }

    /// 歌手全部歌曲分页。插件无官方总量，total 为 nil
    /// （页面如实标注已加载数）。
    static func artistSongs(artistID: Int, limit: Int = 50,
                            offset: Int = 0) async throws -> NeteaseAPI.ArtistSongsResponse {
        if let plugin = await pluginPlatform(for: .wy) {
            do {
                let result = try await plugin.artistTracks(
                    id: artistID, limit: limit, offset: offset)
                let tracks = pluginTracks(result.tracks, platform: .wy)
                return NeteaseAPI.ArtistSongsResponse(
                    tracks: tracks, total: nil, more: result.hasMore,
                    rawCount: tracks.count)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logPluginFallback(platform: .wy, surface: "artistTracks", error: error)
            }
        }
        return try await NeteaseAPI.artistSongs(id: artistID, limit: limit, offset: offset)
    }

    /// 歌手专辑分页。
    static func artistAlbums(artistID: Int, limit: Int = 100,
                             offset: Int = 0) async throws -> NeteaseAPI.ArtistAlbumsResponse {
        if let plugin = await pluginPlatform(for: .wy) {
            do {
                let result = try await plugin.artistAlbums(
                    id: artistID, limit: limit, offset: offset)
                return NeteaseAPI.ArtistAlbumsResponse(
                    hotAlbums: result.albums, more: result.hasMore)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logPluginFallback(platform: .wy, surface: "artistAlbums", error: error)
            }
        }
        return try await NeteaseAPI.artistAlbums(id: artistID, limit: limit, offset: offset)
    }

    /// 相似歌手。
    static func similarArtists(artistID: Int) async throws -> [ArtistSummary] {
        if let plugin = await pluginPlatform(for: .wy) {
            do {
                return try await plugin.similarArtists(id: artistID)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logPluginFallback(platform: .wy, surface: "similarArtists", error: error)
            }
        }
        return try await NeteaseAPI.similarArtists(id: artistID)
    }

    /// 歌手别名（歌词匹配用）。
    static func artistAliases(artistID: Int) async throws -> [String] {
        if let plugin = await pluginPlatform(for: .wy) {
            do {
                let aliases = try await plugin.artistAliases(id: artistID)
                if !aliases.isEmpty { return aliases }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logPluginFallback(platform: .wy, surface: "artistAliases", error: error)
            }
        }
        return try await NeteaseAPI.artistAliases(id: artistID)
    }

    /// 专辑详情。
    static func albumDetail(albumID: Int) async throws -> AlbumDetailResponse {
        if let plugin = await pluginPlatform(for: .wy) {
            do {
                let detail = try await plugin.albumDetail(id: albumID)
                return AlbumDetailResponse(
                    album: detail.album,
                    songs: pluginTracks(detail.songs, platform: .wy))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logPluginFallback(platform: .wy, surface: "albumDetail", error: error)
            }
        }
        return try await NeteaseAPI.album(id: albumID)
    }

    /// 听歌排行（周/全部）。插件以当前插件账号为准。
    static func playRecords(userID: Int, week: Bool) async throws -> [PlayRecordItem] {
        if let plugin = await pluginPlatform(for: .wy) {
            do {
                let activeID = await plugin.activeUserID
                let accountID = activeID.isEmpty ? String(userID) : activeID
                return try await plugin.playRanking(userID: accountID, week: week)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logPluginFallback(platform: .wy, surface: "playRanking", error: error)
            }
        }
        return try await NeteaseAPI.playRecords(uid: userID, week: week)
    }

    /// QQ 听歌排行（插件独有面；无插件抛 unsupported，
    /// 页面保持现行空态）。
    static func listeningRank(period: Int) async throws -> [PlayRecordItem] {
        guard let plugin = await pluginPlatform(for: .tx) else {
            throw LXCatalogError.unsupported
        }
        return try await plugin.listeningRank(period: period)
    }

    // MARK: - Page-facing platform overloads (stage 3 integration)

    /// One radar playlist row for the home page (title/subtitle
    /// already split the way the page renders them).
    struct LXRadarPlaylist: Sendable {
        let id: Int
        let title: String
        let subtitle: String?
        let coverURL: String?
    }

    /// One listening-rank period a plugin declares.
    struct RankingPeriod: Sendable {
        let title: String
        let value: Int
    }

    /// Official radar playlist ids (the home page's former
    /// in-page table; the plugin path supersedes it).
    private static let officialRadarPlaylistIDs = [
        3_136_952_023, 2_829_883_282, 2_829_816_518, 2_829_896_389,
        2_829_920_189, 5_320_167_908, 5_327_906_368, 5_341_776_086,
        5_362_359_247, 5_300_458_264,
    ]

    static func dailyRecommendSongs(platform: LXCatalogPlatform = .wy,
                                    afresh: Bool = false) async throws -> [Track] {
        try await dailySongs(afresh: afresh)
    }

    static func hotSongs(platform: LXCatalogPlatform = .wy,
                         limit: Int = 30, offset: Int = 0) async throws -> [Track] {
        try await hotSongs(limit: limit, offset: offset)
    }

    static func toplists(platform: LXCatalogPlatform = .wy,
                         bypassCache: Bool = false) async throws -> [ToplistItem] {
        try await toplists(bypassCache: bypassCache)
    }

    static func topArtists(platform: LXCatalogPlatform = .wy,
                           limit: Int = 100) async throws -> [ArtistSummary] {
        try await topArtists(limit: limit)
    }

    static func newAlbums(platform: LXCatalogPlatform = .wy,
                          limit: Int = 30, offset: Int = 0) async throws -> [AlbumSummary] {
        try await newAlbums(limit: limit, offset: offset)
    }

    /// Radar playlists, non-throwing: partial failures keep the
    /// successes (the page's former per-id `try?` semantics).
    /// Names arrive as "今天从《…》听起|私人雷达" and split into
    /// subtitle/title; a plugin-provided subtitle wins as-is.
    static func radarPlaylists(platform: LXCatalogPlatform = .wy) async -> [LXRadarPlaylist] {
        let items = (try? await radarPlaylists(fallbackIDs: officialRadarPlaylistIDs)) ?? []
        return items.map { item in
            if let subtitle = item.subtitle {
                return LXRadarPlaylist(
                    id: item.summary.id, title: item.summary.name,
                    subtitle: subtitle, coverURL: item.summary.coverURL)
            }
            let parts = item.summary.name.components(separatedBy: "|")
            let title = parts.count > 1 ? parts.last! : (item.summary.name.isEmpty ? "雷达歌单" : item.summary.name)
            let subtitle: String? = parts.count > 1 ? parts.dropLast().joined(separator: "|") : nil
            return LXRadarPlaylist(
                id: item.summary.id, title: title,
                subtitle: subtitle, coverURL: item.summary.coverURL)
        }
    }

    static func playlistPreview(platform: LXCatalogPlatform = .wy,
                                id: Int, limit: Int = 8) async throws -> [Track] {
        try await playlistPreview(playlistID: id, limit: limit)
    }

    /// Batch song details in input order (callers attribute
    /// covers/seeds by position).
    static func songDetails(platform: LXCatalogPlatform = .wy,
                            ids: [Int]) async throws -> [Track] {
        let tracks = try await songDetails(ids: ids)
        var pool: [Int: [Track]] = [:]
        for track in tracks { pool[track.id, default: []].append(track) }
        return ids.compactMap { id in
            guard var bucket = pool[id], !bucket.isEmpty else { return nil }
            let track = bucket.removeFirst()
            pool[id] = bucket
            return track
        }
    }

    static func similarSongs(platform: LXCatalogPlatform = .wy, id: Int,
                             limit: Int = 30, offset: Int = 0) async throws -> [Track] {
        if let plugin = await pluginPlatform(for: .wy) {
            do {
                let tracks = try await plugin.similarSongs(id: id, limit: limit + max(0, offset))
                return rotatedSimilarSlice(pluginTracks(tracks, platform: .wy),
                                           limit: limit, offset: offset)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logPluginFallback(platform: .wy, surface: "similarSongs", error: error)
            }
        }
        return wyTracks(try await NeteaseAPI.similarSongs(id: id, limit: limit, offset: offset))
    }

    static func recommendResource(platform: LXCatalogPlatform = .wy) async throws -> [PlaylistSummary] {
        try await recommendResourcePlaylists()
    }

    static func personalizedPlaylists(platform: LXCatalogPlatform = .wy, limit: Int = 30,
                                      bypassCache: Bool = false) async throws -> [PlaylistSummary] {
        try await personalizedPlaylists(limit: limit, bypassCache: bypassCache)
    }

    static func personalFM(platform: LXCatalogPlatform = .wy) async throws -> [Track] {
        try await personalFM()
    }

    static func intelligenceList(platform: LXCatalogPlatform = .wy,
                                 songID: Int, playlistID: Int) async throws -> [Track] {
        if let plugin = await pluginPlatform(for: .wy) {
            do {
                return pluginTracks(
                    try await plugin.intelligenceList(songID: songID, playlistID: playlistID),
                    platform: .wy)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logPluginFallback(platform: .wy, surface: "intelligenceList", error: error)
            }
        }
        return wyTracks(try await NeteaseAPI.intelligenceList(songID: songID, playlistID: playlistID))
    }

    /// Playlist name + full track list for playback entry points.
    static func playlistTracks(platform: LXCatalogPlatform = .wy,
                               id: Int) async throws -> (name: String, tracks: [Track]) {
        let response = try await playlistDetail(playlistID: id)
        var tracks = response.playlist.tracks
        if tracks.count < response.playlist.trackIds.count {
            tracks = try await fullPlaylistTracks(source: .wy, id: String(id))
        }
        return (response.playlist.name, tracks)
    }

    static func highQualityPlaylists(platform: LXCatalogPlatform = .wy, category: String = "全部",
                                     limit: Int = 50, before: Int = 0, bypassCache: Bool = false)
        async throws -> (playlists: [PlaylistSummary], lasttime: Int?, more: Bool?) {
        let result = try await highQualityPlaylists(
            category: category, limit: limit, before: before, bypassCache: bypassCache)
        return (result.playlists, result.before, result.hasMore)
    }

    static func topPlaylists(platform: LXCatalogPlatform = .wy, category: String,
                             order: String = "hot", limit: Int = 50, offset: Int = 0,
                             bypassCache: Bool = false)
        async throws -> (playlists: [PlaylistSummary], total: Int?, more: Bool?) {
        let result = try await topPlaylists(
            category: category, order: order, limit: limit, offset: offset,
            bypassCache: bypassCache)
        return (result.playlists, result.total, result.hasMore)
    }

    static func personalizedNewSongs(platform: LXCatalogPlatform = .wy,
                                     limit: Int = 10) async throws -> [Track] {
        try await recommendedSongs(limit: limit)
    }

    static func albumSongs(platform: LXCatalogPlatform = .wy, id: Int) async throws -> [Track] {
        try await albumDetail(albumID: id).songs
    }

    static func artistHotSongs(platform: LXCatalogPlatform = .wy, id: Int) async throws -> [Track] {
        try await artistDetail(artistID: id).hotSongs
    }

    /// Short artist description for previews (the full
    /// introduction lives on the artist page). Non-throwing:
    /// failure reads as no description.
    static func artistBriefDesc(platform: LXCatalogPlatform = .wy, id: Int) async -> String? {
        if let plugin = await pluginPlatform(for: .wy) {
            do {
                let page = try await plugin.artistDetail(id: id)
                let brief = (page.artist.briefDesc ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return brief.isEmpty ? nil : brief
            } catch is CancellationError {
                return nil
            } catch {
                logPluginFallback(platform: .wy, surface: "artistBriefDesc", error: error)
            }
        }
        return (try? await NeteaseAPI.artist(id: id))?.artist.briefDesc
    }

    /// 405 backoff recognizer: the catalogue's own rateLimited
    /// case and NetEase's 405 both count (page backoff semantics
    /// unchanged from the built-in era).
    static func isRateLimited(_ error: Error) -> Bool {
        if let catalogError = error as? LXCatalogError, catalogError.isRateLimited {
            return true
        }
        return NeteaseAPI.isRateLimited(error)
    }

    static func playRanking(platform: LXCatalogPlatform = .wy,
                            uid: Int, week: Bool) async throws -> [PlayRecordItem] {
        try await playRecords(userID: uid, week: week)
    }

    /// Rank periods the serving plugin declares (empty without
    /// an enabled plugin; the page keeps its honest empty state).
    @MainActor
    static func rankingPeriods(platform: LXCatalogPlatform) -> [RankingPeriod] {
        let provider: MusicProvider?
        switch platform {
        case .wy: provider = .netease
        case .tx: provider = .qq
        case .kg, .kw, .aggregate: provider = nil
        }
        guard let provider,
              let plugin = PluginManager.shared.platform(for: provider) else { return [] }
        return plugin.descriptor.rankingPeriods.map {
            RankingPeriod(title: $0.title, value: $0.value)
        }
    }

    static func listeningRank(platform: LXCatalogPlatform,
                              period: Int) async throws -> [PlayRecordItem] {
        try await listeningRank(period: period)
    }

    // MARK: - Comments (stage 3 batch C)

    private static func commentPlatform(for track: Track) -> LXCatalogPlatform? {
        let source = (track.source ?? track.sourceMetadata["source"] ?? "").lowercased()
        switch source {
        case "wy", "netease", "163": return .wy
        case "tx", "qq", "qqmusic": return .tx
        default: return nil
        }
    }

    /// 歌曲评论（只读）。QQ 内置无评论接口：无插件时
    /// 抛 unsupported，页面保持现行网页评论入口。
    static func comments(track: Track, sort: PluginCommentSort = .hot,
                         offset: Int = 0, limit: Int = 50) async throws -> PluginCommentsPage {
        guard let platform = commentPlatform(for: track) else {
            throw LXCatalogError.unsupported
        }
        if let plugin = await pluginPlatform(for: platform) {
            do {
                return try await plugin.comments(
                    for: track, sort: sort, offset: offset, limit: limit, before: 0)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logPluginFallback(platform: platform, surface: "comments", error: error)
                if platform == .tx { throw error }
            }
        }
        guard platform == .wy else { throw LXCatalogError.unsupported }
        let response = try await NeteaseAPI.comments(
            for: track.id, limit: limit, offset: offset,
            order: sort == .newest ? .latest : .hot)
        func convert(_ item: NeteaseAPI.CommentItem) -> PluginComment {
            PluginComment(
                id: String(item.id), content: item.content,
                time: Date(timeIntervalSince1970: Double(item.time ?? 0) / 1000),
                likedCount: item.likedCount, liked: false,
                user: PluginCommentUser(
                    id: "", nickname: item.user?.nickname ?? "", avatarURL: nil),
                replyToNickname: nil, replyToContent: nil)
        }
        return PluginCommentsPage(
            comments: response.comments.map(convert),
            hotComments: (response.topComments + response.hotComments).map(convert),
            total: response.total ?? response.comments.count,
            hasMore: (response.total ?? 0) > offset + response.comments.count)
    }

    /// 发表评论。写操作：插件抛错不回退内置。
    static func postComment(track: Track, content: String) async throws {
        guard let platform = commentPlatform(for: track) else {
            throw LXCatalogError.unsupported
        }
        if let plugin = await pluginPlatform(for: platform) {
            try await plugin.postComment(track: track, content: content, replyingTo: nil)
            return
        }
        guard platform == .wy else { throw LXCatalogError.unsupported }
        try await NeteaseAPI.addComment(songID: track.id, content: content)
    }

    /// 评论点赞（插件独有面）。
    static func likeComment(track: Track, commentID: String, liked: Bool) async throws {
        guard let platform = commentPlatform(for: track),
              let plugin = await pluginPlatform(for: platform) else {
            throw LXCatalogError.unsupported
        }
        try await plugin.likeComment(track: track, commentID: commentID, liked: liked)
    }

    /// 删除评论（插件独有面）。
    static func deleteComment(track: Track, commentID: String) async throws {
        guard let platform = commentPlatform(for: track),
              let plugin = await pluginPlatform(for: platform) else {
            throw LXCatalogError.unsupported
        }
        try await plugin.deleteComment(track: track, commentID: commentID)
    }

    /// QQ's newer playlist endpoint (the one y.qq.com itself uses now). It returns the same song shape as the old
    /// one and also serves the playlists the old one refuses.
    static func qqPlaylistDetail(id: String) async throws -> LXPlaylistDetail {
        guard let dissID = Int(id) else { throw LXCatalogError.invalidResponse }
        let body = try JSONSerialization.data(withJSONObject: [
            "comm": ["ct": 24, "cv": 0, "uin": "0"],
            "disslist": ["module": "music.srfDissInfo.aiDissInfo", "method": "uniform_get_Dissinfo",
                         "param": ["disstid": dissID, "userinfo": 1, "tag": 1, "orderlist": 1,
                                   "song_begin": 0, "song_num": 1000, "onlysonglist": 0,
                                   "enc_host_uin": ""] as [String: Any]] as [String: Any],
        ] as [String: Any])
        let root = try await fetchObject(URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg")!, method: "POST", body: body,
                                         headers: ["Content-Type": "application/json",
                                                   "Referer": "https://y.qq.com/"]) as? [String: Any]
        let data = (root?["disslist"] as? [String: Any])?["data"] as? [String: Any]
        let rawTracks = data?["songlist"] as? [[String: Any]] ?? []
        let tracks = rawTracks.compactMap { track(from: $0, source: .tx) }
        guard !tracks.isEmpty else { throw LXCatalogError.invalidResponse }
        let info = data?["dirinfo"] as? [String: Any]
        let creator = (info?["creator"] as? [String: Any]).flatMap { text($0["nick"]) }
        return LXPlaylistDetail(id: id, name: text(info?["title"]) ?? "QQ 音乐歌单",
                                coverURL: normalizedImageURL(firstText(info?["picurl"], info?["picurl2"])),
                                description: text(info?["desc"]), author: creator ?? text(info?["host_nick"]),
                                playCount: int(info?["visitnum"]) ?? 0, tracks: tracks, source: .tx)
    }
}

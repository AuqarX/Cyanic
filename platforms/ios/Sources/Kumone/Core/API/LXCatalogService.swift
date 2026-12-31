import Foundation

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
    /// 汽水音乐：第三登录平台（插件唯一供数，id=qishui）。
    /// 未装插件/未登录时落明确不可用空态，不假装可用；
    /// 聚合搜索腿仅在插件在场时加入（activeLegs 裁剪）。
    case qs

    /// Full catalogue platforms with account surfaces. The
    /// search-only sources stay out so home, explore, library
    /// and profile platform switching keeps its wy/tx scope.
    static var catalogueCases: [LXCatalogPlatform] {
        [.tx, .wy, .qs]
    }

    /// Search-page sources in display order: aggregate first
    /// (the default), then the full platforms, then the
    /// search-only sources.
    static var searchCases: [LXCatalogPlatform] {
        [.aggregate, .wy, .tx, .qs, .kg, .kw]
    }

    /// Sources the aggregate search fans out to.
    static var aggregateLegs: [LXCatalogPlatform] {
        [.wy, .tx, .qs, .kg, .kw]
    }

    /// True for the search-only sources (no account surface).
    var isSearchOnly: Bool {
        switch self {
        case .kg, .kw: return true
        case .aggregate, .tx, .wy, .qs: return false
        }
    }

    /// True when this source can stream full tracks itself
    /// (official account chain, anonymous direct link or LX
    /// script resolution). Aggregate ranking prefers
    /// playable sources for the same recording.
    var isPlayableSource: Bool {
        switch self {
        case .wy, .tx, .qs, .kg, .kw: return true
        case .aggregate: return false
        }
    }

    /// 阶段4：该平台插件当前是否在场（enabled）。
    /// wy/tx 现查 PluginManager（不缓存，安装/启停
    /// 即时生效）；kg/kw 为内置搜索源恒在场；
    /// aggregate 由各腿裁剪决定，恒 true。
    @MainActor var isPluginAvailable: Bool {
        switch self {
        case .wy: return PluginManager.shared.platform(for: .netease) != nil
        case .tx: return PluginManager.shared.platform(for: .qq) != nil
        case .qs: return PluginManager.shared.platform(for: .qishui) != nil
        case .kg, .kw, .aggregate: return true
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
        case .qs: return "汽水音乐"
        }
    }
    var sourceID: String? {
        switch self {
        case .aggregate: return nil
        case .tx: return "tx"
        case .wy: return "wy"
        case .kg: return "kg"
        case .kw: return "kw"
        case .qs: return "qs"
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
        case "qs", "qishui": return "汽水音乐"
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
    /// 阶段4：该平台插件未安装/未启用（或已崩溃停用），
    /// 无内置供数可回退。页面据此引导去插件管理。
    case platformUnavailable

    var errorDescription: String? {
        switch self {
        case .invalidResponse: return "平台返回了无法识别的结果"
        case .unsupported: return "当前平台暂不支持此功能"
        case .unavailable: return "搜索服务暂时不可用"
        case .rateLimited: return "操作频繁，请稍候再试 (接口错误 405)"
        case .platformUnavailable: return "该平台插件未启用"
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

    // MARK: - Plugin platform routing (stage 4: plugin single path)

    /// LX catalogue platform → plugin provider. The three
    /// account platforms are plugin-served; kg/kw stay on
    /// their built-in search-only clients.
    static func pluginProvider(for platform: LXCatalogPlatform) -> MusicProvider? {
        switch platform {
        case .wy: return .netease
        case .tx: return .qq
        case .qs: return .qishui
        case .kg, .kw, .aggregate: return nil
        }
    }

    /// The enabled plugin platform for a catalogue platform,
    /// looked up fresh on every call (stage 3 switching
    /// semantics: never cache the platform instance, so an
    /// enable/disable/crash takes effect on the next call).
    /// Nil means no enabled plugin serves this platform:
    /// throwing callers throw `platformUnavailable`,
    /// non-throwing callers return their empty value.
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
    /// 下一轮重试不吃失败结果。fix223 F11：bypass
    /// 也不绕过 10 秒内的同代请求——推荐页核心区
    /// 与补充区同 generation 并发问同一张榜单列表
    /// 时，fresh 刷新只发一份 invoke（榜单列表本
    /// 身更新慢，10 秒内复用无数据差）。
    private static func pluginToplists(_ plugin: ScriptPlatform,
                                       bypassCache: Bool = false) async throws -> [PlaylistSummary] {
        let entry: PluginToplistsCacheEntry = await MainActor.run {
            let maxAge: TimeInterval = bypassCache ? 10 : 60
            if let cached = pluginToplistsCache,
               cached.pluginID == ObjectIdentifier(plugin),
               Date().timeIntervalSince(cached.at) < maxAge {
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

    /// Plugin failure journal (stage 4): the plugin is
    /// the only supply path, so a throw is journaled once
    /// under the 插件 category and then surfaces to the
    /// caller unchanged. One line per failure.
    private static func logPluginFailure(platform: LXCatalogPlatform, surface: String, error: Error) {
        // 取消静默（build-164）：取消不是供数失败，不记日志。
        if error is CancellationError { return }
        if let pluginError = error as? PluginError,
           pluginError.code == "cancelled" || pluginError.code == "canceled" { return }
        let detail = "platform=\(platform.rawValue) surface=\(surface) error=\(String(describing: error))"
        // An unregistered capability is not a supply
        // failure: the plugin simply does not declare
        // this surface (info line only).
        let unsupported: Bool = {
            if let platformError = error as? PluginPlatformError,
               case .unsupported = platformError { return true }
            return false
        }()
        Task { @MainActor in
            DiagnosticLogStore.shared.append(
                level: unsupported ? .info : .warning, category: "插件",
                message: unsupported ? "目录·插件未声明该能力" : "目录·插件供数失败",
                detail: detail, runCategory: .network)
        }
    }

    /// Plugin tracks enriched to the catalogue metadata
    /// shape: the bridge stamps `songmid`/`albumId`/
    /// `plugin_data`; QQ consumers (dynamic cover, artist
    /// resolution, album matching) also read `albumMid`/
    /// `singerMid`/`coverURL`. Fill the aliases so plugin
    /// rows carry every key downstream readers expect.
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
    /// registry, so detail routing keeps working with the
    /// same string.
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

        // Keep the page cap at the catalogue boundary so
        // every caller (songs, artists, albums and
        // cross-source matching) gets the same behavior.
        let requestLimit = max(1, min(limit, platform == .tx ? 50 : 100))
        // Single-shot per attempt (stage 4): NetEase
        // rate-limits search aggressively (405), and a
        // blind second attempt would double every empty
        // result and re-fire into the limit window.
        // Recovery is the search UI's delayed backoff
        // retry, not this wrapper.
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

    /// One diagnostics line per catalogue search attempt,
    /// every platform (stage 4: plugin legs log here too,
    /// so search diagnostics keep one line per request).
    private static func logSearchAttempt(platform: LXCatalogPlatform, keyword: String,
                                         type: String, startedAt: ContinuousClock.Instant,
                                         outcome: String, attempt: Int) {
        SearchRequestLog.log(
            platform: platform.rawValue, keyword: keyword, type: type,
            elapsedMS: SearchRequestLog.milliseconds(startedAt.duration(to: ContinuousClock.now)),
            outcome: outcome, cacheState: "miss", gateWaitMS: 0, attempt: attempt)
    }

    private static func searchOnceWithTotal(_ keyword: String, platform: LXCatalogPlatform,
                                            page: Int, limit: Int)
        async throws -> (tracks: [Track], total: Int?) {
        switch platform {
        case .kg:
            return try await KugouCatalogClient.searchSongs(
                keyword: keyword, page: page, limit: limit)
        case .kw:
            return try await KuwoCatalogClient.searchSongs(
                keyword: keyword, page: page, limit: limit)
        case .aggregate: throw LXCatalogError.unsupported
        case .wy, .tx, .qs: break
        }
        guard let plugin = await pluginPlatform(for: platform) else {
            throw LXCatalogError.platformUnavailable
        }
        do {
            let result = try await plugin.search(
                keyword, kind: .songs, limit: limit,
                offset: max(0, page - 1) * limit)
            return (pluginTracks(result.songs ?? [], platform: platform),
                    (result.total ?? 0) > 0 ? result.total : nil)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logPluginFailure(platform: platform, surface: "searchSongs", error: error)
            throw error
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
                        let best = NeteaseTrackMatcher.bestCandidate(
                            for: sourceTrack, in: candidates)
                        DiagnosticLogStore.shared.append(
                            level: best == nil ? .warning : .info, category: "跨平台匹配",
                            message: best == nil ? "严格匹配未命中" : "严格匹配命中",
                            detail: "歌曲《\(sourceTrack.name)》→ \(platform.displayName) 候选 \(candidates.count) 首\(best == nil ? "，无同录音候选（歌名/歌手/时长/版本门槛），该平台腿不报" : "")",
                            runCategory: .network)
                        return best
                    }
                } catch is CancellationError {
                    return nil
                } catch {
                    logPluginFailure(platform: platform, surface: "matchingSearch", error: error)
                }
            }
        }

        if let candidates = try? await search(keyword, platform: platform, page: 1, limit: 12),
           !candidates.isEmpty {
            return NeteaseTrackMatcher.bestCandidate(for: sourceTrack, in: candidates)
        }

        if platform == .tx {
            let officialCandidates = await searchQQOfficial(keyword, limit: 12)
            if !officialCandidates.isEmpty {
                return NeteaseTrackMatcher.bestCandidate(for: sourceTrack, in: officialCandidates)
            }
        }

        return nil
    }

    /// Official QQ Music search fallback (no QQ plugin required)
    /// used for cross-platform matching when no QQ search plugin
    /// is installed or enabled.
    private static func searchQQOfficial(_ keyword: String, limit: Int) async -> [Track] {
        guard let url = URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg") else { return [] }
        let payload: [String: Any] = [
            "comm": ["ct": 19, "cv": 1859, "uin": "0", "format": "json"],
            "req_1": [
                "module": "music.search.SearchCgiService",
                "method": "DoSearchForQQMusicDesktop",
                "param": [
                    "query": keyword,
                    "num_per_page": limit,
                    "page_num": 1,
                    "search_type": 0,
                    "grp": 1,
                ],
            ],
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return [] }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        request.setValue("https://y.qq.com", forHTTPHeaderField: "Origin")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let req = root["req_1"] as? [String: Any],
              let reqData = req["data"] as? [String: Any],
              let reqBody = reqData["body"] as? [String: Any],
              let song = reqBody["song"] as? [String: Any],
              let list = song["list"] as? [[String: Any]] else {
            return []
        }
        return list.compactMap { item -> Track? in
            let mid = (item["mid"] as? String ?? item["songmid"] as? String ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !mid.isEmpty else { return nil }
            let name = (item["name"] as? String ?? item["songname"] as? String ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return nil }
            let numericID = (item["id"] as? Int) ?? (item["songid"] as? Int)
            let singerRows = (item["singer"] as? [[String: Any]]) ?? []
            let artists: [ArtistRef] = singerRows.compactMap { s in
                guard let artistName = s["name"] as? String, !artistName.isEmpty else { return nil }
                let artistMid = s["mid"] as? String
                let artistID = (s["id"] as? Int) ?? artistMid.map(PluginModelBridge.intID) ?? 0
                return ArtistRef(id: artistID, name: artistName, picUrl: nil, providerID: artistMid)
            }
            let albumDict = item["album"] as? [String: Any]
            let albumName = (albumDict?["name"] as? String) ?? (item["albumname"] as? String) ?? ""
            let albumMid = (albumDict?["mid"] as? String) ?? (item["albummid"] as? String) ?? ""
            let albumID = (albumDict?["id"] as? Int) ?? (albumMid.isEmpty ? 0 : PluginModelBridge.intID(albumMid))
            let picURL = albumMid.isEmpty ? nil : "https://y.gtimg.cn/music/photo_new/T002R300x300M000\(albumMid).jpg"
            let interval = (item["interval"] as? Int) ?? 0
            let fileDict = item["file"] as? [String: Any]
            let mediaMid = (fileDict?["media_mid"] as? String)
                ?? (item["strMediaMid"] as? String)
                ?? (item["media_mid"] as? String)
            var metadata: [String: String] = [
                "songmid": mid,
                "source": "tx",
            ]
            if let numericID, numericID > 0 {
                metadata["qqSongId"] = String(numericID)
            }
            if let mediaMid, !mediaMid.isEmpty {
                metadata["strMediaMid"] = mediaMid
            }
            let track = Track(
                id: numericID ?? PluginModelBridge.intID(mid),
                name: name,
                artists: artists,
                album: AlbumRef(id: albumID, name: albumName, picUrl: picURL),
                durationMS: interval * 1_000,
                alias: [], transNames: [], fee: 0, mvID: 0, trackNo: 0,
                disc: nil, noCopyright: false, isCloud: false,
                embeddedPrivilege: nil, audioAvailability: .unknown)
            return track.withSource("tx", metadata: metadata)
        }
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
            "plugin_source": pluginProvider(for: platform)?.rawValue ?? platform.rawValue,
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
        // 先拉官方完整曲目表（wy/tx 走插件专辑详情，
        // kg/kw 走各自官方曲目表），顺序与总数均为官方
        // 口径；官方路无结果再走下方搜索过滤路，不因
        // 官方接口抖动丢掉整页。
        if let albumID, !albumID.isEmpty {
            switch source {
            case .wy, .tx, .qs:
                if let plugin = await pluginPlatform(for: source) {
                    do {
                        let bridge = await pluginBridge(plugin)
                        let detail = try await plugin.albumDetail(
                            id: pluginAlbumIntID(albumID, bridge: bridge))
                        if !detail.songs.isEmpty {
                            return pluginTracks(detail.songs, platform: source)
                        }
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        logPluginFailure(platform: source, surface: "albumDetail", error: error)
                    }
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

    /// 专辑真实曲目总数（build128）：wy/tx 走插件专辑
    /// 详情（曲目数与专辑 size 取大）；kg/kw 以官方
    /// 曲目表长度为准并缓存。取不到返回 nil，调用方
    /// 不显示数字，绝不以已加载下限冒充总数。
    static func albumSongCount(source: LXCatalogPlatform,
                               albumID: String) async -> Int? {
        let id = albumID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return nil }
        switch source {
        case .wy, .tx, .qs:
            guard let plugin = await pluginPlatform(for: source) else { return nil }
            do {
                let bridge = await pluginBridge(plugin)
                let detail = try await plugin.albumDetail(
                    id: pluginAlbumIntID(id, bridge: bridge))
                let total = max(detail.songs.count, detail.album.size)
                return total > 0 ? total : nil
            } catch is CancellationError {
                return nil
            } catch {
                logPluginFailure(platform: source, surface: "albumSongCount", error: error)
                return nil
            }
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
            case .aggregate, .tx, .wy, .qs: tracks = []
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
        case .tx, .qs:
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

    private static func normalizedImageURL(_ value: String?, size: Int = 500) -> String? {
        guard var value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }
        if value.hasPrefix("//") { value = "https:" + value }
        value = value.replacingOccurrences(of: "http://", with: "https://")
        value = value.replacingOccurrences(of: "{size}", with: String(size))
        return URL(string: value) == nil ? nil : value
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

    private static func int(_ value: Any?) -> Int? {
        if let value = value as? Int { return value }
        if let value = value as? NSNumber { return value.intValue }
        if let value = value as? String { return Int(value.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return nil
    }

    private static func firstInt(_ values: Any?...) -> Int? {
        values.compactMap(int).first
    }

    private static func artists(from value: String?) -> [ArtistRef] {
        guard let value, !value.isEmpty else { return [] }
        return value.components(separatedBy: CharacterSet(charactersIn: "/,&、;"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .enumerated()
            .map { ArtistRef(id: -($0.offset + 1), name: $0.element) }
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
        case .qs: category = "汽水音乐"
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
        case .qs: category = "汽水音乐"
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

    /// 官方每日推荐歌曲腿（插件 dailySongs）：与歌单池
    /// 无依赖，可并行启动。返回空表示官方腿无货，
    /// 调用方走歌单派生兜底。
    static func recommendedDailyTracks(platform: LXCatalogPlatform, limit: Int = 30,
                                       variety: Bool = false, generation: Int = 0) async -> [Track] {
        guard platform != .aggregate else { return [] }
        let rotation = variety ? max(generation, 1) : generation
        guard let plugin = await pluginPlatform(for: platform) else { return [] }
        let officialTracks: [Track]
        do {
            officialTracks = pluginTracks(try await plugin.dailySongs(), platform: platform)
        } catch is CancellationError {
            return []
        } catch {
            logPluginFailure(platform: platform, surface: "dailySongs", error: error)
            return []
        }
        guard !officialTracks.isEmpty else { return [] }
        // 每日推荐本身按天更新、批内稳定：刷新时窗口轮换
        // 展示顺序，内容仍是官方当日推荐。
        let windowed = rotatedWindow(officialTracks, start: rotation * 10, take: limit)
        logSection(platform, page: "推荐", section: "推荐歌曲",
                   endpoint: "插件 recommendations@1/getDailySongs", count: windowed.count)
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
        case .wy: return "插件 recommendations@1/getRecommendedCollections"
        case .tx: return "插件 coda.browse@1/getCategoryPlaylists(全部)"
        case .qs: return "插件 recommendations@1/getRecommendedCollections"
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
        case "tx", "qq", "qqmusic":
            return try await nativePluginLyrics(for: track, provider: .qq, platform: .tx)
        case "wy", "netease", "163":
            return try await nativePluginLyrics(for: track, provider: .netease, platform: .wy)
        case "qs", "qishui":
            return try await nativePluginLyrics(for: track, provider: .qishui, platform: .qs)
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

    /// Plugin lyrics leg (stage 4): PluginManager.lyrics
    /// serves enabled and matchOnly plugins and returns
    /// the normalized LyricResponse (YRC decoded). No
    /// plugin serving lyrics here throws
    /// `platformUnavailable`; a plugin answer without
    /// lyric text throws `invalidResponse`; plugin
    /// errors surface unchanged.
    private static func nativePluginLyrics(for track: Track, provider: MusicProvider,
                                           platform: LXCatalogPlatform) async throws -> NativeLyrics {
        let manager = await MainActor.run { PluginManager.shared }
        do {
            guard let response = try await manager.lyrics(
                provider: provider, song: providerSong(for: track, provider: provider)) else {
                throw LXCatalogError.platformUnavailable
            }
            DiagnosticLogStore.shared.append(
                level: .info, category: "逐字歌词",
                message: "\(platform.displayName)插件歌词已返回",
                detail: "歌曲《\(track.name)》逐行 \(response.lrc?.lyric?.count ?? 0) 字 逐字 \(response.yrc?.lyric?.count ?? 0) 字",
                runCategory: .network)
            guard response.lrc?.lyric?.isEmpty == false || response.yrc?.lyric?.isEmpty == false else {
                throw LXCatalogError.invalidResponse
            }
            return NativeLyrics(lyric: response.lrc?.lyric ?? response.yrc?.lyric ?? "",
                                tlyric: response.tlyric?.lyric,
                                rlyric: response.romalrc?.lyric,
                                lxlyric: response.yrc?.lyric)
        } catch is CancellationError {
            throw CancellationError()
        } catch let catalogError as LXCatalogError {
            throw catalogError
        } catch {
            logPluginFailure(platform: platform, surface: "nativeLyrics", error: error)
            throw error
        }
    }

    /// Track → the ProviderSong PluginManager.lyrics takes:
    /// the native id rides in the plugin data handle, and a
    /// bridge-stamped `plugin_data` payload round-trips so
    /// the plugin sees the same song it returned.
    private static func providerSong(for track: Track, provider: MusicProvider) -> ProviderSong {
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
            reference: .plugin(provider, data), fee: track.fee)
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
        switch platform {
        case .kg, .kw, .aggregate:
            // Search-only sources have no recommendation
            // surface; home/explore never select them.
            throw LXCatalogError.unsupported
        case .wy, .tx, .qs: break
        }
        guard let plugin = await pluginPlatform(for: platform) else {
            throw LXCatalogError.platformUnavailable
        }
        do {
            let bridge = await pluginBridge(plugin)
            switch platform {
            case .wy, .qs:
                let poolLimit = safePage > 1 ? 100 : limit
                let items = try await plugin.recommendedPlaylists(limit: poolLimit)
                let mapped = items.map { lxPlaylistSummary($0, bridge: bridge, platform: platform) }
                return safePage > 1
                    ? rotatedWindow(mapped, start: (safePage - 1) * 12, take: limit)
                    : mapped
            case .tx:
                // 货架走广场公共池（fix176）：此前第 1 页
                // 用 getRecommendedCollections，与 QQ
                // 专属推荐同源整批，展示层去重把专属
                // 滤空。广场「全部」与专属数据源独立。
                // 插件无分类能力时宿主直连官方广场
                // 供数（fix182），不再回推荐池冒充。
                let routed = try await categoryPlaylistsRouted(
                    platform: platform, category: "全部",
                    order: preferNewest ? "new" : "hot",
                    limit: limit, offset: (safePage - 1) * limit)
                return routed.playlists
            case .kg, .kw, .aggregate:
                throw LXCatalogError.unsupported
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logPluginFailure(platform: platform, surface: "recommendedPlaylists", error: error)
            throw error
        }
    }

    /// 该平台插件当前是否有登录会话（fix170 专属推荐
    /// 歌单的适用判定与首页快照完整性判定共用）。
    static func hasPluginSession(platform: LXCatalogPlatform) async -> Bool {
        guard let plugin = await pluginPlatform(for: platform) else { return false }
        return await MainActor.run { plugin.hasSession }
    }

    /// 「你的专属推荐歌单」（fix170，fix173 改跟随当前
    /// 登录平台）：只问当前平台一个——网易云走每日
    /// 推荐歌单（recommend/resource，插件
    /// coda.browse@1/getDailyCollections），QQ 走插件
    /// 个性化推荐（recommendations@1/
    /// getRecommendedCollections）。插件缺失/未登录/
    /// 未声明能力时回空，不编数据；两平台不再合并
    /// 展示，标识与数据与「音乐动态」同规矩跟随
    /// 当前平台。
    static func personalRecommendedPlaylists(platform: LXCatalogPlatform,
                                             limit: Int = 30)
        async -> (playlists: [LXPlaylistSummary], hasSession: Bool) {
        guard platform == .wy || platform == .tx || platform == .qs,
              let plugin = await pluginPlatform(for: platform) else {
            return ([], false)
        }
        let hasSession = await MainActor.run { plugin.hasSession }
        guard hasSession else { return ([], false) }
        do {
            let bridge = await pluginBridge(plugin)
            let items: [PlaylistSummary]
            let endpoint: String
            switch platform {
            case .wy:
                items = try await plugin.dailyPlaylists()
                endpoint = "插件 coda.browse@1/getDailyCollections"
            case .tx, .qs:
                items = try await plugin.recommendedPlaylists(limit: limit)
                endpoint = "插件 recommendations@1/getRecommendedCollections"
            default:
                return ([], hasSession)
            }
            let mapped = items.map {
                lxPlaylistSummary($0, bridge: bridge, platform: platform)
            }
            logSection(platform, page: "推荐", section: "专属推荐歌单",
                       endpoint: endpoint, count: mapped.count)
            var seen = Set<String>()
            let deduped = mapped.filter { seen.insert($0.compositeKey).inserted }
            return (deduped, hasSession)
        } catch is CancellationError {
            return ([], hasSession)
        } catch {
            logPluginFailure(platform: platform,
                             surface: "personalPlaylists", error: error)
            return ([], hasSession)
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
        switch platform {
        case .kg, .kw, .aggregate: throw LXCatalogError.unsupported
        case .wy, .tx, .qs: break
        }
        guard await pluginPlatform(for: platform) != nil else {
            throw LXCatalogError.platformUnavailable
        }
        let routed = try await categoryPlaylistsRouted(
            platform: platform,
            category: category == "最新" ? "全部" : category,
            order: newest ? "new" : "hot",
            limit: limit, offset: (effectivePage - 1) * limit)
        if !routed.playlists.isEmpty { return routed.playlists }
        return try await searchSonglists(
            category, platform: platform, page: effectivePage, limit: limit)
    }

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

    /// 歌手曲目全量语料缓存（fix170）：语料构建
    /// （分页探测+专辑聚合）按歌手只跑一次，全部
    /// 歌曲页与页内搜索切片共用；官方总量单独缓存。
    private actor ArtistCorpusCache {
        private var corpora: [String: (tracks: [Track], total: Int?)] = [:]
        private var totals: [String: Int] = [:]

        func entry(_ key: String) -> (tracks: [Track], total: Int?)? {
            corpora[key]
        }

        func store(_ key: String, _ corpus: (tracks: [Track], total: Int?)) {
            if corpora.count > 20 { corpora.removeAll() }
            corpora[key] = corpus
            if let total = corpus.total { totals[key] = total }
        }

        func total(_ key: String) -> Int? { totals[key] }

        func storeTotal(_ key: String, _ value: Int) { totals[key] = value }
    }

    private static let artistCorpusCache = ArtistCorpusCache()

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
        if platform == .wy || platform == .tx || platform == .qs {
            guard await pluginPlatform(for: platform) != nil else {
                throw LXCatalogError.platformUnavailable
            }
            let routed = try await categoryPlaylistsRouted(
                platform: platform, category: category,
                order: preferNewest ? "new" : "hot",
                limit: limit, offset: (effectivePage - 1) * limit)
            if !routed.playlists.isEmpty {
                logSection(platform, page: "发现", section: "分类歌单·\(category)",
                           endpoint: routed.endpoint,
                           count: routed.playlists.count)
                // 宿主分类内容无官方排序参数（fix182）：
                // 与搜索回退同口径标记，Explore 对已
                // 加载全集客户端排序。
                return (routed.playlists, !routed.officialOrder)
            }
            // 插件分类为空：搜索回退路无官方排序参数，
            // 回基础序并标记 searchFallback，Explore 对
            // 已加载全集客户端排序（分页游标按基础序推进）。
            let searched = try await searchSonglists(
                category, platform: platform, page: effectivePage, limit: limit)
            return (searched, true)
        }
        return (try await searchSonglists(category, platform: platform, page: effectivePage, limit: limit), false)
    }

    /// 分类歌单统一供数（fix182）：网易云走插件
    /// coda.browse@1/getCategoryPlaylists；QQ 插件
    /// 支持分类能力时走插件，插件不支持（能力未
    /// 注册）或返回为空时宿主直连 QQ 官方歌单
    /// 广场接口供数（分类树全量、分类内容分页、
    /// 广场全部官方排序），插件其余错误也先试
    /// 宿主、宿主失败才抛插件错误。officialOrder
    /// 标记本批是否带官方排序参数（插件路与广场
    /// 全部为真，宿主分类内容为假、由上层客户端
    /// 排序）。
    private static func categoryPlaylistsRouted(
        platform: LXCatalogPlatform, category: String, order: String,
        limit: Int, offset: Int
    ) async throws -> (playlists: [LXPlaylistSummary], total: Int?,
                       officialOrder: Bool, endpoint: String) {
        guard let plugin = await pluginPlatform(for: platform) else {
            throw LXCatalogError.platformUnavailable
        }
        var pluginError: Error?
        // QQ 先判分类能力（fix182 复核必挂 1）：
        // 无能力时插件对全部/推荐回推荐池冒充
        // 广场（fix176 同源问题），不得见非空就
        // 走插件——无能力直接宿主供数。
        // await 不能进 || 的 autoclosure（fix183）：
        // 先求值到局部量，非 QQ 不查插件能力。
        let qqCategoryCapable: Bool
        if platform == .tx {
            qqCategoryCapable = await qqBrowseCategoryCapable()
        } else {
            qqCategoryCapable = false
        }
        let pluginCapable = platform != .tx || qqCategoryCapable
        if pluginCapable {
            do {
                let bridge = await pluginBridge(plugin)
                let result = try await plugin.categoryPlaylists(
                    category: category, order: order, limit: limit, offset: offset)
                let mapped = result.playlists.map {
                    lxPlaylistSummary($0, bridge: bridge, platform: platform)
                }
                if !mapped.isEmpty {
                    return (mapped, result.total, true,
                            "插件 coda.browse@1/getCategoryPlaylists")
                }
                if platform != .tx {
                    return (mapped, result.total, true,
                            "插件 coda.browse@1/getCategoryPlaylists")
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if platform != .tx {
                    logPluginFailure(platform: platform, surface: "categoryPlaylists", error: error)
                    throw error
                }
                pluginError = error
                logPluginFailure(platform: platform, surface: "categoryPlaylists", error: error)
            }
        }
        // QQ 宿主供数（fix182）：插件不支持分类或
        // 分类为空时直连官方广场。宿主没抛错就回
        // 宿主结果（含空：换一批到尾的回绕与搜索
        // 回退都靠空结果推进，复核必挂 2）；宿主
        // 抛错才上抛插件错误。
        let page = limit > 0 ? offset / limit + 1 : 1
        do {
            let host = try await qqPlazaPlaylists(
                categoryName: category, order: order, page: page, limit: limit)
            return (host.playlists, host.total, host.officialOrder, host.endpoint)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if let pluginError { throw pluginError }
            throw error
        }
    }

    /// QQ 插件当前是否注册分类歌单能力
    /// （fix182）：广场排序路线判定（插件路
    /// 官方序、宿主分类路客户端序）与供数路线
    /// 共用。
    static func qqBrowseCategoryCapable() async -> Bool {
        guard let plugin = await pluginPlatform(for: .tx) else { return false }
        return await MainActor.run {
            plugin.hasCapability("coda.browse@1", "getCategoryPlaylists")
        }
    }

    // MARK: - QQ 歌单广场宿主供数（fix182）

    /// QQ 官方歌单分类（get_all_categories 全量
    /// 分类树：热门/主题/场景/心情/年代/流派/
    /// 语种分组）。
    struct QQPlazaCategory: Equatable, Sendable {
        let id: Int
        let name: String
    }

    struct QQPlazaCategoryGroup: Equatable, Sendable {
        let name: String
        let categories: [QQPlazaCategory]
    }

    private actor QQPlazaCategoryCache {
        private var groups: [QQPlazaCategoryGroup]?
        func cached() -> [QQPlazaCategoryGroup]? { groups }
        func store(_ value: [QQPlazaCategoryGroup]) { groups = value }
    }

    private static let qqPlazaCategoryCache = QQPlazaCategoryCache()

    /// QQ 官方分类树（进程内缓存一次；拉取失败回
    /// 空，调用方按静态分类名走搜索回退，不编
    /// 分类）。
    static func qqPlazaCategoryGroups() async -> [QQPlazaCategoryGroup] {
        if let cached = await qqPlazaCategoryCache.cached() { return cached }
        do {
            let data = try await qqPlazaData(key: "tags", payload: [
                "tags": ["method": "get_all_categories",
                         "param": ["qq": ""],
                         "module": "playlist.PlaylistAllCategoriesServer"],
            ])
            let rawGroups = (data["v_group"] as? [[String: Any]]) ?? []
            let groups: [QQPlazaCategoryGroup] = rawGroups.compactMap { group in
                guard let name = firstText(group["group_name"]) else { return nil }
                let items = (group["v_item"] as? [[String: Any]]) ?? []
                let categories: [QQPlazaCategory] = items.compactMap { item in
                    guard let id = int(item["id"]), id > 0,
                          let itemName = firstText(item["name"]) else { return nil }
                    return QQPlazaCategory(id: id, name: itemName)
                }
                return categories.isEmpty ? nil
                    : QQPlazaCategoryGroup(name: name, categories: categories)
            }
            if !groups.isEmpty {
                await qqPlazaCategoryCache.store(groups)
            }
            return groups
        } catch {
            return []
        }
    }

    /// 广场分类名 → 官方分类 id：官方名直配，
    /// 旧广场名走别名（华语→国语、欧美→英语、
    /// 影视原声→影视、精品歌单→精品）。
    private static func qqPlazaCategoryID(
        forName name: String, groups: [QQPlazaCategoryGroup]
    ) -> Int? {
        let aliases = ["华语": "国语", "欧美": "英语", "日韩": "韩语",
                       "影视原声": "影视", "精品歌单": "精品"]
        let target = aliases[name] ?? name
        for group in groups {
            for category in group.categories where category.name == target {
                return category.id
            }
        }
        // 分类树拉取失败时的常用官方 id 兜底
        // （fix182 复核建议）：树不可用不等于
        // 分类不存在，常用分类仍走官方内容，
        // 其余回空走搜索回退。
        let fallbackIDs = ["国语": 1, "英语": 3, "韩语": 4, "日语": 5,
                           "粤语": 146, "流行": 3152, "摇滚": 41, "民谣": 48,
                           "电子": 45, "轻音乐": 49, "ACG": 3202, "影视": 3201,
                           "精品": 3819, "官方歌单": 3317]
        return fallbackIDs[target]
    }

    /// 宿主 QQ 广场歌单：全部/推荐走
    /// get_playlist_by_tag（官方 order 5 最热 /
    /// 2 最新、sin 分页），其余分类走
    /// get_category_content（官方分类内容分页，
    /// 无排序参数、上层客户端排序）。接口形态
    /// 与 LX tx songList 同口径（musicu.fcg
    /// wk_v15，免登录公共广场数据）。
    private static func qqPlazaPlaylists(
        categoryName: String, order: String, page: Int, limit: Int
    ) async throws -> (playlists: [LXPlaylistSummary], total: Int?,
                       officialOrder: Bool, endpoint: String) {
        let safePage = max(1, page)
        let safeLimit = max(1, limit)
        if ["全部", "推荐歌单", "热门"].contains(categoryName) {
            let data = try await qqPlazaData(key: "playlist", payload: [
                "comm": ["cv": 1602, "ct": 20],
                "playlist": ["method": "get_playlist_by_tag",
                             "param": ["id": 10000000,
                                       "sin": safeLimit * (safePage - 1),
                                       "size": safeLimit,
                                       "order": order == "new" ? 2 : 5,
                                       "cur_page": safePage],
                             "module": "playlist.PlayListPlazaServer"],
            ])
            let items = (data["v_playlist"] as? [[String: Any]]) ?? []
            let playlists = items.compactMap { qqPlazaSummary($0) }
            logSection(.tx, page: "发现", section: "分类歌单·\(categoryName)",
                       endpoint: "宿主 QQ 官方广场 get_playlist_by_tag(order=\(order == "new" ? 2 : 5),page=\(safePage))",
                       count: playlists.count)
            return (playlists, int(data["total"]), true,
                    "宿主 QQ 官方广场 get_playlist_by_tag")
        }
        let groups = await qqPlazaCategoryGroups()
        guard let categoryID = qqPlazaCategoryID(forName: categoryName, groups: groups) else {
            return ([], nil, false, "宿主 QQ 官方分类（未匹配）")
        }
        let data = try await qqPlazaData(key: "playlist", payload: [
            "comm": ["cv": 1602, "ct": 20],
            "playlist": ["method": "get_category_content",
                         "param": ["titleid": categoryID, "caller": "0",
                                   "category_id": categoryID,
                                   "size": safeLimit,
                                   "page": safePage - 1, "use_page": 1],
                         "module": "playlist.PlayListCategoryServer"],
        ])
        let content = (data["content"] as? [String: Any]) ?? [:]
        let items = (content["v_item"] as? [[String: Any]]) ?? []
        let playlists = items.compactMap { item -> LXPlaylistSummary? in
            guard let basic = item["basic"] as? [String: Any] else { return nil }
            return qqCategorySummary(basic)
        }
        logSection(.tx, page: "发现", section: "分类歌单·\(categoryName)",
                   endpoint: "宿主 QQ 官方分类 get_category_content(id=\(categoryID),page=\(safePage))",
                   count: playlists.count)
        return (playlists, int(content["total_cnt"]), false,
                "宿主 QQ 官方分类 get_category_content")
    }

    /// 广场全部条目 → LX 摘要（tid/title/
    /// access_num/cover_url_medium/creator_info/
    /// modify_time/song_ids 计数）。
    private static func qqPlazaSummary(_ item: [String: Any]) -> LXPlaylistSummary? {
        guard let tid = int(item["tid"]), tid > 0,
              let title = firstText(item["title"]) else { return nil }
        let creator = item["creator_info"] as? [String: Any]
        return LXPlaylistSummary(
            id: String(tid), name: title,
            coverURL: firstText(item["cover_url_medium"], item["cover_url_big"],
                                item["cover_url_small"]),
            playCount: int(item["access_num"]) ?? 0,
            trackCount: (item["song_ids"] as? [Any])?.count ?? 0,
            description: firstText(item["desc"]),
            author: firstText(creator?["nick"]),
            source: .tx,
            sortTime: int(item["modify_time"]) ?? int(item["create_time"]) ?? 0)
    }

    /// 分类内容条目 → LX 摘要（basic.tid/title/
    /// play_cnt/song_cnt/cover.medium_url/
    /// creator.nick/modify_time）。
    private static func qqCategorySummary(_ basic: [String: Any]) -> LXPlaylistSummary? {
        guard let tid = int(basic["tid"]), tid > 0,
              let title = firstText(basic["title"]) else { return nil }
        let cover = basic["cover"] as? [String: Any]
        let creator = basic["creator"] as? [String: Any]
        return LXPlaylistSummary(
            id: String(tid), name: title,
            coverURL: firstText(cover?["medium_url"], cover?["default_url"],
                                cover?["big_url"]),
            playCount: int(basic["play_cnt"]) ?? 0,
            trackCount: int(basic["song_cnt"]) ?? 0,
            description: firstText(basic["desc"]),
            author: firstText(creator?["nick"]),
            source: .tx,
            sortTime: int(basic["modify_time"]) ?? int(basic["create_time"]) ?? 0)
    }

    /// musicu.fcg GET 形态（wk_v15 公共广场口径，
    /// 与 LX tx songList 同参）：回 key 节点的
    /// data 对象，code 非 0 或形态不识别抛
    /// invalidResponse，不把空答冒充无内容。
    private static func qqPlazaData(
        key: String, payload: [String: Any]
    ) async throws -> [String: Any] {
        let json = try JSONSerialization.data(withJSONObject: payload)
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
            URLQueryItem(name: "data", value: String(decoding: json, as: UTF8.self)),
        ]
        guard let url = components.url else { throw LXCatalogError.invalidResponse }
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 20
        request.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        request.setValue(browserUserAgent, forHTTPHeaderField: "User-Agent")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            // fix222 面 C：QQ 目录 musicu 归 other 桶
            // （改前此路径无网络计数）。
            BatteryUsageStore.shared.recordNetwork(
                bucket: .other, bytesIn: 0, bytesOut: 0,
                failed: !Task.isCancelled)
            if Task.isCancelled { throw CancellationError() }
            throw LXCatalogError.unavailable
        }
        BatteryUsageStore.shared.recordNetwork(
            bucket: .other, bytesIn: Int64(data.count), bytesOut: 0,
            failed: (response as? HTTPURLResponse)?.statusCode != 200)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              int(root["code"]) == 0,
              let node = root[key] as? [String: Any],
              int(node["code"]) == 0,
              let nodeData = node["data"] as? [String: Any] else {
            throw LXCatalogError.invalidResponse
        }
        return nodeData
    }

    /// LX Search has two catalogue types: music and songlists. Songlists are
    /// intentionally not delegated to NetEase except for the WY adapter.
    static func searchSonglists(_ keyword: String, platform: LXCatalogPlatform,
                                page: Int = 1, limit: Int = 30) async throws -> [LXPlaylistSummary] {
        try await searchSonglistsWithTotal(keyword, platform: platform, page: page, limit: limit).playlists
    }

    private static func pluginSearchSonglists(keyword: String, page: Int, limit: Int,
                                              platform: LXCatalogPlatform)
        async throws -> (playlists: [LXPlaylistSummary], total: Int?) {
        guard let plugin = await pluginPlatform(for: platform) else {
            throw LXCatalogError.platformUnavailable
        }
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
            logPluginFailure(platform: platform, surface: "searchPlaylists", error: error)
            throw error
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
            let result: (playlists: [LXPlaylistSummary], total: Int?)
            switch platform {
            case .wy, .tx, .qs:
                result = try await pluginSearchSonglists(
                    keyword: keyword, page: page, limit: limit, platform: platform)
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

    /// NetEase lock-screen dynamic cover (`/api/songplay/
    /// dynamic-cover`), restored as a host capability with
    /// the same isolation as the QQ dynamic-cover endpoints
    /// above (fix170, user ruling): cover-only — it never
    /// supplies catalogue data, playback resolution or
    /// account state. A plain form POST on the web host with
    /// the processed web cookie header from the retained
    /// cookie jar. Returns the signed video URL (short-lived;
    /// download immediately, never cache the URL), or nil
    /// only when NetEase definitively has no dynamic cover
    /// for the song: a validated 2xx business code whose
    /// payload decodes cleanly and carries no usable
    /// `videoPlayUrl`. Everything inconclusive — missing
    /// business code, undecodable `data`, unparseable URL,
    /// transport failure after one retry — throws, so
    /// callers can tell "no cover" (safe to negative-cache)
    /// apart from "lookup failed" (retry next play).
    static func neteaseDynamicCoverURL(songID: Int) async throws -> URL? {
        guard songID > 0 else { return nil }
        let response: NeteaseDynamicCoverResponse
        do {
            response = try await neteaseDynamicCoverRequest(songID: songID)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // One retry absorbs a single transient empty-body
            // or transport failure; a second failure stays a
            // failure, never a "no cover".
            try await Task.sleep(nanoseconds: 800_000_000)
            response = try await neteaseDynamicCoverRequest(songID: songID)
        }
        guard let code = response.code else {
            throw LXCatalogError.invalidResponse
        }
        guard (200..<300).contains(code) else {
            throw LXCatalogError.invalidResponse
        }
        if response.dataDecodeFailed {
            throw LXCatalogError.invalidResponse
        }
        guard let raw = response.data?.videoPlayUrl,
              !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        if let url = secureCoverURL(from: raw) { return url }
        // Salvage a URL the strict parser rejected (unencoded
        // spaces or other illegal characters) before calling
        // the answer inconclusive; a salvaged URL still has
        // to pass the same scheme check.
        let salvaged = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: " ", with: "%20")
        if let url = secureCoverURL(from: salvaged) { return url }
        throw LXCatalogError.invalidResponse
    }

    private static func secureCoverURL(from raw: String) -> URL? {
        guard var components = URLComponents(string: raw) else { return nil }
        if components.scheme?.lowercased() == "http" {
            components.scheme = "https"
        }
        guard let scheme = components.scheme?.lowercased(),
              ["http", "https"].contains(scheme) else { return nil }
        return components.url
    }

    private static func neteaseDynamicCoverRequest(
        songID: Int
    ) async throws -> NeteaseDynamicCoverResponse {
        guard let url = URL(string: "https://music.163.com/api/songplay/dynamic-cover") else {
            throw LXCatalogError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.timeoutInterval = 15
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148",
            forHTTPHeaderField: "User-Agent")
        request.setValue("https://music.163.com", forHTTPHeaderField: "Referer")
        request.setValue(NeteaseCookieJar.shared.webCookieHeader(), forHTTPHeaderField: "Cookie")
        request.httpBody = Data("songId=\(songID)".utf8)
        // fix222 面 C：网易云动态封面接口归 cover 桶。
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            let cancelled = error is CancellationError
                || (error as? URLError)?.code == .cancelled
            BatteryUsageStore.shared.recordNetwork(
                bucket: .cover, bytesIn: 0,
                bytesOut: Int64(request.httpBody?.count ?? 0),
                failed: !cancelled)
            throw error
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        BatteryUsageStore.shared.recordNetwork(
            bucket: .cover, bytesIn: Int64(data.count),
            bytesOut: Int64(request.httpBody?.count ?? 0),
            failed: !(200..<300).contains(status))
        guard let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else {
            throw LXCatalogError.unavailable
        }
        let bodyText = String(data: data, encoding: .utf8) ?? ""
        guard !bodyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw LXCatalogError.unavailable
        }
        return try JSONDecoder().decode(NeteaseDynamicCoverResponse.self, from: data)
    }

    /// Tolerant model for `/api/songplay/dynamic-cover`.
    /// Every field is optional: songs without a dynamic
    /// cover answer `code` 200 with an empty or missing
    /// `data`, and the dimension fields come and go between
    /// responses. `dataDecodeFailed` marks a non-null
    /// `data` the tolerant decode could not turn into a
    /// body (schema drift) — inconclusive, never proof of
    /// "no dynamic cover".
    private struct NeteaseDynamicCoverResponse: Decodable {
        struct Body: Decodable {
            let videoPlayUrl: String?
            let height: Int?
            let weight: Int?
            let width: Int?
            let needTransition: Bool?

            private enum CodingKeys: String, CodingKey {
                case videoPlayUrl, height, weight, width, needTransition
            }

            // 尺寸/开关字段宽容解码（fix170 复核）：
            // 服务端把数字发成字符串时不让整个 lookup
            // 变 inconclusive；字段本身未被消费，解
            // 不出即 nil。
            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                videoPlayUrl = try? container.decode(String.self, forKey: .videoPlayUrl)
                height = Self.tolerantInt(container, .height)
                weight = Self.tolerantInt(container, .weight)
                width = Self.tolerantInt(container, .width)
                needTransition = Self.tolerantBool(container, .needTransition)
            }

            private static func tolerantBool(
                _ container: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys
            ) -> Bool? {
                if let bool: Bool = try? container.decode(Bool.self, forKey: key) {
                    return bool
                }
                if let int: Int = try? container.decode(Int.self, forKey: key) {
                    return int != 0
                }
                if let string: String = try? container.decode(String.self, forKey: key) {
                    return string == "true" || string == "1"
                }
                return nil
            }

            private static func tolerantInt(
                _ container: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys
            ) -> Int? {
                if let int: Int = try? container.decode(Int.self, forKey: key) {
                    return int
                }
                if let string: String = try? container.decode(String.self, forKey: key),
                   let parsed = Int(string) {
                    return parsed
                }
                if let double: Double = try? container.decode(Double.self, forKey: key) {
                    return Int(double)
                }
                return nil
            }
        }

        let code: Int?
        let message: String?
        let msg: String?
        let data: Body?
        let dataDecodeFailed: Bool

        private enum CodingKeys: String, CodingKey {
            case code, message, msg, data
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            // The business code arrives as a JSON number
            // here, but accept the string form other NetEase
            // routes use.
            if let intCode: Int = try? container.decode(Int.self, forKey: .code) {
                code = intCode
            } else if let stringCode: String = try? container.decode(String.self, forKey: .code) {
                code = Int(stringCode)
            } else {
                code = nil
            }
            message = try? container.decode(String.self, forKey: .message)
            msg = try? container.decode(String.self, forKey: .msg)
            data = try? container.decode(Body.self, forKey: .data)
            let dataPresent = container.contains(.data)
                && !((try? container.decodeNil(forKey: .data)) ?? true)
            dataDecodeFailed = dataPresent && data == nil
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
    /// Stage 4: the dynamic-cover chain stays in the host
    /// (the plugin protocol has no dynamic-cover surface);
    /// only its QQ candidate search routes through
    /// `searchOnceWithTotal`, whose tx leg is plugin-served.
    /// VID and video-URL lookups below remain host QQ
    /// endpoints.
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
        // QQ numeric id (rows store it in songmid only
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
        //
        // fix170: the album-level query and the album reverse
        // lookup no longer queue behind the song detail. When
        // the album is known up front its candidates fetch
        // concurrently with the detail; when it is not, the
        // numeric reverse lookup runs concurrently instead.
        // Merge precedence is unchanged (song shapes win, the
        // album fills only missing shapes, the detail's album
        // outranks the reverse lookup's), and an unused
        // concurrent fetch is cancelled rather than awaited,
        // so a complete song-level answer returns as fast as
        // before.
        struct AlbumCoverCandidates {
            var dynamicCoverVid: String?
            var headVideoVid: String?
            var headMediaVIDs: [String] = []
            var checked = false
            var failure: Error?
        }
        func fetchAlbumCandidates(_ albumMid: String) async -> AlbumCoverCandidates {
            do {
                let albumData = try await qqMusicuData(
                    module: "music.musichallAlbum.AlbumInfoServer", method: "GetAlbumDetail",
                    param: ["albumMid": albumMid], stage: "专辑详情")
                guard let basic = albumData?["basicInfo"] as? [String: Any] else {
                    throw QQDynamicCoverLookupError(stage: "专辑详情", code: nil)
                }
                var candidates = AlbumCoverCandidates(checked: true)
                candidates.dynamicCoverVid = qqVIDText(basic["dynamicCoverVid"])
                candidates.headVideoVid = qqVIDText(basic["headVideoVid"])
                if let list = basic["headMediaList"] as? [[String: Any]] {
                    candidates.headMediaVIDs = list.compactMap { qqVIDText($0) }
                }
                return candidates
            } catch {
                return AlbumCoverCandidates(failure: error)
            }
        }
        let albumTask: Task<AlbumCoverCandidates, Never>? = {
            guard includeAlbum, let knownAlbumMid = resolvedAlbumMid else { return nil }
            return Task { await fetchAlbumCandidates(knownAlbumMid) }
        }()
        let reverseAlbumTask: Task<String?, Never>? = {
            guard resolvedAlbumMid == nil, numericSongID > 0 else { return nil }
            return Task { (try? await qqTrackInfoByID(songID: numericSongID))?.albumMid }
        }()
        // Unconsumed concurrent fetches (complete song-level
        // answer, early throw) stop at scope exit instead of
        // running to completion behind the caller.
        defer {
            albumTask?.cancel()
            reverseAlbumTask?.cancel()
        }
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
        }
        // The detail's album outranks the concurrent reverse
        // lookup's; the reverse result is only consumed when
        // the detail (or its failure) left the album unknown.
        // Its failure reads as "album unknown", never as a
        // lookup failure discarding song-level results (the
        // reverse lookup answers req code 103901 under the
        // anonymous profile, verified live 2026-12-13).
        if resolvedAlbumMid == nil, let reverseAlbumTask {
            if let foundAlbum = await reverseAlbumTask.value {
                resolvedAlbumMid = foundAlbum
                albumMidSource = "数字ID反查"
            }
        } else {
            reverseAlbumTask?.cancel()
        }

        if includeAlbum, portrait == nil || square == nil {
            if let albumMid = resolvedAlbumMid {
                // Consume the concurrent fetch when it targeted
                // this album; an album located only by the
                // detail/reverse merge fetches now.
                let candidates: AlbumCoverCandidates
                if let albumTask {
                    candidates = await albumTask.value
                } else {
                    candidates = await fetchAlbumCandidates(albumMid)
                }
                albumChecked = candidates.checked
                if portrait == nil {
                    if let vid = candidates.dynamicCoverVid {
                        portrait = vid
                        portraitSource = "专辑级 dynamicCoverVid"
                    } else if let vid = candidates.headMediaVIDs.first(where: { $0 != square }) {
                        portrait = vid
                        portraitSource = "专辑级 headMediaList"
                    }
                }
                if square == nil {
                    if let vid = candidates.headVideoVid {
                        square = vid
                        squareSource = "专辑级 headVideoVid"
                    } else if let vid = candidates.headMediaVIDs.first(where: { $0 != portrait }) {
                        square = vid
                        squareSource = "专辑级 headMediaList"
                    }
                }
                // Keep any song-level VID already found; only a
                // fully empty result stays inconclusive.
                if portrait == nil && square == nil, let failure = candidates.failure {
                    throw failure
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
            // fix222 面 C：QQ 动态封面查询归 cover 桶。
            BatteryUsageStore.shared.recordNetwork(
                bucket: .cover, bytesIn: 0,
                bytesOut: Int64(body.count),
                failed: !Task.isCancelled)
            if Task.isCancelled { throw CancellationError() }
            throw QQDynamicCoverLookupError(stage: stage, code: nil,
                                            detail: "网络请求失败")
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        BatteryUsageStore.shared.recordNetwork(
            bucket: .cover, bytesIn: Int64(data.count),
            bytesOut: Int64(body.count),
            failed: status != 200)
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

        switch platform {
        case .kg, .kw:
            // Search-only sources expose no hot-keyword
            // endpoint; the hot section keeps its
            // NetEase/QQ switcher scope.
            return []
        case .aggregate: throw LXCatalogError.unsupported
        case .wy, .tx, .qs: break
        }
        guard let plugin = await pluginPlatform(for: platform) else {
            throw LXCatalogError.platformUnavailable
        }
        do {
            return try await plugin.searchSuggestions("", limit: 30)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logPluginFailure(platform: platform, surface: "searchSuggestions", error: error)
            throw error
        }
    }

    // MARK: - Songlist details

    static func playlistDetail(source: LXCatalogPlatform, id: String) async throws -> LXPlaylistDetail {
        if id.hasPrefix("top:") { return try await toplistDetail(source: source, id: String(id.dropFirst(4))) }
        switch source {
        case .kg:
            return try await KugouCatalogClient.playlistTracks(id: id)
        case .kw:
            return try await KuwoCatalogClient.playlistTracks(id: id)
        case .aggregate: throw LXCatalogError.unsupported
        case .wy, .tx, .qs: break
        }
        guard let plugin = await pluginPlatform(for: source) else {
            throw LXCatalogError.platformUnavailable
        }
        do {
            let bridge = await pluginBridge(plugin)
            let intID = pluginPlaylistIntID(id, bridge: bridge)
            var content = try await plugin.playlistDetail(id: intID)
            // 阶段4 QQ 完整性核对（契约§14）：插件回送
            // 总数（detail.trackCount，fix166 桥回送）
            // 大于实得曲目数时重试一次并记诊断日志；
            // 仍短则以实得为准展示（LXPlaylistDetail
            // .trackCount 取实得，不编数）。网易云大
            // 歌单的完整性由原生路径的 trackIds 补全
            // （fullPlaylistTracks）负责，不在此重试。
            if source == .tx,
               content.detail.trackCount > content.detail.tracks.count {
                let knownTotal = content.detail.trackCount
                let firstCount = content.detail.tracks.count
                do {
                    let retry = try await plugin.playlistDetail(id: intID)
                    if retry.detail.tracks.count > firstCount {
                        content = retry
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // 重试失败保留首得结果；完整性日志
                    // 记录最终实得数。
                }
                logPlaylistCompleteness(source: source, playlistID: id,
                                        knownTotal: knownTotal,
                                        firstCount: firstCount,
                                        finalCount: content.detail.tracks.count)
            }
            let detail = content.detail
            guard !detail.tracks.isEmpty else { throw LXCatalogError.invalidResponse }
            let tracks = pluginTracks(detail.tracks, platform: source)
            let coverURL = detail.coverImgUrl ?? tracks.first?.album.picUrl
            return LXPlaylistDetail(
                id: id,
                name: detail.name.isEmpty && source == .tx ? "QQ 音乐歌单" : detail.name,
                coverURL: coverURL,
                description: detail.description,
                author: detail.creator?.nickname,
                playCount: detail.playCount,
                tracks: tracks,
                source: source)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logPluginFailure(platform: source, surface: "playlistDetail", error: error)
            throw error
        }
    }

    /// 歌单详情完整性诊断（阶段4契约§14）：插件回送
    /// 总数大于实得时记一条，含来源、已知总数与重试
    /// 前后实得曲目数。
    private static func logPlaylistCompleteness(source: LXCatalogPlatform, playlistID: String,
                                                knownTotal: Int, firstCount: Int, finalCount: Int) {
        let detail = "platform=\(source.rawValue) playlist=\(playlistID) knownTotal=\(knownTotal) first=\(firstCount) final=\(finalCount)"
        Task { @MainActor in
            DiagnosticLogStore.shared.append(
                level: .warning, category: "插件",
                message: "歌单详情·插件曲目数短于回送总数",
                detail: detail, runCategory: .network)
        }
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
        case .wy, .tx, .qs: return "插件 coda.charts@1/getToplists"
        case .kg, .kw, .aggregate: return "-"
        }
    }

    private static func fetchOfficialToplists(platform: LXCatalogPlatform, fresh: Bool) async -> [LXPlaylistSummary] {
        guard let plugin = await pluginPlatform(for: platform) else { return [] }
        do {
            let bridge = await pluginBridge(plugin)
            // fix223 F11：走 pluginToplists 的在途合并
            // + 短时缓存，与核心区榜单分区/hotSongs 同
            // 一份数据（原直调 plugin.toplists() 绕过
            // 合并、推荐页补充区重复发同一 invoke）。
            let charts = try await pluginToplists(plugin, bypassCache: fresh)
            return charts.map { summary in
                var mapped = lxPlaylistSummary(summary, bridge: bridge, platform: platform)
                if platform == .tx || platform == .qs {
                    // QQ/Qishui chart ids route through the
                    // top: prefix into toplistDetail.
                    mapped = LXPlaylistSummary(
                        id: "top:\(mapped.id)", name: mapped.name,
                        coverURL: mapped.coverURL, playCount: mapped.playCount,
                        trackCount: mapped.trackCount, description: mapped.description,
                        author: mapped.author, source: platform, sortTime: mapped.sortTime)
                }
                return mapped
            }
        } catch is CancellationError {
            return []
        } catch {
            logPluginFailure(platform: platform, surface: "toplists", error: error)
            return []
        }
    }

    /// Songs of one official chart (`id` without the `top:` prefix).
    static func toplistDetail(source: LXCatalogPlatform, id: String) async throws -> LXPlaylistDetail {
        guard source == .tx || source == .qs else { throw LXCatalogError.unsupported }
        guard let plugin = await pluginPlatform(for: source) else {
            throw LXCatalogError.platformUnavailable
        }
        do {
            let bridge = await pluginBridge(plugin)
            let chartID = pluginPlaylistIntID(id, bridge: bridge)
            let detail = try await plugin.playlistDetail(id: chartID).detail
            if !detail.tracks.isEmpty {
                return LXPlaylistDetail(
                    id: "top:\(id)",
                    name: detail.name.isEmpty ? "\(source.displayName)榜单" : detail.name,
                    coverURL: detail.coverImgUrl,
                    description: detail.description, author: nil,
                    playCount: detail.playCount,
                    tracks: pluginTracks(detail.tracks, platform: source), source: source)
            }
            if let preview = try await plugin.toplistPreview(id: chartID),
               !preview.songs.isEmpty {
                return LXPlaylistDetail(
                    id: "top:\(id)", name: "\(source.displayName)榜单",
                    coverURL: preview.songs.first?.album.picUrl,
                    description: nil, author: nil, playCount: 0,
                    tracks: pluginTracks(preview.songs, platform: source), source: source)
            }
            throw LXCatalogError.invalidResponse
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logPluginFailure(platform: source, surface: "toplistDetail", error: error)
            throw error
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
                logPluginFailure(platform: source, surface: "resolveArtistID", error: error)
            }
        }
        let resolved: (id: String, route: String)?
        switch source {
        case .tx, .wy, .qs:
            // 阶段4第二路：经歌曲搜索的歌手 ID 解析
            // （search() 插件单路后自动生效）。
            if let id = await songSearchArtistID(source: source, name: trimmed) {
                resolved = (id, "\(source.displayName)歌曲搜索歌手ID")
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

    // MARK: - 歌手/专辑真搜索与歌手详情官方数据（#97）

    /// 歌手真搜索（搜索歌手分类页）：wy/tx 走插件
    /// search@1/searchArtists，kg/kw 走各自官方搜索。
    /// 返回空表示平台未命中或读取失败，上层以单曲
    /// 派生兜底。聚合走 AggregateSearchService 四源
    /// 合并（build132）。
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
        switch platform {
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
        case .wy, .tx, .qs:
            break
        }
        guard let plugin = await pluginPlatform(for: platform) else { return ([], false) }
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
            logPluginFailure(platform: platform, surface: "searchArtists", error: error)
            return ([], false)
        }
    }

    /// 专辑真搜索（搜索专辑分类页）：wy/tx 走插件
    /// search@1/searchAlbums，kg/kw 走各自官方搜索。
    static func searchAlbums(_ keyword: String, platform: LXCatalogPlatform,
                             limit: Int = 50) async -> [LXArtistAlbum] {
        await searchAlbumsWithTotal(keyword, platform: platform, limit: limit).albums
    }

    /// 专辑搜索 + 官方总量（build127）：总量取插件
    /// 搜索回送的 total；取不到为 nil。聚合走四源
    /// 合并（build132），总量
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
        switch platform {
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
        case .wy, .tx, .qs:
            break
        }
        guard let plugin = await pluginPlatform(for: platform) else { return ([], nil, false) }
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
            logPluginFailure(platform: platform, surface: "searchAlbums", error: error)
            return ([], nil, false)
        }
    }

    /// 歌手热门歌曲（歌手详情页）：QQ SingerSongInter。
    /// 返回空表示官方路线未命中，上层回退按名字搜索。
    static func artistHotSongs(source: LXCatalogPlatform, artistID: String,
                               limit: Int = 100) async -> [Track] {
        let id = artistID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return [] }
        switch source {
        case .kg, .kw:
            return await artistSongsPage(source: source, artistID: id,
                                         offset: 0, limit: limit).tracks
        case .aggregate:
            return []
        case .wy, .tx, .qs:
            break
        }
        guard let plugin = await pluginPlatform(for: source) else { return [] }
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
            logPluginFailure(platform: source, surface: "artistDetail", error: error)
            return []
        }
    }

    /// 歌手全部歌曲分页（build126）：与热门歌曲同官方
    /// 接口、按 begin/page 续拉至平台耗尽，并带回官方
    /// 总量（分页 total）。total 为 nil 表示该平台本次
    /// 响应未带总量，上层如实标注已加载数、不编数。
    static func artistSongsPage(source: LXCatalogPlatform, artistID: String,
                                offset: Int, limit: Int = 50)
        async -> (tracks: [Track], total: Int?, rawCount: Int, hasMore: Bool) {
        let id = artistID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, offset >= 0, limit > 0 else { return ([], nil, 0, false) }
        switch source {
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
            return (result.tracks, result.total, result.rawCount,
                    result.rawCount >= limit)
        case .kw:
            let page = offset / limit + 1
            let result: (tracks: [Track], total: Int?, rawCount: Int) =
                (try? await KuwoCatalogClient.artistSongs(
                    artistID: id, page: page, limit: limit))
                ?? (tracks: [], total: nil, rawCount: 0)
            return (result.tracks, result.total, result.rawCount,
                    result.rawCount >= limit)
        case .aggregate:
            return ([], nil, 0, false)
        case .wy, .tx, .qs:
            break
        }
        do {
            let page = try await pluginArtistTracksPage(
                source: source, artistID: id, offset: offset, limit: limit)
            logSection(source, page: "歌手页", section: "全部歌曲",
                       endpoint: "插件 catalog@1/getArtistTracks offset=\(offset)",
                       count: page.tracks.count)
            return (page.tracks, page.total, page.rawCount, page.hasMore)
        } catch is CancellationError {
            return ([], nil, 0, false)
        } catch {
            logPluginFailure(platform: source, surface: "artistTracks", error: error)
            return ([], nil, 0, false)
        }
    }

    /// 插件歌手曲目分页（fix170）：插件单批条数可
    /// 小于请求 limit（内部页大小截断），单次调用
    /// 不足页时按实得条数推进 offset 续拉填满本页；
    /// 插件续拉回空/重复页而官方总量未达时，转全量
    /// 语料（分页探测+专辑聚合）切片续拉，不再以
    /// 首批条数冒充全部歌曲。总量取插件回送 total，
    /// 缺失时取歌手详情 songCount。
    private static func pluginArtistTracksPage(
        source: LXCatalogPlatform, artistID: String, offset: Int, limit: Int
    ) async throws -> (tracks: [Track], total: Int?, rawCount: Int, hasMore: Bool) {
        let cacheKey = "\(source.rawValue)|\(artistID)"
        if let corpus = await artistCorpusCache.entry(cacheKey) {
            return artistCorpusSlice(corpus, offset: offset, limit: limit)
        }
        guard let plugin = await pluginPlatform(for: source) else {
            return ([], nil, 0, false)
        }
        let bridge = await pluginBridge(plugin)
        let intID = pluginArtistIntID(artistID, bridge: bridge)
        // 官方总量与曲目批次并行预取（fix173 歌手页
        // 提速）：总量缺失时原实现串行补一趟歌手详情
        // 调用，首屏被拖住。预取任务独立运行并写入
        // 总量缓存；首屏快路径不等待它（见下）。
        let totalWarmTask = Task {
            await pluginArtistSongTotal(
                source: source, artistID: artistID, plugin: plugin, intID: intID)
        }
        let batchesStart = Date()
        var collected: [Track] = []
        var seen = Set<String>()
        var cursor = offset
        var total: Int?
        var hasMore = true
        var duplicatePage = false
        var batchCount = 0
        for _ in 0..<8 {
            if collected.count >= limit { break }
            if Task.isCancelled { throw CancellationError() }
            let page = try await plugin.artistTracks(
                id: intID, limit: max(50, limit - collected.count), offset: cursor)
            batchCount += 1
            if total == nil { total = page.total }
            let converted = pluginTracks(page.tracks, platform: source)
            if converted.isEmpty {
                hasMore = false
                break
            }
            let fresh = converted.filter { seen.insert($0.playbackKey).inserted }
            if fresh.isEmpty {
                duplicatePage = true
                break
            }
            collected.append(contentsOf: fresh)
            cursor += page.tracks.count
            hasMore = page.hasMore
            if !hasMore { break }
        }
        let batchesMS = Int(Date().timeIntervalSince(batchesStart) * 1000)
        // 首屏快路径（fix173）：首屏已拿到可播曲目且
        // 插件自报还有后续时，总量与全量补齐都不挡
        // 首屏——总量由预取任务后台落缓存（头部计数
        // 先显示已加载数、续拉/重进时补齐），全量
        // 语料延后到续拉页（offset>0）再建，语料
        // 前缀与本页同序、切片口径不变。
        let firstScreenFastPath = offset == 0 && !collected.isEmpty
        if total == nil, !firstScreenFastPath {
            total = await totalWarmTask.value
        }
        let totalUnreached = total.map { offset + collected.count < $0 } ?? false
        let needsCorpus = duplicatePage
            || (collected.isEmpty && (total == nil || totalUnreached))
            || (!hasMore && totalUnreached)
        if needsCorpus {
            if firstScreenFastPath {
                DiagnosticLogStore.shared.append(
                    level: .info, category: "歌手详情",
                    message: "歌手首屏先行（全量补齐延后）",
                    detail: "platform=\(source.rawValue) artist=\(artistID) 首屏=\(collected.count) 首 批次=\(batchCount) 曲目耗时=\(batchesMS)ms duplicatePage=\(duplicatePage) hasMore=\(hasMore) total=\(total.map(String.init) ?? "未知")",
                    runCategory: .interface, importance: .debug)
                return (collected, total, cursor - offset, true)
            }
            let corpusStart = Date()
            let corpus = try await buildPluginArtistCorpus(
                source: source, artistID: artistID, plugin: plugin, bridge: bridge)
            let corpusMS = Int(Date().timeIntervalSince(corpusStart) * 1000)
            DiagnosticLogStore.shared.append(
                level: .info, category: "歌手详情",
                message: "歌手曲目分页耗时（全量补齐）",
                detail: "platform=\(source.rawValue) artist=\(artistID) offset=\(offset) 批次=\(batchCount) 曲目耗时=\(batchesMS)ms 全量补齐耗时=\(corpusMS)ms corpus=\(corpus.tracks.count)",
                runCategory: .interface, importance: .debug)
            // An empty or clearly-short corpus (transient
            // plugin failure mid-build) must not pin the
            // artist to a broken list for the whole
            // session: only cache a corpus that plausibly
            // reached the official total.
            let corpusPlausible = !corpus.tracks.isEmpty
                && (corpus.total.map { corpus.tracks.count * 2 >= $0 } ?? true)
            if corpusPlausible {
                await artistCorpusCache.store(cacheKey, corpus)
            }
            return artistCorpusSlice(corpus, offset: offset, limit: limit)
        }
        if offset == 0 {
            DiagnosticLogStore.shared.append(
                level: .info, category: "歌手详情",
                message: "歌手曲目分页耗时",
                detail: "platform=\(source.rawValue) artist=\(artistID) offset=0 批次=\(batchCount) 曲目耗时=\(batchesMS)ms 首屏=\(collected.count) 首 total=\(total.map(String.init) ?? "未知（后台预取）") hasMore=\(hasMore || totalUnreached)",
                runCategory: .interface, importance: .debug)
        }
        return (collected, total, cursor - offset, hasMore || totalUnreached)
    }

    private static func artistCorpusSlice(
        _ corpus: (tracks: [Track], total: Int?), offset: Int, limit: Int
    ) -> (tracks: [Track], total: Int?, rawCount: Int, hasMore: Bool) {
        let start = min(max(0, offset), corpus.tracks.count)
        let end = min(start + max(0, limit), corpus.tracks.count)
        let slice = Array(corpus.tracks[start..<end])
        return (slice, corpus.total ?? corpus.tracks.count, slice.count,
                end < corpus.tracks.count)
    }

    /// 歌手官方曲目总量：插件歌手详情 songCount
    /// （musicSize），按歌手缓存，避免每页重复调用。
    private static func pluginArtistSongTotal(
        source: LXCatalogPlatform, artistID: String,
        plugin: ScriptPlatform, intID: Int
    ) async -> Int? {
        let cacheKey = "\(source.rawValue)|\(artistID)"
        if let cached = await artistCorpusCache.total(cacheKey) { return cached }
        let detail = try? await plugin.artistDetail(id: intID)
        let total = (detail?.artist.musicSize ?? 0) > 0 ? detail?.artist.musicSize : nil
        if let total { await artistCorpusCache.storeTotal(cacheKey, total) }
        return total
    }

    /// 歌手曲目全量语料（fix170）：插件分页续拉
    /// （条目 offset）→ 页码式 offset 探测 → 专辑
    /// 聚合（专辑分页拉全后逐张拉曲目，按歌手名
    /// 过滤、playbackKey 去重），直到达到官方总量
    /// 或各路耗尽。语料按歌手缓存，全部歌曲页与
    /// 页内搜索共用同一全量口径。
    private static func buildPluginArtistCorpus(
        source: LXCatalogPlatform, artistID: String,
        plugin: ScriptPlatform, bridge: PluginModelBridge
    ) async throws -> (tracks: [Track], total: Int?) {
        let intID = pluginArtistIntID(artistID, bridge: bridge)
        var total: Int?
        var artistName = ""
        if let detail = try? await plugin.artistDetail(id: intID) {
            artistName = detail.artist.name
            if detail.artist.musicSize > 0 { total = detail.artist.musicSize }
        }
        var corpus: [Track] = []
        var seen = Set<String>()
        func appendFresh(_ tracks: [Track]) -> Int {
            var added = 0
            for track in pluginTracks(tracks, platform: source)
            where seen.insert(track.playbackKey).inserted {
                corpus.append(track)
                added += 1
            }
            return added
        }
        var cursor = 0
        for _ in 0..<60 {
            if Task.isCancelled { throw CancellationError() }
            let page = try await plugin.artistTracks(id: intID, limit: 100, offset: cursor)
            if total == nil { total = page.total }
            if page.tracks.isEmpty { break }
            if appendFresh(page.tracks) == 0 { break }
            cursor += page.tracks.count
            if !page.hasMore { break }
            if let total, corpus.count >= total { break }
        }
        if let total, corpus.count < total {
            for pageIndex in 1...60 {
                if Task.isCancelled { throw CancellationError() }
                let page = try await plugin.artistTracks(
                    id: intID, limit: 100, offset: pageIndex)
                if page.tracks.isEmpty { break }
                if appendFresh(page.tracks) == 0 { break }
                if corpus.count >= total { break }
            }
        }
        var albumAdded = 0
        if let total, corpus.count < total {
            var albums: [LXArtistAlbum] = []
            var albumOffset = 0
            var albumSeen = Set<String>()
            for _ in 0..<20 {
                let page = await artistAlbumsPage(
                    source: source, artistID: artistID, offset: albumOffset, limit: 100)
                for album in page.albums where albumSeen.insert(album.id).inserted {
                    albums.append(album)
                }
                albumOffset += page.rawCount
                if page.rawCount < 100 || page.albums.isEmpty { break }
                if let albumTotal = page.total, albumOffset >= albumTotal { break }
            }
            let nameKey = normalizedArtistName(artistName)
            var index = 0
            while index < albums.count {
                if Task.isCancelled { throw CancellationError() }
                let chunk = Array(albums[index..<min(index + 6, albums.count)])
                let results = await withTaskGroup(
                    of: (Int, [Track]).self, returning: [Int: [Track]].self
                ) { group in
                    for (chunkIndex, album) in chunk.enumerated() {
                        group.addTask {
                            let detail = try? await plugin.albumDetail(
                                id: pluginAlbumIntID(album.id, bridge: bridge))
                            return (chunkIndex, detail?.songs ?? [])
                        }
                    }
                    var collected: [Int: [Track]] = [:]
                    for await (chunkIndex, songs) in group {
                        collected[chunkIndex] = songs
                    }
                    return collected
                }
                for chunkIndex in chunk.indices {
                    let album = chunk[chunkIndex]
                    let albumIsArtists = nameKey.isEmpty
                        || normalizedArtistName(album.artistName) == nameKey
                    let songs = (results[chunkIndex] ?? []).filter { track in
                        albumIsArtists || track.artists.contains {
                            normalizedArtistName($0.name) == nameKey
                        }
                    }
                    albumAdded += appendFresh(songs)
                }
                index += chunk.count
                if corpus.count >= total { break }
            }
        }
        DiagnosticLogStore.shared.append(
            level: .info, category: "歌手详情",
            message: "歌手曲目全量补齐",
            detail: "platform=\(source.rawValue) artist=\(artistID) total=\(total.map(String.init) ?? "未知") corpus=\(corpus.count) albumAdded=\(albumAdded)",
            runCategory: .background)
        return (corpus, total ?? corpus.count)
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
        switch source {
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
        case .aggregate:
            return ([], nil, 0)
        case .wy, .tx, .qs:
            break
        }
        guard let plugin = await pluginPlatform(for: source) else { return ([], nil, 0) }
        do {
            let bridge = await pluginBridge(plugin)
            let intID = pluginArtistIntID(id, bridge: bridge)
            // 专辑分页填满（fix170）：插件单批可小于
            // 请求 limit，按实得推进 offset 续拉填满
            // 本页；总量取插件回送或歌手详情
            // albumCount。续拉回空/重复而总量未达时
            // 再按页码式 offset 探测一轮，不以首批
            // 条数冒充全部专辑。
            var collected: [LXArtistAlbum] = []
            var seen = Set<String>()
            var cursor = offset
            var total: Int?
            var hasMore = true
            for _ in 0..<8 {
                if collected.count >= limit { break }
                if Task.isCancelled { throw CancellationError() }
                let result = try await plugin.artistAlbums(
                    id: intID, limit: max(50, limit - collected.count), offset: cursor)
                if total == nil { total = result.total }
                let mapped = result.albums.map {
                    lxArtistAlbum($0, bridge: bridge, platform: source)
                }
                if mapped.isEmpty { hasMore = false; break }
                let fresh = mapped.filter { seen.insert($0.id).inserted }
                if fresh.isEmpty { hasMore = false; break }
                collected.append(contentsOf: fresh)
                cursor += result.albums.count
                hasMore = result.hasMore
                if !hasMore { break }
            }
            if total == nil {
                total = await pluginArtistAlbumTotal(
                    source: source, artistID: id, plugin: plugin, intID: intID)
            }
            if let total, offset + collected.count < total {
                for pageIndex in 1...20 {
                    if collected.count >= limit { break }
                    if Task.isCancelled { throw CancellationError() }
                    let result = try await plugin.artistAlbums(
                        id: intID, limit: max(50, limit - collected.count), offset: pageIndex)
                    let mapped = result.albums.map {
                        lxArtistAlbum($0, bridge: bridge, platform: source)
                    }
                    if mapped.isEmpty { break }
                    let fresh = mapped.filter { seen.insert($0.id).inserted }
                    if fresh.isEmpty { break }
                    collected.append(contentsOf: fresh)
                    // 页码式探测不推进条目偏移：rawCount
                    // 只记条目 offset 空间实际消费的行数，
                    // 完整专辑页续拉偏移不被探测污染。
                }
            }
            logSection(source, page: "歌手页", section: "专辑",
                       endpoint: "插件 catalog@1/getArtistAlbums offset=\(offset)",
                       count: collected.count)
            return (collected, total, cursor - offset)
        } catch is CancellationError {
            return ([], nil, 0)
        } catch {
            logPluginFailure(platform: source, surface: "artistAlbums", error: error)
            return ([], nil, 0)
        }
    }

    /// 歌手官方专辑总量：插件歌手详情 albumCount
    /// （albumSize），按歌手缓存。
    private static func pluginArtistAlbumTotal(
        source: LXCatalogPlatform, artistID: String,
        plugin: ScriptPlatform, intID: Int
    ) async -> Int? {
        let cacheKey = "\(source.rawValue)|\(artistID)|albums"
        if let cached = await artistCorpusCache.total(cacheKey) { return cached }
        let detail = try? await plugin.artistDetail(id: intID)
        let total = (detail?.artist.albumSize ?? 0) > 0 ? detail?.artist.albumSize : nil
        if let total { await artistCorpusCache.storeTotal(cacheKey, total) }
        return total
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

    // MARK: - 歌手简介（插件简介 + 官方目录基本信息兜底）

    /// Singer biography for the artist page info sheet. Tries the
    /// platform's official singer-detail endpoint first; when the
    /// platform returns no biography, composes an honest basic-info
    /// block from official catalogue data already loaded (singer
    /// name, song count, representative works, albums) instead of
    /// inventing a biography. Never returns an empty string.
    static func artistBrief(source: LXCatalogPlatform, name: String,
                            artistID: String?, tracks: [Track]) async -> String {
        if let artistID, !artistID.isEmpty,
           let plugin = await pluginPlatform(for: source) {
            do {
                let bridge = await pluginBridge(plugin)
                let page = try await plugin.artistDetail(
                    id: pluginArtistIntID(artistID, bridge: bridge))
                let brief = (page.artist.briefDesc ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !brief.isEmpty {
                    logSection(source, page: "歌手页", section: "艺人简介",
                               endpoint: "插件 catalog@1/getArtistDetail", count: 1)
                    return brief
                }
                // Plugin answered without a brief: honest
                // basic-info fallback below.
                logSection(source, page: "歌手页", section: "艺人简介",
                           endpoint: "插件未返回简介，用官方目录基本信息兜底", count: 0)
                return basicArtistInfo(source: source, name: name, tracks: tracks)
            } catch is CancellationError {
                return basicArtistInfo(source: source, name: name, tracks: tracks)
            } catch {
                logPluginFailure(platform: source, surface: "artistBrief", error: error)
            }
        }
        logSection(source, page: "歌手页", section: "艺人简介",
                   endpoint: "官方简介未返回，用官方目录基本信息兜底", count: 0)
        return basicArtistInfo(source: source, name: name, tracks: tracks)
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

    /// 新碟上架。插件供数，刷新时用 offset 轮换批次
    /// （偏移批为空时退回第一批）；无插件返回空
    /// （推荐页改用新歌速递分区）。
    static func newAlbums(platform: LXCatalogPlatform, limit: Int = 12, generation: Int = 0) async -> [LXAlbumSummary] {
        guard let plugin = await pluginPlatform(for: platform) else { return [] }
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
            logPluginFailure(platform: platform, surface: "newAlbums", error: error)
            return []
        }
    }

    /// 热门歌手（推荐页「推荐歌手」）。QQ 走 SingerListServer
    /// （sin 是分页起始下标，刷新时推进 sin 轮换批次，空批退回
    /// 第一批）；其余平台返回空，由页面从推荐歌曲派生。
    static func hotArtists(platform: LXCatalogPlatform, limit: Int = 12, generation: Int = 0) async -> [LXArtistSummary] {
        guard let plugin = await pluginPlatform(for: platform) else { return [] }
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
            logPluginFailure(platform: platform, surface: "topArtists", error: error)
            return []
        }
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

    // MARK: - NetEase catalogue entries (stage 4: plugin single path)

    /// Page-facing NetEase directory entries (stage 4:
    /// plugin single path). The enabled NetEase plugin
    /// serves every entry; with no plugin the throwing
    /// entries throw `platformUnavailable` and the
    /// non-throwing ones return nil. Plugin errors
    /// surface unchanged (journaled once).

    /// 每日推荐歌曲。插件无 afresh 语义，忽略该参数。
    static func dailySongs(afresh: Bool = false) async throws -> [Track] {
        guard let plugin = await pluginPlatform(for: .wy) else {
            throw LXCatalogError.platformUnavailable
        }
        do {
            return pluginTracks(try await plugin.dailySongs(), platform: .wy)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logPluginFailure(platform: .wy, surface: "dailySongs", error: error)
            throw error
        }
    }

    /// 私人 FM。
    static func personalFM() async throws -> [Track] {
        guard let plugin = await pluginPlatform(for: .wy) else {
            throw LXCatalogError.platformUnavailable
        }
        do {
            return pluginTracks(try await plugin.personalFM(), platform: .wy)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logPluginFailure(platform: .wy, surface: "personalFM", error: error)
            throw error
        }
    }

    /// FM 不喜欢（垃圾桶）。写操作：插件单路，失败抛错。
    static func fmTrash(track: Track) async throws {
        guard let plugin = await pluginPlatform(for: .wy) else {
            throw LXCatalogError.platformUnavailable
        }
        await pluginBridge(plugin).remember(track)
        _ = try await plugin.dislikeSong(id: track.id, fromDaily: false)
    }

    /// 心动模式。插件可空歌单 id。
    static func intelligenceList(track: Track, playlistID: Int?) async throws -> [Track] {
        guard let plugin = await pluginPlatform(for: .wy) else {
            throw LXCatalogError.platformUnavailable
        }
        do {
            await pluginBridge(plugin).remember(track)
            return pluginTracks(
                try await plugin.intelligenceList(songID: track.id, playlistID: playlistID),
                platform: .wy)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logPluginFailure(platform: .wy, surface: "intelligenceList", error: error)
            throw error
        }
    }

    /// 「根据你喜爱的歌曲为你推荐」的个性化歌曲流。
    static func recommendedSongs(limit: Int = 30) async throws -> [Track] {
        guard let plugin = await pluginPlatform(for: .wy) else {
            throw LXCatalogError.platformUnavailable
        }
        do {
            let tracks = try await plugin.recommendedSongs()
            return Array(pluginTracks(tracks, platform: .wy).prefix(max(1, limit)))
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logPluginFailure(platform: .wy, surface: "recommendedSongs", error: error)
            throw error
        }
    }

    /// 新碟上架（网易云形态，页面现行 AlbumSummary 口径）。
    static func newAlbums(limit: Int = 30, offset: Int = 0) async throws -> [AlbumSummary] {
        guard let plugin = await pluginPlatform(for: .wy) else {
            throw LXCatalogError.platformUnavailable
        }
        do {
            return try await plugin.newAlbums(limit: limit, offset: offset)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logPluginFailure(platform: .wy, surface: "newAlbums", error: error)
            throw error
        }
    }

    /// 热门歌手（网易云形态）。
    static func topArtists(limit: Int = 100) async throws -> [ArtistSummary] {
        guard let plugin = await pluginPlatform(for: .wy) else {
            throw LXCatalogError.platformUnavailable
        }
        do {
            return try await plugin.topArtists(limit: limit)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logPluginFailure(platform: .wy, surface: "topArtists", error: error)
            throw error
        }
    }

    /// 私人雷达歌单。插件时用插件雷达列表；无插件时按
    /// 调用方给的官方雷达 id 表逐个取简介组装（id 表仍
    /// 归页面持有，本入口不复制一份会漂移的表）。
    static func radarPlaylists(fallbackIDs: [Int]) async throws -> [PluginRadarPlaylist] {
        // 阶段4：雷达只走插件，fallbackIDs（旧内置逐 id
        // 组装的兜底清单）保留签名兼容、不再使用。
        _ = fallbackIDs
        guard let plugin = await pluginPlatform(for: .wy) else {
            throw LXCatalogError.platformUnavailable
        }
        do {
            let radar = try await plugin.radarPlaylists()
            if !radar.isEmpty { return radar }
            throw LXCatalogError.invalidResponse
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logPluginFailure(platform: .wy, surface: "radarPlaylists", error: error)
            throw error
        }
    }

    /// 热歌榜歌曲（插件热歌榜详情，窗口轮换）。
    static func hotSongs(limit: Int = 30, offset: Int = 0) async throws -> [Track] {
        guard let plugin = await pluginPlatform(for: .wy) else {
            throw LXCatalogError.platformUnavailable
        }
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
            logPluginFailure(platform: .wy, surface: "hotSongs", error: error)
            throw error
        }
    }

    /// 个性化推荐歌单。
    static func personalizedPlaylists(limit: Int = 30, bypassCache: Bool = false) async throws -> [PlaylistSummary] {
        guard let plugin = await pluginPlatform(for: .wy) else {
            throw LXCatalogError.platformUnavailable
        }
        do {
            return try await plugin.recommendedPlaylists(limit: limit)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logPluginFailure(platform: .wy, surface: "personalizedPlaylists", error: error)
            throw error
        }
    }

    /// 登录态每日推荐歌单（recommend/resource）。
    static func recommendResourcePlaylists() async throws -> [PlaylistSummary] {
        guard let plugin = await pluginPlatform(for: .wy) else {
            throw LXCatalogError.platformUnavailable
        }
        do {
            return try await plugin.dailyPlaylists()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logPluginFailure(platform: .wy, surface: "dailyPlaylists", error: error)
            throw error
        }
    }

    /// 批量歌曲详情。返回曲目表本身。
    static func songDetails(ids: [Int]) async throws -> [Track] {
        guard !ids.isEmpty else { return [] }
        guard let plugin = await pluginPlatform(for: .wy) else {
            throw LXCatalogError.platformUnavailable
        }
        do {
            let tracks = try await plugin.songDetails(ids: ids)
            if !tracks.isEmpty { return pluginTracks(tracks, platform: .wy) }
            throw LXCatalogError.invalidResponse
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logPluginFailure(platform: .wy, surface: "songDetails", error: error)
            throw error
        }
    }

    /// 批量歌曲详情（响应形）。插件供数，响应模型
    /// 已无 privileges 字段（阶段4）。
    static func songDetailsResponse(ids: [Int]) async throws -> SongDetailResponse {
        guard !ids.isEmpty else {
            return SongDetailResponse(songs: [])
        }
        guard let plugin = await pluginPlatform(for: .wy) else {
            throw LXCatalogError.platformUnavailable
        }
        do {
            let tracks = try await plugin.songDetails(ids: ids)
            if !tracks.isEmpty {
                return SongDetailResponse(
                    songs: pluginTracks(tracks, platform: .wy))
            }
            throw LXCatalogError.invalidResponse
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logPluginFailure(platform: .wy, surface: "songDetailsResponse", error: error)
            throw error
        }
    }

    /// 云盘歌曲。插件供数：以 cloudTracks 全量页按
    /// offset/limit 切片（插件协议无分页参数）。
    static func cloudSongs(limit: Int = 1000, offset: Int = 0) async throws -> CloudResponse {
        guard let plugin = await pluginPlatform(for: .wy) else {
            throw LXCatalogError.platformUnavailable
        }
        do {
            let page = try await plugin.cloudTracks()
            let slice = Array(page.items.dropFirst(max(0, offset)).prefix(max(0, limit)))
            return CloudResponse(
                data: slice,
                hasMore: page.hasMore || offset + slice.count < page.items.count,
                size: page.size, maxSize: page.maxSize)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logPluginFailure(platform: .wy, surface: "cloudSongs", error: error)
            throw error
        }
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
        guard let plugin = await pluginPlatform(for: .wy) else {
            throw LXCatalogError.platformUnavailable
        }
        do {
            await pluginBridge(plugin).remember(track)
            let tracks = try await plugin.similarSongs(
                id: track.id, limit: limit + max(0, offset))
            return rotatedSimilarSlice(pluginTracks(tracks, platform: .wy),
                                       limit: limit, offset: offset)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logPluginFailure(platform: .wy, surface: "similarSongs", error: error)
            throw error
        }
    }

    /// 歌手简介。插件时走 artistDetail 的 briefDesc
    /// （插件无全文，不编造）；无插件走官方全文。
    static func artistIntroduction(artistID: Int) async -> String? {
        guard let plugin = await pluginPlatform(for: .wy) else {
            return nil
        }
        do {
            let page = try await plugin.artistDetail(id: artistID)
            let brief = (page.artist.briefDesc ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return brief.isEmpty ? nil : brief
        } catch is CancellationError {
            return nil
        } catch {
            logPluginFailure(platform: .wy, surface: "artistIntroduction", error: error)
            return nil
        }
    }

    /// 歌单详情（网易云原生形态）。插件供数，响应
    /// 模型已无 privileges 字段（阶段4）。
    static func playlistDetail(playlistID: Int) async throws -> PlaylistDetailResponse {
        guard let plugin = await pluginPlatform(for: .wy) else {
            throw LXCatalogError.platformUnavailable
        }
        do {
            var detail = try await plugin.playlistDetail(id: playlistID).detail
            detail.tracks = pluginTracks(detail.tracks, platform: .wy)
            return PlaylistDetailResponse(playlist: detail)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logPluginFailure(platform: .wy, surface: "playlistDetail", error: error)
            throw error
        }
    }

    /// 歌单前几首预览（轮换封面用）。插件无预览成员，
    /// 以详情曲目截取（成本为一次详情拉取）。
    static func playlistPreview(playlistID: Int, limit: Int = 8) async throws -> [Track] {
        guard let plugin = await pluginPlatform(for: .wy) else {
            throw LXCatalogError.platformUnavailable
        }
        do {
            let detail = try await plugin.playlistDetail(id: playlistID).detail
            return Array(pluginTracks(detail.tracks, platform: .wy).prefix(max(1, limit)))
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logPluginFailure(platform: .wy, surface: "playlistPreview", error: error)
            throw error
        }
    }

    /// 官方榜单（页面现行 ToplistItem 口径）。插件路只拉榜单列表：
    /// 预览行（前五歌曲，列表页取前三行小字）改由 toplistPreviews 按需并行补齐，
    /// 不再对全部榜单串行逐张 invoke（66 张 × 单次往返曾达 11s）。
    static func toplists(bypassCache: Bool = false) async throws -> [ToplistItem] {
        guard let plugin = await pluginPlatform(for: .wy) else {
            throw LXCatalogError.platformUnavailable
        }
        do {
            let charts = try await pluginToplists(plugin, bypassCache: bypassCache)
            let items = await plugin.toplistItems(summaries: charts)
            if !items.isEmpty { return items }
            throw LXCatalogError.invalidResponse
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logPluginFailure(platform: .wy, surface: "toplists", error: error)
            throw error
        }
    }

    /// 官方榜预览批量拉取：有界并发（上限 4，JS 队列串行执行 CPU
    /// 切片、网络等待重叠），单张 4s 超时丢弃不拖整批；返回
    /// id → 真实曲目（最多 10 首；发现页卡片取前 5、榜单
    /// 列表取前 3 做预览并同步回填 ToplistItem.tracks
    /// 字符串行）。插件无 getToplistPreview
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
        guard let plugin = await pluginPlatform(for: .wy) else {
            throw LXCatalogError.platformUnavailable
        }
        do {
            return try await plugin.categoryPlaylists(
                category: category, order: order, limit: limit, offset: offset)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logPluginFailure(platform: .wy, surface: "categoryPlaylists", error: error)
            throw error
        }
    }

    /// 精品歌单（游标分页）。
    static func highQualityPlaylists(category: String = "全部", limit: Int = 50,
                                     before: Int = 0, bypassCache: Bool = false)
        async throws -> (playlists: [PlaylistSummary], before: Int?, hasMore: Bool) {
        guard let plugin = await pluginPlatform(for: .wy) else {
            throw LXCatalogError.platformUnavailable
        }
        do {
            return try await plugin.highQualityPlaylists(
                category: category, limit: limit, before: before)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logPluginFailure(platform: .wy, surface: "highQualityPlaylists", error: error)
            throw error
        }
    }

    /// 歌手详情（歌手 + 热门歌曲）。
    static func artistDetail(artistID: Int) async throws -> ArtistResponse {
        guard let plugin = await pluginPlatform(for: .wy) else {
            throw LXCatalogError.platformUnavailable
        }
        do {
            let page = try await plugin.artistDetail(id: artistID)
            return ArtistResponse(
                artist: page.artist,
                hotSongs: pluginTracks(page.hotSongs, platform: .wy))
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logPluginFailure(platform: .wy, surface: "artistDetail", error: error)
            throw error
        }
    }

    /// 歌手全部歌曲分页（fix170 与 QQ 同口径）：
    /// 插件分页续拉填满本页，总量取插件回送或
    /// 歌手详情 songCount，续拉失效时转全量语料。
    static func artistSongs(artistID: Int, limit: Int = 50,
                            offset: Int = 0) async throws -> ArtistSongsResponse {
        guard await pluginPlatform(for: .wy) != nil else {
            throw LXCatalogError.platformUnavailable
        }
        do {
            let page = try await pluginArtistTracksPage(
                source: .wy, artistID: String(artistID), offset: offset, limit: limit)
            return ArtistSongsResponse(
                tracks: page.tracks, total: page.total, more: page.hasMore,
                rawCount: page.rawCount)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logPluginFailure(platform: .wy, surface: "artistTracks", error: error)
            throw error
        }
    }

    /// 歌手专辑分页。
    static func artistAlbums(artistID: Int, limit: Int = 100,
                             offset: Int = 0) async throws -> ArtistAlbumsResponse {
        guard let plugin = await pluginPlatform(for: .wy) else {
            throw LXCatalogError.platformUnavailable
        }
        do {
            let result = try await plugin.artistAlbums(
                id: artistID, limit: limit, offset: offset)
            return ArtistAlbumsResponse(
                hotAlbums: result.albums, more: result.hasMore)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logPluginFailure(platform: .wy, surface: "artistAlbums", error: error)
            throw error
        }
    }

    /// LX 相似歌手条目（fix170）：原生 ID 供进
    /// 同平台歌手详情页。
    struct LXSimilarArtist: Identifiable, Hashable, Sendable {
        let name: String
        let avatarURL: String?
        let artistID: String
        var id: String { artistID }
    }

    /// 相似歌手（LX 平台，fix170）：走插件
    /// catalog@1/getSimilarArtists；插件无此能力
    /// 或无结果时返回空，歌手页隐藏该板块、不编数据。
    static func similarArtists(source: LXCatalogPlatform, artistID: String) async -> [LXSimilarArtist] {
        let id = artistID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, source == .tx || source == .wy,
              let plugin = await pluginPlatform(for: source) else { return [] }
        do {
            let bridge = await pluginBridge(plugin)
            let summaries = try await plugin.similarArtists(
                id: pluginArtistIntID(id, bridge: bridge))
            var seen = Set<String>()
            let artists = summaries.compactMap { summary -> LXSimilarArtist? in
                let nativeID = bridge.artistNativeID(summary.id)
                let name = summary.name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty, !nativeID.isEmpty, nativeID != id,
                      seen.insert(nativeID).inserted else { return nil }
                return LXSimilarArtist(name: name, avatarURL: summary.picUrl,
                                       artistID: nativeID)
            }
            logSection(source, page: "歌手页", section: "相似歌手",
                       endpoint: "插件 catalog@1/getSimilarArtists", count: artists.count)
            return artists
        } catch is CancellationError {
            return []
        } catch {
            logPluginFailure(platform: source, surface: "similarArtists", error: error)
            return []
        }
    }

    /// 相似歌手。
    static func similarArtists(artistID: Int) async throws -> [ArtistSummary] {
        guard let plugin = await pluginPlatform(for: .wy) else {
            throw LXCatalogError.platformUnavailable
        }
        do {
            return try await plugin.similarArtists(id: artistID)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logPluginFailure(platform: .wy, surface: "similarArtists", error: error)
            throw error
        }
    }

    /// 歌手别名（歌词匹配用）。
    static func artistAliases(artistID: Int) async throws -> [String] {
        guard let plugin = await pluginPlatform(for: .wy) else {
            throw LXCatalogError.platformUnavailable
        }
        do {
            let aliases = try await plugin.artistAliases(id: artistID)
            if !aliases.isEmpty { return aliases }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logPluginFailure(platform: .wy, surface: "artistAliases", error: error)
            throw error
        }
        return []
    }

    /// 专辑详情。
    static func albumDetail(albumID: Int) async throws -> AlbumDetailResponse {
        guard let plugin = await pluginPlatform(for: .wy) else {
            throw LXCatalogError.platformUnavailable
        }
        do {
            let detail = try await plugin.albumDetail(id: albumID)
            return AlbumDetailResponse(
                album: detail.album,
                songs: pluginTracks(detail.songs, platform: .wy))
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logPluginFailure(platform: .wy, surface: "albumDetail", error: error)
            throw error
        }
    }

    /// 听歌排行（周/全部）。插件以当前插件账号为准。
    static func playRecords(userID: Int, week: Bool) async throws -> [PlayRecordItem] {
        guard let plugin = await pluginPlatform(for: .wy) else {
            throw LXCatalogError.platformUnavailable
        }
        do {
            let activeID = await plugin.activeUserID
            let accountID = activeID.isEmpty ? String(userID) : activeID
            return try await plugin.playRanking(userID: accountID, week: week)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logPluginFailure(platform: .wy, surface: "playRanking", error: error)
            throw error
        }
    }

    /// QQ 听歌排行（插件独有面；无插件抛 platformUnavailable，
    /// 页面保持现行空态）。
    static func listeningRank(period: Int) async throws -> [PlayRecordItem] {
        guard let plugin = await pluginPlatform(for: .tx) else {
            throw LXCatalogError.platformUnavailable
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

    /// 每日推荐歌曲（fix170 平台绑定）：网易云走插件
    /// dailySongs，QQ 走 QQ 插件「每日 30 首」
    /// （getDailySongs）；其余平台无官方每日推荐能力，
    /// 抛 platformUnavailable，不串用他平台数据。
    static func dailyRecommendSongs(platform: LXCatalogPlatform = .wy,
                                    afresh: Bool = false) async throws -> [Track] {
        switch platform {
        case .wy:
            return try await dailySongs(afresh: afresh)
        case .tx, .qs:
            guard let plugin = await pluginPlatform(for: platform) else {
                throw LXCatalogError.platformUnavailable
            }
            do {
                return pluginTracks(try await plugin.dailySongs(), platform: platform)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logPluginFailure(platform: platform, surface: "dailySongs", error: error)
                throw error
            }
        case .kg, .kw, .aggregate:
            throw LXCatalogError.platformUnavailable
        }
    }

    /// QQ 官方沉浸刷歌流（fix170 心动模式，fix217
    /// 主路切换）：主路为官方「猜你喜欢-沉浸刷歌」
    /// 电台（getRecommendedSongs，radio id=99，与
    /// 官方 For You 卡同源）；id=99 无货（空/失败）
    /// 时才回退官方雷达推荐流（qqRadarStreamTracks，
    /// getPersonalFm 插件内分页续拉）。两条都是官方
    /// 个性化连续流；都无货时抛错，宿主不本地拼凑
    /// 队列。
    static func immersiveStreamTracks(platform: LXCatalogPlatform) async throws -> [Track] {
        if platform == .qs {
            guard let plugin = await pluginPlatform(for: .qs) else {
                throw LXCatalogError.platformUnavailable
            }
            // 汽水心动：官方默认推荐流 song-tab（插件
            // getPersonalFm）；流空时以官方喜欢歌曲作种子
            // 队列，不再只认本地收藏。
            do {
                let tracks = pluginTracks(try await plugin.personalFM(), platform: .qs)
                if !tracks.isEmpty {
                    logSection(.qs, page: "心动模式", section: "官方推荐流",
                               endpoint: "插件 recommendations@1/getPersonalFm（song-tab）",
                               count: tracks.count)
                    return tracks
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logPluginFailure(platform: .qs, surface: "personalFM", error: error)
            }
            let liked = pluginTracks(try await plugin.likedSongs(), platform: .qs)
            logSection(.qs, page: "心动模式", section: "喜欢种子",
                       endpoint: "插件 library@1/getLikedSongs", count: liked.count)
            guard !liked.isEmpty else { throw LXCatalogError.platformUnavailable }
            return liked.shuffled()
        }
        guard platform == .tx else { throw LXCatalogError.platformUnavailable }
        guard let plugin = await pluginPlatform(for: .tx) else {
            throw LXCatalogError.platformUnavailable
        }
        var lastError: Error?
        do {
            let tracks = pluginTracks(try await plugin.recommendedSongs(), platform: .tx)
            if !tracks.isEmpty {
                logSection(.tx, page: "心动模式", section: "沉浸刷歌",
                           endpoint: "插件 recommendations@1/getRecommendedSongs（猜你喜欢-沉浸刷歌 id=99·主路）",
                           count: tracks.count)
                return tracks
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            lastError = error
            logPluginFailure(platform: .tx, surface: "recommendedSongs", error: error)
        }
        do {
            return try await qqRadarStreamTracks()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if lastError == nil { lastError = error }
        }
        if let lastError { throw lastError }
        throw LXCatalogError.platformUnavailable
    }

    /// QQ 官方雷达推荐流（fix217 起为心动模式回退
    /// 腿）：插件 getPersonalFm 直调官方
    /// GetRadarSong 分页流。仅 id=99 无货时调用
    /// （immersiveStreamTracks 回退与 PlayerService
    /// 续拉零新增终局）；无能力/空批抛错由调用方
    /// 落终局。
    static func qqRadarStreamTracks() async throws -> [Track] {
        guard let plugin = await pluginPlatform(for: .tx) else {
            throw LXCatalogError.platformUnavailable
        }
        let canPersonalFM = await MainActor.run {
            plugin.hasCapability("recommendations@1", "getPersonalFm")
        }
        guard canPersonalFM else { throw LXCatalogError.platformUnavailable }
        let tracks: [Track]
        do {
            tracks = pluginTracks(try await plugin.personalFM(), platform: .tx)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logPluginFailure(platform: .tx, surface: "personalFM", error: error)
            throw error
        }
        guard !tracks.isEmpty else { throw LXCatalogError.platformUnavailable }
        logSection(.tx, page: "心动模式", section: "沉浸刷歌",
                   endpoint: "插件 recommendations@1/getPersonalFm（官方雷达流·回退）",
                   count: tracks.count)
        return tracks
    }

    // MARK: - 推荐页第二页模式卡（fix171）

    /// 「相似艺人」卡数据（网易云，fix171）：种子为
    /// 用户喜欢的艺人（插件关注歌手，缺失时红心歌
    /// 曲歌手兜底），相似艺人走插件
    /// catalog@1/getSimilarArtists。无种子或无相似
    /// 结果返回 nil，卡片隐藏、不编数据。
    struct LXSimilarArtistCardData: Sendable {
        var seedName: String
        var seedAvatarURL: URL?
        var seedID: String
        var similars: [LXSimilarArtist]
    }

    static func similarArtistCardData() async -> LXSimilarArtistCardData? {
        guard let plugin = await pluginPlatform(for: .wy) else { return nil }
        let bridge = await pluginBridge(plugin)
        var seeds: [(id: String, name: String, avatar: URL?)] = []
        if let followed = try? await plugin.followedArtists() {
            seeds = followed.compactMap { summary in
                let native = bridge.artistNativeID(summary.id)
                guard !native.isEmpty, !summary.name.isEmpty else { return nil }
                return (native, summary.name, summary.picUrl?.resizedImageURL(512))
            }
        }
        if seeds.isEmpty {
            let likedIDs = await MainActor.run {
                Array(AccountStore.shared.likedTrackIDs.prefix(24))
            }
            if !likedIDs.isEmpty,
               let details = try? await songDetails(ids: likedIDs) {
                var seen = Set<String>()
                for track in details {
                    for artist in track.artists {
                        let native = artist.providerID
                            ?? (artist.id > 0 ? bridge.artistNativeID(artist.id) : "")
                        guard !native.isEmpty, !artist.name.isEmpty,
                              seen.insert(native).inserted else { continue }
                        seeds.append((native, artist.name,
                                      artist.picUrl.flatMap { URL(string: $0) }))
                    }
                }
            }
        }
        for seed in seeds.prefix(3) {
            let similars = await similarArtists(source: .wy, artistID: seed.id)
            guard !similars.isEmpty else { continue }
            logSection(.wy, page: "推荐页", section: "相似艺人卡",
                       endpoint: "插件 catalog@1/getSimilarArtists（种子：\(seed.name)）",
                       count: similars.count)
            return LXSimilarArtistCardData(
                seedName: seed.name, seedAvatarURL: seed.avatar,
                seedID: seed.id, similars: similars)
        }
        logSection(.wy, page: "推荐页", section: "相似艺人卡",
                   endpoint: "插件 catalog@1/getSimilarArtists（无种子或无相似结果，卡隐藏）",
                   count: 0)
        return nil
    }

    /// 「相似艺人」漫游队列：种子艺人热门曲与相似
    /// 艺人热门曲交错（种子在前轮转），去重截 40 首。
    static func similarArtistRoamTracks(
        card: LXSimilarArtistCardData
    ) async -> [Track] {
        var buckets: [[Track]] = []
        if let seedTracks = try? await artistTracks(source: .wy, id: card.seedID) {
            buckets.append(Array(seedTracks.prefix(12)))
        }
        for similar in card.similars.prefix(3) {
            if let tracks = try? await artistTracks(source: .wy, id: similar.artistID) {
                buckets.append(Array(tracks.prefix(8)))
            }
        }
        var result: [Track] = []
        var seen = Set<String>()
        var index = 0
        while result.count < 40 {
            var progressed = false
            for bucket in buckets where index < bucket.count {
                progressed = true
                let track = bucket[index]
                if seen.insert(track.playbackKey).inserted {
                    result.append(track)
                }
            }
            if !progressed { break }
            index += 1
        }
        return result
    }

    /// QQ 电台条目（fix171「歌手漫游 Star Mix」卡面
    /// 载体）：fix172 起 Star Mix 固定为猜你喜欢流
    /// id=99，条目由宿主直连首批曲目合成（标题
    /// 「猜你喜欢」、封面取首曲专辑图）。
    struct LXRadioSummary: Sendable {
        var id: String
        var title: String
        var coverURL: URL?
    }

    /// QQ 猜你喜欢流（fix172 Star Mix 宿主直连）：
    /// 官方个性化电台 id=99，宿主经 QQGuessStreamClient
    /// 直调 musicu，不经插件电台列表。`first` 为新会话
    /// 首拉，续拉由调用方按 songmid 去重（流无游标）。
    static func qqGuessTracks(first: Bool) async throws -> [Track] {
        do {
            let tracks = try await QQGuessStreamClient.guessTracks(first: first)
            logSection(.tx, page: "推荐页", section: "歌手漫游猜你喜欢",
                       endpoint: "宿主直连 music.radioProxy.MbTrackRadioSvr/get_radio_track id=99 firstplay=\(first ? 1 : 0)",
                       count: tracks.count)
            return tracks
        } catch is CancellationError {
            // 任务取消不是取歌失败（fix173）：页面任务
            // 重启/切平台取消在途请求时静默上抛，不打
            // 失败行（日志 16:26:53 误报根因）。
            throw CancellationError()
        } catch {
            // Failure detail for the first real-device
            // verdict (fix172 复核 S1): the reason plus
            // firstplay distinguish credential, session
            // and module rejections in the log. Wire code
            // and response keys ride along (fix173).
            let codeText = (error as? QQHostMusicuError)?.code
                .map { " code=\($0)" } ?? ""
            DiagnosticLogStore.shared.append(
                level: .warning, category: "歌手漫游",
                message: "猜你喜欢流取歌失败（firstplay=\(first ? 1 : 0)）",
                detail: "\(error.localizedDescription)\(codeText)",
                runCategory: .network)
            throw error
        }
    }

    /// QQ 官方「歌手漫游」AI Mix 歌单（fix265）：用户
    /// 分享链接为 playlist.html?id=211192（dirid，
    /// hosteuin 脱敏），即账号名下官方 AI 歌单（50 首
    /// 每日更新）。匿名直调 CgiGetDiss 回 80120（需
    /// 本人登录态），故直接走宿主直连 CgiGetDiss（dirid=211192）
    /// 以本人凭证拉取，不依赖任何插件登录态或自建歌单列表。
    /// 取不到回 nil 并记名日志，不拿别的歌单冒充官方 Mix。
    struct QQSingerMix {
        let playlistID: String
        let name: String
        let coverURL: URL?
        let tracks: [Track]
    }

    static func qqSingerMix() async -> QQSingerMix? {
        if Task.isCancelled { return nil }
        return await qqSingerMixHostDirect(playlistID: "211192")
    }

    /// 宿主直连 CgiGetDiss 取官方 Mix 歌单与曲目（fix265）：
    /// 本人登录态下以 dirid/disstid 取 songlist 与 dirinfo，
    /// 不依赖插件自建歌单列表；曲目经 QQGuessStreamClient
    /// 同一映射成形。
    private static func qqSingerMixHostDirect(playlistID: String) async -> QQSingerMix? {
        guard let numericID = Int(playlistID), numericID > 0 else { return nil }
        let data: [String: Any]
        do {
            data = try await QQDurationReporter.shared.hostMusicuData(
                module: "music.srfDissInfo.DissInfo",
                method: "CgiGetDiss",
                param: ["disstid": numericID, "dirid": numericID,
                        "song_begin": 0, "song_num": 100,
                        "onlysonglist": 0, "userinfo": 1, "tag": 1])
        } catch is CancellationError {
            return nil
        } catch {
            let codeText = (error as? QQHostMusicuError)?.code
                .map { " code=\($0)" } ?? ""
            DiagnosticLogStore.shared.append(
                level: .warning, category: "歌手漫游",
                message: "官方 Mix 宿主直连失败（dirid=\(playlistID)）",
                detail: "\(error.localizedDescription)\(codeText)",
                runCategory: .network)
            return nil
        }
        let rows = (data["songlist"] as? [Any])
            ?? (data["songInfoList"] as? [Any]) ?? []
        var seen = Set<String>()
        var tracks: [Track] = []
        for row in rows {
            guard let object = row as? [String: Any],
                  let track = QQGuessStreamClient.track(
                    fromQQSongObject: QQGuessStreamClient.unwrap(object)),
                  seen.insert(track.playbackKey).inserted
            else { continue }
            tracks.append(track)
        }
        guard !tracks.isEmpty else {
            DiagnosticLogStore.shared.append(
                level: .warning, category: "歌手漫游",
                message: "官方 Mix 取曲为空",
                detail: "宿主 CgiGetDiss（dirid=\(playlistID)）返回 songlist 为空",
                runCategory: .network)
            return nil
        }
        let dirinfo = data["dirinfo"] as? [String: Any]
        let rawTitle = (dirinfo?["title"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let title = (rawTitle?.isEmpty == false) ? rawTitle! : "歌手漫游"
        let picString = ((dirinfo?["picurl"] as? String) ?? (dirinfo?["pic_url"] as? String))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let coverURL = picString.flatMap { $0.isEmpty ? nil : URL(string: $0) }
            ?? tracks.first?.album.picUrl?.resizedImageURL(1024)
        logSection(.tx, page: "推荐页", section: "歌手漫游官方Mix",
                   endpoint: "宿主直连 CgiGetDiss（dirid=\(playlistID)）",
                   count: tracks.count)
        return QQSingerMix(
            playlistID: playlistID,
            name: title,
            coverURL: coverURL,
            tracks: tracks)
    }

    /// 电台歌曲：id=99 走宿主直连猜你喜欢流（新会话
    /// 首拉口径，供最近播放重载）；其余电台 id 为
    /// build-169 及以前的存量电台上下文，保留插件
    /// 电台路径（pf.radiosvr/GetRadiosonglist）不失效。
    static func qqRadioTracks(id: String) async throws -> [Track] {
        if id == "99" {
            return try await qqGuessTracks(first: true)
        }
        let detail = try await playlistDetail(source: .tx, id: id)
        logSection(.tx, page: "推荐页", section: "歌手漫游电台",
                   endpoint: "插件 catalog@1/getPlaylistDetail 电台路径（pf.radiosvr/GetRadiosonglist）",
                   count: detail.tracks.count)
        return detail.tracks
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
        guard let plugin = await pluginPlatform(for: .wy) else {
            throw LXCatalogError.platformUnavailable
        }
        do {
            let tracks = try await plugin.similarSongs(id: id, limit: limit + max(0, offset))
            return rotatedSimilarSlice(pluginTracks(tracks, platform: .wy),
                                       limit: limit, offset: offset)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logPluginFailure(platform: .wy, surface: "similarSongs", error: error)
            throw error
        }
    }

    static func recommendResource(platform: LXCatalogPlatform = .wy) async throws -> [PlaylistSummary] {
        try await recommendResourcePlaylists()
    }

    static func personalizedPlaylists(platform: LXCatalogPlatform = .wy, limit: Int = 30,
                                      bypassCache: Bool = false) async throws -> [PlaylistSummary] {
        try await personalizedPlaylists(limit: limit, bypassCache: bypassCache)
    }

    static func personalFM(platform: LXCatalogPlatform = .wy) async throws -> [Track] {
        switch platform {
        case .wy:
            return try await personalFM()
        case .tx, .qs:
            guard let plugin = await pluginPlatform(for: platform) else {
                throw LXCatalogError.platformUnavailable
            }
            do {
                return pluginTracks(try await plugin.personalFM(), platform: platform)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logPluginFailure(platform: platform, surface: "personalFM", error: error)
                throw error
            }
        case .kg, .kw, .aggregate:
            throw LXCatalogError.platformUnavailable
        }
    }

    static func intelligenceList(platform: LXCatalogPlatform = .wy,
                                 songID: Int, playlistID: Int) async throws -> [Track] {
        guard let plugin = await pluginPlatform(for: .wy) else {
            throw LXCatalogError.platformUnavailable
        }
        do {
            return pluginTracks(
                try await plugin.intelligenceList(songID: songID, playlistID: playlistID),
                platform: .wy)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logPluginFailure(platform: .wy, surface: "intelligenceList", error: error)
            throw error
        }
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

    /// Artist hot tracks by source + string id (playback-context
    /// and CarPlay entry). Plugin single path for wy/tx; kg/kw
    /// read their first songs page.
    static func artistTracks(source: LXCatalogPlatform, id: String) async throws -> [Track] {
        switch source {
        case .wy:
            guard let artistID = Int(id) else {
                throw LXCatalogError.invalidResponse
            }
            return try await artistDetail(artistID: artistID).hotSongs
        case .tx, .qs:
            guard await pluginPlatform(for: source) != nil else {
                throw LXCatalogError.platformUnavailable
            }
            return await artistHotSongs(source: source, artistID: id, limit: 100)
        case .kg, .kw:
            return await artistSongsPage(source: source, artistID: id, offset: 0, limit: 100).tracks
        case .aggregate:
            throw LXCatalogError.invalidResponse
        }
    }

    /// Short artist description for previews (the full
    /// introduction lives on the artist page). Non-throwing:
    /// failure reads as no description.
    static func artistBriefDesc(platform: LXCatalogPlatform = .wy, id: Int) async -> String? {
        guard let plugin = await pluginPlatform(for: .wy) else {
            return nil
        }
        do {
            let page = try await plugin.artistDetail(id: id)
            let brief = (page.artist.briefDesc ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return brief.isEmpty ? nil : brief
        } catch is CancellationError {
            return nil
        } catch {
            logPluginFailure(platform: .wy, surface: "artistBriefDesc", error: error)
            return nil
        }
    }

    /// 阶段4本地限流判定：聚合层归一的
    /// `LXCatalogError.rateLimited`，或插件以业务码
    /// 405（操作频繁）报告的限流。
    static func isRateLimited(_ error: Error) -> Bool {
        if let catalogError = error as? LXCatalogError, catalogError.isRateLimited {
            return true
        }
        if let pluginError = error as? PluginError, pluginError.code == "405" {
            return true
        }
        return false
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
        case .qs: provider = .qishui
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

    // MARK: - Comments (stage 4: plugin single path)

    private static func commentPlatform(for track: Track) -> LXCatalogPlatform? {
        let source = (track.source ?? track.sourceMetadata["source"] ?? "").lowercased()
        switch source {
        case "wy", "netease", "163": return .wy
        case "tx", "qq", "qqmusic": return .tx
        case "qs", "qishui": return .qs
        default: return nil
        }
    }

    /// 歌曲评论。网易云走插件单路；QQ 走宿主官方读
    /// 侧（fix173 恢复阶段4前行为：QQ 插件把热门/
    /// 最新合并成同一列表且分页口径错位，宿主直读
    /// 官方 H5 最新 + musicu 热门两路，含楼中楼与
    /// 真实总数）。QQ 写操作走宿主官方写通道
    /// （fix184，见 postComment）。
    static func comments(track: Track, sort: PluginCommentSort = .hot,
                         offset: Int = 0, limit: Int = 50,
                         before: Double = 0) async throws -> PluginCommentsPage {
        guard let platform = commentPlatform(for: track) else {
            throw LXCatalogError.unsupported
        }
        if platform == .tx {
            return try await qqComments(track: track, sort: sort, offset: offset, limit: limit)
        }
        guard let plugin = await pluginPlatform(for: platform) else {
            throw LXCatalogError.platformUnavailable
        }
        do {
            return try await plugin.comments(
                for: track, sort: sort, offset: offset, limit: limit, before: before)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logPluginFailure(platform: platform, surface: "comments", error: error)
            throw error
        }
    }

    /// plugin_data JSON payload flattened to string
    /// values (numbers stringified), for QQ identity
    /// fields (qqMid / qqMediaMid / qqSongId).
    private static func qqPluginDataValues(_ encoded: String?) -> [String: String] {
        guard let encoded,
              let object = (try? JSONSerialization.jsonObject(
                with: Data(encoded.utf8))) as? [String: Any] else { return [:] }
        var values: [String: String] = [:]
        for (key, value) in object {
            if let string = value as? String, !string.isEmpty {
                values[key] = string
            } else if let number = value as? NSNumber {
                values[key] = number.stringValue
            }
        }
        return values
    }

    /// QQ host comment read: page-number paging over the
    /// official endpoints, converted to the shared page
    /// model. The numeric song id resolves from track
    /// metadata or the reporter's cached detail lookup.
    /// Numeric QQ song id for the host comment routes
    /// (read fix173, write fix184 share this chain).
    private static func qqSongID(for track: Track) async -> Int? {
        let songMid = track.sourceMetadata["songmid"] ?? ""
        // Numeric id sources (fix173): plugin_data.qqSongId
        // / metadata songId carry the real QQ song id;
        // sourceMetadata["qqSongId"] alone has no writer
        // and read nil for every plugin track.
        let pluginData = Self.qqPluginDataValues(track.sourceMetadata["plugin_data"])
        let knownID = track.sourceMetadata["qqSongId"].flatMap(Int.init)
            ?? track.sourceMetadata["songId"].flatMap(Int.init)
            ?? pluginData["qqSongId"].flatMap(Int.init)
            ?? pluginData["songId"].flatMap(Int.init)
            ?? (songMid.allSatisfy(\.isNumber) && !songMid.isEmpty ? Int(songMid) : nil)
        return await QQDurationReporter.shared.numericSongID(
            songMid: songMid, knownID: knownID)
    }

    private static func qqComments(
        track: Track, sort: PluginCommentSort, offset: Int, limit: Int
    ) async throws -> PluginCommentsPage {
        guard let songID = await qqSongID(for: track) else {
            throw LXCatalogError.unsupported
        }
        let pageSize = max(1, min(limit, 50))
        let page = max(0, offset / pageSize)
        let result: QQDurationReporter.QQCommentPage
        do {
            result = sort == .hot
                ? try await QQDurationReporter.shared.hotComments(
                    songID: songID, page: page, pageSize: pageSize)
                : try await QQDurationReporter.shared.latestComments(
                    songID: songID, page: page, pageSize: pageSize)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logPluginFailure(platform: .tx, surface: "comments-host", error: error)
            throw error
        }
        let converted = result.entries.map { Self.pluginComment($0) }
        return PluginCommentsPage(
            comments: converted,
            hotComments: sort == .hot ? converted : [],
            total: result.total,
            hasMore: result.hasMore,
            rawCount: result.rawCount)
    }

    private static func pluginComment(_ entry: QQDurationReporter.QQCommentEntry) -> PluginComment {
        // fix184: id is the raw CmId and praise/own state
        // comes from the logged-in read, so the sheet's
        // like toggle and delete entry work for QQ.
        PluginComment(
            id: entry.id,
            content: entry.content,
            time: entry.time ?? Date(timeIntervalSince1970: 0),
            likedCount: entry.likedCount,
            liked: entry.isPraised,
            user: PluginCommentUser(
                id: entry.authorEncryptUIN ?? "",
                nickname: entry.nickname, avatarURL: entry.avatarURL),
            replyToNickname: nil,
            replyToContent: nil,
            replies: entry.replies.map { pluginComment($0) },
            location: entry.location,
            isOwn: entry.isSelf,
            rootID: entry.rootCmID)
    }

    /// 发表评论。网易云走插件单路；QQ 走宿主官方
    /// 写通道（fix184，QQ 插件无评论写能力，与读侧
    /// 宿主直连对称）。`replyingTo` 非空时作为回复
    /// 发表（原始 CmId）；`replyRootID` 为回复目标
    /// 所属楼主 CmId（子评论回复被服务端明确拒绝
    /// 时退回楼主重发一次，fix184 复核 L5）。返回
    /// 新评论 CmId（QQ 路径，供发表后可见性核对；
    /// 插件路径无此数据返回 nil）。
    static func postComment(
        track: Track, content: String, replyingTo commentID: String? = nil,
        replyRootID: String? = nil
    ) async throws -> String? {
        guard let platform = commentPlatform(for: track) else {
            throw LXCatalogError.unsupported
        }
        if platform == .tx {
            guard let songID = await qqSongID(for: track) else {
                throw LXCatalogError.unsupported
            }
            do {
                let result = try await QQDurationReporter.shared.postQQComment(
                    songID: songID, content: content,
                    replyingToCmID: commentID)
                return result.addedCmID
            } catch let error as QQDurationReporter.QQCommentWriteError {
                // Sub-comment reply rejected outright (not
                // 10009, not auth, not uncertain): the
                // server may not accept a sub CmId as
                // RepliedCmId; fall back to the floor
                // owner once. The rejected attempt did
                // not execute, so this cannot duplicate.
                if case .rejected = error,
                   let commentID, let replyRootID,
                   !replyRootID.isEmpty, replyRootID != commentID {
                    do {
                        let result = try await QQDurationReporter.shared.postQQComment(
                            songID: songID, content: content,
                            replyingToCmID: replyRootID)
                        return result.addedCmID
                    } catch let retryError as QQDurationReporter.QQCommentWriteError {
                        throw Self.mapQQWriteError(retryError)
                    }
                }
                throw Self.mapQQWriteError(error)
            }
        }
        guard let plugin = await pluginPlatform(for: platform) else {
            throw LXCatalogError.platformUnavailable
        }
        // 写前对齐插件侧会话（fix173）：宿主已登录而
        // 插件运行时会话未推送到位时，插件写调用会
        // 报 auth-required；先重推会话并续期一次，
        // auth-required 时重推后重试一次。
        await MainActor.run { plugin.repushSession() }
        await plugin.prepareSession()
        do {
            try await plugin.postComment(track: track, content: content, replyingTo: commentID)
        } catch {
            guard Self.isAuthRequired(error) else { throw error }
            await MainActor.run { plugin.repushSession() }
            try await plugin.postComment(track: track, content: content, replyingTo: commentID)
        }
        return nil
    }

    private static func isAuthRequired(_ error: Error) -> Bool {
        (error as? PluginPlatformError) == .authRequired
    }

    /// 网易云数字歌曲 id（宿主评论点赞用）：插件轨道
    /// 的原生 id 在 `songmid` 元数据里（网易云为数字
    /// 串），`track.id` 是其 intID 形态，作兜底。
    private static func wySongID(for track: Track) -> Int? {
        if let native = track.sourceMetadata["songmid"],
           let id = Int(native), id > 0 {
            return id
        }
        return track.id > 0 ? track.id : nil
    }

    /// 评论点赞。QQ 走宿主官方写通道（fix184）；网易
    /// 云同样改宿主直连（fix184：插件请求被官方风控
    /// 以「设备存在安全风险」拦截，宿主以自洽设备指
    /// 纹走官方 eapi/weapi 口径，见
    /// NeteaseCommentLike）。歌曲 id 解析不出的轨道
    /// 保留插件单路兜底。
    static func likeComment(track: Track, commentID: String, liked: Bool) async throws {
        guard let platform = commentPlatform(for: track) else {
            throw LXCatalogError.unsupported
        }
        if platform == .tx {
            do {
                try await QQDurationReporter.shared.setQQCommentPraised(
                    cmID: commentID, praised: liked)
            } catch let error as QQDurationReporter.QQCommentWriteError {
                throw Self.mapQQWriteError(error)
            }
            return
        }
        if platform == .wy, let songID = wySongID(for: track) {
            do {
                try await NeteaseCommentLike.setCommentLiked(
                    songID: songID, commentID: commentID, liked: liked)
            } catch NeteaseCommentLikeError.notLoggedIn {
                throw PluginPlatformError.authRequired
            }
            return
        }
        guard let plugin = await pluginPlatform(for: platform) else {
            throw LXCatalogError.platformUnavailable
        }
        await MainActor.run { plugin.repushSession() }
        try await plugin.likeComment(track: track, commentID: commentID, liked: liked)
    }

    /// 删除评论。QQ 走宿主官方写通道（fix184）。
    static func deleteComment(track: Track, commentID: String) async throws {
        guard let platform = commentPlatform(for: track) else {
            throw LXCatalogError.unsupported
        }
        if platform == .tx {
            do {
                try await QQDurationReporter.shared.deleteQQComment(cmID: commentID)
            } catch let error as QQDurationReporter.QQCommentWriteError {
                throw Self.mapQQWriteError(error)
            }
            return
        }
        guard let plugin = await pluginPlatform(for: platform) else {
            throw LXCatalogError.platformUnavailable
        }
        await MainActor.run { plugin.repushSession() }
        try await plugin.deleteComment(track: track, commentID: commentID)
    }

    /// QQ 写错误映射：未登录与插件 authRequired 同
    /// 待遇（登录过期提示）；风控验证原样上抛给
    /// 评论页弹验证入口；其余透传服务端文案。
    private static func mapQQWriteError(
        _ error: QQDurationReporter.QQCommentWriteError
    ) -> Error {
        switch error {
        case .notLoggedIn:
            return PluginPlatformError.authRequired
        case .verifyRequired:
            return error
        case .rejected(_, let message):
            return QQHostMusicuError(code: nil, detail: message ?? "评论操作被拒绝")
        case .uncertain(let detail):
            return QQHostMusicuError(code: nil, detail: detail)
        }
    }

}

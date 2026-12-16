import Foundation
import CommonCrypto
import Compression
import CoreFoundation

/// LX Music's catalogue side. Search, songlists and hot words come from the
/// selected catalogue platform; an imported User API script is kept for
/// playback, lyrics and artwork resolution.
enum LXCatalogPlatform: String, CaseIterable, Identifiable {
    case aggregate
    case kg
    case tx
    case wy
    case sd

    /// Catalogue adapters that are actually supported by the app UI.
    /// Qishui talks to the car open-SDK protocol (search / playlists / feed);
    /// home songlists and charts are not part of that protocol yet.
    static var catalogueCases: [LXCatalogPlatform] {
        allCases.filter { $0 != .aggregate }
    }

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .aggregate: return "聚合"
        case .kg: return "酷狗音乐"
        case .tx: return "QQ 音乐"
        case .wy: return "网易云音乐"
        case .sd: return "汽水音乐"
        }
    }
    var sourceID: String? {
        switch self {
        case .aggregate: return nil
        case .kg: return "kg"
        case .tx: return "tx"
        case .wy: return "wy"
        case .sd: return "sd"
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
        case "kg", "kugou": return "酷狗"
        case "tx", "qq", "qqmusic", "qq-music": return "QQ 音乐"
        case "sd", "soda", "sodamusic", "soda-music", "qishui", "qishui-music": return "汽水音乐"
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

    static func search(_ keyword: String, platform: LXCatalogPlatform,
                       page: Int = 1, limit: Int = 30) async throws -> [Track] {
        try await searchWithTotal(keyword, platform: platform, page: page, limit: limit).tracks
    }

    /// 单曲搜索 + 官方总量（build127 搜索数量行）：
    /// total 取各平台官方字段（网易云 songCount、酷狗
    /// data.total、QQ meta.sum、汽水 total_count 系），
    /// 取不到为 nil，上层显示已加载数不编总数。
    static func searchWithTotal(_ keyword: String, platform: LXCatalogPlatform,
                                page: Int = 1, limit: Int = 30)
        async throws -> (tracks: [Track], total: Int?) {
        let keyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return ([], nil) }

        if platform == .aggregate {
            let aggregateStartedAt = ContinuousClock.now
            let results = await withTaskGroup(of: AggregateSearchOutcome.self,
                                              returning: (tracks: [[Track]], failures: Int, rateLimited: Bool).self) { group in
                for item in LXCatalogPlatform.catalogueCases where item != .aggregate {
                    group.addTask {
                        do {
                            return .success(try await search(keyword, platform: item, page: page, limit: limit))
                        } catch {
                            return .failure(rateLimited: NeteaseAPI.isRateLimited(error))
                        }
                    }
                }
                var all: [[Track]] = []
                var failures = 0
                var rateLimited = false
                for await outcome in group {
                    switch outcome {
                    case .success(let tracks):
                        all.append(tracks)
                    case .failure(let limited):
                        failures += 1
                        rateLimited = rateLimited || limited
                    }
                }
                return (all, failures, rateLimited)
            }
            var seen = Set<String>()
            let merged = results.tracks.flatMap { $0 }.filter {
                let key = "\($0.name.lowercased())|\($0.artistNames.lowercased())"
                return seen.insert(key).inserted
            }
            SearchRequestLog.log(
                platform: "aggregate", keyword: keyword, type: "songs",
                elapsedMS: SearchRequestLog.milliseconds(aggregateStartedAt.duration(to: ContinuousClock.now)),
                outcome: merged.isEmpty && results.failures > 0
                    ? (results.rateLimited ? "405" : "unavailable") : "200",
                cacheState: "miss", gateWaitMS: 0, attempt: 0)
            // An empty aggregate result is only a real "no matches" result
            // when every adapter completed successfully. Do not turn a
            // transient NetEase/network failure into a misleading empty page.
            // A NetEase 405 among the failures stays recognizable so the
            // search UI backs off instead of treating it as a plain outage;
            // partial results from other platforms still return normally.
            if merged.isEmpty, results.failures > 0 {
                throw results.rateLimited ? LXCatalogError.rateLimited : LXCatalogError.unavailable
            }
            return (merged, nil)
        }

        // QQ's mobile endpoint rejects large pages and KuGou intermittently
        // returns an empty 200 response when queried only once. Keep these
        // details at the catalogue boundary so every caller (songs, artists,
        // albums and cross-source matching) gets the same reliable behavior.
        let requestLimit = max(1, min(limit, platform == .tx ? 50 : 100))
        // NetEase rate-limits search aggressively (405): a blind second
        // attempt doubles every empty result and re-fires into the limit
        // window. NeteaseAPI.search is single-shot like MeloX, with its
        // own 405 cooldown gate; recovery is the search UI's delayed
        // backoff retry, not this wrapper. QQ and KuGou already retry
        // inside their adapters (QQ's 3-send loop, KuGou's 4 request
        // variants), so this outer loop runs once for them too —
        // stacking both layers multiplied one search into 9–12 sends.
        // Qishui has no inner retry and keeps its second attempt.
        let attempts = platform == .sd ? 2 : 1
        var lastError: Error?

        for attempt in 0..<attempts {
            let attemptStartedAt = ContinuousClock.now
            do {
                let result = try await searchOnceWithTotal(keyword, platform: platform,
                                                           page: page, limit: requestLimit)
                logSearchAttempt(platform: platform, keyword: keyword, type: "songs",
                                 startedAt: attemptStartedAt, outcome: "200", attempt: attempt)
                if !result.tracks.isEmpty || attempt == attempts - 1 { return result }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logSearchAttempt(platform: platform, keyword: keyword, type: "songs",
                                 startedAt: attemptStartedAt,
                                 outcome: SearchRequestLog.outcomeCode(for: error), attempt: attempt)
                lastError = error
            }

            if attempt < attempts - 1 {
                try? await Task.sleep(for: .milliseconds(180 * (attempt + 1)))
            }
        }

        if let lastError { throw lastError }
        return ([], nil)
    }

    /// Per-platform outcome of one aggregate search leg. Carries only
    /// whether the failure was a rate limit, which is all the
    /// aggregate throw decision needs (and keeps the task-group
    /// element `Sendable`).
    private enum AggregateSearchOutcome: Sendable {
        case success([Track])
        case failure(rateLimited: Bool)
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
        switch platform {
        case .kg: return try await searchKugouWithTotal(keyword, page: page, limit: limit)
        case .tx: return try await searchQQWithTotal(keyword, page: page, limit: limit)
        case .wy:
            let result = try await NeteaseAPI.search(keyword, type: .songs,
                                                     limit: limit, offset: max(0, page - 1) * limit)
            return ((result.songs ?? []).map { $0.withSource("wy") },
                    (result.songCount ?? 0) > 0 ? result.songCount : nil)
        case .sd:
            let pageResult = try await QishuiCatalogService.searchPage(
                keyword, cursor: String(max(0, (page - 1) * limit)), limit: limit)
            return (pageResult.tracks, pageResult.total)
        case .aggregate: throw LXCatalogError.unsupported
        }
    }

    /// Find the same song on another catalogue platform before asking the LX
    /// User API to resolve it. Reusing the original platform's ID is unsafe:
    /// a Kugou hash is not a QQ mid or NetEase song ID, and doing so
    /// is what makes a cross-platform fallback return the wrong song.
    static func matchingTrack(_ sourceTrack: Track, on platform: String) async -> Track? {
        guard let platform = LXCatalogPlatform(rawValue: platform), platform != .aggregate else {
            return nil
        }
        let keyword = [sourceTrack.name, sourceTrack.artistNames]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !keyword.isEmpty,
              let candidates = try? await search(keyword, platform: platform, page: 1, limit: 12),
              !candidates.isEmpty else { return nil }

        return NeteaseTrackMatcher.bestCandidate(for: sourceTrack, in: candidates)
    }

    /// Loads an album as a source-owned detail page. LX sources do not share
    /// NetEase's numeric album IDs, so the page first uses the source ID from
    /// the search result and then falls back to an album-name search when a
    /// provider omits that ID or changes its detail envelope.
    static func albumTracks(source: LXCatalogPlatform, albumID: String?,
                            name: String, artistName: String) async throws -> [Track] {
        guard source != .aggregate else { throw LXCatalogError.unsupported }
        let albumName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        // 汽水有原生专辑详情：直接用 ID 读，避免按名字搜索匹配到同名的别家专辑。
        if source == .sd, let albumID, !albumID.isEmpty,
           let tracks = try? await QishuiCatalogService.albumTracks(id: albumID), !tracks.isEmpty {
            return tracks
        }
        guard !albumName.isEmpty else { throw LXCatalogError.invalidResponse }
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

        // A combined album/artist query can be ranked too narrowly by QQ or
        // KuGou. A second album-only request keeps the detail page source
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

    private static func sourceAlbumIdentifier(_ track: Track,
                                               source: LXCatalogPlatform) -> String? {
        switch source {
        case .tx:
            return firstText(track.sourceMetadata["albumMid"], track.sourceMetadata["albumId"])
        case .kg:
            return firstText(track.sourceMetadata["albumId"],
                             track.album.id > 0 ? String(track.album.id) : nil)
        case .wy, .aggregate, .sd:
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

    private static func searchKugouWithTotal(_ keyword: String, page: Int, limit: Int)
        async throws -> (tracks: [Track], total: Int?) {
        // LX Mobile uses this endpoint, but KuGou occasionally routes one
        // request to a shard that answers HTTP 200 with an empty `lists` array.
        // Retrying the identical URL can therefore keep returning no songs.
        // Try the LX-compatible variant first, then harmless query variants
        // and HTTPS before reporting a real failure.
        let variants: [(scheme: String, clientVersion: String, platform: String)] = [
            // This is the request shape used by LX Mobile's active KuGou
            // adapter. Keep it first so iOS follows the maintained client.
            ("https", "", "WebFilter"),
            ("http", "11089", "WebFilter"),
            ("http", "11409", "AndroidFilter"),
            ("https", "11089", "WebFilter"),
        ]

        // 耗尽判定（#98）：任一变体拿到合法信封
        // （error_code=0 且有 data）或明确的越界码
        // （149 Out Page Range），空结果即平台耗尽，
        // 返回空页让上层正常停，不再抛「无法识别」
        // （#97 歌手页下拉到底弹「加载更多失败」即此）。
        var sawValidEnvelope = false
        var sawOutOfRange = false

        for variant in variants {
            // 取消穿透（#97）：已取消不再试下一变体。
            if Task.isCancelled { throw CancellationError() }
            var components = URLComponents(string: "\(variant.scheme)://songsearch.kugou.com/song_search_v2")!
            var queryItems = [
                URLQueryItem(name: "keyword", value: keyword),
                URLQueryItem(name: "page", value: String(page)),
                URLQueryItem(name: "pagesize", value: String(limit)),
                URLQueryItem(name: "userid", value: "0"),
                URLQueryItem(name: "clientver", value: variant.clientVersion),
                URLQueryItem(name: "platform", value: variant.platform),
                URLQueryItem(name: "filter", value: "2"),
                URLQueryItem(name: "iscorrection", value: "1"),
                URLQueryItem(name: "privilege_filter", value: "0"),
                URLQueryItem(name: "area_code", value: "1"),
            ]
            components.queryItems = queryItems

            guard let root = try? await fetchObject(components.url!) as? [String: Any] else { continue }
            if int(root["error_code"]) == 149 { sawOutOfRange = true }
            guard int(root["error_code"]) == 0,
                  let data = root["data"] as? [String: Any] else { continue }
            sawValidEnvelope = true
            let rootItems = dictionaryArray(data, keys: ["lists", "list", "data"])
            let groupedItems = rootItems.flatMap { dictionaryArray($0["Grp"], keys: ["list", "data"]) }
            let items = rootItems + groupedItems
            var output: [Track] = []
            var seen = Set<String>()
            for item in items {
                guard let id = firstInt(item["Audioid"], item["audio_id"], item["audioid"],
                                        item["songid"]), id > 0 else { continue }
                let hash = firstText(item["FileHash"], item["filehash"], item["hash"]) ?? ""
                guard seen.insert("\(id)-\(hash)").inserted else { continue }
                let image = kugouImageURL(item)
                let albumID = firstText(item["AlbumID"], item["album_id"], item["albumid"]) ?? ""
                var metadata = ["songmid": String(id), "hash": hash, "albumId": albumID]
                if let albumAudioID = firstText(item["album_audio_id"], item["albumAudioID"],
                                                item["Audioid"], item["audio_id"]),
                   !albumAudioID.isEmpty {
                    metadata["albumAudioID"] = albumAudioID
                }
                addQualityMetadata(&metadata, from: item, source: .kg)
                if let image { metadata["coverURL"] = image }
                // 酷狗歌曲行带 singerid：随歌曲带走，歌手页关注
                // 直接用它，不再只靠名字搜索解析。
                let singerID = firstText(item["SingerId"], item["singerid"],
                                         item["singer_id"], item["author_id"])
                if let singerID, !singerID.isEmpty, singerID != "0" {
                    metadata["singerId"] = singerID
                }
                var trackArtists = artists(from: firstText(item["Singers"], item["singername"], item["artist"]))
                if let singerID, !singerID.isEmpty, singerID != "0", !trackArtists.isEmpty {
                    // 行内 singerid 对应主唱（首位歌手）。
                    trackArtists[0].providerID = singerID
                    if trackArtists[0].id <= 0, let numeric = Int(singerID) {
                        trackArtists[0] = ArtistRef(id: numeric, name: trackArtists[0].name,
                                                    picUrl: trackArtists[0].picUrl,
                                                    providerID: singerID)
                    }
                }
                output.append(Track(id: id,
                                    name: firstText(item["SongName"], item["songname"], item["filename"]) ?? "",
                                    artists: trackArtists,
                                    album: AlbumRef(id: Int(albumID) ?? 0,
                                                   name: firstText(item["AlbumName"], item["album_name"], item["albumname"]) ?? "",
                                                   picUrl: image),
                                    durationMS: seconds(item["Duration"] ?? item["duration"] ?? item["timelength"]) * 1000,
                                    source: "kg",
                                    sourceMetadata: metadata))
            }
            if !output.isEmpty {
                // 官方总量在 data.total（实测专辑/歌单
                // 搜索同字段）；空分片回 total=0 不采信。
                let total = firstInt(data["total"], data["totalCount"], data["total_count"])
                return (output, (total ?? 0) > 0 ? total : nil)
            }
        }

        // 翻页（page>1）拿到合法信封但本页为空 =
        // 平台已耗尽；越界码同理。首屏全空仍按失败
        // 抛错走重试（空分片抖动），不冒充无结果。
        if sawOutOfRange || (sawValidEnvelope && page > 1) {
            return ([], nil)
        }
        throw LXCatalogError.invalidResponse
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
            var metadata = ["songmid": firstText(item["mid"], item["songmid"], mediaMid) ?? String(id),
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

        // KuGou's legacy catalogue hosts still serve the working API over HTTP,
        // while their HTTPS certificate does not match the requested hostname.
        // Keep this exception scoped to KuGou; do not weaken transport security
        // for other providers.
        if let host = components.host?.lowercased(),
           host == "kugou.com" || host.hasSuffix(".kugou.com") {
            return url
        }

        components.scheme = "https"
        return components.url ?? url
    }

    private static func inflateZlib(_ data: Data) -> Data? {
        guard !data.isEmpty else { return nil }
        var capacity = max(data.count * 8, 64 * 1024)
        while capacity <= 8 * 1024 * 1024 {
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
            defer { buffer.deallocate() }
            let count = data.withUnsafeBytes { source in
                compression_decode_buffer(buffer, capacity, source.bindMemory(to: UInt8.self).baseAddress!,
                                           data.count, nil, COMPRESSION_ZLIB)
            }
            if count > 0 { return Data(bytes: buffer, count: count) }
            capacity *= 2
        }
        return nil
    }

    private static func parseKugouLRC(_ raw: String) -> String {
        let pattern = #/^\[(\d+),(\d+)\](.*)$/#
        return raw.components(separatedBy: .newlines).compactMap { line in
            guard let match = line.firstMatch(of: pattern),
                  let milliseconds = Int(match.output.1) else { return nil }
            let text = String(match.output.3)
                .replacingOccurrences(of: #"<\d+,\d+(?:,\d+)?>"#, with: "",
                                      options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            let minutes = milliseconds / 60_000
            let seconds = Double(milliseconds % 60_000) / 1000
            return String(format: "[%02d:%05.2f] %@", minutes, seconds, text)
        }.joined(separator: "\n")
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

        // VIP marker, only where the provider's own data says so: QQ `pay.pay_month/pay_play`, Kugou
        // `privilege == 10` (even the 128k file needs VIP). Platforms without
        // a usable marker get no badge rather than a guessed one.
        switch source {
        case .tx:
            let pay = item["pay"] as? [String: Any]
            if int(pay?["pay_month"]) == 1 || int(pay?["pay_play"]) == 1 { metadata["vip"] = "1" }
        case .kg:
            if int(item["privilege"]) == 10 { metadata["vip"] = "1" }
        default: break
        }

        switch source {
        case .kg:
            let audio = item["audio_info"] as? [String: Any]
            set("128k", item["FileSize"] ?? item["filesize"] ?? audio?["filesize"])
            set("320k", item["HQFileSize"] ?? item["filesize_320"] ?? audio?["filesize_320"])
            set("flac", item["SQFileSize"] ?? item["filesize_flac"] ?? audio?["filesize_flac"])
            set("flac24bit", item["ResFileSize"] ?? item["filesize_high"] ?? audio?["filesize_high"])
        case .tx:
            let file = item["file"] as? [String: Any]
            set("128k", file?["size_128mp3"] ?? file?["size_128"] ?? item["size_128mp3"])
            set("320k", file?["size_320mp3"] ?? file?["size_320"] ?? item["size_320mp3"])
            set("flac", file?["size_flac"] ?? file?["size_lossless"] ?? item["size_flac"])
            set("flac24bit", file?["size_hires"] ?? file?["size_flac24"] ?? item["size_hires"])
        case .wy, .aggregate, .sd: break
        }
    }

    private static func qualitySize(_ value: Any?) -> String? {
        guard let value = text(value), !value.isEmpty else { return nil }
        guard let rawNumber = firstCapture(#"^\s*([0-9]+(?:\.[0-9]+)?)"#, in: value),
              let number = Double(rawNumber),
              number > 0 else { return nil }
        return value
    }

    private static func kugouImageURL(_ item: [String: Any], size: Int = 500) -> String? {
        let transParam = item["trans_param"] as? [String: Any]
        return normalizedImageURL(
            text(item["Image"]) ?? text(item["image"]) ?? text(item["AlbumImage"])
                ?? text(item["img"]) ?? text(item["imgurl"])
                ?? text(transParam?["union_cover"]),
            size: size
        )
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

    private static func md5(_ string: String) -> String {
        var digest = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
        let data = Data(string.utf8)
        data.withUnsafeBytes { buffer in
            _ = CC_MD5(buffer.baseAddress, CC_LONG(data.count), &digest)
        }
        return digest.map { String(format: "%02x", $0) }.joined()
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
    /// 平台既有诊断分类（网易云推荐 / QQ 音乐 / Kugou / 汽水）。
    static func logSection(_ platform: LXCatalogPlatform, page: String, section: String,
                           endpoint: String, count: Int) {
        let category: String
        switch platform {
        case .wy: category = "网易云推荐"
        case .tx: category = "QQ 音乐"
        case .kg: category = "Kugou"
        case .sd: category = "汽水"
        case .aggregate: category = "推荐"
        }
        Task { @MainActor in
            DiagnosticLogStore.shared.append(
                level: count > 0 ? .info : .warning, category: category,
                message: "\(page)·\(section)",
                detail: "interface=\(endpoint) count=\(count)")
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
        case .kg: category = "Kugou"
        case .sd: category = "汽水"
        case .aggregate: category = "推荐"
        }
        let dataKeys = (root["data"] as? [String: Any])?.keys.sorted().joined(separator: ",")
            ?? (root["data"] is [Any] ? "array" : "-")
        // detail 在隔离域外拼好：Task 只捕获 String，
        // 不把非 Sendable 的 [String: Any] 带进
        // @MainActor 闭包（Swift 6 并发检查）。
        let detail = "interface=\(endpoint) keyword=\(keyword) rootKeys=\(root.keys.sorted().joined(separator: ",")) dataKeys=\(dataKeys)"
        Task { @MainActor in
            DiagnosticLogStore.shared.append(
                level: .warning, category: category,
                message: "搜索·真搜索解析落空",
                detail: detail)
        }
    }

    /// 酷狗歌手头像补全（#98）：歌手搜索行只有名字与
    /// ID，头像走歌手详情接口 imgurl（实测
    /// mobilecdnbj /api/v3/singer/info）。并发拉取、
    /// 上限 24 个，失败留空走占位，不阻塞结果返回
    /// 顺序（按原序回填）。
    private static func kugouSingerAvatars(_ artists: [LXArtistSummary]) async -> [LXArtistSummary] {
        let targets = Array(artists.prefix(24).enumerated())
        guard !targets.isEmpty else { return artists }
        let avatars = await withTaskGroup(of: (Int, String?).self,
                                          returning: [Int: String].self) { group in
            for (index, artist) in targets where artist.avatarURL == nil {
                group.addTask {
                    var components = URLComponents(string: "https://mobilecdnbj.kugou.com/api/v3/singer/info")!
                    components.queryItems = [URLQueryItem(name: "singerid", value: artist.id)]
                    guard let url = components.url,
                          let root = try? await fetchObject(url) as? [String: Any],
                          let data = root["data"] as? [String: Any] else {
                        return (index, nil)
                    }
                    return (index, kugouImageURL(data))
                }
            }
            var collected: [Int: String] = [:]
            for await (index, avatar) in group {
                if let avatar { collected[index] = avatar }
            }
            return collected
        }
        guard !avatars.isEmpty else { return artists }
        var output = artists
        for (index, avatar) in avatars {
            let old = output[index]
            output[index] = LXArtistSummary(id: old.id, name: old.name,
                                            avatarURL: avatar, source: old.source)
        }
        return output
    }

    /// 去搜索高亮标签（酷狗 album/special 响应
    /// highlight=em 会把命中词包 <em>…</em>，实测
    /// singername 带标签直接进 UI 会露出尖括号）。
    private static func stripHighlightTags(_ value: String?) -> String? {
        guard let value else { return nil }
        return value
            .replacingOccurrences(of: "<em>", with: "")
            .replacingOccurrences(of: "</em>", with: "")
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
    /// 推荐歌曲接口（QQ 每日30首、酷狗每日推荐、汽水 song-tab
    /// 推荐流、网易云热歌榜在页面层另拉），官方歌曲接口无结果
    /// 时才退回「官方推荐歌单的歌曲轮流拼装」。
    ///
    /// `generation` 是下拉刷新代次（0=首屏）：刷新时用它推进
    /// 官方分页（广场页码/窗口/场景），连续刷新尽量不重复；
    /// 不再靠本地 shuffled 碰运气。
    /// `preferNewest`（#123 广场口径）：歌单走官方最新排序
    /// 第一页、不按代次轮换分页；默认关，推荐页口径不变。
    static func recommendedContent(platform: LXCatalogPlatform, limit: Int = 30, variety: Bool = false,
                                   generation: Int = 0, preferNewest: Bool = false)
        async -> (playlists: [LXPlaylistSummary], tracks: [Track]) {
        guard platform != .aggregate else { return ([], []) }
        let rotation = variety ? max(generation, 1) : generation

        // 汽水：场景只做「场景电台」卡片，推荐歌曲用官方 song-tab 推荐流。
        // 以前用前三个场景歌单的歌曲拼推荐，结果整页都是一首歌单里的歌（比如总是「洗澡」）。
        if platform == .sd {
            async let scenesTask = qishuiFeedPlaylists(limit: limit, bypassCache: variety)
            let scenes = (try? await scenesTask) ?? []
            // 刷新时按代次轮换官方场景（数字场景 id）+ 会话计数
            // 递增，让服务端出下一批；首屏走默认推荐流。
            var tracks: [Track] = []
            if rotation > 0 {
                let modes = (try? await QishuiCatalogService.feedModes(bypassCache: true)) ?? []
                let sceneModes = modes.filter { Int($0.id) != nil }
                if !sceneModes.isEmpty {
                    let pick = sceneModes[rotation % sceneModes.count]
                    tracks = (try? await QishuiCatalogService.feed(
                        scene: pick.id, limit: limit, sessionCount: rotation + 1)) ?? []
                }
            }
            if tracks.isEmpty {
                tracks = (try? await QishuiCatalogService.feed(
                    preference: variety ? "fresh" : nil, limit: limit,
                    sessionCount: rotation + 1)) ?? []
            }
            logSection(platform, page: "推荐", section: "场景歌单",
                       endpoint: "/luna/pc/feed/mode", count: scenes.count)
            logSection(platform, page: "推荐", section: "推荐歌曲",
                       endpoint: "/luna/pc/feed/song-tab", count: tracks.count)
            return (playlists: scenes, tracks: tracks)
        }

        let page = preferNewest ? 1 : 1 + (rotation % 5)
        let playlists = (try? await recommendedSonglists(platform: platform, limit: limit, page: page,
                                                         preferNewest: preferNewest)) ?? []

        // 官方推荐歌曲优先：QQ 每日30首（需登录）、酷狗每日推荐。
        var officialTracks: [Track] = []
        var officialEndpoint = ""
        switch platform {
        case .tx:
            officialEndpoint = "music.srfDissInfo.aiDissInfo/uniform_get_Dissinfo(dirid=202)"
            if let cookie = await MainActor.run(body: { QQMusicSessionStore.shared.cookie }), !cookie.isEmpty {
                officialTracks = await QQMusicAPI.shared.dailyRecommendTracks(cookie: cookie)
            }
        case .kg:
            officialEndpoint = "/everyday/v1/get_song_recommend"
            let cookie = await MainActor.run { KugouSessionStore.shared.cookie }
            officialTracks = await KugouAPI.shared.everydayRecommendTracks(cookie: cookie)
        default:
            break
        }
        if !officialTracks.isEmpty {
            // 每日推荐本身按天更新、批内稳定：刷新时窗口轮换
            // 展示顺序，内容仍是官方当日推荐。
            let windowed = rotatedWindow(officialTracks, start: rotation * 10, take: limit)
            logSection(platform, page: "推荐", section: "推荐歌曲",
                       endpoint: officialEndpoint, count: windowed.count)
            logSection(platform, page: "推荐", section: "推荐歌单",
                       endpoint: songlistEndpoint(platform), count: playlists.count)
            return (playlists: playlists, tracks: windowed)
        }

        // 兜底派生：官方推荐歌单的歌曲轮流拼装（候选歌单按
        // 代次轮换窗口、歌曲按歌单轮流取，避免第一张歌单刷满）。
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
        logSection(platform, page: "推荐", section: "推荐歌单",
                   endpoint: songlistEndpoint(platform), count: playlists.count)
        return (playlists: playlists, tracks: tracks)
    }

    /// 各平台推荐歌单的官方端点名（日志用）。
    private static func songlistEndpoint(_ platform: LXCatalogPlatform) -> String {
        switch platform {
        case .wy: return "/api/personalized/playlist"
        case .tx: return "playlist.PlayListPlazaServer/get_playlist_by_tag"
        case .kg: return "yueku/v9/special/getSpecial"
        case .sd: return "/luna/pc/feed/mode"
        case .aggregate: return "-"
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
        case "kg", "kugou": return try await nativeKugouLyrics(for: track)
        case "tx", "qq", "qqmusic": return try await nativeQQLyrics(for: track)
        case "wy", "netease", "163": return try await nativeNeteaseLyrics(for: track)
        default: throw LXCatalogError.unsupported
        }
    }

    private static func nativeNeteaseLyrics(for track: Track) async throws -> NativeLyrics {
        let response = try await NeteaseAPI.lyric(id: track.id)
        guard response.lrc?.lyric?.isEmpty == false || response.yrc?.lyric?.isEmpty == false else {
            throw LXCatalogError.invalidResponse
        }
        return NativeLyrics(lyric: response.lrc?.lyric ?? response.yrc?.lyric ?? "",
                            tlyric: response.tlyric?.lyric,
                            rlyric: response.romalrc?.lyric,
                            lxlyric: response.yrc?.lyric)
    }

    private static func nativeKugouLyrics(for track: Track) async throws -> NativeLyrics {
        guard let hash = track.sourceMetadata["hash"], !hash.isEmpty else {
            throw LXCatalogError.invalidResponse
        }
        var searchURL = URLComponents(string: "https://lyrics.kugou.com/search")!
        searchURL.queryItems = [
            URLQueryItem(name: "ver", value: "1"),
            URLQueryItem(name: "man", value: "yes"),
            URLQueryItem(name: "client", value: "pc"),
            URLQueryItem(name: "keyword", value: track.name),
            URLQueryItem(name: "hash", value: hash),
            URLQueryItem(name: "timelength", value: String(Int(track.duration))),
            URLQueryItem(name: "lrctxt", value: "1"),
        ]
        let search = try await fetchObject(searchURL.url!) as? [String: Any]
        guard let candidate = (search?["candidates"] as? [[String: Any]])?.first,
              let id = text(candidate["id"]),
              let accessKey = text(candidate["accesskey"]) else {
            throw LXCatalogError.invalidResponse
        }
        let isKRC = int(candidate["krctype"]) == 1 && int(candidate["contenttype"]) != 1
        var downloadURL = URLComponents(string: "https://lyrics.kugou.com/download")!
        downloadURL.queryItems = [
            URLQueryItem(name: "ver", value: "1"),
            URLQueryItem(name: "client", value: "pc"),
            URLQueryItem(name: "id", value: id),
            URLQueryItem(name: "accesskey", value: accessKey),
            URLQueryItem(name: "fmt", value: isKRC ? "krc" : "lrc"),
            URLQueryItem(name: "charset", value: "utf8"),
        ]
        let result = try await fetchObject(downloadURL.url!) as? [String: Any]
        guard let content = text(result?["content"]),
              let contentData = Data(base64Encoded: content,
                                     options: .ignoreUnknownCharacters) else {
            throw LXCatalogError.invalidResponse
        }
        if !isKRC {
            guard let lyric = String(data: contentData, encoding: .utf8), !lyric.isEmpty else {
                throw LXCatalogError.invalidResponse
            }
            return NativeLyrics(lyric: lyric, tlyric: nil, rlyric: nil, lxlyric: nil)
        }

        guard contentData.count > 4 else { throw LXCatalogError.invalidResponse }
        let key: [UInt8] = [0x40, 0x47, 0x61, 0x77, 0x5e, 0x32, 0x74, 0x47,
                            0x51, 0x36, 0x31, 0x2d, 0xce, 0xd2, 0x6e, 0x69]
        var encrypted = Array(contentData.dropFirst(4))
        for index in encrypted.indices { encrypted[index] ^= key[index % key.count] }
        guard let inflated = inflateZlib(Data(encrypted)),
              let raw = String(data: inflated, encoding: .utf8) else {
            throw LXCatalogError.invalidResponse
        }
        let lyric = parseKugouLRC(raw)
        guard !lyric.isEmpty else { throw LXCatalogError.invalidResponse }
        // Keep the decrypted KRC plaintext in `lxlyric`: the lyric adapter
        // converts its `<offset,duration,0>` word tags to YRC, so Kugou
        // word timing survives instead of being stripped to line level.
        // `lyric` stays the derived LRC as the alignment reference.
        return NativeLyrics(lyric: lyric, tlyric: nil, rlyric: nil, lxlyric: raw)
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
    /// 酷狗走 getSpecial 的 p 分页、网易云取 100 张大池子按页
    /// 窗口轮换；汽水场景列表本身稳定，页码不适用。
    /// `preferNewest`（#123 广场口径）：走各平台官方最新排序
    /// （酷狗 t=7、QQ order=2）且只取第一页，新的在上；默认
    /// 关，保持推荐页既有最热轮换口径不变。
    static func recommendedSonglists(platform: LXCatalogPlatform, limit: Int = 30, page: Int = 1,
                                     preferNewest: Bool = false)
        async throws -> [LXPlaylistSummary] {
        guard platform != .aggregate else { throw LXCatalogError.unsupported }
        let safePage = max(1, page)

        switch platform {
        case .kg:
            return (try? await kugouSonglists(sortID: preferNewest ? "7" : "6",
                                              page: safePage, limit: limit)) ?? []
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
                                  source: .wy)
            }
            return safePage > 1
                ? rotatedWindow(mapped, start: (safePage - 1) * 12, take: limit)
                : mapped
        case .sd:
            return (try? await qishuiFeedPlaylists(limit: limit)) ?? []
        case .aggregate:
            throw LXCatalogError.unsupported
        }
    }

    /// Loads the two real sorting feeds exposed by LX Mobile. Searching for
    /// the words “热门” or “最新” is not equivalent to sorting a provider's
    /// songlists and is the reason the old Discover page returned malformed or
    /// unrelated results on non-NetEase platforms.
    /// `preferNewest`（#123 广场口径）：不论分类名，走官方
    /// 最新排序（酷狗 t=7、QQ order=2）第一页；默认关，
    /// 分类名「最新」仍按原口径走最新排序。
    static func sortedSonglists(platform: LXCatalogPlatform, category: String,
                                page: Int = 1, limit: Int = 30,
                                preferNewest: Bool = false) async throws -> [LXPlaylistSummary] {
        guard platform != .aggregate else { throw LXCatalogError.unsupported }
        let newest = preferNewest || category == "最新"
        let effectivePage = page
        switch platform {
        case .kg:
            let sortID = newest ? "7" : "6"
            let result = try await kugouSonglists(sortID: sortID, page: effectivePage, limit: limit)
            return result.isEmpty
                ? try await searchSonglists(category, platform: platform, page: effectivePage, limit: limit)
                : result
        case .tx:
            let order = newest ? 2 : 5
            let result = try await recommendedQQSonglists(limit: limit, order: order, page: effectivePage)
            return result.isEmpty
                ? try await searchSonglists(category, platform: platform, page: effectivePage, limit: limit)
                : result
        case .wy:
            return try await searchSonglists(category, platform: platform, page: effectivePage, limit: limit)
        case .sd:
            // 汽水没有歌单广场：最热 / 最新也用官方搜索的真实歌单，而不是场景。
            return try await searchQishuiSonglists(category, page: effectivePage, limit: limit)
        case .aggregate:
            throw LXCatalogError.unsupported
        }
    }

    /// 汽水没有公开的歌单广场，推荐页用场景电台，点进去就是这个场景的歌曲。
    private static func qishuiFeedPlaylists(limit: Int, bypassCache: Bool = false) async throws -> [LXPlaylistSummary] {
        let modes = try await QishuiCatalogService.feedModes(bypassCache: bypassCache)
        return modes.prefix(max(1, limit)).map {
            LXPlaylistSummary(id: "feed:\($0.id)", name: $0.name, coverURL: $0.coverURL,
                              playCount: 0, trackCount: 0, description: $0.group,
                              author: "汽水音乐", source: .sd)
        }
    }

    // 酷狗旧推荐端点对许多客户端回 error 200101，歌单广场
    // getSpecial（t=6 最热）是 LX 同款稳定官方来源，推荐歌单
    // 与最新歌单（t=7）都走它，靠 p 分页轮换刷新内容。
    private static func kugouSonglists(sortID: String, page: Int,
                                       limit: Int, categoryID: String = "") async throws -> [LXPlaylistSummary] {
        var components = URLComponents(string: "http://www2.kugou.kugou.com/yueku/v9/special/getSpecial")!
        components.queryItems = [
            URLQueryItem(name: "is_ajax", value: "1"),
            URLQueryItem(name: "cdn", value: "cdn"),
            URLQueryItem(name: "t", value: sortID),
            URLQueryItem(name: "c", value: categoryID),
            URLQueryItem(name: "p", value: String(page)),
        ]
        let root = try await fetchObject(components.url!) as? [String: Any]
        let items = dictionaryArray(root, keys: ["special_db", "list", "data"])
        return items.prefix(limit).compactMap { item in
            guard let id = int(item["specialid"] ?? item["special_id"]) else { return nil }
            return LXPlaylistSummary(id: "id_\(id)",
                                     name: firstText(item["specialname"], item["special_name"], item["name"], item["title"]) ?? "",
                                     coverURL: normalizedImageURL(firstText(item["img"], item["imgurl"], item["cover"])),
                                     playCount: int(item["total_play_count"]) ?? int(item["play_count"]) ?? int(item["playcount"]) ?? 0,
                                     trackCount: int(item["songcount"]) ?? int(item["song_count"]) ?? 0,
                                     description: firstText(item["intro"], item["description"]),
                                     author: firstText(item["nickname"], item["creator"]), source: .kg)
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
                                     description: firstText(item["desc"], item["description"]), author: creator, source: .tx)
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
    /// 广场（酷狗 getSpecial 的 c 分类 id 需另行维护标签树），
    /// 直接走官方歌单搜索。
    /// `preferNewest`（#123 广场口径）：QQ 广场走官方最新
    /// 排序 order=2 第一页；酷狗分类走官方搜索、无最新排序
    /// 参数，保持搜索第一页（刷新真重拉）。默认关。
    static func tagSonglists(platform: LXCatalogPlatform, category: String,
                             page: Int = 1, limit: Int = 30,
                             preferNewest: Bool = false) async throws -> [LXPlaylistSummary] {
        let effectivePage = page
        if platform == .kg {
            // 酷狗走官方乐库广场分类（getSpecial 的 c 分类
            // id，2026-12-16 从乐库页面核实：国语 84、英语
            // 20、流行 9、摇滚 27、民谣 83、电子 33、轻音乐
            // 34、影视 79、ACG 77），t=7 最新/t=6 最热；
            // 广场无结果才退回官方歌单搜索（#125）。
            let kugouIDs = ["华语": "84", "欧美": "20", "流行": "9", "摇滚": "27",
                            "民谣": "83", "电子": "33", "轻音乐": "34",
                            "影视原声": "79", "ACG": "77"]
            if let categoryID = kugouIDs[category] {
                let plaza = (try? await kugouSonglists(
                    sortID: preferNewest ? "7" : "6", page: effectivePage,
                    limit: limit, categoryID: categoryID)) ?? []
                if !plaza.isEmpty {
                    logSection(.kg, page: "发现", section: "分类歌单·\(category)",
                               endpoint: "yueku/v9/special/getSpecial(t=\(preferNewest ? 7 : 6),c=\(categoryID),p=\(effectivePage))",
                               count: plaza.count)
                    return plaza
                }
            }
            return try await searchSonglists(category, platform: platform, page: effectivePage, limit: limit)
        }
        guard platform == .tx else {
            return try await searchSonglists(category, platform: platform, page: effectivePage, limit: limit)
        }
        let plazaOrder = preferNewest ? 2 : 5
        if category == "全部" || category == "热门" {
            let plaza = try await recommendedQQSonglists(limit: limit, order: plazaOrder, page: effectivePage, tagID: 10000000)
            if !plaza.isEmpty { return plaza }
            return try await searchSonglists(category, platform: platform, page: effectivePage, limit: limit)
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
                return plaza
            }
        }
        let searched = try await searchSonglists(category, platform: platform, page: effectivePage, limit: limit)
        logSection(.tx, page: "发现", section: "分类歌单·\(category)",
                   endpoint: "music.search.SearchCgiService/DoSearchForQQMusicDesktop(search_type=3)",
                   count: searched.count)
        return searched
    }

    /// LX Search has two catalogue types: music and songlists. Songlists are
    /// intentionally not delegated to NetEase except for the WY adapter.
    static func searchSonglists(_ keyword: String, platform: LXCatalogPlatform,
                                page: Int = 1, limit: Int = 30) async throws -> [LXPlaylistSummary] {
        try await searchSonglistsWithTotal(keyword, platform: platform, page: page, limit: limit).playlists
    }

    /// 歌单搜索 + 官方总量（build127）：网易云
    /// playlistCount、酷狗 data.total、QQ meta.sum/
    /// soso totalnum、汽水 total_count 系；取不到 nil。
    static func searchSonglistsWithTotal(_ keyword: String, platform: LXCatalogPlatform,
                                         page: Int = 1, limit: Int = 30)
        async throws -> (playlists: [LXPlaylistSummary], total: Int?) {
        if platform == .aggregate {
            let aggregateStartedAt = ContinuousClock.now
            let results = await withTaskGroup(of: AggregateSonglistOutcome.self,
                                              returning: (lists: [[LXPlaylistSummary]], failures: Int, rateLimited: Bool).self) { group in
                for item in LXCatalogPlatform.catalogueCases where item != .aggregate {
                    group.addTask {
                        do {
                            return .success(try await searchSonglists(keyword, platform: item, page: page, limit: limit))
                        } catch {
                            return .failure(rateLimited: NeteaseAPI.isRateLimited(error))
                        }
                    }
                }
                var all: [[LXPlaylistSummary]] = []
                var failures = 0
                var rateLimited = false
                for await outcome in group {
                    switch outcome {
                    case .success(let lists):
                        all.append(lists)
                    case .failure(let limited):
                        failures += 1
                        rateLimited = rateLimited || limited
                    }
                }
                return (all, failures, rateLimited)
            }
            var seen = Set<String>()
            let merged = results.lists.flatMap { $0 }.filter {
                let author = $0.author?.lowercased() ?? ""
                return seen.insert("\($0.name.lowercased())|\(author)").inserted
            }
            SearchRequestLog.log(
                platform: "aggregate", keyword: keyword, type: "playlists",
                elapsedMS: SearchRequestLog.milliseconds(aggregateStartedAt.duration(to: ContinuousClock.now)),
                outcome: merged.isEmpty && results.failures > 0
                    ? (results.rateLimited ? "405" : "unavailable") : "200",
                cacheState: "miss", gateWaitMS: 0, attempt: 0)
            // Same rule as aggregate song search: an all-failed empty
            // result is an error, and a NetEase 405 among the failures
            // stays recognizable for the UI's backoff.
            if merged.isEmpty, results.failures > 0 {
                throw results.rateLimited ? LXCatalogError.rateLimited : LXCatalogError.unavailable
            }
            return (merged, nil)
        }

        let startedAt = ContinuousClock.now
        do {
            let result: (playlists: [LXPlaylistSummary], total: Int?)
            switch platform {
            case .kg: result = try await searchKugouSonglistsWithTotal(keyword, page: page, limit: limit)
            case .tx: result = try await searchQQSonglistsWithTotal(keyword, page: page, limit: limit)
            case .wy:
                let searchResult = try await NeteaseAPI.search(
                    keyword, type: .playlists, limit: limit, offset: max(0, page - 1) * limit)
                result = ((searchResult.playlists ?? []).map {
                    LXPlaylistSummary(id: String($0.id), name: $0.name, coverURL: $0.coverURL,
                                      playCount: $0.playCount, trackCount: $0.trackCount,
                                      description: $0.copywriter, author: $0.creator?.nickname, source: .wy)
                }, (searchResult.playlistCount ?? 0) > 0 ? searchResult.playlistCount : nil)
            case .sd:
                let pageResult = try await searchQishuiPlaylistsPage(
                    keyword, cursor: String(max(0, (page - 1) * limit)), limit: limit)
                if pageResult.playlists.isEmpty {
                    result = (try await searchQishuiSonglists(keyword, page: page, limit: limit), nil)
                } else {
                    result = (pageResult.playlists, pageResult.total)
                }
            case .aggregate: throw LXCatalogError.unsupported
            }
            logSearchAttempt(platform: platform, keyword: keyword, type: "playlists",
                             startedAt: startedAt, outcome: "200", attempt: 0)
            return result
        } catch {
            logSearchAttempt(platform: platform, keyword: keyword, type: "playlists",
                             startedAt: startedAt,
                             outcome: SearchRequestLog.outcomeCode(for: error), attempt: 0)
            throw error
        }
    }

    private enum AggregateSonglistOutcome: Sendable {
        case success([LXPlaylistSummary])
        case failure(rateLimited: Bool)
    }

    /// 汽水单曲 cursor 分页（#97）：搜索页分页走服务端
    /// 不透明游标续页，不再用 offset 冒充 cursor。
    static func searchQishuiSongsPage(_ keyword: String, cursor: String, limit: Int = 50) async throws
        -> (tracks: [Track], nextCursor: String, hasMore: Bool, total: Int?) {
        try await QishuiCatalogService.searchPage(keyword, cursor: cursor, limit: limit)
    }

    /// 汽水歌单 cursor 分页：只返回真歌单（占位兜底仍
    /// 在 searchQishuiSonglists 首屏路径，不参与续页）。
    static func searchQishuiPlaylistsPage(_ keyword: String, cursor: String, limit: Int = 50) async throws
        -> (playlists: [LXPlaylistSummary], nextCursor: String, hasMore: Bool, total: Int?) {
        let page = try await QishuiCatalogService.searchPlaylistsPage(keyword, cursor: cursor, limit: limit)
        let mapped = page.playlists.map {
            LXPlaylistSummary(id: $0.id, name: $0.name, coverURL: $0.coverURL,
                              playCount: 0, trackCount: $0.trackCount,
                              description: $0.description, author: $0.author, source: .sd)
        }
        return (mapped, page.nextCursor, page.hasMore, page.total)
    }

    private static func searchQishuiSonglists(_ keyword: String, page: Int, limit: Int) async throws -> [LXPlaylistSummary] {
        let offset = max(0, page - 1) * limit
        // 汽水搜索里有一个真实的 playlist 组，先按歌单返回；没有歌单时才退回「搜索歌单」占位。
        if let playlists = try? await QishuiCatalogService.searchPlaylists(keyword, limit: limit, offset: offset),
           !playlists.isEmpty {
            return playlists.map {
                LXPlaylistSummary(id: $0.id, name: $0.name, coverURL: $0.coverURL,
                                  playCount: 0, trackCount: $0.trackCount,
                                  description: $0.description, author: $0.author, source: .sd)
            }
        }
        // A keyword can be a valid song category even when Qishui's playlist
        // index has no match. Keep those songs visible instead of turning the
        // whole category into an empty "no playlists" error.
        let tracks = (try? await QishuiCatalogService.search(
            keyword, limit: max(limit, 12), offset: offset)) ?? []
        if !tracks.isEmpty {
            return [
                LXPlaylistSummary(id: "search:\(keyword)", name: keyword, coverURL: tracks.first?.album.picUrl,
                                  playCount: 0, trackCount: tracks.count, description: "汽水歌曲搜索",
                                  author: nil, source: .sd),
            ]
        }
        // Genre chips such as 华语/民谣 may not be indexed as playlists. The
        // official chart shelves provide a useful, always playable fallback.
        let charts = (try? await QishuiCatalogService.charts()) ?? []
        let categoryIndex = ["最热": 0, "最新": 1, "华语": 0, "流行": 0,
                             "摇滚": 2, "民谣": 0, "电子": 2, "轻音乐": 0,
                             "说唱": 0, "古典": 2, "影视原声": 0,
                             "ACG": 0, "古风": 0, "怀旧": 0, "治愈": 0][keyword] ?? 0
        if let chart = charts.indices.contains(categoryIndex) ? charts[categoryIndex] : charts.first {
            return [
                LXPlaylistSummary(id: "top:\(chart.id)", name: chart.name, coverURL: chart.coverURL,
                                  playCount: 0, trackCount: 0, description: "汽水官方榜单",
                                  author: "汽水音乐", source: .sd),
            ]
        }
        return []
    }

    private static func searchKugouSonglistsWithTotal(_ keyword: String, page: Int, limit: Int)
        async throws -> (playlists: [LXPlaylistSummary], total: Int?) {
        var components = URLComponents(string: "http://msearchretry.kugou.com/api/v3/search/special")!
        components.queryItems = [
            URLQueryItem(name: "keyword", value: keyword),
            URLQueryItem(name: "page", value: String(page)),
            URLQueryItem(name: "pagesize", value: String(limit)),
            URLQueryItem(name: "showtype", value: "10"),
            URLQueryItem(name: "filter", value: "0"),
            URLQueryItem(name: "version", value: "7910"),
            URLQueryItem(name: "sver", value: "2"),
        ]
        let root = try await fetchObject(components.url!) as? [String: Any]
        let items = dictionaryArray(root, keys: ["info", "special_list", "list", "data"])
        let playlists = items.compactMap { item in
            guard let id = int(item["specialid"]) else { return nil }
            return LXPlaylistSummary(id: "id_\(id)",
                                     name: firstText(item["specialname"], item["name"], item["title"]) ?? "",
                                     coverURL: normalizedImageURL(firstText(item["imgurl"], item["img"], item["cover"])),
                                     playCount: int(item["playcount"]) ?? int(item["playCount"]) ?? 0,
                                     trackCount: int(item["songcount"]) ?? int(item["songCount"]) ?? 0,
                                     description: firstText(item["intro"], item["desc"], item["description"]),
                                     author: firstText(item["nickname"], item["creator"]), source: .kg)
        }
        // 官方总量在 data.total（实测「林俊杰」480）。
        let data = root?["data"] as? [String: Any]
        let total = firstInt(data?["total"], root?["total"], data?["totalCount"])
        return (playlists, (total ?? 0) > 0 ? total : nil)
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
        let playlists = items.compactMap { item in
            guard let id = text(item["dissid"]), !id.isEmpty else { return nil }
            let creator = (item["creator"] as? [String: Any])?["name"]
            return LXPlaylistSummary(id: id,
                                     name: firstText(item["dissname"], item["name"]) ?? "",
                                     coverURL: normalizedImageURL(firstText(item["imgurl"], item["logo"])),
                                     playCount: int(item["listennum"]) ?? 0,
                                     trackCount: int(item["song_count"]) ?? 0,
                                     description: firstText(item["introduction"], item["desc"]),
                                     author: firstText(creator, item["nickname"]), source: .tx)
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
        let playlists = items.compactMap { item in
            guard let id = text(item["dissid"]) else { return nil }
            return LXPlaylistSummary(id: id,
                                      name: firstText(item["dissname"], item["name"], item["title"]) ?? "",
                                      coverURL: normalizedImageURL(firstText(item["imgurl"], item["logo"], item["cover_url"])),
                                     playCount: int(item["listennum"]) ?? 0,
                                     trackCount: int(item["song_count"]) ?? 0,
                                     description: firstText(item["introduction"], item["desc"], item["description"]),
                                     author: firstText(item["creator"], item["nickname"]), source: .tx)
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

        // Song level first: it is the cover published for this exact
        // song. The detail payload carries the track under
        // `track_info` (verified against the live endpoint 2026-12-13:
        // `data.track_info.vs[25]` is the portrait VID, `vs[10]` the
        // square one, and `track_info.album.mid` the album MID); the
        // older `songList` shape is kept as a fallback. A success
        // response without either shape is schema drift, not "no
        // cover", so it throws instead of returning empty VIDs.
        let songData = try await qqMusicuData(
            module: "music.pf_song_detail_svr", method: "get_song_detail_yqq",
            param: ["song_mid": songMid, "songMid": songMid], stage: "歌曲详情")
        let trackInfo = (songData?["track_info"] as? [String: Any])
            ?? (songData?["songList"] as? [[String: Any]])?.first
        guard let trackInfo else {
            throw QQDynamicCoverLookupError(stage: "歌曲详情", code: nil)
        }
        // A missing or non-array `vs` is the same class of schema
        // drift as a missing track_info: inconclusive, never proof
        // of "no dynamic cover".
        guard trackInfo["vs"] is [Any] else {
            throw QQDynamicCoverLookupError(stage: "歌曲详情", code: nil,
                                            detail: "vs 字段缺失或形态不识别")
        }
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

        if includeAlbum, portrait == nil || square == nil {
            if resolvedAlbumMid == nil, songID > 0 {
                // The reverse lookup answers req code 103901 under the
                // anonymous profile (verified live 2026-12-13); treat
                // its failure as "album unknown", never as a lookup
                // failure that discards song-level results.
                resolvedAlbumMid = try? await qqAlbumMid(songID: songID)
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
                throw QQDynamicCoverLookupError(stage: "专辑定位", code: nil)
            }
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
                                  albumMidSource: albumMidSource)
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

    /// Reverse-looks-up a QQ album MID from the numeric song id, for
    /// tracks whose catalogue row carried no `albumMid`.
    private static func qqAlbumMid(songID: Int) async throws -> String? {
        let data = try await qqMusicuData(
            module: "music.trackInfo.UniformRuleCtrl", method: "CgiGetTrackInfo",
            param: ["ids": [songID]], stage: "专辑定位")
        let tracks = (data?["tracks"] as? [[String: Any]]) ?? []
        guard let track = tracks.first else { return nil }
        let album = track["album"] as? [String: Any]
        return firstText(album?["mid"], album?["album_mid"], track["albummid"])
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

        switch platform {
        case .kg:
            let url = URL(string: "http://gateway.kugou.com/api/v3/search/hot_tab?signature=ee44edb9d7155821412d220bcaf509dd&appid=1005&clientver=10026&plat=0")!
            let root = try await fetchObject(url, headers: ["x-router": "msearch.kugou.com", "kg-rc": "1"]) as? [String: Any]
            let groups = ((root?["data"] as? [String: Any])?["list"] as? [[String: Any]]) ?? []
            return groups.flatMap { ($0["keywords"] as? [[String: Any]]) ?? [] }.compactMap { text($0["keyword"]) }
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
        case .sd:
            return []
        case .aggregate: throw LXCatalogError.unsupported
        }
    }

    // MARK: - Songlist details

    static func playlistDetail(source: LXCatalogPlatform, id: String) async throws -> LXPlaylistDetail {
        if id.hasPrefix("top:") { return try await toplistDetail(source: source, id: String(id.dropFirst(4))) }
        if source == .sd, id.hasPrefix("feed:") {
            let scene = String(id.dropFirst(5))
            let modes = (try? await QishuiCatalogService.feedModes()) ?? []
            let mode = modes.first { $0.id == scene }
            // 场景歌曲接口偶尔会返回空，逐级兜底：无场景 → 通用推荐 → 用场景名搜索。
            var tracks = (try? await QishuiCatalogService.feed(scene: scene, limit: 30)) ?? []
            if tracks.isEmpty {
                tracks = (try? await QishuiCatalogService.feed(limit: 30)) ?? []
            }
            if tracks.isEmpty, let mode {
                tracks = (try? await QishuiCatalogService.search(mode.name, limit: 30)) ?? []
            }
            guard !tracks.isEmpty else { throw LXCatalogError.invalidResponse }
            return LXPlaylistDetail(id: id, name: mode?.name ?? "汽水场景", coverURL: mode?.coverURL ?? tracks.first?.album.picUrl,
                                    description: nil, author: "汽水音乐", playCount: 0,
                                    tracks: tracks, source: .sd)
        }
        if source == .sd, id.hasPrefix("search:") {
            let keyword = String(id.dropFirst(7))
            let tracks = try await QishuiCatalogService.search(keyword, limit: 30)
            guard !tracks.isEmpty else { throw LXCatalogError.invalidResponse }
            return LXPlaylistDetail(id: id, name: keyword, coverURL: tracks.first?.album.picUrl,
                                    description: "汽水搜索", author: "汽水音乐", playCount: 0,
                                    tracks: tracks, source: .sd)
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
            let cleanID = id.replacingOccurrences(of: "id_", with: "")
            // This is the endpoint used by LX Mobile's Kugou adapter. The
            // newer page exposes `global.data`; the legacy page exposes
            // `var data`, so accept both during Kugou's gradual migration.
            let primaryURL = URL(string: "http://www2.kugou.kugou.com/yueku/v9/special/single/\(cleanID)-5-9999.html")!
            let legacyURL = URL(string: "https://www.kugou.com/yy/special/single/\(cleanID).html")!
            let primaryHTML = try? await fetchText(primaryURL)
            let html: String
            if let primaryHTML,
               firstCapture(#"(?:global\.data|var\s+data)\s*=\s*(\[[\s\S]*?\])(?:\s*;|\s*,\s*specialData)"#, in: primaryHTML) != nil {
                html = primaryHTML
            } else {
                html = try await fetchText(legacyURL)
            }
            guard let json = firstCapture(#"(?:global\.data|var\s+data)\s*=\s*(\[[\s\S]*?\])(?:\s*;|\s*,\s*specialData)"#, in: html),
                  let data = json.data(using: .utf8),
                  let rawTracks = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                throw LXCatalogError.invalidResponse
            }
            guard !rawTracks.isEmpty else { throw LXCatalogError.invalidResponse }
            let tracks = rawTracks.compactMap { track(from: $0, source: .kg) }
            guard !tracks.isEmpty else { throw LXCatalogError.invalidResponse }
            let name = firstCapture(#"<title>\s*(.*?)\s*(?:_精选集|</title>)"#, in: html)
                ?? "酷狗歌单"
            let cover = kugouImageURL(rawTracks[0])
            return LXPlaylistDetail(id: id, name: name, coverURL: cover, description: nil,
                                    author: nil, playCount: 0,
                                    tracks: tracks, source: .kg)
        case .sd:
            let page = try await QishuiCatalogService.playlistDetail(id: id, ownerId: "",
                                                                     limit: 1000, offset: 0)
            guard !page.tracks.isEmpty else { throw LXCatalogError.invalidResponse }
            return LXPlaylistDetail(id: id, name: page.name, coverURL: page.coverURL,
                                    description: page.description, author: page.author,
                                    playCount: 0, tracks: page.tracks, source: .sd)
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
        let nestedAudio = item["audio_info"] as? [String: Any]
        let nestedAlbumInfo = item["album_info"] as? [String: Any]
        let rawID: String?
        let name: String
        let artistText: String?
        let albumID: Int
        let albumName: String
        let durationValue: Any?
        let albumImageURL: String?
        var metadata: [String: String] = [:]
        // 带平台原生歌手 ID 的歌手引用（QQ mid / 酷狗 singerid）；
        // 为空时退回按名字拆分的老路。
        var resolvedArtists: [ArtistRef] = []

        switch source {
        case .kg:
            let hash = firstText(item["hash"], item["FileHash"], nestedAudio?["hash"]) ?? ""
            rawID = firstText(item["audio_id"], item["Audioid"], item["songid"],
                              nestedAudio?["audio_id"], nestedAudio?["songid"], hash)
            name = firstText(item["songname"], item["SongName"], nestedAudio?["songname"],
                             item["filename"]) ?? ""
            artistText = firstText(item["singername"], item["Singers"], item["author_name"],
                                   nestedAudio?["singername"], nestedAudio?["author_name"])
            albumID = int(item["album_id"]) ?? int(item["AlbumID"])
                ?? int(nestedAlbumInfo?["album_id"]) ?? 0
            albumName = firstText(item["album_name"], item["AlbumName"],
                                  nestedAlbumInfo?["album_name"]) ?? ""
            durationValue = item["timelength"] ?? item["timelength_320"] ?? item["duration"]
                ?? item["Duration"] ?? nestedAudio?["timelength"] ?? nestedAudio?["duration"]
            albumImageURL = kugouImageURL(item)
            if !hash.isEmpty { metadata["hash"] = hash }
            if let rawID { metadata["songmid"] = rawID }
            metadata["albumId"] = String(albumID)
            // KuGou's authenticated tracker accepts the provider's audio id
            // when it is available.  Older search responses only exposed
            // `audio_id`, while newer playlist responses may call it
            // `album_audio_id`; keep both so account playback does not have to
            // guess from the unified numeric Track.id.
            if let albumAudioID = firstText(
                item["album_audio_id"], item["albumAudioID"], item["audio_id"],
                nestedAudio?["album_audio_id"], nestedAudio?["audio_id"]
            ), !albumAudioID.isEmpty {
                metadata["albumAudioID"] = albumAudioID
            }
            if let hash320 = firstText(item["hash_320"], nestedAudio?["hash_320"]), !hash320.isEmpty {
                metadata["hash320"] = hash320
            }
            if let hashFlac = firstText(item["hash_flac"], nestedAudio?["hash_flac"]), !hashFlac.isEmpty {
                metadata["hashflac"] = hashFlac
            }
            addQualityMetadata(&metadata, from: item, source: source)
            if let albumImageURL { metadata["coverURL"] = albumImageURL }
            let kugouSingerID = firstText(item["singerid"], item["SingerId"],
                                          item["singer_id"], item["author_id"],
                                          nestedAudio?["singerid"], nestedAudio?["author_id"])
            if let kugouSingerID, !kugouSingerID.isEmpty, kugouSingerID != "0" {
                metadata["singerId"] = kugouSingerID
                var parsed = artists(from: artistText)
                if !parsed.isEmpty {
                    parsed[0].providerID = kugouSingerID
                    if parsed[0].id <= 0, let numeric = Int(kugouSingerID) {
                        parsed[0] = ArtistRef(id: numeric, name: parsed[0].name,
                                              picUrl: parsed[0].picUrl,
                                              providerID: kugouSingerID)
                    }
                }
                resolvedArtists = parsed
            }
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
        case .aggregate, .wy, .sd:
            return nil
        }

        guard let rawID, !rawID.isEmpty else { return nil }
        // `hashValue` is randomized by Swift for every process. It cannot be
        // used as a queue identity: a persisted Kugou item would change IDs
        // after relaunch and could be resolved as another song. Keep numeric
        // provider ids, otherwise derive a stable positive FNV-1a value.
        let numericID = Int(rawID) ?? stableNumericID(rawID)
        guard numericID > 0 else { return nil }
        return Track(id: numericID, name: name,
                     artists: resolvedArtists.isEmpty ? artists(from: artistText) : resolvedArtists,
                     album: AlbumRef(id: albumID, name: albumName, picUrl: albumImageURL),
                     durationMS: durationSeconds(durationValue, source: source) * 1000,
                     source: source.sourceID, sourceMetadata: metadata)
    }

    private static func durationSeconds(_ value: Any?, source: LXCatalogPlatform) -> Int {
        if source == .kg, let value = int(value), value > 10_000 {
            return value / 1000
        }
        return seconds(value)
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
    /// Each platform's own chart list (QQ 巅峰榜, 酷狗排行榜, 网易云榜单). Ids are prefixed with `top:` so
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
        case .kg: return "mobilecdnbj.kugou.com/api/v3/rank/list"
        case .sd: return "/luna/pc/discover"
        case .aggregate: return "-"
        }
    }

    private static func fetchOfficialToplists(platform: LXCatalogPlatform, fresh: Bool) async -> [LXPlaylistSummary] {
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
                                         description: text(item["updateTips"]), author: nil, source: .tx)
            }
        case .kg:
            guard let root = try? await fetchObject(URL(string: "http://mobilecdnbj.kugou.com/api/v3/rank/list?version=9108&plat=0&showtype=2&parentid=0&apiver=6&area_code=1&withsong=1")!) as? [String: Any],
                  let info = (root["data"] as? [String: Any])?["info"] as? [[String: Any]] else { return [] }
            return info.compactMap { item in
                guard let id = firstText(item["rankid"]), let name = text(item["rankname"]), !name.isEmpty else { return nil }
                return LXPlaylistSummary(id: "top:\(id)", name: name,
                                         coverURL: normalizedImageURL(firstText(item["imgurl"], item["img_cover"], item["banner7url"])),
                                         playCount: int(item["play_times"]) ?? 0, trackCount: 0,
                                         description: text(item["update_frequency"]), author: nil, source: .kg)
            }
        case .sd:
            let charts = await QishuiCatalogService.charts(bypassCache: fresh)
            return charts.map {
                LXPlaylistSummary(id: "top:\($0.id)", name: $0.name, coverURL: $0.coverURL,
                                  playCount: 0, trackCount: 0, description: nil,
                                  author: nil, source: .sd)
            }
        case .aggregate:
            return []
        }
    }

    /// Songs of one official chart (`id` without the `top:` prefix).
    static func toplistDetail(source: LXCatalogPlatform, id: String) async throws -> LXPlaylistDetail {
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
        case .kg:
            let url = URL(string: "http://mobilecdnbj.kugou.com/api/v3/rank/song?version=9108&ranktype=1&plat=0&pagesize=100&rankid=\(id)&page=1")!
            let root = try await fetchObject(url) as? [String: Any]
            let rows = (root?["data"] as? [String: Any])?["info"] as? [[String: Any]] ?? []
            let tracks: [Track] = rows.compactMap { row in
                var item = row
                // Chart rows carry "歌手 - 歌名" in `filename` and the other quality hashes under different keys.
                let parts = (text(row["filename"]) ?? "").components(separatedBy: " - ")
                if parts.count >= 2 {
                    item["singername"] = parts[0]
                    item["songname"] = parts.dropFirst().joined(separator: " - ")
                }
                if let hash = text(row["320hash"]), !hash.isEmpty { item["hash_320"] = hash }
                if let hash = text(row["sqhash"]), !hash.isEmpty { item["hash_flac"] = hash }
                if let cover = text(row["album_sizable_cover"]) { item["img"] = cover }
                return track(from: item, source: .kg)
            }
            guard !tracks.isEmpty else { throw LXCatalogError.invalidResponse }
            let listObject = (try? await fetchObject(URL(string: "http://mobilecdnbj.kugou.com/api/v3/rank/list?version=9108&plat=0&showtype=2&parentid=0&apiver=6&area_code=1&withsong=0")!)) as? [String: Any]
            let meta = ((listObject?["data"] as? [String: Any])?["info"] as? [[String: Any]])?.first { text($0["rankid"]) == id }
            return LXPlaylistDetail(id: "top:\(id)", name: text(meta?["rankname"]) ?? "酷狗排行榜",
                                    coverURL: normalizedImageURL(firstText(meta?["imgurl"], meta?["img_cover"])),
                                    description: text(meta?["intro"]), author: nil, playCount: int(meta?["play_times"]) ?? 0,
                                    tracks: tracks, source: .kg)
        case .sd:
            let chart = try await QishuiCatalogService.chartTracks(id: id, limit: 100)
            return LXPlaylistDetail(id: "top:\(id)", name: chart.name ?? "汽水榜单",
                                    coverURL: nil, description: nil, author: nil, playCount: 0,
                                    tracks: chart.tracks, source: .sd)
        case .wy, .aggregate:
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
    /// 专辑真搜索共用）。songCount 为平台返回的曲目数，
    /// 取不到为 nil（分区归类时按专辑处理，不编数）。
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
    /// (QQ singermid / Kugou singerid / NetEase numeric id / Qishui
    /// artist id). Routes, in order: the platform's official singer
    /// search, then the platform's official song search (song rows
    /// carry the singer id). A candidate is accepted only on a
    /// normalized exact-name match, or a unique partial match —
    /// never the first row blindly, so follow can never land on the
    /// wrong singer. Returns nil when no route identifies the singer.
    static func resolveArtistID(source: LXCatalogPlatform, name: String) async -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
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
        case .kg:
            if let id = await kugouSingerSearchID(name: trimmed) {
                resolved = (id, "酷狗 search/singer")
            } else if let id = await songSearchArtistID(source: .kg, name: trimmed) {
                resolved = (id, "酷狗歌曲搜索 singerid")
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
        case .sd:
            if let id = await songSearchArtistID(source: .sd, name: trimmed) {
                resolved = (id, "汽水歌曲搜索 artist.id")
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
        value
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

    /// QQ official singer search (desktop search_type=1). Parses
    /// every singer-list envelope QQ has used for this route.
    private static func qqSingerSearchID(name: String) async -> String? {
        let body = try? JSONSerialization.data(withJSONObject: [
            "comm": ["ct": 24, "cv": 0],
            "req": ["module": "music.search.SearchCgiService",
                    "method": "DoSearchForQQMusicDesktop",
                    "param": ["query": name, "search_type": 1, "num_per_page": 10,
                              "page_num": 1] as [String: Any]],
        ] as [String: Any])
        guard let root = try? await fetchObject(URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg")!,
                                                method: "POST", body: body,
                                                headers: ["Content-Type": "application/json",
                                                          "Referer": "https://y.qq.com/"]) as? [String: Any] else { return nil }
        let req = root["req"] as? [String: Any] ?? [:]
        guard int(req["code"]) == 0 || req["code"] == nil else { return nil }
        let data = req["data"] as? [String: Any] ?? [:]
        let bodyObject = data["body"] as? [String: Any] ?? [:]
        let singer = bodyObject["singer"] as? [String: Any] ?? [:]
        var rows: [[String: Any]] = []
        rows += singer["list"] as? [[String: Any]] ?? []
        rows += singer["item_singer"] as? [[String: Any]] ?? []
        rows += bodyObject["item_singer"] as? [[String: Any]] ?? []
        rows += (data["singer"] as? [String: Any])?["list"] as? [[String: Any]] ?? []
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

    /// Kugou official singer search; both search hosts are tried.
    private static func kugouSingerSearchID(name: String) async -> String? {
        let encoded = name.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? name
        let urls = [
            "https://msearchretry.kugou.com/api/v3/search/singer?keyword=\(encoded)&page=1&pagesize=10",
            "http://msearchretry.kugou.com/api/v3/search/singer?keyword=\(encoded)&page=1&pagesize=10",
        ]
        for urlString in urls {
            guard let url = URL(string: urlString),
                  let root = try? await fetchObject(url) as? [String: Any] else { continue }
            let rows = ((root["data"] as? [String: Any])?["info"] as? [[String: Any]]) ?? []
            let candidates: [(id: String, name: String)] = rows.compactMap { row in
                guard let id = firstText(row["singerid"], row["singer_id"], row["id"]),
                      !id.isEmpty, id != "0" else { return nil }
                return (id, firstText(row["singername"], row["name"], row["singer_name"]) ?? "")
            }
            if let id = pickArtistCandidate(candidates, target: name) { return id }
        }
        return nil
    }

    // MARK: - 歌手/专辑真搜索与歌手详情官方数据（#97）

    /// 歌手真搜索（搜索歌手分类页）：QQ search_type=1、
    /// 酷狗 search/singer、汽水 search/artist；网易云由
    /// SearchView 走 NeteaseAPI type=100。返回空表示平台
    /// 未命中或解析失败，上层以单曲派生兜底。
    static func searchArtists(_ keyword: String, platform: LXCatalogPlatform,
                              limit: Int = 50) async -> [LXArtistSummary] {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        switch platform {
        case .tx:
            guard let body = await qqDesktopSearchBody(keyword: trimmed, searchType: 1,
                                                       limit: limit) else { return [] }
            let singer = body["singer"] as? [String: Any] ?? [:]
            var rows: [[String: Any]] = []
            rows += singer["list"] as? [[String: Any]] ?? []
            rows += singer["item_singer"] as? [[String: Any]] ?? []
            rows += body["item_singer"] as? [[String: Any]] ?? []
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
            if output.isEmpty {
                logSearchParseMiss(platform: .tx, endpoint: "musicu search_type=1",
                                   root: body, keyword: trimmed)
            }
            logSection(.tx, page: "搜索", section: "歌手真搜索",
                       endpoint: "musicu search_type=1", count: output.count)
            return output
        case .kg:
            // URLComponents 拼装（.urlQueryAllowed 不编码
            // &/=，含 & 的歌手名会截断参数）。
            // 实测响应形状（#98 curl 核实）：data 直接是
            // 数组 [{singername, singerid}]，无 info 层、
            // 无头像字段；旧解析按 data.info 取恒空，
            // 真结果进不来只剩派生歌手。头像逐个走歌手
            // 详情接口 imgurl 补（并发、失败留空）。
            for host in ["msearchretry.kugou.com", "msearch.kugou.com"] {
                var components = URLComponents(string: "https://\(host)/api/v3/search/singer")!
                components.queryItems = [
                    URLQueryItem(name: "keyword", value: trimmed),
                    URLQueryItem(name: "page", value: "1"),
                    URLQueryItem(name: "pagesize", value: String(limit)),
                ]
                guard let url = components.url,
                      let root = try? await fetchObject(url) as? [String: Any] else { continue }
                let rows = dictionaryArray(root["data"], keys: ["info", "list", "data"])
                var seen = Set<String>()
                var parsed: [LXArtistSummary] = rows.compactMap { row in
                    guard let id = firstText(row["singerid"], row["singer_id"], row["id"]),
                          !id.isEmpty, id != "0", seen.insert(id).inserted else { return nil }
                    return LXArtistSummary(
                        id: id,
                        name: firstText(row["singername"], row["name"], row["singer_name"]) ?? "酷狗歌手",
                        avatarURL: kugouImageURL(row), source: .kg)
                }
                if parsed.isEmpty {
                    logSearchParseMiss(platform: .kg, endpoint: "search/singer",
                                       root: root, keyword: trimmed)
                    continue
                }
                parsed = await kugouSingerAvatars(parsed)
                logSection(.kg, page: "搜索", section: "歌手真搜索",
                           endpoint: "msearchretry search/singer", count: parsed.count)
                return parsed
            }
            return []
        case .sd:
            return await QishuiCatalogService.searchArtists(trimmed, limit: limit)
        case .wy, .aggregate:
            return []
        }
    }

    /// 专辑真搜索（搜索专辑分类页）：QQ search_type=2、
    /// 酷狗 search/album、汽水 search/album；网易云由
    /// SearchView 走 NeteaseAPI type=10。
    static func searchAlbums(_ keyword: String, platform: LXCatalogPlatform,
                             limit: Int = 50) async -> [LXArtistAlbum] {
        await searchAlbumsWithTotal(keyword, platform: platform, limit: limit).albums
    }

    /// 专辑搜索 + 官方总量（build127）：QQ meta.sum、
    /// 酷狗 data.total、汽水防御解析；取不到为 nil。
    static func searchAlbumsWithTotal(_ keyword: String, platform: LXCatalogPlatform,
                                      limit: Int = 50)
        async -> (albums: [LXArtistAlbum], total: Int?) {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ([], nil) }
        switch platform {
        case .tx:
            guard let result = await qqDesktopSearchBodyWithTotal(keyword: trimmed, searchType: 2,
                                                                  limit: limit) else { return ([], nil) }
            let body = result.body
            let album = body["album"] as? [String: Any] ?? [:]
            var rows: [[String: Any]] = []
            rows += album["list"] as? [[String: Any]] ?? []
            rows += album["item_album"] as? [[String: Any]] ?? []
            rows += body["item_album"] as? [[String: Any]] ?? []
            let output = rows.compactMap { qqAlbum(from: $0) }
            if output.isEmpty {
                logSearchParseMiss(platform: .tx, endpoint: "musicu search_type=2",
                                   root: body, keyword: trimmed)
            }
            logSection(.tx, page: "搜索", section: "专辑真搜索",
                       endpoint: "musicu search_type=2 total=\(result.total.map(String.init) ?? "-")", count: output.count)
            return (output, result.total)
        case .kg:
            for host in ["msearch.kugou.com", "msearchretry.kugou.com"] {
                var components = URLComponents(string: "https://\(host)/api/v3/search/album")!
                components.queryItems = [
                    URLQueryItem(name: "version", value: "9108"),
                    URLQueryItem(name: "iscorrection", value: "1"),
                    URLQueryItem(name: "highlight", value: "em"),
                    URLQueryItem(name: "plat", value: "0"),
                    URLQueryItem(name: "keyword", value: trimmed),
                    URLQueryItem(name: "pagesize", value: String(limit)),
                    URLQueryItem(name: "page", value: "1"),
                    URLQueryItem(name: "sver", value: "2"),
                    URLQueryItem(name: "with_res_tag", value: "1"),
                ]
                guard let url = components.url,
                      let root = try? await fetchObject(url) as? [String: Any] else { continue }
                let rows = dictionaryArray(root["data"], keys: ["info", "list", "data"])
                let output = rows.compactMap { kugouAlbum(from: $0) }
                if !output.isEmpty {
                    // 官方总量在 data.total（实测 500）。
                    let data = root["data"] as? [String: Any]
                    let total = firstInt(data?["total"], root["total"], data?["totalCount"])
                    logSection(.kg, page: "搜索", section: "专辑真搜索",
                               endpoint: "msearchretry search/album total=\(total.map(String.init) ?? "-")", count: output.count)
                    return (output, (total ?? 0) > 0 ? total : nil)
                }
                logSearchParseMiss(platform: .kg, endpoint: "search/album",
                                   root: root, keyword: trimmed)
            }
            return ([], nil)
        case .sd:
            return await QishuiCatalogService.searchAlbumsWithTotal(trimmed, limit: limit)
        case .wy, .aggregate:
            return ([], nil)
        }
    }

    /// 歌手热门歌曲（歌手详情页）：QQ SingerSongInter、
    /// 酷狗 singer/song、汽水 artists/<id> 热门+全量。
    /// 返回空表示官方路线未命中，上层回退按名字搜索。
    static func artistHotSongs(source: LXCatalogPlatform, artistID: String,
                               limit: Int = 100) async -> [Track] {
        let id = artistID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return [] }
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
        case .kg:
            guard let numericID = Int(id), numericID > 0 else { return [] }
            var components = URLComponents(string: "http://mobilecdnbj.kugou.com/api/v3/singer/song")!
            components.queryItems = [
                URLQueryItem(name: "singerid", value: String(numericID)),
                URLQueryItem(name: "page", value: "1"),
                URLQueryItem(name: "pagesize", value: String(min(limit, 100))),
                URLQueryItem(name: "sorttype", value: "2"),
                URLQueryItem(name: "version", value: "9108"),
                URLQueryItem(name: "identity", value: "3"),
                URLQueryItem(name: "plat", value: "0"),
                URLQueryItem(name: "area_code", value: "1"),
                URLQueryItem(name: "with_res_tag", value: "1"),
            ]
            guard let url = components.url,
                  let root = try? await fetchObject(url) as? [String: Any] else { return [] }
            let rows = ((root["data"] as? [String: Any])?["info"] as? [[String: Any]]) ?? []
            let tracks = rows.compactMap { kugouSingerTrack(from: $0, singerID: id) }
            logSection(.kg, page: "歌手页", section: "热门歌曲",
                       endpoint: "mobilecdnbj singer/song", count: tracks.count)
            return tracks
        case .sd:
            return (try? await QishuiCatalogService.artistTracks(id: id, limit: limit)) ?? []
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
            guard let numericID = Int(id), numericID > 0 else { return ([], nil, 0) }
            let pageSize = min(limit, 100)
            // http 口径（2026-12-17 实测）：mobilecdnbj 的
            // https 从多出口被断开，http 正常返回（与
            // rank/list 同口径，secureURL 对酷狗保留 http）。
            var components = URLComponents(string: "http://mobilecdnbj.kugou.com/api/v3/singer/song")!
            components.queryItems = [
                URLQueryItem(name: "singerid", value: String(numericID)),
                URLQueryItem(name: "page", value: String(offset / pageSize + 1)),
                URLQueryItem(name: "pagesize", value: String(pageSize)),
                URLQueryItem(name: "sorttype", value: "2"),
                URLQueryItem(name: "version", value: "9108"),
                URLQueryItem(name: "identity", value: "3"),
                URLQueryItem(name: "plat", value: "0"),
                URLQueryItem(name: "area_code", value: "1"),
                URLQueryItem(name: "with_res_tag", value: "1"),
            ]
            guard let url = components.url,
                  let root = try? await fetchObject(url) as? [String: Any] else { return ([], nil, 0) }
            let data = (root["data"] as? [String: Any]) ?? [:]
            let rows = (data["info"] as? [[String: Any]]) ?? []
            let tracks = rows.compactMap { kugouSingerTrack(from: $0, singerID: id) }
            // singer/song 的 total 是 10000 封顶哨兵
            // （实测林俊杰/队长均回 10000，列表实际
            // 2000 行封顶），不可作官方总量；总量取
            // singer/info 的 songcount（林俊杰 1829）。
            // 列表行数含版本行可多于 songcount，耗尽
            // 以空页/不足页判定，不以总量截断。
            var total: Int?
            if offset == 0 {
                total = await kugouSingerCounts(numericID: numericID)?.songs
            }
            if total == nil, let rawTotal = firstInt(data["total"], data["totalCount"],
                                                     data["total_count"], root["total"],
                                                     root["totalCount"]),
               rawTotal > 0, rawTotal < 10000 {
                total = rawTotal
            }
            logSection(.kg, page: "歌手页", section: "全部歌曲",
                       endpoint: "mobilecdnbj singer/song offset=\(offset) total=\(total.map(String.init) ?? "-") raw=\(rows.count)",
                       count: tracks.count)
            return (tracks, total, rows.count)
        case .sd:
            // 汽水游标分页无 offset 语义：按 offset+limit
            // 拉取后切片（artistTracks 内部逐游标续拉），
            // 总量取歌手详情的官方计数。
            let fetched = (try? await QishuiCatalogService.artistTracks(
                id: id, limit: offset + limit)) ?? []
            let total = await QishuiCatalogService.artistDetailInfo(id: id)?.songCount
            let page = Array(fetched.dropFirst(min(offset, fetched.count)))
            logSection(.sd, page: "歌手页", section: "全部歌曲",
                       endpoint: "artists/tracks offset=\(offset) total=\(total.map(String.init) ?? "-")",
                       count: page.count)
            return (page, total, page.count)
        case .wy, .aggregate:
            return ([], nil, 0)
        }
    }

    /// 酷狗歌手官方计数（singer/info 的 songcount/
    /// albumcount，2026-12-17 实测林俊杰 1829/88）：
    /// singer/song 与 singer/album 的 total 分别为
    /// 10000 哨兵与真实值，头部总量统一以 singer/info
    /// 为准绳。取不到返回 nil，上层如实标注已加载。
    private static func kugouSingerCounts(numericID: Int) async -> (songs: Int?, albums: Int?)? {
        var components = URLComponents(string: "http://mobilecdnbj.kugou.com/api/v3/singer/info")!
        components.queryItems = [
            URLQueryItem(name: "singerid", value: String(numericID)),
            URLQueryItem(name: "with_res_tag", value: "1"),
        ]
        guard let url = components.url,
              let root = try? await fetchObject(url) as? [String: Any],
              let data = root["data"] as? [String: Any] else { return nil }
        return (firstInt(data["songcount"], data["song_count"]),
                firstInt(data["albumcount"], data["album_count"]))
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
    /// QQ SingerAlbumInter、酷狗 singer/album、汽水
    /// artists/<id>/albums。返回空由上层以歌曲派生兜底。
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
            guard let numericID = Int(id), numericID > 0 else { return ([], nil, 0) }
            let pageSize = min(limit, 100)
            var components = URLComponents(string: "http://mobilecdnbj.kugou.com/api/v3/singer/album")!
            components.queryItems = [
                URLQueryItem(name: "singerid", value: String(numericID)),
                URLQueryItem(name: "page", value: String(offset / pageSize + 1)),
                URLQueryItem(name: "pagesize", value: String(pageSize)),
                URLQueryItem(name: "category", value: "1"),
                URLQueryItem(name: "version", value: "9108"),
                URLQueryItem(name: "plat", value: "0"),
                URLQueryItem(name: "area_code", value: "1"),
                URLQueryItem(name: "show_album_tag", value: "0"),
            ]
            guard let url = components.url,
                  let root = try? await fetchObject(url) as? [String: Any] else { return ([], nil, 0) }
            let data = (root["data"] as? [String: Any]) ?? [:]
            let rows = (data["info"] as? [[String: Any]]) ?? []
            let output = rows.compactMap { kugouAlbum(from: $0) }
            // 专辑总量以 singer/info albumcount 为准绳
            // （实测与 singer/album total 一致 88），
            // 首屏取官方计数、后续页用分页 total 兜底。
            var total: Int?
            if offset == 0 {
                total = await kugouSingerCounts(numericID: numericID)?.albums
            }
            if total == nil {
                total = firstInt(data["total"], data["totalCount"], data["total_count"],
                                 root["total"], root["totalCount"])
            }
            logSection(.kg, page: "歌手页", section: "专辑",
                       endpoint: "mobilecdnbj singer/album offset=\(offset) total=\(total.map(String.init) ?? "-") raw=\(rows.count)",
                       count: output.count)
            return (output, total, rows.count)
        case .sd:
            let fetched = await QishuiCatalogService.artistAlbums(
                id: id, limit: offset + limit)
            let total = await QishuiCatalogService.artistDetailInfo(id: id)?.albumCount
            let page = Array(fetched.dropFirst(min(offset, fetched.count)))
            return (page, total, page.count)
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

    /// QQ 桌面搜索 body（search_type 1=歌手 2=专辑 3=歌单）。
    private static func qqDesktopSearchBody(keyword: String, searchType: Int,
                                            limit: Int) async -> [String: Any]? {
        await qqDesktopSearchBodyWithTotal(keyword: keyword, searchType: searchType, limit: limit)?.body
    }

    /// 同上并带官方总量 data.meta.sum（build127）。
    private static func qqDesktopSearchBodyWithTotal(keyword: String, searchType: Int,
                                                     limit: Int)
        async -> (body: [String: Any], total: Int?)? {
        let payload: [String: Any] = [
            "comm": ["ct": 24, "cv": 0],
            "req": ["module": "music.search.SearchCgiService",
                    "method": "DoSearchForQQMusicDesktop",
                    "param": ["query": keyword, "search_type": searchType,
                              "num_per_page": min(limit, 100), "page_num": 1] as [String: Any]],
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload),
              let root = try? await fetchObject(
                URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg")!,
                method: "POST", body: body,
                headers: ["Content-Type": "application/json",
                          "Referer": "https://y.qq.com/"]) as? [String: Any] else { return nil }
        let req = root["req"] as? [String: Any] ?? [:]
        guard int(req["code"]) == 0 || req["code"] == nil else { return nil }
        let data = req["data"] as? [String: Any] ?? [:]
        let meta = data["meta"] as? [String: Any]
        let total = int(meta?["sum"])
        return (data["body"] as? [String: Any] ?? [:], (total ?? 0) > 0 ? total : nil)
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

    private static func kugouAlbum(from row: [String: Any]) -> LXArtistAlbum? {
        guard let id = firstText(row["albumid"], row["album_id"], row["id"]),
              !id.isEmpty, id != "0" else { return nil }
        return LXArtistAlbum(
            id: id,
            name: stripHighlightTags(firstText(row["albumname"], row["album_name"], row["name"])) ?? "酷狗专辑",
            coverURL: kugouImageURL(row),
            songCount: firstInt(row["songcount"], row["song_count"], row["count"], row["songnum"]),
            artistName: stripHighlightTags(firstText(row["singername"], row["singer_name"])) ?? "",
            source: .kg)
    }

    /// 酷狗歌手歌曲行映射（singer/song 小写键口径，
    /// 与 song_search_v2 映射同字段集）。
    private static func kugouSingerTrack(from item: [String: Any], singerID: String) -> Track? {
        guard let id = firstInt(item["audio_id"], item["Audioid"], item["audioid"],
                                item["songid"]), id > 0 else { return nil }
        let hash = firstText(item["hash"], item["FileHash"], item["filehash"]) ?? ""
        let image = kugouImageURL(item)
        let albumID = firstText(item["album_id"], item["AlbumID"], item["albumid"]) ?? ""
        var metadata = ["songmid": String(id), "hash": hash, "albumId": albumID]
        if let albumAudioID = firstText(item["album_audio_id"], item["albumAudioID"]) {
            metadata["albumAudioID"] = albumAudioID
        }
        addQualityMetadata(&metadata, from: item, source: .kg)
        if let image { metadata["coverURL"] = image }
        metadata["singerId"] = singerID
        var trackArtists = artists(from: firstText(item["singername"], item["Singers"], item["artist"]))
        if !trackArtists.isEmpty {
            trackArtists[0].providerID = singerID
            if trackArtists[0].id <= 0, let numeric = Int(singerID) {
                trackArtists[0] = ArtistRef(id: numeric, name: trackArtists[0].name,
                                            picUrl: trackArtists[0].picUrl,
                                            providerID: singerID)
            }
        }
        return Track(id: id,
                     name: firstText(item["songname"], item["SongName"], item["filename"]) ?? "",
                     artists: trackArtists,
                     album: AlbumRef(id: Int(albumID) ?? 0,
                                     name: firstText(item["album_name"], item["AlbumName"],
                                                     item["albumname"]) ?? "",
                                     picUrl: image),
                     durationMS: seconds(item["timelength"] ?? item["Duration"] ?? item["duration"]) * 1000,
                     source: "kg",
                     sourceMetadata: metadata)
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
                note(track.sourceMetadata["singerId"])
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
        switch source {
        case .tx:
            official = await qqSingerBrief(mid: artistID)
        case .kg:
            official = await kugouSingerBrief(id: artistID)
        case .sd:
            if let artistID, !artistID.isEmpty {
                official = await QishuiCatalogService.artistDetailInfo(id: artistID)?.brief
            } else {
                official = nil
            }
        case .wy:
            if let artistID, let id = Int(artistID),
               let response = try? await NeteaseAPI.artist(id: id),
               let brief = response.artist.briefDesc?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !brief.isEmpty {
                official = brief
            } else {
                official = nil
            }
        case .aggregate:
            official = nil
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

    private static func briefEndpoint(_ source: LXCatalogPlatform) -> String {
        switch source {
        case .tx: return "music.musichallSinger.SingerInfoInter/GetSingerDetail"
        case .kg: return "mobilecdnbj.kugou.com/api/v3/singer/info"
        case .sd: return "/luna/pc/artists/<id>"
        case .wy: return "/api/artist/<id> briefDesc"
        case .aggregate: return "-"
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

    /// QQ singer biography: musicu GetSingerDetail first, then the
    /// legacy singer-desc XML endpoint.
    private static func qqSingerBrief(mid: String?) async -> String? {
        guard let mid, !mid.isEmpty else { return nil }
        let body = try? JSONSerialization.data(withJSONObject: [
            "comm": ["ct": 24, "cv": 0],
            "req": ["module": "music.musichallSinger.SingerInfoInter",
                    "method": "GetSingerDetail",
                    "param": ["singer_mids": [mid], "group_singer": true,
                              "wiki_singer": true, "ex_singer": true,
                              "pic": true, "photos": false] as [String: Any]],
        ] as [String: Any])
        if let root = try? await fetchObject(URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg")!,
                                              method: "POST", body: body,
                                              headers: ["Content-Type": "application/json",
                                                        "Referer": "https://y.qq.com/"]) as? [String: Any],
           let brief = officialBioText(in: root) {
            return brief
        }
        // 旧版歌手简介 XML（y.qq.com 歌手页同源数据）。
        let encoded = mid.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? mid
        if let url = URL(string: "https://c.y.qq.com/splcloud/fcgi-bin/fcg_get_singer_desc.fcg?singermid=\(encoded)&utf8=1&format=xml"),
           let xml = try? await fetchText(url),
           let brief = bioText(fromXML: xml) {
            return brief
        }
        return nil
    }

    /// Kugou singer biography from the official singer-info CDN
    /// endpoint (same host family as the chart routes).
    private static func kugouSingerBrief(id: String?) async -> String? {
        guard let id, !id.isEmpty, id != "0" else { return nil }
        let encoded = id.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? id
        let urls = [
            "https://mobilecdnbj.kugou.com/api/v3/singer/info?singerid=\(encoded)&with_res_tag=1",
            "http://mobilecdnbj.kugou.com/api/v3/singer/info?singerid=\(encoded)&with_res_tag=1",
        ]
        for urlString in urls {
            guard let url = URL(string: urlString),
                  let root = try? await fetchObject(url) as? [String: Any],
                  let brief = officialBioText(in: root) else { continue }
            return brief
        }
        return nil
    }

    /// Finds a biography string inside an official detail payload:
    /// walks dictionaries for desc/intro/brief-style keys (never
    /// album/song descriptions), unwraps embedded wiki XML, and
    /// returns the longest plausible biography text.
    private static func officialBioText(in value: Any?, depth: Int = 0) -> String? {
        guard depth <= 6, let value else { return nil }
        var candidates: [String] = []
        collectBioCandidates(in: value, depth: depth, into: &candidates)
        return candidates.max { $0.count < $1.count }
    }

    private static func collectBioCandidates(in value: Any, depth: Int,
                                             into candidates: inout [String]) {
        guard depth <= 6 else { return }
        if let object = value as? [String: Any] {
            for (key, child) in object {
                let lowered = key.lowercased()
                let isBioKey = ["desc", "intro", "brief", "biograph", "wiki"]
                    .contains { lowered.contains($0) }
                    && !["album", "song", "mv", "playlist", "pic", "photo", "url"]
                        .contains { lowered.contains($0) }
                if isBioKey, let raw = child as? String,
                   let cleaned = cleanedBioText(raw) {
                    candidates.append(cleaned)
                }
                collectBioCandidates(in: child, depth: depth + 1, into: &candidates)
            }
        } else if let array = value as? [Any] {
            for child in array {
                collectBioCandidates(in: child, depth: depth + 1, into: &candidates)
            }
        }
    }

    /// Extracts `<desc>`/`<singer_desc>` text from singer-desc XML.
    private static func bioText(fromXML xml: String) -> String? {
        for tag in ["desc", "singer_desc", "introduction", "intro"] {
            if let captured = firstCapture("<\(tag)>(?:<!\\[CDATA\\[)?([\\s\\S]*?)(?:\\]\\]>)?</\(tag)>", in: xml),
               let cleaned = cleanedBioText(captured) {
                return cleaned
            }
        }
        return cleanedBioText(xml)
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
    /// 速递分区，酷狗/汽水的新歌榜是其官方新歌来源）。
    static func newAlbums(platform: LXCatalogPlatform, limit: Int = 12, generation: Int = 0) async -> [LXAlbumSummary] {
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
    /// 第一批），酷狗走歌手列表网关（一次返回热门歌手大列表，
    /// 刷新时窗口轮换）；其余平台返回空，由页面从推荐歌曲派生。
    static func hotArtists(platform: LXCatalogPlatform, limit: Int = 12, generation: Int = 0) async -> [LXArtistSummary] {
        switch platform {
        case .tx:
            let sin = (max(0, generation) * max(1, limit)) % 72
            var artists = await qqHotArtists(limit: limit, sin: sin)
            if artists.isEmpty, sin > 0 { artists = await qqHotArtists(limit: limit, sin: 0) }
            logSection(platform, page: "推荐", section: "推荐歌手",
                       endpoint: "c.y.qq.com/v8/fcg-bin/v8.fcg(channel=singer,key=all_all_all,sin=\(sin))",
                       count: artists.count)
            return artists
        case .kg:
            let cookie = await MainActor.run { KugouSessionStore.shared.cookie }
            let singers = (try? await KugouAPI.shared.hotSingers(cookie: cookie)) ?? []
            let windowed = rotatedWindow(singers, start: max(0, generation) * max(1, limit),
                                         take: max(1, limit))
            logSection(platform, page: "推荐", section: "推荐歌手",
                       endpoint: "gateway.kugou.com/ocean/v6/singer/list", count: windowed.count)
            return windowed.map {
                LXArtistSummary(id: $0.id, name: $0.name, avatarURL: $0.avatarURL, source: .kg)
            }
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

    /// 「根据你喜爱的歌曲为你推荐」的 LX 版：QQ/酷狗/汽水没有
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

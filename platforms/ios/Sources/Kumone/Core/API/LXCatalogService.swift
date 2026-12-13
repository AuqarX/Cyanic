import Foundation
import CommonCrypto
import Compression
import CoreFoundation

/// LX Music's catalogue side. Search, songlists and hot words come from the
/// selected catalogue platform; an imported User API script is kept for
/// playback, lyrics and artwork resolution.
enum LXCatalogPlatform: String, CaseIterable, Identifiable {
    case aggregate
    case kw
    case kg
    case tx
    case wy
    case mg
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
        case .kw: return "酷我音乐"
        case .kg: return "酷狗音乐"
        case .tx: return "QQ 音乐"
        case .wy: return "网易云音乐"
        case .mg: return "咪咕音乐"
        case .sd: return "汽水音乐"
        }
    }
    var sourceID: String? {
        switch self {
        case .aggregate: return nil
        case .kw: return "kw"
        case .kg: return "kg"
        case .tx: return "tx"
        case .wy: return "wy"
        case .mg: return "mg"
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
        case "kw", "kuwo": return "酷我"
        case "kg", "kugou": return "酷狗"
        case "tx", "qq", "qqmusic", "qq-music": return "QQ 音乐"
        case "mg", "migu": return "咪咕音乐"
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

    var errorDescription: String? {
        switch self {
        case .invalidResponse: return "平台返回了无法识别的结果"
        case .unsupported: return "当前平台暂不支持此功能"
        case .unavailable: return "搜索服务暂时不可用"
        }
    }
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
        let keyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return [] }

        if platform == .aggregate {
            let results = await withTaskGroup(of: [Track]?.self, returning: ([[Track]], Int).self) { group in
                for item in LXCatalogPlatform.catalogueCases where item != .aggregate {
                    group.addTask {
                        try? await search(keyword, platform: item, page: page, limit: limit)
                    }
                }
                var all: [[Track]] = []
                var failures = 0
                for await result in group {
                    if let result {
                        all.append(result)
                    } else {
                        failures += 1
                    }
                }
                return (all, failures)
            }
            var seen = Set<String>()
            let merged = results.0.flatMap { $0 }.filter {
                let key = "\($0.name.lowercased())|\($0.artistNames.lowercased())"
                return seen.insert(key).inserted
            }
            // An empty aggregate result is only a real "no matches" result
            // when every adapter completed successfully. Do not turn a
            // transient NetEase/network failure into a misleading empty page.
            if merged.isEmpty, results.1 > 0 {
                throw LXCatalogError.unavailable
            }
            return merged
        }

        // QQ's mobile endpoint rejects large pages and KuGou intermittently
        // returns an empty 200 response when queried only once. Keep these
        // details at the catalogue boundary so every caller (songs, artists,
        // albums and cross-source matching) gets the same reliable behavior.
        let requestLimit = max(1, min(limit, platform == .tx ? 50 : 100))
        // NetEase rate-limits search aggressively (405): a blind second
        // attempt doubles every empty result and re-fires into the limit
        // window. NeteaseAPI.search is single-shot like MeloX, with its
        // own 405 cooldown gate; recovery is the search UI's single
        // delayed retry, not this wrapper.
        let attempts = platform == .tx || platform == .kg ? 3 : (platform == .wy ? 1 : 2)
        var lastError: Error?

        for attempt in 0..<attempts {
            do {
                let result = try await searchOnce(keyword, platform: platform,
                                                  page: page, limit: requestLimit)
                if !result.isEmpty || attempt == attempts - 1 { return result }
            } catch {
                lastError = error
            }

            if attempt < attempts - 1 {
                try? await Task.sleep(for: .milliseconds(180 * (attempt + 1)))
            }
        }

        if let lastError { throw lastError }
        return []
    }

    private static func searchOnce(_ keyword: String, platform: LXCatalogPlatform,
                                   page: Int, limit: Int) async throws -> [Track] {
        switch platform {
        case .kw: return try await searchKuwo(keyword, page: page, limit: limit)
        case .kg: return try await searchKugou(keyword, page: page, limit: limit)
        case .tx: return try await searchQQ(keyword, page: page, limit: limit)
        case .wy: return try await searchNetease(keyword, page: page, limit: limit)
        case .mg: return try await searchMigu(keyword, page: page, limit: limit)
        case .sd:
            return try await QishuiCatalogService.search(keyword,
                                                         limit: limit,
                                                         offset: max(0, (page - 1) * limit))
        case .aggregate: throw LXCatalogError.unsupported
        }
    }

    /// Find the same song on another catalogue platform before asking the LX
    /// User API to resolve it. Reusing the original platform's ID is unsafe:
    /// a Kuwo RID is not a Kugou hash, QQ mid, or NetEase song ID, and doing so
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
        case .kw, .kg, .mg:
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

    private static func searchNetease(_ keyword: String, page: Int, limit: Int) async throws -> [Track] {
        let result = try await NeteaseAPI.search(keyword, type: .songs,
                                                 limit: limit, offset: max(0, page - 1) * limit)
        return (result.songs ?? []).map { $0.withSource("wy") }
    }

    private static func searchKuwo(_ keyword: String, page: Int, limit: Int) async throws -> [Track] {
        var components = URLComponents(string: "https://search.kuwo.cn/r.s")!
        components.queryItems = [
            URLQueryItem(name: "client", value: "kt"),
            URLQueryItem(name: "all", value: keyword),
            URLQueryItem(name: "pn", value: String(max(0, page - 1))),
            URLQueryItem(name: "rn", value: String(limit)),
            URLQueryItem(name: "uid", value: "794762570"),
            URLQueryItem(name: "ver", value: "kwplayer_ar_9.2.2.1"),
            URLQueryItem(name: "vipver", value: "1"),
            URLQueryItem(name: "show_copyright_off", value: "1"),
            URLQueryItem(name: "newver", value: "1"),
            URLQueryItem(name: "ft", value: "music"),
            URLQueryItem(name: "cluster", value: "0"),
            URLQueryItem(name: "strategy", value: "2012"),
            URLQueryItem(name: "encoding", value: "utf8"),
            URLQueryItem(name: "rformat", value: "json"),
            URLQueryItem(name: "vermerge", value: "1"),
            URLQueryItem(name: "mobi", value: "1"),
            URLQueryItem(name: "issubtitle", value: "1"),
        ]
        let root = try await fetchObject(components.url!) as? [String: Any]
        let items = dictionaryArray(root, keys: ["abslist", "playlist", "list", "data"])
        return items.compactMap { item in
            guard let rawID = text(item["MUSICRID"]),
                  let id = Int(rawID.replacingOccurrences(of: "MUSIC_", with: "")) else { return nil }
            let image = kuwoImageURL(item["web_albumpic_short"] ?? item["albumpic"]
                                     ?? item["MVPIC"] ?? item["PICPATH"])
            var metadata = [
                "songmid": String(id),
                "albumId": text(item["ALBUMID"]) ?? "",
            ]
            addQualityMetadata(&metadata, from: item, source: .kw)
            if let image { metadata["coverURL"] = image }
            return Track(id: id,
                         name: text(item["SONGNAME"]) ?? "",
                         artists: artists(from: text(item["ARTIST"])),
                         album: AlbumRef(id: Int(text(item["ALBUMID"]) ?? "") ?? 0,
                                         name: text(item["ALBUM"]) ?? "", picUrl: image),
                         durationMS: seconds(item["DURATION"]) * 1000,
                         source: "kw", sourceMetadata: metadata)
        }
    }

    private static func searchKugou(_ keyword: String, page: Int, limit: Int) async throws -> [Track] {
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

        for variant in variants {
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

            guard let root = try? await fetchObject(components.url!) as? [String: Any],
                  int(root["error_code"]) == 0,
                  let data = root["data"] as? [String: Any] else { continue }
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
                output.append(Track(id: id,
                                    name: firstText(item["SongName"], item["songname"], item["filename"]) ?? "",
                                    artists: artists(from: firstText(item["Singers"], item["singername"], item["artist"])),
                                    album: AlbumRef(id: Int(albumID) ?? 0,
                                                   name: firstText(item["AlbumName"], item["album_name"], item["albumname"]) ?? "",
                                                   picUrl: image),
                                    durationMS: seconds(item["Duration"] ?? item["duration"] ?? item["timelength"]) * 1000,
                                    source: "kg",
                                    sourceMetadata: metadata))
            }
            if !output.isEmpty { return output }
        }

        throw LXCatalogError.invalidResponse
    }

    private static func searchMigu(_ keyword: String, page: Int, limit: Int) async throws -> [Track] {
        let timestamp = String(Int(Date().timeIntervalSince1970 * 1000))
        let deviceID = "963B7AA0D21511ED807EE5846EC87D20"
        let signature = md5("\(keyword)6cdc72a439cef99a3418d2a78aa28c73yyapp2d16148780a1dcc7408e06336b98cfd50\(deviceID)\(timestamp)")
        var components = URLComponents(string: "https://jadeite.migu.cn/music_search/v3/search/searchAll")!
        components.queryItems = [
            URLQueryItem(name: "isCorrect", value: "0"),
            URLQueryItem(name: "isCopyright", value: "1"),
            URLQueryItem(name: "searchSwitch", value: "{\"song\":1,\"album\":0,\"singer\":0,\"tagSong\":1,\"mvSong\":0,\"bestShow\":1,\"songlist\":0}"),
            URLQueryItem(name: "pageSize", value: String(limit)),
            URLQueryItem(name: "text", value: keyword),
            URLQueryItem(name: "pageNo", value: String(page)),
            URLQueryItem(name: "sort", value: "0"),
            URLQueryItem(name: "sid", value: "USS"),
        ]
        let object = try await fetchObject(components.url!, headers: [
            "uiVersion": "A_music_3.6.1", "deviceId": deviceID,
            "timestamp": timestamp, "sign": signature, "channel": "0146921",
            "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 like Mac OS X)",
        ]) as? [String: Any]
        let songResult = object?["songResultData"] as? [String: Any]
        let pages = songResult?["resultList"] as? [[Any]] ?? []
        return pages.flatMap { $0 }.compactMap { value in
            guard let item = value as? [String: Any],
                  let rawID = text(item["songId"]), let id = Int(rawID), id > 0 else { return nil }
            let image = text(item["img3"]) ?? text(item["img2"]) ?? text(item["img1"])
            let imageURL = miguImageURL(image)
            var metadata = ["songmid": rawID,
                            "copyrightId": text(item["copyrightId"]) ?? ""]
            addQualityMetadata(&metadata, from: item, source: .mg)
            return Track(id: id, name: text(item["name"]) ?? "",
                         artists: artists(from: text(item["singerList"])),
                         album: AlbumRef(id: int(item["albumId"]) ?? 0,
                                        name: text(item["album"]) ?? "", picUrl: imageURL),
                         durationMS: seconds(item["duration"]) * 1000,
                         source: "mg",
                         sourceMetadata: metadata)
        }
    }

    private static func searchQQ(_ keyword: String, page: Int, limit: Int) async throws -> [Track] {
        var lastRoot: [String: Any]?
        var lastError: Error?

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
                                  "cat": 2, "grp": 1, "sin": 0, "sem": 0]],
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
                if !songs.isEmpty || attempt == 2 { return songs }
            } catch {
                lastError = error
            }
            if attempt < 2 { try? await Task.sleep(for: .milliseconds(220 * (attempt + 1))) }
        }

        if let lastRoot { return qqTracks(from: lastRoot) }
        if let lastError { throw lastError }
        return []
    }

    private static func qqTracks(from root: [String: Any]) -> [Track] {
        // QQ has returned both `body.item_song` and `body.song.list` for the
        // same mobile API over time. Walk only these song aliases; the old
        // single-path cast made a valid response look empty when QQ changed
        // the envelope for a region.
        let songs = dictionaryArray(root, keys: ["item_song", "song", "songlist", "list"])
        return songs.compactMap { item in
            guard let id = firstInt(item["id"], item["songid"], item["songId"], item["song_id"]), id > 0 else { return nil }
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
            addQualityMetadata(&metadata, from: item, source: .tx)
            return Track(id: id, name: firstText(item["title"], item["songname"], item["songName"], item["name"]) ?? "",
                         artists: qqArtists(item["singer"] ?? item["singers"] ?? item["artist"]),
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

    private static func fetchData(_ url: URL, method: String = "GET", body: Data? = nil,
                                  headers: [String: String] = [:]) async throws -> Data {
        var request = URLRequest(url: secureURL(url))
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpMethod = method
        request.httpBody = body
        request.setValue(browserUserAgent, forHTTPHeaderField: "User-Agent")
        headers.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw LXCatalogError.invalidResponse
        }
        return data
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

    private static func decodeGB18030(_ data: Data) -> String? {
        #if canImport(CoreFoundation)
        let encoding = CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        )
        return String(data: data, encoding: String.Encoding(rawValue: encoding))
        #else
        return String(data: data, encoding: .utf8)
        #endif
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
        // Kuwo's CDN host name has no valid certificate over https; the same files are served from *.kuwo.cn.
        value = value.replacingOccurrences(of: ".kwcdn.kuwo.cn", with: ".kuwo.cn")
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
        // `privilege == 10` (even the 128k file needs VIP). Kuwo flags nearly every song and Migu sends
        // nothing usable, so those two get no badge rather than a guessed one.
        switch source {
        case .tx:
            let pay = item["pay"] as? [String: Any]
            if int(pay?["pay_month"]) == 1 || int(pay?["pay_play"]) == 1 { metadata["vip"] = "1" }
        case .kg:
            if int(item["privilege"]) == 10 { metadata["vip"] = "1" }
        default: break
        }

        switch source {
        case .kw:
            let pattern = #"bitrate:(\d+),format:\w+,size:([\w.]+)"#
            for part in (text(item["N_MINFO"]) ?? "").split(separator: ";") {
                guard let bitrate = firstCapture(#"bitrate:(\d+)"#, in: String(part)),
                      let size = firstCapture(pattern, in: String(part)) else { continue }
                switch bitrate {
                case "4000": set("flac24bit", size)
                case "2000": set("flac", size)
                case "320": set("320k", size)
                case "128": set("128k", size)
                default: break
                }
            }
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
        case .mg:
            guard let formats = item["newRateFormats"] as? [[String: Any]] else { return }
            for format in formats {
                switch text(format["formatType"]) {
                case "PQ": set("128k", format["size"] ?? format["androidSize"])
                case "HQ": set("320k", format["size"] ?? format["androidSize"])
                case "SQ": set("flac", format["size"] ?? format["androidSize"])
                case "ZQ": set("flac24bit", format["size"] ?? format["androidSize"])
                default: break
                }
            }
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

    private static func kuwoImageURL(_ value: Any?, size: Int = 500) -> String? {
        guard let raw = text(value), !raw.isEmpty else { return nil }
        if raw.contains("://") || raw.hasPrefix("//") {
            return normalizedImageURL(raw, size: size)
        }

        var path = raw.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let parts = path.split(separator: "/", maxSplits: 1).map(String.init)
        if parts.count == 2, Int(parts[0]) != nil {
            path = "\(size)/\(parts[1])"
        }
        return normalizedImageURL("https://img1.kuwo.cn/star/albumcover/\(path)", size: size)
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

    private static func miguImageURL(_ value: String?, size: Int = 500) -> String? {
        guard var value else { return nil }
        if value.hasPrefix("/") { value = "https://d.musicapp.migu.cn\(value)" }
        return normalizedImageURL(value, size: size)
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
            return list.enumerated().map { ArtistRef(id: int($0.element["id"]) ?? -($0.offset + 1),
                                                     name: firstText($0.element["name"], $0.element["title"], $0.element["singername"]) ?? "",
                                                     picUrl: normalizedImageURL(firstText($0.element["picurl"], $0.element["picUrl"], $0.element["avatar"]))) }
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

    /// Loads the same kind of source-owned feed that LX Mobile exposes on its
    /// song-list page.  The old iOS implementation searched the first hot
    /// word, which is not a recommendation feed and can return placeholder
    /// words from a user API.  Keeping the song list and its tracks together
    /// also guarantees that a home recommendation never loses its platform.
    /// ariety is set by a manual refresh: the feed is deterministic, so a refresh
    /// samples different playlists and shuffles the songs to show something new.
    static func recommendedContent(platform: LXCatalogPlatform, limit: Int = 30, variety: Bool = false)
        async -> (playlists: [LXPlaylistSummary], tracks: [Track]) {
        guard platform != .aggregate else { return ([], []) }

        // 汽水：场景只做「场景电台」卡片，推荐歌曲用官方 song-tab 推荐流。
        // 以前用前三个场景歌单的歌曲拼推荐，结果整页都是一首歌单里的歌（比如总是「洗澡」）。
        if platform == .sd {
            // 场景卡和推荐歌曲互不依赖：并行请求，页面能早一步出内容。
            async let scenesTask = qishuiFeedPlaylists(limit: limit)
            async let tracksTask = QishuiCatalogService.feed(
                preference: variety ? "fresh" : nil,
                limit: limit
            )
            let scenes = (try? await scenesTask) ?? []
            let tracks = (try? await tracksTask) ?? []
            return (playlists: scenes, tracks: tracks)
        }

        let playlists = (try? await recommendedSonglists(platform: platform, limit: limit)) ?? []
        let candidates = variety ? Array(playlists.shuffled().prefix(3)) : Array(playlists.prefix(3))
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
        var tracks = groups.flatMap { $0 }.filter {
            seen.insert("\($0.name.lowercased())|\($0.artistNames.lowercased())").inserted
        }

        if variety { tracks.shuffle() }
        // If a platform exposes only the playlist feed temporarily, keep the
        // page honest rather than filling it with a fixed hot-search query.
        // The next pull-to-refresh will request the live source feed again.
        return (variety ? playlists.shuffled() : playlists, Array(tracks.prefix(limit)))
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
        case "kw", "kuwo": return try await nativeKuwoLyrics(for: track)
        case "kg", "kugou": return try await nativeKugouLyrics(for: track)
        case "tx", "qq", "qqmusic": return try await nativeQQLyrics(for: track)
        case "wy", "netease", "163": return try await nativeNeteaseLyrics(for: track)
        case "mg", "migu": return try await nativeMiguLyrics(for: track)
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

    private static func nativeKuwoLyrics(for track: Track) async throws -> NativeLyrics {
        let id = track.sourceMetadata["songmid"] ?? String(track.id)
        let params = "user=12345,web,web,web&requester=localhost&req=1&rid=MUSIC_\(id)&lrcx=1"
        let key = Array("yeelion".utf8)
        let encoded = Data(params.utf8).enumerated().map { $0.element ^ key[$0.offset % key.count] }
        let query = Data(encoded).base64EncodedString()
        let url = URL(string: "https://newlyric.kuwo.cn/newlyric.lrc?\(query)")!
        let data = try await fetchData(url)
        guard let delimiter = data.range(of: Data("\r\n\r\n".utf8)) else {
            throw LXCatalogError.invalidResponse
        }
        guard let inflated = inflateZlib(Data(data[delimiter.upperBound...])),
              let encodedLyric = String(data: inflated, encoding: .utf8),
              let lyricData = Data(base64Encoded: encodedLyric,
                                   options: .ignoreUnknownCharacters) else {
            throw LXCatalogError.invalidResponse
        }
        let decoded = lyricData.enumerated().map { $0.element ^ key[$0.offset % key.count] }
        guard let lyric = decodeGB18030(Data(decoded)), !lyric.isEmpty else {
            throw LXCatalogError.invalidResponse
        }
        return NativeLyrics(lyric: lyric, tlyric: nil, rlyric: nil, lxlyric: nil)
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

    private static func nativeMiguLyrics(for track: Track) async throws -> NativeLyrics {
        let resourceID = track.sourceMetadata["copyrightId"]
            ?? track.sourceMetadata["songmid"]
            ?? String(track.id)
        let url = URL(string: "https://c.musicapp.migu.cn/MIGUM2.0/v1.0/content/resourceinfo.do?resourceType=2")!
        let encodedID = resourceID.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? resourceID
        let root = try await fetchObject(url, method: "POST",
                                         body: Data("resourceId=\(encodedID)".utf8),
                                         headers: ["Content-Type": "application/x-www-form-urlencoded",
                                                   "Referer": "https://app.c.nf.migu.cn/"]) as? [String: Any]
        let data = root?["data"] as? [String: Any]
        let resource = (data?["resource"] as? [[String: Any]])?.first
        if let lrcURL = text(resource?["lrcUrl"]), !lrcURL.isEmpty {
            let lyric = try await fetchText(URL(string: lrcURL)!)
            if !lyric.isEmpty { return NativeLyrics(lyric: lyric, tlyric: nil, rlyric: nil, lxlyric: nil) }
        }
        throw LXCatalogError.invalidResponse
    }

    // MARK: - Songlists

    /// Returns source-native recommended song lists.  This mirrors the
    /// `songList.getList()` calls in LX Mobile instead of turning a hot-search
    /// keyword into fake recommendations.
    static func recommendedSonglists(platform: LXCatalogPlatform, limit: Int = 30)
        async throws -> [LXPlaylistSummary] {
        guard platform != .aggregate else { throw LXCatalogError.unsupported }

        switch platform {
        case .kw:
            return (try? await recommendedKuwoSonglists(limit: limit)) ?? []
        case .kg:
            return (try? await recommendedKugouSonglists(limit: limit)) ?? []
        case .tx:
            return (try? await recommendedQQSonglists(limit: limit)) ?? []
        case .wy:
            let items = try await NeteaseAPI.personalizedPlaylists(limit: limit)
            return items.map {
                LXPlaylistSummary(id: String($0.id), name: $0.name, coverURL: $0.coverURL,
                                  playCount: $0.playCount, trackCount: $0.trackCount,
                                  description: $0.copywriter, author: $0.creator?.nickname,
                                  source: .wy)
            }
        case .mg:
            return (try? await recommendedMiguSonglists(limit: limit)) ?? []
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
    static func sortedSonglists(platform: LXCatalogPlatform, category: String,
                                page: Int = 1, limit: Int = 30) async throws -> [LXPlaylistSummary] {
        guard platform != .aggregate else { throw LXCatalogError.unsupported }
        switch platform {
        case .kw:
            let order = category == "最新" ? "new" : "hot"
            let result = try await recommendedKuwoSonglists(limit: limit, order: order, page: page)
            return result.isEmpty
                ? try await searchSonglists(category, platform: platform, page: page, limit: limit)
                : result
        case .kg:
            let sortID = category == "最新" ? "7" : "6"
            let result = try await kugouSonglists(sortID: sortID, page: page, limit: limit)
            return result.isEmpty
                ? try await searchSonglists(category, platform: platform, page: page, limit: limit)
                : result
        case .tx:
            let order = category == "最新" ? 2 : 5
            let result = try await recommendedQQSonglists(limit: limit, order: order, page: page)
            return result.isEmpty
                ? try await searchSonglists(category, platform: platform, page: page, limit: limit)
                : result
        case .wy:
            return try await searchSonglists(category, platform: platform, page: page, limit: limit)
        case .mg:
            // LX's current Migu adapter exposes a recommendation feed but no
            // independent hot/new sort endpoint. Keep both tabs on that real
            // feed instead of sending “最新” as a search keyword, which is
            // what produced malformed empty cards in the old implementation.
            let result = try await recommendedMiguSonglists(limit: limit, page: page)
            return result.isEmpty
                ? try await searchSonglists(category, platform: platform, page: page, limit: limit)
                : result
        case .sd:
            // 汽水没有歌单广场：最热 / 最新也用官方搜索的真实歌单，而不是场景。
            return try await searchQishuiSonglists(category, page: page, limit: limit)
        case .aggregate:
            throw LXCatalogError.unsupported
        }
    }

    /// 汽水没有公开的歌单广场，推荐页用场景电台，点进去就是这个场景的歌曲。
    private static func qishuiFeedPlaylists(limit: Int) async throws -> [LXPlaylistSummary] {
        let modes = try await QishuiCatalogService.feedModes()
        return modes.prefix(max(1, limit)).map {
            LXPlaylistSummary(id: "feed:\($0.id)", name: $0.name, coverURL: $0.coverURL,
                              playCount: 0, trackCount: 0, description: $0.group,
                              author: "汽水音乐", source: .sd)
        }
    }

    private static func recommendedKuwoSonglists(limit: Int, order: String = "hot",
                                                 page: Int = 1) async throws -> [LXPlaylistSummary] {
        var components = URLComponents(string: "https://wapi.kuwo.cn/api/pc/classify/playlist/getRcmPlayList")!
        components.queryItems = [
            URLQueryItem(name: "loginUid", value: "0"),
            URLQueryItem(name: "loginSid", value: "0"),
            URLQueryItem(name: "appUid", value: "76039576"),
            URLQueryItem(name: "pn", value: String(page)),
            URLQueryItem(name: "rn", value: String(limit)),
            // LX uses the source's textual sort id. Numeric values return an
            // HTTP 200 response with an empty data array.
            URLQueryItem(name: "order", value: order),
        ]
        let root = try await fetchObject(components.url!) as? [String: Any]
        let items = dictionaryArray(root, keys: ["data", "list", "rows", "playlist", "abslist"])
        return items.compactMap { item in
            guard let rawID = text(item["id"]) ?? text(item["playlistid"]) else { return nil }
            let id: String
            if let digest = text(item["digest"]), !digest.isEmpty {
                // LX keeps the digest because Kuwo playlist ids can resolve
                // through different detail adapters (digest 5/8/13).
                id = "digest-\(digest)__\(rawID)"
            } else {
                id = rawID
            }
            return LXPlaylistSummary(id: id,
                                      name: firstText(item["name"], item["title"], item["playlistname"]) ?? "",
                                      coverURL: kuwoImageURL(item["img"] ?? item["pic"] ?? item["cover"]),
                                     playCount: int(item["listencnt"]) ?? int(item["playcnt"]) ?? int(item["playCount"]) ?? 0,
                                     trackCount: int(item["total"]) ?? int(item["songnum"]) ?? int(item["song_count"]) ?? 0,
                                     description: firstText(item["desc"], item["intro"], item["description"]),
                                     author: firstText(item["uname"], item["nickname"], item["creator"]),
                                      source: .kw)
        }
    }

    private static func recommendedKugouSonglists(limit: Int) async throws -> [LXPlaylistSummary] {
        // The old recommendation endpoint now returns error 200101 for many
        // clients. LX Mobile's hot catalogue is stable and is the correct
        // source-native replacement for the KuGou home recommendation section.
        return try await kugouSonglists(sortID: "6", page: 1, limit: limit)
    }

    private static func kugouSonglists(sortID: String, page: Int,
                                       limit: Int) async throws -> [LXPlaylistSummary] {
        var components = URLComponents(string: "http://www2.kugou.kugou.com/yueku/v9/special/getSpecial")!
        components.queryItems = [
            URLQueryItem(name: "is_ajax", value: "1"),
            URLQueryItem(name: "cdn", value: "cdn"),
            URLQueryItem(name: "t", value: sortID),
            URLQueryItem(name: "c", value: ""),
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

    private static func recommendedQQSonglists(limit: Int, order: Int = 5,
                                               page: Int = 1) async throws -> [LXPlaylistSummary] {
        // Match LX Mobile's GET form. QQ accepts the same JSON envelope via
        // the `data` query item; posting the envelope returns HTTP 200 but an
        // empty playlist object on some regions.
        let request: [String: Any] = [
            "comm": ["cv": 1602, "ct": 20],
            "playlist": [
                "method": "get_playlist_by_tag",
                "param": ["id": 10000000, "sin": limit * max(0, page - 1), "size": limit, "order": order, "cur_page": page],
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

    private static func recommendedMiguSonglists(limit: Int, page: Int = 1) async throws -> [LXPlaylistSummary] {
        let url = URL(string: "https://app.c.nf.migu.cn/pc/bmw/page-data/playlist-square-recommend/v1.0?templateVersion=2&pageNo=\(page)")!
        let root = try await fetchObject(url, headers: ["Referer": "https://m.music.migu.cn/"]) as? [String: Any]
        let contents = dictionaryArray(root, keys: ["contents", "content", "list", "result", "data"])
        var output: [LXPlaylistSummary] = []
        var seen = Set<String>()

        func visit(_ item: [String: Any]) {
            let nested = dictionaryArray(item, keys: ["contents", "content", "items", "children"])
            if !nested.isEmpty {
                nested.forEach(visit)
            } else if text(item["resType"]) == "2021",
                      let id = firstText(item["resId"], item["contentId"]), seen.insert(id).inserted {
                output.append(LXPlaylistSummary(id: id,
                                                 name: firstText(item["txt"], item["name"], item["title"]) ?? "",
                                                 coverURL: firstText(item["img"], item["image"], item["cover"]), playCount: 0,
                                                 trackCount: int(item["contentCount"]) ?? 0,
                                                 description: firstText(item["txt2"], item["description"]), author: firstText(item["userName"], item["nickname"]), source: .mg))
            }
        }
        contents.forEach(visit)
        return Array(output.prefix(limit))
    }

    /// LX Search has two catalogue types: music and songlists. Songlists are
    /// intentionally not delegated to NetEase except for the WY adapter.
    static func searchSonglists(_ keyword: String, platform: LXCatalogPlatform,
                                page: Int = 1, limit: Int = 30) async throws -> [LXPlaylistSummary] {
        if platform == .aggregate {
            let results = await withTaskGroup(of: [LXPlaylistSummary].self,
                                              returning: [[LXPlaylistSummary]].self) { group in
                for item in LXCatalogPlatform.catalogueCases where item != .aggregate {
                    group.addTask {
                        (try? await searchSonglists(keyword, platform: item, page: page, limit: limit)) ?? []
                    }
                }
                var all: [[LXPlaylistSummary]] = []
                for await result in group { all.append(result) }
                return all
            }
            var seen = Set<String>()
            return results.flatMap { $0 }.filter {
                let author = $0.author?.lowercased() ?? ""
                return seen.insert("\($0.name.lowercased())|\(author)").inserted
            }
        }

        switch platform {
        case .kw: return try await searchKuwoSonglists(keyword, page: page, limit: limit)
        case .kg: return try await searchKugouSonglists(keyword, page: page, limit: limit)
        case .tx: return try await searchQQSonglists(keyword, page: page, limit: limit)
        case .wy: return try await searchNeteaseSonglists(keyword, page: page, limit: limit)
        case .mg: return try await searchMiguSonglists(keyword, page: page, limit: limit)
        case .sd: return try await searchQishuiSonglists(keyword, page: page, limit: limit)
        case .aggregate: throw LXCatalogError.unsupported
        }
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

    private static func searchNeteaseSonglists(_ keyword: String, page: Int, limit: Int) async throws -> [LXPlaylistSummary] {
        let result = try await NeteaseAPI.search(keyword, type: .playlists,
                                                 limit: limit, offset: max(0, page - 1) * limit)
        return (result.playlists ?? []).map {
            LXPlaylistSummary(id: String($0.id), name: $0.name, coverURL: $0.coverURL,
                              playCount: $0.playCount, trackCount: $0.trackCount,
                              description: $0.copywriter, author: $0.creator?.nickname, source: .wy)
        }
    }

    private static func searchKuwoSonglists(_ keyword: String, page: Int, limit: Int) async throws -> [LXPlaylistSummary] {
        var components = URLComponents(string: "https://search.kuwo.cn/r.s")!
        components.queryItems = [
            URLQueryItem(name: "all", value: keyword),
            URLQueryItem(name: "pn", value: String(max(0, page - 1))),
            URLQueryItem(name: "rn", value: String(limit)),
            URLQueryItem(name: "rformat", value: "json"),
            URLQueryItem(name: "encoding", value: "utf8"),
            URLQueryItem(name: "ft", value: "playlist"),
        ]
        let root = try await fetchObject(components.url!) as? [String: Any]
        let items = dictionaryArray(root, keys: ["abslist", "playlist", "list", "data"])
        return items.compactMap { item in
            guard let id = text(item["playlistid"]) ?? text(item["id"]) else { return nil }
            return LXPlaylistSummary(id: id,
                                      name: firstText(item["name"], item["title"], item["playlistname"]) ?? "",
                                      coverURL: kuwoImageURL(item["pic"] ?? item["img"] ?? item["cover"]),
                                     playCount: int(item["playcnt"]) ?? int(item["playCount"]) ?? 0,
                                     trackCount: int(item["songnum"]) ?? int(item["songcount"]) ?? 0,
                                     description: firstText(item["intro"], item["desc"], item["description"]),
                                     author: firstText(item["nickname"], item["uname"], item["creator"]), source: .kw)
        }
    }

    private static func searchKugouSonglists(_ keyword: String, page: Int, limit: Int) async throws -> [LXPlaylistSummary] {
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
        return items.compactMap { item in
            guard let id = int(item["specialid"]) else { return nil }
            return LXPlaylistSummary(id: "id_\(id)",
                                     name: firstText(item["specialname"], item["name"], item["title"]) ?? "",
                                     coverURL: normalizedImageURL(firstText(item["imgurl"], item["img"], item["cover"])),
                                     playCount: int(item["playcount"]) ?? int(item["playCount"]) ?? 0,
                                     trackCount: int(item["songcount"]) ?? int(item["songCount"]) ?? 0,
                                     description: firstText(item["intro"], item["desc"], item["description"]),
                                     author: firstText(item["nickname"], item["creator"]), source: .kg)
        }
    }

    /// QQ's songlist search through the same gateway the web player uses (search_type 3).
    private static func searchQQSonglistsMusicu(_ keyword: String, page: Int, limit: Int) async -> [LXPlaylistSummary] {
        let payload: [String: Any] = [
            "comm": ["ct": 19, "cv": 1859, "uin": "0"],
            "req": ["method": "DoSearchForQQMusicDesktop", "module": "music.search.SearchCgiService",
                    "param": ["grp": 1, "num_per_page": limit, "page_num": max(1, page), "query": keyword, "search_type": 3]]
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return [] }
        var request = URLRequest(url: URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg")!)
        // 这里走 URLSession.shared（带磁盘缓存），刷新时不能吃旧响应。
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpMethod = "POST"
        request.httpBody = body
        request.timeoutInterval = 20
        request.setValue("https://y.qq.com", forHTTPHeaderField: "Origin")
        request.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let req = root["req"] as? [String: Any],
              let payloadData = req["data"] as? [String: Any],
              let bodyObject = payloadData["body"] as? [String: Any],
              let songlist = bodyObject["songlist"] as? [String: Any],
              let items = songlist["list"] as? [[String: Any]] else { return [] }
        return items.compactMap { item in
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
    }

    private static func searchQQSonglists(_ keyword: String, page: Int, limit: Int) async throws -> [LXPlaylistSummary] {
        let limit = min(limit, 30)
        let modern = await searchQQSonglistsMusicu(keyword, page: page, limit: limit)
        if !modern.isEmpty { return modern }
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
        return items.compactMap { item in
            guard let id = text(item["dissid"]) else { return nil }
            return LXPlaylistSummary(id: id,
                                      name: firstText(item["dissname"], item["name"], item["title"]) ?? "",
                                      coverURL: normalizedImageURL(firstText(item["imgurl"], item["logo"], item["cover_url"])),
                                     playCount: int(item["listennum"]) ?? 0,
                                     trackCount: int(item["song_count"]) ?? 0,
                                     description: firstText(item["introduction"], item["desc"], item["description"]),
                                     author: firstText(item["creator"], item["nickname"]), source: .tx)
        }
    }

    private static func searchMiguSonglists(_ keyword: String, page: Int, limit: Int) async throws -> [LXPlaylistSummary] {
        let timestamp = String(Int(Date().timeIntervalSince1970 * 1000))
        let deviceID = "963B7AA0D21511ED807EE5846EC87D20"
        let signature = md5("\(keyword)6cdc72a439cef99a3418d2a78aa28c73yyapp2d16148780a1dcc7408e06336b98cfd50\(deviceID)\(timestamp)")
        var components = URLComponents(string: "https://jadeite.migu.cn/music_search/v3/search/searchAll")!
        components.queryItems = [
            URLQueryItem(name: "isCorrect", value: "1"),
            URLQueryItem(name: "isCopyright", value: "1"),
            URLQueryItem(name: "searchSwitch", value: "{\"song\":0,\"album\":0,\"singer\":0,\"tagSong\":0,\"mvSong\":0,\"bestShow\":0,\"songlist\":1,\"lyricSong\":0}"),
            URLQueryItem(name: "pageSize", value: String(limit)),
            URLQueryItem(name: "text", value: keyword),
            URLQueryItem(name: "pageNo", value: String(page)),
            URLQueryItem(name: "sort", value: "0"),
            URLQueryItem(name: "sid", value: "USS"),
        ]
        let root = try await fetchObject(components.url!, headers: [
            "uiVersion": "A_music_3.6.1", "deviceId": deviceID,
            "timestamp": timestamp, "sign": signature, "channel": "0146921",
        ]) as? [String: Any]
        let items = dictionaryArray(root, keys: ["result", "songListResultData", "songlist", "list", "data"])
        return items.compactMap { item in
            guard let id = text(item["id"]) else { return nil }
            return LXPlaylistSummary(id: id,
                                      name: firstText(item["name"], item["title"], item["listName"]) ?? "",
                                      coverURL: miguImageURL(firstText(item["musicListPicUrl"], item["img"], item["cover"])),
                                     playCount: int(item["playNum"]) ?? int(item["playCount"]) ?? 0,
                                     trackCount: int(item["musicNum"]) ?? int(item["songCount"]) ?? 0,
                                     description: firstText(item["description"], item["summary"]),
                                     author: firstText(item["userName"], item["nickname"]), source: .mg)
        }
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
    }

    /// A QQ dynamic-cover lookup failure pinned to the stage that
    /// failed, so the diagnostic log can tell "song detail rejected"
    /// apart from "album detail rejected" instead of one generic
    /// unrecognizable-response message.
    struct QQDynamicCoverLookupError: LocalizedError {
        let stage: String
        let code: Int?

        var errorDescription: String? {
            "QQ \(stage)查询失败" + (code.map { "（code \($0)）" } ?? "")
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
        var resolvedAlbumMid = firstText(albumMid)
        var songVSCount = 0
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
        let vs = qqVideoIDList(trackInfo["vs"])
        songVSCount = vs.count
        if vs.indices.contains(25) { portrait = vs[25] }
        if vs.indices.contains(10) { square = vs[10] }
        if resolvedAlbumMid == nil {
            let album = trackInfo["album"] as? [String: Any]
            resolvedAlbumMid = firstText(album?["mid"], album?["album_mid"], trackInfo["albummid"])
        }

        if includeAlbum, portrait == nil || square == nil {
            if resolvedAlbumMid == nil, songID > 0 {
                // The reverse lookup answers req code 103901 under the
                // anonymous profile (verified live 2026-12-13); treat
                // its failure as "album unknown", never as a lookup
                // failure that discards song-level results.
                resolvedAlbumMid = try? await qqAlbumMid(songID: songID)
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
                        portrait = firstText(basic["dynamicCoverVid"])
                            ?? qqHeadMediaVID(basic["headMediaList"])
                    }
                    if square == nil {
                        square = firstText(basic["headVideoVid"])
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

        return QQDynamicCoverVIDs(portraitVID: portrait, squareVID: square,
                                  albumMid: resolvedAlbumMid,
                                  songVSCount: songVSCount,
                                  albumChecked: albumChecked)
    }

    /// Resolves a dynamic-cover VID to a downloadable MP4 URL: the
    /// highest `filetype` tier that answered `code == 0` and fits
    /// `maxBytes` (tiers without a reported size are accepted and left
    /// to the download cap). Returns nil when no tier is usable; throws
    /// only when the lookup request itself fails.
    static func qqDynamicCoverURL(vid: String, maxBytes: Int64) async throws -> URL? {
        let data = try await qqMusicuData(
            module: "music.stream.MvUrlProxy", method: "GetMvUrls",
            param: ["vids": [vid], "request_type": 10003, "addrtype": 3, "format": 264],
            stage: "封面视频地址")
        guard let entry = data?[vid] as? [String: Any],
              let tiers = entry["mp4"] as? [[String: Any]] else { return nil }
        let usable = tiers
            .filter { int($0["code"]) == 0 }
            .sorted { (int($0["filetype"]) ?? 0) > (int($1["filetype"]) ?? 0) }
        for tier in usable {
            if let size = qqTierSize(tier), size > maxBytes { continue }
            guard let raw = qqURLText(tier["freeflow_url"], tier["url"], tier["comm_url"]),
                  let url = normalizedImageURL(raw).flatMap(URL.init(string:)) else { continue }
            return url
        }
        return nil
    }

    /// First usable URL string among `GetMvUrls` tier fields. The
    /// endpoint returns each address field as an array of strings
    /// (verified live 2026-12-13: `freeflow_url` is `["https://…"]`),
    /// which the generic `text` helper does not unwrap, so array
    /// elements are searched explicitly.
    private static func qqURLText(_ values: Any?...) -> String? {
        for value in values {
            if let string = text(value), !string.isEmpty { return string }
            if let array = value as? [Any] {
                for element in array {
                    if let string = text(element), !string.isEmpty { return string }
                }
            }
        }
        return nil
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
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw QQDynamicCoverLookupError(stage: stage, code: nil)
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
        return list.map { item in
            if let dict = item as? [String: Any] {
                return firstText(dict["vid"], dict["id"], dict["videoVid"])
            }
            return firstText(item)
        }
    }

    private static func qqHeadMediaVID(_ value: Any?) -> String? {
        guard let list = value as? [[String: Any]] else { return nil }
        for item in list {
            if let vid = firstText(item["vid"], item["id"]) { return vid }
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
        case .kw:
            let url = URL(string: "http://hotword.kuwo.cn/hotword.s?prod=kwplayer_ar_9.3.0.1&corp=kuwo&newver=2&vipver=9.3.0.1&source=kwplayer_ar_9.3.0.1_40.apk&p2p=1&notrace=0&uid=0&plat=kwplayer_ar&rformat=json&encoding=utf8&tabid=1")!
            let root = try await fetchObject(url) as? [String: Any]
            return (root?["tagvalue"] as? [[String: Any]])?.compactMap { text($0["key"]) } ?? []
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
        case .mg:
            let root = try await fetchObject(URL(string: "http://jadeite.migu.cn:7090/music_search/v3/search/hotword")!) as? [String: Any]
            let groups = (((root?["data"] as? [String: Any])?["hotwords"] as? [[String: Any]]) ?? [])
            return groups.flatMap { ($0["hotwordList"] as? [[String: Any]]) ?? [] }
                .filter { text($0["resourceType"]) == "song" }.compactMap { text($0["word"]) }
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
        case .kw:
            let parts = id.components(separatedBy: "__")
            let listID = parts.last ?? id
            let digest = parts.first?.hasPrefix("digest-") == true
                ? parts.first?.replacingOccurrences(of: "digest-", with: "")
                : nil

            // LX's Kuwo adapter has two detail families. Digest 8 uses the
            // playlist id directly; digest 5 (and old/unknown digest values)
            // first resolves the public node through qukudata. Sending the
            // original id directly makes those valid lists look malformed.
            let detailID: String
            if let digest, digest != "8" {
                var resolver = URLComponents(string: "https://qukudata.kuwo.cn/q.k")!
                resolver.queryItems = [
                    URLQueryItem(name: "op", value: "query"),
                    URLQueryItem(name: "cont", value: "ninfo"),
                    URLQueryItem(name: "node", value: listID),
                    URLQueryItem(name: "pn", value: "0"),
                    URLQueryItem(name: "rn", value: "1"),
                    URLQueryItem(name: "fmt", value: "json"),
                    URLQueryItem(name: "src", value: "mbox"),
                    URLQueryItem(name: "level", value: "2"),
                ]
                let resolverRoot = try await fetchObject(resolver.url!) as? [String: Any]
                let children = resolverRoot?["child"] as? [[String: Any]] ?? []
                guard let sourceID = text(children.first?["sourceid"]), !sourceID.isEmpty else {
                    throw LXCatalogError.invalidResponse
                }
                detailID = sourceID
            } else {
                detailID = listID
            }

            var components = URLComponents(string: "https://nplserver.kuwo.cn/pl.svc")!
            components.queryItems = [
                URLQueryItem(name: "op", value: "getlistinfo"),
                URLQueryItem(name: "pid", value: detailID),
                URLQueryItem(name: "pn", value: "0"),
                URLQueryItem(name: "rn", value: "1000"),
                URLQueryItem(name: "encode", value: "utf8"),
                URLQueryItem(name: "keyset", value: "pl2012"),
                URLQueryItem(name: "identity", value: "kuwo"),
                URLQueryItem(name: "pcmp4", value: "1"),
                URLQueryItem(name: "vipver", value: "MUSIC_9.0.5.0_W1"),
                URLQueryItem(name: "newver", value: "1"),
            ]
            let root = try await fetchObject(components.url!) as? [String: Any]
            guard text(root?["result"]) == nil || text(root?["result"]) == "ok" else {
                throw LXCatalogError.invalidResponse
            }
            let rawTracks = dictionaryArray(root, keys: ["musiclist", "songlist", "tracks", "list", "data"])
            guard !rawTracks.isEmpty else { throw LXCatalogError.invalidResponse }
            // Rows without a cover get one from Kuwo's picture service (same as the charts).
            let missing = rawTracks.compactMap { row -> String? in
                let hasPic = [row["albumpic"], row["web_albumpic_short"], row["MVPIC"], row["PICPATH"]].contains { !(text($0) ?? "").isEmpty }
                return hasPic ? nil : text(row["id"]) ?? text(row["songmid"])
            }
            let extraCovers = missing.isEmpty ? [:] : await kuwoCovers(ids: missing)
            let tracks = rawTracks.compactMap { row -> Track? in
                var item = row
                if let rid = text(row["id"]) ?? text(row["songmid"]), let cover = extraCovers[rid] { item["albumpic"] = cover }
                return track(from: item, source: .kw)
            }
            guard !tracks.isEmpty else { throw LXCatalogError.invalidResponse }
            return LXPlaylistDetail(id: id, name: text(root?["name"]) ?? text(root?["title"]) ?? "酷我歌单",
                                    coverURL: kuwoImageURL(root?["pic"]) ?? tracks.first?.album.picUrl, description: text(root?["intro"]),
                                    author: text(root?["uname"]), playCount: int(root?["playnum"]) ?? 0,
                                    tracks: tracks, source: .kw)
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
        case .mg:
            let url = URL(string: "https://app.c.nf.migu.cn/MIGUM3.0/resource/playlist/song/v2.0?pageNo=1&pageSize=1000&playlistId=\(id)")!
            let root = try await fetchObject(url, headers: ["Referer": "https://m.music.migu.cn/"]) as? [String: Any]
            let rawTracks = dictionaryArray(root, keys: ["songList", "songlist", "tracks", "list", "data"])
            guard !rawTracks.isEmpty else { throw LXCatalogError.invalidResponse }
            let tracks = rawTracks.compactMap { track(from: $0, source: .mg) }
            guard !tracks.isEmpty else { throw LXCatalogError.invalidResponse }
            let infoObject = try? await fetchObject(URL(string: "https://c.musicapp.migu.cn/MIGUM3.0/resource/playlist/v2.0?playlistId=\(id)")!, headers: ["Referer": "https://m.music.migu.cn/"])
            let info = (infoObject as? [String: Any])?["data"] as? [String: Any]
            return LXPlaylistDetail(id: id, name: text(info?["title"]) ?? "咪咕歌单",
                                    coverURL: normalizedImageURL(text((info?["imgItem"] as? [String: Any])?["img"])),
                                    description: text(info?["summary"]), author: text(info?["ownerName"]),
                                    playCount: int((info?["opNumItem"] as? [String: Any])?["playNum"]) ?? 0,
                                    tracks: tracks, source: .mg)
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

        switch source {
        case .kw:
            rawID = text(item["id"]) ?? text(item["songmid"])
            name = text(item["name"]) ?? text(item["SONGNAME"]) ?? ""
            artistText = text(item["artist"]) ?? text(item["ARTIST"])
            albumID = int(item["albumid"]) ?? int(item["ALBUMID"]) ?? 0
            albumName = text(item["album"]) ?? text(item["ALBUM"]) ?? ""
            durationValue = item["duration"] ?? item["DURATION"]
            albumImageURL = kuwoImageURL(item["albumpic"] ?? item["web_albumpic_short"]
                                         ?? item["MVPIC"] ?? item["PICPATH"])
            if let rawID { metadata["songmid"] = rawID; metadata["albumId"] = String(albumID) }
            addQualityMetadata(&metadata, from: item, source: source)
            if let albumImageURL { metadata["coverURL"] = albumImageURL }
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
            metadata["strMediaMid"] = text(nestedFile?["media_mid"]) ?? ""
            if metadata["strMediaMid"]?.isEmpty == true {
                metadata["strMediaMid"] = text(item["media_mid"]) ?? ""
            }
            metadata["albumMid"] = albumMid
            metadata["albumId"] = albumMid
            addQualityMetadata(&metadata, from: item, source: source)
            if let albumImageURL { metadata["coverURL"] = albumImageURL }
        case .mg:
            rawID = text(item["songId"]) ?? text(item["copyrightId"]) ?? text(item["contentId"])
            name = text(item["songName"]) ?? text(item["name"]) ?? ""
            artistText = text(item["singerName"]) ?? text(item["singerList"])
            albumID = int(item["albumId"]) ?? 0
            albumName = text(item["albumName"]) ?? text(item["album"]) ?? ""
            durationValue = item["duration"] ?? item["length"]
            albumImageURL = miguImageURL(text(item["img3"]) ?? text(item["img2"]) ?? text(item["img1"])
                                         ?? text(item["albumPicUrl"]) ?? text(item["cover"]))
            if let rawID { metadata["songmid"] = rawID }
            metadata["copyrightId"] = text(item["copyrightId"]) ?? ""
            for key in ["lrcUrl", "mrcUrl", "trcUrl"] {
                if let value = text(item[key]), !value.isEmpty { metadata[key] = value }
            }
            addQualityMetadata(&metadata, from: item, source: source)
            if let albumImageURL { metadata["coverURL"] = albumImageURL }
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
        return Track(id: numericID, name: name, artists: artists(from: artistText),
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
    /// Each platform's own chart list (QQ 巅峰榜, 酷狗 / 酷我 排行榜, 网易云 榜单). Ids are prefixed with `top:` so
    /// `playlistDetail` can tell them from ordinary playlists. Migu has no verified chart endpoint: returns [].
    static func officialToplists(platform: LXCatalogPlatform) async -> [LXPlaylistSummary] {
        switch platform {
        case .wy:
            let lists = (try? await NeteaseAPI.toplists()) ?? []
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
        case .kw:
            guard let root = try? await fetchObject(URL(string: "http://qukudata.kuwo.cn/q.k?op=query&cont=tree&node=2&pn=0&rn=1000&fmt=json&level=2")!) as? [String: Any],
                  let children = root["child"] as? [[String: Any]] else { return [] }
            return children.compactMap { item in
                guard let id = firstText(item["sourceid"]), !id.isEmpty, let name = firstText(item["disname"], item["name"]) else { return nil }
                return LXPlaylistSummary(id: "top:\(id)", name: name, coverURL: normalizedImageURL(text(item["pic"])),
                                         playCount: int(item["listen"]) ?? 0, trackCount: 0,
                                         description: text(item["info"]), author: nil, source: .kw)
            }
        case .sd:
            let charts = await QishuiCatalogService.charts()
            return charts.map {
                LXPlaylistSummary(id: "top:\($0.id)", name: $0.name, coverURL: $0.coverURL,
                                  playCount: 0, trackCount: 0, description: nil,
                                  author: nil, source: .sd)
            }
        case .mg:
            return await miguToplists()
        case .aggregate:
            return []
        }
    }

    private static let miguRankHeaders: [String: String] = [
        "appid": "h5", "channel": "014X031", "subchannel": "014X031",
        "platform": "H5", "ua": "Android_migu", "version": "6.8.8",
        "Referer": "https://music.migu.cn/",
    ]

    /// 咪咕官方排行榜列表（rank-index v2，失败回退 PC v1）。
    private static func miguToplists() async -> [LXPlaylistSummary] {
        let urls = [
            "https://app.u.nf.migu.cn/bmw/rank/rank-index/v2.0",
            "https://app.c.nf.migu.cn/pc/bmw/rank/rank-index/v1.0",
        ]
        for urlString in urls {
            guard let url = URL(string: urlString),
                  let root = try? await fetchObject(url, headers: miguRankHeaders) as? [String: Any] else { continue }
            var charts: [LXPlaylistSummary] = []
            var seen: Set<String> = []
            func collect(_ value: Any) {
                if let dict = value as? [String: Any] {
                    if let rankID = firstText(dict["rankId"], dict["rank_id"]),
                       let name = firstText(dict["rankName"], dict["rank_name"], dict["name"]),
                       !rankID.isEmpty, !name.isEmpty, seen.insert(rankID).inserted {
                        charts.append(LXPlaylistSummary(
                            id: "top:\(rankID)", name: name,
                            coverURL: normalizedImageURL(firstText(dict["imageUrl"], dict["img"], dict["pic"])),
                            playCount: 0, trackCount: 0,
                            description: firstText(dict["updateFrequency"], dict["description"]),
                            author: nil, source: .mg))
                    }
                    for child in dict.values { collect(child) }
                } else if let array = value as? [Any] {
                    for child in array { collect(child) }
                }
            }
            collect(root["data"] ?? root)
            if !charts.isEmpty { return charts }
        }
        return []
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
        case .kw:
            let url = URL(string: "http://kbangserver.kuwo.cn/ksong.s?from=pc&fmt=json&type=bang&data=content&id=\(id)&pn=0&rn=100&show_copyright_off=0&pcmp4=1&isbang=1&userid=0&httpsStatus=1&plat=web_www")!
            let root = try await fetchObject(url) as? [String: Any]
            let rows = root?["musiclist"] as? [[String: Any]] ?? []
            let covers = await kuwoCovers(ids: rows.compactMap { text($0["id"]) })
            let tracks: [Track] = rows.compactMap { row in
                var item = row
                if let seconds = text(row["song_duration"]) { item["duration"] = seconds }   // `duration` is the chart delta here
                if let id = text(row["id"]), let cover = covers[id] { item["albumpic"] = cover }
                return track(from: item, source: .kw)
            }
            guard !tracks.isEmpty else { throw LXCatalogError.invalidResponse }
            return LXPlaylistDetail(id: "top:\(id)", name: text(root?["name"]) ?? "酷我排行榜",
                                    coverURL: normalizedImageURL(firstText(root?["pic"], root?["v9_pic2"])),
                                    description: text(root?["info"]), author: nil, playCount: 0,
                                    tracks: tracks, source: .kw)
        case .sd:
            let chart = try await QishuiCatalogService.chartTracks(id: id, limit: 100)
            return LXPlaylistDetail(id: "top:\(id)", name: chart.name ?? "汽水榜单",
                                    coverURL: nil, description: nil, author: nil, playCount: 0,
                                    tracks: chart.tracks, source: .sd)
        case .mg:
            var tracks: [Track] = []
            var seen: Set<String> = []
            var chartName: String?
            for page in 1...2 {
                guard let url = URL(string: "https://app.c.nf.migu.cn/pc/bmw/rank/rank-info/v1.0?rankId=\(id)&pageNo=\(page)&pageSize=50"),
                      let root = try? await fetchObject(url, headers: miguRankHeaders) as? [String: Any] else { break }
                let data = root["data"] as? [String: Any] ?? [:]
                if chartName == nil {
                    chartName = firstText(data["rankName"], data["name"], root["rankName"])
                }
                let rows = (data["contents"] as? [[String: Any]])
                    ?? (data["list"] as? [[String: Any]]) ?? []
                for row in rows {
                    guard let track = miguChartTrack(row), seen.insert(track.playbackKey).inserted else { continue }
                    tracks.append(track)
                }
                if rows.count < 50 { break }
            }
            guard !tracks.isEmpty else { throw LXCatalogError.invalidResponse }
            return LXPlaylistDetail(id: "top:\(id)", name: chartName ?? "咪咕排行榜",
                                    coverURL: tracks.first?.album.picUrl, description: nil, author: nil,
                                    playCount: 0, tracks: tracks, source: .mg)
        case .wy, .aggregate:
            throw LXCatalogError.unsupported
        }
    }

    /// Maps one咪咕 rank-info row onto the mg search-row shape `track(from:)` eats.
    private static func miguChartTrack(_ row: [String: Any]) -> Track? {
        var item: [String: Any] = [:]
        item["songId"] = firstText(row["contentId"], row["resId"], row["songId"], row["id"])
        item["copyrightId"] = firstText(row["copyrightId"], row["contentId"])
        item["songName"] = firstText(row["name"], row["songName"], row["title"])
        let singerNames = (row["singers"] as? [[String: Any]] ?? [])
            .compactMap { firstText($0["name"], $0["singerName"]) }
        item["singerName"] = firstText(row["singerName"], row["singer"], row["artist"])
            ?? (singerNames.isEmpty ? nil : singerNames.joined(separator: " / "))
            ?? firstText((row["singer"] as? [String: Any])?["name"])
        let albumDict = row["album"] as? [String: Any]
        item["albumName"] = firstText(row["albumName"], albumDict?["name"], row["album"])
        item["albumId"] = firstText(row["albumId"], albumDict?["id"])
        item["img3"] = firstText(row["imageUrl"], row["img"], row["img3"], row["cover"], row["albumPicUrl"])
        item["duration"] = row["duration"] ?? row["length"]
        return track(from: item, source: .mg)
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

    /// Resolves a singer name to the platform's official artist id
    /// (QQ singermid / Kugou singerid). Other platforms have no name→id
    /// catalogue lookup here and return nil.
    static func resolveArtistID(source: LXCatalogPlatform, name: String) async -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        switch source {
        case .tx:
            let body = try? JSONSerialization.data(withJSONObject: [
                "comm": ["ct": 24, "cv": 0],
                "req": ["module": "music.search.SearchCgiService",
                        "method": "DoSearchForQQMusicDesktop",
                        "param": ["query": trimmed, "search_type": 1, "num_per_page": 10,
                                  "page_num": 1] as [String: Any]],
            ] as [String: Any])
            guard let root = try? await fetchObject(URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg")!,
                                                    method: "POST", body: body,
                                                    headers: ["Content-Type": "application/json",
                                                              "Referer": "https://y.qq.com/"]) as? [String: Any] else { return nil }
            let data = ((root["req"] as? [String: Any])?["data"] as? [String: Any]) ?? [:]
            let singer = (data["body"] as? [String: Any])?["singer"] as? [String: Any] ?? [:]
            let rows = (singer["list"] as? [[String: Any]])
                ?? (singer["item_singer"] as? [[String: Any]]) ?? []
            let candidates: [(mid: String, name: String)] = rows.compactMap { row in
                guard let mid = firstText(row["mid"], row["singerMID"], row["singer_mid"], row["singermid"]),
                      !mid.isEmpty else { return nil }
                return (mid, firstText(row["name"], row["singerName"], row["singer_name"]) ?? "")
            }
            if let exact = candidates.first(where: { $0.name == trimmed }) { return exact.mid }
            return candidates.first?.mid
        case .kg:
            let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? trimmed
            guard let url = URL(string: "http://msearchretry.kugou.com/api/v3/search/singer?keyword=\(encoded)&page=1&pagesize=10"),
                  let root = try? await fetchObject(url) as? [String: Any] else { return nil }
            let rows = ((root["data"] as? [String: Any])?["info"] as? [[String: Any]]) ?? []
            let candidates: [(id: String, name: String)] = rows.compactMap { row in
                guard let id = firstText(row["singerid"], row["singer_id"], row["id"]),
                      !id.isEmpty, id != "0" else { return nil }
                return (id, firstText(row["singername"], row["name"]) ?? "")
            }
            if let exact = candidates.first(where: { $0.name == trimmed }) { return exact.id }
            return candidates.first?.id
        default:
            return nil
        }
    }

    /// 新碟上架。QQ 走 musicu `NewAlbumServer.get_new_album_info`；其余平台
    /// 没有同等官方新碟接口，返回空（推荐页改用新歌速递分区）。
    static func newAlbums(platform: LXCatalogPlatform, limit: Int = 12) async -> [LXAlbumSummary] {
        guard platform == .tx else { return [] }
        let body = try? JSONSerialization.data(withJSONObject: [
            "comm": ["ct": 24, "cv": 0],
            "req": ["module": "newalbum.NewAlbumServer", "method": "get_new_album_info",
                    "param": ["area": 1, "num": max(1, limit), "sin": 0] as [String: Any]],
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

    /// 热门歌手（推荐页「推荐歌手」）。QQ 走 SingerListServer，酷狗走
    /// KugouAPI 的歌手列表网关；其余平台返回空，由页面从推荐歌曲派生。
    static func hotArtists(platform: LXCatalogPlatform, limit: Int = 12) async -> [LXArtistSummary] {
        switch platform {
        case .tx:
            let body = try? JSONSerialization.data(withJSONObject: [
                "comm": ["ct": 24, "cv": 0],
                "req": ["module": "music.musichallSinger.SingerListServer", "method": "GetSingerList",
                        "param": ["area": -100, "sex": -100, "genre": -100, "index": -100,
                                  "sin": 0, "cur_page": 1] as [String: Any]],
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
        case .kg:
            let cookie = await MainActor.run { KugouSessionStore.shared.cookie }
            let singers = (try? await KugouAPI.shared.hotSingers(cookie: cookie)) ?? []
            return Array(singers.prefix(max(1, limit))).map {
                LXArtistSummary(id: $0.id, name: $0.name, avatarURL: $0.avatarURL, source: .kg)
            }
        default:
            return []
        }
    }

    /// 「根据你喜爱的歌曲为你推荐」的 LX 版：以本地红心歌曲的歌手为种子，
    /// 用该平台官方搜索拉同歌手歌曲汇总（真实目录数据，不编造）。
    static func likedSimilarTracks(platform: LXCatalogPlatform, seeds: [Track], limit: Int = 12) async -> [Track] {
        var artistNames: [String] = []
        for seed in seeds {
            for artist in seed.artists where !artist.name.isEmpty && !artistNames.contains(artist.name) {
                artistNames.append(artist.name)
            }
            if artistNames.count >= 4 { break }
        }
        guard !artistNames.isEmpty else { return [] }
        let seedKeys = Set(seeds.map(\.playbackKey))
        var buckets: [[Track]] = []
        for name in artistNames.prefix(4) {
            let results = (try? await search(name, platform: platform, limit: 10)) ?? []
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
        return merged
    }

    /// Kuwo chart rows carry no cover; its picture service answers with the image URL for a song id. Fetched
    /// together, with a short overall deadline so a slow answer never holds the chart page back.
    private static func kuwoCovers(ids: [String]) async -> [String: String] {
        await withTaskGroup(of: (String, String)?.self) { group in
            for id in ids {
                group.addTask {
                    guard let url = URL(string: "https://artistpicserver.kuwo.cn/pic.web?corp=kuwo&type=rid_pic&pictype=500&size=500&rid=\(id)"),
                          let data = try? await fetchData(url),
                          let body = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                          body.hasPrefix("http") else { return nil }
                    return (id, body)
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                return ("", "")
            }
            var found: [String: String] = [:]
            for await item in group {
                guard let item else { continue }
                if item.0.isEmpty { group.cancelAll(); break }
                found[item.0] = item.1
                if found.count == ids.count { group.cancelAll(); break }
            }
            return found
        }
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

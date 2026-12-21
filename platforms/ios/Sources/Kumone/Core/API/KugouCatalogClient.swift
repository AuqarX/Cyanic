import Foundation
import Compression
import CryptoKit

/// 酷狗目录客户端（#131 聚合搜索第一期）。
///
/// 只做匿名目录能力：四类搜索、歌手歌曲/专辑、专辑曲目、
/// 歌单详情、KRC 逐字歌词、免费曲匿名直链。不带任何
/// 登录/账号/收藏同步逻辑；VIP 曲取流返回 nil，由上层
/// 跨平台匹配兜底。
///
/// 接口口径（2026-12-17 云端 curl 实测）：
/// - 单曲搜索先走 song_search_v2（LX 同款，带 singerid），
///   空分片时回退 msearch /api/v3/search/song（实测
///   total=480、三档 hash/pay_type 齐全）。
/// - 歌手/专辑/歌单搜索走 msearch(/retry) /api/v3/search/*。
/// - 歌手歌曲/专辑、专辑曲目、歌单曲目走 mobilecdnbj
///   /api/v3/{singer,album,special}/*（该域名 https 在
///   多个出口被断开，沿旧口径用 http）。
/// - 歌词走 lyrics.kugou.com search+download，KRC 解密
///   （krc1 头 + XOR + zlib）后转 YRC 逐字文本。
/// - 取流走 gateway 签名 v5 与 legacy tracker i/v2 两条
///   匿名路线；云端机房 IP 被回 20028「需要验证」，
///   真机住宅网络下免费曲可播（待真机复测）。
enum KugouCatalogClient {
    private static let browserUserAgent =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
        + "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
    private static let androidUserAgent =
        "Android15-1070-11083-46-0-DiscoveryDRADProtocol-wifi"

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 20
        return URLSession(configuration: configuration)
    }()

    // MARK: - 歌曲搜索

    static func searchSongs(keyword: String, page: Int, limit: Int)
        async throws -> (tracks: [Track], total: Int?) {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ([], nil) }
        let safePage = max(1, page)
        let safeLimit = max(1, limit)

        // 第一路线：song_search_v2（行内带 SingerId）。
        // 酷狗偶发把请求路由到回空 lists 的分片，故试
        // 多个无害变体；任一变体拿到合法信封即以其为准。
        let variants: [(scheme: String, clientVersion: String, platform: String)] = [
            ("https", "", "WebFilter"),
            ("http", "11089", "WebFilter"),
            ("http", "11409", "AndroidFilter"),
            ("https", "11089", "WebFilter"),
        ]
        var sawValidEnvelope = false
        var sawOutOfRange = false
        for variant in variants {
            if Task.isCancelled { throw CancellationError() }
            var components = URLComponents(
                string: "\(variant.scheme)://songsearch.kugou.com/song_search_v2")!
            components.queryItems = [
                URLQueryItem(name: "keyword", value: trimmed),
                URLQueryItem(name: "page", value: String(safePage)),
                URLQueryItem(name: "pagesize", value: String(safeLimit)),
                URLQueryItem(name: "userid", value: "0"),
                URLQueryItem(name: "clientver", value: variant.clientVersion),
                URLQueryItem(name: "platform", value: variant.platform),
                URLQueryItem(name: "filter", value: "2"),
                URLQueryItem(name: "iscorrection", value: "1"),
                URLQueryItem(name: "privilege_filter", value: "0"),
                URLQueryItem(name: "area_code", value: "1"),
            ]
            guard let url = components.url,
                  let root = try? await fetchObject(url) as? [String: Any] else { continue }
            if int(root["error_code"]) == 149 { sawOutOfRange = true }
            guard int(root["error_code"]) == 0,
                  let data = root["data"] as? [String: Any] else { continue }
            sawValidEnvelope = true
            let rootItems = dictionaryArray(data, keys: ["lists", "list", "data"])
            let groupedItems = rootItems.flatMap { item -> [[String: Any]] in
                dictionaryArray(item["Grp"], keys: ["list", "data"])
            }
            let tracks = deduplicatedTracks(from: rootItems + groupedItems)
            if !tracks.isEmpty {
                let total = firstInt(data["total"], data["totalCount"], data["total_count"])
                return (tracks, (total ?? 0) > 0 ? total : nil)
            }
        }
        if sawOutOfRange || (sawValidEnvelope && safePage > 1) {
            return ([], nil)
        }

        // 第二路线：msearch 歌曲搜索（小写键口径）。
        for host in ["msearch.kugou.com", "msearchretry.kugou.com"] {
            if Task.isCancelled { throw CancellationError() }
            var components = URLComponents(string: "https://\(host)/api/v3/search/song")!
            components.queryItems = [
                URLQueryItem(name: "keyword", value: trimmed),
                URLQueryItem(name: "page", value: String(safePage)),
                URLQueryItem(name: "pagesize", value: String(safeLimit)),
                URLQueryItem(name: "version", value: "9108"),
                URLQueryItem(name: "plat", value: "0"),
                URLQueryItem(name: "area_code", value: "1"),
                URLQueryItem(name: "with_res_tag", value: "1"),
                URLQueryItem(name: "iscorrection", value: "1"),
                URLQueryItem(name: "highlight", value: "em"),
                URLQueryItem(name: "sver", value: "2"),
            ]
            guard let url = components.url,
                  let root = try? await fetchObject(url) as? [String: Any],
                  let data = root["data"] as? [String: Any] else { continue }
            let rows = dictionaryArray(data, keys: ["info", "list", "data"])
            let tracks = deduplicatedTracks(from: rows)
            let total = firstInt(data["total"], data["totalCount"], data["total_count"])
            if !tracks.isEmpty {
                return (tracks, (total ?? 0) > 0 ? total : nil)
            }
            // 行非空却全映射失败：换下一主机，不冒充无结果。
            if !rows.isEmpty { continue }
            // 合法信封且本页真空：翻页视为耗尽，首屏视为
            // 真无结果（msearch 无空分片抖动），都正常返回。
            return ([], (total ?? 0) > 0 ? total : nil)
        }
        throw LXCatalogError.invalidResponse
    }

    // MARK: - 歌手搜索

    static func searchArtists(keyword: String, limit: Int) async throws -> [LXCatalogService.LXArtistSummary] {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        var fetchedAny = false
        for host in ["msearchretry.kugou.com", "msearch.kugou.com"] {
            var components = URLComponents(string: "https://\(host)/api/v3/search/singer")!
            components.queryItems = [
                URLQueryItem(name: "keyword", value: trimmed),
                URLQueryItem(name: "page", value: "1"),
                URLQueryItem(name: "pagesize", value: String(max(1, limit))),
            ]
            guard let url = components.url else { continue }
            let root: [String: Any]
            do {
                guard let fetched = try await fetchObject(url) as? [String: Any] else { continue }
                root = fetched
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as URLError where error.code == .cancelled {
                throw CancellationError()
            } catch { continue }
            fetchedAny = true
            // 实测响应形状：data 直接是数组 [{singername, singerid}]，
            // 无头像字段；头像逐个走 singer/info 补。
            let rows = dictionaryArray(root["data"], keys: ["info", "list", "data"])
            var seen = Set<String>()
            let parsed: [LXCatalogService.LXArtistSummary] = rows.compactMap { row -> LXCatalogService.LXArtistSummary? in
                guard let id = firstText(row["singerid"], row["singer_id"], row["id"]),
                      !id.isEmpty, id != "0", seen.insert(id).inserted else { return nil }
                return LXCatalogService.LXArtistSummary(
                    id: id,
                    name: stripHighlightTags(
                        firstText(row["singername"], row["name"], row["singer_name"]))
                        ?? "酷狗歌手",
                    avatarURL: kugouImageURL(row),
                    source: .kg)
            }
            if parsed.isEmpty { continue }
            return await singerAvatars(parsed)
        }
        if fetchedAny { return [] }
        throw LXCatalogError.unavailable
    }

    // MARK: - 专辑搜索

    static func searchAlbums(keyword: String, page: Int, limit: Int)
        async throws -> (albums: [LXCatalogService.LXArtistAlbum], total: Int?) {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ([], nil) }
        var fetchedAny = false
        for host in ["msearch.kugou.com", "msearchretry.kugou.com"] {
            var components = URLComponents(string: "https://\(host)/api/v3/search/album")!
            components.queryItems = [
                URLQueryItem(name: "version", value: "9108"),
                URLQueryItem(name: "iscorrection", value: "1"),
                URLQueryItem(name: "highlight", value: "em"),
                URLQueryItem(name: "plat", value: "0"),
                URLQueryItem(name: "keyword", value: trimmed),
                URLQueryItem(name: "pagesize", value: String(max(1, limit))),
                URLQueryItem(name: "page", value: String(max(1, page))),
                URLQueryItem(name: "sver", value: "2"),
                URLQueryItem(name: "with_res_tag", value: "1"),
            ]
            guard let url = components.url else { continue }
            let root: [String: Any]
            do {
                guard let fetched = try await fetchObject(url) as? [String: Any] else { continue }
                root = fetched
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as URLError where error.code == .cancelled {
                throw CancellationError()
            } catch { continue }
            fetchedAny = true
            let rows = dictionaryArray(root["data"], keys: ["info", "list", "data"])
            let albums: [LXCatalogService.LXArtistAlbum] = rows.compactMap { row -> LXCatalogService.LXArtistAlbum? in
                kugouAlbum(from: row)
            }
            if albums.isEmpty { continue }
            let data = root["data"] as? [String: Any]
            let total = firstInt(data?["total"], root["total"], data?["totalCount"])
            return (albums, (total ?? 0) > 0 ? total : nil)
        }
        if fetchedAny { return ([], nil) }
        throw LXCatalogError.unavailable
    }

    // MARK: - 歌单搜索

    static func searchSonglists(keyword: String, page: Int, limit: Int)
        async throws -> (playlists: [LXPlaylistSummary], total: Int?) {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ([], nil) }
        var components = URLComponents(
            string: "http://msearchretry.kugou.com/api/v3/search/special")!
        components.queryItems = [
            URLQueryItem(name: "keyword", value: trimmed),
            URLQueryItem(name: "page", value: String(max(1, page))),
            URLQueryItem(name: "pagesize", value: String(max(1, limit))),
            URLQueryItem(name: "showtype", value: "10"),
            URLQueryItem(name: "filter", value: "0"),
            URLQueryItem(name: "version", value: "7910"),
            URLQueryItem(name: "sver", value: "2"),
        ]
        guard let url = components.url else { throw LXCatalogError.invalidResponse }
        let root = try await fetchObject(url) as? [String: Any]
        guard let root else { throw LXCatalogError.invalidResponse }
        let items = dictionaryArray(root, keys: ["info", "special_list", "list", "data"])
        let playlists: [LXPlaylistSummary] = items.compactMap { item -> LXPlaylistSummary? in
            guard let id = int(item["specialid"]) else { return nil }
            return LXPlaylistSummary(
                id: "id_\(id)",
                name: stripHighlightTags(
                    firstText(item["specialname"], item["name"], item["title"])) ?? "",
                coverURL: normalizedImageURL(
                    firstText(item["imgurl"], item["img"], item["cover"])),
                playCount: int(item["playcount"]) ?? int(item["playCount"]) ?? 0,
                trackCount: int(item["songcount"]) ?? int(item["songCount"]) ?? 0,
                description: firstText(item["intro"], item["desc"], item["description"]),
                author: firstText(item["nickname"], item["creator"]),
                source: .kg)
        }
        let data = root["data"] as? [String: Any]
        let total = firstInt(data?["total"], root["total"], data?["totalCount"])
        return (playlists, (total ?? 0) > 0 ? total : nil)
    }

    // MARK: - 歌手歌曲 / 专辑

    static func artistSongs(artistID: String, page: Int, limit: Int)
        async throws -> (tracks: [Track], total: Int?, rawCount: Int) {
        let id = artistID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let numericID = Int(id), numericID > 0 else {
            throw LXCatalogError.invalidResponse
        }
        let safePage = max(1, page)
        let pageSize = min(max(1, limit), 100)
        var components = URLComponents(
            string: "http://mobilecdnbj.kugou.com/api/v3/singer/song")!
        components.queryItems = [
            URLQueryItem(name: "singerid", value: String(numericID)),
            URLQueryItem(name: "page", value: String(safePage)),
            URLQueryItem(name: "pagesize", value: String(pageSize)),
            URLQueryItem(name: "sorttype", value: "2"),
            URLQueryItem(name: "version", value: "9108"),
            URLQueryItem(name: "identity", value: "3"),
            URLQueryItem(name: "plat", value: "0"),
            URLQueryItem(name: "area_code", value: "1"),
            URLQueryItem(name: "with_res_tag", value: "1"),
        ]
        guard let url = components.url else { throw LXCatalogError.invalidResponse }
        let root = try await fetchObject(url) as? [String: Any]
        guard let root, let data = root["data"] as? [String: Any] else {
            throw LXCatalogError.invalidResponse
        }
        let rows = (data["info"] as? [[String: Any]]) ?? []
        let tracks: [Track] = rows.compactMap { row -> Track? in
            track(from: row, singerID: id)
        }
        // singer/song 的 total 是 10000 封顶哨兵（实测
        // 周杰伦回 10000、真实 1905），不可作官方总量；
        // 总量取 singer/info 的 songcount，哨兵之外的
        // 分页 total 作兜底。耗尽以空页/不足页判定。
        var total: Int?
        if safePage == 1 {
            total = await singerCounts(numericID: numericID)?.songs
        }
        if total == nil,
           let rawTotal = firstInt(data["total"], data["totalCount"], data["total_count"],
                                   root["total"], root["totalCount"]),
           rawTotal > 0, rawTotal < 10000 {
            total = rawTotal
        }
        return (tracks, total, rows.count)
    }

    static func artistAlbums(artistID: String, page: Int, limit: Int)
        async -> (albums: [LXCatalogService.LXArtistAlbum], total: Int?, rawCount: Int) {
        let id = artistID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let numericID = Int(id), numericID > 0 else { return ([], nil, 0) }
        let safePage = max(1, page)
        let pageSize = min(max(1, limit), 100)
        var components = URLComponents(
            string: "http://mobilecdnbj.kugou.com/api/v3/singer/album")!
        components.queryItems = [
            URLQueryItem(name: "singerid", value: String(numericID)),
            URLQueryItem(name: "page", value: String(safePage)),
            URLQueryItem(name: "pagesize", value: String(pageSize)),
            URLQueryItem(name: "category", value: "1"),
            URLQueryItem(name: "version", value: "9108"),
            URLQueryItem(name: "plat", value: "0"),
            URLQueryItem(name: "area_code", value: "1"),
            URLQueryItem(name: "show_album_tag", value: "0"),
        ]
        guard let url = components.url,
              let root = try? await fetchObject(url) as? [String: Any],
              let data = root["data"] as? [String: Any] else { return ([], nil, 0) }
        let rows = (data["info"] as? [[String: Any]]) ?? []
        let albums: [LXCatalogService.LXArtistAlbum] = rows.compactMap { row -> LXCatalogService.LXArtistAlbum? in
            kugouAlbum(from: row)
        }
        var total: Int?
        if safePage == 1 {
            total = await singerCounts(numericID: numericID)?.albums
        }
        if total == nil {
            total = firstInt(data["total"], data["totalCount"], data["total_count"],
                             root["total"], root["totalCount"])
        }
        return (albums, (total ?? 0) > 0 ? total : nil, rows.count)
    }

    // MARK: - 专辑曲目 / 歌单详情

    static func albumTracks(albumID: String) async throws -> [Track] {
        let id = albumID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let numericID = Int(id), numericID > 0 else {
            throw LXCatalogError.invalidResponse
        }
        let pageSize = 100
        var tracks: [Track] = []
        var rawFetched = 0
        var total = Int.max
        var page = 1
        while page <= 50, rawFetched < total {
            if Task.isCancelled { throw CancellationError() }
            var components = URLComponents(
                string: "http://mobilecdnbj.kugou.com/api/v3/album/song")!
            components.queryItems = [
                URLQueryItem(name: "albumid", value: String(numericID)),
                URLQueryItem(name: "page", value: String(page)),
                URLQueryItem(name: "pagesize", value: String(pageSize)),
                URLQueryItem(name: "version", value: "9108"),
                URLQueryItem(name: "plat", value: "0"),
                URLQueryItem(name: "area_code", value: "1"),
                URLQueryItem(name: "with_res_tag", value: "1"),
            ]
            guard let url = components.url else { throw LXCatalogError.invalidResponse }
            let root = try await fetchObject(url) as? [String: Any]
            guard let root, let data = root["data"] as? [String: Any] else {
                throw LXCatalogError.invalidResponse
            }
            if let reported = int(data["total"]), reported > 0 { total = reported }
            let rows = (data["info"] as? [[String: Any]]) ?? []
            if rows.isEmpty { break }
            rawFetched += rows.count
            tracks += rows.compactMap { row -> Track? in track(from: row, singerID: nil) }
            if rows.count < pageSize { break }
            page += 1
        }
        guard !tracks.isEmpty else { throw LXCatalogError.invalidResponse }
        return tracks
    }

    static func playlistTracks(id: String) async throws -> LXPlaylistDetail {
        let cleanID = id.replacingOccurrences(of: "id_", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let numericID = Int(cleanID), numericID > 0 else {
            throw LXCatalogError.invalidResponse
        }

        // 歌单元信息（special/info）尽力而为：失败不挡曲目。
        var name = "酷狗歌单"
        var coverURL: String?
        var description: String?
        var author: String?
        var playCount = 0
        var infoComponents = URLComponents(
            string: "http://mobilecdnbj.kugou.com/api/v3/special/info")!
        infoComponents.queryItems = [URLQueryItem(name: "specialid", value: String(numericID))]
        if let infoURL = infoComponents.url,
           let infoRoot = try? await fetchObject(infoURL) as? [String: Any],
           let info = infoRoot["data"] as? [String: Any] {
            name = firstText(info["specialname"], info["name"]) ?? name
            coverURL = normalizedImageURL(firstText(info["imgurl"], info["img"], info["cover"]))
            description = firstText(info["intro"], info["description"])
            author = firstText(info["nickname"], info["creator"])
            playCount = int(info["playcount"]) ?? 0
        }

        let pageSize = 100
        var tracks: [Track] = []
        var rawFetched = 0
        var total = Int.max
        var page = 1
        while page <= 50, rawFetched < total {
            if Task.isCancelled { throw CancellationError() }
            var components = URLComponents(
                string: "http://mobilecdnbj.kugou.com/api/v3/special/song")!
            components.queryItems = [
                URLQueryItem(name: "specialid", value: String(numericID)),
                URLQueryItem(name: "page", value: String(page)),
                URLQueryItem(name: "pagesize", value: String(pageSize)),
                URLQueryItem(name: "version", value: "9108"),
                URLQueryItem(name: "plat", value: "0"),
                URLQueryItem(name: "area_code", value: "1"),
                URLQueryItem(name: "with_res_tag", value: "1"),
            ]
            guard let url = components.url else { throw LXCatalogError.invalidResponse }
            let root = try await fetchObject(url) as? [String: Any]
            guard let root, let data = root["data"] as? [String: Any] else {
                throw LXCatalogError.invalidResponse
            }
            if let reported = int(data["total"]), reported > 0 { total = reported }
            let rows = (data["info"] as? [[String: Any]]) ?? []
            if rows.isEmpty { break }
            rawFetched += rows.count
            tracks += rows.compactMap { row -> Track? in track(from: row, singerID: nil) }
            if rows.count < pageSize { break }
            page += 1
        }
        guard !tracks.isEmpty else { throw LXCatalogError.invalidResponse }
        if coverURL == nil { coverURL = tracks.first?.album.picUrl }
        return LXPlaylistDetail(id: id, name: name, coverURL: coverURL,
                                description: description, author: author,
                                playCount: playCount, tracks: tracks, source: .kg)
    }

    // MARK: - 逐字歌词（KRC → YRC）

    /// 返回 YRC 逐字文本与逐行 LRC。KRC 转换不了时
    /// wordLyric=nil、lineLyric 给逐行 LRC；候选确
    /// 无歌词时双 nil。网络/下载硬失败上抛（上层
    /// 记 .failed，不冒充无歌词，build131 复核 P1-8）。
    static func lyricKRC(hash: String, durationMS: Int)
        async throws -> (wordLyric: String?, lineLyric: String?) {
        let normalizedHash = hash.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !normalizedHash.isEmpty else { return (nil, nil) }

        var searchComponents = URLComponents(string: "https://lyrics.kugou.com/search")!
        searchComponents.queryItems = [
            URLQueryItem(name: "ver", value: "1"),
            URLQueryItem(name: "man", value: "yes"),
            URLQueryItem(name: "client", value: "pc"),
            URLQueryItem(name: "hash", value: normalizedHash),
            URLQueryItem(name: "timelength", value: String(max(0, durationMS) / 1000)),
            URLQueryItem(name: "lrctxt", value: "1"),
        ]
        guard let searchURL = searchComponents.url else {
            throw LXCatalogError.invalidResponse
        }
        let search: [String: Any]
        do {
            guard let fetched = try await fetchObject(searchURL) as? [String: Any] else {
                throw LXCatalogError.invalidResponse
            }
            search = fetched
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw LXCatalogError.unavailable
        }
        guard let candidates = search["candidates"] as? [[String: Any]],
              !candidates.isEmpty else { return (nil, nil) }

        // 候选挑选：带 id+accesskey 者中，优先 krctype==1
        //（逐字），再按与目标时长的接近度。候选 duration
        // 多为毫秒，个别为秒，按量级归一。
        let usable: [(id: String, accessKey: String, isKRC: Bool, diffMS: Int)] =
            candidates.compactMap { candidate -> (id: String, accessKey: String, isKRC: Bool, diffMS: Int)? in
                guard let id = text(candidate["id"]),
                      let accessKey = text(candidate["accesskey"]),
                      !id.isEmpty, !accessKey.isEmpty else { return nil }
                let rawDuration = int(candidate["duration"]) ?? 0
                let candidateMS = rawDuration > 10000 ? rawDuration : rawDuration * 1000
                let diff = durationMS > 0 ? abs(candidateMS - durationMS) : 0
                return (id, accessKey, int(candidate["krctype"]) == 1, diff)
            }
        guard let best = usable.sorted(by: { lhs, rhs -> Bool in
            if lhs.isKRC != rhs.isKRC { return lhs.isKRC }
            return lhs.diffMS < rhs.diffMS
        }).first else { return (nil, nil) }

        // krctype 判定小改：fmt 按 krctype 选，但下载后以
        // krc1 魔数实证内容类型，不盲信 krctype/contenttype
        //（个别候选标 krc 实际回 LRC 文本，反之亦然）。
        if let decoded = try await downloadLyric(id: best.id, accessKey: best.accessKey,
                                                 format: best.isKRC ? "krc" : "lrc") {
            switch decoded {
            case .krc(let raw):
                let lines = parseKRCLines(raw)
                return (convertToYRC(lines), convertToLRC(lines))
            case .lrc(let text):
                return (nil, text)
            }
        }
        // 首选格式下载失败时换另一格式兜底一次。
        if let decoded = try await downloadLyric(id: best.id, accessKey: best.accessKey,
                                                 format: best.isKRC ? "lrc" : "krc") {
            switch decoded {
            case .krc(let raw):
                let lines = parseKRCLines(raw)
                return (convertToYRC(lines), convertToLRC(lines))
            case .lrc(let text):
                return (nil, text)
            }
        }
        return (nil, nil)
    }

    private enum DownloadedLyric {
        case krc(String)
        case lrc(String)
    }

    private static func downloadLyric(id: String, accessKey: String,
                                      format: String) async throws -> DownloadedLyric? {
        var components = URLComponents(string: "https://lyrics.kugou.com/download")!
        components.queryItems = [
            URLQueryItem(name: "ver", value: "1"),
            URLQueryItem(name: "client", value: "pc"),
            URLQueryItem(name: "id", value: id),
            URLQueryItem(name: "accesskey", value: accessKey),
            URLQueryItem(name: "fmt", value: format),
            URLQueryItem(name: "charset", value: "utf8"),
        ]
        guard let url = components.url else {
            throw LXCatalogError.invalidResponse
        }
        let result: [String: Any]
        do {
            guard let fetched = try await fetchObject(url) as? [String: Any] else {
                throw LXCatalogError.invalidResponse
            }
            result = fetched
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw LXCatalogError.unavailable
        }
        guard let content = text(result["content"]),
              let contentData = Data(base64Encoded: content,
                                     options: .ignoreUnknownCharacters),
              !contentData.isEmpty else { return nil }
        // KRC 容器以 "krc1" 魔数开头；其余按 UTF-8 LRC 文本处理。
        let magic: [UInt8] = [0x6b, 0x72, 0x63, 0x31]
        if contentData.count > 4, Array(contentData.prefix(4)) == magic {
            // KRC 公开解密算法的固定 XOR 掩码（算法常量，非凭证）。
            let mask: [UInt8] = [0x40, 0x47, 0x61, 0x77, 0x5e, 0x32, 0x74, 0x47,
                                 0x51, 0x36, 0x31, 0x2d, 0xce, 0xd2, 0x6e, 0x69]
            var encrypted = Array(contentData.dropFirst(4))
            for index in encrypted.indices { encrypted[index] ^= mask[index % mask.count] }
            guard let inflated = inflateZlib(Data(encrypted)),
                  let raw = String(data: inflated, encoding: .utf8),
                  !raw.isEmpty else { return nil }
            return .krc(raw)
        }
        guard let lyric = String(data: contentData, encoding: .utf8),
              !lyric.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return .lrc(lyric)
    }

    private struct KRCLine {
        let startMS: Int
        let durationMS: Int
        let syllables: [(offsetMS: Int, durationMS: Int, text: String)]
        let plainText: String
    }

    /// 解析 KRC 明文：`[行起始,行时长]<偏移,时长,0>字…`。
    /// 元信息行（[ti:…]、[language:…] 等）无数字行头，跳过。
    private static func parseKRCLines(_ raw: String) -> [KRCLine] {
        var output: [KRCLine] = []
        for rawLine in raw.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.first == "[",
                  let closing = line.firstIndex(of: "]") else { continue }
            let header = line[line.index(after: line.startIndex)..<closing]
                .split(separator: ",", omittingEmptySubsequences: false)
            guard header.count >= 2,
                  let startMS = Int(header[0].trimmingCharacters(in: .whitespaces)),
                  let durationMS = Int(header[1].trimmingCharacters(in: .whitespaces))
            else { continue }
            let content = String(line[line.index(after: closing)...])
            var syllables: [(offsetMS: Int, durationMS: Int, text: String)] = []
            var plain = ""
            var cursor = content.startIndex
            var pendingPrefix = ""
            while cursor < content.endIndex {
                if content[cursor] == "<",
                   let tagEnd = content[cursor...].firstIndex(of: ">") {
                    let tag = content[content.index(after: cursor)..<tagEnd]
                        .split(separator: ",", omittingEmptySubsequences: false)
                    let textStart = content.index(after: tagEnd)
                    let nextTag = content[textStart...].firstIndex(of: "<")
                        ?? content.endIndex
                    let segment = String(content[textStart..<nextTag])
                    if tag.count >= 2,
                       let offset = Int(tag[0].trimmingCharacters(in: .whitespaces)),
                       let syllableDuration = Int(tag[1].trimmingCharacters(in: .whitespaces)) {
                        syllables.append((offset, syllableDuration, pendingPrefix + segment))
                        pendingPrefix = ""
                    } else {
                        pendingPrefix += segment
                    }
                    plain += segment
                    cursor = nextTag
                } else {
                    // 首个字标签前的裸文本：并入首字（无标签时作整行文本）。
                    let nextTag = content[cursor...].firstIndex(of: "<") ?? content.endIndex
                    let segment = String(content[cursor..<nextTag])
                    pendingPrefix += segment
                    plain += segment
                    cursor = nextTag
                }
            }
            if !pendingPrefix.isEmpty, !syllables.isEmpty {
                let last = syllables[syllables.count - 1]
                syllables[syllables.count - 1] =
                    (last.offsetMS, last.durationMS, last.text + pendingPrefix)
            }
            // 字时长为 0 时按下一字偏移推导，末字用行尾推导。
            var fixed: [(offsetMS: Int, durationMS: Int, text: String)] = []
            for (index, syllable) in syllables.enumerated() {
                var duration = syllable.durationMS
                if duration <= 0 {
                    if index + 1 < syllables.count {
                        duration = max(0, syllables[index + 1].offsetMS - syllable.offsetMS)
                    } else {
                        duration = max(0, durationMS - syllable.offsetMS)
                    }
                }
                if !syllable.text.isEmpty {
                    fixed.append((syllable.offsetMS, duration, syllable.text))
                }
            }
            let trimmedPlain = plain.trimmingCharacters(in: .whitespaces)
            guard !fixed.isEmpty || !trimmedPlain.isEmpty else { continue }
            output.append(KRCLine(startMS: startMS, durationMS: durationMS,
                                  syllables: fixed, plainText: trimmedPlain))
        }
        return output
    }

    /// KRC → YRC：`[行起始,行时长](字起始,字时长,0)字…`，
    /// 字起始 = 行起始 + KRC 偏移（YRC 用绝对毫秒）。
    /// 无任何逐字行时返回 nil（转换不了）。
    private static func convertToYRC(_ lines: [KRCLine]) -> String? {
        var output: [String] = []
        var hasSyllables = false
        for line in lines {
            if line.syllables.isEmpty {
                output.append("[\(line.startMS),\(line.durationMS)]\(line.plainText)")
                continue
            }
            hasSyllables = true
            var rendered = "[\(line.startMS),\(line.durationMS)]"
            for syllable in line.syllables {
                rendered += "(\(line.startMS + syllable.offsetMS),\(syllable.durationMS),0)"
                rendered += syllable.text
            }
            output.append(rendered)
        }
        guard hasSyllables, !output.isEmpty else { return nil }
        return output.joined(separator: "\n")
    }

    private static func convertToLRC(_ lines: [KRCLine]) -> String? {
        let output: [String] = lines.compactMap { line -> String? in
            guard !line.plainText.isEmpty else { return nil }
            let minutes = line.startMS / 60_000
            let seconds = Double(line.startMS % 60_000) / 1000
            return String(format: "[%02d:%05.2f] %@", minutes, seconds, line.plainText)
        }
        return output.isEmpty ? nil : output.joined(separator: "\n")
    }

    // MARK: - 匿名取流

    /// 免费曲匿名直链；VIP/失败返回 nil 走上层跨匹配。
    /// quality 为 LX 档位 token（128k/320k/flac），按
    /// 响应实际码率如实标注，取不到时用请求档位。
    static func playURL(hash: String, albumID: String?, albumAudioID: String?,
                        hashFlac: String? = nil, quality: String = "320k")
        async -> (url: URL, quality: String)? {
        let normalizedHash = hash.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !normalizedHash.isEmpty else { return nil }
        let album = albumID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let albumAudio = albumAudioID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        // FLAC 请求且行内带 sqhash：先走 tracker sq 档
        // （build131），失败再落回 320/128 路线。
        let wantsLossless = ["flac", "flac24bit", "jymaster", "master"].contains(
            quality.lowercased())
        if wantsLossless, let flacHash = hashFlac?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !flacHash.isEmpty,
           let resolved = await trackerPlayURL(hash: flacHash, br: "sq") {
            return resolved
        }

        // 路线一：Android 网关签名 v5（gateway + x-router）。
        for requested in ["320", "128"] {
            if let resolved = await gatewayPlayURL(hash: normalizedHash,
                                                   albumID: album.isEmpty ? "0" : album,
                                                   albumAudioID: albumAudio.isEmpty ? "0" : albumAudio,
                                                   quality: requested) {
                return resolved
            }
        }
        // 路线二：legacy tracker i/v2（key=md5(hash+"kgcloud")，
        // 公开签名算法常量）。
        for br in ["hq", "128"] {
            if let resolved = await trackerPlayURL(hash: normalizedHash, br: br) {
                return resolved
            }
        }
        return nil
    }

    private static func gatewayPlayURL(hash: String, albumID: String,
                                       albumAudioID: String,
                                       quality: String) async -> (url: URL, quality: String)? {
        let dfid = randomDfid()
        let mid = md5(UUID().uuidString)
        var params: [String: String] = [
            "album_id": albumID,
            "album_audio_id": albumAudioID,
            "area_code": "1",
            "behavior": "play",
            "cdnBackup": "1",
            "clientver": "20489",
            "dfid": dfid,
            "hash": hash,
            "mid": mid,
            "uuid": "-",
            "appid": "1005",
            "clienttime": String(Int(Date().timeIntervalSince1970)),
            "module": "",
            "module_id": "51",
            "mtype": "0",
            "need_m": "0",
            "need_ogg": "1",
            "page_id": "151369488",
            "pid": "2",
            "pidversion": "3001",
            "ppage_id": "463467626,350369493,788954147",
            "ptype": "0",
            "quality": quality,
            "ssa_flag": "is_fromtrack",
            "version": "11430",
        ]
        // Android 网关公开签名盐（算法常量，非账号凭证）。
        let salt = "OIlwieks28dk2k092lksi2UIkp"
        let joined = params.map { pair -> String in "\(pair.key)=\(pair.value)" }
            .sorted().joined()
        params["signature"] = md5(salt + joined + salt)
        var components = URLComponents(string: "https://gateway.kugou.com/v5/url")!
        components.queryItems = params.sorted { $0.key < $1.key }
            .map { pair -> URLQueryItem in URLQueryItem(name: pair.key, value: pair.value) }
        guard let url = components.url,
              let root = try? await fetchObject(url, headers: [
                  "User-Agent": androidUserAgent,
                  "x-router": "trackercdn.kugou.com",
              ]) as? [String: Any] else { return nil }
        let payload: Any = root["data"] ?? root
        guard let rawURL = firstURLString(in: payload),
              let resolved = playableURL(rawURL) else { return nil }
        // No measured evidence -> lowest tier label;
        // the file-header probe refines it after start.
        return (resolved, resolvedQualityToken(in: payload) ?? "128k")
    }

    private static func trackerPlayURL(hash: String, br: String)
        async -> (url: URL, quality: String)? {
        var components = URLComponents(string: "http://trackercdn.kugou.com/i/v2/")!
        components.queryItems = [
            URLQueryItem(name: "key", value: md5(hash + "kgcloud")),
            URLQueryItem(name: "hash", value: hash),
            URLQueryItem(name: "br", value: br),
            URLQueryItem(name: "appid", value: "1005"),
            URLQueryItem(name: "pid", value: "2"),
            URLQueryItem(name: "cmd", value: "25"),
            URLQueryItem(name: "behavior", value: "play"),
        ]
        guard let url = components.url,
              let root = try? await fetchObject(url) as? [String: Any],
              int(root["status"]) == 1,
              let rawURL = firstURLString(in: root),
              let resolved = playableURL(rawURL) else { return nil }
        let fallback = br == "sq" ? "flac" : (br == "hq" ? "320k" : "128k")
        return (resolved, resolvedQualityToken(in: root) ?? fallback)
    }

    private static func playableURL(_ raw: String) -> URL? {
        guard let url = URL(string: raw.replacingOccurrences(of: "http://", with: "https://")),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return nil }
        return url
    }

    /// 按响应实际字段标注档位：quality 文本优先，其次码率；
    /// 都取不到返回 nil 由调用方用请求档位兜底，不冒充高档。
    private static func resolvedQualityToken(in payload: Any) -> String? {
        guard let object = payload as? [String: Any] else { return nil }
        if let quality = firstText(object["quality"], object["type"],
                                   object["format"], object["ext"], object["extension"]) {
            switch quality.lowercased().replacingOccurrences(of: " ", with: "") {
            case "128", "128k": return "128k"
            case "320", "320k": return "320k"
            case "flac", "lossless", "sq": return "flac"
            case "high", "hires", "flac24bit": return "flac"
            default: break
            }
        }
        // "mp3" alone says nothing about the tier (320k
        // files are mp3 too): fall through to bitrate,
        // and label 160-280k as 128k rather than letting
        // a request-tier fallback overstate it.
        if let bitrate = firstInt(object["bitrate"], object["bitRate"],
                                  object["bit_rate"], object["br"]) {
            let bits = bitrate < 1000 ? bitrate * 1000 : bitrate
            switch bits {
            case 600_000...: return "flac"
            case 280_000..<600_000: return "320k"
            case 100_000..<280_000: return "128k"
            default: return nil
            }
        }
        return nil
    }

    /// Audio URL picker (build131 review P1-12): only
    /// audio-named keys are trusted without an audio
    /// extension; arbitrary dictionary values are never
    /// scanned, so a cover URL cannot be mistaken for
    /// the stream.
    private static func firstURLString(in value: Any) -> String? {
        audioURLString(in: value, trustedKey: false)
    }

    private static func audioURLString(in value: Any, trustedKey: Bool) -> String? {
        if let string = value as? String {
            guard let url = URL(string: string),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" else { return nil }
            if trustedKey { return string }
            let ext = url.pathExtension.lowercased()
            let audioExtensions = ["mp3", "flac", "m4a", "aac", "ogg", "wav", "ape"]
            if audioExtensions.contains(ext) { return string }
            let lowered = string.lowercased()
            if audioExtensions.contains(where: { lowered.contains(".\($0)") }) {
                return string
            }
            return nil
        }
        if let object = value as? [String: Any] {
            let preferredKeys = ["url", "play_url", "playUrl", "audio_url", "audioUrl",
                                 "backup_url", "backupUrl", "file_url", "fileUrl"]
            for key in preferredKeys {
                if let child = object[key],
                   let result = audioURLString(in: child, trustedKey: true) {
                    return result
                }
            }
            // Nested payloads (data.info etc.) are only
            // entered through container keys, never by
            // scanning every value.
            for key in ["data", "info", "result", "payload"] {
                if let child = object[key],
                   let result = audioURLString(in: child, trustedKey: false) {
                    return result
                }
            }
            return nil
        }
        if let array = value as? [Any] {
            for child in array {
                if let result = audioURLString(in: child, trustedKey: trustedKey) {
                    return result
                }
            }
        }
        return nil
    }

    // MARK: - 歌手头像与计数

    /// 歌手搜索行只有名字与 ID，头像走 singer/info 的
    /// imgurl 并发补（上限 24，失败留空走占位）。
    private static func singerAvatars(_ artists: [LXCatalogService.LXArtistSummary]) async -> [LXCatalogService.LXArtistSummary] {
        let targets: [(Int, String)] = Array(artists.prefix(24).enumerated())
            .filter { pair -> Bool in pair.element.avatarURL == nil }
            .map { pair -> (Int, String) in (pair.offset, pair.element.id) }
        guard !targets.isEmpty else { return artists }
        let avatars = await withTaskGroup(of: (Int, String?).self,
                                          returning: [Int: String].self) { group in
            for (index, artistID) in targets {
                group.addTask {
                    var components = URLComponents(
                        string: "http://mobilecdnbj.kugou.com/api/v3/singer/info")!
                    components.queryItems = [
                        URLQueryItem(name: "singerid", value: artistID),
                        URLQueryItem(name: "with_res_tag", value: "1"),
                    ]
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
            output[index] = LXCatalogService.LXArtistSummary(id: old.id, name: old.name,
                                            avatarURL: avatar, source: old.source)
        }
        return output
    }

    /// 歌手官方计数（singer/info 的 songcount/albumcount）。
    private static func singerCounts(numericID: Int) async -> (songs: Int?, albums: Int?)? {
        var components = URLComponents(
            string: "http://mobilecdnbj.kugou.com/api/v3/singer/info")!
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

    // MARK: - 行映射

    private static func deduplicatedTracks(from items: [[String: Any]]) -> [Track] {
        var output: [Track] = []
        var seen = Set<String>()
        for item in items {
            guard let track = track(from: item, singerID: nil) else { continue }
            let hash = track.sourceMetadata["hash"] ?? ""
            guard seen.insert("\(track.id)-\(hash)").inserted else { continue }
            output.append(track)
        }
        return output
    }

    /// 统一行映射：兼容 song_search_v2（大写键）、msearch 与
    /// mobilecdn（小写键、filename 行）三种形状。
    private static func track(from item: [String: Any], singerID: String?) -> Track? {
        let nestedAudio = item["audio_info"] as? [String: Any]
        let nestedAlbumInfo = item["album_info"] as? [String: Any]
        let hash = (firstText(item["FileHash"], item["filehash"], item["hash"],
                              nestedAudio?["hash"]) ?? "").lowercased()
        let rawID = firstText(item["Audioid"], item["audio_id"], item["audioid"],
                              item["songid"], nestedAudio?["audio_id"],
                              nestedAudio?["songid"])
            ?? (hash.isEmpty ? nil : hash)
        guard let rawID, !rawID.isEmpty else { return nil }
        let numericID = Int(rawID) ?? stableNumericID(hash.isEmpty ? rawID : hash)
        guard numericID > 0 else { return nil }

        // 歌名/歌手：优先独立字段；mobilecdn 行只有
        // filename「歌手 - 歌名」，按首个分隔拆。
        var name = stripHighlightTags(firstText(
            item["SongName"], item["songname"], item["songname_original"],
            nestedAudio?["songname"])) ?? ""
        var artistText = stripHighlightTags(firstText(
            item["Singers"], item["singername"], item["artist"], item["author_name"],
            nestedAudio?["singername"], nestedAudio?["author_name"]))
        if name.isEmpty || (artistText ?? "").isEmpty,
           let filename = stripHighlightTags(firstText(item["filename"])) {
            if let separator = filename.range(of: " - ") {
                if (artistText ?? "").isEmpty {
                    artistText = String(filename[..<separator.lowerBound])
                        .trimmingCharacters(in: .whitespaces)
                }
                if name.isEmpty {
                    name = String(filename[separator.upperBound...])
                        .trimmingCharacters(in: .whitespaces)
                }
            } else if name.isEmpty {
                name = filename
            }
        }

        let image = kugouImageURL(item)
        let albumIDText = firstText(item["AlbumID"], item["album_id"], item["albumid"],
                                    nestedAlbumInfo?["album_id"]) ?? ""
        var metadata: [String: String] = ["songmid": String(numericID)]
        if !albumIDText.isEmpty { metadata["albumId"] = albumIDText }
        if !hash.isEmpty { metadata["hash"] = hash }
        if let albumAudioID = firstText(item["album_audio_id"], item["albumAudioID"],
                                        item["Audioid"], item["audio_id"],
                                        nestedAudio?["album_audio_id"],
                                        nestedAudio?["audio_id"]),
           !albumAudioID.isEmpty {
            metadata["albumAudioID"] = albumAudioID
        }
        if let hash320 = firstText(item["320hash"], item["hash_320"],
                                   nestedAudio?["hash_320"]), !hash320.isEmpty {
            metadata["hash320"] = hash320.lowercased()
        }
        if let hashFlac = firstText(item["sqhash"], item["hash_flac"],
                                    nestedAudio?["hash_flac"]), !hashFlac.isEmpty {
            metadata["hashflac"] = hashFlac.lowercased()
        }
        addQualityMetadata(&metadata, from: item)
        if let image { metadata["coverURL"] = image }

        let rowSingerID = singerID ?? firstText(
            item["SingerId"], item["singerid"], item["singer_id"], item["author_id"],
            nestedAudio?["singerid"], nestedAudio?["author_id"])
        var trackArtists = artists(from: artistText)
        if let rowSingerID, !rowSingerID.isEmpty, rowSingerID != "0" {
            metadata["singerId"] = rowSingerID
            if !trackArtists.isEmpty {
                // 行内 singerid 对应主唱（首位歌手）。
                trackArtists[0].providerID = rowSingerID
                if trackArtists[0].id <= 0, let numeric = Int(rowSingerID) {
                    trackArtists[0] = ArtistRef(id: numeric, name: trackArtists[0].name,
                                                picUrl: trackArtists[0].picUrl,
                                                providerID: rowSingerID)
                }
            }
        }

        return Track(id: numericID,
                     name: name,
                     artists: trackArtists,
                     album: AlbumRef(
                        id: Int(albumIDText) ?? 0,
                        name: stripHighlightTags(firstText(
                            item["AlbumName"], item["album_name"], item["albumname"],
                            nestedAlbumInfo?["album_name"])) ?? "",
                        picUrl: image),
                     durationMS: durationSeconds(
                        item["Duration"] ?? item["duration"] ?? item["timelength"]
                            ?? nestedAudio?["duration"] ?? nestedAudio?["timelength"]) * 1000,
                     source: "kg",
                     sourceMetadata: metadata)
    }

    private static func kugouAlbum(from row: [String: Any]) -> LXCatalogService.LXArtistAlbum? {
        guard let id = firstText(row["albumid"], row["album_id"], row["id"]),
              !id.isEmpty, id != "0" else { return nil }
        let songCount = firstInt(row["songcount"], row["song_count"],
                                 row["count"], row["songnum"])
        return LXCatalogService.LXArtistAlbum(
            id: id,
            name: stripHighlightTags(
                firstText(row["albumname"], row["album_name"], row["name"])) ?? "酷狗专辑",
            coverURL: kugouImageURL(row),
            songCount: (songCount ?? 0) > 0 ? songCount : nil,
            artistName: stripHighlightTags(
                firstText(row["singername"], row["singer_name"])) ?? "",
            source: .kg,
            // typeText 只收文案形类型（纯数字 type 会误伤
            // EP/单曲的曲目数兜底判定），取不到留 nil。
            typeText: firstText(row["album_type"], row["type"])
                .flatMap { value -> String? in
                    value.allSatisfy { character -> Bool in character.isNumber }
                        ? nil : value
                })
    }

    /// 只保留本曲真实文件大小作 LX 档位证据；空/零不冒充高档。
    /// VIP 标记按酷狗自有字段：privilege==10（128k 也要会员）
    /// 或 pay_type==3（VIP 包月）。
    private static func addQualityMetadata(_ metadata: inout [String: String],
                                           from item: [String: Any]) {
        if int(item["privilege"]) == 10 || int(item["pay_type"]) == 3 {
            metadata["vip"] = "1"
        }
        let audio = item["audio_info"] as? [String: Any]
        func set(_ quality: String, _ value: Any?) {
            guard let value = qualitySize(value) else { return }
            metadata["lx.quality.\(quality).size"] = value
        }
        set("128k", item["FileSize"] ?? item["filesize"] ?? audio?["filesize"])
        set("320k", item["HQFileSize"] ?? item["320filesize"] ?? item["filesize_320"]
            ?? audio?["filesize_320"])
        set("flac", item["SQFileSize"] ?? item["sqfilesize"] ?? item["filesize_flac"]
            ?? audio?["filesize_flac"])
        set("flac24bit", item["ResFileSize"] ?? item["filesize_high"]
            ?? item["filesize_super"] ?? audio?["filesize_high"])
    }

    private static func qualitySize(_ value: Any?) -> String? {
        guard let value = text(value), !value.isEmpty,
              let number = Double(value.trimmingCharacters(in: .whitespaces)),
              number > 0 else { return nil }
        return value
    }

    // MARK: - 网络与解析工具

    private static func fetchObject(_ url: URL,
                                    headers: [String: String] = [:]) async throws -> Any {
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue(browserUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://www.kugou.com/", forHTTPHeaderField: "Referer")
        headers.forEach { pair -> Void in
            request.setValue(pair.value, forHTTPHeaderField: pair.key)
        }
        // fix222 面 C：酷狗目录 API 归 other 桶（搜索
        // 聚合源流量；新 API 一次记请求/字节/失败，
        // 不再叠加 noteNetwork*）。2xx 后解析失败属
        // 应用层，不记网络 failed。
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            let cancelled = error is CancellationError
                || (error as? URLError)?.code == .cancelled
            BatteryUsageStore.shared.recordNetwork(
                bucket: .other, bytesIn: 0, bytesOut: 0, failed: !cancelled)
            throw error
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        BatteryUsageStore.shared.recordNetwork(
            bucket: .other, bytesIn: Int64(data.count), bytesOut: 0,
            failed: !(200..<300).contains(status))
        guard let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else {
            throw LXCatalogError.invalidResponse
        }
        if let object = try? JSONSerialization.jsonObject(with: data) {
            return object
        }
        // msearch 响应带 <!--KG_TAG_RES_START-->…<!--KG_TAG_RES_END-->
        // 包裹、个别旧端点回 JSONP：只剥最外层取 JSON 本体。
        guard let body = String(data: data, encoding: .utf8),
              let start = body.firstIndex(where: { $0 == "{" || $0 == "[" }),
              let end = body.lastIndex(where: { $0 == "}" || $0 == "]" }),
              start <= end else {
            throw LXCatalogError.invalidResponse
        }
        return try JSONSerialization.jsonObject(with: Data(body[start...end].utf8))
    }

    /// 在已知别名键下找第一个非空字典数组，容忍信封变体
    /// （data.info / data.list / data 直接是数组等）。
    private static func dictionaryArray(_ value: Any?, keys: [String]) -> [[String: Any]] {
        if let dictionaries = value as? [[String: Any]], !dictionaries.isEmpty {
            return dictionaries
        }
        if let values = value as? [Any], !values.isEmpty {
            let dictionaries = values.compactMap { element -> [String: Any]? in
                element as? [String: Any]
            }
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

    private static func text(_ value: Any?) -> String? {
        switch value {
        case let value as String:
            return value
                .replacingOccurrences(of: "&nbsp;", with: " ")
                .replacingOccurrences(of: "&#39;", with: "'")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        case let value as NSNumber:
            return value.stringValue
        case let value as [String: Any]:
            if let name = value["name"] { return text(name) }
            return value.values.compactMap { element -> String? in text(element) }
                .joined(separator: " / ")
        case let value as [[String: Any]]:
            return value.compactMap { element -> String? in text(element) }
                .joined(separator: " / ")
        default:
            return nil
        }
    }

    private static func firstText(_ values: Any?...) -> String? {
        values.compactMap { value -> String? in text(value) }
            .first { candidate -> Bool in !candidate.isEmpty }
    }

    private static func int(_ value: Any?) -> Int? {
        if let value = value as? Int { return value }
        if let value = value as? NSNumber { return value.intValue }
        if let value = value as? String {
            return Int(value.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return nil
    }

    private static func firstInt(_ values: Any?...) -> Int? {
        values.compactMap { value -> Int? in int(value) }.first
    }

    private static func seconds(_ value: Any?) -> Int {
        if let value = int(value) { return value }
        guard let value = text(value) else { return 0 }
        let parts = value.split(separator: ":").compactMap { part -> Int? in Int(part) }
        if parts.count == 2 { return parts[0] * 60 + parts[1] }
        return Int(Double(value) ?? 0)
    }

    /// 酷狗时长多为秒，个别形状给毫秒（>10000 按毫秒折算）。
    private static func durationSeconds(_ value: Any?) -> Int {
        if let value = int(value), value > 10000 { return value / 1000 }
        return seconds(value)
    }

    private static func artists(from value: String?) -> [ArtistRef] {
        guard let value, !value.isEmpty else { return [] }
        return value.components(separatedBy: CharacterSet(charactersIn: "/,&、;"))
            .map { part -> String in part.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { part -> Bool in !part.isEmpty }
            .enumerated()
            .map { pair -> ArtistRef in
                ArtistRef(id: -(pair.offset + 1), name: pair.element)
            }
    }

    /// 去搜索高亮标签（highlight=em 会把命中词包 <em>…</em>）。
    private static func stripHighlightTags(_ value: String?) -> String? {
        guard let value else { return nil }
        return value
            .replacingOccurrences(of: "<em>", with: "")
            .replacingOccurrences(of: "</em>", with: "")
    }

    private static func kugouImageURL(_ item: [String: Any], size: Int = 500) -> String? {
        let transParam = item["trans_param"] as? [String: Any]
        return normalizedImageURL(
            text(item["Image"]) ?? text(item["image"]) ?? text(item["AlbumImage"])
                ?? text(item["img"]) ?? text(item["imgurl"])
                ?? text(transParam?["union_cover"]),
            size: size)
    }

    private static func normalizedImageURL(_ value: String?, size: Int = 500) -> String? {
        guard var value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }
        if value.hasPrefix("//") { value = "https:" + value }
        value = value.replacingOccurrences(of: "http://", with: "https://")
        value = value.replacingOccurrences(of: "{size}", with: String(size))
        return URL(string: value) == nil ? nil : value
    }

    /// 稳定正数 ID 派生（FNV-1a）：hashValue 每进程随机，
    /// 不能作队列身份。
    private static func stableNumericID(_ value: String) -> Int {
        var hash: UInt64 = 14695981039346656037
        for byte in value.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        return Int(hash & 0x3fff_ffff_ffff_ffff) + 1
    }

    private static func md5(_ value: String) -> String {
        Insecure.MD5.hash(data: Data(value.utf8))
            .map { byte -> String in String(format: "%02x", byte) }
            .joined()
    }

    private static func randomDfid() -> String {
        let characters = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        return String((0..<24).compactMap { _ -> Character? in characters.randomElement() })
    }

    private static func inflateZlib(_ data: Data) -> Data? {
        guard !data.isEmpty else { return nil }
        var capacity = max(data.count * 8, 64 * 1024)
        while capacity <= 8 * 1024 * 1024 {
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
            defer { buffer.deallocate() }
            let count = data.withUnsafeBytes { source -> Int in
                compression_decode_buffer(buffer, capacity,
                                          source.bindMemory(to: UInt8.self).baseAddress!,
                                          data.count, nil, COMPRESSION_ZLIB)
            }
            if count > 0 { return Data(bytes: buffer, count: count) }
            capacity *= 2
        }
        return nil
    }
}

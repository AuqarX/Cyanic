import Foundation
import Compression
import CoreFoundation

/// 酷我目录客户端（#131 聚合搜索第一期）。
///
/// 只做目录侧：单曲/歌手/歌单搜索、歌手歌曲、专辑曲目、歌单详情、
/// 逐行歌词与 antiserver 播放链验真。不带登录/账号逻辑；真链播放
/// 仍优先走 LX 解析，本客户端的 `playURL` 只是兜底直链且必须验真
/// （酷我对版权曲回 181521 字节占位文件，见 `playURL`）。
///
/// 端点口径（2026-12-17 云端实测，见交付报告）：
/// - 搜索统一走 `search.kuwo.cn/r.s` 并带完整 client 参数集，
///   否则部分 stype 回单引号伪 JSON、无法用 JSONSerialization 解析。
/// - 专辑搜索无可用端点：由单曲结果按 ALBUMID 派生去重。
/// - 歌手专辑无可用专辑列表端点（artist2album 实测回单曲行）：
///   扫描 artist2music 分页按 albumid 派生。
enum KuwoCatalogClient {
    private static let browserUserAgent =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
        + "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 20
        return URLSession(configuration: configuration)
    }()

    /// 版权曲占位文件的精确字节数（实测《江南》MUSIC_93157 的
    /// antiserver 直链 Content-Length 恒为此值）。
    private static let placeholderByteCount: Int64 = 181_521

    // MARK: - 单曲搜索

    static func searchSongs(keyword: String, page: Int, limit: Int)
        async throws -> (tracks: [Track], total: Int?) {
        let keyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return ([], nil) }
        let requestLimit = max(1, min(limit, 100))
        let url = try searchURL(extraItems: [
            URLQueryItem(name: "all", value: keyword),
            URLQueryItem(name: "pn", value: String(max(0, page - 1))),
            URLQueryItem(name: "rn", value: String(requestLimit)),
            URLQueryItem(name: "ft", value: "music"),
        ])
        let root = try await fetchObject(url)
        let items = root["abslist"] as? [[String: Any]] ?? []
        var tracks: [Track] = []
        tracks.reserveCapacity(items.count)
        for item in items {
            if let track = parseTrack(item) { tracks.append(track) }
        }
        return (tracks, totalCount(root))
    }

    // MARK: - 歌手搜索

    /// 主路线 r.s `ft=artist`（回 ARTIST/ARTISTID/PICPATH 与
    /// BASEPICPATH）；为空时回退到单曲搜索结果按 ARTISTID 派生。
    /// 硬失败上抛（聚合熔断记失败）；合法空回 []。
    static func searchArtists(keyword: String, limit: Int) async throws -> [LXCatalogService.LXArtistSummary] {
        let keyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return [] }
        let requestLimit = max(1, min(limit, 100))
        let primaryRoot: [String: Any]? = try? await {
            let url = try searchURL(extraItems: [
                URLQueryItem(name: "all", value: keyword),
                URLQueryItem(name: "pn", value: "0"),
                URLQueryItem(name: "rn", value: String(requestLimit)),
                URLQueryItem(name: "ft", value: "artist"),
            ])
            return try await fetchObject(url)
        }()
        if Task.isCancelled { throw CancellationError() }
        if let root = primaryRoot {
            let basePicPath = text(root["BASEPICPATH"])
            let items = root["abslist"] as? [[String: Any]] ?? []
            var artists: [LXCatalogService.LXArtistSummary] = []
            var seen = Set<String>()
            for item in items {
                guard let artistID = text(item["ARTISTID"]), !artistID.isEmpty,
                      let name = text(item["ARTIST"]), !name.isEmpty,
                      seen.insert(artistID).inserted else { continue }
                artists.append(LXCatalogService.LXArtistSummary(
                    id: artistID, name: name,
                    avatarURL: artistPicURL(picPath: text(item["PICPATH"]), basePicPath: basePicPath),
                    source: .kw))
                if artists.count >= requestLimit { break }
            }
            if !artists.isEmpty { return artists }
        }
        // 回退：由单曲结果派生（歌手行带 ARTISTID 与头像短路径）。
        // 单曲搜索硬失败时上抛，让聚合熔断能记失败。
        let result = try await searchSongs(keyword: keyword, page: 1, limit: 30)
        var derived: [LXCatalogService.LXArtistSummary] = []
        var seen = Set<String>()
        for track in result.tracks {
            for artist in track.artists {
                let artistID = artist.providerID ?? String(artist.id)
                guard artist.id > 0, seen.insert(artistID).inserted else { continue }
                derived.append(LXCatalogService.LXArtistSummary(
                    id: artistID, name: artist.name,
                    avatarURL: artist.picUrl, source: .kw))
                if derived.count >= requestLimit { return derived }
            }
        }
        return derived
    }

    // MARK: - 专辑搜索（派生）

    /// 酷我无可用专辑搜索端点：取同页单曲搜索结果按 ALBUMID
    /// 去重派生，total 恒 nil（不编总数），songCount 恒 nil
    /// （单页出现次数不是专辑真实曲目数）。
    static func searchAlbums(keyword: String, page: Int, limit: Int)
        async throws -> (albums: [LXCatalogService.LXArtistAlbum], total: Int?) {
        let keyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return ([], nil) }
        let songLimit = min(max(limit * 3, 30), 100)
        let result = try await searchSongs(keyword: keyword, page: page, limit: songLimit)
        var albums: [LXCatalogService.LXArtistAlbum] = []
        var seen = Set<String>()
        for track in result.tracks {
            let albumID = track.sourceMetadata["albumId"] ?? String(track.album.id)
            guard track.album.id > 0, !track.album.name.isEmpty,
                  seen.insert(albumID).inserted else { continue }
            albums.append(LXCatalogService.LXArtistAlbum(
                id: albumID, name: track.album.name, coverURL: track.album.picUrl,
                songCount: nil, artistName: track.artistNames, source: .kw, typeText: nil))
            if albums.count >= max(1, limit) { break }
        }
        return (albums, nil)
    }

    // MARK: - 歌单搜索

    static func searchSonglists(keyword: String, page: Int, limit: Int)
        async throws -> (playlists: [LXPlaylistSummary], total: Int?) {
        let keyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return ([], nil) }
        let requestLimit = max(1, min(limit, 100))
        let url = try searchURL(extraItems: [
            URLQueryItem(name: "all", value: keyword),
            URLQueryItem(name: "pn", value: String(max(0, page - 1))),
            URLQueryItem(name: "rn", value: String(requestLimit)),
            URLQueryItem(name: "ft", value: "playlist"),
        ])
        let root = try await fetchObject(url)
        let items = root["abslist"] as? [[String: Any]] ?? []
        var playlists: [LXPlaylistSummary] = []
        playlists.reserveCapacity(items.count)
        for item in items {
            guard let id = firstText(item["playlistid"], item["id"], item["DC_TARGETID"]),
                  !id.isEmpty else { continue }
            playlists.append(LXPlaylistSummary(
                id: id,
                name: firstText(item["name"], item["title"], item["playlistname"]) ?? "",
                coverURL: kuwoImageURL(item["pic"] ?? item["hts_pic"] ?? item["img"] ?? item["cover"]),
                playCount: int(item["playcnt"]) ?? int(item["playCount"]) ?? 0,
                trackCount: int(item["songnum"]) ?? int(item["songcount"]) ?? 0,
                description: firstText(item["intro"], item["desc"], item["description"]),
                author: firstText(item["nickname"], item["uname"], item["creator"]),
                source: .kw))
        }
        return (playlists, totalCount(root))
    }

    // MARK: - 歌手歌曲

    /// r.s `stype=artist2music`（实测 root 带 total 与 musiclist，
    /// 行为小写键 musicrid/name/artistid/albumid/duration）。
    /// rawCount 为本页原始行数（过滤前），供上层推进偏移。
    static func artistSongs(artistID: String, page: Int, limit: Int)
        async throws -> (tracks: [Track], total: Int?, rawCount: Int) {
        let artistID = artistID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !artistID.isEmpty else { throw LXCatalogError.invalidResponse }
        let requestLimit = max(1, min(limit, 100))
        let url = try searchURL(extraItems: [
            URLQueryItem(name: "stype", value: "artist2music"),
            URLQueryItem(name: "artistid", value: artistID),
            URLQueryItem(name: "pn", value: String(max(0, page - 1))),
            URLQueryItem(name: "rn", value: String(requestLimit)),
        ])
        let root = try await fetchObject(url)
        let items = root["musiclist"] as? [[String: Any]] ?? []
        var tracks: [Track] = []
        tracks.reserveCapacity(items.count)
        for item in items {
            if let track = parseTrack(item) { tracks.append(track) }
        }
        return (tracks, totalCount(root), items.count)
    }

    // MARK: - 歌手专辑（派生）

    /// 无可用歌手专辑端点：从第 1 页起扫描 artist2music
    /// （每页 100 首、最多 12 页）按 albumid 去重派生，再切出
    /// 请求页。扫满全量时 total 为派生专辑数、songCount 为真实
    /// 计数；未扫满时 total 与 songCount 均为 nil，不冒充。
    /// rawCount 为本次扫描消费的原始歌曲行总数。
    static func artistAlbums(artistID: String, page: Int, limit: Int)
        async -> (albums: [LXCatalogService.LXArtistAlbum], total: Int?, rawCount: Int) {
        let pageSize = 100
        let maxScanPages = 12
        let wanted = max(1, page) * max(1, limit)
        var order: [String] = []
        var byID: [String: LXCatalogService.LXArtistAlbum] = [:]
        var counts: [String: Int] = [:]
        var scannedRaw = 0
        var exhausted = false
        for scanPage in 1...maxScanPages {
            guard let result = try? await artistSongs(artistID: artistID, page: scanPage, limit: pageSize) else {
                break
            }
            scannedRaw += result.rawCount
            for track in result.tracks {
                let albumID = track.sourceMetadata["albumId"] ?? String(track.album.id)
                guard track.album.id > 0, !track.album.name.isEmpty else { continue }
                counts[albumID, default: 0] += 1
                if byID[albumID] == nil {
                    byID[albumID] = LXCatalogService.LXArtistAlbum(
                        id: albumID, name: track.album.name, coverURL: track.album.picUrl,
                        songCount: nil, artistName: track.artistNames, source: .kw, typeText: nil)
                    order.append(albumID)
                }
            }
            if result.rawCount < pageSize { exhausted = true; break }
            if let total = result.total, scannedRaw >= total { exhausted = true; break }
            if order.count >= wanted { break }
        }
        let all: [LXCatalogService.LXArtistAlbum] = order.compactMap { albumID -> LXCatalogService.LXArtistAlbum? in
            guard let album = byID[albumID] else { return nil }
            return LXCatalogService.LXArtistAlbum(
                id: album.id, name: album.name, coverURL: album.coverURL,
                songCount: exhausted ? counts[albumID] : nil,
                artistName: album.artistName, source: .kw, typeText: nil)
        }
        let start = max(0, page - 1) * max(1, limit)
        // rawCount is the album-page cursor unit (the
        // caller advances offset by it), so it must be
        // this page's album count — returning scanned
        // song rows jumped the cursor past every album
        // after the first screen.
        guard start < all.count else { return ([], exhausted ? all.count : nil, 0) }
        let end = min(all.count, start + max(1, limit))
        let pageAlbums = Array(all[start..<end])
        return (pageAlbums, exhausted ? all.count : nil, pageAlbums.count)
    }

    // MARK: - 专辑曲目

    /// r.s `stype=albuminfo`（实测 root 带 name/artistid/songnum
    /// 与 musiclist，行带 id/name/artistid/duration/N_MINFO）。
    static func albumTracks(albumID: String) async throws -> [Track] {
        let albumID = albumID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !albumID.isEmpty else { throw LXCatalogError.invalidResponse }
        let url = try searchURL(extraItems: [
            URLQueryItem(name: "stype", value: "albuminfo"),
            URLQueryItem(name: "albumid", value: albumID),
        ])
        let root = try await fetchObject(url)
        let items = root["musiclist"] as? [[String: Any]] ?? []
        let albumName = text(root["name"]) ?? ""
        let albumCover = kuwoImageURL(root["hts_img"] ?? root["img"] ?? root["pic"])
        var tracks: [Track] = []
        tracks.reserveCapacity(items.count)
        for item in items {
            guard var track = parseTrack(item) else { continue }
            // 专辑页行偶有 album 为空：用 root 的专辑名/封面补齐。
            if track.album.name.isEmpty || track.album.picUrl == nil {
                track = Track(id: track.id, name: track.name, artists: track.artists,
                              album: AlbumRef(id: track.album.id,
                                              name: track.album.name.isEmpty ? albumName : track.album.name,
                                              picUrl: track.album.picUrl ?? albumCover),
                              durationMS: track.durationMS, source: "kw",
                              sourceMetadata: track.sourceMetadata)
            }
            tracks.append(track)
        }
        guard !tracks.isEmpty else { throw LXCatalogError.invalidResponse }
        return tracks
    }

    // MARK: - 歌单详情

    /// 照旧路线：digest 非 8 先经 qukudata 解析 sourceid，
    /// 再走 nplserver pl.svc getlistinfo（rn=1000 分页取全，
    /// 上限 10 页）。id 形如 `digest-5__<id>` 或纯数字 id。
    static func playlistTracks(id: String) async throws -> LXPlaylistDetail {
        let parts = id.components(separatedBy: "__")
        let listID = parts.last ?? id
        let digest = parts.first?.hasPrefix("digest-") == true
            ? parts.first?.replacingOccurrences(of: "digest-", with: "")
            : nil

        let detailID: String
        if let digest, digest != "8" {
            guard var resolver = URLComponents(string: "https://qukudata.kuwo.cn/q.k") else {
                throw LXCatalogError.invalidResponse
            }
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
            guard let resolverURL = resolver.url else { throw LXCatalogError.invalidResponse }
            let resolverRoot = try await fetchObject(resolverURL)
            let children = resolverRoot["child"] as? [[String: Any]] ?? []
            guard let sourceID = text(children.first?["sourceid"]), !sourceID.isEmpty else {
                throw LXCatalogError.invalidResponse
            }
            detailID = sourceID
        } else {
            detailID = listID
        }

        var tracks: [Track] = []
        var title = "酷我歌单"
        var coverURL: String?
        var description: String?
        var author: String?
        var playCount = 0
        var total: Int?
        for pn in 0..<10 {
            guard var components = URLComponents(string: "https://nplserver.kuwo.cn/pl.svc") else {
                throw LXCatalogError.invalidResponse
            }
            components.queryItems = [
                URLQueryItem(name: "op", value: "getlistinfo"),
                URLQueryItem(name: "pid", value: detailID),
                URLQueryItem(name: "pn", value: String(pn)),
                URLQueryItem(name: "rn", value: "1000"),
                URLQueryItem(name: "encode", value: "utf8"),
                URLQueryItem(name: "keyset", value: "pl2012"),
                URLQueryItem(name: "identity", value: "kuwo"),
                URLQueryItem(name: "pcmp4", value: "1"),
                URLQueryItem(name: "vipver", value: "MUSIC_9.0.5.0_W1"),
                URLQueryItem(name: "newver", value: "1"),
            ]
            guard let url = components.url else { throw LXCatalogError.invalidResponse }
            let root = try await fetchObject(url)
            if let result = text(root["result"]), result != "ok" {
                throw LXCatalogError.invalidResponse
            }
            if pn == 0 {
                title = firstText(root["title"], root["name"]) ?? title
                coverURL = kuwoImageURL(root["pic"])
                description = firstText(root["info"], root["intro"])
                author = text(root["uname"])
                playCount = int(root["playnum"]) ?? 0
                total = int(root["total"])
            }
            let rawTracks = root["musiclist"] as? [[String: Any]] ?? []
            if rawTracks.isEmpty { break }
            // 无封面的行用酷我图片服务补（与旧榜单路线一致）。
            let missing: [String] = rawTracks.compactMap { row -> String? in
                let hasPic = !(text(row["albumpic"]) ?? "").isEmpty
                    || !(text(row["web_albumpic_short"]) ?? "").isEmpty
                return hasPic ? nil : text(row["id"]) ?? text(row["songmid"])
            }
            let extraCovers = missing.isEmpty ? [String: String]() : await kuwoCovers(ids: missing)
            for row in rawTracks {
                var item = row
                if let rid = text(row["id"]) ?? text(row["songmid"]),
                   let cover = extraCovers[rid] {
                    item["albumpic"] = cover
                }
                if let track = parseTrack(item) { tracks.append(track) }
            }
            if rawTracks.count < 1000 { break }
            if let total, tracks.count >= total { break }
        }
        guard !tracks.isEmpty else { throw LXCatalogError.invalidResponse }
        return LXPlaylistDetail(id: id, name: title,
                                coverURL: coverURL ?? tracks.first?.album.picUrl,
                                description: description, author: author,
                                playCount: playCount, tracks: tracks, source: .kw)
    }

    // MARK: - 逐行歌词

    /// 照旧 nativeKuwoLyrics 的 XOR 链：参数 XOR("yeelion") 后
    /// base64 作 query，响应头后 zlib 解压 → base64 解码 → XOR
    /// → GB18030。原始文本带逐字 `<start,dur>` 标签，本接口
    /// 按逐行口径剥除标签只留 [mm:ss.xxx] 行。取数/
    /// 解码硬失败上抛（上层记 .failed）；确无歌词
    /// 回 nil（build131 复核 P1-8）。
    static func lyricLine(rid: String) async throws -> String? {
        let cleanRID = normalizedRID(rid)
        guard !cleanRID.isEmpty else { return nil }
        let params = "user=12345,web,web,web&requester=localhost&req=1&rid=MUSIC_\(cleanRID)&lrcx=1"
        let key = Array("yeelion".utf8)
        let encoded: [UInt8] = Data(params.utf8).enumerated().map { pair -> UInt8 in
            pair.element ^ key[pair.offset % key.count]
        }
        let query = Data(encoded).base64EncodedString()
        guard let url = URL(string: "https://newlyric.kuwo.cn/newlyric.lrc?\(query)") else {
            throw LXCatalogError.invalidResponse
        }
        let data = try await fetchData(url)
        guard let delimiter = data.range(of: Data("\r\n\r\n".utf8)),
              let inflated = inflateZlib(Data(data[delimiter.upperBound...])),
              let encodedLyric = String(data: inflated, encoding: .utf8),
              let lyricData = Data(base64Encoded: encodedLyric, options: .ignoreUnknownCharacters)
        else { throw LXCatalogError.invalidResponse }
        let decoded: [UInt8] = lyricData.enumerated().map { pair -> UInt8 in
            pair.element ^ key[pair.offset % key.count]
        }
        guard let raw = decodeGB18030(Data(decoded)) else {
            throw LXCatalogError.invalidResponse
        }
        guard !raw.isEmpty else { return nil }
        let lineLyric = stripWordTags(raw)
        return lineLyric.isEmpty ? nil : lineLyric
    }

    // MARK: - 播放链验真

    /// antiserver 取链后强制验真：HEAD 取 Content-Length，
    /// 取不到再用 Range 0-0 读 Content-Range 总长。等于
    /// 181521（版权曲占位文件）或全曲明显过小
    /// （durationMS > 60000 且 < 300KB）判占位回 nil；
    /// 验真取不到长度也回 nil（不放行未验真的链）。
    /// 档位 token 按实测码率分档（≥280kbps 记 320k，否则
    /// 128k），antiserver mp3 链实测为 128k 量级。
    static func playURL(rid: String, durationMS: Int) async -> (url: URL, quality: String)? {
        let cleanRID = normalizedRID(rid)
        guard !cleanRID.isEmpty,
              var components = URLComponents(string: "https://antiserver.kuwo.cn/anti.s") else {
            return nil
        }
        components.queryItems = [
            URLQueryItem(name: "format", value: "mp3"),
            URLQueryItem(name: "rid", value: "MUSIC_\(cleanRID)"),
            URLQueryItem(name: "type", value: "convert_url"),
            URLQueryItem(name: "response", value: "url"),
        ]
        guard let requestURL = components.url,
              let data = try? await fetchData(requestURL),
              let body = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              body.hasPrefix("http"),
              let url = URL(string: body),
              let byteCount = await verifiedByteCount(url) else {
            return nil
        }
        if byteCount == placeholderByteCount { return nil }
        if durationMS > 60_000, byteCount < 300_000 { return nil }
        let quality: String
        if durationMS > 0 {
            let kbps = Double(byteCount) * 8 / (Double(durationMS) / 1000) / 1000
            quality = kbps >= 280 ? "320k" : "128k"
        } else {
            quality = "128k"
        }
        return (url, quality)
    }

    private static func verifiedByteCount(_ url: URL) async -> Int64? {
        var headRequest = URLRequest(url: url)
        headRequest.httpMethod = "HEAD"
        headRequest.setValue(browserUserAgent, forHTTPHeaderField: "User-Agent")
        // fix222 面 C：酷我解析探针归 other 桶（HEAD/
        // Range 探针无正文字节，bytesIn 记 0；新 API
        // 一次记请求/失败，不再叠加 noteNetwork*）。
        let headResult = try? await session.data(for: headRequest)
        BatteryUsageStore.shared.recordNetwork(
            bucket: .other, bytesIn: 0, bytesOut: 0,
            failed: !((headResult?.1 as? HTTPURLResponse)
                .map { (200..<300).contains($0.statusCode) } ?? false))
        if let (_, response) = headResult,
           let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
            if http.expectedContentLength > 0 { return http.expectedContentLength }
            if let header = http.value(forHTTPHeaderField: "Content-Length"),
               let value = Int64(header), value > 0 {
                return value
            }
        }
        var rangeRequest = URLRequest(url: url)
        rangeRequest.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        rangeRequest.setValue(browserUserAgent, forHTTPHeaderField: "User-Agent")
        let rangeResult = try? await session.data(for: rangeRequest)
        BatteryUsageStore.shared.recordNetwork(
            bucket: .other,
            bytesIn: Int64(rangeResult?.0.count ?? 0), bytesOut: 0,
            failed: !((rangeResult?.1 as? HTTPURLResponse)
                .map { (200..<300).contains($0.statusCode) } ?? false))
        guard let (_, response) = rangeResult,
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            return nil
        }
        if let contentRange = http.value(forHTTPHeaderField: "Content-Range"),
           let totalText = contentRange.split(separator: "/").last,
           let value = Int64(totalText), value > 0 {
            return value
        }
        if http.statusCode == 200, http.expectedContentLength > 0 {
            return http.expectedContentLength
        }
        return nil
    }

    // MARK: - 曲目解析

    /// 统一解析搜索行（大写键 MUSICRID/SONGNAME/ARTISTID）与
    /// musiclist 行（小写键 musicrid/name/artistid）两种形状。
    private static func parseTrack(_ item: [String: Any]) -> Track? {
        guard let rid = ridText(item), let id = Int(rid), id > 0 else { return nil }
        let name = firstText(item["SONGNAME"], item["name"]) ?? ""
        guard !name.isEmpty else { return nil }
        let albumID = int(item["ALBUMID"]) ?? int(item["albumid"]) ?? int(item["albumId"]) ?? 0
        let image = kuwoImageURL(item["web_albumpic_short"] ?? item["albumpic"])
        var metadata: [String: String] = [
            "songmid": rid,
            // LX 解析与 playbackKey 依赖 copyrightId 放酷我 RID。
            "copyrightId": rid,
            "albumId": String(albumID),
        ]
        if let artistID = firstText(item["ARTISTID"], item["artistid"]), !artistID.isEmpty {
            metadata["artistId"] = artistID
        }
        addQualityMetadata(&metadata, from: item)
        // VIP 标记照旧口径（旧 addQualityMetadata 注释）：酷我
        // 几乎每首歌都带付费标记，给徽标只会误报，故不设
        // metadata["vip"]；原始付费字段留档供上层另行判定。
        if let payInfo = item["payInfo"] as? [String: Any] {
            if let paytype = text(payInfo["paytype"]) { metadata["kw.paytype"] = paytype }
            if let feeType = payInfo["feeType"] as? [String: Any] {
                if let song = text(feeType["song"]) { metadata["kw.fee.song"] = song }
                if let vip = text(feeType["vip"]) { metadata["kw.fee.vip"] = vip }
            }
        }
        if let image { metadata["coverURL"] = image }
        return Track(id: id, name: name,
                     artists: artists(from: item),
                     album: AlbumRef(id: albumID,
                                     name: firstText(item["ALBUM"], item["album"]) ?? "",
                                     picUrl: image),
                     durationMS: seconds(item["DURATION"] ?? item["duration"]) * 1000,
                     source: "kw", sourceMetadata: metadata)
    }

    private static func ridText(_ item: [String: Any]) -> String? {
        if let raw = text(item["MUSICRID"]) {
            let stripped = raw.replacingOccurrences(of: "MUSIC_", with: "")
            if !stripped.isEmpty { return stripped }
        }
        return firstText(item["musicrid"], item["id"], item["songmid"])
    }

    private static func artists(from item: [String: Any]) -> [ArtistRef] {
        let names = (firstText(item["ARTIST"], item["artist"]) ?? "")
            .components(separatedBy: CharacterSet(charactersIn: "/,&、;"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !names.isEmpty else { return [] }
        let mainID = firstText(item["ARTISTID"], item["artistid"])
        let allIDs = (text(item["allartistid"]) ?? "")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let picURL = artistPicURL(picPath: text(item["web_artistpic_short"]), basePicPath: nil)
        var refs: [ArtistRef] = []
        refs.reserveCapacity(names.count)
        for (offset, name) in names.enumerated() {
            let providerID: String?
            if allIDs.count == names.count {
                providerID = allIDs[offset]
            } else if offset == 0 {
                providerID = mainID
            } else {
                providerID = nil
            }
            refs.append(ArtistRef(id: providerID.flatMap { Int($0) } ?? -(offset + 1),
                                  name: name,
                                  picUrl: offset == 0 ? picURL : nil,
                                  providerID: providerID))
        }
        return refs
    }

    /// N_MINFO 形如 `level:ff,bitrate:2000,format:flac,size:29.93Mb;...`，
    /// 只保留 LX 可播档位（4000→flac24bit、2000→flac、320→320k、
    /// 128→128k），size 存原始字符串（如 "29.93Mb"）。
    private static func addQualityMetadata(_ metadata: inout [String: String], from item: [String: Any]) {
        let info = text(item["N_MINFO"]) ?? text(item["MINFO"]) ?? ""
        guard !info.isEmpty else { return }
        for part in info.split(separator: ";") {
            let segment = String(part)
            guard let bitrate = firstCapture(#"bitrate:(\d+)"#, group: 1, in: segment),
                  let size = firstCapture(#"bitrate:\d+,format:\w+,size:([\w.]+)"#, group: 1, in: segment),
                  isUsableQualitySize(size) else { continue }
            switch bitrate {
            case "4000": metadata["lx.quality.flac24bit.size"] = size
            case "2000": metadata["lx.quality.flac.size"] = size
            case "320": metadata["lx.quality.320k.size"] = size
            case "128": metadata["lx.quality.128k.size"] = size
            default: break
            }
        }
    }

    private static func isUsableQualitySize(_ value: String) -> Bool {
        guard let rawNumber = firstCapture(#"^\s*([0-9]+(?:\.[0-9]+)?)"#, group: 1, in: value),
              let number = Double(rawNumber), number > 0 else { return false }
        return true
    }

    // MARK: - 图片

    private static func normalizedImageURL(_ value: String?, size: Int = 500) -> String? {
        guard var value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }
        if value.hasPrefix("//") { value = "https:" + value }
        value = value.replacingOccurrences(of: "http://", with: "https://")
        // 酷我 CDN 域名 .kwcdn.kuwo.cn 的 https 证书无效，
        // 同一文件可从 *.kuwo.cn 取（旧代码同口径）。
        value = value.replacingOccurrences(of: ".kwcdn.kuwo.cn", with: ".kuwo.cn")
        value = value.replacingOccurrences(of: "{size}", with: String(size))
        return URL(string: value) == nil ? nil : value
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

    /// 歌手头像：PICPATH / web_artistpic_short 形如
    /// `240/s4s75/55/1654692628.jpg`，挂在 starheads 下，
    /// 首段尺寸升到 500。
    private static func artistPicURL(picPath: String?, basePicPath: String?) -> String? {
        guard let raw = picPath?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return nil }
        if raw.contains("://") || raw.hasPrefix("//") {
            return normalizedImageURL(raw)
        }
        var path = raw.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let parts = path.split(separator: "/", maxSplits: 1).map(String.init)
        if parts.count == 2, Int(parts[0]) != nil {
            path = "500/\(parts[1])"
        }
        let base = (basePicPath?.isEmpty == false ? basePicPath! : "https://img1.kuwo.cn/star/starheads/")
        let joined = base.hasSuffix("/") ? base + path : base + "/" + path
        return normalizedImageURL(joined)
    }

    private struct CoverResult: Sendable {
        let id: String
        let url: String
    }

    /// 酷我图片服务按 rid 回封面 URL（旧榜单/歌单补封面路线），
    /// 整体 4 秒截止，慢答不拖住详情页。
    private static func kuwoCovers(ids: [String]) async -> [String: String] {
        await withTaskGroup(of: CoverResult?.self) { group in
            for id in ids {
                group.addTask {
                    guard let url = URL(string: "https://artistpicserver.kuwo.cn/pic.web?corp=kuwo&type=rid_pic&pictype=500&size=500&rid=\(id)"),
                          let data = try? await fetchData(url),
                          let body = String(data: data, encoding: .utf8)?
                            .trimmingCharacters(in: .whitespacesAndNewlines),
                          body.hasPrefix("http") else { return nil }
                    return CoverResult(id: id, url: body)
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                return CoverResult(id: "", url: "")
            }
            var found: [String: String] = [:]
            for await item in group {
                guard let item else { continue }
                if item.id.isEmpty { group.cancelAll(); break }
                found[item.id] = item.url
                if found.count == ids.count { group.cancelAll(); break }
            }
            return found
        }
    }

    // MARK: - 网络

    /// r.s 完整 client 参数集：缺了它部分 stype 回单引号伪 JSON。
    private static func searchURL(extraItems: [URLQueryItem]) throws -> URL {
        guard var components = URLComponents(string: "https://search.kuwo.cn/r.s") else {
            throw LXCatalogError.invalidResponse
        }
        components.queryItems = [
            URLQueryItem(name: "client", value: "kt"),
            URLQueryItem(name: "uid", value: "794762570"),
            URLQueryItem(name: "ver", value: "kwplayer_ar_9.2.2.1"),
            URLQueryItem(name: "vipver", value: "1"),
            URLQueryItem(name: "show_copyright_off", value: "1"),
            URLQueryItem(name: "newver", value: "1"),
            URLQueryItem(name: "cluster", value: "0"),
            URLQueryItem(name: "strategy", value: "2012"),
            URLQueryItem(name: "encoding", value: "utf8"),
            URLQueryItem(name: "rformat", value: "json"),
            URLQueryItem(name: "vermerge", value: "1"),
            URLQueryItem(name: "mobi", value: "1"),
            URLQueryItem(name: "issubtitle", value: "1"),
        ] + extraItems
        guard let url = components.url else { throw LXCatalogError.invalidResponse }
        return url
    }

    private static func fetchObject(_ url: URL) async throws -> [String: Any] {
        let data = try await fetchData(url)
        if let object = try? JSONSerialization.jsonObject(with: data),
           let dictionary = object as? [String: Any] {
            return dictionary
        }
        // 旧端点偶尔回 JSONP 包裹：只剥外层回调，不执行任何内容。
        guard let body = String(data: data, encoding: .utf8),
              let start = body.firstIndex(where: { $0 == "{" }),
              let end = body.lastIndex(where: { $0 == "}" }),
              start <= end,
              let object = try? JSONSerialization.jsonObject(with: Data(String(body[start...end]).utf8)),
              let dictionary = object as? [String: Any] else {
            throw LXCatalogError.invalidResponse
        }
        return dictionary
    }

    private static func fetchData(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue(browserUserAgent, forHTTPHeaderField: "User-Agent")
        // fix222 面 C：酷我目录 API 归 other 桶迁移
        // （新 API 一次记请求/字节/失败；LXCatalogError
        // 分支已在响应处记过，不重复记）。
        do {
            let (data, response) = try await session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            BatteryUsageStore.shared.recordNetwork(
                bucket: .other, bytesIn: Int64(data.count), bytesOut: 0,
                failed: !(200..<300).contains(status))
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode) else {
                throw LXCatalogError.invalidResponse
            }
            return data
        } catch let error as LXCatalogError {
            throw error
        } catch is CancellationError {
            BatteryUsageStore.shared.recordNetwork(
                bucket: .other, bytesIn: 0, bytesOut: 0, failed: false)
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            BatteryUsageStore.shared.recordNetwork(
                bucket: .other, bytesIn: 0, bytesOut: 0, failed: false)
            throw CancellationError()
        } catch {
            BatteryUsageStore.shared.recordNetwork(
                bucket: .other, bytesIn: 0, bytesOut: 0, failed: true)
            throw LXCatalogError.unavailable
        }
    }

    // MARK: - 文本与数值

    private static func totalCount(_ root: [String: Any]) -> Int? {
        if let value = int(root["TOTAL"]), value > 0 { return value }
        if let value = int(root["total"]), value > 0 { return value }
        return nil
    }

    private static func normalizedRID(_ rid: String) -> String {
        var value = rid.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("MUSIC_") { value = String(value.dropFirst(6)) }
        return value
    }

    private static func text(_ value: Any?) -> String? {
        switch value {
        case let value as String:
            return cleanText(value)
        case let value as NSNumber:
            return value.stringValue
        case let value as [String: Any]:
            if let name = value["name"] { return text(name) }
            return value.values.compactMap { text($0) }.joined(separator: " / ")
        case let value as [[String: Any]]:
            return value.compactMap { text($0) }.joined(separator: " / ")
        default:
            return nil
        }
    }

    private static func cleanText(_ value: String) -> String {
        var cleaned = value
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
        // 搜索高亮偶带 <em> 等标签：剥除简单标签后取纯文本。
        if cleaned.contains("<") {
            cleaned = cleaned.replacingOccurrences(of: "<[^>]+>", with: "",
                                                   options: .regularExpression)
        }
        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func firstText(_ values: Any?...) -> String? {
        values.compactMap { text($0) }.first { !$0.isEmpty }
    }

    private static func int(_ value: Any?) -> Int? {
        if let value = value as? Int { return value }
        if let value = value as? NSNumber { return value.intValue }
        if let value = value as? String {
            return Int(value.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return nil
    }

    private static func seconds(_ value: Any?) -> Int {
        if let value = int(value) { return value }
        guard let value = text(value) else { return 0 }
        let parts = value.split(separator: ":").compactMap { Int($0) }
        if parts.count == 2 { return parts[0] * 60 + parts[1] }
        return Int(Double(value) ?? 0)
    }

    private static func firstCapture(_ pattern: String, group: Int, in text: String) -> String? {
        guard let expression = try? NSRegularExpression(pattern: pattern),
              let match = expression.firstMatch(in: text, range: NSRange(location: 0, length: text.utf16.count)),
              match.numberOfRanges > group,
              let range = Range(match.range(at: group), in: text) else { return nil }
        return String(text[range])
    }

    // MARK: - 歌词解码

    private static func stripWordTags(_ raw: String) -> String {
        let withoutTags = raw.replacingOccurrences(of: "<-?\\d+,-?\\d+>", with: "",
                                                   options: .regularExpression)
        let lines = withoutTags
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
            .filter { line -> Bool in
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                return !trimmed.hasPrefix("[kuwo:") && !trimmed.hasPrefix("[ver:")
            }
        let joined = lines.joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return joined.contains("[") ? joined : ""
    }

    private static func inflateZlib(_ data: Data) -> Data? {
        guard !data.isEmpty else { return nil }
        var capacity = max(data.count * 8, 64 * 1024)
        while capacity <= 8 * 1024 * 1024 {
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
            defer { buffer.deallocate() }
            let count = data.withUnsafeBytes { source -> Int in
                compression_decode_buffer(buffer, capacity, source.bindMemory(to: UInt8.self).baseAddress!,
                                          data.count, nil, COMPRESSION_ZLIB)
            }
            if count > 0 { return Data(bytes: buffer, count: count) }
            capacity *= 2
        }
        return nil
    }

    private static func decodeGB18030(_ data: Data) -> String? {
        let encoding = CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        )
        return String(data: data, encoding: String.Encoding(rawValue: encoding))
    }
}

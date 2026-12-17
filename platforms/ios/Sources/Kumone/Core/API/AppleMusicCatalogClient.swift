import Foundation

/// Apple Music 目录客户端（#131 聚合搜索第一期）。
///
/// 走 iTunes Search API（`https://itunes.apple.com/search` 与
/// `/lookup`）：免费、无凭证。2026-12-17 云端实测结论：
/// - CN 区搜歌恒为 0，必须用 TW 区（`country=TW`），简体输入可
///   命中繁体结果（如「发如雪」命中「髮如雪」）。
/// - 无 total、无 offset，`limit` 上限 200 一次性返回；上层按
///   一次性结果处理，本客户端不设 page 参数。
/// - 曲目带 `trackTimeMillis`（毫秒时长）与 `previewUrl`
///   （30 秒试听）；`artworkUrl100` 可改 600x600。
/// - `lookup` 按 artistId + entity=album 拉歌手专辑、按
///   collectionId + entity=song 拉专辑曲目；歌手歌曲用
///   artistId + entity=song（limit≤200，无分页，为上限）。
/// - iTunes 无歌单实体，故不提供 searchSonglists。
enum AppleMusicCatalogClient {
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 20
        return URLSession(configuration: configuration)
    }()

    private static let searchEndpoint = "https://itunes.apple.com/search"
    private static let lookupEndpoint = "https://itunes.apple.com/lookup"

    // MARK: - Search

    /// 单曲搜索。iTunes 无官方 total，恒返回 nil；limit 钳制
    /// 到 1...200 一次性取回。
    static func searchSongs(keyword: String, limit: Int) async throws -> (tracks: [Track], total: Int?) {
        let keyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return ([], nil) }
        let items = try await fetchItems(endpoint: searchEndpoint, query: [
            URLQueryItem(name: "term", value: keyword),
            URLQueryItem(name: "country", value: "TW"),
            URLQueryItem(name: "media", value: "music"),
            URLQueryItem(name: "entity", value: "song"),
            URLQueryItem(name: "limit", value: String(clampedLimit(limit))),
        ])
        return (tracks(from: items), nil)
    }

    /// 歌手搜索（entity=musicArtist）。iTunes 歌手条目无头像，
    /// avatarURL 恒为 nil。失败静默返回空数组。
    static func searchArtists(keyword: String, limit: Int) async throws -> [LXCatalogService.LXArtistSummary] {
        let keyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return [] }
        do {
            let items = try await fetchItems(endpoint: searchEndpoint, query: [
                URLQueryItem(name: "term", value: keyword),
                URLQueryItem(name: "country", value: "TW"),
                URLQueryItem(name: "media", value: "music"),
                URLQueryItem(name: "entity", value: "musicArtist"),
                URLQueryItem(name: "limit", value: String(clampedLimit(limit))),
            ])
            var seen: Set<String> = []
            var output: [LXCatalogService.LXArtistSummary] = []
            for item in items {
                guard item.wrapperType == "artist",
                      let artistID = item.artistId,
                      let name = item.artistName, !name.isEmpty else { continue }
                let id = String(artistID)
                guard seen.insert(id).inserted else { continue }
                output.append(LXCatalogService.LXArtistSummary(
                    id: id, name: name, avatarURL: nil, source: .am))
            }
            return output
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw LXCatalogError.unavailable
        }
    }

    /// 专辑搜索（entity=album）。iTunes 无官方 total，恒为 nil。
    /// 失败静默返回空数组。
    static func searchAlbums(keyword: String, limit: Int) async throws -> (albums: [LXCatalogService.LXArtistAlbum], total: Int?) {
        let keyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return ([], nil) }
        do {
            let items = try await fetchItems(endpoint: searchEndpoint, query: [
                URLQueryItem(name: "term", value: keyword),
                URLQueryItem(name: "country", value: "TW"),
                URLQueryItem(name: "media", value: "music"),
                URLQueryItem(name: "entity", value: "album"),
                URLQueryItem(name: "limit", value: String(clampedLimit(limit))),
            ])
            return (albums(from: items), nil)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw LXCatalogError.unavailable
        }
    }

    // MARK: - Artist / Album

    /// 歌手歌曲（lookup artistId + entity=song）。iTunes 无分页，
    /// limit≤200 为一次性上限，超出部分取不到。
    static func artistSongs(artistID: String, limit: Int) async throws -> [Track] {
        let artistID = artistID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Int(artistID) != nil else { throw LXCatalogError.invalidResponse }
        let items = try await fetchItems(endpoint: lookupEndpoint, query: [
            URLQueryItem(name: "id", value: artistID),
            URLQueryItem(name: "entity", value: "song"),
            URLQueryItem(name: "country", value: "TW"),
            URLQueryItem(name: "limit", value: String(clampedLimit(limit))),
        ])
        return tracks(from: items)
    }

    /// 歌手专辑（lookup artistId + entity=album）。首条为歌手
    /// 本体（wrapperType=artist），按 collection 过滤。失败
    /// 静默返回空数组。
    static func artistAlbums(artistID: String, limit: Int) async -> [LXCatalogService.LXArtistAlbum] {
        let artistID = artistID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Int(artistID) != nil else { return [] }
        do {
            let items = try await fetchItems(endpoint: lookupEndpoint, query: [
                URLQueryItem(name: "id", value: artistID),
                URLQueryItem(name: "entity", value: "album"),
                URLQueryItem(name: "country", value: "TW"),
                URLQueryItem(name: "limit", value: String(clampedLimit(limit))),
            ])
            return albums(from: items)
        } catch {
            return []
        }
    }

    /// 专辑曲目（lookup collectionId + entity=song）。首条为
    /// 专辑本体（wrapperType=collection），按 track 过滤，并按
    /// 碟号/曲号排序。
    static func albumTracks(albumID: String) async throws -> [Track] {
        let albumID = albumID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Int(albumID) != nil else { throw LXCatalogError.invalidResponse }
        let items = try await fetchItems(endpoint: lookupEndpoint, query: [
            URLQueryItem(name: "id", value: albumID),
            URLQueryItem(name: "entity", value: "song"),
            URLQueryItem(name: "country", value: "TW"),
            URLQueryItem(name: "limit", value: "200"),
        ])
        let trackItems: [ITunesItem] = items.filter { item -> Bool in
            item.wrapperType == "track" && item.trackId != nil
        }
        let sorted: [ITunesItem] = trackItems.sorted { lhs, rhs -> Bool in
            let lhsDisc = lhs.discNumber ?? 1
            let rhsDisc = rhs.discNumber ?? 1
            if lhsDisc != rhsDisc { return lhsDisc < rhsDisc }
            return (lhs.trackNumber ?? 0) < (rhs.trackNumber ?? 0)
        }
        return tracks(from: sorted)
    }

    // MARK: - Mapping

    private static func tracks(from items: [ITunesItem]) -> [Track] {
        let mapped: [Track] = items.compactMap { item -> Track? in
            guard item.wrapperType == "track",
                  let trackID = item.trackId,
                  let name = item.trackName, !name.isEmpty else { return nil }
            let artistName = item.artistName ?? ""
            let artist = ArtistRef(
                id: item.artistId ?? 0,
                name: artistName,
                picUrl: nil,
                providerID: item.artistId.map { value -> String in String(value) })
            let album = AlbumRef(
                id: item.collectionId ?? 0,
                name: item.collectionName ?? "",
                picUrl: artwork600(item.artworkUrl100))
            var metadata: [String: String] = [
                "appleTrackId": String(trackID),
            ]
            if let collectionID = item.collectionId {
                metadata["appleCollectionId"] = String(collectionID)
            }
            if let artistID = item.artistId {
                metadata["appleArtistId"] = String(artistID)
            }
            // iTunes rows are 30s previews by source
            // nature; mark previewOnly even when this
            // row carries no preview URL so aggregate
            // ranking never treats it as full audio.
            metadata["previewOnly"] = "1"
            if let preview = item.previewUrl, !preview.isEmpty {
                metadata["previewURL"] = preview
            }
            return Track(
                id: trackID,
                name: name,
                artists: [artist],
                album: album,
                durationMS: item.trackTimeMillis ?? 0,
                source: "am",
                sourceMetadata: metadata)
        }
        return mapped
    }

    private static func albums(from items: [ITunesItem]) -> [LXCatalogService.LXArtistAlbum] {
        let mapped: [LXCatalogService.LXArtistAlbum] = items.compactMap { item -> LXCatalogService.LXArtistAlbum? in
            guard item.wrapperType == "collection",
                  let collectionID = item.collectionId,
                  let name = item.collectionName, !name.isEmpty else { return nil }
            return LXCatalogService.LXArtistAlbum(
                id: String(collectionID),
                name: name,
                coverURL: artwork600(item.artworkUrl100),
                songCount: item.trackCount,
                artistName: item.artistName ?? "",
                source: .am,
                typeText: item.collectionType)
        }
        return mapped
    }

    /// artworkUrl100 的 100x100bb 段改 600x600bb 取大图。
    private static func artwork600(_ url: String?) -> String? {
        guard let url, !url.isEmpty else { return nil }
        return url.replacingOccurrences(of: "100x100bb", with: "600x600bb")
    }

    private static func clampedLimit(_ limit: Int) -> Int {
        min(max(limit, 1), 200)
    }

    // MARK: - Networking

    private static func fetchItems(endpoint: String, query: [URLQueryItem]) async throws -> [ITunesItem] {
        var components = URLComponents(string: endpoint)
        components?.queryItems = query
        guard let url = components?.url else { throw LXCatalogError.invalidResponse }
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let data: Data
        do {
            let (body, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                throw LXCatalogError.unavailable
            }
            data = body
        } catch let error as LXCatalogError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw LXCatalogError.unavailable
        }
        do {
            let decoded = try JSONDecoder().decode(ITunesResponse.self, from: data)
            return decoded.results
        } catch {
            throw LXCatalogError.invalidResponse
        }
    }

    // MARK: - Wire models
    // 字段逐个对照 2026-12-17 实测返回（TW 区 search/lookup）。

    private struct ITunesResponse: Decodable, Sendable {
        let resultCount: Int?
        let results: [ITunesItem]
    }

    private struct ITunesItem: Decodable, Sendable {
        let wrapperType: String?
        let kind: String?
        let artistId: Int?
        let collectionId: Int?
        let trackId: Int?
        let artistName: String?
        let collectionName: String?
        let trackName: String?
        let previewUrl: String?
        let artworkUrl100: String?
        let trackTimeMillis: Int?
        let trackCount: Int?
        let trackNumber: Int?
        let discNumber: Int?
        let collectionType: String?
    }
}

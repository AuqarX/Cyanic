// ScriptPlatform+Capabilities.swift
//
// Adapted from Coda 0.1.7
// `Sources/Coda/Core/Plugins/ScriptPlatform+Capabilities.swift`
// (Wow-CaiCai/Coda), Copyright (C) the Coda authors, licensed under
// the GNU Affero General Public License v3.0 (AGPL-3.0); see
// COPYING in the Coda repository. Capability shapes follow
// PluginSDK/coda.d.ts.
//
// Every method calls the matching plugin member; one the plugin did
// not register throws `PluginPlatformError.unsupported` (and its
// feature is absent from the descriptor, so the interface does not
// ask). Fallbacks mirror Coda's: where a member is optional in the
// contract, a documented stand-in serves instead of an error.
// Conversion to Cyanic models goes through `PluginModelBridge`.

import Foundation

// MARK: - Search and songs

extension ScriptPlatform {
    func search(
        _ keyword: String, kind: PluginSearchKind, limit: Int, offset: Int
    ) async throws -> PluginSearchPage {
        let arguments: [JSONValue] = [
            .string(keyword), .number(Double(limit)), .number(Double(offset)),
        ]
        func page(_ member: String) async throws -> (JSONValue, Int?) {
            let value = try await call("search@1", member, arguments[0], arguments[1], arguments[2])
            return (value, value["total"]?.int)
        }
        switch kind {
        case .songs:
            let (value, total) = try await page("searchSongs")
            return PluginSearchPage(songs: bridge.tracks(value), total: total)
        case .albums:
            let (value, total) = try await page("searchAlbums")
            return PluginSearchPage(albums: bridge.albumSummaries(value), total: total)
        case .artists:
            let (value, total) = try await page("searchArtists")
            return PluginSearchPage(artists: bridge.artistSummaries(value), total: total)
        case .playlists:
            let (value, total) = try await page("searchPlaylists")
            return PluginSearchPage(playlists: bridge.playlistSummaries(value), total: total)
        }
    }

    func searchSuggestions(_ keyword: String, limit: Int) async throws -> [String] {
        guard has("search@1", "suggestions") else { return [] }
        let value = try await call(
            "search@1", "suggestions", .string(keyword), .number(Double(limit)))
        var seen = Set<String>()
        return PluginModelBridge.items(value)
            .compactMap(\.string)
            .filter { !$0.isEmpty && $0 != keyword && seen.insert($0).inserted }
            .prefix(limit)
            .map { $0 }
    }

    /// Songs known by id alone are read back from the plugin
    /// (`songs@1.getSongs`); one it cannot read stays as cached.
    func songDetails(ids: [Int]) async throws -> [Track] {
        var songs = ids.map { bridge.cachedTrack(id: $0) }
        let unnamed = songs.indices.filter { songs[$0]?.name.isEmpty ?? true }
        if has("songs@1", "getSongs") {
            for start in stride(from: 0, to: unnamed.count, by: 500) {
                let chunk = Array(unnamed[start..<min(start + 500, unnamed.count)])
                let request = chunk.map { index -> JSONValue in
                    if let song = songs[index] { return bridge.json(song) }
                    return .object(["id": .string(String(ids[index])), "title": .string("")])
                }
                do {
                    let value = try await call("songs@1", "getSongs", .array(request))
                    let found = Dictionary(
                        bridge.tracks(value).map { ($0.sourceMetadata["songmid"] ?? String($0.id), $0) }
                    ) { first, _ in first }
                    for index in chunk {
                        let nativeID = songs[index]?.sourceMetadata["songmid"] ?? String(ids[index])
                        if let song = found[nativeID] { songs[index] = song }
                    }
                } catch {
                    break
                }
            }
        }
        return songs.compactMap { $0 }
    }
}

// MARK: - Playback

extension ScriptPlatform {
    func stream(for track: Track, quality: AudioQuality) async throws -> PluginStreamInfo? {
        let value: JSONValue
        do {
            value = try await call(
                "playback.audio@1", "getAudioSource",
                bridge.json(track),
                .string(PluginModelBridge.pluginQuality(quality)),
                timeout: runtime.streamTimeout(source: source.id))
        } catch let error as PluginPlatformError where error == .notFound {
            return nil
        }
        guard let url = ScriptAudioSource.streamURL(value) else { return nil }
        return PluginStreamInfo(
            url: url,
            quality: value["quality"]?.string.flatMap(PluginModelBridge.cyanicQuality),
            bitrate: value["bitrate"]?.int,
            size: value["size"]?.int,
            format: value["format"]?.string,
            durationMS: value["durationMs"]?.int)
    }

    func qualityOptions(for track: Track) async throws -> [SourceQualityOption] {
        guard has("playback.audio@1", "qualityOptions") else {
            let listed = registration.value("playback.audio@1", "qualities")?.array ?? []
            return listed.compactMap { item -> SourceQualityOption? in
                guard let quality = item.string.flatMap(PluginModelBridge.cyanicQuality) else { return nil }
                return SourceQualityOption(
                    quality: quality,
                    token: item.string ?? PluginModelBridge.pluginQuality(quality),
                    title: SourceQualityOption.unifiedTitle(
                        quality: quality, provider: platformCode),
                    sourceID: AudioSourceID(rawValue: source.id))
            }
        }
        let value = try await call("playback.audio@1", "qualityOptions", bridge.json(track))
        return ScriptAudioSource.options(value, sourceID: source.id, platformCode: platformCode)
    }

    // MARK: - Lyrics

    /// Raw plugin lyrics only; conversion to `LyricResponse` and
    /// any QRC/KRC decoding happen on the existing lyric chain.
    func lyrics(for track: Track) async throws -> PluginLyrics {
        bridge.lyrics(try await call("lyrics@1", "getLyrics", bridge.json(track)))
    }
}

// MARK: - Library

extension ScriptPlatform {
    func userPlaylists() async throws -> [PlaylistSummary] {
        bridge.playlistSummaries(try await call("library@1", "getUserPlaylists"))
    }

    func likedSongs() async throws -> [Track] {
        guard has("library@1", "getLikedSongs") else {
            guard let liked = try await userPlaylists().first(where: { $0.specialType == 5 }) else {
                return []
            }
            return try await playlistDetail(id: liked.id).detail.tracks
        }
        return bridge.tracks(try await call("library@1", "getLikedSongs"))
    }

    func savedAlbums() async throws -> [AlbumSummary] {
        guard has("library@1", "getUserAlbums") else { return [] }
        return bridge.albumSummaries(try await call("library@1", "getUserAlbums"))
    }

    func followedArtists() async throws -> [ArtistSummary] {
        guard has("library@1", "getFollowedArtists") else { return [] }
        return bridge.artistSummaries(try await call("library@1", "getFollowedArtists"))
            .map { summary in
                ArtistSummary(
                    id: summary.id, name: summary.name, picUrl: summary.picUrl,
                    albumSize: summary.albumSize, musicSize: summary.musicSize,
                    briefDesc: summary.briefDesc, alias: summary.alias, followed: true)
            }
    }

    func recentSongs(limit: Int) async throws -> [PluginRecentPlay] {
        let value = try await call(
            "library@1", "getRecentSongs", .number(Double(limit)))
        let now = Date()
        return PluginModelBridge.items(value).enumerated().compactMap { index, item in
            guard let track = bridge.track(item["song"] ?? item) else { return nil }
            let playedAt = item["playedAt"]?.double
                .map { Date(timeIntervalSince1970: $0 / 1000) }
                ?? now.addingTimeInterval(-Double(index))
            return PluginRecentPlay(track: track, playedAt: playedAt)
        }
    }
}

// MARK: - Catalog

extension ScriptPlatform {
    func playlistDetail(id: Int) async throws -> PluginPlaylistContent {
        let value = try await call(
            "catalog@1", "getPlaylistDetail", bridge.json(playlistID: id))
        let songs = bridge.tracks(value["songs"] ?? value)
        var name = ""
        var coverURL: String?
        var description: String?
        var playCount = 0
        var trackCount = songs.count
        var creator: PlaylistCreator?
        if let returned = value["playlist"] {
            if let summary = bridge.playlistSummary(returned) {
                name = summary.name
                coverURL = summary.coverURL
                playCount = summary.playCount
                trackCount = summary.trackCount > 0 ? summary.trackCount : songs.count
                creator = summary.creator
            }
            description = returned["description"]?.string
        }
        let flags = bridge.flags(forPlaylist: id)
        // The echoed playlist may still lack a cover or a
        // real total (fix166): the first song's cover
        // stands in for the immersive background, and the
        // registered summary's count stands in for the
        // total so truncation stays detectable upstream.
        if coverURL == nil { coverURL = songs.first?.album.picUrl }
        if trackCount <= songs.count, let known = flags.trackCount, known > trackCount {
            trackCount = known
        }
        if name.isEmpty, let known = flags.name { name = known }
        let liked = value["isLiked"]?.bool ?? flags.isLiked
        // Someone else's 「我喜欢」 is flagged as liked too, so a
        // known owner decides ownership.
        let owner = flags.ownerID.flatMap { $0.isEmpty ? nil : $0 }
        let owned = value["isOwned"]?.bool
            ?? flags.isOwned
            ?? (hasSession && (owner.map { $0 == activeUserID } ?? liked))
        let subscribed = value["isSubscribed"]?.bool ?? flags.isSubscribed ?? false
        let detail = PlaylistDetail(
            id: id,
            name: name,
            coverImgUrl: coverURL,
            creator: creator,
            description: description ?? flags.description,
            trackCount: trackCount,
            playCount: playCount,
            subscribedCount: 0,
            subscribed: subscribed,
            trackIds: songs.map { TrackIDRef(id: $0.id) },
            tracks: songs,
            specialType: liked ? 5 : 0,
            updateTime: 0)
        return PluginPlaylistContent(
            detail: detail,
            isOwned: owned,
            isLiked: liked,
            isChart: flags.kind == "chart",
            isRadio: flags.kind == "radio")
    }

    func albumDetail(id: Int) async throws -> AlbumDetailResponse {
        let value = try await call(
            "catalog@1", "getAlbumDetail", bridge.json(albumID: id))
        let info = value["album"] ?? .null
        let summary = bridge.albumSummary(info)
        let songs = bridge.tracks(value["songs"])
        let artist = bridge.artistSummaries(
            info["artists"] ?? info["artist"].map { .array([$0]) }).first
        let detail = AlbumDetail(
            id: id,
            name: summary?.name ?? "",
            picUrl: summary?.picUrl,
            artist: artist,
            publishTime: summary?.publishTime ?? 0,
            description: info["description"]?.string,
            company: info["company"]?.string,
            size: songs.count,
            subType: summary?.subType)
        return AlbumDetailResponse(album: detail, songs: songs)
    }

    func artistDetail(id: Int) async throws -> PluginArtistPage {
        let value = try await call(
            "catalog@1", "getArtistDetail", bridge.json(artistID: id))
        let info = value["artist"] ?? .null
        let summary = bridge.artistSummary(info) ?? ArtistSummary(
            id: id, name: info["name"]?.string ?? "", picUrl: nil,
            albumSize: 0, musicSize: 0, briefDesc: nil, alias: [], followed: false)
        return PluginArtistPage(
            artist: summary,
            hotSongs: bridge.tracks(value["songs"]))
    }

    func artistAlbums(
        id: Int, limit: Int, offset: Int
    ) async throws -> (albums: [AlbumSummary], hasMore: Bool, total: Int?) {
        let value = try await call(
            "catalog@1", "getArtistAlbums", bridge.json(artistID: id),
            .number(Double(limit)), .number(Double(offset)))
        let albums = bridge.albumSummaries(value)
        // fix170: surface the official album total and
        // derive hasMore from it before the page-size
        // guess, same as artistTracks — a capped batch
        // must not read as exhausted under a larger total.
        // A "total" below offset+returned cannot be a
        // total (a bare per-page count misread as one):
        // discard it so the service falls back to the
        // artist-detail total instead of truncating.
        let rawTotal = value["total"]?.int ?? value["totalCount"]?.int
            ?? value["count"]?.int ?? value["albumCount"]?.int
        let total = rawTotal.flatMap { $0 >= offset + albums.count ? $0 : nil }
        let hasMore = value["hasMore"]?.bool
            ?? total.map { offset + albums.count < $0 }
            ?? (albums.count >= limit)
        return (albums, hasMore, total)
    }

    /// Artist songs page (fix170): surfaces the plugin's
    /// official total when it sends one (total/totalCount/
    /// count/songCount), and derives hasMore from that
    /// total before falling back to the page-size guess —
    /// a plugin that caps its batch below the requested
    /// limit must not read as exhausted while its own
    /// total says more songs exist.
    func artistTracks(
        id: Int, limit: Int, offset: Int
    ) async throws -> (name: String, tracks: [Track], hasMore: Bool, total: Int?) {
        guard has("catalog@1", "getArtistTracks") else {
            let page = try await artistDetail(id: id)
            let total = page.artist.musicSize > 0 ? page.artist.musicSize : nil
            return (page.artist.name, offset == 0 ? page.hotSongs : [], false, total)
        }
        let value = try await call(
            "catalog@1", "getArtistTracks", bridge.json(artistID: id),
            .number(Double(limit)), .number(Double(offset)))
        let songs = bridge.tracks(value["items"] ?? value)
        // Same misread guard as artistAlbums: a "total"
        // below offset+returned is a per-page count, not
        // a total — discard it so the service falls back
        // to the artist-detail songCount.
        let rawTotal = value["total"]?.int ?? value["totalCount"]?.int
            ?? value["count"]?.int ?? value["songCount"]?.int
        let total = rawTotal.flatMap { $0 >= offset + songs.count ? $0 : nil }
        let hasMore = value["hasMore"]?.bool
            ?? total.map { offset + songs.count < $0 }
            ?? (songs.count >= limit)
        return (value["name"]?.string ?? "", songs, hasMore, total)
    }

    func similarArtists(id: Int) async throws -> [ArtistSummary] {
        bridge.artistSummaries(try await call(
            "catalog@1", "getSimilarArtists", bridge.json(artistID: id)))
    }

    func similarSongs(id: Int, limit: Int) async throws -> [Track] {
        guard let track = bridge.cachedTrack(id: id) else {
            throw PluginPlatformError.notFound
        }
        return bridge.tracks(try await call(
            "catalog@1", "getSimilarSongs", bridge.json(track),
            .number(Double(limit))))
    }

    func artistAliases(id: Int) async throws -> [String] {
        guard has("catalog@1", "getArtistAliases") else { return [] }
        let value = try await call(
            "catalog@1", "getArtistAliases", bridge.json(artistID: id))
        return (value.array ?? []).compactMap(\.string).filter { !$0.isEmpty }
    }

    /// Without a direct cover member, the detail page's cover.
    func playlistCover(id: Int) async throws -> String? {
        if has("catalog@1", "getPlaylistCover") {
            return try await call(
                "catalog@1", "getPlaylistCover", bridge.json(playlistID: id)).string
        }
        let detail = try await playlistDetail(id: id).detail
        return detail.coverImgUrl ?? detail.tracks.first?.album.picUrl
    }
}

// MARK: - Recommendations

extension ScriptPlatform {
    func dailySongs() async throws -> [Track] {
        if has("recommendations@1", "getDailySongs") {
            return bridge.tracks(try await call("recommendations@1", "getDailySongs"))
        }
        return try await recommendedSongs()
    }

    func recommendedSongs() async throws -> [Track] {
        if has("recommendations@1", "getRecommendedSongs") {
            return bridge.tracks(try await call("recommendations@1", "getRecommendedSongs"))
        }
        if has("recommendations@1", "getDailySongs") {
            return bridge.tracks(try await call("recommendations@1", "getDailySongs"))
        }
        // 旧版插件未实现 getDailySongs 时回退官方推荐流，
        // 不再报 unsupported（重装新版插件后走每日推荐）。
        return try await personalFM()
    }

    func personalFM() async throws -> [Track] {
        bridge.tracks(try await call("recommendations@1", "getPersonalFm"))
    }

    func recommendedPlaylists(limit: Int) async throws -> [PlaylistSummary] {
        bridge.playlistSummaries(try await call(
            "recommendations@1", "getRecommendedCollections",
            .number(Double(limit))))
    }

    func dislikeSong(id: Int, fromDaily: Bool) async throws -> Track? {
        guard let track = bridge.cachedTrack(id: id) else {
            throw PluginPlatformError.notFound
        }
        let value = try await call(
            "recommendations@1", "dislikeSong",
            bridge.json(track), .string(fromDaily ? "daily" : "fm"))
        guard fromDaily else { return nil }
        guard let replacement = bridge.track(value) else {
            throw PluginPlatformError.notFound
        }
        return replacement
    }

    func intelligenceList(songID: Int, playlistID: Int?) async throws -> [Track] {
        guard let track = bridge.cachedTrack(id: songID) else {
            throw PluginPlatformError.notFound
        }
        let playlist: JSONValue = playlistID.map { bridge.json(playlistID: $0) } ?? .null
        return bridge.tracks(try await call(
            "recommendations@1", "getIntelligenceList",
            bridge.json(track), playlist))
    }
}

// MARK: - Explore

extension ScriptPlatform {
    private static func mapShelves(_ items: [JSONValue]) -> [PluginExploreShelf] {
        items.compactMap { shelf in
            guard let id = shelf["id"]?.string, let title = shelf["title"]?.string else { return nil }
            return PluginExploreShelf(
                id: id, title: title,
                tier: PluginExploreShelf.Tier(rawValue: shelf["tier"]?.string ?? "") ?? .styles)
        }
    }

    var exploreShelves: [PluginExploreShelf] {
        dynamicExploreShelves
            ?? Self.mapShelves(registration.value("explore@1", "shelves")?.array ?? [])
    }

    func refreshExploreShelves() async -> Bool? {
        guard has("explore@1", "getShelves") else { return false }
        guard let value = try? await call("explore@1", "getShelves") else { return nil }
        let fresh = Self.mapShelves(PluginModelBridge.items(value))
        guard !fresh.isEmpty, fresh != exploreShelves else { return false }
        dynamicExploreShelves = fresh
        return true
    }

    func explorePage(
        shelfID: String, offset: Int, limit: Int
    ) async throws -> PluginExplorePage {
        let value = try await call(
            "explore@1", "getSectionItems", .string(shelfID),
            .number(Double(offset)), .number(Double(limit)))
        let playlists = bridge.playlistSummaries(value)
        let hasMore = value["hasMore"]?.bool ?? (playlists.count >= limit)
        return PluginExplorePage(
            playlists: playlists,
            nextOffset: hasMore ? offset + limit : nil)
    }
}

// MARK: - Mutations

extension ScriptPlatform {
    func setLiked(_ track: Track, liked: Bool) async throws {
        _ = try await call("mutations@1", "likeSong", bridge.json(track), .bool(liked))
    }

    func createPlaylist(name: String, isPrivate: Bool) async throws -> PlaylistSummary {
        let value = try await call(
            "mutations@1", "createPlaylist", .string(name), .bool(isPrivate))
        guard let summary = bridge.playlistSummary(value) else {
            throw PluginPlatformError.malformed("createPlaylist returned no playlist")
        }
        var flags = bridge.flags(forPlaylist: summary.id)
        flags.isOwned = true
        flags.ownerID = flags.ownerID ?? activeUserID
        bridge.setFlags(flags, forPlaylist: summary.id)
        return summary
    }

    func deletePlaylist(id: Int) async throws {
        _ = try await call(
            "mutations@1", "deletePlaylist", bridge.json(playlistID: id))
    }

    func renamePlaylist(id: Int, name: String) async throws -> String {
        try await call(
            "mutations@1", "renamePlaylist",
            bridge.json(playlistID: id), .string(name)).string ?? name
    }

    func updatePlaylistTracks(id: Int, tracks: [Track], adding: Bool) async throws {
        _ = try await call(
            "mutations@1", "updatePlaylistTracks",
            bridge.json(playlistID: id),
            .array(tracks.map { bridge.json($0) }),
            .bool(adding))
    }

    func setPlaylistSubscribed(id: Int, subscribed: Bool) async throws {
        _ = try await call(
            "mutations@1", "subscribePlaylist",
            bridge.json(playlistID: id), .bool(subscribed))
        var flags = bridge.flags(forPlaylist: id)
        flags.isSubscribed = subscribed
        bridge.setFlags(flags, forPlaylist: id)
    }

    func setAlbumSaved(id: Int, saved: Bool) async throws {
        _ = try await call(
            "mutations@1", "subscribeAlbum", bridge.json(albumID: id), .bool(saved))
    }

    func isAlbumSaved(id: Int) async throws -> Bool? {
        guard has("mutations@1", "isAlbumSubscribed") else { return nil }
        return try await call(
            "mutations@1", "isAlbumSubscribed", bridge.json(albumID: id)).bool
    }

    func setArtistFollowed(id: Int, followed: Bool) async throws {
        _ = try await call(
            "mutations@1", "followArtist", bridge.json(artistID: id), .bool(followed))
    }

    /// Without a direct check, the followed-artists list decides.
    func isArtistFollowed(id: Int) async throws -> Bool {
        if has("mutations@1", "isArtistFollowed") {
            return try await call(
                "mutations@1", "isArtistFollowed", bridge.json(artistID: id)).bool ?? false
        }
        guard has("library@1", "getFollowedArtists") else {
            throw PluginPlatformError.unsupported(
                capability: "mutations@1", member: "isArtistFollowed")
        }
        return try await followedArtists().contains { $0.id == id }
    }
}

// MARK: - Home

extension ScriptPlatform {
    func homeFeed(refresh: Bool) async throws -> [String: PluginHomeContent] {
        let value = try await call("coda.home@1", "getHomeFeed", .bool(refresh))
        var content: [String: PluginHomeContent] = [:]
        for block in descriptor.homeBlocks {
            guard let entry = value[block.slot] else { continue }
            switch block.layout {
            case .songs:
                content[block.slot] = .songs(bridge.tracks(entry))
            case .playlists:
                var seen = Set<Int>()
                content[block.slot] = .playlists(
                    bridge.playlistSummaries(entry).filter { seen.insert($0.id).inserted })
            }
        }
        return content
    }

    func homeSongs(areaID: Int) async throws -> [Track] {
        if has("coda.home@1", "getHomeSongs") {
            return bridge.tracks(try await call(
                "coda.home@1", "getHomeSongs", .number(Double(areaID))))
        }
        guard areaID == 0,
              has("recommendations@1", "getRecommendedSongs")
                || has("recommendations@1", "getDailySongs") else {
            throw PluginPlatformError.unsupported(
                capability: "coda.home@1", member: "getHomeSongs")
        }
        return try await recommendedSongs()
    }

    func isDailyPlaylist(_ id: Int) -> Bool {
        bridge.flags(forPlaylist: id).isDaily
    }

    func listeningScenes() async throws -> [PluginListeningScene] {
        let value = try await call("coda.home@1", "getListeningScenes")
        return PluginModelBridge.items(value).compactMap { entry in
            guard let title = entry["title"]?.string, !title.isEmpty,
                  let mode = entry["mode"]?.string, !mode.isEmpty else { return nil }
            return PluginListeningScene(
                title: title, mode: mode, sceneID: entry["sceneId"]?.int)
        }
    }

    func sceneFeed(_ request: PluginSceneFeedRequest) async throws -> PluginSceneFeedPage {
        var object: [String: JSONValue] = [
            "state": .object([
                "startedAt": .number(Double(request.state.startedAt)),
                "requestCount": .number(Double(request.state.requestCount)),
                "cursor": .string(request.state.cursor),
                "hasMore": .bool(request.state.hasMore),
            ]),
            "excluding": .array(request.excluding.sorted().map(JSONValue.string)),
            "played": .array(request.played.map { played in
                .object([
                    "media_id": .string(played.mediaID),
                    "type": .string(played.type),
                    "duration": .number(played.duration),
                    "played_mills": .number(played.playedMS),
                ])
            }),
        ]
        switch request.kind {
        case .scene(let scene):
            object["kind"] = "scene"
            object["scene"] = .object([
                "title": .string(scene.title),
                "mode": .string(scene.mode),
                "sceneId": scene.sceneID.map { .number(Double($0)) } ?? .null,
            ])
        case .radio(let id, let flowType, let triggerInfo):
            object["kind"] = "radio"
            object["radio"] = .object([
                "id": .string(id),
                "flowType": .number(Double(flowType)),
                "triggerInfo": .string(triggerInfo),
            ])
        }
        let value = try await call("coda.home@1", "getSceneFeed", .object(object))
        var next = request.state
        if let state = value["state"] {
            if let count = state["requestCount"]?.int { next.requestCount = count }
            if let cursor = state["cursor"]?.string { next.cursor = cursor }
            if let hasMore = state["hasMore"]?.bool { next.hasMore = hasMore }
            if let startedAt = state["startedAt"]?.int { next.startedAt = Int64(startedAt) }
        }
        return PluginSceneFeedPage(songs: bridge.tracks(value["songs"]), state: next)
    }
}

// MARK: - Charts

extension ScriptPlatform {
    func toplists() async throws -> [PlaylistSummary] {
        bridge.playlistSummaries(try await call("coda.charts@1", "getToplists"))
            .map { summary in
                var flags = bridge.flags(forPlaylist: summary.id)
                flags.kind = "chart"
                bridge.setFlags(flags, forPlaylist: summary.id)
                return summary
            }
    }

    func toplistPreview(id: Int, timeout: TimeInterval?) async throws -> PluginToplistPreview? {
        guard has("coda.charts@1", "getToplistPreview") else { return nil }
        let value = try await call(
            "coda.charts@1", "getToplistPreview", bridge.json(playlistID: id), timeout: timeout)
        var songs: [Track] = []
        var previousRanks: [Int: Int] = [:]
        var growthRatios: [Int: Double] = [:]
        for row in PluginModelBridge.items(value).prefix(10) {
            guard let track = bridge.track(row["song"] ?? row) else { continue }
            songs.append(track)
            if let rank = row["previousRank"]?.int { previousRanks[track.id] = rank }
            if let ratio = row["growthRatio"]?.double { growthRatios[track.id] = ratio }
        }
        guard !songs.isEmpty else { return nil }
        return PluginToplistPreview(
            songs: songs, previousRanks: previousRanks, growthRatios: growthRatios)
    }

    /// Cyanic's chart row model, built from a chart summary and its
    /// preview (stage 3's chart page consumes `ToplistItem`).
    /// 批量映射榜单摘要（纯本地转换、无 invoke）：在一次
    /// 隔离跳变内完成全部映射，预览行改由按需批量拉取
    /// 回填，不再逐张串行 invoke。
    func toplistItems(summaries: [PlaylistSummary]) -> [ToplistItem] {
        summaries.map { toplistItem(summary: $0, preview: nil) }
    }

    func toplistItem(summary: PlaylistSummary, preview: PluginToplistPreview?) -> ToplistItem {
        ToplistItem(
            id: summary.id,
            name: summary.name,
            coverImgUrl: summary.coverURL,
            updateFrequency: nil,
            tracks: (preview?.songs ?? []).prefix(3).map {
                ToplistTrackPreview(first: $0.name, second: $0.artistNames)
            },
            playCount: summary.playCount)
    }
}

// MARK: - Browse

extension ScriptPlatform {
    func newAlbums(limit: Int, offset: Int) async throws -> [AlbumSummary] {
        bridge.albumSummaries(try await call(
            "coda.browse@1", "getNewAlbums",
            .number(Double(limit)), .number(Double(offset))))
    }

    func topArtists(limit: Int) async throws -> [ArtistSummary] {
        bridge.artistSummaries(try await call(
            "coda.browse@1", "getTopArtists", .number(Double(limit))))
    }

    /// Without categories, recommendations stand in for 「全部」.
    func categoryPlaylists(
        category: String, order: String, limit: Int, offset: Int
    ) async throws -> (playlists: [PlaylistSummary], total: Int?, hasMore: Bool) {
        guard has("coda.browse@1", "getCategoryPlaylists") else {
            guard ["全部", "推荐歌单"].contains(category) else {
                throw PluginPlatformError.unsupported(
                    capability: "coda.browse@1", member: "getCategoryPlaylists")
            }
            return (offset == 0 ? try await recommendedPlaylists(limit: limit) : [], nil, false)
        }
        let value = try await call(
            "coda.browse@1", "getCategoryPlaylists",
            .string(category), .string(order),
            .number(Double(limit)), .number(Double(offset)))
        let playlists = bridge.playlistSummaries(value)
        return (playlists, value["total"]?.int,
                value["hasMore"]?.bool ?? (playlists.count >= limit))
    }

    /// `before` is the plugin's own cursor, passed back as given.
    func highQualityPlaylists(
        category: String, limit: Int, before: Int
    ) async throws -> (playlists: [PlaylistSummary], before: Int?, hasMore: Bool) {
        let value = try await call(
            "coda.browse@1", "getHighQualityPlaylists",
            .string(category), .number(Double(limit)), .number(Double(before)))
        let playlists = bridge.playlistSummaries(value)
        return (playlists, value["before"]?.int,
                value["hasMore"]?.bool ?? (playlists.count >= limit))
    }

    /// Without daily playlists, recommendations stand in.
    func dailyPlaylists() async throws -> [PlaylistSummary] {
        guard has("coda.browse@1", "getDailyCollections") else {
            return try await recommendedPlaylists(limit: 30)
        }
        return bridge.playlistSummaries(try await call("coda.browse@1", "getDailyCollections"))
    }

    func radarPlaylists() async throws -> [PluginRadarPlaylist] {
        let value = try await call("coda.browse@1", "getRadarPlaylists")
        let items = PluginModelBridge.items(value)
        // Pair each item with its own summary before dropping
        // unconvertible entries: zipping items against a compactMapped
        // summary list shifts every subtitle after the first drop.
        return items.compactMap { item in
            bridge.playlistSummary(item).map { summary in
                PluginRadarPlaylist(summary: summary, subtitle: item["subtitle"]?.string)
            }
        }
    }
}

// MARK: - Comments

extension ScriptPlatform {
    func comments(
        for track: Track, sort: PluginCommentSort,
        offset: Int, limit: Int, before: Double
    ) async throws -> PluginCommentsPage {
        let value = try await call(
            "coda.comments@1", "getComments",
            bridge.json(track), .string(sort.rawValue),
            .number(Double(offset)), .number(Double(limit)), .number(before))
        let comments = PluginModelBridge.items(value["comments"])
            .compactMap { bridge.comment($0) }
        let hot = value["hotComments"].map {
            PluginModelBridge.items($0).compactMap { bridge.comment($0) }
        } ?? (sort == .hot ? comments : [])
        DiagnosticLogStore.shared.append(level: .info, category: "评论",
            message: "插件评论已返回",
            detail: "歌曲《\(track.name)》sort=\(sort.rawValue) count=\(comments.count) total=\(value["total"]?.int ?? comments.count)",
            runCategory: .network)
        return PluginCommentsPage(
            comments: comments,
            hotComments: hot,
            total: value["total"]?.int ?? comments.count,
            hasMore: value["hasMore"]?.bool ?? false)
    }

    func postComment(
        track: Track, content: String, replyingTo commentID: String?
    ) async throws {
        _ = try await call(
            "coda.comments@1", "postComment",
            bridge.json(track), .string(content),
            commentID.map(JSONValue.string) ?? .null)
    }

    func likeComment(track: Track, commentID: String, liked: Bool) async throws {
        _ = try await call(
            "coda.comments@1", "likeComment",
            bridge.json(track), .string(commentID), .bool(liked))
    }

    func deleteComment(track: Track, commentID: String) async throws {
        _ = try await call(
            "coda.comments@1", "deleteComment",
            bridge.json(track), .string(commentID))
    }
}

// MARK: - Cloud

extension ScriptPlatform {
    func cloudTracks() async throws -> PluginCloudPage {
        let value = try await call("coda.cloud@1", "getCloudTracks")
        var items: [CloudSongItem] = []
        var entries: [Int: JSONValue] = [:]
        for item in PluginModelBridge.items(value) {
            let songValue = item["song"].flatMap { $0 == .null ? nil : $0 } ?? item
            if let track = bridge.track(songValue) {
                entries[track.id] = item["cloudId"] ?? .null
                items.append(CloudSongItem(
                    songId: track.id,
                    songName: track.name,
                    artist: track.artistNames,
                    fileSize: item["fileSize"]?.int ?? 0,
                    simpleSong: track))
            } else if let fileID = item["fileId"]?.string, !fileID.isEmpty,
                      let fileName = item["fileName"]?.string {
                // A drive file the platform could not match to a song.
                items.append(CloudSongItem(
                    songId: PluginModelBridge.intID("cloudFile:\(fileID)"),
                    songName: fileName,
                    artist: nil,
                    fileSize: item["fileSize"]?.int ?? 0,
                    simpleSong: nil))
            }
        }
        cloudEntries = entries
        return PluginCloudPage(
            items: items,
            hasMore: value["hasMore"]?.bool ?? false,
            size: value["size"]?.double.map { Int64($0) },
            maxSize: value["maxSize"]?.double.map { Int64($0) })
    }

    func uploadCloudFile(at url: URL) async throws {
        let handle = runtime.registerFile(url)
        _ = try await call(
            "coda.cloud@1", "uploadCloudFile", .string(handle),
            timeout: PluginRuntime.uploadTimeout)
    }

    func deleteCloudTrack(_ track: Track) async throws {
        let entry = cloudEntries[track.id] ?? .null
        _ = try await call(
            "coda.cloud@1", "deleteCloudTrack", bridge.json(track), entry)
        cloudEntries[track.id] = nil
    }
}

// MARK: - Statistics

extension ScriptPlatform {
    private func playRecords(_ value: JSONValue) -> [PlayRecordItem] {
        PluginModelBridge.items(value).compactMap { item in
            guard let track = bridge.track(item["song"] ?? item) else { return nil }
            return PlayRecordItem(
                playCount: item["playCount"]?.int ?? 0, score: 0, song: track)
        }
    }

    func playRanking(userID: String?, week: Bool) async throws -> [PlayRecordItem] {
        let user: JSONValue = userID.map(JSONValue.string) ?? .null
        return playRecords(try await call(
            "coda.stats@1", "getPlayRanking", user, .bool(week)))
    }

    func listeningRank(period: Int) async throws -> [PlayRecordItem] {
        playRecords(try await call(
            "coda.stats@1", "getListeningRank", .number(Double(period))))
    }

    func profileStatistics(userID: String) async throws -> PluginProfileStatistics {
        let value = try await call(
            "coda.stats@1", "getProfileStatistics", .string(userID))
        // Protocol keys first, nested containers and
        // platform spellings as fallbacks (fix170): a
        // count the plugin returned under a wrapper or a
        // QQ-native name must not read as absent.
        return PluginProfileStatistics(
            level: PluginModelBridge.countField(value, keys: ["level", "Level"]),
            listenSongs: PluginModelBridge.countField(value, keys: [
                "listenSongs", "listenCount", "listenNum", "songCount",
                "playCount", "ListenCount", "ListenNum", "SongCount"]),
            follows: PluginModelBridge.countField(value, keys: [
                "follows", "follow", "following", "followNum", "followCount",
                "FollowCount", "FollowNum", "FollowingCount"]),
            followeds: PluginModelBridge.countField(value, keys: [
                "followeds", "fans", "follower", "followers", "fansNum",
                "fansCount", "followerCount", "FansCount", "FansNum",
                "FollowerCount"]),
            playlistCount: PluginModelBridge.countField(value, keys: [
                "playlistCount", "playlistBeSubscribedCount"]))
    }

    /// The session profile with statistics merged in (the account
    /// card's numbers; absent statistics stay 0, shown as 「—」).
    func enrichedSessionProfile() async -> UserProfile? {
        guard let profile = sessionProfile else { return nil }
        guard has("coda.stats@1", "getProfileStatistics") else {
            DiagnosticLogStore.shared.append(level: .warning, category: "账号卡",
                message: "关注/粉丝未取", detail: "插件未声明 coda.stats@1/getProfileStatistics", runCategory: .network)
            return profile
        }
        let stats: PluginProfileStatistics
        do {
            stats = try await profileStatistics(userID: activeUserID)
        } catch {
            DiagnosticLogStore.shared.append(level: .warning, category: "账号卡",
                message: "关注/粉丝取数失败", detail: "error=\(error.localizedDescription)", runCategory: .network)
            return profile
        }
        DiagnosticLogStore.shared.append(level: .info, category: "账号卡",
            message: "关注/粉丝已取",
            detail: "follows=\(stats.follows.map(String.init) ?? "无") followeds=\(stats.followeds.map(String.init) ?? "无")（无=官方字段缺失，显示—）",
            runCategory: .network)
        return UserProfile(
            userId: profile.userId,
            nickname: profile.nickname,
            avatarUrl: profile.avatarUrl,
            backgroundUrl: profile.backgroundUrl,
            signature: profile.signature,
            vipType: profile.vipType,
            level: stats.level ?? profile.level,
            follows: stats.follows ?? profile.follows,
            followeds: stats.followeds ?? profile.followeds,
            listenSongs: stats.listenSongs ?? profile.listenSongs,
            playlistBeSubscribedCount: profile.playlistBeSubscribedCount)
    }
}

// MARK: - Reports

extension ScriptPlatform {
    /// Hands one playback event to `reports@1.reportPlayback`.
    /// Fire-and-forget: a reporting failure never breaks playback.
    /// Retained as the capability surface only — the host no
    /// longer dispatches listening segments here (fix170: the
    /// built-in NCBL reporter is the sole reporter, so no
    /// segment is ever reported twice).
    func reportPlayback(_ event: PluginPlaybackEvent) async -> Bool {
        guard has("reports@1", "reportPlayback"), hasSession else { return false }
        let object: [String: JSONValue] = [
            "type": .string(event.kind == .start ? "start" : "end"),
            "song": bridge.json(event.track),
            "position": .number(event.position),
            "progress": .number(event.progress),
            "duration": .number(event.duration),
            "completed": .bool(event.completed),
            "quality": event.quality.map(JSONValue.string) ?? .null,
        ]
        do {
            _ = try await call("reports@1", "reportPlayback", .object(object))
            return true
        } catch {
            return false
        }
    }

    func recentPlay(_ track: Track) async {
        guard has("reports@1", "recentPlay"), hasSession else {
            DiagnosticLogStore.shared.append(level: .warning, category: "最近播放",
                message: "汽水最近播放未调用",
                detail: "歌曲《\(track.name)》hasCapability=\(has("reports@1", "recentPlay")) hasSession=\(hasSession)",
                runCategory: .network)
            return
        }
        do {
            _ = try await call("reports@1", "recentPlay", bridge.json(track))
            DiagnosticLogStore.shared.append(level: .info, category: "最近播放",
                message: "汽水最近播放已写入", detail: "歌曲《\(track.name)》", runCategory: .network)
        } catch {
            DiagnosticLogStore.shared.append(level: .warning, category: "最近播放",
                message: "汽水最近播放写入失败",
                detail: "歌曲《\(track.name)》error=\(error.localizedDescription)", runCategory: .network)
        }
    }
}

/// Playback reporter shell retained for the stage 3 player
/// wiring shape. Dispatch is disabled (fix170): listening
/// segments report only through the built-in NCBL reporter,
/// so `begin`/`finish` never hand events to the plugin —
/// exactly one reporter is live, and it is not this one.
@MainActor
final class PluginPlayReporter {
    private weak var platform: ScriptPlatform?
    private var current: Track?

    init(platform: ScriptPlatform) { self.platform = platform }

    func begin(track: Track, position: TimeInterval, quality: String?) {
        current = nil
    }

    func finish(position: TimeInterval, progress: Double, duration: TimeInterval, completed: Bool) {
        current = nil
    }

    func flush(position: TimeInterval) {
        finish(position: position, progress: 0, duration: 0, completed: false)
    }

    func skipCurrent() { current = nil }
}

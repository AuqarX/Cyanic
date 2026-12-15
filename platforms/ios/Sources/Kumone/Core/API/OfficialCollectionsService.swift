import Foundation

/// Unified official-collections layer for the four account platforms
/// （网易云 / QQ / 酷狗 / 汽水）.
///
/// Reads and writes go through each provider's official endpoints with the
/// signed-in session. Every write is verified by reading the official state
/// back; only then is the local `FavoritesStore` mirror updated, so the
/// local state never pretends an official change succeeded.
@MainActor
enum OfficialCollectionsService {

    struct AlbumItem: Identifiable, Hashable {
        /// Provider album id (NetEase numeric id as text, QQ albummid, Qishui id).
        let id: String
        let name: String
        let coverURL: String?
        let artistName: String
        let source: LXCatalogPlatform
        /// Release year when the provider exposes one (NetEase
        /// `publishTime`); nil for platforms without year data.
        var year: Int? = nil
    }

    struct ArtistItem: Identifiable, Hashable {
        /// Provider artist id (NetEase numeric id as text, QQ singermid,
        /// Kugou singerid, Qishui artist id).
        let id: String
        let name: String
        let avatarURL: String?
        let source: LXCatalogPlatform
    }

    struct PlaylistItem: Identifiable, Hashable {
        /// LX detail id used for navigation and as the local-mirror key
        /// (Kugou keeps the catalogue `id_<specialid>` form when known).
        let id: String
        let name: String
        let coverURL: String?
        let trackCount: Int
        let source: LXCatalogPlatform
        /// Kugou account gid for rows whose special id is unknown; those
        /// open through the account cloud-playlist page instead.
        var cloudGID: String? = nil
    }

    struct Collections {
        var albums: [AlbumItem] = []
        var artists: [ArtistItem] = []
        var playlists: [PlaylistItem] = []
        /// Per-section read failures. One section failing (e.g. QQ albums
        /// answering code 4000) must not blank the other two sections:
        /// the page shows the error inside the affected tab instead.
        var albumError: String? = nil
        var artistError: String? = nil
        var playlistError: String? = nil

        var hasAnySectionError: Bool {
            albumError != nil || artistError != nil || playlistError != nil
        }

        var failedSectionNames: [String] {
            var names: [String] = []
            if albumError != nil { names.append("专辑") }
            if artistError != nil { names.append("歌手") }
            if playlistError != nil { names.append("歌单") }
            return names
        }
    }

    enum ServiceError: LocalizedError {
        case message(String)

        var errorDescription: String? {
            switch self {
            case .message(let text): return text
            }
        }
    }

    // MARK: - Platform capability

    static func hasOfficialAccount(_ platform: LXCatalogPlatform) -> Bool {
        switch platform {
        case .wy, .tx, .kg, .sd: return true
        case .aggregate: return false
        }
    }

    static func isLoggedIn(_ platform: LXCatalogPlatform) -> Bool {
        switch platform {
        case .wy: return AccountStore.shared.isLoggedIn
        case .tx: return QQMusicSessionStore.shared.isLoggedIn
        case .kg: return KugouSessionStore.shared.isLoggedIn
        case .sd: return QishuiSessionStore.shared.isLoggedIn
        case .aggregate: return false
        }
    }

    // MARK: - Reads

    static func loadCollections(platform: LXCatalogPlatform) async throws -> Collections {
        switch platform {
        case .wy:
            let account = AccountStore.shared
            await account.refreshSublists()
            await account.refreshLibrary()
            return Collections(
                albums: account.likedAlbums.map {
                    AlbumItem(id: String($0.id), name: $0.name, coverURL: $0.picUrl,
                              artistName: $0.artistName, source: .wy,
                              year: albumYear(fromPublishTimeMS: $0.publishTime))
                },
                artists: account.likedArtists.map {
                    ArtistItem(id: String($0.id), name: $0.name, avatarURL: $0.picUrl, source: .wy)
                },
                playlists: account.userPlaylists.filter(\.subscribed).map {
                    PlaylistItem(id: String($0.id), name: $0.name, coverURL: $0.coverURL,
                                 trackCount: $0.trackCount, source: .wy)
                })
        case .tx:
            guard let cookie = await QQMusicSessionStore.shared.freshCookie() else {
                throw ServiceError.message("请先登录 QQ 音乐")
            }
            logCollections("QQ 收藏读取开始", detail: "sections=专辑/歌手/歌单 \(QQMusicAPI.credentialCompleteness(cookie: cookie).logDetail)")
            async let albumsAttempt = attempt { try await QQMusicAPI.shared.collectedAlbums(cookie: cookie) }
            async let singersAttempt = attempt { try await QQMusicAPI.shared.followedSingers(cookie: cookie) }
            async let playlistsAttempt = attempt { try await QQMusicAPI.shared.collectedPlaylists(cookie: cookie) }
            let (albums, albumError) = try await albumsAttempt
            let (singers, artistError) = try await singersAttempt
            let (playlists, playlistError) = try await playlistsAttempt
            let result = Collections(
                albums: (albums ?? []).map {
                    AlbumItem(id: $0.mid, name: $0.name, coverURL: $0.coverURL,
                              artistName: $0.artistName, source: .tx)
                },
                artists: (singers ?? []).map {
                    ArtistItem(id: $0.mid, name: $0.name, avatarURL: $0.avatarURL, source: .tx)
                },
                playlists: (playlists ?? []).map {
                    PlaylistItem(id: $0.id, name: $0.name, coverURL: $0.coverURL,
                                 trackCount: $0.count, source: .tx)
                },
                albumError: albumError, artistError: artistError, playlistError: playlistError)
            logCollections("QQ 收藏读取完成", detail: "albums=\(result.albums.count) artists=\(result.artists.count) playlists=\(result.playlists.count) errors=\(result.failedSectionNames.joined(separator: "/"))", failed: result.hasAnySectionError)
            return result
        case .kg:
            guard let cookie = await kugouCookie() else {
                throw ServiceError.message("请先登录酷狗音乐")
            }
            logCollections("酷狗收藏读取开始", detail: "sections=歌手/歌单（专辑官方未提供）")
            async let singersAttempt = attempt { try await KugouAPI.shared.followedSingers(cookie: cookie) }
            async let rowsAttempt = attempt { try await KugouAPI.shared.accountListRows(cookie: cookie) }
            let (singers, artistError) = try await singersAttempt
            let (rows, playlistError) = try await rowsAttempt
            let collected = (rows ?? []).filter { !$0.isOwn }
            let result = Collections(
                // Kugou exposes no verified official collected-album endpoint.
                albums: [],
                artists: (singers ?? []).map {
                    ArtistItem(id: $0.id, name: $0.name, avatarURL: $0.avatarURL, source: .kg)
                },
                playlists: collected.map {
                    PlaylistItem(id: $0.createListID.isEmpty ? $0.gid : "id_\($0.createListID)",
                                 name: $0.name, coverURL: $0.coverURL,
                                 trackCount: $0.count, source: .kg,
                                 cloudGID: $0.createListID.isEmpty ? $0.gid : nil)
                },
                artistError: artistError, playlistError: playlistError)
            logCollections("酷狗收藏读取完成", detail: "artists=\(result.artists.count) playlists=\(result.playlists.count) errors=\(result.failedSectionNames.joined(separator: "/"))", failed: result.hasAnySectionError)
            return result
        case .sd:
            guard let credential = QishuiSessionStore.shared.credential else {
                throw ServiceError.message("请先登录汽水音乐")
            }
            logCollections("汽水收藏读取开始", detail: "sections=专辑/歌手/歌单")
            async let albumsAttempt = attempt { try await QishuiCatalogService.collectedAlbums(credential: credential) }
            async let artistsAttempt = attempt { try await QishuiCatalogService.collectedArtists(credential: credential) }
            async let playlistsAttempt = attempt { try await QishuiCatalogService.collectedPlaylists(credential: credential) }
            let (albums, albumError) = try await albumsAttempt
            let (artists, artistError) = try await artistsAttempt
            let (playlists, playlistError) = try await playlistsAttempt
            let result = Collections(
                albums: (albums ?? []).map {
                    AlbumItem(id: $0.id, name: $0.name, coverURL: $0.coverURL,
                              artistName: $0.artistName, source: .sd)
                },
                artists: (artists ?? []).map {
                    ArtistItem(id: $0.id, name: $0.name, avatarURL: $0.avatarURL, source: .sd)
                },
                playlists: (playlists ?? []).map {
                    PlaylistItem(id: $0.id, name: $0.name, coverURL: $0.coverURL,
                                 trackCount: $0.trackCount, source: .sd)
                },
                albumError: albumError, artistError: artistError, playlistError: playlistError)
            logCollections("汽水收藏读取完成", detail: "albums=\(result.albums.count) artists=\(result.artists.count) playlists=\(result.playlists.count) errors=\(result.failedSectionNames.joined(separator: "/"))", failed: result.hasAnySectionError)
            return result
        case .aggregate:
            return Collections()
        }
    }

    // MARK: - Artist follow state

    /// Official follow state, or nil when it cannot be determined
    /// (not logged in, no official account, read failed).
    static func artistFollowState(platform: LXCatalogPlatform, artistID: String,
                                  name: String) async -> Bool? {
        guard hasOfficialAccount(platform), isLoggedIn(platform), !artistID.isEmpty else { return nil }
        do {
            switch platform {
            case .wy:
                guard let id = Int(artistID) else { return nil }
                await AccountStore.shared.refreshSublists()
                return AccountStore.shared.likedArtists.contains { $0.id == id }
            case .tx:
                guard let cookie = await QQMusicSessionStore.shared.freshCookie() else { return nil }
                let singers = try await QQMusicAPI.shared.followedSingers(cookie: cookie)
                return singers.contains { $0.mid == artistID }
            case .kg:
                guard let cookie = await kugouCookie() else { return nil }
                let singers = try await KugouAPI.shared.followedSingers(cookie: cookie)
                return singers.contains { $0.id == artistID }
            case .sd:
                guard let credential = QishuiSessionStore.shared.credential else { return nil }
                let artists = try await QishuiCatalogService.collectedArtists(credential: credential)
                return artists.contains { $0.id == artistID || $0.name == name }
            case .aggregate:
                return nil
            }
        } catch {
            return nil
        }
    }

    /// 官方同步歌手关注：官方写→回读验证。只动官方，
    /// 本地意图由动作层先行落盘（本地优先语义）。
    static func syncArtistFollowedOfficially(platform: LXCatalogPlatform, artistID: String,
                                  name: String, avatarURL: String?,
                                  followed: Bool) async throws {
        guard !artistID.isEmpty else {
            throw ServiceError.message("未能识别该歌手在\(platform.displayName)的账号")
        }
        switch platform {
        case .wy:
            guard let id = Int(artistID) else {
                throw ServiceError.message("未能识别该歌手在网易云音乐的账号")
            }
            try await NeteaseAPI.subscribeArtist(id: id, subscribe: followed)
            await AccountStore.shared.refreshSublists()
            guard AccountStore.shared.likedArtists.contains(where: { $0.id == id }) == followed else {
                throw ServiceError.message(followed ? "网易云关注歌手未生效，请稍后重试" : "网易云取消关注未生效，请稍后重试")
            }
        case .tx:
            guard let cookie = await QQMusicSessionStore.shared.freshCookie() else {
                throw ServiceError.message("请先登录 QQ 音乐")
            }
            try await QQMusicAPI.shared.setSingerFollowed(mid: artistID, followed: followed, cookie: cookie)
            let singers = try await QQMusicAPI.shared.followedSingers(cookie: cookie)
            guard singers.contains(where: { $0.mid == artistID }) == followed else {
                throw ServiceError.message(followed ? "QQ 关注歌手未生效，请稍后重试" : "QQ 取消关注未生效，请稍后重试")
            }
        case .kg:
            guard let cookie = await kugouCookie() else {
                throw ServiceError.message("请先登录酷狗音乐")
            }
            try await KugouAPI.shared.setSingerFollowed(id: artistID, followed: followed, cookie: cookie)
            let singers = try await KugouAPI.shared.followedSingers(cookie: cookie)
            guard singers.contains(where: { $0.id == artistID }) == followed else {
                throw ServiceError.message(followed ? "酷狗关注歌手未生效，请稍后重试" : "酷狗取消关注未生效，请稍后重试")
            }
        case .sd:
            guard let credential = QishuiSessionStore.shared.credential else {
                throw ServiceError.message("请先登录汽水音乐")
            }
            // QishuiCatalogService verifies by reading back internally.
            try await QishuiCatalogService.setArtistCollected(id: artistID, collected: followed,
                                                              credential: credential)
        case .aggregate:
            throw ServiceError.message("\(platform.displayName)暂无官方关注接口")
        }
    }

    /// 官方状态回读后对齐本地镜像；有未同步本地意图时
    /// 不覆盖（本地意图优先）。
    static func mirrorArtist(platform: LXCatalogPlatform, artistID: String,
                             name: String, avatarURL: String?, followed: Bool) {
        guard !artistID.isEmpty else { return }
        guard PendingFavoriteSyncStore.shared.intent(
            kind: .artist, source: platform.rawValue, providerID: artistID) == nil else { return }
        FavoritesStore.shared.setCollected(
            kind: .artist, source: platform.rawValue, providerID: artistID,
            name: name, coverURL: avatarURL, subtitle: platform.displayName,
            collected: followed)
    }

    // MARK: - Playlist collect state

    /// Whether the playlist belongs to the signed-in account itself
    /// (official订阅 is meaningless for own lists). Nil when unknown.
    static func playlistOwnership(platform: LXCatalogPlatform, playlistID: String) async -> Bool? {
        guard hasOfficialAccount(platform), isLoggedIn(platform) else { return nil }
        do {
            switch platform {
            case .wy:
                guard let id = Int(playlistID), let uid = AccountStore.shared.profile?.userId else { return nil }
                return AccountStore.shared.userPlaylists.first { $0.id == id }?.creator?.userId == uid
            case .tx:
                guard let cookie = await QQMusicSessionStore.shared.freshCookie() else { return nil }
                let own = try await QQMusicAPI.shared.userPlaylists(cookie: cookie)
                return own.contains { $0.id == playlistID }
            case .kg:
                guard let cookie = await kugouCookie() else { return nil }
                let specialID = kugouSpecialID(from: playlistID)
                let rows = try await KugouAPI.shared.accountListRows(cookie: cookie)
                return rows.contains { $0.isOwn && ($0.createListID == specialID || $0.gid == specialID || $0.listID == specialID) }
            case .sd:
                guard let credential = QishuiSessionStore.shared.credential else { return nil }
                let lists = try await QishuiCatalogService.myPlaylists(credential: credential)
                guard let match = lists.first(where: { $0.id == playlistID }) else { return false }
                return match.isOwned || match.isLiked
            case .aggregate:
                return nil
            }
        } catch {
            return nil
        }
    }

    /// Official collected state, or nil when it cannot be determined.
    static func playlistCollectedState(platform: LXCatalogPlatform, playlistID: String) async -> Bool? {
        guard hasOfficialAccount(platform), isLoggedIn(platform) else { return nil }
        do {
            switch platform {
            case .wy:
                guard let id = Int(playlistID) else { return nil }
                await AccountStore.shared.refreshLibrary()
                return AccountStore.shared.userPlaylists.first { $0.id == id }?.subscribed
            case .tx:
                guard let cookie = await QQMusicSessionStore.shared.freshCookie() else { return nil }
                let lists = try await QQMusicAPI.shared.collectedPlaylists(cookie: cookie)
                return lists.contains { $0.id == playlistID }
            case .kg:
                guard let cookie = await kugouCookie() else { return nil }
                let specialID = kugouSpecialID(from: playlistID)
                let rows = try await KugouAPI.shared.accountListRows(cookie: cookie)
                return rows.contains { !$0.isOwn && ($0.createListID == specialID || $0.gid == specialID) }
            case .sd:
                guard let credential = QishuiSessionStore.shared.credential else { return nil }
                let lists = try await QishuiCatalogService.collectedPlaylists(credential: credential)
                return lists.contains { $0.id == playlistID }
            case .aggregate:
                return nil
            }
        } catch {
            return nil
        }
    }

    /// 官方同步歌单收藏：官方写→回读验证。只动官方。
    static func syncPlaylistCollectedOfficially(platform: LXCatalogPlatform, playlistID: String,
                                     name: String, coverURL: String?,
                                     collected: Bool) async throws {
        switch platform {
        case .wy:
            guard let id = Int(playlistID) else {
                throw ServiceError.message("未能识别这张网易云歌单")
            }
            try await NeteaseAPI.subscribePlaylist(id: id, subscribe: collected)
            await AccountStore.shared.refreshLibrary()
            guard AccountStore.shared.userPlaylists.first(where: { $0.id == id })?.subscribed == collected else {
                throw ServiceError.message(collected ? "网易云收藏歌单未生效，请稍后重试" : "网易云取消收藏未生效，请稍后重试")
            }
        case .tx:
            guard let cookie = await QQMusicSessionStore.shared.freshCookie() else {
                throw ServiceError.message("请先登录 QQ 音乐")
            }
            try await QQMusicAPI.shared.setPlaylistCollected(id: playlistID, collected: collected, cookie: cookie)
            let lists = try await QQMusicAPI.shared.collectedPlaylists(cookie: cookie)
            guard lists.contains(where: { $0.id == playlistID }) == collected else {
                throw ServiceError.message(collected ? "QQ 收藏歌单未生效，请稍后重试" : "QQ 取消收藏未生效，请稍后重试")
            }
        case .kg:
            guard let cookie = await kugouCookie() else {
                throw ServiceError.message("请先登录酷狗音乐")
            }
            let specialID = kugouSpecialID(from: playlistID)
            try await KugouAPI.shared.setPlaylistCollected(specialID: specialID, name: name,
                                                           collected: collected, cookie: cookie)
            let rows = try await KugouAPI.shared.accountListRows(cookie: cookie)
            let present = rows.contains { !$0.isOwn && ($0.createListID == specialID || $0.gid == specialID) }
            guard present == collected else {
                throw ServiceError.message(collected ? "酷狗收藏歌单未生效，请稍后重试" : "酷狗取消收藏未生效，请稍后重试")
            }
        case .sd:
            guard let credential = QishuiSessionStore.shared.credential else {
                throw ServiceError.message("请先登录汽水音乐")
            }
            // QishuiCatalogService verifies by reading back internally.
            try await QishuiCatalogService.setPlaylistCollected(id: playlistID, collected: collected,
                                                                credential: credential)
        case .aggregate:
            throw ServiceError.message("\(platform.displayName)暂无官方收藏接口")
        }
    }

    /// 官方状态回读后对齐本地镜像；有未同步本地意图时
    /// 不覆盖（本地意图优先）。
    static func mirrorPlaylist(platform: LXCatalogPlatform, playlistID: String,
                               name: String, coverURL: String?, collected: Bool) {
        guard PendingFavoriteSyncStore.shared.intent(
            kind: .playlist, source: platform.rawValue, providerID: playlistID) == nil else { return }
        FavoritesStore.shared.setCollected(
            kind: .playlist, source: platform.rawValue, providerID: playlistID,
            name: name, coverURL: coverURL, subtitle: platform.displayName,
            collected: collected)
    }

    // MARK: - Album collect state

    /// Official collected state for an album, or nil when it cannot
    /// be determined (not logged in, read failed).
    static func albumCollectedState(platform: LXCatalogPlatform, albumID: String) async -> Bool? {
        guard hasOfficialAccount(platform), isLoggedIn(platform), !albumID.isEmpty else { return nil }
        do {
            switch platform {
            case .tx:
                guard let cookie = await QQMusicSessionStore.shared.freshCookie() else { return nil }
                return try await QQMusicAPI.shared.albumCollectedState(mid: albumID, cookie: cookie)
            case .wy:
                guard let id = Int(albumID) else { return nil }
                return try await NeteaseAPI.albumDynamic(id: id).isSub
            case .kg, .sd, .aggregate:
                return nil
            }
        } catch {
            return nil
        }
    }

    /// 官方同步专辑收藏：官方写→回读验证。只动官方。
    static func syncAlbumCollectedOfficially(platform: LXCatalogPlatform, albumID: String,
                                  name: String, coverURL: String?, artistName: String,
                                  collected: Bool) async throws {
        guard !albumID.isEmpty else {
            throw ServiceError.message("未能识别这张\(platform.displayName)专辑")
        }
        switch platform {
        case .tx:
            guard let cookie = await QQMusicSessionStore.shared.freshCookie() else {
                throw ServiceError.message("请先登录 QQ 音乐")
            }
            try await QQMusicAPI.shared.setAlbumCollected(mid: albumID, collected: collected, cookie: cookie)
            let state = try await QQMusicAPI.shared.albumCollectedState(mid: albumID, cookie: cookie)
            guard state == collected else {
                throw ServiceError.message(collected ? "QQ 收藏专辑未生效，请稍后重试" : "QQ 取消收藏专辑未生效，请稍后重试")
            }
        case .wy:
            guard let id = Int(albumID) else {
                throw ServiceError.message("未能识别这张网易云专辑")
            }
            try await NeteaseAPI.subscribeAlbum(id: id, subscribe: collected)
            let dynamic = try await NeteaseAPI.albumDynamic(id: id)
            let state = dynamic.isSub ?? false
            guard state == collected else {
                throw ServiceError.message(collected ? "网易云收藏专辑未生效，请稍后重试" : "网易云取消收藏专辑未生效，请稍后重试")
            }
        case .kg, .sd, .aggregate:
            throw ServiceError.message("\(platform.displayName)暂无官方收藏专辑接口")
        }
    }

    // MARK: - 实体收藏动作层（本地优先）

    /// 官方状态（回读），读不到返回 nil。
    static func entityOfficialState(kind: FavoriteCollectionKind, platform: LXCatalogPlatform,
                                    providerID: String, name: String) async -> Bool? {
        switch kind {
        case .artist:
            return await artistFollowState(platform: platform, artistID: providerID, name: name)
        case .album:
            return await albumCollectedState(platform: platform, albumID: providerID)
        case .playlist:
            return await playlistCollectedState(platform: platform, playlistID: providerID)
        }
    }

    /// 按待同步条目执行官方同步（队列重试用）。
    static func syncEntryOfficially(_ entry: PendingFavoriteSyncStore.Entry) async throws {
        guard let platform = LXCatalogPlatform(rawValue: entry.source) else {
            throw ServiceError.message("该平台暂无官方收藏接口")
        }
        if entry.kind == "track" {
            guard let track = entry.track else {
                throw ServiceError.message("待同步曲目数据不完整")
            }
            try await syncTrackLikedOfficially(track, liked: entry.liked)
            return
        }
        guard let kind = FavoriteCollectionKind(rawValue: entry.kind) else {
            throw ServiceError.message("待同步收藏数据不完整")
        }
        switch kind {
        case .artist:
            try await syncArtistFollowedOfficially(
                platform: platform, artistID: entry.providerID, name: entry.name,
                avatarURL: entry.coverURL, followed: entry.liked)
        case .album:
            try await syncAlbumCollectedOfficially(
                platform: platform, albumID: entry.providerID, name: entry.name,
                coverURL: entry.coverURL, artistName: entry.subtitle ?? "",
                collected: entry.liked)
        case .playlist:
            try await syncPlaylistCollectedOfficially(
                platform: platform, playlistID: entry.providerID, name: entry.name,
                coverURL: entry.coverURL, collected: entry.liked)
        }
    }

    /// 显示口径的实体收藏状态：本地明确意图优先，其次
    /// 本地镜像与官方状态任一为真。
    @MainActor
    static func entityDisplayCollected(kind: FavoriteCollectionKind, platform: LXCatalogPlatform,
                                       providerID: String, officialState: Bool?) -> Bool {
        if let intent = PendingFavoriteSyncStore.shared.intent(
            kind: kind, source: platform.rawValue, providerID: providerID) {
            return intent
        }
        return FavoritesStore.shared.contains(
            kind: kind, source: platform.rawValue, providerID: providerID)
            || (officialState ?? false)
    }

    /// 关注/收藏动作（本地优先）：本地意图立即落盘，
    /// 随后异步官方同步；失败保留本地并进待同步队列，
    /// Toast 说明真实原因。歌手用「关注」措辞，其余「收藏」。
    @MainActor
    static func setEntityCollected(kind: FavoriteCollectionKind, platform: LXCatalogPlatform,
                                   providerID: String, name: String, coverURL: String?,
                                   subtitle: String?, collected target: Bool) {
        let verb = kind == .artist ? "关注" : "收藏"
        FavoritesStore.shared.setCollected(
            kind: kind, source: platform.rawValue, providerID: providerID,
            name: name, coverURL: coverURL, subtitle: subtitle, collected: target)
        // 专辑官方收藏接口只有网易云/QQ：其余平台只做本地
        // 收藏，不进待同步队列、不报同步失败。
        let albumSyncable = kind != .album || platform == .wy || platform == .tx
        let syncable = hasOfficialAccount(platform) && albumSyncable
            && !providerID.hasPrefix("name:")
        if syncable {
            PendingFavoriteSyncStore.shared.recordEntity(
                kind: kind, platform: platform, providerID: providerID,
                name: name, coverURL: coverURL, subtitle: subtitle, liked: target)
        }
        guard syncable, isLoggedIn(platform) else {
            FeedbackCenter.shared.show(target ? "已\(verb)" : "已取消\(verb)", kind: .success)
            return
        }
        Task { @MainActor in
            let (ok, reason) = await PendingFavoriteSyncStore.shared.syncNow(
                kind: kind.rawValue, source: platform.rawValue, providerID: providerID)
            if ok {
                FeedbackCenter.shared.show(target ? "已\(verb)" : "已取消\(verb)", kind: .success)
            } else {
                FeedbackCenter.shared.show(target
                    ? "已\(verb)，官方同步失败（\(reason ?? "请稍后重试")）"
                    : "已取消\(verb)，官方同步失败（\(reason ?? "请稍后重试")）", kind: .failure)
            }
        }
    }

    // MARK: - Track like state

    /// 歌曲所属平台（归一化后）；本地/未知来源返回 nil。
    static func trackPlatform(_ track: Track) -> LXCatalogPlatform? {
        switch track.normalizedForLXPlayback().source?.lowercased() {
        case "wy": return .wy
        case "tx": return .tx
        case "kg": return .kg
        case "sd": return .sd
        default: return nil
        }
    }

    /// Whether this track's platform has an official track-like
    /// endpoint wired in this app: NetEase `/api/radio/like`,
    /// QQ PlaylistDetailWrite（dirId 201）, Kugou cloudlist
    /// add_song/delete_songs, Qishui collection/track — each
    /// verified by reading the official liked list back.
    static func hasOfficialTrackLike(_ track: Track) -> Bool {
        trackPlatform(track) != nil
    }

    /// Official liked state for a track, or nil when it cannot
    /// be determined (no official endpoint, not logged in, or
    /// the platform's liked index has not been read back yet).
    /// Reads the official liked index, never the local mirror.
    static func trackLikedState(_ track: Track) -> Bool? {
        guard let platform = trackPlatform(track), isLoggedIn(platform) else { return nil }
        switch platform {
        case .wy:
            guard track.id > 0 else { return nil }
            return AccountStore.shared.isLiked(track.id)
        case .tx, .kg, .sd:
            guard CloudFavoriteStore.shared.hasLoaded(platform) else { return nil }
            return CloudFavoriteStore.shared.contains(track)
        case .aggregate:
            return nil
        }
    }

    /// 官方同步一首曲目的收藏状态：官方写→回读验证。
    /// 只动官方与官方镜像，不改本地收藏意图（本地优先
    /// 语义由 TrackFavoriteAction 先行落盘，失败进
    /// PendingFavoriteSyncStore 队列）。失败抛错。
    static func syncTrackLikedOfficially(_ track: Track, liked: Bool) async throws {
        guard let platform = trackPlatform(track) else {
            throw ServiceError.message("该歌曲暂无官方收藏接口")
        }
        guard isLoggedIn(platform) else {
            throw ServiceError.message("请先登录\(platform.displayName)")
        }
        let normalized = track.normalizedForLXPlayback()
        switch platform {
        case .wy:
            guard track.id > 0 else {
                throw ServiceError.message("未能识别这首网易云歌曲")
            }
            try await NeteaseAPI.likeTrack(id: track.id, like: liked)
            await AccountStore.shared.refreshLibrary()
            guard AccountStore.shared.isLiked(track.id) == liked else {
                throw ServiceError.message(liked ? "网易云收藏歌曲未生效，请稍后重试" : "网易云取消收藏未生效，请稍后重试")
            }
            // 官方已验证：同步更新云端索引分片，避免红心回弹。
            CloudFavoriteStore.shared.applyTrack(track, liked: liked)
        case .tx:
            guard let cookie = await QQMusicSessionStore.shared.freshCookie() else {
                throw ServiceError.message("请先登录 QQ 音乐")
            }
            let songID = Int(normalized.sourceMetadata["id"] ?? "") ?? track.id
            guard songID > 0 else {
                throw ServiceError.message("未能识别这首 QQ 歌曲")
            }
            let songType = Int(normalized.sourceMetadata["songType"] ?? "") ?? 1
            try await QQMusicAPI.shared.setTrackLiked(
                songID: songID, songType: songType, liked: liked, cookie: cookie)
            try await CloudFavoriteStore.shared.refreshPlatform(.tx)
            guard CloudFavoriteStore.shared.contains(track) == liked else {
                throw ServiceError.message(liked ? "QQ 收藏歌曲未生效，请稍后重试" : "QQ 取消收藏歌曲未生效，请稍后重试")
            }
        case .kg:
            guard let cookie = await kugouCookie() else {
                throw ServiceError.message("请先登录酷狗音乐")
            }
            let hash = normalized.sourceMetadata["hash"] ?? ""
            guard !hash.isEmpty else {
                throw ServiceError.message("未能识别这首酷狗歌曲")
            }
            try await KugouAPI.shared.setTrackLiked(
                hash: hash,
                name: "\(track.artistNames) - \(track.name)",
                albumID: normalized.sourceMetadata["albumId"] ?? "",
                mixSongID: normalized.sourceMetadata["albumAudioID"] ?? "",
                durationMS: track.durationMS,
                liked: liked, cookie: cookie)
            try await CloudFavoriteStore.shared.refreshPlatform(.kg)
            guard CloudFavoriteStore.shared.contains(track) == liked else {
                throw ServiceError.message(liked ? "酷狗收藏歌曲未生效，请稍后重试" : "酷狗取消收藏歌曲未生效，请稍后重试")
            }
        case .sd:
            guard let credential = QishuiSessionStore.shared.credential else {
                throw ServiceError.message("请先登录汽水音乐")
            }
            let trackID = normalized.sourceMetadata["songmid"] ?? String(track.id)
            try await QishuiCatalogService.setTrackCollected(
                id: trackID, collected: liked, credential: credential)
            try await CloudFavoriteStore.shared.refreshPlatform(.sd)
            guard CloudFavoriteStore.shared.contains(track) == liked else {
                throw ServiceError.message(liked ? "汽水收藏歌曲未生效，请稍后重试" : "汽水取消收藏歌曲未生效，请稍后重试")
            }
        case .aggregate:
            throw ServiceError.message("该歌曲暂无官方收藏接口")
        }
    }

    // MARK: - Helpers

    /// Runs one collection section and converts failure into a message so
    /// the remaining sections still load. Errors are converted to text
    /// inside the child task; only Sendable values cross back.
    /// Cancellation is rethrown: a cancelled load (page exit, platform
    /// switch) must not surface as a per-section failure.
    private static func attempt<T: Sendable>(_ body: @Sendable () async throws -> T) async throws -> (T?, String?) {
        do {
            return (try await body(), nil)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            if Task.isCancelled { throw CancellationError() }
            return (nil, error.localizedDescription)
        }
    }

    private static func logCollections(_ message: String, detail: String, failed: Bool = false) {
        DiagnosticLogStore.shared.append(level: failed ? .warning : .info, category: "我的收藏", message: message, detail: detail)
    }

    /// Release year from a NetEase millisecond publish timestamp;
    /// nil when the provider reports no usable date.
    private static func albumYear(fromPublishTimeMS publishTime: Int) -> Int? {
        guard publishTime > 0 else { return nil }
        return Calendar.current.component(
            .year, from: Date(timeIntervalSince1970: Double(publishTime) / 1000))
    }

    private static func kugouCookie() async -> String? {
        await KugouSessionStore.shared.cookieWithDevice() ?? KugouSessionStore.shared.cookie
    }

    /// LX Kugou playlist ids are `id_<specialid>`; account rows key on the
    /// bare special id (or the gid for lists without one).
    private static func kugouSpecialID(from playlistID: String) -> String {
        playlistID.hasPrefix("id_") ? String(playlistID.dropFirst(3)) : playlistID
    }
}

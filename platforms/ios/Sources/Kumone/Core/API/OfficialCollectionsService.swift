import Foundation

/// Unified official-collections layer for the two account platforms
/// （网易云 / QQ）.
///
/// Reads and writes go through each provider's official endpoints with the
/// signed-in session. Every write is verified by reading the official state
/// back; only then is the local `FavoritesStore` mirror updated, so the
/// local state never pretends an official change succeeded.
///
/// Plugin stage 3: when a platform plugin is enabled it takes over the
/// official reads and writes for that platform. The plugin is looked up
/// fresh on every call (`PluginManager.platform(for:)`, enabled only) so
/// enable / matchOnly / disable / crash-skip all fall back to the built-in
/// implementation without caching a platform instance. Reads that throw
/// in the plugin retry the built-in path once and journal the fallback;
/// writes never fall back — a failed plugin write throws and lands in
/// the `PendingFavoriteSyncStore` queue exactly like a failed built-in
/// write, so a write is never applied twice through two channels.
@MainActor
enum OfficialCollectionsService {

    struct AlbumItem: Identifiable, Hashable {
        /// Provider album id (NetEase numeric id as text, QQ albummid).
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
        /// Provider artist id (NetEase numeric id as text, QQ singermid).
        let id: String
        let name: String
        let avatarURL: String?
        let source: LXCatalogPlatform
    }

    struct PlaylistItem: Identifiable, Hashable {
        /// LX detail id used for navigation and as the local-mirror key.
        let id: String
        let name: String
        let coverURL: String?
        let trackCount: Int
        let source: LXCatalogPlatform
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
        case .wy, .tx: return true
        case .kg, .kw, .aggregate: return false
        }
    }

    static func isLoggedIn(_ platform: LXCatalogPlatform) -> Bool {
        if let plugin = pluginPlatform(platform) {
            return plugin.hasSession
        }
        switch platform {
        case .wy: return AccountStore.shared.isLoggedIn
        case .tx: return QQMusicSessionStore.shared.isLoggedIn
        case .kg, .kw, .aggregate: return false
        }
    }

    // MARK: - Plugin routing

    /// The enabled plugin serving this platform, looked up fresh on
    /// every call. Nil for matchOnly / disabled / unapproved /
    /// crash-skipped plugins and for platforms without a plugin.
    static func pluginPlatform(_ platform: LXCatalogPlatform) -> ScriptPlatform? {
        switch platform {
        case .wy: return PluginManager.shared.platform(for: .netease)
        case .tx: return PluginManager.shared.platform(for: .qq)
        case .kg, .kw, .aggregate: return nil
        }
    }

    /// Provider string id → the plugin bridge's `Int` id,
    /// registered with the bridge so the plugin call can
    /// recover the native id even when the entity never passed
    /// through a catalogue enumeration (menu-direct follows,
    /// cold-start pending-sync retries). NetEase numeric ids
    /// pass through unchanged.
    private static func pluginArtistID(_ plugin: ScriptPlatform, _ providerID: String) -> Int {
        plugin.bridge.artistIntID(forNativeID: providerID)
    }

    private static func pluginPlaylistID(_ plugin: ScriptPlatform, _ providerID: String) -> Int {
        plugin.bridge.playlistIntID(forNativeID: providerID)
    }

    private static func pluginAlbumID(_ plugin: ScriptPlatform, _ providerID: String) -> Int {
        plugin.bridge.albumIntID(forNativeID: providerID)
    }

    /// Read-path fallback journal: one plugin-category line per
    /// fallback so the diagnostics page shows which read degraded.
    private static func logPluginFallback(_ platform: LXCatalogPlatform, operation: String, error: Error) {
        // An unregistered capability is not a read failure:
        // the built-in path serves by design (info line only).
        if let platformError = error as? PluginPlatformError,
           case .unsupported = platformError {
            DiagnosticLogStore.shared.append(
                level: .info, category: "插件",
                message: "\(platform.displayName)插件未声明该能力，已用内置供数",
                detail: "operation=\(operation) error=\(error.localizedDescription)",
                runCategory: .source)
            return
        }
        DiagnosticLogStore.shared.append(
            level: .warning, category: "插件",
            message: "\(platform.displayName)插件读取失败，已回退内置",
            detail: "operation=\(operation) error=\(error.localizedDescription)",
            runCategory: .source)
    }

    private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        return Task.isCancelled
    }

    /// 限流判定（复核 S-c）：网易云「操作频繁」与 QQ
    /// 「过于频繁/请求频繁」等文案同口径。
    private static func isRateLimitError(_ error: Error) -> Bool {
        let text = error.localizedDescription.lowercased()
        return text.contains("操作频繁") || text.contains("过于频繁")
            || text.contains("请求频繁") || text.contains("too many requests")
            || text.contains("rate limit") || text.contains("frequency")
            || text.contains("429")
    }

    // MARK: - Reads

    static func loadCollections(platform: LXCatalogPlatform) async throws -> Collections {
        switch platform {
        case .wy, .tx:
            if let plugin = pluginPlatform(platform) {
                return try await loadCollectionsPlugin(plugin, platform: platform)
            }
            return try await loadCollectionsBuiltin(platform: platform)
        case .kg, .kw, .aggregate:
            return Collections()
        }
    }

    /// The account's own playlists (created, not subscribed),
    /// including the liked-songs playlist the profile header
    /// counts from. Plugin-supplied when a plugin serves the
    /// platform; a plugin read failure retries the built-in
    /// read once, journaled like the other collection reads.
    static func accountPlaylists(platform: LXCatalogPlatform) async throws -> [PlaylistItem] {
        if let plugin = pluginPlatform(platform) {
            do {
                guard plugin.hasSession else {
                    throw ServiceError.message("请先登录\(platform.displayName)")
                }
                return try await plugin.userPlaylists().filter { !$0.subscribed }.map {
                    PlaylistItem(id: plugin.bridge.playlistNativeID($0.id), name: $0.name,
                                 coverURL: $0.coverURL, trackCount: $0.trackCount, source: platform)
                }
            } catch {
                if !isCancellation(error) {
                    logPluginFallback(platform, operation: "accountPlaylists", error: error)
                }
                if isCancellation(error) { throw error }
            }
        }
        switch platform {
        case .wy:
            let account = AccountStore.shared
            await account.refreshLibrary()
            return account.userPlaylists.filter { !$0.subscribed }.map {
                PlaylistItem(id: String($0.id), name: $0.name, coverURL: $0.coverURL,
                             trackCount: $0.trackCount, source: .wy)
            }
        case .tx:
            guard let cookie = await QQMusicSessionStore.shared.freshCookie() else {
                throw ServiceError.message("请先登录 QQ 音乐")
            }
            return try await QQMusicAPI.shared.userPlaylists(cookie: cookie).map {
                PlaylistItem(id: $0.id, name: $0.name, coverURL: $0.coverURL,
                             trackCount: $0.count, source: .tx)
            }
        case .kg, .kw, .aggregate:
            return []
        }
    }

    /// Plugin collections: the same three sections assembled from
    /// the plugin library reads. A section that throws in the
    /// plugin retries the built-in section once (journaled); only
    /// when the built-in section also fails does the section carry
    /// an error, mirroring the built-in per-section semantics.
    private static func loadCollectionsPlugin(_ plugin: ScriptPlatform,
                                              platform: LXCatalogPlatform) async throws -> Collections {
        guard plugin.hasSession else {
            throw ServiceError.message("请先登录\(platform.displayName)")
        }
        async let albumsAttempt = attempt { try await pluginAlbumItems(plugin, platform: platform) }
        async let artistsAttempt = attempt { try await pluginArtistItems(plugin, platform: platform) }
        async let playlistsAttempt = attempt { try await pluginPlaylistItems(plugin, platform: platform) }
        var (albums, albumError) = try await albumsAttempt
        var (artists, artistError) = try await artistsAttempt
        var (playlists, playlistError) = try await playlistsAttempt
        if albumError != nil {
            let fallback = try await attempt { try await builtinAlbumItems(platform) }
            if let value = fallback.0 { albums = value; albumError = nil }
        }
        if artistError != nil {
            let fallback = try await attempt { try await builtinArtistItems(platform) }
            if let value = fallback.0 { artists = value; artistError = nil }
        }
        if playlistError != nil {
            let fallback = try await attempt { try await builtinPlaylistItems(platform) }
            if let value = fallback.0 { playlists = value; playlistError = nil }
        }
        let result = Collections(
            albums: albums ?? [], artists: artists ?? [], playlists: playlists ?? [],
            albumError: albumError, artistError: artistError, playlistError: playlistError)
        logCollections("\(platform.displayName)插件收藏读取完成", detail: "albums=\(result.albums.count) artists=\(result.artists.count) playlists=\(result.playlists.count) errors=\(result.failedSectionNames.joined(separator: "/"))", failed: result.hasAnySectionError)
        return result
    }

    private static func pluginAlbumItems(_ plugin: ScriptPlatform,
                                         platform: LXCatalogPlatform) async throws -> [AlbumItem] {
        do {
            return try await plugin.savedAlbums().map {
                AlbumItem(id: plugin.bridge.albumNativeID($0.id), name: $0.name, coverURL: $0.picUrl,
                          artistName: $0.artistName, source: platform,
                          year: albumYear(fromPublishTimeMS: $0.publishTime))
            }
        } catch {
            if !isCancellation(error) { logPluginFallback(platform, operation: "savedAlbums", error: error) }
            throw error
        }
    }

    private static func pluginArtistItems(_ plugin: ScriptPlatform,
                                          platform: LXCatalogPlatform) async throws -> [ArtistItem] {
        do {
            return try await plugin.followedArtists().map {
                ArtistItem(id: plugin.bridge.artistNativeID($0.id), name: $0.name, avatarURL: $0.picUrl, source: platform)
            }
        } catch {
            if !isCancellation(error) { logPluginFallback(platform, operation: "followedArtists", error: error) }
            throw error
        }
    }

    private static func pluginPlaylistItems(_ plugin: ScriptPlatform,
                                            platform: LXCatalogPlatform) async throws -> [PlaylistItem] {
        do {
            return try await plugin.userPlaylists().filter(\.subscribed).map {
                PlaylistItem(id: plugin.bridge.playlistNativeID($0.id), name: $0.name, coverURL: $0.coverURL,
                             trackCount: $0.trackCount, source: platform)
            }
        } catch {
            if !isCancellation(error) { logPluginFallback(platform, operation: "userPlaylists", error: error) }
            throw error
        }
    }

    private static func loadCollectionsBuiltin(platform: LXCatalogPlatform) async throws -> Collections {
        switch platform {
        case .wy:
            async let albums = builtinAlbumItems(platform)
            async let artists = builtinArtistItems(platform)
            async let playlists = builtinPlaylistItems(platform)
            return Collections(
                albums: try await albums,
                artists: try await artists,
                playlists: try await playlists)
        case .tx:
            guard let cookie = await QQMusicSessionStore.shared.freshCookie() else {
                throw ServiceError.message("请先登录 QQ 音乐")
            }
            logCollections("QQ 收藏读取开始", detail: "sections=专辑/歌手/歌单 \(QQMusicAPI.credentialCompleteness(cookie: cookie).logDetail)")
            async let albumsAttempt = attempt { try await builtinAlbumItems(platform) }
            async let singersAttempt = attempt { try await builtinArtistItems(platform) }
            async let playlistsAttempt = attempt { try await builtinPlaylistItems(platform) }
            let (albums, albumError) = try await albumsAttempt
            let (singers, artistError) = try await singersAttempt
            let (playlists, playlistError) = try await playlistsAttempt
            let result = Collections(
                albums: albums ?? [], artists: singers ?? [], playlists: playlists ?? [],
                albumError: albumError, artistError: artistError, playlistError: playlistError)
            logCollections("QQ 收藏读取完成", detail: "albums=\(result.albums.count) artists=\(result.artists.count) playlists=\(result.playlists.count) errors=\(result.failedSectionNames.joined(separator: "/"))", failed: result.hasAnySectionError)
            return result
        case .kg, .kw, .aggregate:
            return Collections()
        }
    }

    /// Built-in album section. The NetEase leg reads through
    /// `AccountStore` (itself plugin-facaded, with its own
    /// built-in fallback), so a plugin-section fallback that
    /// lands here still terminates on the built-in read.
    private static func builtinAlbumItems(_ platform: LXCatalogPlatform) async throws -> [AlbumItem] {
        switch platform {
        case .wy:
            let account = AccountStore.shared
            await account.refreshSublists()
            return account.likedAlbums.map {
                AlbumItem(id: String($0.id), name: $0.name, coverURL: $0.picUrl,
                          artistName: $0.artistName, source: .wy,
                          year: albumYear(fromPublishTimeMS: $0.publishTime))
            }
        case .tx:
            guard let cookie = await QQMusicSessionStore.shared.freshCookie() else {
                throw ServiceError.message("请先登录 QQ 音乐")
            }
            return try await QQMusicAPI.shared.collectedAlbums(cookie: cookie).map {
                AlbumItem(id: $0.mid, name: $0.name, coverURL: $0.coverURL,
                          artistName: $0.artistName, source: .tx)
            }
        case .kg, .kw, .aggregate:
            return []
        }
    }

    private static func builtinArtistItems(_ platform: LXCatalogPlatform) async throws -> [ArtistItem] {
        switch platform {
        case .wy:
            let account = AccountStore.shared
            await account.refreshSublists()
            return account.likedArtists.map {
                ArtistItem(id: String($0.id), name: $0.name, avatarURL: $0.picUrl, source: .wy)
            }
        case .tx:
            guard let cookie = await QQMusicSessionStore.shared.freshCookie() else {
                throw ServiceError.message("请先登录 QQ 音乐")
            }
            return try await QQMusicAPI.shared.followedSingers(cookie: cookie).map {
                ArtistItem(id: $0.mid, name: $0.name, avatarURL: $0.avatarURL, source: .tx)
            }
        case .kg, .kw, .aggregate:
            return []
        }
    }

    private static func builtinPlaylistItems(_ platform: LXCatalogPlatform) async throws -> [PlaylistItem] {
        switch platform {
        case .wy:
            let account = AccountStore.shared
            await account.refreshLibrary()
            return account.userPlaylists.filter(\.subscribed).map {
                PlaylistItem(id: String($0.id), name: $0.name, coverURL: $0.coverURL,
                             trackCount: $0.trackCount, source: .wy)
            }
        case .tx:
            guard let cookie = await QQMusicSessionStore.shared.freshCookie() else {
                throw ServiceError.message("请先登录 QQ 音乐")
            }
            return try await QQMusicAPI.shared.collectedPlaylists(cookie: cookie).map {
                PlaylistItem(id: $0.id, name: $0.name, coverURL: $0.coverURL,
                             trackCount: $0.count, source: .tx)
            }
        case .kg, .kw, .aggregate:
            return []
        }
    }

    // MARK: - Artist follow state

    /// Official follow state, or nil when it cannot be determined
    /// (not logged in, no official account, read failed).
    static func artistFollowState(platform: LXCatalogPlatform, artistID: String,
                                  name: String) async -> Bool? {
        guard hasOfficialAccount(platform), isLoggedIn(platform), !artistID.isEmpty else { return nil }
        if let plugin = pluginPlatform(platform) {
            do {
                return try await plugin.isArtistFollowed(id: pluginArtistID(plugin, artistID))
            } catch {
                if isCancellation(error) { return nil }
                logPluginFallback(platform, operation: "isArtistFollowed", error: error)
            }
        }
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
            case .kg, .kw, .aggregate:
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
        if let plugin = pluginPlatform(platform) {
            // Write path: no built-in fallback. A failed plugin
            // write throws into the pending-sync queue.
            guard plugin.hasSession else {
                throw ServiceError.message("请先登录\(platform.displayName)")
            }
            let entityID = pluginArtistID(plugin, artistID)
            try await plugin.setArtistFollowed(id: entityID, followed: followed)
            // Read-back can lag the write (sublist eventual
            // consistency): verify with a short retry window
            // before declaring the write ineffective. A
            // plugin without the read-back member cannot
            // verify; its accepted write stands.
            var verified = false
            for attempt in 0..<3 {
                if Task.isCancelled { throw CancellationError() }
                if attempt > 0 { try? await Task.sleep(for: .milliseconds(500)) }
                do {
                    if try await plugin.isArtistFollowed(id: entityID) == followed {
                        verified = true
                        break
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch let platformError as PluginPlatformError {
                    if case .unsupported = platformError { verified = true }
                    break
                } catch {
                    break
                }
            }
            guard verified else {
                throw ServiceError.message(followed ? "\(platform.displayName)关注歌手未生效，请稍后重试" : "\(platform.displayName)取消关注未生效，请稍后重试")
            }
            return
        }
        switch platform {
        case .wy:
            guard let id = Int(artistID) else {
                throw ServiceError.message("未能识别该歌手在网易云音乐的账号")
            }
            try await NeteaseAPI.subscribeArtist(id: id, subscribe: followed)
            // /api/artist/sublist can lag the subscribe write;
            // verify over a short retry window instead of one
            // immediate read (the single read produced the
            // repeating 未生效 queue entries).
            var verified = false
            for attempt in 0..<3 {
                if attempt > 0 { try? await Task.sleep(for: .milliseconds(500)) }
                await AccountStore.shared.refreshSublists()
                if AccountStore.shared.likedArtists.contains(where: { $0.id == id }) == followed {
                    verified = true
                    break
                }
            }
            guard verified else {
                throw ServiceError.message(followed ? "网易云关注歌手未生效，请稍后重试" : "网易云取消关注未生效，请稍后重试")
            }
        case .tx:
            guard let cookie = await QQMusicSessionStore.shared.freshCookie() else {
                throw ServiceError.message("请先登录 QQ 音乐")
            }
            try await QQMusicAPI.shared.setSingerFollowed(mid: artistID, followed: followed, cookie: cookie)
            var verified = false
            for attempt in 0..<3 {
                if attempt > 0 { try? await Task.sleep(for: .milliseconds(500)) }
                let singers = try await QQMusicAPI.shared.followedSingers(cookie: cookie)
                if singers.contains(where: { $0.mid == artistID }) == followed {
                    verified = true
                    break
                }
            }
            guard verified else {
                throw ServiceError.message(followed ? "QQ 关注歌手未生效，请稍后重试" : "QQ 取消关注未生效，请稍后重试")
            }
        case .kg, .kw, .aggregate:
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
        if let plugin = pluginPlatform(platform) {
            do {
                let entityID = pluginPlaylistID(plugin, playlistID)
                let lists = try await plugin.userPlaylists()
                guard let summary = lists.first(where: { $0.id == entityID }) else { return false }
                if let owned = plugin.bridge.flags(forPlaylist: entityID).isOwned { return owned }
                if let creator = summary.creator, creator.userId != 0,
                   let uid = plugin.sessionProfile?.userId {
                    return creator.userId == uid
                }
                return nil
            } catch {
                if isCancellation(error) { return nil }
                logPluginFallback(platform, operation: "playlistOwnership", error: error)
            }
        }
        do {
            switch platform {
            case .wy:
                guard let id = Int(playlistID), let uid = AccountStore.shared.profile?.userId else { return nil }
                return AccountStore.shared.userPlaylists.first { $0.id == id }?.creator?.userId == uid
            case .tx:
                guard let cookie = await QQMusicSessionStore.shared.freshCookie() else { return nil }
                let own = try await QQMusicAPI.shared.userPlaylists(cookie: cookie)
                return own.contains { $0.id == playlistID }
            case .kg, .kw, .aggregate:
                return nil
            }
        } catch {
            return nil
        }
    }

    /// Official collected state, or nil when it cannot be determined.
    static func playlistCollectedState(platform: LXCatalogPlatform, playlistID: String) async -> Bool? {
        guard hasOfficialAccount(platform), isLoggedIn(platform) else { return nil }
        if let plugin = pluginPlatform(platform) {
            do {
                let entityID = pluginPlaylistID(plugin, playlistID)
                let lists = try await plugin.userPlaylists()
                return lists.first(where: { $0.id == entityID })?.subscribed ?? false
            } catch {
                if isCancellation(error) { return nil }
                logPluginFallback(platform, operation: "playlistCollectedState", error: error)
            }
        }
        do {
            switch platform {
            case .wy:
                guard let id = Int(playlistID) else { return nil }
                await AccountStore.shared.refreshLibrary(force: true)
                return AccountStore.shared.userPlaylists.first { $0.id == id }?.subscribed
            case .tx:
                guard let cookie = await QQMusicSessionStore.shared.freshCookie() else { return nil }
                let lists = try await QQMusicAPI.shared.collectedPlaylists(cookie: cookie)
                return lists.contains { $0.id == playlistID }
            case .kg, .kw, .aggregate:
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
        // Own playlists (incl. the liked-songs list) are
        // inherently in the library; official subscribe is
        // meaningless for them and NetEase answers 401
        // privacy. The local intent stands; nothing to sync.
        if await playlistOwnership(platform: platform, playlistID: playlistID) == true {
            return
        }
        if let plugin = pluginPlatform(platform) {
            guard plugin.hasSession else {
                throw ServiceError.message("请先登录\(platform.displayName)")
            }
            let entityID = pluginPlaylistID(plugin, playlistID)
            try await plugin.setPlaylistSubscribed(id: entityID, subscribed: collected)
            let lists = try await plugin.userPlaylists()
            let state = lists.first(where: { $0.id == entityID })?.subscribed ?? false
            guard state == collected else {
                throw ServiceError.message(collected ? "\(platform.displayName)收藏歌单未生效，请稍后重试" : "\(platform.displayName)取消收藏未生效，请稍后重试")
            }
            return
        }
        switch platform {
        case .wy:
            guard let id = Int(playlistID) else {
                throw ServiceError.message("未能识别这张网易云歌单")
            }
            try await NeteaseAPI.subscribePlaylist(id: id, subscribe: collected)
            await AccountStore.shared.refreshLibrary(force: true)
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
        case .kg, .kw, .aggregate:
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
        if let plugin = pluginPlatform(platform) {
            do {
                return try await pluginAlbumSavedState(plugin, albumID: albumID)
            } catch {
                if isCancellation(error) { return nil }
                logPluginFallback(platform, operation: "isAlbumSaved", error: error)
            }
        }
        do {
            switch platform {
            case .tx:
                guard let cookie = await QQMusicSessionStore.shared.freshCookie() else { return nil }
                return try await QQMusicAPI.shared.albumCollectedState(mid: albumID, cookie: cookie)
            case .wy:
                guard let id = Int(albumID) else { return nil }
                return try await NeteaseAPI.albumDynamic(id: id).isSub
            case .kg, .kw, .aggregate:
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
        if let plugin = pluginPlatform(platform) {
            guard plugin.hasSession else {
                throw ServiceError.message("请先登录\(platform.displayName)")
            }
            let entityID = pluginAlbumID(plugin, albumID)
            try await plugin.setAlbumSaved(id: entityID, saved: collected)
            guard try await pluginAlbumSavedState(plugin, albumID: albumID) == collected else {
                throw ServiceError.message(collected ? "\(platform.displayName)收藏专辑未生效，请稍后重试" : "\(platform.displayName)取消收藏专辑未生效，请稍后重试")
            }
            return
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
        case .kg, .kw, .aggregate:
            throw ServiceError.message("\(platform.displayName)暂无官方收藏专辑接口")
        }
    }

    /// Plugin album-saved read-back: the direct state check when
    /// the plugin registered one, otherwise membership in the
    /// plugin's saved-albums list.
    private static func pluginAlbumSavedState(_ plugin: ScriptPlatform, albumID: String) async throws -> Bool {
        let entityID = pluginAlbumID(plugin, albumID)
        if let state = try await plugin.isAlbumSaved(id: entityID) {
            return state
        }
        return try await plugin.savedAlbums().contains { $0.id == entityID }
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
    /// 反馈条说明真实原因。歌手用「关注」措辞，其余「收藏」。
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
        default: return nil
        }
    }

    /// Whether this track's platform has an official track-like
    /// endpoint wired in this app: NetEase `/api/radio/like` and
    /// QQ PlaylistDetailWrite（dirId 201）— each verified by
    /// reading the official liked list back.
    static func hasOfficialTrackLike(_ track: Track) -> Bool {
        trackPlatform(track) != nil
    }

    /// Official liked state for a track, or nil when it cannot
    /// be determined (no official endpoint, not logged in, or
    /// the platform's liked index has not been read back yet).
    /// Reads the official liked index, never the local mirror.
    /// Both indexes are plugin-fed when a plugin serves the
    /// platform (`AccountStore` facade / `officialLikedKeys`),
    /// so this synchronous read needs no plugin branch.
    static func trackLikedState(_ track: Track) -> Bool? {
        guard let platform = trackPlatform(track), isLoggedIn(platform) else { return nil }
        switch platform {
        case .wy:
            guard track.id > 0 else { return nil }
            return AccountStore.shared.isLiked(track.id)
        case .tx:
            guard CloudFavoriteStore.shared.hasLoaded(platform) else { return nil }
            return CloudFavoriteStore.shared.contains(track)
        case .kg, .kw, .aggregate:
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
        if let plugin = pluginPlatform(platform) {
            // Write path: no built-in fallback. The plugin write
            // is verified by reading the plugin's liked list back;
            // only then does the local official index move.
            guard plugin.hasSession else {
                throw ServiceError.message("请先登录\(platform.displayName)")
            }
            try await plugin.setLiked(normalized, liked: liked)
            let likedTracks = try await plugin.likedSongs()
            let targetKey = CloudFavoriteStore.key(for: track)
            let verified = likedTracks.contains { candidate in
                CloudFavoriteStore.key(for: candidate) == targetKey
                    || (platform == .wy && candidate.id == track.id)
                    || (!normalized.sourceMetadata["songmid", default: ""].isEmpty
                        && candidate.sourceMetadata["songmid"] == normalized.sourceMetadata["songmid"])
            }
            guard verified == liked else {
                throw ServiceError.message(liked ? "\(platform.displayName)收藏歌曲未生效，请稍后重试" : "\(platform.displayName)取消收藏未生效，请稍后重试")
            }
            // Officially verified: sync the local official index
            // shard so hearts and stars follow immediately.
            CloudFavoriteStore.shared.applyTrack(track, liked: liked)
            if platform == .wy {
                await AccountStore.shared.refreshLibrary(force: true)
            } else {
                try? await CloudFavoriteStore.shared.refreshPlatform(.tx)
            }
            return
        }
        switch platform {
        case .wy:
            guard track.id > 0 else {
                throw ServiceError.message("未能识别这首网易云歌曲")
            }
            try await NeteaseAPI.likeTrack(id: track.id, like: liked)
            await AccountStore.shared.refreshLibrary(force: true)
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
        case .kg, .kw, .aggregate:
            throw ServiceError.message("该歌曲暂无官方收藏接口")
        }
    }

    // MARK: - Official liked index

    /// The official 「我喜欢」 index for one platform as
    /// `CloudFavoriteStore` keys. This is the single entry the
    /// cloud-favorite index reads through: plugin platforms read
    /// `likedSongs`, built-in platforms read their official liked
    /// list. A read, so a plugin failure retries the built-in
    /// read once and journals the fallback. Throws when the
    /// official list could not be read back at all; callers keep
    /// their previous shard in that case.
    static func officialLikedKeys(platform: LXCatalogPlatform) async throws -> Set<String> {
        switch platform {
        case .wy, .tx:
            if let plugin = pluginPlatform(platform) {
                do {
                    return try await pluginLikedKeys(plugin, platform: platform)
                } catch {
                    if isCancellation(error) { throw CancellationError() }
                    // 限流不回退内置同账号读取（复核 S-c）：回退
                    // 会被资料库冷却挡下后以旧数据「成功」返回，
                    // 掩盖限流；直接上抛让调用方开冷却。
                    if Self.isRateLimitError(error) { throw error }
                    logPluginFallback(platform, operation: "likedSongs", error: error)
                }
            }
            return try await builtinLikedKeys(platform)
        case .kg, .kw, .aggregate:
            return []
        }
    }

    private static func pluginLikedKeys(_ plugin: ScriptPlatform,
                                        platform: LXCatalogPlatform) async throws -> Set<String> {
        guard plugin.hasSession else {
            throw ServiceError.message("请先登录\(platform.displayName)")
        }
        var keys = Set<String>()
        for track in try await plugin.likedSongs() {
            keys.insert(CloudFavoriteStore.key(for: track))
            // Numeric-id fallback key, matching the built-in QQ
            // read route that only answers a numeric songId.
            if platform == .tx,
               let numeric = track.sourceMetadata["id"], !numeric.isEmpty {
                keys.insert("tx|id:\(numeric)")
            }
        }
        return keys
    }

    private static func builtinLikedKeys(_ platform: LXCatalogPlatform) async throws -> Set<String> {
        switch platform {
        case .wy:
            await AccountStore.shared.refreshLibrary(force: true)
            if AccountStore.shared.isLibraryRateLimited {
                throw ServiceError.message("操作频繁，请稍候再试")
            }
            guard AccountStore.shared.isLoggedIn, AccountStore.shared.likedIDsLoaded else {
                throw ServiceError.message("网易云收藏状态回读失败，请稍后重试")
            }
            return Set(AccountStore.shared.likedTrackIDs.map { "wy|\($0)" })
        case .tx:
            // freshCookie also covers the plugin-fallback case:
            // it returns the plugin session cookie recomposed
            // from the plugin credentials.
            guard let cookie = await QQMusicSessionStore.shared.freshCookie() else {
                throw ServiceError.message("请先登录 QQ 音乐")
            }
            // Throwing read route: carries QQ's real code (e.g.
            // the 80105 credential hint) instead of a generic
            // read-back failure.
            let rows = try await QQMusicAPI.shared.likedSongRows(cookie: cookie)
            var keys = Set<String>()
            for row in rows {
                if let track = LXCatalogService.parseTrack(row, source: .tx) {
                    keys.insert(CloudFavoriteStore.key(for: track))
                }
                let numeric = (row["songId"] as? Int) ?? (row["songid"] as? Int)
                    ?? (row["id"] as? Int)
                    ?? Int((row["songId"] as? String) ?? "")
                if let numeric, numeric > 0 {
                    keys.insert("tx|id:\(numeric)")
                }
            }
            return keys
        case .kg, .kw, .aggregate:
            return []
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
        DiagnosticLogStore.shared.append(level: failed ? .warning : .info, category: "我的收藏", message: message, detail: detail, runCategory: .network)
    }

    /// Release year from a NetEase millisecond publish timestamp;
    /// nil when the provider reports no usable date.
    private static func albumYear(fromPublishTimeMS publishTime: Int) -> Int? {
        guard publishTime > 0 else { return nil }
        return Calendar.current.component(
            .year, from: Date(timeIntervalSince1970: Double(publishTime) / 1000))
    }
}

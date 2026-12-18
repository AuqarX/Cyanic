import Foundation

/// NetEase Cloud Music API surface.
///
/// Every request runs through the ported MeloX direct client
/// (`MeloXNeteaseDirectClient`) with MeloX's endpoints, parameters,
/// transport choices (weapi/eapi, authenticated or not) and response
/// models. This enum is only the adapter that maps MeloX models onto
/// Echo's view models so the UI call surface stays unchanged.
///
/// A few endpoints MeloX does not have (VIP membership info, FM trash,
/// similar artists, the web search-suggest shape, comment posting, the
/// daily recommended-playlist resource) keep their NetEase routes but run
/// over the MeloX transport with MeloX's weapi → authenticated-eapi
/// empty-body fallback.
/// Tolerant model for `/api/songplay/dynamic-cover`. Every field is
/// optional: songs without a dynamic cover answer `code` 200 with an
/// empty or missing `data`, and the dimension fields (`height` /
/// `weight` / `width`) come and go between responses.
struct NeteaseSongDynamicCoverResponse: Decodable {
    struct Body: Decodable {
        let videoPlayUrl: String?
        let height: Int?
        let weight: Int?
        let width: Int?
        let needTransition: Bool?
    }

    let code: Int?
    let message: String?
    let msg: String?
    let data: Body?
    /// True when the payload carried a non-null `data` value that the
    /// tolerant `try?` decode could not turn into a `Body` (schema
    /// drift). That is an inconclusive answer, never proof of "no
    /// dynamic cover", so callers must not negative-cache it.
    let dataDecodeFailed: Bool

    private enum CodingKeys: String, CodingKey {
        case code, message, msg, data
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // The business code arrives as a JSON number here, but accept the
        // string form other NetEase routes use.
        code = (try? container.decode(Int.self, forKey: .code))
            ?? (try? container.decode(String.self, forKey: .code)).flatMap(Int.init)
        message = try? container.decode(String.self, forKey: .message)
        msg = try? container.decode(String.self, forKey: .msg)
        data = try? container.decode(Body.self, forKey: .data)
        let dataPresent = container.contains(.data)
            && !((try? container.decodeNil(forKey: .data)) ?? true)
        dataDecodeFailed = dataPresent && data == nil
    }
}

enum NeteaseAPI {
    private static var client: MeloXNeteaseDirectClient { .shared }

    /// MeloX's `validate(responseCode:message:)`: business codes outside
    /// 200..<300 are errors (301 keeps Echo's dedicated login error).
    static func validate(_ code: Int, message: String? = nil) throws {
        guard (200..<300).contains(code) else {
            if code == 301 { throw NeteaseAPIError.needLogin }
            throw NeteaseAPIError.business(code: code, message: message)
        }
    }

    /// MeloX's compatibility pattern for weapi routes that answer
    /// CFNetwork with an HTTP 200 empty body: keep the original route and
    /// parameters, switching only to the authenticated eapi transport.
    private static func weapiOrAuthenticatedEapi<T: Decodable>(
        _ type: T.Type, _ path: String, _ data: [String: Any] = [:]
    ) async throws -> T {
        do {
            return try await client.weapi(path, data: data)
        } catch is CancellationError {
            throw CancellationError()
        } catch NeteaseAPIError.emptyResponse {
            return try await client.eapi(path, data: data, authenticated: true)
        }
    }

    // MARK: - Social

    enum SocialKind: String, Hashable {
        case follows, fans
        var title: String { self == .follows ? "关注" : "粉丝" }
    }

    struct SocialPage {
        let users: [UserProfile]
        let hasMore: Bool
    }

    static func userSocial(uid: Int, kind: SocialKind, offset: Int, limit: Int = 30) async throws -> SocialPage {
        switch kind {
        case .follows:
            // Mirrors MeloX's follows page (user_follows.js parameters).
            let path = "/api/user/getfollows/\(uid)"
            let data: [String: Any] = ["offset": offset, "limit": limit, "order": true]
            let response: MeloXFollowsResponse = try await weapiOrAuthenticatedEapi(
                MeloXFollowsResponse.self, path, data
            )
            try validate(response.code, message: response.message)
            let users = response.follow.map(MeloXNeteaseAdapter.userProfile(from:))
            let more = response.more ?? (users.count == limit)
            return SocialPage(users: users, hasMore: more && !users.isEmpty)
        case .fans:
            let path = "/api/user/getfolloweds/\(uid)"
            let data: [String: Any] = [
                "offset": offset, "limit": limit, "order": true,
                "time": "0", "getcounts": "true",
            ]
            let response: MeloXFollowedsResponse = try await weapiOrAuthenticatedEapi(
                MeloXFollowedsResponse.self, path, data
            )
            try validate(response.code, message: response.message)
            let users = response.followeds.map(MeloXNeteaseAdapter.userProfile(from:))
            let more = response.more ?? (users.count == limit)
            return SocialPage(users: users, hasMore: more && !users.isEmpty)
        }
    }

    struct UserDetail {
        let profile: UserProfile
        let level: Int?
        let follows: Int?
        let fans: Int?
        let listenSongs: Int?
        let playlistCount: Int?
        let eventCount: Int?
    }

    /// MeloX's `userDetail`: weapi `/v1/user/detail/{id}`, falling back to
    /// the versioned authenticated eapi route on an empty body.
    private static func meloUserDetail(
        userID: Int
    ) async throws -> (profile: MeloXAccountProfile, level: Int, listenSongs: Int) {
        let response: MeloXAccountDetailResponse
        do {
            response = try await client.weapi("/api/v1/user/detail/\(userID)")
        } catch is CancellationError {
            throw CancellationError()
        } catch NeteaseAPIError.emptyResponse {
            response = try await client.eapi(
                "/api/w/v1/user/detail/\(userID)",
                data: ["all": "true", "userId": userID],
                authenticated: true
            )
        }
        try validate(response.code, message: response.message)
        guard let profile = response.profile else {
            throw NeteaseAPIError.business(code: -1, message: "未获取到个人资料")
        }
        return (profile, response.level ?? 0, response.listenSongs ?? 0)
    }

    static func userDetail(uid: Int) async throws -> UserDetail {
        let detail = try await meloUserDetail(userID: uid)
        guard detail.profile.id == uid else {
            throw NeteaseAPIError.business(code: -1, message: "个人资料与用户不匹配")
        }
        return UserDetail(
            profile: MeloXNeteaseAdapter.userProfile(
                from: detail.profile,
                level: detail.level,
                listenSongs: detail.listenSongs
            ),
            level: detail.level,
            follows: detail.profile.follows,
            fans: detail.profile.followeds,
            listenSongs: detail.listenSongs,
            playlistCount: detail.profile.playlistCount,
            eventCount: detail.profile.eventCount
        )
    }

    // MARK: - Auth

    private struct QRKeyResponse: Decodable {
        let code: Int
        let unikey: String
    }

    static func qrKey() async throws -> String {
        let response: QRKeyResponse = try await client.weapi(
            "/api/login/qrcode/unikey", data: ["type": 1]
        )
        try validate(response.code)
        return response.unikey
    }

    static func qrLoginURL(unikey: String) -> String {
        "https://music.163.com/login?codekey=\(unikey)"
    }

    struct QRCheckResponse: Decodable {
        let code: Int
        let message: String?
        let nickname: String?
        let avatarUrl: String?
    }

    /// Codes: 800 expired · 801 waiting · 802 scanned · 803 success.
    /// On 803 the auth cookies arrive via Set-Cookie and are absorbed by the client.
    static func qrCheck(unikey: String) async throws -> QRCheckResponse {
        try await client.weapi(
            "/api/login/qrcode/client/login",
            data: ["key": unikey, "type": 1]
        )
    }

    /// Sends an SMS verification code for phone-number login
    /// (upstream: `/api/sms/captcha/sent`).
    static func sendSMSCode(phone: String, countryCode: String = "86") async throws {
        let response: MeloXAPIStatusResponse = try await client.weapi(
            "/api/sms/captcha/sent",
            data: [
                "ctcode": countryCode, "cellphone": phone,
                "secrete": "music_middleuser_pclogin",
            ]
        )
        try validate(response.code, message: response.message)
    }

    /// Phone-number login with an SMS code (upstream: `/api/w/login/cellphone`).
    /// Auth cookies arrive via Set-Cookie.
    static func loginCellphone(phone: String, captcha: String, countryCode: String = "86") async throws {
        let response: MeloXAPIStatusResponse = try await client.weapi(
            "/api/w/login/cellphone",
            data: [
                "type": "1", "https": "true",
                "phone": phone, "countrycode": countryCode,
                "captcha": captcha, "remember": "true",
                "secureCaptcha": "",
            ]
        )
        try validate(response.code, message: response.message)
        guard client.isLoggedIn else {
            throw NeteaseAPIError.business(code: -1, message: String(localized: "登录失败，请重试"))
        }
    }

    static func logout() async {
        do {
            let _: MeloXAPIStatusResponse = try await client.weapi("/api/logout")
        } catch {
            // Local sign-out proceeds even when the server call fails.
        }
        client.clearAuthCookies()
    }

    static func refreshLogin() async {
        do {
            let _: MeloXAPIStatusResponse = try await client.weapi("/api/login/token/refresh")
        } catch {
            // Best-effort refresh; the next account call reports real expiry.
        }
    }

    static func userAccount() async throws -> UserProfile? {
        // MeloX's accountProfile: versioned authenticated route first, then
        // the original account route for accounts that answer empty there.
        let profile: MeloXAccountProfile
        do {
            let response: MeloXAccountResponse = try await client.eapi(
                "/api/w/nuser/account/get", authenticated: true
            )
            guard response.code == 200, let found = response.profile else {
                throw NeteaseAPIError.needLogin
            }
            profile = found
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let response: MeloXAccountResponse = try await client.eapi(
                "/api/nuser/account/get", authenticated: true
            )
            guard response.code == 200, let found = response.profile else {
                return nil
            }
            profile = found
        }
        let account = MeloXNeteaseAdapter.userProfile(from: profile)
        // The account endpoint often omits level, follows and listen counts;
        // MeloX's userDetail carries them. Keep the account profile if it fails.
        guard let detail = try? await meloUserDetail(userID: profile.id) else {
            return account
        }
        return account.mergingDetail(
            level: detail.level,
            listenSongs: detail.listenSongs,
            follows: detail.profile.follows ?? account.follows,
            followeds: detail.profile.followeds ?? account.followeds
        )
    }

    /// Membership as the NetEase client sees it. `/w/nuser/account/get` often reports
    /// `vipType` 0 for SVIP accounts, which wrongly hid every premium audio tier.
    struct VIPInfo: Sendable {
        let isActive: Bool
        let label: String?
    }

    private struct VIPInfoResponse: Decodable {
        struct Part: Decodable {
            let vipCode: Int?
            let expireTime: Int?
        }
        struct Body: Decodable {
            let redVipLevel: Int?
            let associator: Part?
            let musicPackage: Part?
            let redplus: Part?
        }
        let data: Body?
    }

    static func vipInfo() async -> VIPInfo? {
        let response: VIPInfoResponse? = try? await client.weapi(
            "/api/music-vip-membership/client/vip/info"
        )
        guard let body = response?.data else { return nil }
        let now = Int(Date().timeIntervalSince1970 * 1000)
        func active(_ part: VIPInfoResponse.Part?) -> Bool { (part?.expireTime ?? 0) > now }
        if active(body.redplus) { return VIPInfo(isActive: true, label: "黑胶 SVIP") }
        if active(body.associator) { return VIPInfo(isActive: true, label: "黑胶 VIP") }
        if active(body.musicPackage) { return VIPInfo(isActive: true, label: "音乐包") }
        return VIPInfo(isActive: false, label: nil)
    }

    // MARK: - User library

    /// MeloX's `userPlaylistPage`: authenticated eapi `/user/playlist`.
    private static func userPlaylistPage(
        uid: Int, limit: Int, offset: Int
    ) async throws -> MeloXUserPlaylistsResponse {
        let page: MeloXUserPlaylistsResponse = try await client.eapi(
            "/api/user/playlist",
            data: ["uid": uid, "limit": limit, "offset": offset, "includeVideo": true],
            authenticated: true
        )
        try validate(page.code)
        return page
    }

    static func userPlaylists(uid: Int, limit: Int = 2000, offset: Int = 0) async throws -> [PlaylistSummary] {
        // MeloX asks for at most 2,000 playlists in one request; paging
        // this route made later empty responses discard a valid first
        // page, so the page is fetched as asked (callers may still page
        // explicitly through `offset`).
        let page = try await userPlaylistPage(
            uid: uid, limit: min(max(limit, 1), 2_000), offset: offset
        )
        return MeloXNeteaseAdapter.playlistSummaries(from: page.playlist)
    }

    static func likedTrackIDs(uid: Int) async throws -> [Int] {
        // MeloX's likedSongIDs: the liked playlist's ordered track ids first,
        // the like-list endpoint only as a fallback.
        do {
            let page = try await userPlaylistPage(uid: uid, limit: 2_000, offset: 0)
            if let liked = page.playlist.first(where: { $0.specialType == 5 }) {
                let detail = try await meloPlaylist(id: liked.id, trackLimit: 0)
                if !detail.playlist.trackIDs.isEmpty || detail.playlist.trackCount == 0 {
                    return detail.playlist.trackIDs.map(\.id)
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Fall through to the like-list endpoint below.
        }
        let response: MeloXLikedSongsResponse = try await client.eapi(
            "/api/song/like/get", data: ["uid": uid], authenticated: true
        )
        try validate(response.code)
        return response.ids
    }

    static func likeTrack(id: Int, like: Bool) async throws {
        let response: MeloXAPIStatusResponse = try await client.eapi(
            "/api/radio/like",
            data: ["alg": "itembased", "trackId": id, "like": like, "time": "3"],
            authenticated: true
        )
        try validate(
            response.code,
            message: response.message ?? String(localized: "操作失败，专辑下架或版权锁定")
        )
    }

    static func likedAlbums(limit: Int = 500, offset: Int = 0) async throws -> [AlbumSummary] {
        let response: MeloXSubscribedAlbumsResponse = try await weapiOrAuthenticatedEapi(
            MeloXSubscribedAlbumsResponse.self,
            "/api/album/sublist",
            ["limit": max(limit, 1), "offset": offset, "total": true]
        )
        try validate(response.code, message: response.message)
        return (response.albums ?? []).map(MeloXNeteaseAdapter.albumSummary(from:))
    }

    static func likedArtists(limit: Int = 500, offset: Int = 0) async throws -> [ArtistSummary] {
        let response: MeloXSubscribedArtistsResponse = try await weapiOrAuthenticatedEapi(
            MeloXSubscribedArtistsResponse.self,
            "/api/artist/sublist",
            ["limit": max(limit, 1), "offset": offset, "total": true]
        )
        try validate(response.code, message: response.message)
        return response.artists.map(MeloXNeteaseAdapter.artistSummary(from:))
    }

    static func playRecords(uid: Int, week: Bool) async throws -> [PlayRecordItem] {
        let response: MeloXUserPlayRecordsResponse = try await weapiOrAuthenticatedEapi(
            MeloXUserPlayRecordsResponse.self,
            "/api/v1/play/record",
            ["uid": uid, "type": week ? 1 : 0]
        )
        try validate(response.code, message: response.message)
        let records = week ? response.weekData : response.allData
        return records
            .filter { $0.song.id > 0 }
            .map(MeloXNeteaseAdapter.playRecordItem(from:))
    }

    struct CloudResponse: Decodable {
        let data: [CloudSongItem]?
        let hasMore: Bool?
        /// Bytes; served as a number or a numeric string depending on account age.
        let size: Int64?
        let maxSize: Int64?

        init(data: [CloudSongItem]?, hasMore: Bool?, size: Int64?, maxSize: Int64?) {
            self.data = data
            self.hasMore = hasMore
            self.size = size
            self.maxSize = maxSize
        }

        private enum CodingKeys: String, CodingKey {
            case data, hasMore, size, maxSize
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            data = try? c.decode([CloudSongItem].self, forKey: .data)
            hasMore = try? c.decode(Bool.self, forKey: .hasMore)
            size = (try? c.decode(Int64.self, forKey: .size))
                ?? (try? c.decode(String.self, forKey: .size)).flatMap(Int64.init)
            maxSize = (try? c.decode(Int64.self, forKey: .maxSize))
                ?? (try? c.decode(String.self, forKey: .maxSize)).flatMap(Int64.init)
        }
    }

    static func cloudSongs(limit: Int = 1000, offset: Int = 0) async throws -> CloudResponse {
        let page: MeloXCloudMusicPage = try await weapiOrAuthenticatedEapi(
            MeloXCloudMusicPage.self,
            "/api/v1/cloud/get",
            ["limit": limit, "offset": offset]
        )
        try validate(page.code)
        return CloudResponse(
            data: page.data.map(MeloXNeteaseAdapter.cloudSongItem(from:)),
            hasMore: page.hasMore,
            size: page.size,
            maxSize: page.maxSize
        )
    }

    static func cloudDelete(id: Int) async throws {
        let response: MeloXAPIStatusResponse = try await weapiOrAuthenticatedEapi(
            MeloXAPIStatusResponse.self,
            "/api/cloud/del",
            ["songIds": [id]]
        )
        try validate(response.code, message: response.message)
    }

    /// MeloX's playback reporting: both `startplay` and `play` weblogs go
    /// to the client-log endpoint over authenticated eapi with an OSX
    /// client cookie. `startplay` writes the song into 最近播放; `play`
    /// carries the elapsed listening time.
    @discardableResult
    static func scrobbleStart(trackID: Int, sourceID: Int) async -> Bool {
        await submitPlaybackLog(action: "startplay", fields: [
            "id": String(trackID),
            "type": "song",
            "mainsite": "1",
            "mainsiteWeb": "1",
            "content": "id=\(sourceID)",
        ])
    }

    /// Sends a `play` weblog with elapsed listening time over **weapi**,
    /// matching MeloX's `recordPlaybackDuration` and the public
    /// NeteaseCloudMusicApi `scrobble.js` shape. The previous build sent
    /// this event through the eapi clientlog channel (which only feeds
    /// 最近播放): the server answered 200 and the day view moved, but the
    /// cumulative listening total never credited. Field types follow
    /// MeloX exactly (numeric id/sourceId/time/mainsite, empty content);
    /// `end` is `playend` for a natural finish and `interrupt` when the
    /// listener skipped or paused mid-track.
    @discardableResult
    static func scrobbleFinish(
        trackID: Int, sourceID: Int, seconds: Int, interrupted: Bool = false
    ) async -> Bool {
        guard seconds > 0 else { return false }
        let fields: [String: Any] = [
            "download": 0,
            "end": interrupted ? "interrupt" : "playend",
            "id": trackID,
            "sourceId": sourceID,
            "time": seconds,
            "type": "song",
            "wifi": 0,
            "source": "list",
            "mainsite": 1,
            "content": "",
        ]
        guard let logsJSON = playbackLogJSON(action: "play", fields: fields) else {
            return false
        }
        do {
            let response: MeloXAPIStatusResponse = try await client.weapi(
                "/api/feedback/weblog",
                data: ["logs": logsJSON],
                retryEmptyResponse: false
            )
            await logPlaybackResult(
                code: response.code, channel: "weapi", logsJSON: logsJSON)
            return response.code == 200
        } catch {
            await logPlaybackFailure(
                error: error, channel: "weapi", logsJSON: logsJSON)
            return false
        }
    }

    private static func playbackLogJSON(action: String, fields: [String: Any]) -> String? {
        let logs: [[String: Any]] = [["action": action, "json": fields]]
        guard let logsData = try? JSONSerialization.data(withJSONObject: logs) else {
            return nil
        }
        return String(data: logsData, encoding: .utf8)
    }

    private static func logPlaybackResult(
        code: Int, channel: String, logsJSON: String
    ) async {
        await MainActor.run {
            DiagnosticLogStore.shared.append(
                level: code == 200 ? .info : .warning,
                category: "网易云时长",
                message: code == 200 ? "播放上报已接收" : "播放上报被网易云拒绝",
                detail: "channel=\(channel) code=\(code)\n\(logsJSON)", runCategory: .network)
        }
    }

    private static func logPlaybackFailure(
        error: Error, channel: String, logsJSON: String
    ) async {
        await MainActor.run {
            DiagnosticLogStore.shared.append(
                level: .warning, category: "网易云时长",
                message: "听歌时长上报失败",
                detail: "channel=\(channel)\n\(error.localizedDescription)\n\(logsJSON)", runCategory: .network)
        }
    }

    private static func submitPlaybackLog(
        action: String,
        fields: [String: Any]
    ) async -> Bool {
        guard let logsJSON = playbackLogJSON(action: action, fields: fields) else {
            return false
        }
        do {
            let response: MeloXAPIStatusResponse = try await client.eapi(
                "/api/feedback/weblog",
                data: ["logs": logsJSON],
                authenticated: true,
                domain: "https://clientlog.music.163.com",
                cookieOS: "osx"
            )
            await logPlaybackResult(
                code: response.code, channel: "eapi-clientlog", logsJSON: logsJSON)
            return response.code == 200
        } catch {
            await logPlaybackFailure(
                error: error, channel: "eapi-clientlog", logsJSON: logsJSON)
            return false
        }
    }

    // MARK: - Playlists

    static func personalizedPlaylists(limit: Int = 30, bypassCache: Bool = false) async throws -> [PlaylistSummary] {
        let response: MeloXPersonalizedResponse = try await client.eapi(
            "/api/personalized/playlist",
            data: ["limit": limit, "total": true, "n": 1_000],
            bypassCache: bypassCache
        )
        return MeloXNeteaseAdapter.playlistSummaries(from: response.result)
    }

    /// Logged-in daily recommended playlists.
    static func recommendResource() async throws -> [PlaylistSummary] {
        let response: MeloXRecommendResourceResponse = try await weapiOrAuthenticatedEapi(
            MeloXRecommendResourceResponse.self,
            "/api/v1/discovery/recommend/resource"
        )
        return MeloXNeteaseAdapter.playlistSummaries(from: response.recommend)
    }

    static func dailyRecommendSongs(afresh: Bool = false) async throws -> [Track] {
        let path = "/api/v3/discovery/recommend/songs"
        let data: [String: Any] = afresh ? ["afresh": true] : [:]
        let response: MeloXDailySongsResponse
        do {
            response = try await client.eapi(path, data: data)
        } catch is CancellationError {
            throw CancellationError()
        } catch NeteaseAPIError.emptyResponse {
            response = try await client.weapi(path, data: data)
        }
        return MeloXNeteaseAdapter.tracks(from: response.data?.dailySongs ?? [])
    }

    struct PlaylistDetailResponse: Decodable {
        var playlist: PlaylistDetail
        let privileges: [TrackPrivilege]?

        init(playlist: PlaylistDetail, privileges: [TrackPrivilege]?) {
            self.playlist = playlist
            self.privileges = privileges
        }
    }

    /// MeloX's `playlist(id:trackLimit:)`: eapi `/v6/playlist/detail` with
    /// `n` capped at 100 embedded tracks, then the ordered `trackIds` are
    /// completed through `songDetailsCollection` — only the ids the detail
    /// payload did not already embed are fetched, in batches of 100, and
    /// the result is re-ordered by `trackIds`. There is no total-count cap:
    /// `trackLimit: nil` completes the whole playlist.
    private static func meloPlaylist(
        id: Int,
        trackLimit: Int?
    ) async throws -> (playlist: MeloXPlaylist, privileges: [MeloXTrackPrivilege]) {
        let embeddedTrackCount = min(max(trackLimit ?? 100, 0), 100)
        let response: MeloXPlaylistDetailResponse = try await client.eapi(
            "/api/v6/playlist/detail",
            data: ["id": id, "n": embeddedTrackCount, "s": 8]
        )
        var playlist = response.playlist
        var privileges = response.privileges ?? []
        guard !playlist.trackIDs.isEmpty else {
            if let trackLimit, playlist.tracks.count > trackLimit {
                playlist.tracks = Array(playlist.tracks.prefix(max(trackLimit, 0)))
            }
            return (playlist, privileges)
        }

        let requestedTrackIDs: [Int]
        if let trackLimit {
            requestedTrackIDs = Array(playlist.trackIDs.prefix(max(trackLimit, 0)).map(\.id))
        } else {
            requestedTrackIDs = playlist.trackIDs.map(\.id)
        }
        let filled = try await meloSongDetailsCollection(
            ids: requestedTrackIDs,
            prefetched: playlist.tracks
        )
        playlist.tracks = filled.songs
        privileges.append(contentsOf: filled.privileges)
        return (playlist, privileges)
    }

    /// MeloX's `songDetailsCollection`: prefetched songs are reused, only
    /// missing ids are fetched (batches of 100), order follows `ids`.
    private static func meloSongDetailsCollection(
        ids: [Int],
        prefetched: [MeloXSong] = []
    ) async throws -> (songs: [MeloXSong], privileges: [MeloXTrackPrivilege]) {
        guard !ids.isEmpty else { return ([], []) }

        var detailsByID = Dictionary(
            prefetched.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var privilegesByID: [Int: MeloXTrackPrivilege] = [:]
        let missingIDs = ids.filter { detailsByID[$0] == nil }

        for start in stride(from: 0, to: missingIDs.count, by: 100) {
            try Task.checkCancellation()
            let end = min(start + 100, missingIDs.count)
            let batch = try await meloSongDetails(
                ids: Array(missingIDs[start..<end])
            )
            for song in batch.songs {
                detailsByID[song.id] = song
            }
            for privilege in batch.privileges ?? [] where privilege.id > 0 {
                privilegesByID[privilege.id] = privilege
            }
        }

        return (
            ids.compactMap { detailsByID[$0] },
            ids.compactMap { privilegesByID[$0] }
        )
    }

    /// MeloX's `songDetails`: weapi `/v3/song/detail` with the `c` id list,
    /// switching to the same route over eapi on an empty body.
    private static func meloSongDetails(ids: [Int]) async throws -> MeloXSongDetailResponse {
        let songs = ids.map { ["id": $0] }
        let songsData = try JSONSerialization.data(withJSONObject: songs)
        guard let songsJSON = String(data: songsData, encoding: .utf8) else {
            throw NeteaseAPIError.decoding("song detail request encoding")
        }
        let path = "/api/v3/song/detail"
        do {
            return try await client.weapi(path, data: ["c": songsJSON])
        } catch is CancellationError {
            throw CancellationError()
        } catch NeteaseAPIError.emptyResponse {
            return try await client.eapi(path, data: ["c": songsJSON])
        }
    }

    static func playlistDetail(id: Int) async throws -> PlaylistDetailResponse {
        let result = try await meloPlaylist(id: id, trackLimit: nil)
        return PlaylistDetailResponse(
            playlist: MeloXNeteaseAdapter.playlistDetail(from: result.playlist),
            privileges: MeloXNeteaseAdapter.trackPrivileges(from: result.privileges)
        )
    }

    /// A few songs from a chart, enough for rotating cover art. Avoids the full
    /// playlist payload used by playback.
    static func playlistPreview(id: Int, limit: Int = 8) async throws -> [Track] {
        let result = try await meloPlaylist(id: id, trackLimit: limit)
        return Array(
            MeloXNeteaseAdapter.tracks(from: result.playlist.tracks).prefix(limit)
        )
    }

    struct PlaylistBrief: Decodable {
        struct Body: Decodable {
            let id: Int
            let name: String?
            let coverImgUrl: String?
        }

        let playlist: Body
    }

    /// Lightweight name + cover fetch (used for the personalized radar playlists,
    /// whose title/artwork are generated per account).
    static func playlistBrief(id: Int) async throws -> PlaylistBrief.Body {
        let result = try await meloPlaylist(id: id, trackLimit: 0)
        return PlaylistBrief.Body(
            id: result.playlist.id,
            name: result.playlist.name,
            coverImgUrl: result.playlist.coverURLString
        )
    }

    struct SongDetailResponse: Decodable {
        let songs: [Track]
        let privileges: [TrackPrivilege]?
    }

    static func songDetails(ids: [Int]) async throws -> SongDetailResponse {
        guard !ids.isEmpty else { return SongDetailResponse(songs: [], privileges: []) }
        let filled = try await meloSongDetailsCollection(ids: ids)
        return SongDetailResponse(
            songs: MeloXNeteaseAdapter.tracks(from: filled.songs),
            privileges: MeloXNeteaseAdapter.trackPrivileges(from: filled.privileges)
        )
    }

    struct TopPlaylistResponse: Decodable {
        let playlists: [PlaylistSummary]
        let total: Int?
        let more: Bool?
    }

    static func topPlaylists(category: String, order: String = "hot",
                             limit: Int = 50, offset: Int = 0,
                             bypassCache: Bool = false) async throws -> TopPlaylistResponse {
        // order=new 是官方网页端（weapi）口径：eapi 的
        // /api/playlist/list 对 order=new 回 code=200 空列表
        // （#125 真机日志：全部/华语/ACG 反复 count=0，同页
        // toplist/highquality/personalized 均正常；MeloX 只用
        // eapi+hot）。最新排序走 weapi（music.163.com 歌单
        // 广场同路线），hot 保持 MeloX 的 eapi 路线。
        let data: [String: Any] = [
            "cat": category, "order": order,
            "offset": offset, "limit": limit, "total": true,
        ]
        let response: MeloXTopPlaylistsResponse = order == "new"
            ? try await client.weapi("/api/playlist/list", data: data,
                                     bypassCache: bypassCache)
            : try await client.eapi("/api/playlist/list", data: data,
                                    bypassCache: bypassCache)
        return TopPlaylistResponse(
            playlists: MeloXNeteaseAdapter.playlistSummaries(from: response.playlists),
            total: response.total,
            more: response.more
        )
    }

    struct HighQualityResponse: Decodable {
        let playlists: [PlaylistSummary]
        let lasttime: Int?
        let more: Bool?
    }

    static func highQualityPlaylists(category: String = "全部", limit: Int = 50,
                                     before: Int = 0,
                                     bypassCache: Bool = false) async throws -> HighQualityResponse {
        let response: MeloXTopPlaylistsResponse = try await client.eapi(
            "/api/playlist/highquality/list",
            data: ["cat": category, "limit": limit, "lasttime": before, "total": true],
            bypassCache: bypassCache
        )
        return HighQualityResponse(
            playlists: MeloXNeteaseAdapter.playlistSummaries(from: response.playlists),
            lasttime: response.lasttime,
            more: response.more
        )
    }

    static func toplists(bypassCache: Bool = false) async throws -> [ToplistItem] {
        let response: MeloXToplistsResponse = try await client.eapi("/api/toplist", bypassCache: bypassCache)
        return response.list.map(MeloXNeteaseAdapter.toplistItem(from:))
    }

    @discardableResult
    static func createPlaylist(name: String, isPrivate: Bool) async throws -> Int? {
        let response: MeloXPlaylistCreationResponse = try await client.weapi(
            "/api/playlist/create",
            data: ["name": name, "privacy": isPrivate ? "10" : "0", "type": "NORMAL"]
        )
        try validate(response.code, message: response.message)
        return response.playlist?.id ?? response.id
    }

    static func deletePlaylist(id: Int) async throws {
        let response: MeloXAPIStatusResponse = try await client.weapi(
            "/api/playlist/remove", data: ["ids": "[\(id)]"]
        )
        try validate(response.code, message: response.message)
    }

    static func subscribePlaylist(id: Int, subscribe: Bool) async throws {
        let path = subscribe ? "/api/playlist/subscribe" : "/api/playlist/unsubscribe"
        let response: MeloXAPIStatusResponse = try await client.weapi(
            path, data: ["id": id], retryEmptyResponse: false
        )
        try validate(response.code, message: response.message)
    }

    static func playlistTracks(op: String, playlistID: Int, trackIDs: [Int]) async throws {
        // MeloX manipulates one track per request; run the batch in order.
        for trackID in trackIDs {
            try Task.checkCancellation()
            try await manipulatePlaylistTrack(
                id: trackID, playlistID: playlistID, operation: op
            )
        }
    }

    /// MeloX's `manipulatePlaylistTrack`: authenticated eapi
    /// `/v1/playlist/manipulate/tracks`, retrying with the id doubled on
    /// the 512 already-in-playlist response.
    private static func manipulatePlaylistTrack(
        id: Int, playlistID: Int, operation: String
    ) async throws {
        let path = "/api/v1/playlist/manipulate/tracks"
        let trackID = String(id)
        var response: MeloXAPIStatusResponse = try await client.eapi(
            path,
            data: ["op": operation, "pid": playlistID, "trackIds": "[\"\(trackID)\"]", "imme": "true"],
            authenticated: true
        )
        if response.code == 512 {
            response = try await client.eapi(
                path,
                data: ["op": operation, "pid": playlistID, "trackIds": "[\"\(trackID)\",\"\(trackID)\"]", "imme": "true"],
                authenticated: true
            )
        }
        try validate(response.code, message: response.message)
    }

    /// 心动模式 — generates a heartbeat-mode queue from a seed song in a playlist.
    static func intelligenceList(songID: Int, playlistID: Int) async throws -> [Track] {
        let response: MeloXIntelligenceModeResponse = try await client.eapi(
            "/api/playmode/intelligence/list",
            data: [
                "songId": songID, "type": "fromPlayOne",
                "playlistId": playlistID, "startMusicId": songID, "count": 1,
            ],
            authenticated: true
        )
        try validate(response.code, message: response.message)
        let songIDs = response.data.map(\.id).filter { $0 > 0 }
        guard !songIDs.isEmpty else {
            throw NeteaseAPIError.business(
                code: -1,
                message: String(localized: "心动模式暂无可用歌曲")
            )
        }
        let filled = try await meloSongDetailsCollection(ids: songIDs)
        guard !filled.songs.isEmpty else {
            throw NeteaseAPIError.business(
                code: -1,
                message: String(localized: "心动模式暂无可用歌曲")
            )
        }
        return MeloXNeteaseAdapter.tracks(from: filled.songs)
    }

    // MARK: - Playback source (MeloX playbackSource)

    /// Echo's tier → MeloX's `MusicQuality`. Dolby has no MeloX tier; it is
    /// handled as a lone extra candidate in `meloCandidateLevels`.
    static func meloQuality(for quality: AudioQuality) -> MeloXMusicQuality? {
        switch quality {
        case .master: return .ultraClearMaster
        case .atmos: return .highDefinitionSurround
        case .surround: return .immersiveSurround
        case .hires: return .hiResolution
        case .lossless: return .lossless
        case .exhigh, .higher: return .high
        case .standard: return .standard
        case .dolby: return nil
        }
    }

    /// MeloX's `playbackCandidates`: the tier's fallback chain with tiers
    /// the song's resource table (`l/m/h/sq/hr/je/sk/jm`) rules out removed,
    /// so a request is never spent on a tier the song does not have.
    private static func meloCandidateLevels(
        for quality: AudioQuality,
        availability: TrackAudioAvailability
    ) -> [String] {
        if quality == .dolby {
            return ["dolby", "lossless", "exhigh", "standard"].filter {
                availability.supports(neteaseLevel: $0) != false
            }
        }
        guard let melo = meloQuality(for: quality) else { return ["standard"] }
        return melo.playbackFallbacks.map(\.apiLevel).filter {
            availability.supports(neteaseLevel: $0) != false
        }
    }

    /// MeloX's `requestPlaybackSource` request shape: eapi
    /// `/song/enhance/player/url/v1` with `ids` / `level` / `encodeType`
    /// (plus `immerseType` for the sky tier), over the unauthenticated iOS
    /// eapi header profile with the login cookie injected by the client.
    static func songURL(ids: [Int], level: String) async throws -> [SongURLData] {
        var data: [String: Any] = [
            "ids": "[" + ids.map(String.init).joined(separator: ",") + "]",
            "level": level,
            "encodeType": "flac",
        ]
        if level == "sky" { data["immerseType"] = "c51" }
        let response: MeloXSongURLResponse = try await client.eapi(
            "/api/song/enhance/player/url/v1", data: data
        )
        return response.data.map(MeloXNeteaseAdapter.songURLData(from:))
    }

    /// MeloX's `securePlaybackURL`: upgrade the stream URL to HTTPS.
    private static func securePlaybackURL(from source: String) -> URL? {
        guard var components = URLComponents(string: source) else { return nil }
        if components.scheme?.lowercased() == "http" {
            components.scheme = "https"
        }
        guard let scheme = components.scheme?.lowercased(),
              ["http", "https"].contains(scheme) else { return nil }
        return components.url
    }

    /// One candidate tier of MeloX's playback chain. A tier only counts
    /// when it returns a complete URL: a `freeTrialInfo` preview marker
    /// means the account has no official source at this tier.
    private static func requestPlaybackSource(
        id: Int, level: String
    ) async throws -> SongURLData? {
        let data = try await songURL(ids: [id], level: level)
            .first(where: { $0.id == id })
        // Per-tier evidence so a failed chain can be read back tier by tier
        // (no URL vs trial marker vs short returned duration).
        let outcome: String = {
            guard let data else { return "无命中" }
            if data.freeTrialInfo != nil { return "试听片段" }
            if data.url == nil { return "无URL" }
            return "成功"
        }()
        let tierLine = "请求=\(level) 命中=\(data != nil) 返回level=\(data?.level ?? "-") hasURL=\(data?.url != nil) trial=\(data?.freeTrialInfo != nil) time=\(data?.time ?? 0) fee=\(data?.fee ?? 0) br=\(data?.br ?? 0) 结果=\(outcome)"
        Task { @MainActor in
            DiagnosticLogStore.shared.append(level: .info, category: "网易云音源", message: "取流 \(level)", detail: tierLine, runCategory: .source)
        }
        guard let data, data.freeTrialInfo == nil,
              let raw = data.url, let url = securePlaybackURL(from: raw) else {
            return nil
        }
        return SongURLData(
            id: data.id, url: url.absoluteString, br: data.br, size: data.size,
            type: data.type, level: data.level, fee: data.fee,
            freeTrialInfo: nil, time: data.time, payed: data.payed
        )
    }

    /// Official account playback source, following MeloX's candidate
    /// chain: try the requested tier first, then fall back through lower
    /// tiers, skipping tiers the song's own resource table says it does
    /// not have. When signed out and every tier fails, the official outer
    /// link is the last resort for freely playable songs.
    static func officialPlaybackURL(
        for track: Track, quality: AudioQuality
    ) async throws -> SongURLData? {
        do {
            // Step down tier by tier, judging each answer by the
            // tier it really carries: NetEase can answer a master
            // request with a silently downgraded stream, and
            // accepting it at once would skip the Hi-Res / lossless
            // / 320k requests that might serve more. A downgraded
            // answer is kept as best-so-far while the chain keeps
            // descending; the chain stops once the held tier is at
            // least as good as the next candidate. Transport or
            // business errors still abort the chain (MeloX rule).
            var best: SongURLData?
            var bestRank: Int?
            var unknownFallback: SongURLData?
            func tierRank(_ tier: AudioQuality?) -> Int? {
                tier.flatMap { AudioQuality.allCases.firstIndex(of: $0) }
            }
            for level in meloCandidateLevels(
                for: quality, availability: track.audioAvailability
            ) {
                let levelRank = tierRank(AudioQuality(neteaseLevel: level))
                if let bestRank, let levelRank, levelRank >= bestRank { break }
                guard let data = try await requestPlaybackSource(id: track.id, level: level) else {
                    continue
                }
                let actual = officialQuality(for: data)
                let actualRank = tierRank(actual)
                let decision: String
                if let actualRank, let levelRank, actualRank <= levelRank {
                    decision = "命中"
                } else if actualRank != nil {
                    decision = "降级返回，保留为兜底并继续逐档下探"
                } else {
                    decision = "返回档位不可判定，保留为兜底并继续逐档下探"
                }
                let line = "请求=\(level) 返回level=\(data.level ?? "-") 返回档=\(actual?.lxType ?? "未知") br=\(data.br) 结果=\(decision)"
                Task { @MainActor in
                    DiagnosticLogStore.shared.append(level: decision == "命中" ? .info : .warning, category: "网易云音源", message: "取流判定 \(level)", detail: line, runCategory: .source)
                }
                if let actualRank, let levelRank, actualRank <= levelRank {
                    return data
                }
                if let actualRank {
                    if bestRank == nil || actualRank < bestRank! {
                        best = data
                        bestRank = actualRank
                    }
                } else if unknownFallback == nil {
                    unknownFallback = data
                }
            }
            if let best { return best }
            if let unknownFallback { return unknownFallback }
            // Every candidate tier came back without a playable source.
            guard !client.isLoggedIn else { return nil }
            return SongURLData(
                id: track.id,
                url: "https://music.163.com/song/media/outer/url?id=\(track.id)",
                br: 0, size: 0, type: "mp3", level: "standard",
                fee: track.fee, freeTrialInfo: nil, time: track.durationMS
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Signed out, freely playable songs still resolve through the
            // official outer link; signed in, the failure surfaces so the
            // caller can fall back to third-party sources.
            guard !client.isLoggedIn else { throw error }
            return SongURLData(
                id: track.id,
                url: "https://music.163.com/song/media/outer/url?id=\(track.id)",
                br: 0, size: 0, type: "mp3", level: "standard",
                fee: track.fee, freeTrialInfo: nil, time: track.durationMS
            )
        }
    }

    /// Quality availability is advisory UI data. Keep a slow or unavailable
    /// account endpoint from making the picker wait for the normal API timeout.
    /// URLSession cancellation is propagated when the timeout task wins.
    private static func qualityProbeURL(id: Int, level: String) async -> [SongURLData]? {
        await withTaskGroup(of: [SongURLData]?.self) { group in
            group.addTask {
                try? await songURL(ids: [id], level: level)
            }
            let result = await group.next() ?? nil
            group.cancelAll()
            return result
        }
    }

    /// Probes the account endpoint (MeloX request shape) and returns only
    /// quality tiers for which this song actually has a non-preview URL.
    /// The player uses this instead of advertising every quality label.
    static func officialQualityNames(for id: Int, duration: TimeInterval? = nil,
                                     allowPremium: Bool = false,
                                     availability: TrackAudioAvailability = .unknown) async -> [String] {
        guard id > 0 else { return [] }
        let allProbes: [AudioQuality] = [.master, .atmos, .dolby, .surround,
                                         .hires, .lossless, .exhigh, .standard]
        // Premium tiers are always probed, whatever the local membership flag says (it can be wrong for an
        // SVIP account): the response level below decides what the song really offers.
        // Tiers the song's resource table (l/m/h/sq/hr/je/sk/jm) rules out are
        // skipped instead of probed — they can only answer downgraded.
        let probes = allProbes.filter {
            availability.supports(neteaseLevel: $0.neteaseLevel) != false
        }
        var available = Set<String>()
        // These requests are independent. Launch them together so an expired
        // session or a slow tier cannot multiply the wait by eight.
        let probeTasks = probes.map { requested in
            Task { await qualityProbeURL(id: id, level: requested.neteaseLevel) }
        }
        for (probe, task) in zip(probes, probeTasks) {
            let probed = await task.value
            // Evidence for the quality picker: what NetEase really returned per requested tier.
            if let first = probed?.first {
                let ext = URL(string: first.url ?? "")?.pathExtension ?? "-"
                let line = "请求=\(probe.neteaseLevel) 返回level=\(first.level ?? "-") type=\(first.type ?? "-") ext=\(ext) br=\(first.br) size=\(first.size) fee=\(first.fee) trial=\(first.freeTrialInfo != nil) hasURL=\(first.url != nil)"
                Task { @MainActor in
                    DiagnosticLogStore.shared.append(level: .info, category: "网易云音质", message: "探测 \(probe.neteaseLevel)", detail: line, runCategory: .source)
                }
            }
            guard let response = probed,
                  let data = response.first,
                  let rawURL = data.url,
                  let url = URL(string: rawURL),
                  let scheme = url.scheme?.lowercased(),
                   ["http", "https"].contains(scheme),
                   data.freeTrialInfo == nil else { continue }
            if let duration, duration > 0, data.time > 0,
               TimeInterval(data.time) / 1000 < max(45, duration * 0.65) {
                continue
            }
            if let quality = officialQuality(for: data) {
                available.insert(quality.lxType)
            }
        }
        return AudioQuality.allCases
            .map(\.lxType)
            .filter { available.contains($0) }
            .reduce(into: []) { result, name in
                if !result.contains(name) { result.append(name) }
            }
    }

    /// Maps the server's returned level/format/bitrate to the real tier that
    /// was served. This deliberately prefers response metadata over the
    /// requested tier because VIP restrictions can downgrade a request.
    static func officialQuality(for data: SongURLData) -> AudioQuality? {
        // NetEase can echo the requested `level` and a 999K-ish bitrate even
        // after downgrading an account. Prefer the returned format marker, and
        // only use the bitrate as a conservative fallback.
        // Premium tiers (SVIP master / spatial / dolby) are reported through `level`;
        // the format alone only says "flac" and used to flatten them into lossless.
        switch data.level?.lowercased() {
        case "jymaster": return .master
        case "jyeffect": return .atmos
        case "sky": return .surround
        case "dolby": return .dolby
        default: break
        }
        if let type = data.type?.lowercased() {
            if type.contains("24") || type.contains("hires") || type.contains("highres") {
                return .hires
            }
            if type.contains("flac") || type.contains("ape") {
                return .lossless
            }
        }

        if data.br > 0 {
            switch data.br {
            case 1_800_000...: return .hires
            case 600_000..<1_800_000: return .lossless
            case 300_000..<600_000: return .exhigh
            // 192 kbps (and similar provider-specific bitrates) is not the
            // 320 kbps tier. Keep the safe standard tier instead.
            case 160_000..<300_000: return .standard
            default: return .standard
            }
        }

        // `level` alone is not proof of the returned stream. NetEase can echo
        // the requested level after downgrading an account, so leave the
        // result unknown instead of claiming Master/Atmos/Lossless.
        return nil
    }

    // MARK: - Dynamic cover (lock screen)

    /// Returns the signed dynamic-cover video URL for a song, or nil only
    /// when NetEase definitively has no dynamic cover for it: a validated
    /// 2xx business code whose payload decodes cleanly and carries no
    /// usable `videoPlayUrl`. Everything inconclusive — a missing business
    /// code, a `data` payload the tolerant model could not decode, or a
    /// present-but-unparseable URL — throws instead of returning nil, so
    /// callers can tell "no cover" (safe to negative-cache) apart from
    /// "lookup failed" (retry next play). One retry absorbs a single
    /// transient empty-body or transport failure. The URL expires;
    /// download it immediately.
    static func songDynamicCover(id: Int) async throws -> URL? {
        guard id > 0 else { return nil }
        let response: NeteaseSongDynamicCoverResponse
        do {
            response = try await client.dynamicArtwork(songID: id)
        } catch is CancellationError {
            throw CancellationError()
        } catch NeteaseAPIError.needLogin {
            throw NeteaseAPIError.needLogin
        } catch {
            // One retry for transient transport / empty-body failures;
            // a second failure stays a failure, never a "no cover".
            try await Task.sleep(nanoseconds: 800_000_000)
            response = try await client.dynamicArtwork(songID: id)
        }
        guard let code = response.code else {
            throw NeteaseAPIError.decoding("dynamic-cover response missing business code")
        }
        try validate(code, message: response.message ?? response.msg)
        if response.dataDecodeFailed {
            throw NeteaseAPIError.decoding("dynamic-cover data shape unrecognized")
        }
        guard let raw = response.data?.videoPlayUrl,
              !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        if let url = securePlaybackURL(from: raw) { return url }
        // Salvage a URL the strict parser rejected (unencoded spaces or
        // other illegal characters) before calling the answer
        // inconclusive; a salvaged URL still has to pass the same
        // scheme check inside securePlaybackURL.
        let salvaged = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: " ", with: "%20")
        if let url = securePlaybackURL(from: salvaged) { return url }
        throw NeteaseAPIError.decoding("dynamic-cover videoPlayUrl unparseable")
    }

    // MARK: - Lyrics and comments

    /// MeloX's `neteaseLyrics`: `/song/lyric/v1` (verbatim `yrc` included),
    /// falling back to the line-synced route when the newer one fails.
    static func lyric(id: Int) async throws -> LyricResponse {
        do {
            let response: MeloXLyricResponse = try await client.eapi(
                "/api/song/lyric/v1",
                data: [
                    "id": id, "cp": false, "tv": 0, "lv": 0, "rv": 0, "kv": 0,
                    "yv": 0, "ytv": 0, "yrv": 0,
                ]
            )
            return MeloXNeteaseAdapter.lyricResponse(from: response)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let response: MeloXLyricResponse = try await client.eapi(
                "/api/song/lyric",
                data: ["id": id, "tv": -1, "lv": -1, "rv": -1, "kv": -1, "_nmclfl": 1]
            )
            return MeloXNeteaseAdapter.lyricResponse(from: response)
        }
    }

    struct CommentUser: Decodable {
        let nickname: String?

        init(nickname: String?) {
            self.nickname = nickname
        }

        private enum CodingKeys: String, CodingKey {
            case nickname, name
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            nickname = (try? container.decode(String.self, forKey: .nickname))
                ?? (try? container.decode(String.self, forKey: .name))
        }
    }

    struct CommentItem: Decodable, Identifiable {
        let id: Int
        let content: String
        let likedCount: Int
        let user: CommentUser?
        let time: Int64?

        init(id: Int, content: String, likedCount: Int, user: CommentUser?, time: Int64?) {
            self.id = id
            self.content = content
            self.likedCount = likedCount
            self.user = user
            self.time = time
        }

        private enum CodingKeys: String, CodingKey {
            case id, commentId, content, likedCount, user, time, timestamp, timeStr
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            // The public resource endpoint calls this field `commentId`,
            // while older encrypted responses used `id`.
            func decodeInt(_ key: CodingKeys) -> Int? {
                if let value = try? container.decode(Int.self, forKey: key) {
                    return value
                }
                if let value = try? container.decode(String.self, forKey: key) {
                    return Int(value)
                }
                return nil
            }

            func decodeInt64(_ key: CodingKeys) -> Int64? {
                if let value = try? container.decode(Int64.self, forKey: key) {
                    return value
                }
                if let value = try? container.decode(String.self, forKey: key) {
                    return Int64(value)
                }
                return nil
            }

            if let commentID = decodeInt(.commentId) {
                id = commentID
            } else if let commentID = decodeInt(.id) {
                id = commentID
            } else {
                throw DecodingError.dataCorrupted(.init(
                    codingPath: container.codingPath,
                    debugDescription: "Comment response has no numeric id"
                ))
            }
            content = (try? container.decode(String.self, forKey: .content)) ?? ""
            likedCount = decodeInt(.likedCount) ?? 0
            user = try? container.decode(CommentUser.self, forKey: .user)
            time = decodeInt64(.time) ?? decodeInt64(.timestamp) ?? decodeInt64(.timeStr)
        }
    }

    struct CommentResponse: Decodable {
        let comments: [CommentItem]
        let hotComments: [CommentItem]
        let topComments: [CommentItem]
        let total: Int?

        init(
            comments: [CommentItem],
            hotComments: [CommentItem],
            topComments: [CommentItem],
            total: Int?
        ) {
            self.comments = comments
            self.hotComments = hotComments
            self.topComments = topComments
            self.total = total
        }

        private struct CommentData: Decodable {
            let comments: [CommentItem]?
            let hotComments: [CommentItem]?
            let topComments: [CommentItem]?
            let total: Int?

            private enum CodingKeys: String, CodingKey {
                case comments, hotComments, topComments, total
            }

            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                comments = try? container.decode([CommentItem].self, forKey: .comments)
                hotComments = try? container.decode([CommentItem].self, forKey: .hotComments)
                topComments = try? container.decode([CommentItem].self, forKey: .topComments)
                if let value = try? container.decode(Int.self, forKey: .total) {
                    total = value
                } else if let value = try? container.decode(String.self, forKey: .total) {
                    total = Int(value)
                } else {
                    total = nil
                }
            }
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let direct = (try? container.decode([CommentItem].self, forKey: .comments)) ?? []
            let directHot = (try? container.decode([CommentItem].self, forKey: .hotComments)) ?? []
            let directTop = (try? container.decode([CommentItem].self, forKey: .topComments)) ?? []
            let data = try? container.decode(CommentData.self, forKey: .data)
            // Keep latest, popular, and pinned comments separate so the UI
            // can switch modes without mixing the server's result sets.
            func unique(_ values: [CommentItem]) -> [CommentItem] {
                var seen = Set<Int>()
                return values.filter { seen.insert($0.id).inserted }
            }
            comments = unique(direct + (data?.comments ?? []))
            hotComments = unique(directHot + (data?.hotComments ?? []))
            topComments = unique(directTop + (data?.topComments ?? []))
            if let value = try? container.decode(Int.self, forKey: .total) {
                total = value
            } else if let value = try? container.decode(String.self, forKey: .total) {
                total = Int(value) ?? data?.total
            } else {
                total = data?.total
            }
        }

        private enum CodingKeys: String, CodingKey {
            case comments, hotComments, topComments, total, data
        }
    }

    /// Public comments are metadata only and do not require a NetEase login.
    enum CommentOrder: Int {
        case hot = 1
        case latest = 2
    }

    /// MeloX's `songComments`: weapi `/v1/resource/comments/R_SO_4_{id}`
    /// with `rid` / `limit` / `offset` / `beforeTime`, switching to the
    /// same route over eapi on an empty body. `orderType` carries Echo's
    /// hot/latest switch, which MeloX's single-mode UI does not need.
    static func comments(for songID: Int, limit: Int = 50, offset: Int = 0,
                         order: CommentOrder = .hot) async throws -> CommentResponse {
        let path = "/api/v1/resource/comments/R_SO_4_\(songID)"
        let data: [String: Any] = [
            "rid": songID, "limit": limit, "offset": offset,
            "beforeTime": 0, "orderType": order.rawValue,
        ]
        let response: MeloXSongCommentsResponse
        do {
            response = try await client.weapi(path, data: data)
        } catch is CancellationError {
            throw CancellationError()
        } catch NeteaseAPIError.emptyResponse {
            response = try await client.eapi(path, data: data)
        }
        try validate(response.code)
        return MeloXNeteaseAdapter.commentResponse(from: response)
    }

    /// Publishes a top-level comment to a NetEase song thread.
    /// Reading comments is public, but posting requires the user's NetEase
    /// account cookie. The ID must already be a NetEase song ID.
    static func addComment(songID: Int, content: String) async throws {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard client.isLoggedIn else { throw NeteaseAPIError.needLogin }

        let threadID = "R_SO_4_\(songID)"
        // The client-style route first (`threadId` + `content`), then the two older ones.
        // (path, payload, mobile-client eapi?) — the client-style eapi route goes first.
        let routes: [(String, [String: Any], Bool)] = [
            ("/api/resource/comments/add", ["threadId": threadID, "content": trimmed], true),
            ("/api/resource/comments/add", ["threadId": threadID, "content": trimmed], false),
            ("/api/comment/add", ["type": 0, "id": songID, "threadId": threadID, "content": trimmed,
                                  "commentId": 0, "at": "", "atUserIds": ""], false),
            ("/api/v1/resource/comments/add", ["threadId": threadID, "content": trimmed], false)
        ]
        var lastError: Error?
        var deviceRejections = 0
        for (path, payload, viaEAPI) in routes {
            do {
                let response: MeloXAPIStatusResponse = viaEAPI
                    ? try await client.eapi(path, data: payload)
                    : try await client.weapi(path, data: payload)
                if response.code == 200 { return }
                let message = "code=\(response.code)"
                Task { @MainActor in
                    DiagnosticLogStore.shared.append(level: .warning, category: "网易云评论", message: "发表失败 \(path)", detail: message, runCategory: .network)
                }
                lastError = NeteaseAPIError.business(code: response.code, message: "发表评论失败（\(message)），请稍后重试")
            } catch {
                // A device-security rejection is tried once more through the other client route
                // only; repeating it further can worsen the account risk score.
                if Self.isDeviceVerificationRejection(error) {
                    deviceRejections += 1
                    if deviceRejections >= 2 {
                        throw NeteaseAPIError.business(
                            code: 512,
                            message: "网易云拒绝了当前设备的评论请求，请先在官方网易云客户端完成一次安全验证后再试。"
                        )
                    }
                    continue
                }
                let detail = "\(error.localizedDescription)"
                Task { @MainActor in
                    DiagnosticLogStore.shared.append(level: .warning, category: "网易云评论", message: "发表失败 \(path)", detail: detail, runCategory: .network)
                }
                lastError = error
            }
        }
        throw lastError ?? NeteaseAPIError.business(code: -1, message: "发表评论失败，请稍后重试")
    }

    private static func isDeviceVerificationRejection(_ error: Error) -> Bool {
        let message = error.localizedDescription.lowercased()
        return message.contains("更换设备")
            || message.contains("切换设备")
            || message.contains("安全使用")
            || message.contains("换个设备")
            || message.contains("device")
            || message.contains("risk")
            || message.contains("安全验证")
    }

    static func personalFM() async throws -> [Track] {
        let response: MeloXPersonalFMResponse = try await client.eapi(
            "/api/v1/radio/get",
            data: ["mode": "EXPLORE", "limit": 30],
            authenticated: true
        )
        try validate(response.code, message: response.message)
        return MeloXNeteaseAdapter.tracks(from: response.data.filter { $0.id > 0 })
    }

    static func fmTrash(id: Int) async throws {
        let response: MeloXAPIStatusResponse = try await weapiOrAuthenticatedEapi(
            MeloXAPIStatusResponse.self,
            "/api/radio/trash/add?alg=RT&songId=\(id)&time=25",
            ["songId": id]
        )
        try validate(response.code, message: response.message)
    }

    static func similarSongs(id: Int, limit: Int = 30, offset: Int = 0) async throws -> [Track] {
        let response: MeloXSimilarSongsResponse = try await client.weapi(
            "/api/v1/discovery/simiSong",
            data: ["songid": id, "limit": limit, "offset": max(0, offset)]
        )
        return MeloXNeteaseAdapter.tracks(from: response.songs)
    }

    // MARK: - Albums

    static func album(id: Int) async throws -> AlbumDetailResponse {
        let response: MeloXAlbumDetailResponse = try await client.eapi("/api/v1/album/\(id)")
        return AlbumDetailResponse(
            album: MeloXNeteaseAdapter.albumDetail(from: response.album),
            songs: MeloXNeteaseAdapter.tracks(from: response.songs)
        )
    }

    /// 专辑真实曲目总数缓存（build128，用户下令最小
    /// 例外）：歌手页专辑卡的 size 取不到（≤0）时以
    /// 官方专辑详情回填，进程内缓存、并发 ≤4。
    private actor AlbumSongCountCache {
        private var counts: [Int: Int] = [:]
        private var running = 0
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func cached(_ id: Int) -> Int? { counts[id] }

        func store(_ id: Int, _ value: Int) { counts[id] = value }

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

    private static let albumSongCountCache = AlbumSongCountCache()

    /// 专辑真实曲目总数（build128）：官方专辑详情的
    /// 曲目表长度与 album.size 取大者（两者均为官方
    /// 口径，正常一致）；拉取失败返回 nil，上层不显
    /// 示假数。列表接口 size>0 时调用方直接用 size，
    /// 不必走本函数。
    static func albumSongCount(id: Int) async -> Int? {
        guard id > 0 else { return nil }
        if let cached = await albumSongCountCache.cached(id) { return cached }
        await albumSongCountCache.acquire()
        if let cached = await albumSongCountCache.cached(id) {
            await albumSongCountCache.release()
            return cached
        }
        var resolved: Int?
        if let detail = try? await album(id: id) {
            let candidate = max(detail.songs.count, detail.album.size)
            if candidate > 0 { resolved = candidate }
        }
        if let resolved {
            await albumSongCountCache.store(id, resolved)
        }
        await albumSongCountCache.release()
        return resolved
    }

    static func newAlbums(area: String = "ALL", limit: Int = 30, offset: Int = 0) async throws -> [AlbumSummary] {
        let response: MeloXNewAlbumsResponse = try await client.eapi(
            "/api/album/new",
            data: ["area": area, "limit": limit, "offset": offset, "total": true]
        )
        return response.albums.map(MeloXNeteaseAdapter.albumSummary(from:))
    }

    struct AlbumDynamicResponse: Decodable {
        let isSub: Bool?
        let subCount: Int?
    }

    static func albumDynamic(id: Int) async throws -> AlbumDynamicResponse {
        let response: MeloXAlbumDynamicResponse = try await client.weapi(
            "/api/album/detail/dynamic", data: ["id": id]
        )
        try validate(response.code)
        return AlbumDynamicResponse(isSub: response.isSub, subCount: response.subCount)
    }

    static func subscribeAlbum(id: Int, subscribe: Bool) async throws {
        let path = subscribe ? "/api/album/sub" : "/api/album/unsub"
        let response: MeloXAPIStatusResponse = try await client.weapi(
            path, data: ["id": id]
        )
        try validate(response.code, message: response.message)
    }

    // MARK: - Artists

    struct ArtistResponse: Decodable {
        let artist: ArtistSummary
        let hotSongs: [Track]
    }

    static func artist(id: Int) async throws -> ArtistResponse {
        let response: MeloXArtistDetailResponse = try await client.eapi("/api/v1/artist/\(id)")
        return ArtistResponse(
            artist: MeloXNeteaseAdapter.artistSummary(from: response.artist),
            hotSongs: MeloXNeteaseAdapter.tracks(from: response.hotSongs)
        )
    }

    /// Catalog aliases for lyric matching ("久石譲" → "Joe Hisaishi",
    /// "久石让"). The artist detail payload carries them as alias/trans/
    /// transNames; the MeloX model only decodes `alias`, so this reads the
    /// same endpoint with the full field set.
    static func artistAliases(id: Int) async throws -> [String] {
        struct Response: Decodable {
            struct Artist: Decodable {
                let alias: [String]?
                let trans: String?
                let transNames: [String]?
            }
            let artist: Artist
        }
        guard id > 0 else { return [] }
        let response: Response = try await client.eapi("/api/v1/artist/\(id)")
        let artist = response.artist
        return (artist.alias ?? []) + [artist.trans].compactMap { $0 } + (artist.transNames ?? [])
    }

    /// 歌手全部歌曲分页（build126）：官方 /artist/songs
    /// 按热度序分页，total 为官方总量（头部「N 首歌曲」
    /// 与 musicSize 同源核对），more 指示是否还有下一页。
    struct ArtistSongsResponse: Decodable {
        let tracks: [Track]
        let total: Int?
        let more: Bool?
        /// 服务端原始行数（build127）：分页偏移按原始
        /// 行数推进，解析丢弃的行不造成重复拉取。
        var rawCount: Int = 0
    }

    static func artistSongs(id: Int, limit: Int = 50, offset: Int = 0) async throws -> ArtistSongsResponse {
        struct Response: Decodable {
            let songs: [MeloXSong]?
            let total: Int?
            let more: Bool?
        }
        let response: Response = try await client.eapi(
            "/api/v1/artist/songs",
            data: ["id": id, "limit": limit, "offset": offset,
                   "order": "hot", "total": true]
        )
        return ArtistSongsResponse(
            tracks: MeloXNeteaseAdapter.tracks(from: response.songs ?? []),
            total: response.total,
            more: response.more,
            rawCount: response.songs?.count ?? 0
        )
    }

    struct ArtistAlbumsResponse: Decodable {
        let hotAlbums: [AlbumSummary]
        let more: Bool?
    }

    static func artistAlbums(id: Int, limit: Int = 100, offset: Int = 0) async throws -> ArtistAlbumsResponse {
        let response: MeloXArtistAlbumsResponse = try await client.eapi(
            "/api/artist/albums/\(id)",
            data: ["limit": limit, "offset": offset, "total": true]
        )
        return ArtistAlbumsResponse(
            hotAlbums: response.hotAlbums.map(MeloXNeteaseAdapter.albumSummary(from:)),
            more: response.more
        )
    }

    /// 歌手官方完整简介（build128，用户下令最小例外）：
    /// /artist/introduction 返回分节全文（主要成就/演艺
    /// 经历等，2026-12-17 实测周杰伦 6 节共 12818 字，
    /// briefDesc 仅 665 字）。按官方分节顺序拼「节题 +
    /// 正文」；introduction 为空时回退 briefDesc；两路
    /// 传输都失败返回 nil，由上层诚实兜底，不编传记。
    static func artistIntroduction(id: Int) async -> String? {
        guard id > 0 else { return nil }
        struct Section: Decodable {
            let ti: String?
            let txt: String?
        }
        struct Response: Decodable {
            let briefDesc: String?
            let introduction: [Section]?
        }
        let response: Response?
        if let eapiResponse: Response = try? await client.eapi(
            "/api/artist/introduction", data: ["id": id]) {
            response = eapiResponse
        } else {
            response = try? await client.weapi(
                "/api/artist/introduction", data: ["id": id])
        }
        guard let response else { return nil }
        var blocks: [String] = []
        for section in response.introduction ?? [] {
            let body = (section.txt ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else { continue }
            let heading = (section.ti ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            blocks.append(heading.isEmpty ? body : "\(heading)\n\(body)")
        }
        if !blocks.isEmpty {
            return blocks.joined(separator: "\n\n")
        }
        let brief = (response.briefDesc ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return brief.isEmpty ? nil : brief
    }

    static func subscribeArtist(id: Int, subscribe: Bool) async throws {
        let path = subscribe ? "/api/artist/sub" : "/api/artist/unsub"
        let response: MeloXAPIStatusResponse = try await weapiOrAuthenticatedEapi(
            MeloXAPIStatusResponse.self,
            path,
            ["artistId": id, "artistIds": "[\(id)]"]
        )
        try validate(response.code, message: response.message)
    }

    static func topArtists(limit: Int = 100) async throws -> [ArtistSummary] {
        // 官方歌手榜走 weapi 并带 type（1=华语榜）：eapi
        // 无参调用回空列表（#125 真机日志 /api/toplist/artist
        // 反复 count=0，发现页热门歌手整区缺失）。weapi
        // 仍空时回退官方歌手分类列表（男/女两类合并去重），
        // 保证分区有真实数据。
        let response: MeloXArtistToplistResponse = try await client.weapi(
            "/api/toplist/artist",
            data: ["type": 1, "limit": 100, "offset": 0, "total": true]
        )
        var artists = response.list.artists.map(MeloXNeteaseAdapter.artistSummary(from:))
        if artists.isEmpty {
            var seen = Set<Int>()
            var merged: [ArtistSummary] = []
            for type in [1, 2] {
                let list: MeloXArtistListResponse = try await client.weapi(
                    "/api/v1/artist/list",
                    data: ["type": type, "area": -1, "limit": 50, "offset": 0, "total": true]
                )
                for artist in list.artists.map(MeloXNeteaseAdapter.artistSummary(from:))
                where seen.insert(artist.id).inserted {
                    merged.append(artist)
                }
            }
            artists = merged
        }
        return Array(artists.prefix(max(limit, 0)))
    }

    static func similarArtists(id: Int) async throws -> [ArtistSummary] {
        let response: MeloXSimilarArtistsResponse = try await weapiOrAuthenticatedEapi(
            MeloXSimilarArtistsResponse.self,
            "/api/discovery/simiArtist",
            ["artistid": id]
        )
        return response.artists.map(MeloXNeteaseAdapter.artistSummary(from:))
    }

    // MARK: - Search

    enum SearchType: Int {
        case songs = 1
        case albums = 10
        case artists = 100
        case playlists = 1000

        /// Stable name for search-request diagnostics.
        var logName: String {
            switch self {
            case .songs: return "songs"
            case .albums: return "albums"
            case .artists: return "artists"
            case .playlists: return "playlists"
            }
        }
    }

    struct SearchResult: Decodable {
        let songs: [Track]?
        let albums: [AlbumSummary]?
        let artists: [ArtistSummary]?
        let playlists: [PlaylistSummary]?
        let songCount: Int?
        let albumCount: Int?
        let artistCount: Int?
        let playlistCount: Int?
    }

    /// MeloX's search is a single eapi request: no weapi confirmation of
    /// an empty result and no transport switch on a business rejection.
    /// Echo's earlier eapi→weapi fallback doubled every search and, once
    /// the server started answering 405 (操作频繁), each fallback landed
    /// inside the rate-limit window and kept it alive. A 405 therefore
    /// surfaces immediately; the transport arms `NeteaseRateLimitGate`
    /// (exponential backoff with jitter), which holds later searches
    /// back instead of letting them pile onto the limited window.
    ///
    /// Identical concurrent searches (same keyword, type, limit and
    /// offset — e.g. the search page and a background `matchingSong`)
    /// share one send through `SearchCoalescer`.
    static func search(_ keywords: String, type: SearchType,
                       limit: Int = 30, offset: Int = 0) async throws -> SearchResult {
        let startedAt = ContinuousClock.now
        let gateWait = try await NeteaseRateLimitGate.shared.waitIfNeeded()
        let key = "\(keywords)|\(type.rawValue)|\(limit)|\(offset)"
        do {
            let (result, merged) = try await searchCoalescer.run(key: key) {
                try await performSearch(keywords, type: type, limit: limit, offset: offset)
            }
            SearchRequestLog.log(
                platform: "wy", keyword: keywords, type: type.logName,
                elapsedMS: SearchRequestLog.milliseconds(startedAt.duration(to: ContinuousClock.now)),
                outcome: "200", cacheState: merged ? "merged" : "miss",
                gateWaitMS: SearchRequestLog.milliseconds(gateWait), attempt: 0)
            return result
        } catch {
            SearchRequestLog.log(
                platform: "wy", keyword: keywords, type: type.logName,
                elapsedMS: SearchRequestLog.milliseconds(startedAt.duration(to: ContinuousClock.now)),
                outcome: SearchRequestLog.outcomeCode(for: error), cacheState: "miss",
                gateWaitMS: SearchRequestLog.milliseconds(gateWait), attempt: 0)
            throw error
        }
    }

    private static func performSearch(_ keywords: String, type: SearchType,
                                      limit: Int, offset: Int) async throws -> SearchResult {
        let data: [String: Any] = [
            "s": keywords, "type": type.rawValue, "limit": limit, "offset": offset,
        ]
        let response: MeloXSearchResponse = try await client.eapi(
            "/api/search/get",
            data: data
        )
        if let code = response.code {
            try validate(code, message: response.serverMessage)
        }
        return MeloXNeteaseAdapter.searchResult(from: response.result)
    }

    private static let searchCoalescer = SearchCoalescer()

    /// In-flight merge for identical searches: the first caller sends,
    /// later callers with the same key await the same task. The send
    /// runs in an unstructured task so one caller's cancellation (a
    /// search view switching tabs) cannot fail the others sharing it.
    private actor SearchCoalescer {
        private var inFlight: [String: Task<SearchResult, Error>] = [:]

        func run(key: String,
                 operation: @Sendable @escaping () async throws -> SearchResult)
            async throws -> (result: SearchResult, merged: Bool) {
            if let existing = inFlight[key] {
                return (try await existing.value, true)
            }
            let task = Task { try await operation() }
            inFlight[key] = task
            do {
                let result = try await task.value
                inFlight[key] = nil
                return (result, false)
            } catch {
                inFlight[key] = nil
                throw error
            }
        }
    }

    /// NetEase answers a rate-limited search with business code 405
    /// (操作频繁，请稍候再试); the HTTP layer can surface the same
    /// condition as a bare 405 status, and the LX aggregate layer
    /// rethrows it as `LXCatalogError.rateLimited`.
    static func isRateLimited(_ error: Error) -> Bool {
        switch error {
        case NeteaseAPIError.business(let code, _), NeteaseAPIError.http(let code):
            return code == 405
        case LXCatalogError.rateLimited:
            return true
        default:
            return false
        }
    }

    /// Finds the NetEase metadata record for a song returned by an LX source.
    /// The returned ID is safe to use for public lyrics and comments.
    static func matchingSong(for track: Track, limit: Int = 12,
                             requireDuration: Bool = true) async throws -> Track? {
        let query = [track.name, track.artistNames]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !query.isEmpty else { return nil }
        let result = try await search(query, type: .songs, limit: limit)
        let candidates = result.songs ?? []
        let match = requireDuration
            ? NeteaseTrackMatcher.bestCandidate(for: track, in: candidates)
            : NeteaseTrackMatcher.bestMetadataCandidate(for: track, in: candidates)
        if let match { return match }
        if !requireDuration,
           let titleMatch = NeteaseTrackMatcher.bestTitleCandidate(for: track, in: candidates) {
            return titleMatch
        }

        // LX providers can format artist names differently. Retry by title;
        // the matcher still checks the title and any available artist tokens.
        let title = track.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title != query else { return nil }
        let titleResult = try await search(title, type: .songs, limit: limit)
        let titleCandidates = titleResult.songs ?? []
        let titleMatch = requireDuration
            ? NeteaseTrackMatcher.bestCandidate(for: track, in: titleCandidates)
            : NeteaseTrackMatcher.bestMetadataCandidate(for: track, in: titleCandidates)
        if let titleMatch { return titleMatch }
        return requireDuration
            ? nil
            : NeteaseTrackMatcher.bestTitleCandidate(for: track, in: titleCandidates)
    }

    struct SearchSuggestResponse: Decodable {
        struct Body: Decodable {
            let songs: [Track]?
            let artists: [ArtistSummary]?
            let albums: [AlbumSummary]?
            let playlists: [PlaylistSummary]?
        }

        let result: Body?
    }

    static func searchSuggest(_ keywords: String) async throws -> SearchSuggestResponse.Body? {
        let response: SearchSuggestResponse = try await weapiOrAuthenticatedEapi(
            SearchSuggestResponse.self,
            "/api/search/suggest/web",
            ["s": keywords]
        )
        return response.result
    }

    private struct SearchDefaultResponse: Decodable {
        struct Body: Decodable {
            let showKeyword: String?
            let realkeyword: String?
        }

        let data: Body?
    }

    /// The launch warm-up and the search page both ask for the
    /// default keyword; without a cache the warm-up's request
    /// was pure waste (its result was discarded and the page
    /// asked again). Cache the answer briefly and merge
    /// concurrent callers into one request.
    private actor SearchDefaultKeywordCache {
        private var cached: (keyword: String?, at: Date)?
        private var inFlight: Task<String?, Error>?
        private let ttl: TimeInterval = 10 * 60

        func keyword() async throws -> String? {
            if let cached, Date().timeIntervalSince(cached.at) < ttl {
                return cached.keyword
            }
            if let inFlight { return try await inFlight.value }
            let task = Task<String?, Error> {
                let response: SearchDefaultResponse = try await MeloXNeteaseDirectClient.shared.eapi(
                    "/api/search/defaultkeyword/get"
                )
                return response.data?.showKeyword
            }
            inFlight = task
            do {
                let keyword = try await task.value
                cached = (keyword, Date())
                inFlight = nil
                return keyword
            } catch {
                inFlight = nil
                throw error
            }
        }
    }

    private static let searchDefaultKeywordCache = SearchDefaultKeywordCache()

    static func searchDefaultKeyword() async throws -> String? {
        try await searchDefaultKeywordCache.keyword()
    }

    // MARK: - Personalized extras

    /// The public hot-song chart is a live catalogue feed. MeloX's playlist
    /// completion fills the whole chart from its track id list.
    /// 热歌榜歌曲。`offset` 是榜单内的窗口起点（下拉刷新时轮换，
    /// 窗口回绕保证每批都是满批官方榜单数据，而不是本地洗牌）。
    static func hotSongs(limit: Int = 30, offset: Int = 0) async throws -> [Track] {
        do {
            let response = try await playlistDetail(id: 3_778_678)
            let tracks = response.playlist.tracks
            if !tracks.isEmpty {
                let count = tracks.count
                let take = min(max(limit, 1), count)
                let start = ((offset % count) + count) % count
                if start + take <= count {
                    return Array(tracks[start..<(start + take)])
                }
                return Array(tracks[start..<count] + tracks[0..<(take - (count - start))])
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Fall through to the live new-song feed when the hot chart is
            // temporarily rate-limited or unavailable in the current region.
        }
        return try await personalizedNewSongs(limit: limit)
    }

    static func personalizedNewSongs(limit: Int = 10) async throws -> [Track] {
        let response: MeloXHomePersonalizedNewSongsResponse = try await weapiOrAuthenticatedEapi(
            MeloXHomePersonalizedNewSongsResponse.self,
            "/api/personalized/newsong",
            ["type": "recommend", "limit": min(max(limit, 1), 100), "areaId": 0]
        )
        try validate(response.code, message: response.message)
        let songs = response.result.compactMap(\.song).filter { $0.id > 0 }
        return MeloXNeteaseAdapter.tracks(from: songs)
    }
}

/// One diagnostics line per search request — platform, keyword, type,
/// elapsed time, outcome code, cache/coalesce state, rate-limit gate
/// wait and attempt number — in the same `DiagnosticLogStore` shape
/// as `LXCatalogService.logSection`, so a 405 burst can be replayed
/// from the in-app log instead of guessed at.
enum SearchRequestLog {
    static func log(platform: String, keyword: String, type: String,
                    elapsedMS: Int, outcome: String, cacheState: String,
                    gateWaitMS: Int, attempt: Int) {
        let detail = "platform=\(platform) keyword=\(keyword) type=\(type) "
            + "elapsed=\(elapsedMS)ms code=\(outcome) cache=\(cacheState) "
            + "gateWait=\(gateWaitMS)ms attempt=\(attempt)"
        Task { @MainActor in
            DiagnosticLogStore.shared.append(
                level: outcome == "200" ? .info : .warning,
                category: "搜索",
                message: "搜索请求",
                detail: detail, runCategory: .network)
        }
    }

    static func milliseconds(_ duration: Duration) -> Int {
        let components = duration.components
        return Int(components.seconds) * 1_000
            + Int(components.attoseconds / 1_000_000_000_000_000)
    }

    static func outcomeCode(for error: Error) -> String {
        switch error {
        case NeteaseAPIError.business(let code, _):
            return String(code)
        case NeteaseAPIError.http(let code):
            return "http-\(code)"
        case NeteaseAPIError.emptyResponse(let status):
            return "empty-\(status)"
        case NeteaseAPIError.needLogin:
            return "301"
        case NeteaseAPIError.decoding:
            return "decoding"
        case LXCatalogError.rateLimited:
            return "405"
        case LXCatalogError.unavailable:
            return "unavailable"
        case LXCatalogError.invalidResponse:
            return "invalid"
        case LXCatalogError.unsupported:
            return "unsupported"
        case is CancellationError:
            return "cancelled"
        default:
            return String(describing: type(of: error))
        }
    }
}

extension AudioQuality {
    /// Official NetEase tiers to try, highest first, starting from this
    /// tier. Mirrors MeloX's `MusicQuality.playbackFallbacks`: a tier the
    /// account or song cannot serve falls through to the next lower one
    /// instead of failing playback.
    var neteaseFallbacks: [AudioQuality] {
        if self == .dolby {
            return [.dolby, .lossless, .exhigh, .standard]
        }
        guard let melo = NeteaseAPI.meloQuality(for: self) else { return [.standard] }
        return melo.playbackFallbacks.compactMap { AudioQuality(neteaseLevel: $0.apiLevel) }
    }
}

import Foundation

/// Typed NetEase Cloud Music API surface, mapped to real weapi/eapi endpoints.
enum NeteaseAPI {
    private static var client: NeteaseClient { .shared }

    private static func weapi<T: Decodable>(
        _ type: T.Type, _ path: String, _ payload: [String: Any] = [:]
    ) async throws -> T {
        let data = try await client.weapi(path, payload)
        return try client.decoded(T.self, from: data)
    }

    private static func weapiData(_ path: String, _ payload: [String: Any] = [:]) async throws -> Data {
        try await client.weapi(path, payload)
    }

    /// `/v1/user/detail/{uid}` over weapi; when the web transport answers
    /// with an empty body, the versioned authenticated eapi route returns
    /// the same profile with level / listen counts on the root.
    private static func userDetailData(uid: Int) async -> Data? {
        if let data = try? await client.weapi("/v1/user/detail/\(uid)"),
           hasFollowCounts(data) {
            return data
        }
        if let data = try? await client.eapi("/w/v1/user/detail/\(uid)",
                                             ["all": "true", "userId": uid],
                                             authenticated: true) {
            return data
        }
        return try? await client.weapi("/v1/user/detail/\(uid)")
    }

    private static func hasFollowCounts(_ data: Data) -> Bool {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return false
        }
        let profile = (root["profile"] as? [String: Any]) ?? root
        let follows = intValue(profile["follows"]) ?? intValue(profile["followCount"]) ?? intValue(root["follows"]) ?? 0
        let fans = intValue(profile["followeds"]) ?? intValue(profile["fans"]) ?? intValue(root["followeds"]) ?? 0
        return follows > 0 || fans > 0
    }

    private static func eapi<T: Decodable>(
        _ type: T.Type, _ path: String, _ payload: [String: Any] = [:],
        authenticated: Bool = false
    ) async throws -> T {
        let data = try await client.eapi(path, payload, authenticated: authenticated)
        return try client.decoded(T.self, from: data)
    }

    /// Routes whose reference implementation uses weapi, but which answer
    /// CFNetwork with an HTTP 200 empty body: keep the original route and
    /// parameters, switching only to the authenticated eapi transport.
    private static func weapiOrEapi<T: Decodable>(
        _ type: T.Type, _ path: String, _ payload: [String: Any] = [:]
    ) async throws -> T {
        do {
            return try await weapi(type, path, payload)
        } catch is CancellationError {
            throw CancellationError()
        } catch NeteaseAPIError.emptyResponse {
            return try await eapi(type, path, payload, authenticated: true)
        }
    }

    /// The reverse pairing, for routes that are stable over eapi but whose
    /// reference implementation uses weapi.
    private static func eapiOrWeapi<T: Decodable>(
        _ type: T.Type, _ path: String, _ payload: [String: Any] = [:]
    ) async throws -> T {
        do {
            return try await eapi(type, path, payload)
        } catch is CancellationError {
            throw CancellationError()
        } catch NeteaseAPIError.emptyResponse {
            return try await weapi(type, path, payload)
        }
    }

    struct CodeOnly: Decodable {
        let code: Int
    }

    enum SocialKind: String, Hashable {
        case follows, fans
        var title: String { self == .follows ? "关注" : "粉丝" }
    }

    struct SocialPage {
        let users: [UserProfile]
        let hasMore: Bool
    }

    static func userSocial(uid: Int, kind: SocialKind, offset: Int, limit: Int = 30) async throws -> SocialPage {
        let path = kind == .follows ? "/user/getfollows/\(uid)" : "/user/getfolloweds/\(uid)"
        var payload: [String: Any] = ["userId": uid, "offset": offset, "limit": limit, "order": true]
        if kind == .fans {
            payload["time"] = "0"
            payload["getcounts"] = "true"
        }
        let data: Data
        do {
            data = try await weapiData(path, payload)
        } catch NeteaseAPIError.emptyResponse {
            data = try await client.eapi(path, payload, authenticated: true)
        }
        _ = try client.decoded(CodeOnly.self, from: data)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = root[kind == .follows ? "follow" : "followeds"] as? [[String: Any]] else {
            throw NeteaseAPIError.business(code: -1, message: "未获取到社交列表")
        }
        let users = try JSONDecoder().decode([UserProfile].self, from: JSONSerialization.data(withJSONObject: rows))
        let more = (root["more"] as? Bool) ?? (root["hasMore"] as? Bool) ?? (users.count == limit)
        return SocialPage(users: users, hasMore: more && !users.isEmpty)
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

    static func userDetail(uid: Int) async throws -> UserDetail {
        guard let data = await userDetailData(uid: uid) else {
            throw NeteaseAPIError.business(code: -1, message: "未获取到个人资料")
        }
        _ = try client.decoded(CodeOnly.self, from: data)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let fields = root["profile"] as? [String: Any] else {
            throw NeteaseAPIError.business(code: -1, message: "未获取到个人资料")
        }
        let profile = try JSONDecoder().decode(UserProfile.self, from: JSONSerialization.data(withJSONObject: fields))
        guard profile.userId == uid else {
            throw NeteaseAPIError.business(code: -1, message: "个人资料与用户不匹配")
        }
        return UserDetail(
            profile: profile,
            level: intValue(root["level"]) ?? intValue(fields["level"]),
            follows: intValue(fields["follows"]) ?? intValue(fields["followCount"]) ?? intValue(root["follows"]),
            fans: intValue(fields["followeds"]) ?? intValue(fields["fans"]) ?? intValue(root["followeds"]),
            listenSongs: intValue(root["listenSongs"]) ?? intValue(fields["listenSongs"]),
            playlistCount: intValue(fields["playlistCount"]),
            eventCount: intValue(fields["eventCount"])
        )
    }

    // MARK: - Auth

    struct QRKeyResponse: Decodable {
        let code: Int
        let unikey: String
    }

    static func qrKey() async throws -> String {
        try await weapi(QRKeyResponse.self, "/login/qrcode/unikey", ["type": 1]).unikey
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
        let data = try await client.weapi("/login/qrcode/client/login", ["key": unikey, "type": 1])
        return try JSONDecoder().decode(QRCheckResponse.self, from: data)
    }

    /// Sends an SMS verification code for phone-number login
    /// (upstream: `/api/sms/captcha/sent`).
    static func sendSMSCode(phone: String, countryCode: String = "86") async throws {
        let data = try await client.weapi("/sms/captcha/sent",
                                          ["ctcode": countryCode, "cellphone": phone,
                                           "secrete": "music_middleuser_pclogin"])
        _ = try client.decoded(CodeOnly.self, from: data)
    }

    /// Phone-number login with an SMS code (upstream: `/api/w/login/cellphone`).
    /// Auth cookies arrive via Set-Cookie.
    static func loginCellphone(phone: String, captcha: String, countryCode: String = "86") async throws {
        let data = try await client.weapi("/w/login/cellphone",
                                          ["type": "1", "https": "true",
                                           "phone": phone, "countrycode": countryCode,
                                           "captcha": captcha, "remember": "true",
                                           "secureCaptcha": ""])
        _ = try client.decoded(CodeOnly.self, from: data)
        guard client.isLoggedIn else {
            throw NeteaseAPIError.business(code: -1, message: String(localized: "登录失败，请重试"))
        }
    }

    static func logout() async {
        _ = try? await client.weapi("/logout")
        client.clearAuthCookies()
    }

    static func refreshLogin() async {
        _ = try? await client.weapi("/login/token/refresh")
    }

    struct AccountResponse: Decodable {
        let code: Int
        let profile: UserProfile?
    }

    static func userAccount() async throws -> UserProfile? {
        let profile: UserProfile?
        do {
            profile = try await eapi(AccountResponse.self, "/w/nuser/account/get",
                                     authenticated: true).profile
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Some accounts return an empty profile on the versioned route;
            // the original account route still answers for them.
            profile = try await eapi(AccountResponse.self, "/nuser/account/get",
                                     authenticated: true).profile
        }
        guard let profile else {
            return nil
        }
        // The account endpoint often omits level, follows and listen counts.
        // `/user/detail` carries them; keep the account profile if it fails.
        let detail = await userDetailData(uid: profile.userId)
        return mergeUserDetail(detail, into: profile)
    }

    /// `/user/detail` puts level and listenSongs on the root, and the follow
    /// counts sometimes arrive as strings. A strict decode used to drop both.
    private static func mergeUserDetail(_ data: Data?, into account: UserProfile) -> UserProfile {
        guard let data,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return account
        }
        let profile = (root["profile"] as? [String: Any]) ?? root
        return account.mergingDetail(
            level: intValue(root["level"]) ?? intValue(profile["level"]) ?? 0,
            listenSongs: intValue(root["listenSongs"]) ?? intValue(profile["listenSongs"]) ?? 0,
            follows: intValue(profile["follows"]) ?? intValue(profile["followCount"]) ?? intValue(root["follows"]) ?? 0,
            followeds: intValue(profile["followeds"]) ?? intValue(profile["fans"]) ?? intValue(root["followeds"]) ?? 0
        )
    }

    private static func intValue(_ value: Any?) -> Int? {
        switch value {
        case let number as Int: return number
        case let number as Double: return Int(number)
        case let number as NSNumber: return number.intValue
        case let text as String: return Int(text)
        default: return nil
        }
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
        guard let response = try? await weapi(VIPInfoResponse.self, "/music-vip-membership/client/vip/info"),
              let body = response.data else { return nil }
        let now = Int(Date().timeIntervalSince1970 * 1000)
        func active(_ part: VIPInfoResponse.Part?) -> Bool { (part?.expireTime ?? 0) > now }
        if active(body.redplus) { return VIPInfo(isActive: true, label: "黑胶 SVIP") }
        if active(body.associator) { return VIPInfo(isActive: true, label: "黑胶 VIP") }
        if active(body.musicPackage) { return VIPInfo(isActive: true, label: "音乐包") }
        return VIPInfo(isActive: false, label: nil)
    }

    // MARK: - User library

    struct UserPlaylistsResponse: Decodable {
        let playlist: [PlaylistSummary]
        let more: Bool?
    }

    static func userPlaylists(uid: Int, limit: Int = 2000, offset: Int = 0) async throws -> [PlaylistSummary] {
        try await eapi(UserPlaylistsResponse.self, "/user/playlist",
                       ["uid": uid, "limit": limit, "offset": offset, "includeVideo": true],
                       authenticated: true).playlist
    }

    struct LikelistResponse: Decodable {
        let ids: [Int]
    }

    static func likedTrackIDs(uid: Int) async throws -> [Int] {
        try await eapi(LikelistResponse.self, "/song/like/get", ["uid": uid],
                       authenticated: true).ids
    }

    static func likeTrack(id: Int, like: Bool) async throws {
        let resp = try await eapi(CodeOnly.self, "/radio/like",
                                  ["alg": "itembased", "trackId": id, "like": like, "time": "3"],
                                  authenticated: true)
        guard resp.code == 200 else {
            throw NeteaseAPIError.business(code: resp.code, message: String(localized: "操作失败，专辑下架或版权锁定"))
        }
    }

    struct SublistResponse<Item: Decodable>: Decodable {
        let data: [Item]
        let count: Int?
        let hasMore: Bool?
    }

    static func likedAlbums(limit: Int = 500, offset: Int = 0) async throws -> [AlbumSummary] {
        try await weapiOrEapi(SublistResponse<AlbumSummary>.self, "/album/sublist",
                        ["limit": limit, "offset": offset, "total": true]).data
    }

    static func likedArtists(limit: Int = 500, offset: Int = 0) async throws -> [ArtistSummary] {
        try await weapiOrEapi(SublistResponse<ArtistSummary>.self, "/artist/sublist",
                        ["limit": limit, "offset": offset, "total": true]).data
    }

    struct PlayRecordResponse: Decodable {
        let weekData: [PlayRecordItem]?
        let allData: [PlayRecordItem]?
    }

    static func playRecords(uid: Int, week: Bool) async throws -> [PlayRecordItem] {
        let resp = try await weapiOrEapi(PlayRecordResponse.self, "/v1/play/record",
                                   ["uid": uid, "type": week ? 1 : 0])
        return (week ? resp.weekData : resp.allData) ?? []
    }

    struct CloudResponse: Decodable {
        let data: [CloudSongItem]?
        let hasMore: Bool?
        /// Bytes; served as a number or a numeric string depending on account age.
        let size: Int64?
        let maxSize: Int64?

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
        try await weapiOrEapi(CloudResponse.self, "/v1/cloud/get", ["limit": limit, "offset": offset])
    }

    static func cloudDelete(id: Int) async throws {
        _ = try await weapiOrEapi(CodeOnly.self, "/cloud/del", ["songIds": [id]])
    }

    /// `startplay` weblog — writes the song into the 最近播放 (recent-plays)
    /// list. NetEase needs this *and* the `play` weblog; sending only `play`
    /// (as before) bumped the listening ranking but never wrote 最近播放 (#33).
    @discardableResult
    static func scrobbleStart(trackID: Int, sourceID: Int) async -> Bool {
        await sendWeblog([[
            "action": "startplay",
            "json": [
                "id": String(trackID), "type": "song",
                "mainsite": "1", "mainsiteWeb": "1",
                // 这里必须是网易云自己的歌曲 id：以前填三方音源 id 会被
                // 服务端当成别的平台的播放，最近播放写不进去。
                "content": "id=\(trackID)",
            ],
        ]])
    }

    /// Sends a `play` weblog with elapsed listening time. Acceptance does not
    /// confirm that NetEase credited the account's listening statistics.
    @discardableResult
    static func scrobbleFinish(trackID: Int, sourceID: Int, seconds: Int) async -> Bool {
        guard seconds > 0 else { return false }
        return await sendWeblog([[
            "action": "play",
            "json": [
                "download": 0, "end": "playend", "id": String(trackID),
                "sourceId": String(sourceID), "time": String(seconds),
                "type": "song", "wifi": 0, "source": "list",
                "mainsite": "1", "mainsiteWeb": "1",
                "content": "id=\(sourceID)",
            ],
        ]])
    }

    /// Routed via eapi with the desktop-client cookie (`os=osx`) to match the
    /// reference scrobble implementation.
    private static func sendWeblog(_ log: [[String: Any]]) async -> Bool {
        guard let data = try? JSONSerialization.data(withJSONObject: log),
              let logs = String(data: data, encoding: .utf8) else { return false }

        do {
            let response = try await client.eapi("/feedback/weblog", ["logs": logs],
                                                 authenticated: true,
                                                 domain: "https://clientlog.music.163.com",
                                                 cookieOS: "osx")
            // The transport only validates HTTP status. The weblog endpoint
            // can still return a business error in a 2xx response, so do not
            // report a local sync until its JSON code explicitly succeeds.
            let result = try client.decoded(CodeOnly.self, from: response)
            await MainActor.run {
                DiagnosticLogStore.shared.append(
                    level: result.code == 200 ? .info : .warning,
                    category: "网易云时长",
                    message: result.code == 200 ? "播放上报已接收" : "播放上报被网易云拒绝",
                    detail: "code=\(result.code)\n\(logs)"
                )
            }
            return result.code == 200
        } catch {
            await MainActor.run {
                DiagnosticLogStore.shared.append(
                    level: .warning, category: "网易云时长",
                    message: "听歌时长上报失败",
                    detail: "\(error.localizedDescription)\n\(logs)"
                )
            }
            return false
        }
    }

    // MARK: - Playlists

    struct PersonalizedResponse: Decodable {
        let result: [PlaylistSummary]
    }

    static func personalizedPlaylists(limit: Int = 30) async throws -> [PlaylistSummary] {
        try await eapi(PersonalizedResponse.self, "/personalized/playlist",
                        ["limit": limit, "total": true, "n": 1000]).result
    }

    struct RecommendResourceResponse: Decodable {
        let recommend: [PlaylistSummary]
    }

    /// Logged-in daily recommended playlists.
    static func recommendResource() async throws -> [PlaylistSummary] {
        try await weapiOrEapi(RecommendResourceResponse.self, "/v1/discovery/recommend/resource").recommend
    }

    struct RecommendSongsResponse: Decodable {
        struct Body: Decodable {
            let dailySongs: [Track]?
        }

        // New accounts with no listening history get `"data": null`.
        let data: Body?
    }

    static func dailyRecommendSongs(afresh: Bool = false) async throws -> [Track] {
        let payload: [String: Any] = afresh ? ["afresh": true] : [:]
        let resp = try await eapiOrWeapi(RecommendSongsResponse.self,
                                         "/v3/discovery/recommend/songs", payload)
        return resp.data?.dailySongs ?? []
    }

    struct PlaylistDetailResponse: Decodable {
        var playlist: PlaylistDetail
        let privileges: [TrackPrivilege]?

        init(playlist: PlaylistDetail, privileges: [TrackPrivilege]?) {
            self.playlist = playlist
            self.privileges = privileges
        }
    }

    static func playlistDetail(id: Int) async throws -> PlaylistDetailResponse {
        // The detail route embeds at most ~100 tracks; the full ordered id
        // list arrives in `trackIds`. Fill the track list from song details
        // (chunked, order-preserving) so callers always see real songs, not
        // just ids. Very large playlists keep the embedded prefix and let
        // the caller page the remainder in progressively.
        var response = try await eapi(PlaylistDetailResponse.self, "/v6/playlist/detail",
                                      ["id": id, "n": 100, "s": 8])
        let trackIDs = response.playlist.trackIds.map(\.id)
        guard trackIDs.count > response.playlist.tracks.count,
              trackIDs.count <= 600 else {
            return response
        }
        let filled = try await songDetails(ids: trackIDs)
        if !filled.songs.isEmpty {
            response.playlist.tracks = filled.songs
        }
        if let privileges = filled.privileges, !privileges.isEmpty {
            var merged = response.privileges ?? []
            let known = Set(merged.map(\.id))
            merged.append(contentsOf: privileges.filter { !known.contains($0.id) })
            response = PlaylistDetailResponse(playlist: response.playlist, privileges: merged)
        }
        return response
    }

    /// A few songs from a chart, enough for rotating cover art. Avoids the full
    /// playlist payload used by playback.
    static func playlistPreview(id: Int, limit: Int = 8) async throws -> [Track] {
        let detail = try await eapi(PlaylistDetailResponse.self, "/v6/playlist/detail",
                                    ["id": id, "n": min(max(limit, 0), 100), "s": 8])
        var tracks = Array(detail.playlist.tracks.prefix(limit))
        if tracks.count < limit {
            let have = Set(tracks.map(\.id))
            let missing = detail.playlist.trackIds.map(\.id).filter { !have.contains($0) }
            if !missing.isEmpty {
                let extra = (try? await songDetails(ids: Array(missing.prefix(limit - tracks.count))))?.songs ?? []
                tracks.append(contentsOf: extra)
            }
        }
        return Array(tracks.prefix(limit))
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
        try await eapi(PlaylistBrief.self, "/v6/playlist/detail", ["id": id, "n": 1, "s": 8]).playlist
    }

    struct SongDetailResponse: Decodable {
        let songs: [Track]
        let privileges: [TrackPrivilege]?
    }

    static func songDetails(ids: [Int]) async throws -> SongDetailResponse {
        guard !ids.isEmpty else { return SongDetailResponse(songs: [], privileges: []) }
        var songsByID: [Int: Track] = [:]
        var privilegesByID: [Int: TrackPrivilege] = [:]
        // The detail route is reliable in batches of 100; larger single
        // requests are what made big playlists come back empty.
        for start in stride(from: 0, to: ids.count, by: 100) {
            try Task.checkCancellation()
            let chunk = Array(ids[start..<min(start + 100, ids.count)])
            let chunkResponse = try await songDetailsChunk(ids: chunk)
            for song in chunkResponse.songs { songsByID[song.id] = song }
            for privilege in chunkResponse.privileges ?? [] {
                privilegesByID[privilege.id] = privilege
            }
        }
        return SongDetailResponse(
            songs: ids.compactMap { songsByID[$0] },
            privileges: ids.compactMap { privilegesByID[$0] }
        )
    }

    private static func songDetailsChunk(ids: [Int]) async throws -> SongDetailResponse {
        let objects = ids.map { ["id": $0] }
        let data = try JSONSerialization.data(withJSONObject: objects)
        guard let c = String(data: data, encoding: .utf8) else {
            throw NeteaseAPIError.decoding("song detail request encoding")
        }
        return try await weapiOrEapi(SongDetailResponse.self, "/v3/song/detail", ["c": c])
    }

    struct TopPlaylistResponse: Decodable {
        let playlists: [PlaylistSummary]
        let total: Int?
        let more: Bool?
    }

    static func topPlaylists(category: String, order: String = "hot",
                             limit: Int = 50, offset: Int = 0) async throws -> TopPlaylistResponse {
        try await eapi(TopPlaylistResponse.self, "/playlist/list",
                        ["cat": category, "order": order, "limit": limit, "offset": offset, "total": true])
    }

    struct HighQualityResponse: Decodable {
        let playlists: [PlaylistSummary]
        let lasttime: Int?
        let more: Bool?
    }

    static func highQualityPlaylists(category: String = "全部", limit: Int = 50,
                                     before: Int = 0) async throws -> HighQualityResponse {
        try await eapi(HighQualityResponse.self, "/playlist/highquality/list",
                        ["cat": category, "limit": limit, "lasttime": before, "total": true])
    }

    struct ToplistResponse: Decodable {
        let list: [ToplistItem]
    }

    static func toplists() async throws -> [ToplistItem] {
        try await eapi(ToplistResponse.self, "/toplist").list
    }

    struct PlaylistCreateResponse: Decodable {
        struct Created: Decodable {
            let id: Int
        }

        let code: Int
        let id: Int?
        let playlist: Created?
    }

    @discardableResult
    static func createPlaylist(name: String, isPrivate: Bool) async throws -> Int? {
        let response = try await weapi(PlaylistCreateResponse.self, "/playlist/create",
                                       ["name": name, "privacy": isPrivate ? "10" : "0", "type": "NORMAL"])
        return response.playlist?.id ?? response.id
    }

    static func deletePlaylist(id: Int) async throws {
        _ = try await weapi(CodeOnly.self, "/playlist/remove", ["ids": "[\(id)]"])
    }

    static func subscribePlaylist(id: Int, subscribe: Bool) async throws {
        _ = try await weapi(CodeOnly.self, "/playlist/\(subscribe ? "subscribe" : "unsubscribe")", ["id": id])
    }

    struct ManipulateResponse: Decodable {
        let code: Int?
    }

    static func playlistTracks(op: String, playlistID: Int, trackIDs: [Int]) async throws {
        func idsJSON(_ ids: [Int]) -> String {
            "[" + ids.map { "\"\($0)\"" }.joined(separator: ",") + "]"
        }
        func manipulate(_ ids: [Int]) async throws -> [String: Any]? {
            let data = try await client.eapi("/v1/playlist/manipulate/tracks",
                                             ["op": op, "pid": playlistID,
                                              "trackIds": idsJSON(ids), "imme": "true"],
                                             authenticated: true)
            return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        }
        guard let obj = try await manipulate(trackIDs) else {
            throw NeteaseAPIError.business(code: -1, message: nil)
        }
        if let code = obj["code"] as? Int, code != 200 {
            // 512: already-in-playlist quirk — retry with doubled ids like the reference impl
            if code == 512, op == "add" {
                _ = try await manipulate(trackIDs + trackIDs)
                return
            }
            throw NeteaseAPIError.business(code: code, message: obj["message"] as? String)
        }
    }

    struct IntelligenceResponse: Decodable {
        struct Item: Decodable {
            let songInfo: Track?
            let id: Int?
        }

        let data: [Item]?
    }

    /// 心动模式 — generates a heartbeat-mode queue from a seed song in a playlist.
    static func intelligenceList(songID: Int, playlistID: Int) async throws -> [Track] {
        let resp = try await eapi(IntelligenceResponse.self, "/playmode/intelligence/list",
                                  ["songId": songID, "type": "fromPlayOne",
                                   "playlistId": playlistID, "startMusicId": songID, "count": 1],
                                  authenticated: true)
        let items = resp.data ?? []
        let ids = items.compactMap { $0.id ?? $0.songInfo?.id }.filter { $0 > 0 }
        if !ids.isEmpty, let details = try? await songDetails(ids: ids), !details.songs.isEmpty {
            return details.songs
        }
        return items.compactMap(\.songInfo)
    }

    // MARK: - Tracks

    /// The desktop target still has its historical native player. iOS is
    /// allowed to use the same endpoint only when the user explicitly signs
    /// in and selects automatic or official account playback.
    struct SongURLResponse: Decodable {
        let data: [SongURLData]
    }

    static func songURL(ids: [Int], level: String) async throws -> [SongURLData] {
        let idString = "[" + ids.map(String.init).joined(separator: ",") + "]"
        var payload: [String: Any] = ["ids": idString, "level": level, "encodeType": "flac"]
        if level == "sky" { payload["immerseType"] = "c51" }
        let first = try await eapi(SongURLResponse.self, "/song/enhance/player/url/v1", payload).data
        // Dolby Atmos is not always served as FLAC: when the plain request does not come back as the dolby
        // level, ask again for the MP4 container it is delivered in.
        if level == "dolby", first.first?.level?.lowercased() != "dolby" || first.first?.url == nil {
            payload["encodeType"] = "mp4"
            if let retry = try? await eapi(SongURLResponse.self, "/song/enhance/player/url/v1", payload).data,
               retry.first?.level?.lowercased() == "dolby", retry.first?.url != nil {
                return retry
            }
        }
        return first
    }

    /// Official account playback source, following the reference player's
    /// candidate chain: try the requested tier first, then fall back through
    /// lower tiers, skipping tiers the song's own resource table says it
    /// does not have. A tier only counts when it returns a complete
    /// (non-trial) URL. When signed out and every tier fails, the official
    /// outer link is the last resort for freely playable songs.
    static func officialPlaybackURL(
        for track: Track, quality: AudioQuality
    ) async throws -> SongURLData? {
        let candidates = quality.neteaseFallbacks.filter {
            track.audioAvailability.supports(neteaseLevel: $0.neteaseLevel) != false
        }
        var lastError: Error?
        for candidate in candidates {
            do {
                let data = try await songURL(ids: [track.id], level: candidate.neteaseLevel)
                    .first(where: { $0.id == track.id })
                if let data, data.freeTrialInfo == nil,
                   let raw = data.url, !raw.isEmpty {
                    return data
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
            }
        }
        if !client.isLoggedIn {
            // Freely playable songs still resolve through the official
            // outer link without an account session.
            return SongURLData(
                id: track.id,
                url: "https://music.163.com/song/media/outer/url?id=\(track.id)",
                br: 0, size: 0, type: "mp3", level: "standard",
                fee: track.fee, freeTrialInfo: nil, time: track.durationMS
            )
        }
        if let lastError { throw lastError }
        return nil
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

    /// Probes the authenticated account endpoint and returns only quality
    /// tiers for which this song actually has a non-preview URL. The player
    /// uses this instead of advertising every quality label in the UI.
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
                    DiagnosticLogStore.shared.append(level: .info, category: "网易云音质", message: "探测 \(probe.neteaseLevel)", detail: line)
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

    static func lyric(id: Int) async throws -> LyricResponse {
        // `/song/lyric/v1` also returns verbatim (word-by-word) `yrc`.
        do {
            let verbatim = try await eapi(LyricResponse.self, "/song/lyric/v1",
                ["id": id, "cp": false, "tv": 0, "lv": 0, "rv": 0, "kv": 0,
                 "yv": 0, "ytv": 0, "yrv": 0])
            if (verbatim.yrc?.lyric?.isEmpty == false) || (verbatim.lrc?.lyric?.isEmpty == false) {
                return verbatim
            }
            throw NeteaseAPIError.business(code: -1, message: nil)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Keep line-synced lyrics available when the newer YRC route is
            // temporarily unavailable for a region or catalog item.
            return try await eapi(LyricResponse.self, "/song/lyric",
                                  ["id": id, "tv": -1, "lv": -1, "rv": -1, "kv": -1, "_nmclfl": 1])
        }
    }

    struct CommentUser: Decodable {
        let nickname: String?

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

    static func comments(for songID: Int, limit: Int = 50, offset: Int = 0,
                         order: CommentOrder = .hot) async throws -> CommentResponse {
        let threadID = "R_SO_4_\(songID)"
        let payload: [String: Any] = ["rid": songID, "threadId": threadID,
                                      "limit": limit, "offset": offset,
                                      "beforeTime": 0, "orderType": order.rawValue]
        return try await weapiOrEapi(CommentResponse.self,
                                     "/v1/resource/comments/\(threadID)", payload)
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
            ("/resource/comments/add", ["threadId": threadID, "content": trimmed], true),
            ("/resource/comments/add", ["threadId": threadID, "content": trimmed], false),
            ("/comment/add", ["type": 0, "id": songID, "threadId": threadID, "content": trimmed,
                              "commentId": 0, "at": "", "atUserIds": ""], false),
            ("/v1/resource/comments/add", ["threadId": threadID, "content": trimmed], false)
        ]
        var lastError: Error?
        var deviceRejections = 0
        for (path, payload, viaEAPI) in routes {
            do {
                let response = viaEAPI
                    ? try await eapi(CodeOnly.self, path, payload)
                    : try await weapi(CodeOnly.self, path, payload)
                if response.code == 200 { return }
                let message = "code=\(response.code)"
                Task { @MainActor in
                    DiagnosticLogStore.shared.append(level: .warning, category: "网易云评论", message: "发表失败 \(path)", detail: message)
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
                    DiagnosticLogStore.shared.append(level: .warning, category: "网易云评论", message: "发表失败 \(path)", detail: detail)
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

    struct FMResponse: Decodable {
        let data: [Track]?
    }

    static func personalFM() async throws -> [Track] {
        try await eapi(FMResponse.self, "/v1/radio/get",
                       ["mode": "EXPLORE", "limit": 30], authenticated: true).data ?? []
    }

    static func fmTrash(id: Int) async throws {
        _ = try await weapiOrEapi(CodeOnly.self, "/radio/trash/add?alg=RT&songId=\(id)&time=25",
                            ["songId": id])
    }

    struct SimiSongResponse: Decodable {
        let songs: [Track]
    }

    static func similarSongs(id: Int, limit: Int = 30) async throws -> [Track] {
        try await weapiOrEapi(SimiSongResponse.self, "/v1/discovery/simiSong",
                        ["songid": id, "limit": limit, "offset": 0]).songs
    }

    // MARK: - Albums

    static func album(id: Int) async throws -> AlbumDetailResponse {
        try await eapi(AlbumDetailResponse.self, "/v1/album/\(id)")
    }

    struct NewAlbumsResponse: Decodable {
        let albums: [AlbumSummary]
    }

    static func newAlbums(area: String = "ALL", limit: Int = 30, offset: Int = 0) async throws -> [AlbumSummary] {
        try await eapi(NewAlbumsResponse.self, "/album/new",
                        ["area": area, "limit": limit, "offset": offset, "total": true]).albums
    }

    struct AlbumDynamicResponse: Decodable {
        let isSub: Bool?
        let subCount: Int?
    }

    static func albumDynamic(id: Int) async throws -> AlbumDynamicResponse {
        try await weapiOrEapi(AlbumDynamicResponse.self, "/album/detail/dynamic", ["id": id])
    }

    static func subscribeAlbum(id: Int, subscribe: Bool) async throws {
        _ = try await weapiOrEapi(CodeOnly.self, "/album/\(subscribe ? "sub" : "unsub")", ["id": id])
    }

    // MARK: - Artists

    struct ArtistResponse: Decodable {
        let artist: ArtistSummary
        let hotSongs: [Track]
    }

    static func artist(id: Int) async throws -> ArtistResponse {
        try await eapi(ArtistResponse.self, "/v1/artist/\(id)")
    }

    struct ArtistAlbumsResponse: Decodable {
        let hotAlbums: [AlbumSummary]
        let more: Bool?
    }

    static func artistAlbums(id: Int, limit: Int = 100, offset: Int = 0) async throws -> ArtistAlbumsResponse {
        try await eapi(ArtistAlbumsResponse.self, "/artist/albums/\(id)",
                        ["limit": limit, "offset": offset, "total": true])
    }

    static func subscribeArtist(id: Int, subscribe: Bool) async throws {
        // The reference route sends both the single id and the id list.
        _ = try await weapiOrEapi(CodeOnly.self, "/artist/\(subscribe ? "sub" : "unsub")",
                                  ["artistId": id, "artistIds": "[\(id)]"])
    }

    struct ToplistArtistResponse: Decodable {
        struct Body: Decodable {
            let artists: [ArtistSummary]
        }

        let list: Body
    }

    static func topArtists(limit: Int = 100) async throws -> [ArtistSummary] {
        let artists = try await eapi(ToplistArtistResponse.self, "/toplist/artist").list.artists
        return Array(artists.prefix(max(limit, 0)))
    }

    struct SimiArtistResponse: Decodable {
        let artists: [ArtistSummary]
    }

    static func similarArtists(id: Int) async throws -> [ArtistSummary] {
        try await weapiOrEapi(SimiArtistResponse.self, "/discovery/simiArtist", ["artistid": id]).artists
    }

    // MARK: - Search

    enum SearchType: Int {
        case songs = 1
        case albums = 10
        case artists = 100
        case playlists = 1000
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

    struct SearchResponse: Decodable {
        let result: SearchResult?
    }

    static func search(_ keywords: String, type: SearchType,
                       limit: Int = 30, offset: Int = 0) async throws -> SearchResult {
        let params: [String: Any] = ["s": keywords, "type": type.rawValue,
                                     "limit": limit, "offset": offset]
        let response: SearchResponse
        do {
            response = try await eapi(SearchResponse.self, "/search/get", params)
        } catch NeteaseAPIError.emptyResponse {
            // One retry for the occasional empty eapi body before giving up.
            try? await Task.sleep(nanoseconds: 300_000_000)
            response = try await eapi(SearchResponse.self, "/search/get", params)
        }
        return response.result ?? SearchResult(songs: nil, albums: nil, artists: nil, playlists: nil,
                                               songCount: nil, albumCount: nil, artistCount: nil, playlistCount: nil)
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
        try await weapiOrEapi(SearchSuggestResponse.self, "/search/suggest/web", ["s": keywords]).result
    }

    struct SearchDefaultResponse: Decodable {
        struct Body: Decodable {
            let showKeyword: String?
            let realkeyword: String?
        }

        let data: Body?
    }

    static func searchDefaultKeyword() async throws -> String? {
        try await eapi(SearchDefaultResponse.self, "/search/defaultkeyword/get").data?.showKeyword
    }

    // MARK: - Personalized extras

    /// The public hot-song chart is a live catalogue feed. The detail
    /// endpoint often returns only a ten-song preview, so fill the remainder
    /// from its track id list before handing the result to the UI.
    static func hotSongs(limit: Int = 30) async throws -> [Track] {
        do {
            let response = try await playlistDetail(id: 3_778_678)
            var tracks = response.playlist.tracks
            if tracks.count < limit {
                let remainingIDs = response.playlist.trackIds.map(\.id).dropFirst(tracks.count)
                if !remainingIDs.isEmpty,
                   let more = try? await songDetails(ids: Array(remainingIDs.prefix(limit - tracks.count))) {
                    tracks += more.songs
                }
            }
            if !tracks.isEmpty { return Array(tracks.prefix(limit)) }
        } catch {
            // Fall through to the live new-song feed when the hot chart is
            // temporarily rate-limited or unavailable in the current region.
        }
        return try await personalizedNewSongs(limit: limit)
    }

    struct PersonalizedNewsongResponse: Decodable {
        struct Item: Decodable {
            let id: Int
            let name: String?
            let song: Track?
        }

        let result: [Item]
    }

    static func personalizedNewSongs(limit: Int = 10) async throws -> [Track] {
        let resp = try await weapiOrEapi(PersonalizedNewsongResponse.self, "/personalized/newsong",
                                   ["type": "recommend", "limit": limit, "areaId": 0])
        return resp.result.compactMap(\.song)
    }
}


extension AudioQuality {
    /// Official NetEase tiers to try, highest first, starting from this
    /// tier. Mirrors the reference player's fallback chain: a tier the
    /// account or song cannot serve falls through to the next lower one
    /// instead of failing playback.
    var neteaseFallbacks: [AudioQuality] {
        switch self {
        case .master: return [.master, .hires, .lossless, .exhigh, .standard]
        case .atmos: return [.atmos, .lossless, .exhigh, .standard]
        case .dolby: return [.dolby, .lossless, .exhigh, .standard]
        case .surround: return [.surround, .atmos, .lossless, .exhigh, .standard]
        case .hires: return [.hires, .lossless, .exhigh, .standard]
        case .lossless: return [.lossless, .exhigh, .standard]
        case .exhigh, .higher: return [.exhigh, .standard]
        case .standard: return [.standard]
        }
    }
}

import CommonCrypto
import CryptoKit
import Foundation
import Security

/// QQ's QR flow must expose redirect responses so the app can collect the
/// account cookies and exchange the OAuth code for a Music session.
private final class QQNoRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

/// QQ Music account metadata used for optional recommendation synchronisation.
///
/// The account session is used for profile synchronisation and, when the
/// provider returns a full authorized URL, for QQ Music account playback.
actor QQMusicAPI {
    static let shared = QQMusicAPI()

    struct QRCodePayload: Sendable {
        let imageData: Data
        let qrsig: String
    }

    enum QRStatus: Sendable {
        case waiting
        case scanned
        case success(cookie: String)
        case expired
    }

    struct Profile {
        let id: String
        let name: String
        let avatarURL: String?
        /// A provider-issued session replacement, if the response rotated it.
        let refreshedCookie: String?
        /// QQ music level when the homepage payload includes it. 0 means unknown.
        var level: Int = 0
        var fans: Int? = nil
        var follows: Int? = nil
        /// Cumulative listen count when the homepage payload carries one.
        /// nil = the payload did not include it (never fabricate a number).
        var listenSongs: Int? = nil
    }

    struct ResolvedAudio: Sendable {
        let url: URL
        let quality: String
    }

    enum APIError: LocalizedError {
        case invalidResponse
        case unavailable
        case qrCodeUnavailable
        case oauthFailed
        case serverMessage(String)
        /// The account may not play this file (vkey result 104003:
        /// membership, paid album or copyright). Distinct from a
        /// dead login, which stays `.unavailable`.
        case noPermission
        /// QQ restricts playback on this device (vkey result 104013).
        case deviceRestricted
        /// The vkey request was refused with a business result code.
        case refused(Int)
        /// The answer carried no playable file for the requested
        /// tier (empty purl with no refusal code): the tier file
        /// is missing or the filename did not match.
        case fileUnavailable

        var errorDescription: String? {
            switch self {
            case .invalidResponse: return "QQ 音乐登录状态无法识别，请重新获取二维码"
            case .unavailable: return "QQ 音乐登录已失效或 Cookie 已过期"
            case .qrCodeUnavailable: return "QQ 当前拒绝了二维码请求，请稍后重试"
            case .oauthFailed: return "QQ 扫码成功，但音乐登录凭证获取失败，请重新扫码"
            case .serverMessage(let message): return message
            case .noPermission: return "当前账号没有播放权限（需会员、购买专辑或无版权）"
            case .deviceRestricted: return "QQ 音乐限制了当前设备的播放"
            case .refused(let code): return "播放请求被拒绝（\(code)）"
            case .fileUnavailable: return "该音质暂无可播放文件"
            }
        }
    }

    private let endpoint = URL(string: "https://c.y.qq.com/rsc/fcgi-bin/fcg_get_profile_homepage.fcg")!
    private let session: URLSession
    private let redirectSession: URLSession
    private let cookieStorage: HTTPCookieStorage
    private let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148"
    /// encrypt_uin per numeric uin, resolved once per account for the
    /// musicu collection modules (they key on the encrypted form).
    private var encryptedUINCache: [String: String] = [:]

    /// 「我喜欢」路线 A（GetPlaylistDetail 设备通道）失败记忆
    /// （build-164）：真机恒 code=40000 时记住失败时刻，30 分钟
    /// 内直走 B 不再白试 A；到期后自动重试 A 一次。
    private var likedRouteAFailedAt: [String: Date] = [:]
    /// Android-channel device identity for the strict RelationList module:
    /// QIMEI pair plus the GetSession uid/sid, bootstrapped lazily and
    /// persisted so the account keeps one stable device across launches.
    private var singerDevice: SingerDevice?
    private var singerDeviceBootstrap: Task<SingerDevice, Error>?
    /// Last device-bootstrap failure (message + time). The QIMEI/GetSession
    /// bootstrap is retried at most once per cooldown window; without this,
    /// every collections load re-ran the full bootstrap per section and
    /// flooded the log with identical bootstrap-failed lines.
    private var singerDeviceFailure: (message: String, at: Date)?
    /// In-flight euin resolutions keyed by numeric uin, so the three
    /// collection sections share one homepage/musicu lookup instead of
    /// stampeding it three times (真机日志里一轮出现 12 次主页请求).
    private var encryptedUINFlights: [String: (id: UUID, task: Task<String, Error>)] = [:]
    /// Short-lived cache for the cookie-euin fallback. The authoritative
    /// homepage value is cached permanently in `encryptedUINCache`; the
    /// fallback is only trusted for a few minutes so a transient homepage
    /// failure cannot pin a possibly-wrong euin for the whole process,
    /// while repeated loads inside one visit do not re-run every form.
    private var encryptedUINFallbackCache: [String: (euin: String, at: Date)] = [:]

    struct AccountPlaylist: Identifiable, Hashable, Sendable {
        let id: String
        let name: String
        let count: Int
        let coverURL: String?
    }

    /// Whether the signed-in QQ account holds a Music membership (best effort; nil = unknown).
    func vipStatus(cookie: String) async -> Bool? {
        await vipInfo(cookie: cookie)?.isVIP
    }

    /// Membership flag plus its real tier label （豪华绿钻 for the super
    /// tier, 绿钻 otherwise) from the same VipQuery payload. nil = unknown.
    func vipInfo(cookie: String) async -> (isVIP: Bool, label: String?)? {
        let fields = Self.cookieFields(cookie)
        let rawUin = fields["uin"] ?? fields["p_uin"] ?? fields["wxuin"] ?? ""
        let uin = String(rawUin.drop { !$0.isNumber })
        guard !uin.isEmpty else { return nil }
        let credential = fields["qqmusic_key"] ?? fields["qm_keyst"] ?? fields["p_skey"] ?? fields["skey"] ?? ""
        let payload: [String: Any] = [
            "comm": ["g_tk": Self.hash5381(credential), "uin": uin, "format": "json", "ct": 24, "cv": 0],
            "req": ["module": "userInfo.VipQueryServer", "method": "SRFVipQuery_V2", "param": ["uin_list": [uin]]]
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return nil }
        var request = URLRequest(url: URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.httpBody = body
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
        request.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let req = root["req"] as? [String: Any] else { return nil }
        let result = req["data"] ?? req
        let preview = String(data: (try? JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])) ?? Data(), encoding: .utf8) ?? ""
        Task { @MainActor in
            DiagnosticLogStore.shared.append(level: .info, category: "QQ 音乐", message: "会员状态", detail: String(preview.prefix(360)), runCategory: .network)
        }
        guard (Self.integer(in: req, keys: ["code"]) ?? 0) == 0 else { return nil }
        let isVIP = Self.containsVIPFlag(result)
        return (isVIP: isVIP, label: isVIP ? (Self.containsSuperVIPFlag(result) ? "豪华绿钻" : "绿钻") : nil)
    }

    /// The super （豪华绿钻） tier flag in a VipQuery payload: any key
    /// mentioning "super" with a positive value.
    private static func containsSuperVIPFlag(_ value: Any) -> Bool {
        if let dictionary = value as? [String: Any] {
            for (key, item) in dictionary {
                let k = key.lowercased()
                if k.contains("super"), !k.contains("time"), !k.contains("end"), !k.contains("expire"),
                   let number = item as? NSNumber, number.intValue > 0 {
                    return true
                }
                if containsSuperVIPFlag(item) { return true }
            }
            return false
        }
        if let array = value as? [Any] {
            return array.contains { containsSuperVIPFlag($0) }
        }
        return false
    }

    private static func containsVIPFlag(_ value: Any) -> Bool {
        // QQ uses Hungarian names such as iVipFlag / iSuperVip / iGreenVip / iMusicVip: any
        // "vip"/"green" flag above zero means a membership; time stamps are ignored.
        func isFlagKey(_ key: String) -> Bool {
            let k = key.lowercased()
            guard k.contains("vip") || k.contains("green") else { return false }
            return !(k.contains("time") || k.contains("end") || k.contains("start") || k.contains("expire")
                     || k.contains("pay") || k.contains("url") || k.contains("icon") || k.contains("desc"))
        }
        if let dictionary = value as? [String: Any] {
            for (key, item) in dictionary {
                if isFlagKey(key) {
                    if let number = item as? NSNumber, number.intValue > 0 { return true }
                    if let text = item as? String, let number = Int(text), number > 0 { return true }
                }
                if containsVIPFlag(item) { return true }
            }
        } else if let array = value as? [Any] {
            return array.contains { containsVIPFlag($0) }
        }
        return false
    }

    private func musicuPlaylists(cookie: String, uin: String, gtk: Int) async -> [AccountPlaylist]? {
        let payload: [String: Any] = [
            "comm": ["g_tk": gtk, "uin": uin, "format": "json", "ct": 20, "cv": 4747474],
            "req_0": ["module": "music.musicasset.PlaylistBaseRead", "method": "GetPlaylistByUin",
                      "param": ["uin": uin]]
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return nil }
        var request = URLRequest(url: URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.httpBody = body
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
        request.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let req = root["req_0"] as? [String: Any],
              let payloadData = req["data"] as? [String: Any] else { return nil }
        let rows = (payloadData["v_playlist"] as? [[String: Any]]) ?? []
        Task { @MainActor in
            DiagnosticLogStore.shared.append(level: .info, category: "QQ 音乐", message: "账号歌单列表(musicu)", detail: "rows=\(rows.count)", runCategory: .network)
        }
        return rows.compactMap { item in
            let id = (item["tid"] as? Int).map(String.init) ?? (item["tid"] as? String) ?? ""
            let name = (item["dirName"] as? String) ?? (item["diss_name"] as? String) ?? ""
            guard !id.isEmpty, id != "0", !name.isEmpty else { return nil }
            let cover = (item["picUrl"] as? String) ?? (item["diss_cover"] as? String)
            return AccountPlaylist(
                id: id, name: name,
                count: (item["songNum"] as? Int) ?? (item["song_cnt"] as? Int) ?? 0,
                coverURL: cover.flatMap { $0.isEmpty ? nil : $0.replacingOccurrences(of: "http://", with: "https://") })
        }
    }

    /// Playlists created by the signed-in QQ account (`fcg_user_created_diss`).
    func userPlaylists(cookie: String) async throws -> [AccountPlaylist] {
        var fields: [String: String] = [:]
        for part in cookie.split(separator: ";") {
            let pair = part.split(separator: "=", maxSplits: 1).map { String($0).trimmingCharacters(in: .whitespaces) }
            if pair.count == 2 { fields[pair[0]] = pair[1] }
        }
        let rawUin = fields["uin"] ?? fields["p_uin"] ?? fields["wxuin"] ?? ""
        let uin = rawUin.drop { !$0.isNumber }
        guard !uin.isEmpty else { throw APIError.invalidResponse }
        let credential = Self.musicCredential(in: fields)
        // Overflow-safe: a plain Int `+=` traps on long keys and crashed the playlist page.
        let gtk = Self.hash5381(credential)

        // The musicu route is the one the current web player uses; the legacy cgi below stays as backup.
        if let rows = await musicuPlaylists(cookie: cookie, uin: String(uin), gtk: gtk), !rows.isEmpty { return rows }

        var components = URLComponents(string: "https://c.y.qq.com/rsc/fcgi-bin/fcg_user_created_diss")!
        components.queryItems = [
            URLQueryItem(name: "cv", value: "4747474"), URLQueryItem(name: "ct", value: "24"),
            URLQueryItem(name: "format", value: "json"), URLQueryItem(name: "inCharset", value: "utf-8"),
            URLQueryItem(name: "outCharset", value: "utf-8"), URLQueryItem(name: "notice", value: "0"),
            URLQueryItem(name: "platform", value: "yqq.json"), URLQueryItem(name: "needNewCode", value: "1"),
            URLQueryItem(name: "uin", value: String(uin)), URLQueryItem(name: "hostuin", value: String(uin)),
            URLQueryItem(name: "sin", value: "0"), URLQueryItem(name: "size", value: "200"),
            URLQueryItem(name: "g_tk", value: String(gtk)), URLQueryItem(name: "g_tk_new_20200303", value: String(gtk)),
        ]
        var request = URLRequest(url: components.url!)
        request.timeoutInterval = 20
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
        request.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        let (data, _) = try await URLSession.shared.data(for: request)
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw APIError.invalidResponse
        }
        let list = ((root["data"] as? [String: Any])?["disslist"] as? [[String: Any]]) ?? []
        let code = String(describing: root["code"] ?? "?")
        Task { @MainActor in
            DiagnosticLogStore.shared.append(level: .info, category: "QQ 音乐", message: "账号歌单列表", detail: "code=\(code) rows=\(list.count)", runCategory: .network)
        }
        return list.compactMap { item in
            let id = (item["tid"] as? Int).map(String.init) ?? (item["tid"] as? String) ?? ""
            let name = (item["diss_name"] as? String) ?? ""
            guard !id.isEmpty, !name.isEmpty, id != "0" else { return nil }
            return AccountPlaylist(
                id: id, name: name,
                count: (item["song_cnt"] as? Int) ?? 0,
                coverURL: (item["diss_cover"] as? String).flatMap { $0.isEmpty ? nil : $0.replacingOccurrences(of: "http://", with: "https://") })
        }
    }

    // MARK: - 官方收藏 / 关注（musicu 主路线，老 cgi 兜底）

    struct FollowedSinger: Identifiable, Hashable, Sendable {
        let mid: String
        let name: String
        let avatarURL: String?
        var id: String { mid }
    }

    struct CollectedAlbum: Identifiable, Hashable, Sendable {
        let mid: String
        let name: String
        let artistName: String
        let coverURL: String?
        var id: String { mid }
    }

    /// Numeric uin + g_tk for the collection endpoints. The credential
    /// candidate list mirrors `hasMusicCredential`: the old list missed
    /// `qm_keyst`, so accounts whose cookie only carried that key hashed
    /// an empty credential and the legacy cgi answered code 4000.
    private func collectionAuth(cookie: String) throws -> (uin: String, gtk: Int, hasCredential: Bool) {
        let fields = Self.cookieFields(cookie)
        var uin = Self.accountID(from: fields)
        if uin.isEmpty {
            let rawUin = fields["wxuin"] ?? ""
            uin = String(rawUin.drop { !$0.isNumber })
        }
        guard !uin.isEmpty, uin != "0" else {
            Self.collectionLog("收藏读取缺少数字 uin", detail: "cookieKeys=\(fields.keys.sorted().joined(separator: ","))", failed: true)
            throw APIError.invalidResponse
        }
        let credential = Self.musicCredential(in: fields)
        if credential.isEmpty {
            Self.collectionLog("收藏读取缺少音乐凭证", detail: "uinLen=\(uin.count) cookieKeys=\(fields.keys.sorted().joined(separator: ","))", failed: true)
            throw APIError.unavailable
        }
        return (uin, Self.hash5381(credential), true)
    }

    private static func collectionLog(_ message: String, detail: String, failed: Bool = false) {
        Task { @MainActor in
            DiagnosticLogStore.shared.append(level: failed ? .warning : .info, category: "QQ 音乐", message: message, detail: detail, runCategory: .network)
        }
    }

    /// True when an error is task/URL cancellation rather than a real
    /// transport failure. Collection routes must propagate cancellation
    /// immediately: treating 已取消 as a route failure made a page exit
    /// mid-load surface as「全部路线失败」on every section.
    private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        return Task.isCancelled
    }

    /// tmeLoginType for a cookie field set: explicit cookie value first,
    /// then WeChat markers, else QQ (2). Mirrors the reference clients.
    private static func loginType(in fields: [String: String], musicKey: String) -> Int {
        if let raw = fields["tmeLoginType"] ?? fields["music_login_type"],
           let value = Int(raw), (1...2).contains(value) {
            return value
        }
        if musicKey.hasPrefix("W_X") || fields["wxuin"] != nil || fields["login_type"] == "2" {
            return 1
        }
        return 2
    }

    /// Credential completeness snapshot for logs and refresh decisions.
    /// Presence only — values are never logged or returned.
    struct CredentialCompleteness: Sendable {
        let hasMusicKey: Bool
        let hasSKey: Bool
        let hasPSKey: Bool
        let hasRefreshMaterial: Bool
        let missingWebKeys: [String]

        var logDetail: String {
            "hasMusicKey=\(hasMusicKey ? "1" : "0") hasSkey=\(hasSKey ? "1" : "0") hasPSkey=\(hasPSKey ? "1" : "0") hasRefresh=\(hasRefreshMaterial ? "1" : "0") missingWebKeys=\(missingWebKeys.joined(separator: ","))"
        }
    }

    static func credentialCompleteness(cookie: String) -> CredentialCompleteness {
        let fields = cookieFields(cookie)
        func present(_ keys: [String]) -> Bool {
            keys.contains { !(fields[$0] ?? "").isEmpty }
        }
        let webKeys = ["uin", "p_uin", "p_skey", "skey", "pt4_token", "qm_keyst", "qqmusic_key", "musickey", "tmeLoginType"]
        return CredentialCompleteness(
            hasMusicKey: present(["musickey", "qqmusic_key", "qm_keyst", "music_key", "wxskey", "wx_skey"]),
            hasSKey: present(["skey"]),
            hasPSKey: present(["p_skey"]),
            hasRefreshMaterial: present(["refresh_token", "refresh_key", "psrf_qqrefresh_token", "wxrefresh_token"]),
            missingWebKeys: webKeys.filter { (fields[$0] ?? "").isEmpty })
    }

    /// Resolves the account's encrypt_uin (euin) for the musicu collection
    /// modules, which key on the encrypted form rather than the numeric
    /// uin. Same homepage endpoint the profile read uses; c6 host first
    /// (the QQMusicApi reference route), then the profile host. The euin
    /// value itself is never logged, only whether it was obtained.
    /// 插件会话派生补 euin（build-164）：内置 cookie 常不带
    /// euin（运行时经 GetLoginUserInfo 解析、只进内存缓存），
    /// QQ 插件 dailySongs 等 musicu 面认不出会话报
    /// authRequired。派生时经此补齐，取不到返回 nil 不阻断恢复。
    func pluginEncryptedUIN(cookie: String) async -> String? {
        guard let auth = try? collectionAuth(cookie: cookie) else { return nil }
        return try? await encryptedUIN(cookie: cookie, uin: auth.uin, gtk: auth.gtk)
    }

    private func encryptedUIN(cookie: String, uin: String, gtk: Int) async throws -> String {
        if let cached = encryptedUINCache[uin], !cached.isEmpty { return cached }
        if let flight = encryptedUINFlights[uin] {
            return try await flight.task.value
        }
        let task = Task { try await self.resolveEncryptedUIN(cookie: cookie, uin: uin, gtk: gtk) }
        let flightID = UUID()
        encryptedUINFlights[uin] = (flightID, task)
        defer {
            // Only clear our own flight: a joiner resuming late must
            // not evict a newer flight another caller already started.
            if encryptedUINFlights[uin]?.id == flightID {
                encryptedUINFlights[uin] = nil
            }
        }
        return try await task.value
    }

    private func resolveEncryptedUIN(cookie: String, uin: String, gtk: Int) async throws -> String {
        if let cached = encryptedUINCache[uin], !cached.isEmpty { return cached }
        if let fallback = encryptedUINFallbackCache[uin],
           Date().timeIntervalSince(fallback.at) < 180 {
            return fallback.euin
        }
        let fields = Self.cookieFields(cookie)
        var cookieEUIN: String? = nil
        var cookieEUINKey = "-"
        for key in ["encryptUin", "euin", "encrypt_uin", "encrypted_uin", "enc_uin"] {
            if let value = fields[key], !value.isEmpty, value != uin, value != "0" {
                cookieEUIN = value
                cookieEUINKey = key
                break
            }
        }
        // The homepage creator.encrypt_uin is authoritative for the signed-in
        // account. A cookie euin can be a guest/device identifier instead, and
        // keying the collection modules on it read back near-empty data
        // (真机 #69: source=cookie, 专辑 total=0、歌单 total=1 rows=0), so the
        // cookie value is only a fallback when every homepage form fails,
        // and it is never cached: a transient homepage failure must not
        // pin the fallback for the rest of the process.
        //
        // Form order follows the reference clients. The two reference forms
        // send the minimal music cookie (uin/qqmusic_uin/qm_keyst/
        // qqmusic_key) and no g_tk; this app's older identity-complete form
        // (userid=uin + hashed g_tk + full cookie) answered code=1000 with
        // empty data on both hosts (真机 2026-12-14 00:57), so it runs last.
        let minimalCookie = Self.minimalMusicCookie(fields: fields, uin: uin)
        let desktopUA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
        let appUA = "Mozilla/5.0 (iPhone; CPU iPhone OS 16_6 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148 QQMusic/9.0.5"
        struct HomepageForm {
            let name: String
            let host: String
            let query: [URLQueryItem]
            let cookie: String
            let userAgent: String
        }
        let forms: [HomepageForm] = [
            HomepageForm(name: "desktop-ref", host: "c6.y.qq.com", query: [
                URLQueryItem(name: "ct", value: "19"),
                URLQueryItem(name: "cv", value: "2201"),
                URLQueryItem(name: "cid", value: "205360838"),
                URLQueryItem(name: "userid", value: uin),
            ], cookie: minimalCookie, userAgent: desktopUA),
            HomepageForm(name: "app-ref", host: "c.y.qq.com", query: [
                URLQueryItem(name: "cid", value: "205360838"),
                URLQueryItem(name: "ct", value: "20"),
                URLQueryItem(name: "userid", value: "0"),
                URLQueryItem(name: "reqfrom", value: "1"),
                URLQueryItem(name: "reqtype", value: "0"),
                URLQueryItem(name: "format", value: "json"),
            ], cookie: minimalCookie, userAgent: appUA),
            HomepageForm(name: "legacy-full", host: "c6.y.qq.com", query: [
                URLQueryItem(name: "cid", value: "205360838"),
                URLQueryItem(name: "userid", value: uin),
                URLQueryItem(name: "reqfrom", value: "1"),
                URLQueryItem(name: "g_tk", value: String(gtk)),
                URLQueryItem(name: "g_tk_new_20200303", value: String(gtk)),
                URLQueryItem(name: "loginUin", value: uin),
                URLQueryItem(name: "hostUin", value: "0"),
                URLQueryItem(name: "format", value: "json"),
                URLQueryItem(name: "inCharset", value: "utf8"),
                URLQueryItem(name: "outCharset", value: "utf-8"),
                URLQueryItem(name: "notice", value: "0"),
                URLQueryItem(name: "platform", value: "yqq.json"),
                URLQueryItem(name: "needNewCode", value: "0"),
            ], cookie: cookie, userAgent: userAgent),
            HomepageForm(name: "legacy-full", host: "c.y.qq.com", query: [
                URLQueryItem(name: "cid", value: "205360838"),
                URLQueryItem(name: "userid", value: uin),
                URLQueryItem(name: "reqfrom", value: "1"),
                URLQueryItem(name: "g_tk", value: String(gtk)),
                URLQueryItem(name: "g_tk_new_20200303", value: String(gtk)),
                URLQueryItem(name: "loginUin", value: uin),
                URLQueryItem(name: "hostUin", value: "0"),
                URLQueryItem(name: "format", value: "json"),
                URLQueryItem(name: "inCharset", value: "utf8"),
                URLQueryItem(name: "outCharset", value: "utf-8"),
                URLQueryItem(name: "notice", value: "0"),
                URLQueryItem(name: "platform", value: "yqq.json"),
                URLQueryItem(name: "needNewCode", value: "0"),
            ], cookie: cookie, userAgent: userAgent),
        ]
        // musicu GetLoginUserInfo first: it rides the same authenticated
        // channel as the collection modules, so it can resolve the euin
        // even when the legacy homepage cgi rejects a musickey-only
        // session with code=1000 (the rsc cgi validates the ptlogin
        // skey session, which web/QR logins may not carry).
        if let musicuEUIN = try await loginUserInfoEUIN(cookie: cookie, uin: uin, fields: fields) {
            let equal = cookieEUIN.map { $0 == musicuEUIN }
            Self.collectionLog("收藏加密标识", detail: "source=musicu-GetLoginUserInfo len=\(musicuEUIN.count) cookieKey=\(cookieEUINKey) cookieLen=\(cookieEUIN?.count ?? 0) equal=\(equal.map { $0 ? "1" : "0" } ?? "-")")
            encryptedUINCache[uin] = musicuEUIN
            return musicuEUIN
        }
        var lastCode = -1
        var homepageEUIN: String? = nil
        var homepageForm = "-"
        for form in forms {
            try Task.checkCancellation()
            var components = URLComponents(string: "https://\(form.host)/rsc/fcgi-bin/fcg_get_profile_homepage.fcg")!
            components.queryItems = form.query
            var request = URLRequest(url: components.url!)
            request.timeoutInterval = 20
            request.setValue(form.cookie, forHTTPHeaderField: "Cookie")
            request.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
            request.setValue(form.userAgent, forHTTPHeaderField: "User-Agent")
            do {
                let (data, response) = try await session.data(for: request)
                guard let root = Self.jsonObject(from: data) else {
                    Self.collectionLog("收藏加密标识响应无法解析", detail: "host=\(form.host) form=\(form.name) http=\((response as? HTTPURLResponse)?.statusCode ?? -1)", failed: true)
                    continue
                }
                let code = Self.integer(in: root, keys: ["code"]) ?? -1
                lastCode = code
                let message = Self.text(in: root, keys: ["msg", "message"]) ?? ""
                let dataObject = root["data"] as? [String: Any] ?? [:]
                let creator = dataObject["creator"] as? [String: Any] ?? [:]
                let euinKeys = ["encrypt_uin", "encryptUin", "encrypted_uin", "enc_uin"]
                let euin = Self.text(in: creator, keys: euinKeys)
                    ?? Self.text(in: dataObject, keys: euinKeys)
                Self.collectionLog("收藏加密标识", detail: "host=\(form.host) form=\(form.name) code=\(code) msg=\(message) euin=\(euin.map { "有(len=\($0.count))" } ?? "无") creatorKeys=\(creator.keys.sorted().joined(separator: ",")) dataKeys=\(dataObject.keys.sorted().joined(separator: ",")) sentCookieKeys=\(Self.cookieKeyList(form.cookie))")
                if let euin, !euin.isEmpty, euin != uin {
                    homepageEUIN = euin
                    homepageForm = form.name
                    break
                }
            } catch {
                if Self.isCancellation(error) { throw CancellationError() }
                Self.collectionLog("收藏加密标识请求失败", detail: "host=\(form.host) form=\(form.name) \(error.localizedDescription)", failed: true)
            }
        }
        if let homepageEUIN {
            let equal = cookieEUIN.map { $0 == homepageEUIN }
            Self.collectionLog("收藏加密标识", detail: "source=homepage form=\(homepageForm) homepageLen=\(homepageEUIN.count) cookieKey=\(cookieEUINKey) cookieLen=\(cookieEUIN?.count ?? 0) equal=\(equal.map { $0 ? "1" : "0" } ?? "-")")
            encryptedUINCache[uin] = homepageEUIN
            return homepageEUIN
        }
        if let cookieEUIN {
            Self.collectionLog("收藏加密标识", detail: "source=cookie(主页接口未取得 code=\(lastCode)) key=\(cookieEUINKey) len=\(cookieEUIN.count)", failed: true)
            encryptedUINFallbackCache[uin] = (cookieEUIN, Date())
            return cookieEUIN
        }
        throw APIError.serverMessage("QQ 收藏读取失败：未能取得账号加密标识（主页接口 code \(lastCode)）")
    }

    /// euin from musicu `music.UserInfo.userInfoServer/GetLoginUserInfo`,
    /// the authenticated login-user lookup the reference clients use for
    /// profile data. Tries the Android device comm (authst + device
    /// session) and then the web comm; returns nil when neither answers
    /// with an euin-shaped field. Key names are logged, never values.
    private func loginUserInfoEUIN(cookie: String, uin: String, fields: [String: String]) async throws -> String? {
        let musicKey = ["musickey", "qqmusic_key", "qm_keyst", "music_key", "wxskey", "wx_skey"]
            .compactMap { fields[$0] }.first { !$0.isEmpty } ?? ""
        guard !musicKey.isEmpty else { return nil }
        let loginType = Self.loginType(in: fields, musicKey: musicKey)
        var attempts: [(name: String, comm: [String: Any], cookie: String, ua: String, referer: String?)] = []
        var device: SingerDevice? = nil
        do {
            device = try await readySingerDevice()
        } catch {
            if Self.isCancellation(error) { throw CancellationError() }
            Self.collectionLog("收藏加密标识设备会话失败", detail: "\(error.localizedDescription)；GetLoginUserInfo 改用精简 comm", failed: true)
        }
        var androidComm: [String: Any]
        if let device {
            androidComm = device.commFields
        } else {
            androidComm = [
                "ct": 11, "cv": 14090008, "v": 14090008, "chid": "10003505", "tmeAppID": "qqmusic",
                "QIMEI": "", "QIMEI36": "", "OpenUDID": Self.singerLiteGUID(), "udid": Self.singerLiteGUID(),
                "OpenUDID2": Self.singerLiteGUID(), "aid": Self.singerLiteAID(), "os_ver": "10",
                "phonetype": "MI 6", "devicelevel": "29", "newdevicelevel": "29",
                "rom": "xiaomi/iarim/sagit:10/eomam.200122.001/1234567:user/release-keys",
            ]
        }
        androidComm["qq"] = uin
        androidComm["authst"] = musicKey
        androidComm["tmeLoginType"] = loginType
        attempts.append(("android", androidComm, Self.minimalMusicCookie(fields: fields, uin: uin),
                         "QQMusic 14090008(android 10)", nil))
        let webComm: [String: Any] = [
            "ct": 24, "cv": 0, "uin": Int(uin).map { $0 as Any } ?? uin,
            "format": "json", "g_tk": Self.hash5381(musicKey),
            "authst": musicKey, "tmeLoginType": loginType,
        ]
        attempts.append(("web", webComm, cookie, userAgent, "https://y.qq.com/"))
        let euinKeys = ["euin", "encrypt_uin", "encryptUin", "encrypted_uin", "enc_uin", "encuin"]
        for attempt in attempts {
            try Task.checkCancellation()
            do {
                let outcome = try await musicuRPC(comm: attempt.comm, cookieHeader: attempt.cookie,
                                                  userAgent: attempt.ua, referer: attempt.referer,
                                                  module: "music.UserInfo.userInfoServer",
                                                  method: "GetLoginUserInfo", param: [:])
                let info = (outcome.data["info"] as? [String: Any]) ?? [:]
                let euin = Self.text(in: info, keys: euinKeys) ?? Self.text(in: outcome.data, keys: euinKeys)
                Self.collectionLog("收藏加密标识(musicu)", detail: "attempt=\(attempt.name) code=\(outcome.code) msg=\(outcome.message) euin=\(euin.map { "有(len=\($0.count))" } ?? "无") infoKeys=\(info.keys.sorted().joined(separator: ",")) dataKeys=\(outcome.dataKeys)", failed: outcome.code != 0)
                if let euin, !euin.isEmpty, euin != uin, euin != "0" {
                    return euin
                }
            } catch {
                if Self.isCancellation(error) { throw CancellationError() }
                Self.collectionLog("收藏加密标识(musicu)请求失败", detail: "attempt=\(attempt.name) \(error.localizedDescription)", failed: true)
            }
        }
        return nil
    }

    /// Minimal music cookie the reference clients send to u.y.qq.com and
    /// the homepage cgi: identity plus the musickey under both music key
    /// names. Falls back to the stored cookie when no musickey-family
    /// credential is present (legacy p_skey-only sessions).
    private static func minimalMusicCookie(fields: [String: String], uin: String) -> String {
        let key = ["musickey", "qqmusic_key", "qm_keyst", "music_key", "wxskey", "wx_skey"]
            .compactMap { fields[$0] }.first { !$0.isEmpty } ?? ""
        guard !key.isEmpty else {
            return fields.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
        }
        // The reference clients' cookie builder always carries
        // tmeLoginType; omitting it left the homepage cgi answering
        // code=1000 for musickey-only sessions.
        return "uin=\(uin); qqmusic_uin=\(uin); qm_keyst=\(key); qqmusic_key=\(key); tmeLoginType=\(loginType(in: fields, musicKey: key))"
    }

    /// Sorted cookie key names of a Cookie header (names only, never
    /// values) for collection diagnostics.
    private static func cookieKeyList(_ header: String) -> String {
        header.split(separator: ";").compactMap { part -> String? in
            let name = part.split(separator: "=", maxSplits: 1).first.map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
            return name.isEmpty ? nil : name
        }.sorted().joined(separator: ",")
    }

    /// One musicu collection call on the channel already proven by the
    /// account-playlist read. Returns the `data` object; a non-zero
    /// module code throws with the code in the message.
    private func musicuCollection(module: String, method: String, param: [String: Any],
                                  cookie: String, auth: (uin: String, gtk: Int, hasCredential: Bool),
                                  section: String, webComm: Bool = false) async throws -> [String: Any] {
        // Login-required modules (RelationList, PlaylistFavWrite) reject a
        // bare comm with code 1000 even when the Cookie header is valid: the
        // reference clients put the credential into comm as authst plus
        // tmeLoginType (真机 #69: GetFollowSingerList code=1000 while the
        // optional-credential FavRead modules answered code=0).
        let fields = Self.cookieFields(cookie)
        let credential = Self.musicCredential(in: fields)
        var comm: [String: Any] = ["g_tk": auth.gtk, "uin": auth.uin, "format": "json",
                                   "ct": webComm ? 24 : 20, "cv": webComm ? 0 : 4747474]
        if !credential.isEmpty {
            comm["authst"] = credential
            comm["tmeLoginType"] = fields["tmeLoginType"].flatMap(Int.init)
                ?? ((credential.hasPrefix("W_X") || fields["wxuin"] != nil) ? 1 : 2)
        }
        let payload: [String: Any] = [
            "comm": comm,
            "req_0": ["module": module, "method": method, "param": param]
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else {
            throw APIError.invalidResponse
        }
        var request = URLRequest(url: URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.httpBody = body
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
        request.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            if Self.isCancellation(error) { throw CancellationError() }
            throw error
        }
        guard Self.isSuccess(response), let root = Self.jsonObject(from: data),
              let req = root["req_0"] as? [String: Any] else {
            Self.collectionLog("QQ \(section)(musicu) 响应无法识别", detail: "interface=\(module)/\(method) http=\((response as? HTTPURLResponse)?.statusCode ?? -1)", failed: true)
            throw APIError.invalidResponse
        }
        let code = Self.integer(in: req, keys: ["code"]) ?? -1
        let payloadData = (req["data"] as? [String: Any]) ?? req
        if code != 0 {
            let message = Self.text(in: req, keys: ["msg", "message"]) ?? Self.text(in: payloadData, keys: ["msg", "message"]) ?? ""
            Self.collectionLog("QQ \(section)(musicu) 读取失败", detail: "interface=\(module)/\(method) code=\(code) msg=\(message) paramKeys=\(param.keys.sorted().joined(separator: ",")) comm=\(webComm ? "web" : "app") cookieKeys=\(Self.cookieKeyList(cookie)) dataKeys=\(payloadData.keys.sorted().joined(separator: ","))", failed: true)
            if code == 1000 { throw APIError.unavailable }
            if code == 80105 {
                throw APIError.serverMessage("QQ \(section)失败（musicu code 80105）：QQ 登录凭证可能不完整，请重新登录 QQ 后重试")
            }
            throw APIError.serverMessage("QQ \(section)读取失败（musicu code \(code)\(message.isEmpty ? "" : "：\(message)")）")
        }
        return payloadData
    }

    /// 「我喜欢」的真实 tid：musicasset 读写接口以 dirId 201
    /// 定位目录、tid 定位歌单本体，tid 传 0 在部分账号上
    /// 返回 80105（真机 #96）。从已验证可读的
    /// PlaylistBaseRead.GetPlaylistByUin 解析 dirId=201 行。
    private func likedPlaylistTID(cookie: String,
                                  auth: (uin: String, gtk: Int, hasCredential: Bool)) async -> Int? {
        guard let data = try? await musicuCollection(
            module: "music.musicasset.PlaylistBaseRead", method: "GetPlaylistByUin",
            param: ["uin": auth.uin], cookie: cookie, auth: auth, section: "歌单列表")
        else { return nil }
        let rows = Self.collectionRows(in: data, keys: ["v_playlist", "playlist", "list"])
        for row in rows {
            let dirID = Self.integer(in: row, keys: ["dirId", "dirid", "dir_id"]) ?? -1
            let tid = Self.integer(in: row, keys: ["tid"]) ?? 0
            if dirID == 201, tid > 0 {
                Self.collectionLog("QQ 我喜欢 tid 解析", detail: "tid=\(tid) rows=\(rows.count)")
                return tid
            }
        }
        for row in rows {
            let name = Self.text(in: row, keys: ["dirName", "diss_name", "name"]) ?? ""
            let tid = Self.integer(in: row, keys: ["tid"]) ?? 0
            if name.contains("喜欢"), tid > 0 {
                Self.collectionLog("QQ 我喜欢 tid 解析(按名)", detail: "tid=\(tid) rows=\(rows.count)")
                return tid
            }
        }
        Self.collectionLog("QQ 我喜欢 tid 解析失败", detail: "rows=\(rows.count) firstKeys=\(Self.firstRowKeys(rows))", failed: true)
        return nil
    }

    /// 读「我喜欢」歌曲原始行（收藏索引与写后回读用）。
    /// 三条路线逐级兜底，每条都带登录态：
    /// A. PlaylistDetailRead.GetPlaylistDetail(dirId 201 + 真实 tid)
    /// B. DissInfo uniform_get_Dissinfo（公开详情已验证路线
    ///    + 本人 uin/authst comm + enc_host_uin=euin）
    /// C. 老 cgi fcg_ucc_getcdinfo_byids_cp（loginUin/hostUin
    ///    =本人 + Cookie，此前匿名参数读私有歌单必空）
    func likedSongRows(cookie: String) async throws -> [[String: Any]] {
        let auth = try collectionAuth(cookie: cookie)
        let tid = await likedPlaylistTID(cookie: cookie, auth: auth)
        var lastError: Error?

        // 路线 A（失败记忆期内跳过直走 B）
        let routeAKey = auth.uin
        let routeASkipped = likedRouteAFailedAt[routeAKey].map {
            Date().timeIntervalSince($0) < 1800
        } ?? false
        if routeASkipped {
            Self.collectionLog("QQ 我喜欢读取 A 跳过（失败记忆期内）", detail: "直走 B")
        }
        do {
            if routeASkipped { throw APIError.serverMessage("QQ 我喜欢读取 A 失败记忆期内") }
            var rows: [[String: Any]] = []
            var begin = 0
            for _ in 0..<10 {
                // 设备通道（真机 #97：简 comm 此接口 code=40000，
                // 同族写接口设备通道 code=0）。
                let cred = try singerCredential(cookie: cookie)
                let data = try await deviceCollectionCall(
                    module: "music.musicasset.PlaylistDetailRead", method: "GetPlaylistDetail",
                    param: ["dirId": 201, "tid": tid ?? 0, "bFmtUtf8": true,
                            "song_begin": begin, "song_num": 1000, "onlysonglist": 0],
                    cred: cred)
                let page = Self.collectionRows(in: data, keys: ["v_songlist", "songlist", "songList", "v_list", "list"])
                rows += page
                Self.collectionLog("QQ 我喜欢读取 A", detail: "interface=music.musicasset.PlaylistDetailRead/GetPlaylistDetail tid=\(tid ?? 0) begin=\(begin) page=\(page.count) total=\(rows.count) dataKeys=\(data.keys.sorted().joined(separator: ","))")
                if page.count < 1000 { break }
                begin += page.count
            }
            return rows
        } catch {
            if Self.isCancellation(error) { throw CancellationError() }
            lastError = error
            if !routeASkipped {
                likedRouteAFailedAt[routeAKey] = Date()
                Self.collectionLog("QQ 我喜欢读取 A 失败，转 B", detail: error.localizedDescription, failed: true)
            }
        }

        // 路线 B
        if let tid {
            do {
                let euin = (try? await encryptedUIN(cookie: cookie, uin: auth.uin, gtk: auth.gtk)) ?? ""
                var rows: [[String: Any]] = []
                var begin = 0
                for _ in 0..<10 {
                    let data = try await musicuCollection(
                        module: "music.srfDissInfo.aiDissInfo", method: "uniform_get_Dissinfo",
                        param: ["disstid": tid, "userinfo": 1, "tag": 1, "orderlist": 1,
                                "song_begin": begin, "song_num": 1000, "onlysonglist": 0,
                                "enc_host_uin": euin],
                        cookie: cookie, auth: auth, section: "我喜欢歌曲")
                    let page = Self.collectionRows(in: data, keys: ["songlist", "v_songlist", "songList", "v_list", "list"])
                    rows += page
                    Self.collectionLog("QQ 我喜欢读取 B", detail: "interface=music.srfDissInfo.aiDissInfo/uniform_get_Dissinfo tid=\(tid) euin=\(euin.isEmpty ? "空" : "有") begin=\(begin) page=\(page.count) total=\(rows.count)")
                    if page.count < 1000 { break }
                    begin += page.count
                }
                return rows
            } catch {
                if Self.isCancellation(error) { throw CancellationError() }
                lastError = error
                Self.collectionLog("QQ 我喜欢读取 B 失败，转 C", detail: error.localizedDescription, failed: true)
            }
        }

        // 路线 C
        if let tid {
            do {
                let rows = try await legacyLikedSongRows(tid: tid, cookie: cookie, auth: auth)
                Self.collectionLog("QQ 我喜欢读取 C", detail: "interface=fcg_ucc_getcdinfo_byids_cp tid=\(tid) rows=\(rows.count)")
                return rows
            } catch {
                if Self.isCancellation(error) { throw CancellationError() }
                lastError = error
                Self.collectionLog("QQ 我喜欢读取 C 失败", detail: error.localizedDescription, failed: true)
            }
        }

        throw lastError ?? APIError.invalidResponse
    }

    private func legacyLikedSongRows(tid: Int, cookie: String,
                                     auth: (uin: String, gtk: Int, hasCredential: Bool)) async throws -> [[String: Any]] {
        var components = URLComponents(string: "https://c.y.qq.com/qzone/fcgi-bin/fcg_ucc_getcdinfo_byids_cp.fcg")!
        components.queryItems = [
            URLQueryItem(name: "type", value: "1"), URLQueryItem(name: "json", value: "1"),
            URLQueryItem(name: "utf8", value: "1"), URLQueryItem(name: "onlysong", value: "0"),
            URLQueryItem(name: "new_format", value: "1"), URLQueryItem(name: "disstid", value: String(tid)),
            URLQueryItem(name: "loginUin", value: auth.uin), URLQueryItem(name: "hostUin", value: auth.uin),
            URLQueryItem(name: "format", value: "json"), URLQueryItem(name: "inCharset", value: "utf8"),
            URLQueryItem(name: "outCharset", value: "utf-8"), URLQueryItem(name: "notice", value: "0"),
            URLQueryItem(name: "platform", value: "yqq.json"), URLQueryItem(name: "needNewCode", value: "0"),
            URLQueryItem(name: "g_tk", value: String(auth.gtk)),
            URLQueryItem(name: "g_tk_new_20200303", value: String(auth.gtk)),
        ]
        var request = URLRequest(url: components.url!)
        request.timeoutInterval = 20
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
        request.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        guard Self.isSuccess(response), let root = Self.jsonObject(from: data) else {
            throw APIError.invalidResponse
        }
        let code = Self.integer(in: root, keys: ["code"]) ?? -1
        if code == 1000 { throw APIError.unavailable }
        guard code == 0 else {
            throw APIError.serverMessage("QQ 我喜欢歌曲读取失败（旧接口 code \(code)）")
        }
        let cd = Self.collectionRows(in: root, keys: ["cdlist", "playlist"]).first ?? [:]
        return Self.collectionRows(in: cd, keys: ["songlist", "songList", "v_songlist", "list"])
    }

    private static func collectionRows(in data: [String: Any], keys: [String]) -> [[String: Any]] {
        // Compact-map dictionaries instead of casting the whole array:
        // one non-dictionary element (null placeholder) would fail a
        // [[String: Any]] cast and read as zero rows.
        func rows(in dict: [String: Any]) -> [[String: Any]]? {
            for key in keys {
                if let array = dict[key] as? [Any] {
                    return array.compactMap { $0 as? [String: Any] }
                }
            }
            return nil
        }
        if let found = rows(in: data) { return found }
        if let nested = data["data"] as? [String: Any], let found = rows(in: nested) { return found }
        return []
    }

    /// Raw element count of the first present list key (before row
    /// typing/parsing), so logs can tell an empty account list apart
    /// from rows that exist but fail to parse. nil = no list key present.
    private static func collectionRawCount(in data: [String: Any], keys: [String]) -> Int? {
        for key in keys {
            if let array = data[key] as? [Any] { return array.count }
        }
        if let nested = data["data"] as? [String: Any] {
            for key in keys {
                if let array = nested[key] as? [Any] { return array.count }
            }
        }
        return nil
    }

    private static func collectionArrayCount(in data: [String: Any], keys: [String]) -> Int {
        for key in keys {
            if let rows = data[key] as? [Any] { return rows.count }
        }
        return 0
    }

    private static func firstRowKeys(_ rows: [[String: Any]]) -> String {
        rows.first.map { $0.keys.sorted().joined(separator: ",") } ?? "-"
    }

    private static func collectionHasMore(in data: [String: Any]) -> Bool? {
        if let value = integer(in: data, keys: ["hasmore", "has_more", "hasMore", "more"]) {
            return value != 0
        }
        if let text = text(in: data, keys: ["hasmore", "has_more", "hasMore"]) {
            return text.lowercased() == "true"
        }
        return nil
    }

    private static func collectionTotal(in data: [String: Any], keys: [String]) -> Int? {
        integer(in: data, keys: keys + ["total", "totalnum", "total_num", "count", "num"])
    }

    private static func parseSingerRows(_ rows: [[String: Any]], into singers: inout [FollowedSinger], seen: inout Set<String>) {
        // GetFollowSingerList rows use capitalised MID/Name (reference
        // clients and Coda's fixture); the legacy cgi uses Fsinger_*.
        let midKeys = ["MID", "mid", "singermid", "singer_mid", "singerMid", "Fsinger_mid", "singer_id", "id"]
        let nameKeys = ["Name", "name", "singername", "singer_name", "singerName", "nick", "nickname", "Fsinger_name"]
        let avatarKeys = ["Avatar", "avatar_url", "avatar", "singerpic", "pic", "headurl", "singer_pic", "Fsinger_pic", "imgurl", "singerPic"]
        for rawRow in rows {
            let row = (rawRow["singer"] as? [String: Any]) ?? (rawRow["user"] as? [String: Any]) ?? rawRow
            guard let mid = text(in: row, keys: midKeys) ?? text(in: rawRow, keys: midKeys),
                  !mid.isEmpty, mid != "0", seen.insert(mid).inserted else { continue }
            let name = text(in: row, keys: nameKeys) ?? text(in: rawRow, keys: nameKeys) ?? "QQ 歌手"
            let avatar = text(in: row, keys: avatarKeys) ?? text(in: rawRow, keys: avatarKeys)
                ?? "https://y.gtimg.cn/music/photo_new/T001R300x300M000\(mid).jpg"
            singers.append(FollowedSinger(mid: mid, name: name,
                                          avatarURL: avatar.replacingOccurrences(of: "http://", with: "https://")))
        }
    }

    private static func parseAlbumRows(_ rows: [[String: Any]], into albums: inout [CollectedAlbum], seen: inout Set<String>) {
        let midKeys = ["mid", "albummid", "album_mid", "albumMid", "Falbum_mid", "album_id", "albumId", "id"]
        let nameKeys = ["name", "albumname", "album_name", "albumName", "Falbum_name", "title"]
        let coverKeys = ["picurl", "picUrl", "pic", "cover", "album_pic", "albumPic", "albumPicUrl", "cover_url", "imgurl"]
        let pmidKeys = ["pmid", "pic_mid", "picmid", "picMid", "cover_mid", "album_pmid"]
        for rawRow in rows {
            let row = (rawRow["album"] as? [String: Any]) ?? rawRow
            guard let mid = text(in: row, keys: midKeys) ?? text(in: rawRow, keys: midKeys),
                  !mid.isEmpty, mid != "0", seen.insert(mid).inserted else { continue }
            let name = text(in: row, keys: nameKeys) ?? text(in: rawRow, keys: nameKeys) ?? "QQ 专辑"
            var artist = ""
            let singerRows = ((row["singers"] as? [Any]) ?? (rawRow["singers"] as? [Any]) ?? [])
                .compactMap { $0 as? [String: Any] }
            if !singerRows.isEmpty {
                artist = singerRows.compactMap { text(in: $0, keys: ["name", "singername", "singer_name", "singerName", "Name"]) }
                    .joined(separator: " / ")
            }
            if artist.isEmpty, let singer = row["singer"] as? [String: Any] ?? rawRow["singer"] as? [String: Any] {
                artist = text(in: singer, keys: ["name", "singername", "singer_name", "singerName"]) ?? ""
            }
            if artist.isEmpty {
                artist = text(in: row, keys: ["singername", "singer_name", "singerName", "artist", "author"])
                    ?? text(in: rawRow, keys: ["singername", "singer_name", "singerName", "artist", "author"]) ?? ""
            }
            let cover = text(in: row, keys: coverKeys) ?? text(in: rawRow, keys: coverKeys)
                ?? (text(in: row, keys: pmidKeys) ?? text(in: rawRow, keys: pmidKeys)).map { "https://y.gtimg.cn/music/photo_new/T002R500x500M000\($0).jpg" }
                ?? "https://y.gtimg.cn/music/photo_new/T002R500x500M000\(mid).jpg"
            albums.append(CollectedAlbum(mid: mid, name: name, artistName: artist,
                                         coverURL: cover.replacingOccurrences(of: "http://", with: "https://")))
        }
    }

    private static func parsePlaylistRows(_ rows: [[String: Any]], into playlists: inout [AccountPlaylist], seen: inout Set<String>) {
        let idKeys = ["id", "tid", "dissid", "diss_id", "disstid", "playlistId", "playlist_id"]
        let nameKeys = ["title", "name", "dissname", "diss_name", "dissName", "dirName"]
        let coverKeys = ["picurl", "picUrl", "pic", "diss_cover", "cover", "cover_url", "imgurl", "logo"]
        let countKeys = ["songnum", "song_num", "song_cnt", "songNum", "song_count", "count", "total", "num"]
        for rawRow in rows {
            let row = (rawRow["playlist"] as? [String: Any]) ?? (rawRow["diss"] as? [String: Any]) ?? (rawRow["cd"] as? [String: Any]) ?? rawRow
            guard let id = text(in: row, keys: idKeys) ?? text(in: rawRow, keys: idKeys),
                  !id.isEmpty, id != "0", seen.insert(id).inserted else { continue }
            let name = text(in: row, keys: nameKeys) ?? text(in: rawRow, keys: nameKeys) ?? "QQ 歌单"
            let cover = text(in: row, keys: coverKeys) ?? text(in: rawRow, keys: coverKeys)
            playlists.append(AccountPlaylist(
                id: id, name: name,
                count: integer(in: row, keys: countKeys) ?? integer(in: rawRow, keys: countKeys) ?? 0,
                coverURL: cover?.replacingOccurrences(of: "http://", with: "https://")))
        }
    }

    private func legacyGET(_ urlString: String, query: [URLQueryItem], cookie: String) async throws -> [String: Any] {
        var components = URLComponents(string: urlString)!
        components.queryItems = query
        var request = URLRequest(url: components.url!)
        request.timeoutInterval = 20
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
        request.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        // Actor session (automatic cookie handling disabled) so the
        // Cookie header sent is exactly the caller's string; the shared
        // session could merge its own jar cookies into the header.
        let data: Data
        do {
            (data, _) = try await session.data(for: request)
        } catch {
            if Self.isCancellation(error) { throw CancellationError() }
            throw error
        }
        guard let root = Self.jsonObject(from: data) else {
            throw APIError.invalidResponse
        }
        return root
    }

    /// 关注的歌手列表。musicu `music.concern.RelationList/GetFollowSingerList`
    /// 为主，老 cgi `fcg_order_singer_getlist` 兜底。
    ///
    /// RelationList 是强登录校验模块：收藏专辑/歌单（FavRead）能容忍的
    /// comm 形态它一律回 code=1000（真机 2026-12-14 01:05：专辑/歌单
    /// code=0，歌手 app/web comm 与旧接口两变体全 1000）。对照参考实现
    /// （L-1124/QQMusicApi user.py get_follow_singers 与 Coda 的
    /// QQMusicCollectionTransport），本仓旧形态有四处偏差：comm 不是任何
    /// 一种参考形态（app 档 ct=20/cv=4747474 混搭、web 档 cv=0 且缺
    /// platform/chid/g_tk_new_20200303）、authst 取 qqmusic_key 优先而非
    /// musickey、旧接口 g_tk 用音乐凭证哈希而非 skey 哈希、响应列表键
    /// 是大写 `List`（项为 MID/Name）而旧解析只认小写键。下面按参考
    /// 形态逐档尝试（安卓全量→安卓翻登录类型→安卓精简→桌面→网页→
    /// 数字 HostUin→旧接口四变体），每档日志记 comm 形态、所发 cookie
    /// 键名、凭证来源键名、code/msg 全文与响应键名，全部失败时也能
    /// 定位到缺键、签名还是凭证被拒。
    func followedSingers(cookie: String) async throws -> [FollowedSinger] {
        let cred = try singerCredential(cookie: cookie)
        Self.collectionLog("QQ 关注歌手读取开始", detail: "route=musicu music.concern.RelationList/GetFollowSingerList attempts=android-full,android-flip,android-lite,desktop,web,android-uin,legacy")
        var summaries: [String] = []
        var sawEmptySuccess = false

        var euin: String? = nil
        do {
            euin = try await encryptedUIN(cookie: cookie, uin: cred.uin, gtk: cred.gtkMusic)
        } catch {
            if Self.isCancellation(error) { throw CancellationError() }
            Self.collectionLog("QQ 关注歌手加密标识缺失", detail: "\(error.localizedDescription)；musicu 改试数字 HostUin，旧接口照常", failed: true)
            summaries.append("euin:missing")
        }

        if cred.musicKey.isEmpty {
            Self.collectionLog("QQ 关注歌手跳过 musicu", detail: "缺少 musickey 系凭证（cookieKeys=\(cred.cookieKeys.joined(separator: ","))），直接试旧接口", failed: true)
            summaries.append("musicu:skip-no-musickey")
        } else {
            // Android full: QIMEI + GetSession session, the channel the
            // reference clients use for login-required modules.
            var fullDevice: SingerDevice? = nil
            do {
                fullDevice = try await readySingerDevice()
                Self.collectionLog("QQ 关注歌手设备会话就绪", detail: "qimei=\(fullDevice?.qimei36?.isEmpty == false ? "1" : "0") session=\(fullDevice?.sid?.isEmpty == false ? "1" : "0")")
            } catch {
                if Self.isCancellation(error) { throw CancellationError() }
                Self.collectionLog("QQ 关注歌手设备会话失败", detail: "\(error.localizedDescription)；安卓全量档跳过，继续精简档", failed: true)
                summaries.append("device:bootstrap-failed")
            }
            if let euin, let fullDevice {
                let first = try await singerMusicuAttempt(name: "android-full", comm: androidComm(cred: cred, device: fullDevice, loginType: cred.loginType),
                                                      cookieHeader: Self.minimalMusicCookie(fields: cred.fields, uin: cred.uin),
                                                      userAgent: "QQMusic 14090008(android 10)", referer: nil,
                                                      hostUin: euin, hostUinForm: "euin(len=\(euin.count))", cred: cred, loginType: cred.loginType)
                summaries.append("android-full:\(first.summary)")
                if let singers = first.singers {
                    if !singers.isEmpty { return singers }
                    sawEmptySuccess = true
                } else if first.code == 1000 {
                    let flipped = cred.loginType == 1 ? 2 : 1
                    let second = try await singerMusicuAttempt(name: "android-flip", comm: androidComm(cred: cred, device: fullDevice, loginType: flipped),
                                                           cookieHeader: Self.minimalMusicCookie(fields: cred.fields, uin: cred.uin),
                                                           userAgent: "QQMusic 14090008(android 10)", referer: nil,
                                                           hostUin: euin, hostUinForm: "euin(len=\(euin.count))", cred: cred, loginType: flipped)
                    summaries.append("android-flip:\(second.summary)")
                    if let singers = second.singers {
                        if !singers.isEmpty { return singers }
                        sawEmptySuccess = true
                    }
                }
            }
            if let euin {
                let lite = try await singerMusicuAttempt(name: "android-lite", comm: androidComm(cred: cred, device: nil, loginType: cred.loginType),
                                                     cookieHeader: Self.minimalMusicCookie(fields: cred.fields, uin: cred.uin),
                                                     userAgent: "QQMusic 14090008(android 10)", referer: nil,
                                                     hostUin: euin, hostUinForm: "euin(len=\(euin.count))", cred: cred, loginType: cred.loginType)
                summaries.append("android-lite:\(lite.summary)")
                if let singers = lite.singers {
                    if !singers.isEmpty { return singers }
                    sawEmptySuccess = true
                }
                let desktop = try await singerMusicuAttempt(name: "desktop", comm: Self.desktopComm(cred: cred),
                                                        cookieHeader: Self.minimalMusicCookie(fields: cred.fields, uin: cred.uin),
                                                        userAgent: "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36",
                                                        referer: "https://y.qq.com/",
                                                        hostUin: euin, hostUinForm: "euin(len=\(euin.count))", cred: cred, loginType: cred.loginType)
                summaries.append("desktop:\(desktop.summary)")
                if let singers = desktop.singers {
                    if !singers.isEmpty { return singers }
                    sawEmptySuccess = true
                }
                let web = try await singerMusicuAttempt(name: "web", comm: Self.webComm(cred: cred),
                                                    cookieHeader: Self.augmentedWebCookie(cookie: cookie, cred: cred),
                                                    userAgent: "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36",
                                                    referer: "https://y.qq.com/",
                                                    hostUin: euin, hostUinForm: "euin(len=\(euin.count))", cred: cred, loginType: cred.loginType)
                summaries.append("web:\(web.summary)")
                if let singers = web.singers {
                    if !singers.isEmpty { return singers }
                    sawEmptySuccess = true
                }
            }
            // Numeric HostUin on the strongest available Android comm.
            let numeric = try await singerMusicuAttempt(name: "android-uin", comm: androidComm(cred: cred, device: fullDevice, loginType: cred.loginType),
                                                    cookieHeader: Self.minimalMusicCookie(fields: cred.fields, uin: cred.uin),
                                                    userAgent: "QQMusic 14090008(android 10)", referer: nil,
                                                    hostUin: cred.uin, hostUinForm: "uin(len=\(cred.uin.count))", cred: cred, loginType: cred.loginType)
            summaries.append("android-uin:\(numeric.summary)")
            if let singers = numeric.singers {
                if !singers.isEmpty { return singers }
                sawEmptySuccess = true
            }
        }

        let legacy = try await legacySingerAttempts(cookie: cookie, cred: cred)
        summaries.append(contentsOf: legacy.summaries)
        if let singers = legacy.singers {
            if !singers.isEmpty { return singers }
            sawEmptySuccess = true
        }
        if sawEmptySuccess {
            Self.collectionLog("QQ 关注歌手读取完成", detail: "全部路线均 code=0 但列表为空，按未关注任何歌手处理 attempts=\(summaries.joined(separator: ";"))")
            return []
        }
        let hint = Self.singerFailureHint(cred: cred)
        Self.collectionLog("QQ 关注歌手全部路线失败", detail: "attempts=\(summaries.joined(separator: ";")) cookieKeys=\(cred.cookieKeys.joined(separator: ",")) missingWebKeys=\(cred.missingWebKeys.joined(separator: ",")) musicKeySource=\(cred.musicKeySource) gtkLegacySource=\(cred.gtkLegacySource) hint=\(hint)", failed: true)
        throw APIError.serverMessage("QQ 关注歌手读取失败（\(summaries.joined(separator: "；"))；\(hint)）")
    }

    private static func singerFailureHint(cred: SingerCredential) -> String {
        if cred.musicKey.isEmpty {
            return "登录态缺 musickey，请重新扫码或网页登录 QQ 音乐"
        }
        if cred.missingWebKeys.contains("p_skey"), cred.missingWebKeys.contains("skey") {
            return "安卓设备通道与网页通道均被拒且登录态缺 p_skey/skey，musickey 多半已失效，请重新登录 QQ 音乐后再试"
        }
        return "各形态均被官方拒绝（code 1000），多为 musickey 已失效，请重新登录 QQ 音乐后再试"
    }

    // MARK: 关注歌手凭证与请求形态

    private struct SingerCredential {
        let uin: String
        let musicKey: String
        let musicKeySource: String
        let loginType: Int
        let loginTypeSource: String
        let gtkMusic: Int
        let gtkLegacy: Int
        let gtkLegacySource: String
        let gtkPSkey: Int?
        let cookieKeys: [String]
        let missingWebKeys: [String]
        let fields: [String: String]
    }

    /// Credential split for the singer routes. `authst` and the musicu
    /// g_tk hash the musickey (reference order musickey → qqmusic_key →
    /// qm_keyst), while the legacy web cgi g_tk hashes the ptlogin skey
    /// (p_skey as fallback); hashing the music key for the legacy cgi is
    /// answered "not login" even with a valid session.
    private func singerCredential(cookie: String) throws -> SingerCredential {
        let auth = try collectionAuth(cookie: cookie)
        let fields = Self.cookieFields(cookie)
        var musicKey = ""
        var musicKeySource = "-"
        for key in ["musickey", "qqmusic_key", "qm_keyst", "music_key", "wxskey", "wx_skey"] {
            if let value = fields[key], !value.isEmpty {
                musicKey = value
                musicKeySource = key
                break
            }
        }
        var loginType = 2
        var loginTypeSource = "inferred"
        if let raw = fields["tmeLoginType"] ?? fields["music_login_type"], let value = Int(raw), (1...2).contains(value) {
            loginType = value
            loginTypeSource = fields["tmeLoginType"] != nil ? "tmeLoginType" : "music_login_type"
        } else if musicKey.hasPrefix("W_X") || fields["wxuin"] != nil {
            loginType = 1
        }
        let gtkMusic = musicKey.isEmpty ? 5381 : Self.hash5381(musicKey)
        var gtkLegacy = gtkMusic
        var gtkLegacySource = musicKeySource
        if let skey = fields["skey"], !skey.isEmpty {
            gtkLegacy = Self.hash5381(skey)
            gtkLegacySource = "skey"
        } else if let pskey = fields["p_skey"], !pskey.isEmpty {
            gtkLegacy = Self.hash5381(pskey)
            gtkLegacySource = "p_skey"
        }
        let gtkPSkey = fields["p_skey"].flatMap { $0.isEmpty ? nil : Self.hash5381($0) }
        let cookieKeys = fields.keys.sorted()
        let webKeys = ["uin", "p_uin", "p_skey", "skey", "pt4_token", "qm_keyst", "qqmusic_key", "musickey", "tmeLoginType"]
        let missingWebKeys = webKeys.filter { (fields[$0] ?? "").isEmpty }
        let cred = SingerCredential(uin: auth.uin, musicKey: musicKey, musicKeySource: musicKeySource,
                                    loginType: loginType, loginTypeSource: loginTypeSource,
                                    gtkMusic: gtkMusic, gtkLegacy: gtkLegacy, gtkLegacySource: gtkLegacySource,
                                    gtkPSkey: gtkPSkey, cookieKeys: cookieKeys, missingWebKeys: missingWebKeys,
                                    fields: fields)
        Self.collectionLog("QQ 收藏凭证", detail: "uinLen=\(cred.uin.count) cookieKeys=\(cookieKeys.joined(separator: ",")) missingWebKeys=\(missingWebKeys.joined(separator: ",")) musicKeySource=\(musicKeySource) loginType=\(loginType)(\(loginTypeSource)) gtkMusicSource=\(musicKeySource) gtkLegacySource=\(gtkLegacySource) hasSkey=\((fields["skey"] ?? "").isEmpty ? "0" : "1") hasPSkey=\(gtkPSkey != nil ? "1" : "0") hasRefresh=\(Self.credentialCompleteness(cookie: cookie).hasRefreshMaterial ? "1" : "0")")
        return cred
    }

    /// Stored cookie completed with the identity keys the web client
    /// always sends (qqmusic_uin, both music key names, tmeLoginType).
    /// Existing ptlogin keys (p_skey/skey/pt4_token/…) are preserved.
    private static func augmentedWebCookie(cookie: String, cred: SingerCredential) -> String {
        var fields = cred.fields
        if (fields["uin"] ?? "").isEmpty || fields["uin"] == "0" { fields["uin"] = cred.uin }
        if (fields["qqmusic_uin"] ?? "").isEmpty { fields["qqmusic_uin"] = cred.uin }
        if !cred.musicKey.isEmpty {
            if (fields["qm_keyst"] ?? "").isEmpty { fields["qm_keyst"] = cred.musicKey }
            if (fields["qqmusic_key"] ?? "").isEmpty { fields["qqmusic_key"] = cred.musicKey }
            if (fields["musickey"] ?? "").isEmpty { fields["musickey"] = cred.musicKey }
        }
        fields["tmeLoginType"] = String(cred.loginType)
        let order = ["uin", "qqmusic_uin", "p_uin", "wxuin", "wxopenid", "qm_keyst", "qqmusic_key", "musickey", "music_key", "p_skey", "skey", "pt4_token", "tmeLoginType"]
        var pairs = order.compactMap { key in fields[key].map { "\(key)=\($0)" } }
        let rest = fields.keys.filter { !order.contains($0) }.sorted()
        pairs.append(contentsOf: rest.compactMap { key in fields[key].map { "\(key)=\($0)" } })
        return pairs.joined(separator: "; ")
    }

    private func androidComm(cred: SingerCredential, device: SingerDevice?, loginType: Int) -> [String: Any] {
        var comm: [String: Any]
        if let device {
            comm = device.commFields
        } else {
            comm = [
                "ct": 11, "cv": 14090008, "v": 14090008, "chid": "10003505", "tmeAppID": "qqmusic",
                "QIMEI": "", "QIMEI36": "", "OpenUDID": Self.singerLiteGUID(), "udid": Self.singerLiteGUID(),
                "OpenUDID2": Self.singerLiteGUID(), "aid": Self.singerLiteAID(), "os_ver": "10",
                "phonetype": "MI 6", "devicelevel": "29", "newdevicelevel": "29",
                "rom": "xiaomi/iarim/sagit:10/eomam.200122.001/1234567:user/release-keys",
            ]
        }
        comm["qq"] = cred.uin
        comm["authst"] = cred.musicKey
        comm["tmeLoginType"] = loginType
        return comm
    }

    private static func desktopComm(cred: SingerCredential) -> [String: Any] {
        // Login-required modules validate comm.authst + tmeLoginType;
        // the bare desktop/web comms without them were guaranteed
        // code=1000 on RelationList regardless of the Cookie header.
        [
            "ct": 19, "cv": 2201, "chid": "0",
            "uin": Int(cred.uin).map { $0 as Any } ?? cred.uin, "g_tk": cred.gtkMusic,
            "guid": UUID().uuidString.replacingOccurrences(of: "-", with: "").uppercased(),
            "authst": cred.musicKey, "tmeLoginType": cred.loginType,
        ]
    }

    private static func webComm(cred: SingerCredential) -> [String: Any] {
        [
            "ct": 24, "cv": 4747474, "platform": "yqq.json", "chid": "0",
            "uin": Int(cred.uin).map { $0 as Any } ?? cred.uin, "g_tk": cred.gtkMusic, "g_tk_new_20200303": cred.gtkMusic,
            "authst": cred.musicKey, "tmeLoginType": cred.loginType,
        ]
    }

    private static func singerLiteGUID() -> String {
        let key = "echo.qq.singer-guid.v1"
        if let saved = UserDefaults.standard.string(forKey: key), !saved.isEmpty { return saved }
        let value = randomHex(32)
        UserDefaults.standard.set(value, forKey: key)
        return value
    }

    private static func singerLiteAID() -> String {
        let key = "echo.qq.singer-aid.v1"
        if let saved = UserDefaults.standard.string(forKey: key), !saved.isEmpty { return saved }
        let value = randomHex(16)
        UserDefaults.standard.set(value, forKey: key)
        return value
    }

    private static func randomHex(_ count: Int) -> String {
        let alphabet = Array("0123456789abcdef")
        return String((0..<count).map { _ in alphabet[Int.random(in: 0..<alphabet.count)] })
    }

    // MARK: 关注歌手 musicu 单档尝试

    private struct SingerAttemptResult {
        let singers: [FollowedSinger]?
        let code: Int
        let summary: String
    }

    private func singerMusicuAttempt(name: String, comm: [String: Any], cookieHeader: String,
                                     userAgent: String, referer: String?, hostUin: String, hostUinForm: String,
                                     cred: SingerCredential, loginType: Int) async throws -> SingerAttemptResult {
        let pageSize = 100
        var singers: [FollowedSinger] = []
        var seen: Set<String> = []
        var recognized = false
        let commKeys = comm.keys.sorted().joined(separator: ",")
        let ct = (comm["ct"] as? NSNumber)?.intValue ?? -1
        let cv = (comm["cv"] as? NSNumber)?.intValue ?? -1
        let hasAuthst = comm["authst"] != nil
        for page in 0..<10 {
            let outcome: SingerCallOutcome
            do {
                outcome = try await singerMusicuCall(comm: comm, cookieHeader: cookieHeader,
                                                     userAgent: userAgent, referer: referer,
                                                     hostUin: hostUin, from: page * pageSize, size: pageSize)
            } catch {
                if Self.isCancellation(error) { throw CancellationError() }
                Self.collectionLog("QQ 关注歌手(musicu)", detail: "attempt=\(name) comm=ct\(ct)/cv\(cv) commKeys=\(commKeys) authstKey=\(hasAuthst ? cred.musicKeySource : "-") loginType=\(loginType)(\(loginType == cred.loginType ? cred.loginTypeSource : "flipped")) hostUinForm=\(hostUinForm) sentCookieKeys=\(Self.cookieKeyList(cookieHeader)) page=\(page + 1) transportError=\(error.localizedDescription)", failed: true)
                return SingerAttemptResult(singers: nil, code: -1, summary: "transport")
            }
            let rows = Self.collectionRows(in: outcome.data, keys: ["List", "list", "users", "v_users", "v_list", "userlist", "singers", "v_singer", "follow_list", "singer_list", "v_singer_list"])
            if outcome.code == 0, Self.hasSingerListKey(outcome.data) { recognized = true }
            let before = singers.count
            if outcome.code == 0 { Self.parseSingerRows(rows, into: &singers, seen: &seen) }
            let total = Self.collectionTotal(in: outcome.data, keys: ["totalnum", "Total", "TotalNum"])
            let hasMore = Self.collectionHasMore(in: outcome.data)
            Self.collectionLog("QQ 关注歌手(musicu)", detail: "attempt=\(name) comm=ct\(ct)/cv\(cv) commKeys=\(commKeys) authstKey=\(hasAuthst ? cred.musicKeySource : "-") loginType=\(loginType)(\(loginType == cred.loginType ? cred.loginTypeSource : "flipped")) hostUinForm=\(hostUinForm) sentCookieKeys=\(Self.cookieKeyList(cookieHeader)) http=\(outcome.http) code=\(outcome.code) msg=\(outcome.message) subcode=\(outcome.subcode) page=\(page + 1) rows=\(rows.count) parsed=\(singers.count) total=\(total.map(String.init) ?? "-") hasmore=\(hasMore.map { $0 ? "1" : "0" } ?? "-") firstKeys=\(Self.firstRowKeys(rows)) rootKeys=\(outcome.rootKeys) dataKeys=\(outcome.dataKeys)", failed: outcome.code != 0)
            guard outcome.code == 0 else {
                return SingerAttemptResult(singers: nil, code: outcome.code, summary: "code\(outcome.code)")
            }
            if rows.isEmpty || rows.count < pageSize || singers.count == before { break }
            if let total, singers.count >= total { break }
            if hasMore == false { break }
        }
        if recognized {
            return SingerAttemptResult(singers: singers, code: 0, summary: "ok\(singers.count)")
        }
        Self.collectionLog("QQ 关注歌手(musicu) 响应形状未识别", detail: "attempt=\(name) hostUinForm=\(hostUinForm) code=0 但无已知列表键，继续下一档", failed: true)
        return SingerAttemptResult(singers: nil, code: 0, summary: "shape")
    }

    private static func hasSingerListKey(_ data: [String: Any]) -> Bool {
        let keys = ["List", "list", "users", "v_users", "v_list", "userlist", "singers", "v_singer", "follow_list", "singer_list", "v_singer_list"]
        if keys.contains(where: { data[$0] is [Any] }) { return true }
        if let nested = data["data"] as? [String: Any] {
            return keys.contains { nested[$0] is [Any] }
        }
        return false
    }

    private struct SingerCallOutcome {
        let code: Int
        let message: String
        let subcode: String
        let data: [String: Any]
        let rootKeys: String
        let dataKeys: String
        let http: Int
    }

    private func singerMusicuCall(comm: [String: Any], cookieHeader: String, userAgent: String,
                                  referer: String?, hostUin: String, from: Int, size: Int) async throws -> SingerCallOutcome {
        try await musicuRPC(comm: comm, cookieHeader: cookieHeader, userAgent: userAgent, referer: referer,
                            module: "music.concern.RelationList", method: "GetFollowSingerList",
                            param: ["HostUin": hostUin, "From": from, "Size": size])
    }

    /// One musicu RPC with caller-built comm/cookie/UA, returning the
    /// module code, message and response key names for attempt logs.
    private func musicuRPC(comm: [String: Any], cookieHeader: String, userAgent: String,
                           referer: String?, module: String, method: String,
                           param: [String: Any]) async throws -> SingerCallOutcome {
        let payload: [String: Any] = [
            "comm": comm,
            "req_0": ["module": module, "method": method, "param": param],
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else {
            throw APIError.invalidResponse
        }
        var request = URLRequest(url: URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if let referer {
            request.setValue(referer, forHTTPHeaderField: "Referer")
            request.setValue("https://y.qq.com", forHTTPHeaderField: "Origin")
        }
        let (data, response) = try await session.data(for: request)
        let http = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard let root = Self.jsonObject(from: data), let req = root["req_0"] as? [String: Any] else {
            return SingerCallOutcome(code: -2, message: "响应无法解析", subcode: "-", data: [:],
                                     rootKeys: "-", dataKeys: "-", http: http)
        }
        let code = Self.integer(in: req, keys: ["code"]) ?? Self.integer(in: root, keys: ["code"]) ?? -1
        let payloadData = (req["data"] as? [String: Any]) ?? [:]
        let message = Self.text(in: req, keys: ["msg", "message"]) ?? Self.text(in: payloadData, keys: ["msg", "message"])
            ?? Self.text(in: root, keys: ["msg", "message"]) ?? ""
        let subcode = Self.text(in: req, keys: ["subcode"]) ?? Self.text(in: root, keys: ["subcode"]) ?? "-"
        return SingerCallOutcome(code: code, message: message, subcode: subcode, data: payloadData,
                                 rootKeys: root.keys.sorted().joined(separator: ","),
                                 dataKeys: payloadData.keys.sorted().joined(separator: ","), http: http)
    }

    // MARK: 关注歌手旧接口尝试

    private struct LegacySingerVariant {
        let name: String
        let host: String
        let gtk: Int
        let gtkSource: String
        let hostUin: String
        let needNewCode: String
        let web: Bool
        let cookie: String
        let referer: String
    }

    private func legacySingerAttempts(cookie: String, cred: SingerCredential) async throws -> (singers: [FollowedSinger]?, summaries: [String]) {
        let webCookie = Self.augmentedWebCookie(cookie: cookie, cred: cred)
        let minimalCookie = Self.minimalMusicCookie(fields: cred.fields, uin: cred.uin)
        let variants: [LegacySingerVariant] = [
            LegacySingerVariant(name: "web-skey", host: "c.y.qq.com", gtk: cred.gtkLegacy, gtkSource: cred.gtkLegacySource,
                    hostUin: "0", needNewCode: "1", web: true, cookie: webCookie, referer: "https://y.qq.com/n/yqq/singer"),
            LegacySingerVariant(name: "web-pskey", host: "c.y.qq.com", gtk: cred.gtkPSkey ?? cred.gtkLegacy,
                    gtkSource: cred.gtkPSkey != nil ? "p_skey" : cred.gtkLegacySource,
                    hostUin: cred.uin, needNewCode: "1", web: true, cookie: webCookie, referer: "https://y.qq.com/n/yqq/singer"),
            LegacySingerVariant(name: "minimal-music", host: "c.y.qq.com", gtk: cred.gtkMusic, gtkSource: cred.musicKeySource,
                    hostUin: "0", needNewCode: "0", web: false, cookie: minimalCookie, referer: "https://y.qq.com/"),
            LegacySingerVariant(name: "c6-web-skey", host: "c6.y.qq.com", gtk: cred.gtkLegacy, gtkSource: cred.gtkLegacySource,
                    hostUin: "0", needNewCode: "1", web: true, cookie: webCookie, referer: "https://y.qq.com/n/yqq/singer"),
        ]
        var summaries: [String] = []
        var sawEmptySuccess = false
        for variant in variants {
            let result = try await legacySingerVariant(variant: variant, cred: cred)
            summaries.append("\(variant.name):\(result.summary)")
            if let singers = result.singers {
                if !singers.isEmpty { return (singers, summaries) }
                sawEmptySuccess = true
            }
        }
        return (sawEmptySuccess ? [] : nil, summaries)
    }

    private func legacySingerVariant(variant: LegacySingerVariant,
                                     cred: SingerCredential) async throws -> SingerAttemptResult {
        var singers: [FollowedSinger] = []
        var seen: Set<String> = []
        for page in 1...4 {
            var query: [URLQueryItem] = [
                URLQueryItem(name: "utf8", value: "1"),
                URLQueryItem(name: "page", value: String(page)),
                URLQueryItem(name: "perpage", value: "50"),
                URLQueryItem(name: "uin", value: cred.uin),
                URLQueryItem(name: "loginUin", value: cred.uin),
                URLQueryItem(name: "hostUin", value: variant.hostUin),
                URLQueryItem(name: "g_tk", value: String(variant.gtk)),
                URLQueryItem(name: "g_tk_new_20200303", value: String(cred.gtkMusic)),
                URLQueryItem(name: "format", value: "json"),
                URLQueryItem(name: "inCharset", value: "utf8"),
                URLQueryItem(name: "outCharset", value: "utf-8"),
                URLQueryItem(name: "notice", value: "0"),
                URLQueryItem(name: "platform", value: "yqq.json"),
                URLQueryItem(name: "needNewCode", value: variant.needNewCode),
            ]
            if variant.web {
                query.append(URLQueryItem(name: "ct", value: "24"))
                query.append(URLQueryItem(name: "cv", value: "4747474"))
            }
            let root: [String: Any]
            let http: Int
            do {
                let fetched = try await singerLegacyGET("https://\(variant.host)/rsc/fcgi-bin/fcg_order_singer_getlist.fcg",
                                                        query: query, cookie: variant.cookie, referer: variant.referer)
                root = fetched.root
                http = fetched.http
            } catch {
                if Self.isCancellation(error) { throw CancellationError() }
                Self.collectionLog("QQ 关注歌手(旧接口)", detail: "attempt=\(variant.name) host=\(variant.host) gtkKey=\(variant.gtkSource) gtkNewKey=\(cred.musicKeySource) hostUinForm=\(variant.hostUin == "0" ? "0" : "uin(len=\(cred.uin.count))") sentCookieKeys=\(Self.cookieKeyList(variant.cookie)) page=\(page) transportError=\(error.localizedDescription)", failed: true)
                return SingerAttemptResult(singers: nil, code: -1, summary: "transport")
            }
            let code = Self.integer(in: root, keys: ["code"]) ?? -1
            let data = root["data"] as? [String: Any] ?? root
            let rows = Self.collectionRows(in: data, keys: ["list", "List", "users", "singers", "v_list", "singerlist", "singer_list"])
            let message = Self.text(in: root, keys: ["msg", "message"]) ?? Self.text(in: data, keys: ["msg", "message"]) ?? ""
            let subcode = Self.text(in: root, keys: ["subcode"]) ?? Self.text(in: data, keys: ["subcode"]) ?? "-"
            Self.collectionLog("QQ 关注歌手(旧接口)", detail: "attempt=\(variant.name) host=\(variant.host) gtkKey=\(variant.gtkSource) gtkNewKey=\(cred.musicKeySource) hostUinForm=\(variant.hostUin == "0" ? "0" : "uin(len=\(cred.uin.count))") sentCookieKeys=\(Self.cookieKeyList(variant.cookie)) http=\(http) code=\(code) msg=\(message) subcode=\(subcode) page=\(page) rows=\(rows.count) firstKeys=\(Self.firstRowKeys(rows)) rootKeys=\(root.keys.sorted().joined(separator: ",")) dataKeys=\(data.keys.sorted().joined(separator: ","))", failed: code != 0)
            guard code == 0 else {
                return SingerAttemptResult(singers: nil, code: code, summary: "code\(code)")
            }
            Self.parseSingerRows(rows, into: &singers, seen: &seen)
            let total = Self.collectionTotal(in: data, keys: ["num", "totalnum", "Total"]) ?? Self.collectionTotal(in: root, keys: ["num"]) ?? singers.count
            if rows.count < 50 || singers.count >= total { break }
        }
        return SingerAttemptResult(singers: singers, code: 0, summary: "ok\(singers.count)")
    }

    /// Legacy cgi GET on the actor session (automatic cookie handling
    /// disabled), so the Cookie header sent is exactly the caller's
    /// string. The shared session used before could merge its own jar
    /// cookies into the header and blur which login state was sent.
    private func singerLegacyGET(_ urlString: String, query: [URLQueryItem], cookie: String,
                                 referer: String) async throws -> (root: [String: Any], http: Int) {
        var components = URLComponents(string: urlString)!
        components.queryItems = query
        var request = URLRequest(url: components.url!)
        request.timeoutInterval = 20
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
        request.setValue(referer, forHTTPHeaderField: "Referer")
        request.setValue("https://y.qq.com", forHTTPHeaderField: "Origin")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            if Self.isCancellation(error) { throw CancellationError() }
            throw error
        }
        let http = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard let root = Self.jsonObject(from: data) else {
            throw APIError.invalidResponse
        }
        return (root, http)
    }

    // MARK: 安卓设备会话（QIMEI + GetSession）

    private struct SingerDevice: Codable {
        let openID: String
        let androidID: String
        let fingerprint: String
        let imei: String
        let kernel: String
        var qimei: String?
        var qimei36: String?
        var qimeiExpiry: Date?
        var uid: String?
        var sid: String?

        init() {
            openID = QQMusicAPI.randomHex(32)
            androidID = QQMusicAPI.randomHex(16)
            fingerprint = "xiaomi/iarim/sagit:10/eomam.200122.001/\(Int.random(in: 1_000_000...9_999_999)):user/release-keys"
            let digits = (0..<14).map { _ in Int.random(in: 0...9) }
            let sum = digits.enumerated().reduce(0) { total, entry in
                let value = entry.offset.isMultiple(of: 2) ? entry.element : entry.element * 2
                return total + (value > 9 ? value - 9 : value)
            }
            imei = (digits + [(10 - sum % 10) % 10]).map(String.init).joined()
            kernel = "Linux 5.4.0-54-generic-\(QQMusicAPI.randomHex(8)) (android-build@google.com)"
        }

        var commFields: [String: Any] {
            var fields: [String: Any] = [
                "ct": 11, "cv": 14090008, "v": 14090008, "chid": "10003505", "tmeAppID": "qqmusic",
                "QIMEI": qimei ?? "", "QIMEI36": qimei36 ?? "", "OpenUDID": openID,
                "udid": openID, "OpenUDID2": openID, "aid": androidID, "os_ver": "10",
                "phonetype": "MI 6", "devicelevel": "29", "newdevicelevel": "29", "rom": fingerprint,
            ]
            if let uid { fields["uid"] = uid }
            if let sid { fields["sid"] = sid }
            return fields
        }
    }

    private func readySingerDevice() async throws -> SingerDevice {
        if let singerDeviceBootstrap { return try await singerDeviceBootstrap.value }
        if let singerDevice, let expiry = singerDevice.qimeiExpiry, expiry > Date(), singerDevice.sid != nil {
            return singerDevice
        }
        // Negative cache: a failed bootstrap (e.g. QIMEI proxy outage)
        // is retried at most once per cooldown instead of on every
        // collection section of every load.
        if let failure = singerDeviceFailure, Date().timeIntervalSince(failure.at) < 300 {
            throw APIError.serverMessage(failure.message)
        }
        var device = singerDevice ?? Self.loadSingerDevice() ?? SingerDevice()
        Self.saveSingerDevice(device)
        let session = self.session
        let task = Task { [session, device] in
            var device = device
            if (device.qimeiExpiry ?? .distantPast) <= Date() {
                do {
                    try await Self.fetchSingerQIMEI(session: session, device: &device, at: Date())
                } catch let error as SingerQimeiClockError {
                    try await Self.fetchSingerQIMEI(session: session, device: &device, at: error.serverTime)
                }
            }
            let data = try await Self.singerSessionRPC(session: session, device: device,
                                                       module: "music.getSession.session", method: "GetSession",
                                                       param: ["uid": device.uid ?? "", "vkey": 0, "caller": 0])
            let info = data["session"] as? [String: Any]
            guard let uid = Self.identifierText(info?["uid"]), let sid = Self.identifierText(info?["sid"]) else {
                throw APIError.serverMessage("QQ 音乐设备会话响应缺少 uid/sid")
            }
            device.uid = uid
            device.sid = sid
            return device
        }
        singerDeviceBootstrap = task
        defer { singerDeviceBootstrap = nil }
        do {
            let ready = try await task.value
            singerDevice = ready
            singerDeviceFailure = nil
            Self.saveSingerDevice(ready)
            return ready
        } catch {
            if Self.isCancellation(error) { throw CancellationError() }
            singerDeviceFailure = (error.localizedDescription, Date())
            throw error
        }
    }

    private static func loadSingerDevice() -> SingerDevice? {
        guard let data = UserDefaults.standard.data(forKey: "echo.qq.singer-device.v1") else { return nil }
        return try? JSONDecoder().decode(SingerDevice.self, from: data)
    }

    private static func saveSingerDevice(_ device: SingerDevice) {
        UserDefaults.standard.set(try? JSONEncoder().encode(device), forKey: "echo.qq.singer-device.v1")
    }

    private static func singerSessionRPC(session: URLSession, device: SingerDevice, module: String,
                                         method: String, param: [String: Any]) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg")!, timeoutInterval: 25)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("QQMusic 14090008(android 10)", forHTTPHeaderField: "User-Agent")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "comm": device.commFields, "req_0": ["module": module, "method": method, "param": param],
        ])
        let bytes: Data
        let response: URLResponse
        do {
            (bytes, response) = try await session.data(for: request)
        } catch {
            if isCancellation(error) { throw CancellationError() }
            throw error
        }
        guard let status = (response as? HTTPURLResponse)?.statusCode, (200..<300).contains(status) else {
            throw APIError.serverMessage("QQ 音乐设备会话 HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1)")
        }
        guard let root = jsonObject(from: bytes) ?? jsonObject(from: Data(String(decoding: bytes, as: UTF8.self).utf8)),
              let block = root["req_0"] as? [String: Any] else {
            throw APIError.serverMessage("QQ 音乐设备会话响应无法解析")
        }
        let rootCode = integer(in: root, keys: ["code"]) ?? 0
        let blockCode = integer(in: block, keys: ["code"]) ?? -1
        guard rootCode == 0, blockCode == 0, let data = block["data"] as? [String: Any] else {
            throw APIError.serverMessage("QQ 音乐设备会话失败（code \(blockCode)）")
        }
        return data
    }

    private struct SingerQimeiClockError: Error { let serverTime: Date }

    /// QIMEI bootstrap for the Android channel, ported from the Coda
    /// collection transport (itself adapted from yakult-green-tea/
    /// qq-music-api, MIT). The RSA key and sign salts are the published
    /// protocol constants of that bootstrap endpoint.
    private static func fetchSingerQIMEI(session: URLSession, device: inout SingerDevice, at date: Date) async throws {
        let timestamp = Int(date.timeIntervalSince1970)
        let appKey = "0AND0HD6FE4HY80F"
        let key = randomHex(16)
        let nonce = randomHex(16)
        let extra = "{\"appKey\":\"\(appKey)\"}"
        let utc = ISO8601DateFormatter()
        let month = String(utc.string(from: date).prefix(7))
        let beaconDate = "\(month)-01\(Int.random(in: 100_000...999_999)).\(Int.random(in: 100_000_000...999_999_999))"
        let dated: Set = [1, 2, 13, 14, 17, 18, 21, 22, 25, 26, 29, 30, 33, 34, 37, 38]
        let beacon = (1...40).map { index -> String in
            let value: String
            switch index {
            case 3: value = "0000000000000000"
            case 4: value = randomHex(16).replacingOccurrences(of: "0", with: "1")
            case _ where dated.contains(index): value = beaconDate
            default: value = String(Int.random(in: 0..<10_000))
            }
            return "k\(index):\(value);"
        }.joined()
        let uptime = utc.string(from: date.addingTimeInterval(-Double.random(in: 0...14_400)))
            .replacingOccurrences(of: "T", with: " ").prefix(19)
        let reserved = try JSONSerialization.data(withJSONObject: [
            "harmony": "0", "clone": "0", "containe": "", "oz": "UhYmelwouA+V2nPWbOvLTgN2/m8jwGB+yUB5v9tysQg=",
            "oo": "Xecjt+9S1+f8Pz2VLSxgpw==", "kelong": "0", "uptimes": String(uptime), "multiUser": "0",
            "bod": "Xiaomi", "dv": "sagit", "firstLevel": "", "manufact": "Xiaomi", "name": "MI 6",
            "host": "se.infra", "kernel": device.kernel,
        ])
        let payload = try JSONSerialization.data(withJSONObject: [
            "androidId": device.androidID, "platformId": 1, "appKey": appKey, "appVersion": "14.9.0.8",
            "beaconIdSrc": beacon, "brand": "Xiaomi", "channelId": "10003505", "cid": "", "imei": device.imei,
            "imsi": "", "mac": "", "model": "MI 6", "networkType": "unknown", "oaid": "",
            "osVersion": "Android 10,level 29", "qimei": "", "qimei36": "", "sdkVersion": "1.2.13.6",
            "targetSdkVersion": "33", "audit": "", "userId": "{}", "packageId": "com.tencent.qqmusic",
            "deviceType": "Phone", "sdkName": "", "reserved": String(decoding: reserved, as: UTF8.self),
        ])
        let wrappedKey = try encryptSingerKey(Data(key.utf8)).base64EncodedString()
        let params = try encryptSingerPayload(payload, key: Data(key.utf8)).base64EncodedString()
        var request = URLRequest(url: URL(string: "https://api.tencentmusic.com/tme/trpc/proxy")!, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("GetQimei", forHTTPHeaderField: "method")
        request.setValue("trpc.tme_datasvr.qimeiproxy.QimeiProxy", forHTTPHeaderField: "service")
        request.setValue("qimei_qq_android", forHTTPHeaderField: "appid")
        request.setValue(md5Hex("qimei_qq_androidpzAuCmaFAaFaHrdakPjLIEqKrGnSOOvH" + String(timestamp)), forHTTPHeaderField: "sign")
        request.setValue("QQMusic", forHTTPHeaderField: "User-Agent")
        request.setValue(String(timestamp), forHTTPHeaderField: "timestamp")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "app": 0, "os": 1, "qimeiParams": [
                "key": wrappedKey, "params": params, "time": String(timestamp), "nonce": nonce,
                "sign": md5Hex(wrappedKey + params + String(timestamp * 1000) + nonce + "ZdJqM15EeO2zWc08" + extra),
                "extra": extra,
            ],
        ])
        let (bytes, response) = try await session.data(for: request)
        let http = response as? HTTPURLResponse
        let outer = jsonObject(from: bytes)
        // The proxy wraps the QIMEI payload as a JSON *string* in
        // outer.data ({"code":0,"data":"{\"code\":0,\"data\":{...}}"}).
        // Casting it straight to a dictionary always failed, so the
        // bootstrap reported 设备验证失败（0） even on HTTP 200 success
        // and the Android channel never obtained uid/sid.
        let inner = jsonDictionary(outer?["data"])
        let data = jsonDictionary(inner?["data"]) ?? inner
        guard http?.statusCode == 200, let q16 = identifierText(data?["q16"]), let q36 = identifierText(data?["q36"]) else {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss z"
            if let header = http?.value(forHTTPHeaderField: "Date"), let serverTime = formatter.date(from: header),
               abs(serverTime.timeIntervalSince(date)) > 300 {
                throw SingerQimeiClockError(serverTime: serverTime)
            }
            let code = identifierText(inner?["code"]) ?? identifierText(outer?["code"]) ?? String(http?.statusCode ?? 0)
            collectionLog("QQ 设备验证(QIMEI)失败", detail: "http=\(http?.statusCode ?? -1) outerKeys=\((outer ?? [:]).keys.sorted().joined(separator: ",")) innerKeys=\((inner ?? [:]).keys.sorted().joined(separator: ",")) dataKeys=\((data ?? [:]).keys.sorted().joined(separator: ",")) code=\(code)", failed: true)
            throw APIError.serverMessage("QQ 音乐设备验证失败（\(code)）")
        }
        collectionLog("QQ 设备验证(QIMEI)成功", detail: "q16=len\(q16.count) q36=len\(q36.count)")
        device.qimei = q16
        device.qimei36 = q36
        device.qimeiExpiry = Date().addingTimeInterval(86_400)
    }

    private static func encryptSingerKey(_ key: Data) throws -> Data {
        // PKCS#1 DER form of the upstream bootstrap public key.
        let der = Data(base64Encoded: "MIGJAoGBAMQjGDCi61/CgnFwZB552A/sUb2poi5LSrN9HyBaSuRNkozaJYefZqNCkFFmMxKhJ/r4oka9qvY5GEF+kNfJW1kIqmotD4UuSmdwKUpUisHC/o8fJS+4JvSshquaAOfOR9ACpW58S1HriJrMYMpq28n3LoH00xsd10ZIBSZFMKsdAgMBAAE=")!
        let attributes: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA, kSecAttrKeyClass as String: kSecAttrKeyClassPublic]
        guard let publicKey = SecKeyCreateWithData(der as CFData, attributes as CFDictionary, nil),
              let wrapped = SecKeyCreateEncryptedData(publicKey, .rsaEncryptionPKCS1, key as CFData, nil) else {
            throw APIError.serverMessage("QQ 音乐设备密钥加密失败")
        }
        return wrapped as Data
    }

    private static func encryptSingerPayload(_ payload: Data, key: Data) throws -> Data {
        var encrypted = Data(count: payload.count + kCCBlockSizeAES128)
        var length = 0
        let status = encrypted.withUnsafeMutableBytes { output in
            key.withUnsafeBytes { material in
                payload.withUnsafeBytes { input in
                    CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                            material.baseAddress, key.count, material.baseAddress, input.baseAddress, payload.count,
                            output.baseAddress, output.count, &length)
                }
            }
        }
        guard status == kCCSuccess else { throw APIError.serverMessage("QQ 音乐设备请求加密失败") }
        return encrypted.prefix(length)
    }

    private static func md5Hex(_ value: String) -> String {
        Insecure.MD5.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func identifierText(_ value: Any?) -> String? {
        let text = (value as? String) ?? (value as? NSNumber)?.stringValue ?? ""
        return text.isEmpty ? nil : text
    }

    /// Dictionary from a value that may itself be a JSON string (the
    /// QIMEI proxy double-wraps its payload this way).
    private static func jsonDictionary(_ value: Any?) -> [String: Any]? {
        if let dictionary = value as? [String: Any] { return dictionary }
        if let text = value as? String, let data = text.data(using: .utf8) {
            return jsonObject(from: data)
        }
        return nil
    }

    /// 关注 / 取消关注歌手。主路线是网页端同款的
    /// `Concern.ConcernSystemServer/cgi_concern_user_v2`（u6 musics.fcg
    /// ag-1 信封，Coda 同款实现）：它用 musickey 会话即可写，不依赖
    /// ptlogin skey。老 cgi `fcg_order_singer_add/del` 只作兜底——它
    /// 校验 skey 会话，musickey-only 登录态一律回 not login。
    /// 写后由服务层用 musicu 关注列表回读确认。
    func setSingerFollowed(mid: String, followed: Bool, cookie: String) async throws {
        let cred = try singerCredential(cookie: cookie)
        do {
            try await webConcernWrite(mid: mid, followed: followed, cookie: cookie, cred: cred)
            return
        } catch {
            if Self.isCancellation(error) { throw CancellationError() }
            Self.collectionLog(followed ? "QQ 关注歌手(Concern)失败，转旧接口" : "QQ 取消关注歌手(Concern)失败，转旧接口", detail: error.localizedDescription, failed: true)
        }
        // Same legacy signing split as the read path: g_tk hashes the
        // ptlogin skey, g_tk_new_20200303 the musickey.
        let path = followed ? "fcg_order_singer_add.fcg" : "fcg_order_singer_del.fcg"
        let webCookie = Self.augmentedWebCookie(cookie: cookie, cred: cred)
        let root = try await legacyGET(
            "https://c.y.qq.com/rsc/fcgi-bin/\(path)",
            query: [
                URLQueryItem(name: "g_tk", value: String(cred.gtkLegacy)),
                URLQueryItem(name: "g_tk_new_20200303", value: String(cred.gtkMusic)),
                URLQueryItem(name: "format", value: "json"),
                URLQueryItem(name: "inCharset", value: "utf8"),
                URLQueryItem(name: "outCharset", value: "utf-8"),
                URLQueryItem(name: "notice", value: "0"),
                URLQueryItem(name: "platform", value: "yqq.json"),
                URLQueryItem(name: "needNewCode", value: "1"),
                URLQueryItem(name: "ct", value: "24"),
                URLQueryItem(name: "cv", value: "4747474"),
                URLQueryItem(name: "loginUin", value: cred.uin),
                URLQueryItem(name: "hostUin", value: "0"),
                URLQueryItem(name: "uin", value: cred.uin),
                URLQueryItem(name: "singermid", value: mid),
            ],
            cookie: webCookie)
        let code = Self.integer(in: root, keys: ["code"]) ?? -1
        let message = Self.text(in: root, keys: ["msg", "message"]) ?? ""
        let subcode = Self.text(in: root, keys: ["subcode"]) ?? "-"
        Self.collectionLog(followed ? "QQ 关注歌手(旧接口)" : "QQ 取消关注歌手(旧接口)", detail: "interface=\(path) gtkKey=\(cred.gtkLegacySource) gtkNewKey=\(cred.musicKeySource) sentCookieKeys=\(Self.cookieKeyList(webCookie)) code=\(code) msg=\(message) subcode=\(subcode) rootKeys=\(root.keys.sorted().joined(separator: ","))", failed: code != 0)
        if code == 1000 { throw APIError.unavailable }
        guard code == 0 else {
            throw APIError.serverMessage(followed ? "QQ 关注歌手失败（code \(code)）" : "QQ 取消关注失败（code \(code)）")
        }
    }

    // MARK: 关注歌手 Concern 写通道（网页端同款）

    /// Follow/unfollow through `Concern.ConcernSystemServer` on the
    /// u6 musics.fcg ag-1 envelope — the write path y.qq.com itself
    /// uses, ported from Coda's QQMusicCollectionTransport. It
    /// authenticates with the musickey session (g_tk_new hashes the
    /// musickey; g_tk hashes skey when present, else the musickey),
    /// so it works for web/QR logins that carry no p_skey/skey.
    private func webConcernWrite(mid: String, followed: Bool, cookie: String, cred: SingerCredential) async throws {
        let data = try await webArtistCall(
            method: "cgi_concern_user_v2",
            param: ["opertype": followed ? 0 : 1, "source": 0,
                    "userinfo": ["userid": mid, "usertype": 1], "encrypt_singerid": 1],
            cookie: cookie, cred: cred)
        Self.collectionLog(followed ? "QQ 关注歌手(Concern)" : "QQ 取消关注歌手(Concern)",
                           detail: "interface=Concern.ConcernSystemServer/cgi_concern_user_v2 opertype=\(followed ? 0 : 1) dataKeys=\(data.keys.sorted().joined(separator: ",")) \(Self.credentialCompleteness(cookie: cookie).logDetail)")
    }

    /// One ConcernSystemServer call over the website's zzc/ag-1
    /// envelope: AES-GCM body, SHA-1-derived zzc signature, XOR-masked
    /// response. The transport key/masks are the published protocol
    /// constants of that endpoint (same constants as Coda's port of
    /// yakult-green-tea/qq-music-api, MIT).
    private func webArtistCall(method: String, param: [String: Any],
                               cookie: String, cred: SingerCredential) async throws -> [String: Any] {
        let owner: Any = cred.uin.count < 14 ? (Int(cred.uin) ?? 0) as Any : cred.uin
        let comm: [String: Any] = [
            "cv": 4747474, "ct": 24, "format": "json", "inCharset": "utf-8", "outCharset": "utf-8",
            "notice": 0, "platform": "yqq.json", "needNewCode": 1, "uin": owner,
            "g_tk": cred.gtkLegacy, "g_tk_new_20200303": cred.gtkMusic,
        ]
        let body = try JSONSerialization.data(withJSONObject: [
            "comm": comm, "req_0": ["module": "Concern.ConcernSystemServer", "method": method, "param": param],
        ])
        let key = SymmetricKey(data: Data([189, 48, 95, 16, 208, 255, 116, 182, 239, 84, 218, 184, 53, 181, 225, 207]))
        let sealed = try AES.GCM.seal(body, using: key)
        guard let ciphertext = sealed.combined else { throw APIError.invalidResponse }
        var components = URLComponents(string: "https://u6.y.qq.com/cgi-bin/musics.fcg")!
        components.queryItems = [
            URLQueryItem(name: "_", value: String(Int(Date().timeIntervalSince1970 * 1000))),
            URLQueryItem(name: "encoding", value: "ag-1"),
            URLQueryItem(name: "sign", value: Self.webSignature(body)),
        ]
        var request = URLRequest(url: components.url!, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("text/plain", forHTTPHeaderField: "Content-Type")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
        request.setValue("https://y.qq.com", forHTTPHeaderField: "Origin")
        request.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36", forHTTPHeaderField: "User-Agent")
        request.setValue(Self.augmentedWebCookie(cookie: cookie, cred: cred), forHTTPHeaderField: "Cookie")
        request.httpBody = ciphertext.base64EncodedData()
        try Task.checkCancellation()
        let bytes: Data
        let response: URLResponse
        do {
            (bytes, response) = try await session.data(for: request)
        } catch {
            if Self.isCancellation(error) { throw CancellationError() }
            throw error
        }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw APIError.serverMessage("QQ 关注歌手失败（Concern HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1)）")
        }
        let mask: [UInt8] = [122, 63, 140, 29, 94, 155, 47, 10, 108, 77, 126, 139, 31, 58, 92, 157, 14, 43, 111, 74, 129]
        let decoded = Data(bytes.enumerated().map { $0.element ^ mask[$0.offset % mask.count] })
        guard let root = Self.jsonObject(from: decoded) ?? Self.jsonObject(from: Data(String(decoding: decoded, as: UTF8.self).utf8)),
              let block = root["req_0"] as? [String: Any] else {
            throw APIError.invalidResponse
        }
        let rootCode = Self.integer(in: root, keys: ["code"]) ?? 0
        let blockCode = Self.integer(in: block, keys: ["code"]) ?? -1
        let data = (block["data"] as? [String: Any]) ?? [:]
        Self.collectionLog("QQ 关注歌手(Concern)响应", detail: "method=\(method) http=\(http.statusCode) rootCode=\(rootCode) code=\(blockCode) dataKeys=\(data.keys.sorted().joined(separator: ","))", failed: blockCode != 0)
        if blockCode == 1000 || rootCode == 1000 { throw APIError.unavailable }
        guard rootCode == 0, blockCode == 0 else {
            throw APIError.serverMessage("QQ 关注歌手失败（Concern code \(blockCode)）")
        }
        return data
    }

    private static func webSignature(_ body: Data) -> String {
        let digest = Array(Insecure.SHA1.hash(data: body))
        let hex = Array(digest.map { String(format: "%02X", $0) }.joined())
        let prefix = String([23, 14, 6, 36, 16, 7, 19].map { hex[$0] })
        let suffix = String([16, 1, 32, 12, 19, 27, 8, 5].map { hex[$0] })
        let mask: [UInt8] = [89, 39, 179, 150, 218, 82, 58, 252, 177, 52, 186, 123, 120, 64, 242, 133, 143, 161, 121, 179]
        let middle = Data(zip(digest, mask).map { $0 ^ $1 }).base64EncodedString().filter { !"/+=".contains($0) }
        return ("zzc" + prefix + middle + suffix).lowercased()
    }

    // MARK: 收藏专辑写入与状态

    /// Whether the account has collected an album, via the official
    /// `AlbumFavRead/IsAlbumFan` state probe (data.m_fan[mid]).
    func albumCollectedState(mid: String, cookie: String) async throws -> Bool {
        let cred = try singerCredential(cookie: cookie)
        let owner: Any = Int(cred.uin).map { $0 as Any } ?? cred.uin
        let data = try await deviceCollectionCall(
            module: "music.musicasset.AlbumFavRead", method: "IsAlbumFan",
            param: ["uin": owner, "v_albumMid": [mid]], cred: cred)
        guard let fan = (data["m_fan"] as? [String: Any])?[mid] as? NSNumber,
              CFGetTypeID(fan) == CFBooleanGetTypeID() else {
            Self.collectionLog("QQ 专辑收藏状态响应无法识别", detail: "interface=music.musicasset.AlbumFavRead/IsAlbumFan dataKeys=\(data.keys.sorted().joined(separator: ","))", failed: true)
            throw APIError.invalidResponse
        }
        return fan.boolValue
    }

    /// 收藏 / 取消收藏专辑：musicu `music.musicasset.AlbumFavWrite`
    /// （FavAlbum / CancelFavAlbum，param uin=数字 uin + v_albumMid，
    /// 与 Coda 同款形态）走安卓设备通道；失败时换 euin 形态再试。
    /// 写后由服务层用 IsAlbumFan 回读确认。
    func setAlbumCollected(mid: String, collected: Bool, cookie: String) async throws {
        let cred = try singerCredential(cookie: cookie)
        let method = collected ? "FavAlbum" : "CancelFavAlbum"
        let owner: Any = Int(cred.uin).map { $0 as Any } ?? cred.uin
        do {
            try await albumFavWrite(method: method, owner: owner, ownerForm: "uin", mid: mid, cred: cred)
            return
        } catch {
            if Self.isCancellation(error) { throw CancellationError() }
            Self.collectionLog(collected ? "QQ 收藏专辑写入(uin 形态)失败，换 euin 形态" : "QQ 取消收藏专辑写入(uin 形态)失败，换 euin 形态", detail: error.localizedDescription, failed: true)
        }
        let euin = try await encryptedUIN(cookie: cookie, uin: cred.uin, gtk: cred.gtkMusic)
        try await albumFavWrite(method: method, owner: euin, ownerForm: "euin", mid: mid, cred: cred)
    }

    private func albumFavWrite(method: String, owner: Any, ownerForm: String, mid: String, cred: SingerCredential) async throws {
        let data = try await deviceCollectionCall(
            module: "music.musicasset.AlbumFavWrite", method: method,
            param: ["uin": owner, "v_albumMid": [mid]], cred: cred)
        let result = Self.integer(in: data, keys: ["result", "ret", "code"]) ?? 0
        let failed = ((data["v_failedAlbumId"] as? [Any] ?? []) + (data["v_failedAlbumMid"] as? [Any] ?? []))
            .compactMap { Self.text($0) }
        Self.collectionLog(method == "FavAlbum" ? "QQ 收藏专辑(musicu)" : "QQ 取消收藏专辑(musicu)",
                           detail: "interface=music.musicasset.AlbumFavWrite/\(method) ownerForm=\(ownerForm) result=\(result) failed=\(failed.joined(separator: ",")) dataKeys=\(data.keys.sorted().joined(separator: ","))", failed: result != 0 || !failed.isEmpty)
        guard result == 0, failed.isEmpty else {
            throw APIError.serverMessage(method == "FavAlbum" ? "QQ 收藏专辑失败（result \(result)）" : "QQ 取消收藏专辑失败（result \(result)）")
        }
    }

    /// One collection RPC on the Android device channel (QIMEI +
    /// GetSession uid/sid + qq/authst/tmeLoginType comm), the channel
    /// the reference clients use for login-required modules. Returns
    /// the module `data` object; a non-zero module code throws.
    private func deviceCollectionCall(module: String, method: String, param: [String: Any],
                                      cred: SingerCredential) async throws -> [String: Any] {
        var device: SingerDevice? = nil
        do {
            device = try await readySingerDevice()
        } catch {
            if Self.isCancellation(error) { throw CancellationError() }
            Self.collectionLog("QQ 收藏写入设备会话失败", detail: "\(error.localizedDescription)；改用精简 comm", failed: true)
        }
        let comm = androidComm(cred: cred, device: device, loginType: cred.loginType)
        let outcome = try await musicuRPC(comm: comm,
                                          cookieHeader: Self.minimalMusicCookie(fields: cred.fields, uin: cred.uin),
                                          userAgent: "QQMusic 14090008(android 10)", referer: nil,
                                          module: module, method: method, param: param)
        Self.collectionLog("QQ 收藏写入(musicu)", detail: "interface=\(module)/\(method) device=\(device != nil ? "1" : "0") http=\(outcome.http) code=\(outcome.code) msg=\(outcome.message) dataKeys=\(outcome.dataKeys)", failed: outcome.code != 0)
        if outcome.code == 1000 { throw APIError.unavailable }
        guard outcome.code == 0 else {
            throw APIError.serverMessage("QQ 收藏写入失败（\(method) code \(outcome.code)）")
        }
        return outcome.data
    }

    // MARK: 凭证刷新

    /// Renews the musickey with the saved refresh material through
    /// `music.login.LoginServer/Login` on the device channel (the
    /// official renewal route; Coda's renewCredential uses the same
    /// call). Accepts both the QR-login field names (refresh_token /
    /// openid / unionid) and the web-login psrf_* equivalents.
    /// Returns the merged cookie with the renewed key, or nil when
    /// there is no refresh material or QQ rejects it. Presence and
    /// result codes are logged; values never are.
    func refreshSession(cookie: String) async -> String? {
        let fields = Self.cookieFields(cookie)
        let completeness = Self.credentialCompleteness(cookie: cookie)
        guard completeness.hasRefreshMaterial else {
            Self.collectionLog("QQ 凭证刷新跳过", detail: "无刷新材料 \(completeness.logDetail)", failed: true)
            return nil
        }
        let cred: SingerCredential
        do {
            cred = try singerCredential(cookie: cookie)
        } catch {
            Self.collectionLog("QQ 凭证刷新跳过", detail: "凭证不可用 \(error.localizedDescription)", failed: true)
            return nil
        }
        let param: [String: Any] = [
            "openid": fields["openid"] ?? fields["psrf_qqopenid"] ?? "",
            "refresh_token": fields["refresh_token"] ?? fields["psrf_qqrefresh_token"] ?? fields["wxrefresh_token"] ?? "",
            "str_musicid": cred.uin,
            "musickey": cred.musicKey,
            "unionid": fields["unionid"] ?? fields["psrf_qqunionid"] ?? fields["wxunionid"] ?? "",
            "refresh_key": fields["refresh_key"] ?? "",
            "loginMode": 2,
        ]
        var device: SingerDevice? = nil
        do {
            device = try await readySingerDevice()
        } catch {
            Self.collectionLog("QQ 凭证刷新设备会话失败", detail: "\(error.localizedDescription)；改用精简 comm", failed: true)
        }
        let comm = androidComm(cred: cred, device: device, loginType: cred.loginType)
        let outcome: SingerCallOutcome
        do {
            outcome = try await musicuRPC(comm: comm,
                                          cookieHeader: Self.minimalMusicCookie(fields: cred.fields, uin: cred.uin),
                                          userAgent: "QQMusic 14090008(android 10)", referer: nil,
                                          module: "music.login.LoginServer", method: "Login", param: param)
        } catch {
            Self.collectionLog("QQ 凭证刷新请求失败", detail: error.localizedDescription, failed: true)
            return nil
        }
        let data = outcome.data
        let newKey = Self.text(in: data, keys: ["musickey"]) ?? ""
        let newID = Self.text(in: data, keys: ["str_musicid", "musicid"]) ?? ""
        Self.collectionLog("QQ 凭证刷新", detail: "interface=music.login.LoginServer/Login device=\(device != nil ? "1" : "0") http=\(outcome.http) code=\(outcome.code) msg=\(outcome.message) newKey=\(newKey.isEmpty ? "0" : "1") idMatch=\(newID == cred.uin ? "1" : "0") dataKeys=\(outcome.dataKeys) \(completeness.logDetail)", failed: outcome.code != 0 || newKey.isEmpty)
        guard outcome.code == 0, !newKey.isEmpty, newID.isEmpty || newID == cred.uin else {
            return nil
        }
        var merged = fields
        merged["musickey"] = newKey
        merged["qm_keyst"] = newKey
        merged["qqmusic_key"] = newKey
        if let euin = Self.text(in: data, keys: ["encryptUin", "euin", "encrypt_uin"]), !euin.isEmpty {
            merged["encryptUin"] = euin
            merged["euin"] = euin
            encryptedUINCache[cred.uin] = euin
        }
        if let refreshToken = Self.text(in: data, keys: ["refresh_token"]), !refreshToken.isEmpty {
            merged["refresh_token"] = refreshToken
            merged["psrf_qqrefresh_token"] = refreshToken
        }
        if let refreshKey = Self.text(in: data, keys: ["refresh_key"]), !refreshKey.isEmpty {
            merged["refresh_key"] = refreshKey
        }
        if let openID = Self.text(in: data, keys: ["openid"]), !openID.isEmpty {
            merged["openid"] = openID
            merged["psrf_qqopenid"] = openID
        }
        if let unionID = Self.text(in: data, keys: ["unionid"]), !unionID.isEmpty {
            merged["unionid"] = unionID
            merged["psrf_qqunionid"] = unionID
        }
        let created = Self.text(in: data, keys: ["musickeyCreateTime"]) ?? String(Int(Date().timeIntervalSince1970))
        merged["musickeyCreateTime"] = created
        merged["psrf_musickey_createtime"] = created
        if let lifetime = Self.text(in: data, keys: ["keyExpiresIn"]), !lifetime.isEmpty {
            merged["keyExpiresIn"] = lifetime
        }
        if let loginType = Self.integer(in: data, keys: ["loginType"]), (1...2).contains(loginType) {
            merged["music_login_type"] = String(loginType)
            merged["tmeLoginType"] = String(loginType)
        }
        return merged.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
    }

    /// 收藏的专辑：musicu `music.musicasset.AlbumFavRead/CgiGetAlbumFavInfo`
    /// 为主（现有通道 + 安卓通道各一档），老 cgi
    /// `fcg_get_profile_order_asset`（reqtype=2）两变体兜底。
    ///
    /// 真机 2026-12-14 01:05 两接口都 code=0 但读出 0 张：musicu
    /// total=0、旧接口 rows=0，而旧日志没有 totalalbum 值与 albumlist
    /// 原始条数，分不清是账号侧为空、euin 指向错误账号，还是行存在
    /// 但解析丢弃。AlbumFavRead 按 euin 参数取数（与按登录态取数的
    /// PlaylistFavRead 不同），euin 回退到 cookie 值时它会安静地回
    /// total=0。每档日志因此记原始条数（v_list/albumlist）、total、
    /// 解析增量与跳过数、首行键名；全部为 0 时结论行明确写
    /// accountEmpty 还是 parseMiss。
    func collectedAlbums(cookie: String) async throws -> [CollectedAlbum] {
        let auth = try collectionAuth(cookie: cookie)
        let cred = try singerCredential(cookie: cookie)
        Self.collectionLog("QQ 收藏专辑读取开始", detail: "route=musicu music.musicasset.AlbumFavRead/CgiGetAlbumFavInfo attempts=musicu,android,legacy-identity,legacy-minimal")
        var summaries: [String] = []
        var sawAccountEmpty = false
        var parseMissRaw = 0

        var euin: String? = nil
        do {
            euin = try await encryptedUIN(cookie: cookie, uin: auth.uin, gtk: auth.gtk)
        } catch {
            if Self.isCancellation(error) { throw CancellationError() }
            Self.collectionLog("QQ 收藏专辑加密标识缺失", detail: "\(error.localizedDescription)；跳过 musicu 两档，直接试旧接口", failed: true)
            summaries.append("euin:missing")
        }

        if let euin {
            do {
                let musicu = try await musicuCollectedAlbums(euin: euin, cookie: cookie, auth: auth)
                summaries.append("musicu:ok\(musicu.albums.count)")
                if !musicu.albums.isEmpty { return musicu.albums }
                if musicu.accountEmpty { sawAccountEmpty = true }
                parseMissRaw = max(parseMissRaw, musicu.parseMissRaw)
            } catch {
                if Self.isCancellation(error) { throw CancellationError() }
                if error.localizedDescription.contains("已失效") { throw error }
                Self.collectionLog("QQ 收藏专辑 musicu 路线失败", detail: error.localizedDescription, failed: true)
                summaries.append("musicu:fail")
            }
            if !cred.musicKey.isEmpty {
                let android = try await androidCollectedAlbums(euin: euin, cred: cred)
                summaries.append("android:\(android.summary)")
                if !android.albums.isEmpty { return android.albums }
                if android.accountEmpty { sawAccountEmpty = true }
                parseMissRaw = max(parseMissRaw, android.parseMissRaw)
            } else {
                summaries.append("android:skip-no-musickey")
            }
        }

        let legacy = try await legacyCollectedAlbums(cookie: cookie, auth: auth, cred: cred)
        summaries.append(contentsOf: legacy.summaries)
        if !legacy.albums.isEmpty { return legacy.albums }
        if legacy.accountEmpty { sawAccountEmpty = true }
        parseMissRaw = max(parseMissRaw, legacy.parseMissRaw)

        if parseMissRaw > 0 {
            Self.collectionLog("QQ 收藏专辑解析未命中", detail: "attempts=\(summaries.joined(separator: ";")) rawRows=\(parseMissRaw) parsed=0 verdict=parseMiss", failed: true)
            throw APIError.serverMessage("QQ 收藏专辑读取失败（官方返回 \(parseMissRaw) 条但未能解析，请导出日志反馈）")
        }
        if sawAccountEmpty {
            Self.collectionLog("QQ 收藏专辑读取完成", detail: "attempts=\(summaries.joined(separator: ";")) verdict=accountEmpty（各接口 total=0 且列表原始条数=0）")
            return []
        }
        Self.collectionLog("QQ 收藏专辑全部路线失败", detail: "attempts=\(summaries.joined(separator: ";")) cookieKeys=\(cred.cookieKeys.joined(separator: ",")) missingWebKeys=\(cred.missingWebKeys.joined(separator: ","))", failed: true)
        throw APIError.serverMessage("QQ 收藏专辑读取失败（\(summaries.joined(separator: "；"))）")
    }

    private struct AlbumAttemptOutcome {
        let albums: [CollectedAlbum]
        let accountEmpty: Bool
        let parseMissRaw: Int
    }

    private func musicuCollectedAlbums(euin: String, cookie: String,
                                       auth: (uin: String, gtk: Int, hasCredential: Bool)) async throws -> AlbumAttemptOutcome {
        var albums: [CollectedAlbum] = []
        var seen: Set<String> = []
        var failCount = 0
        var sawTotalZero = false
        var parseMissRaw = 0
        let listKeys = ["v_list", "albumlist", "albums", "v_album", "list", "album_list", "v_albums"]
        let pageSize = 50
        for page in 0..<4 {
            let data = try await musicuCollection(
                module: "music.musicasset.AlbumFavRead", method: "CgiGetAlbumFavInfo",
                param: ["euin": euin, "offset": page * pageSize, "size": pageSize],
                cookie: cookie, auth: auth, section: "收藏专辑")
            // AlbumFavRead keys its list v_list (真机 #69 dataKeys), which the
            // old key list missed, so rows read 0 even when data existed.
            let rawCount = Self.collectionRawCount(in: data, keys: listKeys)
            let rows = Self.collectionRows(in: data, keys: listKeys)
            let before = albums.count
            Self.parseAlbumRows(rows, into: &albums, seen: &seen)
            let parsedDelta = albums.count - before
            if let rawCount, rawCount > 0, parsedDelta == 0 { parseMissRaw = max(parseMissRaw, rawCount) }
            let total = Self.collectionTotal(in: data, keys: ["totalalbum"])
            if total == 0, (rawCount ?? 0) == 0 { sawTotalZero = true }
            let hasMore = Self.collectionHasMore(in: data)
            failCount = Self.collectionArrayCount(in: data, keys: ["v_failAlbumId", "v_failAlbumIds", "failAlbumId"])
            Self.collectionLog("QQ 收藏专辑(musicu)", detail: "interface=music.musicasset.AlbumFavRead/CgiGetAlbumFavInfo code=0 page=\(page + 1) rawVList=\(rawCount.map(String.init) ?? "-") rows=\(rows.count) parsed=\(albums.count) parsedDelta=\(parsedDelta) skipped=\(rows.count - parsedDelta) total=\(total.map(String.init) ?? "-") hasmore=\(hasMore.map { $0 ? "1" : "0" } ?? "-") failAlbums=\(failCount) euinLen=\(euin.count) paramKeys=euin,offset,size firstKeys=\(Self.firstRowKeys(rows)) dataKeys=\(data.keys.sorted().joined(separator: ","))")
            if rows.isEmpty || rows.count < pageSize { break }
            if let total, albums.count >= total { break }
            if hasMore == false { break }
        }
        if albums.isEmpty, failCount > 0 {
            throw APIError.serverMessage("QQ 收藏专辑已失效（官方返回 \(failCount) 条失效收藏）")
        }
        return AlbumAttemptOutcome(albums: albums, accountEmpty: albums.isEmpty && sawTotalZero, parseMissRaw: parseMissRaw)
    }

    /// AlbumFavRead on the Android channel (device session + qq/authst
    /// comm). The existing musicu comm resolves the account from its
    /// uin field while AlbumFavRead keys on the euin parameter; when
    /// those disagree the module answers total=0, so this channel is
    /// tried before falling back to the legacy cgi.
    private func androidCollectedAlbums(euin: String, cred: SingerCredential) async throws -> (albums: [CollectedAlbum], accountEmpty: Bool, parseMissRaw: Int, summary: String) {
        var device: SingerDevice? = nil
        do {
            device = try await readySingerDevice()
        } catch {
            if Self.isCancellation(error) { throw CancellationError() }
            Self.collectionLog("QQ 收藏专辑设备会话失败", detail: "\(error.localizedDescription)；安卓档改用精简 comm", failed: true)
        }
        let comm = androidComm(cred: cred, device: device, loginType: cred.loginType)
        let cookieHeader = Self.minimalMusicCookie(fields: cred.fields, uin: cred.uin)
        let listKeys = ["v_list", "albumlist", "albums", "v_album", "list", "album_list", "v_albums"]
        var albums: [CollectedAlbum] = []
        var seen: Set<String> = []
        var sawTotalZero = false
        var parseMissRaw = 0
        let pageSize = 100
        for page in 0..<10 {
            let outcome: SingerCallOutcome
            do {
                outcome = try await musicuRPC(comm: comm, cookieHeader: cookieHeader,
                                              userAgent: "QQMusic 14090008(android 10)", referer: nil,
                                              module: "music.musicasset.AlbumFavRead", method: "CgiGetAlbumFavInfo",
                                              param: ["euin": euin, "offset": page * pageSize, "size": pageSize])
            } catch {
                if Self.isCancellation(error) { throw CancellationError() }
                Self.collectionLog("QQ 收藏专辑(musicu)", detail: "attempt=android commKeys=\(comm.keys.sorted().joined(separator: ",")) authstKey=\(cred.musicKeySource) loginType=\(cred.loginType)(\(cred.loginTypeSource)) sentCookieKeys=\(Self.cookieKeyList(cookieHeader)) page=\(page + 1) transportError=\(error.localizedDescription)", failed: true)
                return (albums, false, parseMissRaw, "transport")
            }
            let rawCount = Self.collectionRawCount(in: outcome.data, keys: listKeys)
            let rows = Self.collectionRows(in: outcome.data, keys: listKeys)
            let before = albums.count
            if outcome.code == 0 { Self.parseAlbumRows(rows, into: &albums, seen: &seen) }
            let parsedDelta = albums.count - before
            if outcome.code == 0, let rawCount, rawCount > 0, parsedDelta == 0 { parseMissRaw = max(parseMissRaw, rawCount) }
            let total = Self.collectionTotal(in: outcome.data, keys: ["totalalbum"])
            if outcome.code == 0, total == 0, (rawCount ?? 0) == 0 { sawTotalZero = true }
            let hasMore = Self.collectionHasMore(in: outcome.data)
            Self.collectionLog("QQ 收藏专辑(musicu)", detail: "attempt=android commKeys=\(comm.keys.sorted().joined(separator: ",")) authstKey=\(cred.musicKeySource) loginType=\(cred.loginType)(\(cred.loginTypeSource)) sentCookieKeys=\(Self.cookieKeyList(cookieHeader)) http=\(outcome.http) code=\(outcome.code) msg=\(outcome.message) subcode=\(outcome.subcode) page=\(page + 1) rawVList=\(rawCount.map(String.init) ?? "-") rows=\(rows.count) parsed=\(albums.count) parsedDelta=\(parsedDelta) skipped=\(rows.count - parsedDelta) total=\(total.map(String.init) ?? "-") hasmore=\(hasMore.map { $0 ? "1" : "0" } ?? "-") euinLen=\(euin.count) firstKeys=\(Self.firstRowKeys(rows)) rootKeys=\(outcome.rootKeys) dataKeys=\(outcome.dataKeys)", failed: outcome.code != 0)
            guard outcome.code == 0 else {
                return (albums, false, parseMissRaw, "code\(outcome.code)")
            }
            if rows.isEmpty || rows.count < pageSize || parsedDelta == 0 { break }
            if let total, albums.count >= total { break }
            if hasMore == false { break }
        }
        return (albums, albums.isEmpty && sawTotalZero, parseMissRaw, "ok\(albums.count)")
    }

    private struct LegacyAlbumVariant {
        let name: String
        let cookie: String
        let minimal: Bool
    }

    private func legacyCollectedAlbums(cookie: String,
                                       auth: (uin: String, gtk: Int, hasCredential: Bool),
                                       cred: SingerCredential) async throws -> (albums: [CollectedAlbum], accountEmpty: Bool, parseMissRaw: Int, summaries: [String]) {
        let variants = [
            LegacyAlbumVariant(name: "legacy-identity", cookie: cookie, minimal: false),
            LegacyAlbumVariant(name: "legacy-minimal", cookie: Self.minimalMusicCookie(fields: cred.fields, uin: cred.uin), minimal: true),
        ]
        var summaries: [String] = []
        var sawAccountEmpty = false
        var parseMissRaw = 0
        for variant in variants {
            let result = try await legacyAlbumVariant(variant: variant, auth: auth)
            summaries.append("\(variant.name):\(result.summary)")
            if !result.albums.isEmpty { return (result.albums, false, parseMissRaw, summaries) }
            if result.accountEmpty { sawAccountEmpty = true }
            parseMissRaw = max(parseMissRaw, result.parseMissRaw)
        }
        return ([], sawAccountEmpty, parseMissRaw, summaries)
    }

    private func legacyAlbumVariant(variant: LegacyAlbumVariant,
                                    auth: (uin: String, gtk: Int, hasCredential: Bool)) async throws -> (albums: [CollectedAlbum], accountEmpty: Bool, parseMissRaw: Int, summary: String) {
        var albums: [CollectedAlbum] = []
        var seen: Set<String> = []
        var sawTotalZero = false
        var parseMissRaw = 0
        let pageSize = 100
        let listKeys = ["albumlist", "v_list", "albums", "list"]
        for page in 0..<10 {
            let query: [URLQueryItem]
            if variant.minimal {
                // Reference-client minimal form (Coda): six parameters,
                // minimal music cookie, ein = sin + 99.
                query = [
                    URLQueryItem(name: "ct", value: "20"),
                    URLQueryItem(name: "cid", value: "205360956"),
                    URLQueryItem(name: "userid", value: auth.uin),
                    URLQueryItem(name: "reqtype", value: "2"),
                    URLQueryItem(name: "sin", value: String(page * pageSize)),
                    URLQueryItem(name: "ein", value: String(page * pageSize + pageSize - 1)),
                    URLQueryItem(name: "format", value: "json"),
                ]
            } else {
                query = Self.legacyOrderAssetQuery(auth: auth, reqtype: "2", page: page, pageSize: pageSize)
            }
            let root: [String: Any]
            do {
                root = try await legacyGET(
                    "https://c.y.qq.com/fav/fcgi-bin/fcg_get_profile_order_asset.fcg",
                    query: query,
                    cookie: variant.cookie)
            } catch {
                if Self.isCancellation(error) { throw CancellationError() }
                Self.collectionLog("QQ 收藏专辑(旧接口)", detail: "attempt=\(variant.name) sentCookieKeys=\(Self.cookieKeyList(variant.cookie)) page=\(page + 1) transportError=\(error.localizedDescription)", failed: true)
                return (albums, false, parseMissRaw, "transport")
            }
            let code = Self.integer(in: root, keys: ["code"]) ?? -1
            let message = Self.text(in: root, keys: ["msg", "message"]) ?? ""
            let data = root["data"] as? [String: Any] ?? [:]
            let rawCount = Self.collectionRawCount(in: data, keys: listKeys)
            let rows = Self.collectionRows(in: data, keys: listKeys)
            let before = albums.count
            if code == 0 { Self.parseAlbumRows(rows, into: &albums, seen: &seen) }
            let parsedDelta = albums.count - before
            if code == 0, let rawCount, rawCount > 0, parsedDelta == 0 { parseMissRaw = max(parseMissRaw, rawCount) }
            let total = Self.collectionTotal(in: data, keys: ["totalalbum"])
            if code == 0, total == 0, (rawCount ?? 0) == 0 { sawTotalZero = true }
            Self.collectionLog("QQ 收藏专辑(旧接口)", detail: "attempt=\(variant.name) interface=fcg_get_profile_order_asset reqtype=2 sentCookieKeys=\(Self.cookieKeyList(variant.cookie)) code=\(code) msg=\(message) page=\(page + 1) rawAlbumlist=\(rawCount.map(String.init) ?? "-") rows=\(rows.count) parsed=\(albums.count) parsedDelta=\(parsedDelta) skipped=\(rows.count - parsedDelta) totalalbum=\(total.map(String.init) ?? "-") firstKeys=\(Self.firstRowKeys(rows)) rootKeys=\(root.keys.sorted().joined(separator: ",")) dataKeys=\(data.keys.sorted().joined(separator: ","))", failed: code != 0)
            guard code == 0 else {
                return (albums, false, parseMissRaw, "code\(code)")
            }
            if rows.count < pageSize || parsedDelta == 0 { break }
            if let total, albums.count >= total { break }
        }
        return (albums, albums.isEmpty && sawTotalZero, parseMissRaw, "ok\(albums.count)")
    }

    /// Identity-complete query for `fcg_get_profile_order_asset`: the old
    /// six-parameter form (ct/cid/userid/reqtype/sin/ein) is rejected with
    /// code 4000 for this app's cookie session.
    private static func legacyOrderAssetQuery(auth: (uin: String, gtk: Int, hasCredential: Bool),
                                              reqtype: String, page: Int, pageSize: Int) -> [URLQueryItem] {
        [
            URLQueryItem(name: "ct", value: "20"),
            URLQueryItem(name: "cid", value: "205360956"),
            URLQueryItem(name: "userid", value: auth.uin),
            URLQueryItem(name: "reqtype", value: reqtype),
            URLQueryItem(name: "sin", value: String(page * pageSize)),
            URLQueryItem(name: "ein", value: String(page * pageSize + pageSize - 1)),
            URLQueryItem(name: "g_tk", value: String(auth.gtk)),
            URLQueryItem(name: "g_tk_new_20200303", value: String(auth.gtk)),
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "loginUin", value: auth.uin),
            URLQueryItem(name: "hostUin", value: "0"),
            URLQueryItem(name: "inCharset", value: "utf8"),
            URLQueryItem(name: "outCharset", value: "utf-8"),
            URLQueryItem(name: "notice", value: "0"),
            URLQueryItem(name: "platform", value: "yqq.json"),
            URLQueryItem(name: "needNewCode", value: "0"),
        ]
    }

    /// 收藏的歌单：musicu `music.musicasset.PlaylistFavRead/CgiGetPlaylistFavInfo`
    /// 为主，老 cgi `fcg_get_profile_order_asset`（reqtype=3）兜底。
    func collectedPlaylists(cookie: String) async throws -> [AccountPlaylist] {
        let auth = try collectionAuth(cookie: cookie)
        Self.collectionLog("QQ 收藏歌单读取开始", detail: "route=musicu music.musicasset.PlaylistFavRead/CgiGetPlaylistFavInfo")
        do {
            let euin = try await encryptedUIN(cookie: cookie, uin: auth.uin, gtk: auth.gtk)
            let musicu = try await musicuCollectedPlaylists(euin: euin, cookie: cookie, auth: auth)
            if !musicu.isEmpty { return musicu }
            Self.collectionLog("QQ 收藏歌单 musicu 为空，补查旧接口", detail: "route=fcg_get_profile_order_asset reqtype=3")
            if let legacy = try? await legacyCollectedPlaylists(cookie: cookie, auth: auth), !legacy.isEmpty {
                return legacy
            }
            return musicu
        } catch {
            if Self.isCancellation(error) { throw CancellationError() }
            let primary = error
            if primary.localizedDescription.contains("已失效") { throw primary }
            Self.collectionLog("QQ 收藏歌单 musicu 路线失败，转旧接口", detail: primary.localizedDescription, failed: true)
            do {
                return try await legacyCollectedPlaylists(cookie: cookie, auth: auth)
            } catch {
                if Self.isCancellation(error) { throw CancellationError() }
                throw APIError.serverMessage("QQ 收藏歌单读取失败（\(primary.localizedDescription)；旧接口：\(error.localizedDescription)）")
            }
        }
    }

    private func musicuCollectedPlaylists(euin: String, cookie: String,
                                          auth: (uin: String, gtk: Int, hasCredential: Bool)) async throws -> [AccountPlaylist] {
        var playlists: [AccountPlaylist] = []
        var seen: Set<String> = []
        var failCount = 0
        var delCount = 0
        let pageSize = 50
        for page in 0..<4 {
            let data = try await musicuCollection(
                module: "music.musicasset.PlaylistFavRead", method: "CgiGetPlaylistFavInfo",
                param: ["uin": euin, "offset": page * pageSize, "size": pageSize],
                cookie: cookie, auth: auth, section: "收藏歌单")
            // PlaylistFavRead also keys its list v_list (真机 #69: total=1,
            // rows=0 because v_list was not in the old key list).
            let listKeys = ["v_list", "cdlist", "playlists", "v_playlist", "list", "disslist", "playlist_list"]
            let rawCount = Self.collectionRawCount(in: data, keys: listKeys)
            let rows = Self.collectionRows(in: data, keys: listKeys)
            let before = playlists.count
            Self.parsePlaylistRows(rows, into: &playlists, seen: &seen)
            let parsedDelta = playlists.count - before
            let total = Self.collectionTotal(in: data, keys: ["totaldiss"])
            let hasMore = Self.collectionHasMore(in: data)
            failCount = Self.collectionArrayCount(in: data, keys: ["v_failTids", "failTids"])
            delCount = Self.collectionArrayCount(in: data, keys: ["v_delTids", "delTids"])
            Self.collectionLog("QQ 收藏歌单(musicu)", detail: "interface=music.musicasset.PlaylistFavRead/CgiGetPlaylistFavInfo code=0 page=\(page + 1) rawVList=\(rawCount.map(String.init) ?? "-") rows=\(rows.count) parsed=\(playlists.count) parsedDelta=\(parsedDelta) skipped=\(rows.count - parsedDelta) total=\(total.map(String.init) ?? "-") hasmore=\(hasMore.map { $0 ? "1" : "0" } ?? "-") failTids=\(failCount) delTids=\(delCount) paramKeys=offset,size,uin firstKeys=\(Self.firstRowKeys(rows)) dataKeys=\(data.keys.sorted().joined(separator: ","))")
            if rows.isEmpty || rows.count < pageSize { break }
            if let total, playlists.count >= total { break }
            if hasMore == false { break }
        }
        if playlists.isEmpty, failCount + delCount > 0 {
            throw APIError.serverMessage("QQ 收藏歌单已失效（官方返回 \(failCount + delCount) 条失效收藏）")
        }
        return playlists
    }

    private func legacyCollectedPlaylists(cookie: String,
                                          auth: (uin: String, gtk: Int, hasCredential: Bool)) async throws -> [AccountPlaylist] {
        var playlists: [AccountPlaylist] = []
        var seen: Set<String> = []
        let pageSize = 50
        for page in 0..<4 {
            let root = try await legacyGET(
                "https://c.y.qq.com/fav/fcgi-bin/fcg_get_profile_order_asset.fcg",
                query: Self.legacyOrderAssetQuery(auth: auth, reqtype: "3", page: page, pageSize: pageSize),
                cookie: cookie)
            let code = Self.integer(in: root, keys: ["code"]) ?? -1
            let message = Self.text(in: root, keys: ["msg", "message"]) ?? ""
            let data = root["data"] as? [String: Any] ?? [:]
            let listKeys = ["cdlist", "v_list", "disslist", "playlists", "list"]
            let rawCount = Self.collectionRawCount(in: data, keys: listKeys)
            let rows = Self.collectionRows(in: data, keys: listKeys)
            let before = playlists.count
            if code == 0 { Self.parsePlaylistRows(rows, into: &playlists, seen: &seen) }
            let parsedDelta = playlists.count - before
            let totalValue = Self.collectionTotal(in: data, keys: ["totaldiss"])
            Self.collectionLog("QQ 收藏歌单(旧接口)", detail: "interface=fcg_get_profile_order_asset reqtype=3 code=\(code) msg=\(message) page=\(page + 1) rawList=\(rawCount.map(String.init) ?? "-") rows=\(rows.count) parsed=\(playlists.count) parsedDelta=\(parsedDelta) skipped=\(rows.count - parsedDelta) totaldiss=\(totalValue.map(String.init) ?? "-") firstKeys=\(Self.firstRowKeys(rows)) rootKeys=\(root.keys.sorted().joined(separator: ",")) dataKeys=\(data.keys.sorted().joined(separator: ","))", failed: code != 0)
            if code == 1000 { throw APIError.unavailable }
            guard code == 0 else {
                throw APIError.serverMessage("QQ 收藏歌单读取失败（code \(code)）")
            }
            let total = totalValue ?? playlists.count
            if rows.count < pageSize || playlists.count >= total { break }
        }
        return playlists
    }

    /// 收藏 / 取消收藏歌曲到「我喜欢」：musicu
    /// `music.musicasset.PlaylistDetailWrite` 的 AddSonglist /
    /// DelSonglist，dirId 201 是「我喜欢」的固定目录。songType
    /// 按 QQMusicApi 的写入映射（读 type 0/1→0，5/111/112/113
    /// 原样，其余→1）。服务层随后用「我喜欢」列表回读确认，
    /// 这里只保证写入请求本身被官方接受。
    func setTrackLiked(songID: Int, songType: Int, liked: Bool, cookie: String) async throws {
        guard songID > 0 else { throw APIError.invalidResponse }
        let auth = try collectionAuth(cookie: cookie)
        let writeType: Int
        switch songType {
        case 0, 1: writeType = 0
        case 5, 111, 112, 113: writeType = songType
        default: writeType = 1
        }
        let method = liked ? "AddSonglist" : "DelSonglist"
        // 真机 #96/#97 证据：简 comm（ct20/24）三尝试全 80105，
        // 同一会话 AlbumFavWrite 走安卓设备通道（QIMEI+GetSession
        // 全 comm）写入 code=0。登录方式为 App 扫码（tmeLoginType=2、
        // 无 p_skey/skey），PlaylistDetailWrite 与 FavAlbum 同属
        // musicasset 写接口，主路线改走设备通道；简 comm 仅作最后
        // 兜底。每条尝试都记日志。
        let resolvedTID = await likedPlaylistTID(cookie: cookie, auth: auth)
        var attempts: [(tid: Int, channel: String)] = []
        if let resolvedTID {
            attempts.append((resolvedTID, "device"))
        }
        attempts.append((0, "device"))
        attempts.append((resolvedTID ?? 0, "app"))
        var lastError: Error?
        for attempt in attempts {
            do {
                let param: [String: Any] = ["dirId": 201, "tid": attempt.tid, "bFmtUtf8": true,
                            "v_songInfo": [["songId": songID, "songType": writeType]]]
                let data: [String: Any]
                if attempt.channel == "device" {
                    let cred = try singerCredential(cookie: cookie)
                    data = try await deviceCollectionCall(
                        module: "music.musicasset.PlaylistDetailWrite", method: method,
                        param: param, cred: cred)
                } else {
                    data = try await musicuCollection(
                        module: "music.musicasset.PlaylistDetailWrite", method: method,
                        param: param,
                        cookie: cookie, auth: auth,
                        section: liked ? "收藏歌曲" : "取消收藏歌曲",
                        webComm: false)
                }
                let retCode = Self.integer(in: data, keys: ["retCode", "ret", "result"]) ?? 0
                Self.collectionLog(liked ? "QQ 收藏歌曲(musicu)" : "QQ 取消收藏歌曲(musicu)",
                                   detail: "interface=music.musicasset.PlaylistDetailWrite/\(method) songId=\(songID) songType=\(writeType) tid=\(attempt.tid) channel=\(attempt.channel) retCode=\(retCode) dataKeys=\(data.keys.sorted().joined(separator: ","))",
                                   failed: retCode != 0 && retCode != 80092)
                // 80092 是「已存在/不存在」类状态码，成败由服务层
                // 回读「我喜欢」列表定夺，这里不直接判失败。
                guard retCode == 0 || retCode == 80092 else {
                    throw APIError.serverMessage(liked ? "QQ 收藏歌曲失败（retCode \(retCode)）" : "QQ 取消收藏歌曲失败（retCode \(retCode)）")
                }
                return
            } catch {
                if Self.isCancellation(error) { throw CancellationError() }
                lastError = error
                Self.collectionLog(liked ? "QQ 收藏歌曲写入尝试失败" : "QQ 取消收藏歌曲写入尝试失败",
                                   detail: "tid=\(attempt.tid) channel=\(attempt.channel) songId=\(songID) songType=\(writeType) \(error.localizedDescription)",
                                   failed: true)
            }
        }
        throw lastError ?? APIError.invalidResponse
    }

    /// 收藏 / 取消收藏歌单：musicu `music.musicasset.PlaylistFavWrite`
    /// （FavPlaylist / CancelFavPlaylist）为主，老 cgi `fcg_qm_order_diss` 兜底；
    /// 服务层随后用收藏歌单列表回读确认。
    func setPlaylistCollected(id: String, collected: Bool, cookie: String) async throws {
        let auth = try collectionAuth(cookie: cookie)
        do {
            let euin = try await encryptedUIN(cookie: cookie, uin: auth.uin, gtk: auth.gtk)
            try await musicuSetPlaylistCollected(id: id, collected: collected, euin: euin, cookie: cookie, auth: auth)
            return
        } catch {
            if Self.isCancellation(error) { throw CancellationError() }
            let primary = error
            Self.collectionLog("QQ 收藏歌单写入 musicu 路线失败，转旧接口", detail: primary.localizedDescription, failed: true)
            do {
                try await legacySetPlaylistCollected(id: id, collected: collected, cookie: cookie, auth: auth)
            } catch {
                if Self.isCancellation(error) { throw CancellationError() }
                throw APIError.serverMessage("\(collected ? "QQ 收藏歌单失败" : "QQ 取消收藏失败")（\(primary.localizedDescription)；旧接口：\(error.localizedDescription)）")
            }
        }
    }

    private func musicuSetPlaylistCollected(id: String, collected: Bool, euin: String, cookie: String,
                                            auth: (uin: String, gtk: Int, hasCredential: Bool)) async throws {
        let method = collected ? "FavPlaylist" : "CancelFavPlaylist"
        let playlistID: Any = Int(id).map { $0 as Any } ?? id
        // Read keys on the euin, but the reference write clients pass
        // the numeric uin as the owner; try euin first (this app's
        // proven read form), then numeric, before the legacy cgi.
        let owners: [(form: String, value: Any)] = [
            ("euin", euin),
            ("uin", Int(auth.uin).map { $0 as Any } ?? auth.uin),
        ]
        var lastError: Error?
        for owner in owners {
            do {
                let data = try await musicuCollection(
                    module: "music.musicasset.PlaylistFavWrite", method: method,
                    param: ["uin": owner.value, "v_playlistId": [playlistID]],
                    cookie: cookie, auth: auth, section: collected ? "收藏歌单" : "取消收藏歌单")
                let result = Self.integer(in: data, keys: ["result", "ret", "code"]) ?? 0
                let failedIDs = (data["v_failedPlaylistId"] as? [Any] ?? []).compactMap { Self.text($0) }
                Self.collectionLog(collected ? "QQ 收藏歌单(musicu)" : "QQ 取消收藏歌单(musicu)", detail: "interface=music.musicasset.PlaylistFavWrite/\(method) ownerForm=\(owner.form) code=0 result=\(result) failed=\(failedIDs.joined(separator: ",")) dataKeys=\(data.keys.sorted().joined(separator: ","))", failed: result != 0 || failedIDs.contains(id))
                guard result == 0, !failedIDs.contains(id) else {
                    throw APIError.serverMessage(collected ? "QQ 收藏歌单失败（result \(result)）" : "QQ 取消收藏失败（result \(result)）")
                }
                return
            } catch {
                if Self.isCancellation(error) { throw CancellationError() }
                lastError = error
                Self.collectionLog(collected ? "QQ 收藏歌单写入失败" : "QQ 取消收藏歌单写入失败", detail: "ownerForm=\(owner.form) \(error.localizedDescription)", failed: true)
            }
        }
        throw lastError ?? APIError.invalidResponse
    }

    /// 老 cgi 收藏 / 取消收藏歌单（`fcg_qm_order_diss`，optype 1=收藏 2=取消）。
    private func legacySetPlaylistCollected(id: String, collected: Bool, cookie: String,
                                            auth: (uin: String, gtk: Int, hasCredential: Bool)) async throws {
        let referrer = "https://y.qq.com/n/yqq/playlist/\(id).html"
        let fields: [(String, String)] = [
            ("loginUin", auth.uin), ("hostUin", "0"), ("inCharset", "GB2312"),
            ("outCharset", "utf8"), ("platform", "yqq"), ("format", "json"),
            ("g_tk", String(auth.gtk)), ("uin", auth.uin), ("dissid", id),
            ("notice", "0"), ("needNewCode", "0"), ("from", "1"),
            ("optype", collected ? "1" : "2"), ("utf8", "1"), ("qzreferrer", referrer),
        ]
        var components = URLComponents()
        components.queryItems = fields.map { URLQueryItem(name: $0.0, value: $0.1) }
        var request = URLRequest(url: URL(string: "https://c.y.qq.com/folder/fcgi-bin/fcg_qm_order_diss.fcg")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.httpBody = Data((components.percentEncodedQuery ?? "").utf8)
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
        request.setValue(referrer, forHTTPHeaderField: "Referer")
        request.setValue("https://imgcache.qq.com", forHTTPHeaderField: "Origin")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        let (data, _) = try await URLSession.shared.data(for: request)
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw APIError.invalidResponse
        }
        let code = Self.integer(in: root, keys: ["code"]) ?? -1
        Self.collectionLog(collected ? "QQ 收藏歌单(旧接口)" : "QQ 取消收藏歌单(旧接口)", detail: "interface=fcg_qm_order_diss code=\(code)", failed: code != 0)
        if code == 1000 { throw APIError.unavailable }
        guard code == 0 else {
            let message = Self.text(in: root, keys: ["msg", "message"]) ?? "code \(code)"
            throw APIError.serverMessage(collected ? "QQ 收藏歌单失败（\(message)）" : "QQ 取消收藏失败（\(message)）")
        }
    }

    private init() {
        let configuration = URLSessionConfiguration.ephemeral
        // A bare `HTTPCookieStorage()` silently drops every cookie on iOS; use a
        // real (group-container) storage so the ptlogin session can be kept.
        cookieStorage = HTTPCookieStorage.sharedCookieStorage(forGroupContainerIdentifier: "moumusic.qqlogin")
        cookieStorage.cookieAcceptPolicy = .always
        configuration.httpCookieStorage = cookieStorage
        // Keep cookie ownership in this actor.  URLSession's automatic jar
        // handling can retain both a host-scoped qrsig and the replacement
        // .qq.com value, which makes ptqrlogin/check_sig see two signatures
        // and report a valid scan as an expired/invalid login.
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 45
        session = URLSession(configuration: configuration)

        let redirectConfiguration = URLSessionConfiguration.ephemeral
        redirectConfiguration.httpCookieStorage = cookieStorage
        redirectConfiguration.httpShouldSetCookies = false
        redirectConfiguration.httpCookieAcceptPolicy = .never
        redirectConfiguration.timeoutIntervalForRequest = 20
        redirectConfiguration.timeoutIntervalForResource = 45
        redirectSession = URLSession(
            configuration: redirectConfiguration,
            delegate: QQNoRedirectDelegate(),
            delegateQueue: nil
        )
    }

    // MARK: - 每日推荐（推荐页官方数据）

    /// QQ 官方「每日30首」：musicu `music.srfDissInfo.aiDissInfo /
    /// uniform_get_Dissinfo` 以 dirid=202 读账号当天的 AI 日推歌单
    /// （y.qq.com 网页版同款路由）。需要登录态：enc_host_uin 用
    /// 账号 euin。未登录/凭证不可用时返回空，由推荐页退回歌单
    /// 广场派生，不编造数据。歌曲行复用目录层解析，保证与搜索/
    /// 歌单详情同一套 Track 形态（音质元数据、songmid 等）。
    func dailyRecommendTracks(cookie: String) async -> [Track] {
        let auth: (uin: String, gtk: Int, hasCredential: Bool)
        do {
            auth = try collectionAuth(cookie: cookie)
        } catch {
            Self.collectionLog("QQ 每日30首跳过（无可用登录凭证）", detail: "interface=music.srfDissInfo.aiDissInfo/uniform_get_Dissinfo dirid=202", failed: true)
            return []
        }
        do {
            let euin = try await encryptedUIN(cookie: cookie, uin: auth.uin, gtk: auth.gtk)
            let data = try await musicuCollection(
                module: "music.srfDissInfo.aiDissInfo", method: "uniform_get_Dissinfo",
                param: ["dirid": 202, "enc_host_uin": euin,
                        "song_begin": 0, "song_num": 100,
                        "userinfo": 1, "tag": 1, "orderlist": 1, "onlysonglist": 0] as [String: Any],
                cookie: cookie, auth: auth, section: "每日30首", webComm: true)
            let rows = Self.collectionRows(in: data, keys: ["songlist", "list", "v_song", "songs"])
            var seen: Set<String> = []
            let tracks = rows.compactMap { LXCatalogService.parseTrack($0, source: .tx) }
                .filter { seen.insert($0.playbackKey).inserted }
            Self.collectionLog("QQ 每日30首(aiDissInfo)", detail: "interface=music.srfDissInfo.aiDissInfo/uniform_get_Dissinfo dirid=202 rows=\(rows.count) parsed=\(tracks.count) dataKeys=\(data.keys.sorted().joined(separator: ","))", failed: tracks.isEmpty)
            return tracks
        } catch {
            Self.collectionLog("QQ 每日30首读取失败", detail: "interface=music.srfDissInfo.aiDissInfo/uniform_get_Dissinfo dirid=202 error=\(error.localizedDescription)", failed: true)
            return []
        }
    }

    /// QQ Music's old `/portal/login.html` page was removed.  The supported
    /// QR route is QQ's ptlogin flow: request the image, poll ptqrlogin, then
    /// follow the returned authorization URL so the Music cookies are stored.
    func qrCode() async throws -> QRCodePayload {
        // A qrsig is single-use. Remove the previous value before requesting
        // a new image; otherwise cookie storage can send two signatures and
        // QQ may report a freshly scanned code as expired.
        for stale in cookieStorage.cookies ?? [] { cookieStorage.deleteCookie(stale) }
        deleteCookies(named: "qrsig")
        // The login page hands out pt_login_sig; ptqrlogin must echo it back as
        // login_sig, otherwise a scanned code is reported as already expired.
        if let xlogin = URL(string: "https://xui.ptlogin2.qq.com/cgi-bin/xlogin?appid=716027609&daid=383&style=33&login_text=%E7%99%BB%E5%BD%95&hide_title_bar=1&hide_border=1&target=self&s_url=https%3A%2F%2Fgraph.qq.com%2Foauth2.0%2Flogin_jump&pt_3rd_aid=100497308&theme=2&verify_theme=") {
            var loginPage = URLRequest(url: xlogin)
            loginPage.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            if let (_, pageResponse) = try? await redirectSession.data(for: loginPage) {
                collectCookies(from: pageResponse)
                if let sig = Self.cookieValue("pt_login_sig", from: pageResponse) {
                    setCookieValue(sig, for: "pt_login_sig")
                }
            }
        }
        var components = URLComponents(string: "https://ssl.ptlogin2.qq.com/ptqrshow")!
        components.queryItems = [
            URLQueryItem(name: "appid", value: "716027609"),
            URLQueryItem(name: "e", value: "2"),
            URLQueryItem(name: "l", value: "M"),
            URLQueryItem(name: "s", value: "3"),
            URLQueryItem(name: "d", value: "72"),
            URLQueryItem(name: "v", value: "4"),
            URLQueryItem(name: "t", value: String(format: "%.6f", Double.random(in: 0...1))),
            URLQueryItem(name: "daid", value: "383"),
            URLQueryItem(name: "pt_3rd_aid", value: "100497308")
        ]
        var request = URLRequest(url: components.url!)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://xui.ptlogin2.qq.com/", forHTTPHeaderField: "Referer")
        let (data, response) = try await redirectSession.data(for: request)
        // The ephemeral session normally stores Set-Cookie automatically, but
        // ptlogin may return the cookie on a response whose host differs from
        // the next polling host. Keep the response headers as the source of
        // truth so the later OAuth exchange receives the same session.
        collectCookies(from: response)
        if (response as? HTTPURLResponse)?.statusCode == 403 {
            throw APIError.qrCodeUnavailable
        }
        guard Self.isSuccess(response), let qrsig = Self.cookieValue("qrsig", from: response), !qrsig.isEmpty else {
            throw APIError.invalidResponse
        }
        // `ptqrlogin` returns the signature as a response cookie, but the
        // QR image request can be served by a different ptlogin host. Keep
        // the value in the shared cookie jar so the later `check_sig` OAuth
        // step sends the same qrsig instead of only the polling request.
        setCookieValue(qrsig, for: "qrsig")
        // QQ occasionally returns an HTML anti-bot page with HTTP 200. Never
        // pass that body to SwiftUI as a QR image, otherwise the sheet remains
        // blank with an endless spinner.
        guard Self.looksLikeImage(data) else { throw APIError.qrCodeUnavailable }
        return QRCodePayload(imageData: data, qrsig: qrsig)
    }

    func poll(qrsig: String) async throws -> QRStatus {
        // Keep the signature in the shared jar as well as on this request.
        // A reused polling task can otherwise reach check_sig without the
        // qrsig cookie and QQ reports a false login failure.
        setCookieValue(qrsig, for: "qrsig")
        var components = URLComponents(string: "https://ssl.ptlogin2.qq.com/ptqrlogin")!
        components.queryItems = [
            URLQueryItem(name: "u1", value: "https://graph.qq.com/oauth2.0/login_jump"),
            URLQueryItem(name: "ptqrtoken", value: String(Self.hash33(qrsig))),
            URLQueryItem(name: "ptredirect", value: "0"),
            URLQueryItem(name: "h", value: "1"),
            URLQueryItem(name: "t", value: "1"),
            URLQueryItem(name: "g", value: "1"),
            URLQueryItem(name: "from_ui", value: "1"),
            URLQueryItem(name: "ptlang", value: "2052"),
            URLQueryItem(name: "action", value: "0-0-\(Int(Date().timeIntervalSince1970 * 1000))"),
            URLQueryItem(name: "js_ver", value: "22080914"),
            URLQueryItem(name: "js_type", value: "1"),
            URLQueryItem(name: "login_sig", value: cookieValue("pt_login_sig") ?? ""),
            URLQueryItem(name: "pt_uistyle", value: "40"),
            URLQueryItem(name: "aid", value: "716027609"),
            URLQueryItem(name: "daid", value: "383"),
            URLQueryItem(name: "pt_3rd_aid", value: "100497308"),
            // QQ's current ptlogin client sends this value when it requests
            // the third-party login jump.  Omitting it can still return a
            // valid-looking `0` callback, but the following check_sig chain
            // then ends without the skey/p_skey cookies needed by Music.
            URLQueryItem(name: "o1vId", value: "49283d5cbb01a744d46314da4608d929")
        ]
        var request = URLRequest(url: components.url!)
        var pollCookie = "qrsig=\(qrsig)"
        if let sig = cookieValue("pt_login_sig") { pollCookie += "; pt_login_sig=\(sig)" }
        request.setValue(pollCookie, forHTTPHeaderField: "Cookie")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://xui.ptlogin2.qq.com/", forHTTPHeaderField: "Referer")
        let (data, response) = try await redirectSession.data(for: request)
        collectCookies(from: response)
        guard Self.isSuccess(response), let body = String(data: data, encoding: .utf8) else {
            throw APIError.invalidResponse
        }

        guard let parsed = Self.parsePTUI(body) else { throw APIError.invalidResponse }
        let status = parsed.code
        if status != "66" {
            let preview = String(body.prefix(160))
            Task { @MainActor in
                DiagnosticLogStore.shared.append(level: .info, category: "QQ 音乐登录", message: "扫码状态 \(status)", detail: preview, runCategory: .network)
            }
        }
        switch status {
        case "66": return .waiting
        case "67": return .scanned
        // QQ uses 65 for the normal timeout and 68 when the QR token is
        // invalidated/replaced (for example after a second refresh). Both
        // states must clear the polling generation and create a new image;
        // treating 68 as waiting leaves the sheet stuck on an old QR code.
        case "65", "68": return .expired
        case "0":
            guard let jumpURL = parsed.url else {
                Self.oauthLog("ptui 缺少跳转地址", String(body.prefix(240)))
                throw APIError.oauthFailed
            }
            do {
                try await completeOAuth(redirectURL: jumpURL)
            } catch {
                Self.oauthLog("completeOAuth 抛出错误", "\(error) | \(error.localizedDescription)")
                throw error
            }
            let cookie = cookieHeader()
            guard !cookie.isEmpty else { throw APIError.unavailable }
            return .success(cookie: cookie)
        default:
            return .waiting
        }
    }

    /// Finish QQ's QR authorization and exchange the OAuth code for a Music
    /// session key. QQ's `login_jump` response is a redirect chain: every
    /// response can add another `skey`/`p_skey` cookie, so parsing only the
    /// first URL and calling a hard-coded `check_sig` endpoint loses the
    /// session that the Music API needs.
    private func completeOAuth(redirectURL: URL) async throws {
        var currentURL = redirectURL

        // The redirect delegate intentionally exposes each response. Do not
        // replace this with URLSession's automatic redirect handling: the
        // intermediate Set-Cookie headers are part of the QQ login session.
        for _ in 0..<6 {
            var request = URLRequest(url: currentURL)
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            request.setValue("https://xui.ptlogin2.qq.com/", forHTTPHeaderField: "Referer")
            // check_sig needs every ptlogin cookie from the poll response
            // (supertoken, pt_oauth_token, ...), not only the account keys.
            request.setValue(fullCookieHeader(), forHTTPHeaderField: "Cookie")
            let (_, response) = try await redirectSession.data(for: request)
            collectCookies(from: response)
            if let h = response as? HTTPURLResponse {
                Self.oauthLog("check_sig 跳转", "host=\(currentURL.host ?? "-") http=\(h.statusCode) setcookie=\((h.allHeaderFields["Set-Cookie"] as? String ?? "").split(separator: ",").compactMap { $0.split(separator: "=").first.map { String($0).trimmingCharacters(in: .whitespaces) } }.filter { !$0.contains(" ") }.joined(separator: "/")) sent=\(fullCookieHeader().split(separator: ";").count) next=\(h.value(forHTTPHeaderField: "Location").flatMap { URL(string: $0)?.host } ?? "-")")
            }

            guard let http = response as? HTTPURLResponse,
                  (300...399).contains(http.statusCode),
                  let location = http.value(forHTTPHeaderField: "Location"),
                  !location.isEmpty else { break }

            if let absolute = URL(string: location), absolute.scheme != nil {
                currentURL = absolute
            } else if let resolved = URL(string: location, relativeTo: currentURL) {
                currentURL = resolved
            } else {
                break
            }
        }

        let credential = cookieValue("qqmusic_key")
            ?? cookieValue("p_skey")
            ?? cookieValue("skey")
            ?? ""
        Self.oauthLog("check_sig 完成", "credential=\(credential.isEmpty ? "无" : "有") cookies=\(cookieHeader(includeQRSig: true).split(separator: ";").compactMap { $0.split(separator: "=").first.map { String($0).trimmingCharacters(in: .whitespaces) } }.joined(separator: ","))")
        guard !credential.isEmpty else { throw APIError.oauthFailed }

        // The web player's own authorize call uses the get_user_info scope; the
        // broader "all" scope is kept as a fallback because graph.qq.com
        // answers error=100035 for parameter sets it does not accept.
        let variants: [(scope: String, openapi: String)] = [
            ("get_user_info,get_app_friends", "1010_1030"),
            ("get_user_info,get_app_friends", "80901010_1030"),
            ("all", "80901010_1030")
        ]
        var foundCode: String?
        for variant in variants {
            let fields: [String: String] = [
                "response_type": "code",
                "client_id": "100497308",
                "redirect_uri": "https://y.qq.com/portal/wx_redirect.html?login_type=1&surl=https://y.qq.com/",
                "scope": variant.scope,
                "state": "state",
                "switch": "",
                "from_ptlogin": "1",
                "src": "1",
                "update_auth": "1",
                "openapi": variant.openapi,
                "g_tk": String(Self.hash5381(credential)),
                "auth_time": String(Int(Date().timeIntervalSince1970 * 1000)),
                "ui": "DFEC5395-9E69-4D3E-96A6-300BB770874D"
            ]

            var authRequest = URLRequest(url: URL(string: "https://graph.qq.com/oauth2.0/authorize")!)
            authRequest.httpMethod = "POST"
            authRequest.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            authRequest.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            authRequest.setValue("https://graph.qq.com/oauth2.0/show?which=Login&display=pc&client_id=100497308", forHTTPHeaderField: "Referer")
            authRequest.setValue("https://graph.qq.com", forHTTPHeaderField: "Origin")
            authRequest.setValue(fullCookieHeader(), forHTTPHeaderField: "Cookie")
            authRequest.httpBody = Self.formEncode(fields).data(using: .utf8)
            let (authData, authResponse) = try await redirectSession.data(for: authRequest)
            collectCookies(from: authResponse)

            let authStatus = (authResponse as? HTTPURLResponse)?.statusCode ?? -1
            let authLocation = ((authResponse as? HTTPURLResponse)?.value(forHTTPHeaderField: "Location") ?? "").components(separatedBy: "code=").first ?? ""
            if let authHTTP = authResponse as? HTTPURLResponse,
               let code = Self.extractCode(from: authData, response: authHTTP), !code.isEmpty {
                foundCode = code
                Self.oauthLog("authorize 成功", "scope=\(variant.scope) openapi=\(variant.openapi)")
                break
            }
            Self.oauthLog("authorize 未取得 code", "scope=\(variant.scope) openapi=\(variant.openapi) http=\(authStatus) location=\(authLocation) body=\(String(data: authData.prefix(160), encoding: .utf8) ?? "")")
        }
        guard let code = foundCode else { throw APIError.oauthFailed }
        let loginPayload: [String: Any] = [
            // Match the current QQ Music web-client envelope. The older
            // tmeLoginType form can return HTTP 200 without issuing a
            // musickey/uin, which leaves the app showing “凭证获取失败”.
            "comm": ["g_tk": 5381, "platform": "yqq", "ct": 24, "cv": 0],
            "req": [
                "module": "QQConnectLogin.LoginServer",
                "method": "QQLogin",
                "param": ["code": code]
            ]
        ]
        var loginRequest = URLRequest(url: URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg")!)
        loginRequest.httpMethod = "POST"
        loginRequest.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        loginRequest.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        loginRequest.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        loginRequest.setValue(cookieHeader(), forHTTPHeaderField: "Cookie")
        loginRequest.httpBody = try JSONSerialization.data(withJSONObject: loginPayload)
        let (loginData, loginResponse) = try await session.data(for: loginRequest)
        collectCookies(from: loginResponse)

        guard Self.isSuccess(loginResponse) else {
            Self.oauthLog("musicu 登录 HTTP 失败", "http=\((loginResponse as? HTTPURLResponse)?.statusCode ?? -1)")
            throw APIError.oauthFailed
        }
        guard let root = try? JSONSerialization.jsonObject(with: loginData) as? [String: Any] else {
            Self.oauthLog("musicu 响应不是 JSON", "")
            throw APIError.oauthFailed
        }
        do {
            let req = root["req"] as? [String: Any]
            let dataKeys = ((req?["data"] as? [String: Any]) ?? [:]).keys.sorted().joined(separator: ",")
            Self.oauthLog("musicu 登录响应", "top=\(root.keys.sorted().joined(separator: ",")) req.code=\(String(describing: req?["code"] ?? "-")) data=\(dataKeys)")
        }

        let responseContainers: [[String: Any]] = [
            (root["req"] as? [String: Any])?["data"] as? [String: Any],
            (root["req_0"] as? [String: Any])?["data"] as? [String: Any],
            root["data"] as? [String: Any]
        ].compactMap { $0 }

        if let codeValue = Self.firstInteger(in: root, containers: ["req", "req_0"], keys: ["code", "ret"]),
           codeValue != 0 {
            throw APIError.oauthFailed
        }

        for data in responseContainers {
            if let musicKey = Self.text(data["musickey"]), !musicKey.isEmpty {
                setCookieValue(musicKey, for: "musickey")
                setCookieValue(musicKey, for: "qm_keyst")
                setCookieValue(musicKey, for: "qqmusic_key")
            }
            if let musicID = Self.text(data["str_musicid"]) ?? Self.text(data["musicid"]), !musicID.isEmpty {
                setCookieValue(musicID, for: "uin")
                setCookieValue(musicID, for: "str_musicid")
            }
            // Keep the full credential set QQ issues here: encryptUin
            // keys the collection modules, and openid/refresh_token/
            // refresh_key are what musickey renewal needs later.
            // Dropping them (the old behaviour) left QR sessions with
            // no euin and no way to renew an expired key.
            for key in ["encryptUin", "openid", "unionid", "refresh_token", "refresh_key", "musickeyCreateTime", "keyExpiresIn"] {
                if let value = Self.text(data[key]), !value.isEmpty {
                    setCookieValue(value, for: key)
                }
            }
            if let euin = Self.text(data["encryptUin"]), !euin.isEmpty {
                setCookieValue(euin, for: "euin")
            }
            if let loginType = Self.integer(in: data, keys: ["loginType"]), (1...2).contains(loginType) {
                setCookieValue(String(loginType), for: "music_login_type")
                setCookieValue(String(loginType), for: "tmeLoginType")
            }
        }

        // The response shape has changed between QQ Music web clients.  Some
        // builds put `musickey` below an extra `data/result` wrapper instead
        // of req.data.  Walk the already decoded response as a fallback so a
        // successful QR scan is not reported as “credential acquisition
        // failed” only because the wrapper changed.
        var nestedMusicKey: String?
        var nestedMusicID: String?
        func collectCredentials(_ value: Any) {
            if let dictionary = value as? [String: Any] {
                for (key, child) in dictionary {
                    switch key.lowercased() {
                    case "musickey", "qm_keyst", "qqmusic_key", "music_key":
                        if nestedMusicKey == nil, let value = Self.text(child), !value.isEmpty {
                            nestedMusicKey = value
                        }
                    case "musicid", "uin", "loginuin", "qqmusic_uin":
                        if nestedMusicID == nil,
                           let value = Self.text(child),
                           Self.isUsableAccountID(value) {
                            nestedMusicID = value
                        }
                    default:
                        break
                    }
                    collectCredentials(child)
                }
            } else if let array = value as? [Any] {
                array.forEach(collectCredentials)
            }
        }
        collectCredentials(root)
        if let nestedMusicKey, !nestedMusicKey.isEmpty {
            setCookieValue(nestedMusicKey, for: "musickey")
            setCookieValue(nestedMusicKey, for: "qm_keyst")
            setCookieValue(nestedMusicKey, for: "qqmusic_key")
        }
        if let nestedMusicID, !nestedMusicID.isEmpty {
            setCookieValue(nestedMusicID, for: "uin")
        }

        guard Self.hasMusicCredential(Self.cookieFields(cookieHeader())) else {
            throw APIError.oauthFailed
        }
        Self.oauthLog("登录凭证完整性", Self.credentialCompleteness(cookie: cookieHeader()).logDetail)
    }

    /// Resolve an authorized QQ Music URL through the account session. A
    /// missing/paid URL is reported to the caller so automatic playback can
    /// fall back to enabled LX sources instead of playing a preview segment.
    func musicURL(songMid: String, mediaMid: String?, quality: String,
                  cookie: String) async throws -> ResolvedAudio {
        let fields = Self.cookieFields(cookie)
        let uin = fields["qqmusic_uin"] ?? fields["uin"] ?? "0"
        let guid = String(Int.random(in: 100_000_000...2_000_000_000))
        let fileID = mediaMid?.isEmpty == false ? mediaMid! : songMid
        let file = Self.filename(for: quality, mediaMid: fileID)
        let requestBody: [String: Any] = [
            "comm": [
                "cv": 4747474,
                "ct": 24,
                "format": "json",
                "inCharset": "utf-8",
                "outCharset": "utf-8",
                "notice": 0,
                "platform": "yqq.json",
                "needNewCode": 1,
                "uin": Int(uin) ?? 0
            ],
            "req_1": [
                "module": "vkey.GetVkeyServer",
                "method": "CgiGetVkey",
                "param": [
                    "filename": [file],
                    "guid": guid,
                    "songmid": [songMid],
                    "songtype": [0],
                    "uin": uin,
                    "loginflag": 1,
                    "platform": "20"
                ]
            ]
        ]
        let endpoint = URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg")!
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.httpBody = try JSONSerialization.data(withJSONObject: requestBody, options: [])
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
        request.setValue("https://y.qq.com/portal/player.html", forHTTPHeaderField: "Referer")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")

        let (data, response) = try await session.data(for: request)
        guard Self.isSuccess(response),
              let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw APIError.invalidResponse
        }
        let container = (root["req_1"] as? [String: Any])
            ?? (root["req_0"] as? [String: Any])
        let payload = container?["data"] as? [String: Any]
        let info = (payload?["midurlinfo"] as? [[String: Any]])?.first
        guard let path = Self.text(info?["purl"]), !path.isEmpty else {
            // An empty purl is QQ's silent refusal, and its cause
            // is in the codes: container code 1000 means the
            // login was not accepted, while the per-file result
            // names the refusal (104003 no permission, 104013
            // device restricted). Blaming the login for a tier
            // the account may not play sent users to re-login
            // for nothing.
            let containerCode = container.flatMap { Self.integer(in: $0, keys: ["code"]) }
            let rootCode = Self.integer(in: root, keys: ["code"])
            let result = info.flatMap { Self.integer(in: $0, keys: ["result"]) }
            Self.collectionLog("QQ 播放地址被拒",
                detail: "quality=\(quality) code=\(containerCode ?? rootCode ?? -1) result=\(result ?? -1)",
                failed: true)
            if containerCode == 1000 || rootCode == 1000 {
                throw APIError.unavailable
            }
            switch result {
            case 104003:
                throw APIError.noPermission
            case 104013:
                throw APIError.deviceRestricted
            case let code? where code != 0:
                throw APIError.refused(code)
            default:
                throw APIError.fileUnavailable
            }
        }
        let rawURL: String
        if let absolute = URL(string: path), absolute.scheme != nil {
            rawURL = path
        } else if let host = (payload?["sip"] as? [String])?.first, !host.isEmpty {
            rawURL = host + path
        } else {
            throw APIError.fileUnavailable
        }
        guard let url = URL(string: rawURL.replacingOccurrences(of: "http://", with: "https://")),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw APIError.invalidResponse
        }
        // The requested filename is only a request. If QQ omits the returned
        // filename, there is no evidence that the server honoured it.
        let returnedQuality = Self.text(info?["filename"])
            .map { Self.quality(forFilename: $0) } ?? "unknown"
        return ResolvedAudio(url: url, quality: returnedQuality)
    }

    func profile(cookie: String) async throws -> Profile {
        let cookieFields = Self.cookieFields(cookie)
        guard Self.hasMusicCredential(cookieFields) else {
            throw APIError.unavailable
        }

        let accountID = Self.accountID(from: cookieFields)
        guard !accountID.isEmpty else {
            throw APIError.unavailable
        }

        // The old endpoint accepts the request only with the same identity
        // parameters used by QQ Music's web client.  A bare request often
        // returns {code: 1000, data: {}} even for a valid session.
        var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "cid", value: "205360838"),
            URLQueryItem(name: "userid", value: accountID),
            URLQueryItem(name: "reqfrom", value: "1"),
            // The profile endpoint follows the web client's fixed public
            // g_tk value. Hashing a rotated credential here makes a valid
            // session look like an empty profile on some QQ accounts.
            URLQueryItem(name: "g_tk", value: "5381"),
            URLQueryItem(name: "loginUin", value: accountID),
            URLQueryItem(name: "hostUin", value: "0"),
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "inCharset", value: "utf8"),
            URLQueryItem(name: "outCharset", value: "utf-8"),
            URLQueryItem(name: "notice", value: "0"),
            URLQueryItem(name: "platform", value: "yqq.json"),
            URLQueryItem(name: "needNewCode", value: "0")
        ]

        var request = URLRequest(url: components.url!)
        request.timeoutInterval = 20
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
        request.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")

        let (data, response) = try await session.data(for: request)
        collectCookies(from: response)
        guard (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) == true,
               let object = Self.jsonObject(from: data) else {
            throw APIError.invalidResponse
        }

        // code 1000 is returned when this legacy profile endpoint is
        // unavailable.  It does not invalidate a cookie that already has a
        // QQ Music credential; Beans uses the same fallback behaviour.
        if let code = Self.integer(in: object, keys: ["code"]), code != 0 && code != 1000 {
            throw APIError.unavailable
        }

        let dataObject = object["data"] as? [String: Any] ?? object
        let info = ((dataObject["mymusic"] as? [String: Any])?["info"] as? [String: Any])
            ?? (dataObject["info"] as? [String: Any])
            ?? dataObject["user"] as? [String: Any]
            ?? dataObject["profile"] as? [String: Any]
            ?? dataObject
        let id = Self.text(in: info, keys: ["uin", "uid", "user_id", "loginUin"]) ?? accountID
        var name = Self.text(in: info, keys: ["nick", "nickname", "name", "nickName"])
        var avatar = Self.text(in: info, keys: ["logo", "avatar", "avatarUrl", "avatar_url"])
        // Legacy endpoint returned no nickname (code 1000): ask the base-info service, the way
        // the open-source listen1 client resolves QQ users.
        if name == nil || avatar == nil,
           let base = await baseUserInfo(uin: Self.normalizedAccountID(accountID), cookie: cookie) {
            name = name ?? base.nick
            avatar = avatar ?? base.avatar
        }
        let finalName = name ?? "QQ 音乐用户 \(Self.normalizedAccountID(accountID))"
        let creator = (dataObject["creator"] as? [String: Any]) ?? info
        return Profile(
            id: id, name: finalName, avatarURL: avatar,
            refreshedCookie: Self.mergedCookie(
                original: cookie,
                response: response as? HTTPURLResponse
            ),
            level: Self.integer(in: creator, keys: ["lvinfo", "level", "grade"]) ?? 0,
            fans: Self.integer(in: creator, keys: ["fansnum", "fans", "follower"]),
            follows: Self.integer(in: creator, keys: ["follownum", "follow", "following"]),
            listenSongs: Self.listenCount(in: [creator, info, dataObject])
        )
    }

    /// Cumulative listen count from whichever homepage container carries
    /// it. The legacy homepage has named this field several ways over the
    /// years; absence stays nil so the UI can fall back honestly.
    private static func listenCount(in containers: [[String: Any]]) -> Int? {
        let keys = ["listennum", "listen_num", "listen", "playnum", "play_num",
                    "playcount", "play_count", "totalplay", "listen_songs",
                    "songnum", "musictotal"]
        for container in containers {
            if let value = integer(in: container, keys: keys) { return value }
            if let nested = container["mymusic"] as? [String: Any],
               let value = integer(in: nested, keys: keys) { return value }
        }
        return nil
    }

    private func baseUserInfo(uin: String, cookie: String) async -> (nick: String?, avatar: String?)? {
        guard !uin.isEmpty else { return nil }
        let payload: [String: Any] = [
            "comm": ["ct": 24, "cv": 0],
            "base": ["module": "userInfo.BaseUserInfoServer", "method": "get_user_baseinfo_v2",
                     "param": ["vec_uin": [uin]]]
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return nil }
        var request = URLRequest(url: URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.httpBody = body
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
        request.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        guard let (data, _) = try? await session.data(for: request),
              let root = Self.jsonObject(from: data),
              let map = ((root["base"] as? [String: Any])?["data"] as? [String: Any])?["map_userinfo"] as? [String: Any],
              let info = (map[uin] as? [String: Any]) ?? (map.values.first as? [String: Any]) else { return nil }
        let nick = Self.text(in: info, keys: ["nick", "nickname"])
        let avatar = Self.text(in: info, keys: ["headurl", "logo"])?.replacingOccurrences(of: "http://", with: "https://")
        return (nick, avatar)
    }

    private static func jsonObject(from data: Data) -> [String: Any]? {
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return object
        }
        guard let text = String(data: data, encoding: .utf8),
              let start = text.firstIndex(of: "{"),
              let end = text.lastIndex(of: "}") else { return nil }
        return try? JSONSerialization.jsonObject(
            with: Data(text[start...end].utf8)
        ) as? [String: Any]
    }

    private static func text(in object: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let value = object[key] as? String,
               !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return value
            }
            if let value = object[key] as? NSNumber { return value.stringValue }
        }
        return nil
    }

    private static func integer(in object: [String: Any], keys: [String]) -> Int? {
        for key in keys {
            if let value = object[key] as? NSNumber { return value.intValue }
            if let value = object[key] as? String, let number = Int(value) { return number }
        }
        return nil
    }

    private static func isSuccess(_ response: URLResponse) -> Bool {
        (response as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } == true
    }

    private static func cookieValue(_ name: String, from response: URLResponse) -> String? {
        guard let http = response as? HTTPURLResponse else { return nil }
        for (key, value) in http.allHeaderFields {
            guard String(describing: key).lowercased() == "set-cookie" else { continue }
            let text = String(describing: value)
            for item in text.split(separator: ",") {
                let pair = item.split(separator: ";", maxSplits: 1).first ?? ""
                let fields = pair.split(separator: "=", maxSplits: 1).map(String.init)
                if fields.count == 2, fields[0].trimmingCharacters(in: .whitespaces) == name {
                    return fields[1]
                }
            }
        }
        return nil
    }

    private static func firstInteger(
        in object: [String: Any],
        containers: [String],
        keys: [String]
    ) -> Int? {
        for container in containers {
            if let nested = object[container] as? [String: Any],
               let value = integer(in: nested, keys: keys) {
                return value
            }
        }
        return integer(in: object, keys: keys)
    }

    private static func accountID(from fields: [String: String]) -> String {
        for key in ["uin", "p_uin", "pt2gguin", "qqmusic_uin", "loginUin"] {
            guard let value = fields[key], isUsableAccountID(value) else { continue }
            return normalizedAccountID(value)
        }
        return ""
    }

    private static func normalizedAccountID(_ value: String) -> String {
        value.hasPrefix("o") ? String(value.dropFirst()) : value
    }

    private static func isUsableAccountID(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let normalized = normalizedAccountID(trimmed)
        return normalized != "0"
            && normalized.lowercased() != "null"
            && normalized.lowercased() != "undefined"
    }

    /// Credential used for g_tk hashing: every key `hasMusicCredential`
    /// accepts, in the web client's preference order. Missing `qm_keyst`
    /// here hashed an empty string and made the legacy collection cgi
    /// reject otherwise valid sessions with code 4000.
    private static func musicCredential(in fields: [String: String]) -> String {
        for key in ["qqmusic_key", "qm_keyst", "musickey", "music_key", "wxskey", "wx_skey",
                    "p_skey", "skey", "psrf_access_token", "psrf_qq_access_token"] {
            if let value = fields[key], !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return value
            }
        }
        return ""
    }

    private static func hasMusicCredential(_ fields: [String: String]) -> Bool {
        ["qqmusic_key", "qm_keyst", "musickey", "music_key", "p_skey", "skey", "wxskey", "wx_skey",
         "psrf_access_token", "psrf_qq_access_token"]
            .contains { key in
                guard let value = fields[key] else { return false }
                return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
    }

    private static func text(_ value: Any?) -> String? {
        if let value = value as? String, !value.isEmpty { return value }
        if let value = value as? NSNumber { return value.stringValue }
        return nil
    }

    private static func parsePTUI(_ body: String) -> (code: String, url: URL?)? {
        let fields = callbackFields(body)
        guard fields.count >= 3, let code = fields.first else { return nil }
        let candidate = fields.dropFirst().first(where: { $0.hasPrefix("http") })
        return (code, candidate.flatMap(URL.init(string:)))
    }

    private static func extractCode(from urlString: String) -> String? {
        guard let url = URL(string: urlString),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        return components.queryItems?.first(where: { $0.name == "code" })?.value
    }

    /// `graph.qq.com` normally returns the OAuth code in a 302 Location
    /// header. Some edge nodes answer with a 200 HTML page containing the
    /// same redirect URL instead. Accept both forms, but never treat an
    /// arbitrary response body as a credential.
    private static func extractCode(from data: Data, response: HTTPURLResponse) -> String? {
        if let location = response.value(forHTTPHeaderField: "Location"),
           let code = extractCode(from: location),
           !code.isEmpty {
            return code
        }

        guard let body = String(data: data, encoding: .utf8), !body.isEmpty else { return nil }
        let candidates = [body, body.replacingOccurrences(of: "&amp;", with: "&")]
        for candidate in candidates {
            if let match = candidate.range(of: #"(?:[?&])code=([^&#\"'\s<>]+)"#, options: .regularExpression) {
                let fragment = String(candidate[match])
                let value = fragment
                    .split(separator: "=", maxSplits: 1)
                    .dropFirst()
                    .first.map(String.init) ?? ""
                if let decoded = value.removingPercentEncoding, !decoded.isEmpty {
                    return decoded
                }
            }
        }
        return nil
    }

    private static func formEncode(_ fields: [String: String]) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return fields.map { key, value in
            let escapedKey = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
            let escapedValue = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            return "\(escapedKey)=\(escapedValue)"
        }.joined(separator: "&")
    }

    private static func looksLikeImage(_ data: Data) -> Bool {
        let bytes = [UInt8](data.prefix(12))
        if bytes.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return true }
        if bytes.starts(with: [0xFF, 0xD8, 0xFF]) { return true }
        if bytes.starts(with: [0x47, 0x49, 0x46, 0x38]) { return true }
        return bytes.count >= 12 && Array(bytes[0...3]) == [0x52, 0x49, 0x46, 0x46]
            && Array(bytes[8...11]) == [0x57, 0x45, 0x42, 0x50]
    }

    private static func callbackFields(_ body: String) -> [String] {
        guard let start = body.firstIndex(of: "("),
              let end = body.lastIndex(of: ")"), start < end else { return [] }
        let payload = body[body.index(after: start)..<end]
        return payload.split(separator: ",", omittingEmptySubsequences: false).map { value in
            var item = String(value).trimmingCharacters(in: .whitespacesAndNewlines)
            if item.hasPrefix("'") && item.hasSuffix("'") && item.count >= 2 {
                item.removeFirst()
                item.removeLast()
            } else if item.hasPrefix("\"") && item.hasSuffix("\"") && item.count >= 2 {
                item.removeFirst()
                item.removeLast()
            }
            return item
                .replacingOccurrences(of: "\\'", with: "'")
                .replacingOccurrences(of: "\\\"", with: "\"")
        }
    }

    private static func hash33(_ value: String) -> Int {
        var result: Double = 0
        for unit in value.utf16 {
            result += Double(toInt32Shift(result)) + Double(unit)
        }
        return Int(toInt32(result) & 0x7FFF_FFFF)
    }

    private static func oauthLog(_ message: String, _ detail: String) {
        Task { @MainActor in
            DiagnosticLogStore.shared.append(level: .warning, category: "QQ 音乐登录", message: message, detail: detail, runCategory: .network)
        }
    }

    private static func hash5381(_ value: String) -> Int {
        var result: Double = 5381
        for unit in value.utf16 {
            result += Double(toInt32Shift(result)) + Double(unit)
        }
        return Int(toInt32(result) & 0x7FFF_FFFF)
    }

    private static func toInt32Shift(_ value: Double) -> Int32 {
        Int32(bitPattern: toUInt32(value) &* 32)
    }

    private static func toInt32(_ value: Double) -> Int32 {
        Int32(bitPattern: toUInt32(value))
    }

    private static func toUInt32(_ value: Double) -> UInt32 {
        var remainder = value.truncatingRemainder(dividingBy: 4_294_967_296)
        if remainder < 0 { remainder += 4_294_967_296 }
        return UInt32(remainder)
    }

    private func collectCookies(from response: URLResponse) {
        guard let http = response as? HTTPURLResponse,
              let url = http.url else { return }
        var headers: [String: String] = [:]
        for (key, value) in http.allHeaderFields {
            headers[String(describing: key)] = String(describing: value)
        }
        for cookie in HTTPCookie.cookies(withResponseHeaderFields: headers, for: url) {
            cookieStorage.setCookie(cookie)
        }
    }

    private func cookieValue(_ name: String) -> String? {
        let candidates = cookieStorage.cookies?.filter { $0.name == name } ?? []
        return candidates.sorted { lhs, rhs in
            // Prefer the broad QQ-domain value because the flow crosses from
            // ptlogin2.qq.com to graph.qq.com and y.qq.com.
            let lhsBroad = Self.isBroadQQDomain(lhs.domain)
            let rhsBroad = Self.isBroadQQDomain(rhs.domain)
            if lhsBroad != rhsBroad { return lhsBroad }
            if lhs.path.count != rhs.path.count { return lhs.path.count > rhs.path.count }
            return lhs.domain.count < rhs.domain.count
        }.first?.value
    }

    private func setCookieValue(_ value: String, for name: String) {
        deleteCookies(named: name)
        guard let cookie = HTTPCookie(properties: [
            .domain: ".qq.com",
            .path: "/",
            .name: name,
            .value: value
        ]) else { return }
        cookieStorage.setCookie(cookie)
    }

    private func fullCookieHeader() -> String {
        var byName: [String: HTTPCookie] = [:]
        for cookie in cookieStorage.cookies ?? [] {
            if let current = byName[cookie.name], !Self.preferCookie(cookie, over: current) { continue }
            byName[cookie.name] = cookie
        }
        return byName.values.map { "\($0.name)=\($0.value)" }.sorted().joined(separator: "; ")
    }

    private func cookieHeader(includeQRSig: Bool = false) -> String {
        let allowed = Set([
            // Keep the same identity/credential set as the QQ web client.
            // In particular, `skey` is the credential returned by some
            // check_sig variants; dropping it here makes graph.qq.com reject
            // an otherwise successful QR scan.
            "uin", "wxuin", "p_uin", "wxopenid", "skey", "p_skey",
            "pt2gguin", "pt4_token", "qqmusic_uin", "qqmusic_key", "qm_keyst",
            "music_key", "wxskey", "wx_skey", "musickey", "musicid", "loginUin",
            "pskey", "pt_login_sig", "pt4_aid", "ptnick", "nick", "nickname",
            "psrf_access_token", "psrf_qq_access_token", "psrf_qqopenid",
            // Full credential set: euin keys the collection modules and
            // the refresh fields are what musickey renewal needs. The
            // old allow-list dropped all of these after QR login.
            "str_musicid", "encryptUin", "euin", "openid", "unionid",
            "refresh_token", "refresh_key", "musickeyCreateTime", "keyExpiresIn",
            "music_login_type", "tmeLoginType",
            "psrf_qqrefresh_token", "psrf_qqunionid", "psrf_musickey_createtime",
            "wxrefresh_token", "wxunionid"
        ])
        var selected: [String: HTTPCookie] = [:]
        for cookie in cookieStorage.cookies ?? [] where allowed.contains(cookie.name) {
            guard let current = selected[cookie.name] else {
                selected[cookie.name] = cookie
                continue
            }
            if Self.preferCookie(cookie, over: current) {
                selected[cookie.name] = cookie
            }
        }
        var pairs = selected.values.map { "\($0.name)=\($0.value)" }
        if includeQRSig, let qrsig = cookieValue("qrsig"), !qrsig.isEmpty {
            pairs.insert("qrsig=\(qrsig)", at: 0)
        }
        return pairs
            .sorted()
            .joined(separator: "; ")
    }

    private func deleteCookies(named name: String) {
        for cookie in cookieStorage.cookies ?? [] where cookie.name == name {
            cookieStorage.deleteCookie(cookie)
        }
    }

    private static func isBroadQQDomain(_ domain: String) -> Bool {
        domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")) == "qq.com"
    }

    private static func preferCookie(_ candidate: HTTPCookie, over current: HTTPCookie) -> Bool {
        let candidateBroad = isBroadQQDomain(candidate.domain)
        let currentBroad = isBroadQQDomain(current.domain)
        if candidateBroad != currentBroad { return candidateBroad }
        if candidate.path.count != current.path.count { return candidate.path.count > current.path.count }
        return candidate.domain.count < current.domain.count
    }

    private static func mergedCookie(original: String, response: HTTPURLResponse?) -> String? {
        guard let response, let url = response.url else { return nil }
        // Parse Set-Cookie with HTTPCookie: splitting the combined
        // header on "," corrupts values whose Expires attribute
        // contains a comma and silently drops rotated credentials.
        var headers: [String: String] = [:]
        for (key, value) in response.allHeaderFields {
            headers[String(describing: key)] = String(describing: value)
        }
        let cookies = HTTPCookie.cookies(withResponseHeaderFields: headers, for: url)
        guard !cookies.isEmpty else { return nil }
        var values = cookieFields(original)
        for cookie in cookies where !cookie.value.isEmpty {
            values[cookie.name] = cookie.value
        }
        return values.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
    }

    private static func cookieFields(_ cookie: String) -> [String: String] {
        cookie.split(separator: ";").reduce(into: [String: String]()) { result, item in
            let pair = item.split(separator: "=", maxSplits: 1).map(String.init)
            guard pair.count == 2 else { return }
            result[pair[0].trimmingCharacters(in: .whitespaces)] = pair[1]
        }
    }

    /// QQ's file-name prefixes per tier (as used by the open-source QQMusicApi client): AI00 臻品母带,
    /// Q000 臻品音质 (Hi-Res), Q001 臻品全景声 5.1, D004 杜比全景声 (mp4), F000 FLAC, M800 / M500 MP3.
    /// A tier the song or the account does not have simply comes back without a URL.
    private static func filename(for quality: String, mediaMid: String) -> String {
        switch quality.lowercased() {
        case "master", "jymaster":
            return "AI00\(mediaMid).flac"
        case "hires", "flac24bit", "flac24":
            return "Q000\(mediaMid).flac"
        case "atmos", "surround":
            return "Q001\(mediaMid).flac"
        case "dolby":
            return "D004\(mediaMid).mp4"
        case "flac", "lossless":
            return "F000\(mediaMid).flac"
        case "exhigh", "higher", "320k", "320":
            return "M800\(mediaMid).mp3"
        default:
            return "M500\(mediaMid).mp3"
        }
    }

    static func quality(forFilename filename: String) -> String {
        let value = filename.uppercased()
        if value.hasPrefix("AI00") { return "jymaster" }
        if value.hasPrefix("Q000") { return "flac24bit" }
        if value.hasPrefix("Q001") { return "atmos" }
        if value.hasPrefix("D004") { return "dolby" }
        if value.hasPrefix("F000") { return "flac" }
        if value.hasPrefix("M800") { return "320k" }
        if value.hasPrefix("C600") { return "192k" }
        if value.hasPrefix("M500") { return "128k" }
        return "unknown"
    }
}

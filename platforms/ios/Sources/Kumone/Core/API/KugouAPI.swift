import Foundation
import Security
import CommonCrypto
import CryptoKit

/// KuGou account client for native QR login, session validation, and
/// provider-authorized audio resolution. The account Cookie is only sent to
/// KuGou's own endpoints; third-party LX sources never receive it.
actor KugouAPI {
    static let shared = KugouAPI()

    struct Profile {
        let id: String
        let name: String
        let avatarURL: String?
        let refreshedCookie: String?
        var isVIP: Bool = false
        /// Kugou user grade when the gateway returns it. 0 means unknown.
        var level: Int = 0
        var fans: Int? = nil
        var follows: Int? = nil
        /// Cumulative listen count when the profile payload carries one.
        /// nil = not returned (never fabricate a number).
        var listenSongs: Int? = nil
    }

    struct ResolvedAudio: Sendable {
        let url: URL
        let quality: String
    }

    struct QRCodePayload: Sendable {
        let url: String
        let key: String
        let cookie: String
    }

    enum QRStatus: Sendable {
        case waiting
        case scanned
        case success(cookie: String)
        case expired
    }

    enum APIError: LocalizedError {
        case invalidCookie
        case invalidResponse
        case unavailable
        case serverMessage(String)

        var errorDescription: String? {
            switch self {
            case .invalidCookie: return "酷狗 Cookie 缺少 token 或 userid"
            case .invalidResponse: return "酷狗登录状态无法识别"
            case .unavailable: return "酷狗登录已失效或 Cookie 已过期"
            case .serverMessage(let message): return message
            }
        }
    }

    private let endpoint = URL(string: "https://usercenter.kugou.com/v3/get_my_info")!
    private let session: URLSession
    private let cookieStorage: HTTPCookieStorage
    /// The device id is part of what a Kugou token is issued for, so it must stay the same
    /// between the login and later requests (it used to change on every launch).
    private let deviceMid: String = {
        let key = "moumusic.kugou.deviceMid"
        if let stored = UserDefaults.standard.string(forKey: key), !stored.isEmpty { return stored }
        let fresh = String(Int64(Date().timeIntervalSince1970 * 1000))
        UserDefaults.standard.set(fresh, forKey: key)
        return fresh
    }()

    private init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 45
        let cookieStorage = HTTPCookieStorage()
        configuration.httpCookieStorage = cookieStorage
        configuration.httpShouldSetCookies = true
        configuration.httpCookieAcceptPolicy = .always
        self.cookieStorage = cookieStorage
        session = URLSession(configuration: configuration)
    }

    /// Native KuGou QR login. This is the same login-user flow used by the
    /// open KuGouMusicApi adapter; it does not open `/loginReg.php` in a web
    /// view and does not require a third-party API key.
    func qrCode() async throws -> QRCodePayload {
        let clientTime = Int(Date().timeIntervalSince1970)
        var parameters = baseParameters(clientTime: clientTime)
        parameters["appid"] = "1001"
        parameters["type"] = "1"
        parameters["plat"] = "4"
        parameters["srcappid"] = "2919"
        parameters["qrcode_txt"] = "https://h5.kugou.com/apps/loginQRCode/html/index.html?appid=1005&"
        parameters["signature"] = Self.signature(parameters)

        let endpoint = URL(string: "https://login-user.kugou.com/v2/qrcode")!
        let request = try Self.request(endpoint: endpoint, parameters: parameters)
        let (data, response) = try await session.data(for: request)
        guard Self.isSuccess(response),
              let root = Self.jsonObject(from: data),
              let payload = root["data"] as? [String: Any],
              let key = Self.text(payload["qrcode"] ?? payload["key"] ?? root["qrcode"]),
              !key.isEmpty else {
            throw APIError.invalidResponse
        }

        return QRCodePayload(
            url: "https://h5.kugou.com/apps/loginQRCode/html/index.html?qrcode=\(key)",
            key: key,
            cookie: cookieHeader()
        )
    }

    func poll(qrcode: String, cookie: String) async throws -> QRStatus {
        let clientTime = Int(Date().timeIntervalSince1970)
        var parameters = baseParameters(clientTime: clientTime)
        parameters["plat"] = "4"
        parameters["appid"] = "1005"
        parameters["srcappid"] = "2919"
        parameters["qrcode"] = qrcode
        parameters["dev"] = Self.cookieFields(cookie)["kugou_api_dev"] ?? ""
        parameters["signature"] = Self.signature(parameters)

        let endpoint = URL(string: "https://login-user.kugou.com/v2/get_userinfo_qrcode")!
        var request = try Self.request(endpoint: endpoint, parameters: parameters)
        if !cookie.isEmpty { request.setValue(cookie, forHTTPHeaderField: "Cookie") }
        let (data, response) = try await session.data(for: request)
        guard Self.isSuccess(response), let root = Self.jsonObject(from: data) else {
            throw APIError.invalidResponse
        }

        let payload = root["data"] as? [String: Any] ?? root
        switch Self.integer(payload["status"] ?? root["status"]) {
        case 0: return .expired
        case 1: return .waiting
        case 2, 3: return .scanned
        case 4:
            guard let token = Self.text(payload["token"] ?? payload["login_token"] ?? root["token"]),
                  let userID = Self.text(payload["userid"] ?? payload["user_id"]
                    ?? payload["kugooid"] ?? root["userid"] ?? root["user_id"]),
                  !token.isEmpty, !userID.isEmpty else {
                throw APIError.unavailable
            }
            let sessionCookie = [cookie, "token=\(token)", "userid=\(userID)", "kugou_api_mid=\(deviceMid)"]
                .filter { !$0.isEmpty }
                .joined(separator: "; ")
            return .success(cookie: sessionCookie)
        default:
            throw APIError.unavailable
        }
    }

    /// Signed Android-gateway profile (needs the registered device `dfid`); falls back to the
    /// legacy usercenter call when the gateway does not return a nickname.
    func profile(cookie: String) async throws -> Profile {
        if let signed = await androidProfile(cookie: cookie) { return signed }
        return try await legacyProfile(cookie: cookie)
    }

    private func androidProfile(cookie: String) async -> Profile? {
        let fields = Self.cookieFields(cookie)
        guard let token = fields["token"] ?? fields["login_token"] ?? fields["kugou_token"] ?? fields["kg_token"],
              let userID = fields["userid"] ?? fields["user_id"] ?? fields["kugooid"],
              !token.isEmpty, !userID.isEmpty else { return nil }
        let visitTime = Int(Date().timeIntervalSince1970)
        let secret = "{\"token\":\"\(Self.jsonEscaped(token))\",\"clienttime\":\(visitTime)}"
        guard let signature = Self.rawRSAHex(Data(secret.utf8)) else { return nil }
        let body = "{\"visit_time\":\(visitTime),\"usertype\":1,\"p\":\"\(signature)\",\"userid\":\(Int(userID) ?? 0)}"
        guard let root = try? await androidRequest(
            path: "/v3/get_my_info", method: "POST", query: ["plat": "1"], body: body,
            router: "usercenter.kugou.com", fields: fields) else { return nil }
        guard let info = root["data"] as? [String: Any] else {
            let code = Self.text(root["error_code"]) ?? "-"
            Task { @MainActor in
                DiagnosticLogStore.shared.append(level: .info, category: "Kugou", message: "网关账号资料失败", detail: "error_code=\(code) keys=\(root.keys.sorted().joined(separator: ","))")
            }
            return nil
        }
        guard let name = Self.text(in: info, keys: ["nickname", "nick_name", "username", "name", "nick"]),
              !name.isEmpty else {
            Task { @MainActor in
                DiagnosticLogStore.shared.append(level: .info, category: "Kugou", message: "网关账号资料无昵称", detail: info.keys.sorted().joined(separator: ","))
            }
            return nil
        }
        var vip = Self.integer(in: info, keys: ["is_vip", "vip_type", "svip_level", "vip", "m_type", "su_vip", "svip"]) ?? 0
        if vip == 0, await unionVIP(fields: fields) { vip = 1 }
        return Profile(
            id: Self.text(in: info, keys: ["userid", "user_id", "uid"]) ?? userID,
            name: name,
            avatarURL: Self.text(in: info, keys: ["pic", "avatar", "avatar_url", "avatarUrl", "headurl"]),
            refreshedCookie: nil,
            isVIP: vip > 0,
            level: Self.integer(in: info, keys: ["p_grade", "grade", "user_grade", "level"]) ?? 0,
            fans: Self.integer(in: info, keys: ["fans", "fan_count", "fans_count"]),
            follows: Self.integer(in: info, keys: ["follows", "follow_count", "friends"]),
            listenSongs: Self.listenCount(in: info)
        )
    }

    /// Cumulative listen count under whichever name the profile payload
    /// uses; absence stays nil so the UI can fall back honestly.
    private static func listenCount(in info: [String: Any]) -> Int? {
        integer(in: info, keys: ["listen_count", "play_count", "playcount",
                                 "total_play", "listen_songs", "listensongs",
                                 "song_count", "play_num", "plays", "listen_num"])
    }

    /// Membership from kugouvip (`/v1/get_union_vip`, as used by the open-source KuGouMusicApi).
    private func unionVIP(fields: [String: String]) async -> Bool {
        guard let root = try? await androidRequest(path: "/v1/get_union_vip", method: "GET",
                                                    query: ["busi_type": "concept"], body: nil, router: nil,
                                                    fields: fields, host: "https://kugouvip.kugou.com") else { return false }
        let preview = String(data: (try? JSONSerialization.data(withJSONObject: root["data"] ?? root, options: [.sortedKeys])) ?? Data(), encoding: .utf8) ?? ""
        Task { @MainActor in
            DiagnosticLogStore.shared.append(level: .info, category: "Kugou", message: "会员状态", detail: String(preview.prefix(360)))
        }
        return Self.hasActiveVIP(root["data"] ?? root)
    }

    private static func hasActiveVIP(_ value: Any) -> Bool {
        if let dict = value as? [String: Any] {
            for (key, item) in dict {
                let k = key.lowercased()
                if k == "is_vip" || k == "isvip" || k == "vip_type" || k == "is_svip" {
                    if let number = item as? NSNumber, number.intValue > 0 { return true }
                    if let text = item as? String, let number = Int(text), number > 0 { return true }
                }
                if hasActiveVIP(item) { return true }
            }
        } else if let array = value as? [Any] {
            return array.contains { hasActiveVIP($0) }
        }
        return false
    }

    private func legacyProfile(cookie: String) async throws -> Profile {
        let fields = Self.cookieFields(cookie)
        guard let token = fields["token"] ?? fields["login_token"] ?? fields["kugou_token"] ?? fields["kg_token"],
              let userID = fields["userid"] ?? fields["user_id"] ?? fields["kugooid"]
                ?? fields["kugoo_id"] ?? fields["kg_mid"] ?? fields["mid"],
              !token.isEmpty, !userID.isEmpty else {
            throw APIError.invalidCookie
        }

        let visitTime = Int(Date().timeIntervalSince1970)
        let payload = "{\"token\":\"\(Self.jsonEscaped(token))\",\"clienttime\":\(visitTime)}"
        guard let signature = Self.rawRSAHex(Data(payload.utf8)) else {
            throw APIError.invalidResponse
        }

        var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "plat", value: "1")]
        var request = URLRequest(url: components.url!)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
        request.setValue("usercenter.kugou.com", forHTTPHeaderField: "x-router")
        request.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("https://www.kugou.com/", forHTTPHeaderField: "Referer")
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
                         forHTTPHeaderField: "User-Agent")
        let body = [
            "visit_time=\(visitTime)",
            "usertype=1",
            "p=\(signature)",
            "userid=\(Self.formEncoded(userID))",
        ].joined(separator: "&")
        request.httpBody = Data(body.utf8)

        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) == true,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw APIError.invalidResponse
        }

        if let code = Self.integer(in: root, keys: ["status", "status_code", "code"]),
           code != 0, code != 200 {
            throw APIError.unavailable
        }
        var info = (root["data"] as? [String: Any])
            ?? (root["user"] as? [String: Any])
            ?? root
        // KuGou has returned both data.{user/profile/info} and a flat data
        // object. Unwrap one provider envelope before reading identity fields
        // so a successful login is not rejected just because the response
        // version changed its nesting.
        if let nested = (info["user"] as? [String: Any])
            ?? (info["profile"] as? [String: Any])
            ?? (info["info"] as? [String: Any]) {
            info = nested
        }
        let id = Self.text(in: info, keys: [
            "userid", "user_id", "uid", "kugooid", "kugoo_id", "kg_mid", "mid"
        ])
            ?? fields["userid"]
            ?? fields["user_id"]
            ?? fields["kugooid"]
            ?? fields["kugoo_id"]
            ?? fields["kg_mid"]
            ?? fields["mid"]
        guard let id, !id.isEmpty else {
            throw APIError.unavailable
        }
        let name = Self.text(in: info, keys: [
            "nickname", "nick_name", "username", "name", "nick"
        ]) ?? "酷狗音乐用户"
        // Best-effort membership flag; the profile payload has used several names.
        let vipLevel = Self.integer(in: info, keys: ["is_vip", "vip_type", "svip_level", "vip", "m_type"]) ?? 0
        let fieldNames = info.keys.sorted().joined(separator: ",")
        Task { @MainActor in
            DiagnosticLogStore.shared.append(level: .info, category: "Kugou", message: "账号资料字段", detail: fieldNames)
        }
        return Profile(
            id: id,
            name: name,
            avatarURL: Self.text(in: info, keys: ["avatar", "avatar_url", "avatarUrl", "headurl"]),
            refreshedCookie: Self.mergedCookie(
                original: cookie,
                response: response as? HTTPURLResponse
            ),
            isVIP: vipLevel > 0,
            level: Self.integer(in: info, keys: ["p_grade", "grade", "user_grade", "level"]) ?? 0,
            fans: Self.integer(in: info, keys: ["fans", "fan_count", "fans_count"]),
            follows: Self.integer(in: info, keys: ["follows", "follow_count", "friends"]),
            listenSongs: Self.listenCount(in: info)
        )
    }

    /// Resolves a KuGou catalogue hash through the authenticated provider
    /// route. The authorization step is deliberately kept here instead of in
    /// LXUserAPIService so the account token never enters an LX source script.
    func musicURL(hash: String, quality: String, cookie: String,
                  albumID: String? = nil, albumAudioID: String? = nil) async throws -> ResolvedAudio {
        let normalizedHash = hash.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalizedHash.isEmpty else { throw APIError.invalidResponse }

        var fields = Self.cookieFields(cookie)
        let dfid = fields["dfid"] ?? Self.randomDfid()
        fields["dfid"] = dfid
        let requestCookie = fields
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: "; ")

        let authorization = try await resolveAuthorization(
            hash: normalizedHash,
            albumAudioID: albumAudioID,
            cookie: requestCookie,
            fields: fields
        )

        let requestedQuality = Self.qualityToken(for: quality)
        let params: [String: String] = [
            "album_id": albumID ?? "0",
            "album_audio_id": albumAudioID ?? "0",
            "area_code": "1",
            "auth": authorization.auth,
            "behavior": "play",
            "cdnBackup": "1",
            "clientver": "11561",
            "dfid": dfid,
            "hash": normalizedHash,
            "module": "",
            "module_id": "51",
            "mtype": "0",
            "need_m": "0",
            "need_ogg": "1",
            "open_time": authorization.openTime,
            "page_id": "151369488",
            "pid": "2",
            "pidversion": "3001",
            "ppage_id": "463467626,350369493,788954147",
            "ptype": "0",
            "quality": requestedQuality,
            "ssa_flag": "is_fromtrack",
            "version": "11430",
        ]
        let endpoint = URL(string: "https://trackercdngz.kugou.com/tracker/v5/url")!
        var request = try Self.request(endpoint: endpoint, parameters: params)
        request.setValue(requestCookie, forHTTPHeaderField: "Cookie")
        let (data, response) = try await session.data(for: request)
        guard Self.isSuccess(response), let root = Self.jsonObject(from: data) else {
            throw APIError.invalidResponse
        }

        let payload = root["data"] ?? root
        guard let rawURL = Self.firstURL(in: payload),
              let url = URL(string: rawURL.replacingOccurrences(of: "http://", with: "https://")),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw APIError.unavailable
        }
        let returnedQuality = Self.resolvedQuality(in: payload)
        return ResolvedAudio(
            url: url,
            quality: returnedQuality
        )
    }

    private func resolveAuthorization(hash: String, albumAudioID: String?, cookie: String,
                                      fields: [String: String]) async throws -> (auth: String, openTime: String) {
        let params = [
            "authorization": fields["auth"] ?? "",
            "module_id": "51",
            "album_audio_id": albumAudioID ?? "0",
            "clientver": "11561",
            "hash": hash,
        ]
        let endpoint = URL(string: "https://trackercdngz.kugou.com/v1/authorization")!
        var request = try Self.request(endpoint: endpoint, parameters: params)
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
        let (data, response) = try await session.data(for: request)
        guard Self.isSuccess(response), let root = Self.jsonObject(from: data) else {
            throw APIError.invalidResponse
        }
        let payload = (root["data"] as? [String: Any]) ?? root
        guard let auth = Self.text(in: payload, keys: ["auth", "authorization"]),
              let openTime = Self.text(in: payload, keys: ["open_time", "openTime"]),
              !auth.isEmpty, !openTime.isEmpty else {
            throw APIError.unavailable
        }
        return (auth, openTime)
    }

    // MARK: - Device registration (gives the account a device fingerprint, `dfid`)

    private static let registerPublicKey = "MIGfMA0GCSqGSIb3DQEBAQUAA4GNADCBiQKBgQDIAG7QOELSYoIJvTFJhMpe1s/gbjDJX51HBNnEl5HXqTW6lQ7LC8jr9fWZTwusknp+sVGzwd40MwP6U5yDE27M/X1+UR4tvOGOqp94TJtQ1EPnWGWXngpeIW5GxoQGao1rmYWAu6oi1z9XkChrsUdC6DJE5E221wf/4WLFxwAtRQIDAQAB"

    private static func aesCBC(_ data: Data, key: [UInt8], iv: [UInt8], encrypt: Bool) -> Data? {
        var out = Data(count: data.count + kCCBlockSizeAES128)
        var written = 0
        let capacity = out.count
        let status = out.withUnsafeMutableBytes { outPtr in
            data.withUnsafeBytes { inPtr in
                CCCrypt(CCOperation(encrypt ? kCCEncrypt : kCCDecrypt), CCAlgorithm(kCCAlgorithmAES),
                        CCOptions(kCCOptionPKCS7Padding), key, key.count, iv,
                        inPtr.baseAddress, data.count, outPtr.baseAddress, capacity, &written)
            }
        }
        guard status == kCCSuccess else { return nil }
        return out.prefix(written)
    }

    private static func rsaEncryptHex(_ plain: Data) -> String? {
        guard let spki = Data(base64Encoded: registerPublicKey), spki.count > 22 else { return nil }
        let pkcs1 = spki.dropFirst(22)
        let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic]
        guard let key = SecKeyCreateWithData(Data(pkcs1) as CFData, attributes as CFDictionary, nil),
              let cipher = SecKeyCreateEncryptedData(key, .rsaEncryptionPKCS1, plain as CFData, nil) as Data? else { return nil }
        return cipher.map { String(format: "%02x", $0) }.joined()
    }

    /// Registers this device with Kugou and returns `dfid` (and the guid used), or nil.
    func registerDevice(cookie: String) async -> (dfid: String, guid: String)? {
        // The endpoint answers with an empty `data` roughly every other call (no error): ask again a few times.
        for attempt in 0..<4 {
            if let registered = await registerDeviceOnce(cookie: cookie) { return registered }
            if attempt < 3 { try? await Task.sleep(nanoseconds: 400_000_000) }
        }
        return nil
    }

    private func registerDeviceOnce(cookie: String) async -> (dfid: String, guid: String)? {
        let fields = Self.cookieFields(cookie)
        let userID = Int(fields["userid"] ?? "0") ?? 0
        let token = fields["token"] ?? ""
        let guid = fields["kugou_api_guid"] ?? Self.md5(UUID().uuidString)
        Task { @MainActor in
            DiagnosticLogStore.shared.append(level: .info, category: "Kugou", message: "开始设备注册", detail: "uid=\(userID) token.len=\(token.count)")
        }
        let info: [String: Any] = [
            "availableRamSize": 4_983_533_568, "availableRomSize": 48_114_719, "availableSDSize": 48_114_717,
            "basebandVer": "", "batteryLevel": 100, "batteryStatus": 3, "brand": "Redmi", "buildSerial": "unknown",
            "device": "marble", "imei": guid, "imsi": "", "manufacturer": "Xiaomi", "uuid": guid,
            "accelerometer": false, "accelerometerValue": "", "gravity": false, "gravityValue": "",
            "gyroscope": false, "gyroscopeValue": "", "light": false, "lightValue": "", "magnetic": false,
            "magneticValue": "", "orientation": false, "orientationValue": "", "pressure": false,
            "pressureValue": "", "step_counter": false, "step_counterValue": "", "temperature": false,
            "temperatureValue": "",
        ]
        guard let infoJSON = try? JSONSerialization.data(withJSONObject: info) else { return nil }
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        let keyText = String((0..<6).map { _ in alphabet[Int.random(in: 0..<alphabet.count)] })
        let digest = Self.md5(keyText)
        let aesKey = Array(digest.prefix(16).utf8)
        let aesIV = Array(digest.suffix(16).utf8)
        guard let encrypted = Self.aesCBC(infoJSON, key: aesKey, iv: aesIV, encrypt: true) else { return nil }
        let body = encrypted.base64EncodedString()
        let rsaPayload = "{\"aes\":\"\(keyText)\",\"uid\":\(userID),\"token\":\"\(Self.jsonEscaped(token))\"}"
        guard let p = Self.rsaEncryptHex(Data(rsaPayload.utf8)) else { return nil }

        let clientTime = String(Int(Date().timeIntervalSince1970))
        var params: [String: String] = [
            "dfid": "-", "mid": deviceMid, "uuid": "-", "appid": "1005", "clientver": "20489",
            "clienttime": clientTime, "part": "1", "platid": "1", "p": p,
        ]
        let salt = "OIlwieks28dk2k092lksi2UIkp"
        params["signature"] = Self.md5(salt + params.map { "\($0.key)=\($0.value)" }.sorted().joined() + body + salt)
        guard var request = try? Self.request(
            endpoint: URL(string: "https://userservice.kugou.com/risk/v2/r_register_dev")!, parameters: params) else { return nil }
        request.httpMethod = "POST"
        request.httpBody = Data(body.utf8)
        request.setValue("Android15-1070-11083-46-0-DiscoveryDRADProtocol-wifi", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await session.data(for: request) else {
            Task { @MainActor in
                DiagnosticLogStore.shared.append(level: .error, category: "Kugou", message: "设备注册失败", detail: "网络请求失败")
            }
            return nil
        }
        let httpStatus = (response as? HTTPURLResponse)?.statusCode ?? 0
        let rawPreview = (String(data: data.prefix(160), encoding: .utf8) ?? "(\(data.count) bytes binary)") + " | http=\(httpStatus)"
        guard let plain = Self.aesCBC(data, key: aesKey, iv: aesIV, encrypt: false),
              let root = try? JSONSerialization.jsonObject(with: plain) as? [String: Any] else {
            Task { @MainActor in
                DiagnosticLogStore.shared.append(level: .error, category: "Kugou", message: "设备注册失败", detail: "无法解析响应: \(rawPreview)")
            }
            return nil
        }
        let status = Self.text(root["status"]) ?? "?"
        let dfid = ((root["data"] as? [String: Any]).flatMap { Self.text($0["dfid"]) }) ?? ""
        Task { @MainActor in
            DiagnosticLogStore.shared.append(level: dfid.isEmpty ? .error : .info, category: "Kugou", message: "设备注册", detail: "status=\(status) dfid=\(dfid.isEmpty ? "无" : "已获取")")
        }
        return dfid.isEmpty ? nil : (dfid, guid)
    }
    // MARK: - Account (cloud) playlists

    struct CloudPlaylist: Identifiable, Hashable, Sendable {
        let id: String
        let name: String
        let count: Int
        let coverURL: String?
        /// 歌单的 special id（list_create_listid），官方分享链接用；
        /// 账号列表的 id 本身是 gid/listid，不能直接拼链接。
        var createListID: String = ""

        /// 可拼官方分享链接的 special id：优先 createListID，
        /// 其次 LX 形态的 `id_<specialid>` 与纯数字 id。
        var shareSpecialID: String {
            if !createListID.isEmpty { return createListID }
            if id.hasPrefix("id_") { return String(id.dropFirst(3)) }
            return id.allSatisfy(\.isNumber) ? id : ""
        }
    }

    /// Signs and sends a request to the Android gateway (`gateway.kugou.com`).
    private func androidRequest(path: String, method: String, query: [String: String], body: String?,
                                router: String?, fields: [String: String],
                                host: String = "https://gateway.kugou.com") async throws -> [String: Any] {
        let data = try await androidRawRequest(path: path, method: method, query: query,
                                               body: body, router: router, fields: fields, host: host)
        guard let root = Self.jsonObject(from: data) else { throw APIError.invalidResponse }
        return root
    }

    /// Raw-body variant of `androidRequest` for endpoints whose response is
    /// not plain JSON (e.g. `delete_list` answers with an encrypted payload).
    private func androidRawRequest(path: String, method: String, query: [String: String], body: String?,
                                   router: String?, fields: [String: String],
                                   host: String = "https://gateway.kugou.com") async throws -> Data {
        let clientTime = Int(Date().timeIntervalSince1970)
        var params: [String: String] = [
            "dfid": fields["dfid"] ?? "-",
            "mid": fields["kugou_api_mid"] ?? deviceMid,
            "uuid": "-",
            "appid": "1005",
            "clientver": "20489",
            "clienttime": String(clientTime),
        ]
        // Like the official client (and KuGouMusicApi's request.js): every gateway call carries
        // the session token and userid as default query parameters. Without them get_my_info
        // answers without account data, which is why no nickname appeared.
        if let token = fields["token"], !token.isEmpty { params["token"] = token }
        if let userid = fields["userid"] ?? fields["kugooid"], !userid.isEmpty, userid != "0" { params["userid"] = userid }
        for (key, value) in query { params[key] = value }
        let salt = "OIlwieks28dk2k092lksi2UIkp"
        let joined = params.map { "\($0.key)=\($0.value)" }.sorted().joined()
        params["signature"] = Self.md5(salt + joined + (body ?? "") + salt)

        var request = try Self.request(endpoint: URL(string: "\(host)\(path)")!, parameters: params)
        request.httpMethod = method
        request.setValue("Android15-1070-11083-46-0-DiscoveryDRADProtocol-wifi", forHTTPHeaderField: "User-Agent")
        if let router { request.setValue(router, forHTTPHeaderField: "x-router") }
        if let body {
            request.httpBody = Data(body.utf8)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let cookie = fields.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
        let (data, response) = try await session.data(for: request)
        guard Self.isSuccess(response) else { throw APIError.invalidResponse }
        return data
    }

    /// The signed-in user's own (created and collected) playlists.
    func userPlaylists(cookie: String) async throws -> [CloudPlaylist] {
        let fields = Self.cookieFields(cookie)
        guard let token = fields["token"] ?? fields["kg_token"] ?? fields["login_token"],
              let userID = fields["userid"] ?? fields["user_id"] ?? fields["kugooid"],
              !token.isEmpty, !userID.isEmpty else { throw APIError.invalidCookie }
        let body = "{\"userid\":\(Int(userID) ?? 0),\"token\":\"\(Self.jsonEscaped(token))\",\"total_ver\":979,\"type\":2,\"page\":1,\"pagesize\":100}"
        let root = try await androidRequest(
            path: "/v7/get_all_list", method: "POST",
            query: ["plat": "1", "userid": userID, "token": token],
            body: body, router: "cloudlist.service.kugou.com", fields: fields)
        let payload = root["data"] as? [String: Any]
        let rows = (payload?["info"] as? [[String: Any]]) ?? []
        let status = "\(Self.text(root["status"]) ?? "?")/err=\(Self.text(root["error_code"]) ?? "-")"
        // The provider's own message (no account data in it) tells what a non-zero error code means.
        let message = root.filter { $0.key != "data" }.compactMap { key, value in
            Self.text(value).map { "\(key)=\($0.prefix(80))" }
        }.sorted().joined(separator: " ")
        Task { @MainActor in
            DiagnosticLogStore.shared.append(level: .info, category: "Kugou", message: "云歌单列表",
                                             detail: "status=\(status) rows=\(rows.count) keys=\((rows.first ?? [:]).keys.sorted().joined(separator: ",")) | \(message)")
        }
        return rows.compactMap { item in
            guard let id = Self.text(in: item, keys: ["global_collection_id", "listid", "list_create_gid"]),
                  let name = Self.text(in: item, keys: ["name", "listname"]), !id.isEmpty else { return nil }
            let cover = Self.text(in: item, keys: ["pic", "img", "create_user_pic"])?
                .replacingOccurrences(of: "{size}", with: "400")
            return CloudPlaylist(id: id, name: name,
                                 count: Self.integer(in: item, keys: ["count", "song_count"]) ?? 0,
                                 coverURL: cover,
                                 createListID: Self.text(in: item, keys: ["list_create_listid", "create_listid"]) ?? "")
        }
    }

    /// Songs of one cloud playlist, as raw provider dictionaries (normalised by the caller).
    ///
    /// Pages through `begin_idx` in 300-song pages until a short page
    /// ends the list — the previous single request silently truncated
    /// playlists past 300 tracks. `onProgress` receives the
    /// accumulated rows after each page so detail pages can paint the
    /// first page while later pages are still in flight.
    func cloudPlaylistSongs(id: String, cookie: String,
                            onProgress: (@Sendable ([[String: Any]]) -> Void)? = nil
    ) async throws -> [[String: Any]] {
        let fields = Self.cookieFields(cookie)
        let pageSize = 300
        var accumulated: [[String: Any]] = []
        var lastPageSignature: String?
        for page in 0..<20 {
            if Task.isCancelled { throw CancellationError() }
            let root = try await androidRequest(
                path: "/pubsongs/v2/get_other_list_file_nofilt", method: "GET",
                query: ["area_code": "1", "begin_idx": "\(page * pageSize)", "plat": "1", "type": "1", "mode": "1",
                        "personal_switch": "1", "extend_fields": "abtags,hot_cmt,popularization",
                        "pagesize": "\(pageSize)", "global_collection_id": id,
                        "userid": fields["userid"] ?? "0", "token": fields["token"] ?? ""],
                body: nil, router: nil, fields: fields)
            let payload = root["data"] as? [String: Any]
            let batch = (payload?["songs"] as? [[String: Any]])
                ?? (payload?["info"] as? [[String: Any]]) ?? []
            // If the gateway ever ignores begin_idx it would repeat
            // page one forever; an identical page signature ends
            // the walk instead of duplicating tracks.
            func rowIdentity(_ row: [String: Any]?) -> String {
                guard let row else { return "" }
                return Self.text(in: row, keys: ["hash", "audio_id", "songname", "name", "filename"]) ?? ""
            }
            let signature = "\(batch.count)|\(rowIdentity(batch.first))|\(rowIdentity(batch.last))"
            if signature == lastPageSignature { break }
            lastPageSignature = signature
            accumulated += batch
            onProgress?(accumulated)
            if batch.count < pageSize { break }
        }
        return accumulated
    }
    /// 收藏 / 取消收藏歌曲到「我喜欢」：定位账号的默认
    /// 歌单（is_default=1 或名为「我喜欢」），写入走云歌单
    /// 网关 add_song / delete_songs。服务层随后回读列表确认。
    func setTrackLiked(hash: String, name: String, albumID: String,
                       mixSongID: String, durationMS: Int,
                       liked: Bool, cookie: String) async throws {
        let trimmedHash = hash.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmedHash.isEmpty else { throw APIError.invalidResponse }
        let auth = try accountAuth(cookie: cookie)
        let rows = try await accountListRows(cookie: cookie)
        guard let likedList = rows.first(where: { $0.isDefault && $0.isOwn })
            ?? rows.first(where: { $0.isOwn && $0.name.contains("我喜欢") })
            ?? rows.first(where: { $0.name.contains("我喜欢") }) else {
            throw APIError.serverMessage("未找到酷狗「我喜欢」歌单")
        }
        let listID = likedList.createListID.isEmpty ? likedList.listID : likedList.createListID
        guard let listIDNumber = Int(listID), listIDNumber > 0 else {
            throw APIError.serverMessage("酷狗「我喜欢」歌单 ID 无法识别")
        }
        let userID = Int(auth.userID) ?? 0
        if liked {
            let body = "{\"userid\":\(userID),\"token\":\"\(Self.jsonEscaped(auth.token))\",\"listid\":\(listIDNumber),\"list_ver\":0,\"type\":0,\"slow_upload\":1,\"scene\":\"false;null\",\"data\":[{\"number\":1,\"name\":\"\(Self.jsonEscaped(name))\",\"hash\":\"\(trimmedHash)\",\"size\":0,\"sort\":0,\"timelen\":\(max(0, durationMS)),\"bitrate\":0,\"album_id\":\(Int(albumID) ?? 0),\"mixsongid\":\(Int(mixSongID) ?? 0)}]}"
            let root = try await androidRequest(
                path: "/v6/add_song", method: "POST",
                query: ["last_time": String(Int(Date().timeIntervalSince1970)),
                        "last_area": "gztx", "userid": auth.userID, "token": auth.token],
                body: body, router: "cloudlist.service.kugou.com", fields: auth.fields)
            let status = Self.integer(root["status"]) ?? -1
            let errorCode = Self.integer(root["error_code"]) ?? 0
            Self.logKugouTrackLike(liked: true, detail: "status=\(status) error_code=\(errorCode) listid=\(listIDNumber)", failed: status != 1)
            guard status == 1 else {
                throw APIError.serverMessage("酷狗收藏歌曲失败（error_code \(errorCode)）")
            }
        } else {
            // delete_songs 按条目 fileid 删除，先在喜欢列表里
            // 按 hash 找到该条目。
            let songs = try await cloudPlaylistSongs(id: likedList.id, cookie: cookie)
            let entry = songs.first {
                (Self.text(in: $0, keys: ["hash", "FileHash", "filehash"]) ?? "").lowercased() == trimmedHash
            }
            guard let entry, let fileID = Self.text(in: entry, keys: ["fileid", "file_id"]), !fileID.isEmpty else {
                throw APIError.serverMessage("未能在酷狗「我喜欢」中找到这首歌的条目")
            }
            let body = "{\"listid\":\(listIDNumber),\"userid\":\(userID),\"token\":\"\(Self.jsonEscaped(auth.token))\",\"type\":0,\"list_ver\":0,\"data\":[{\"fileid\":\(Int(fileID) ?? 0)}]}"
            let root = try await androidRequest(
                path: "/v4/delete_songs", method: "POST",
                query: ["userid": auth.userID, "token": auth.token],
                body: body, router: "cloudlist.service.kugou.com", fields: auth.fields)
            let status = Self.integer(root["status"]) ?? -1
            let errorCode = Self.integer(root["error_code"]) ?? 0
            Self.logKugouTrackLike(liked: false, detail: "status=\(status) error_code=\(errorCode) listid=\(listIDNumber)", failed: status != 1)
            guard status == 1 else {
                throw APIError.serverMessage("酷狗取消收藏歌曲失败（error_code \(errorCode)）")
            }
        }
    }

    private static func logKugouTrackLike(liked: Bool, detail: String, failed: Bool) {
        Task { @MainActor in
            DiagnosticLogStore.shared.append(
                level: failed ? .warning : .info, category: "Kugou",
                message: liked ? "收藏歌曲(add_song)" : "取消收藏歌曲(delete_songs)",
                detail: detail)
        }
    }

    // MARK: - 官方收藏 / 关注

    struct SingerSummary: Identifiable, Hashable, Sendable {
        let id: String
        let name: String
        let avatarURL: String?
    }

    /// One raw `get_all_list` row with the creator triple kept, so collected
    /// playlists can be told apart from created ones and un-collected later.
    struct AccountListRow: Identifiable, Hashable, Sendable {
        let listID: String
        let gid: String
        let createUserID: String
        let createListID: String
        let name: String
        let count: Int
        let coverURL: String?
        let isOwn: Bool
        /// 官方默认歌单标记（「我喜欢」is_default=1），定位
        /// 收藏歌曲写入目标时优先于按名字匹配。
        var isDefault: Bool = false
        var id: String { gid.isEmpty ? listID : gid }
    }

    private func accountAuth(cookie: String) throws -> (fields: [String: String], token: String, userID: String) {
        let fields = Self.cookieFields(cookie)
        guard let token = fields["token"] ?? fields["kg_token"] ?? fields["login_token"],
              let userID = fields["userid"] ?? fields["user_id"] ?? fields["kugooid"],
              !token.isEmpty, !userID.isEmpty else { throw APIError.invalidCookie }
        return (fields, token, userID)
    }

    func accountListRows(cookie: String) async throws -> [AccountListRow] {
        let auth = try accountAuth(cookie: cookie)
        let body = "{\"userid\":\(Int(auth.userID) ?? 0),\"token\":\"\(Self.jsonEscaped(auth.token))\",\"total_ver\":979,\"type\":2,\"page\":1,\"pagesize\":100}"
        let root = try await androidRequest(
            path: "/v7/get_all_list", method: "POST",
            query: ["plat": "1", "userid": auth.userID, "token": auth.token],
            body: body, router: "cloudlist.service.kugou.com", fields: auth.fields)
        let rows = ((root["data"] as? [String: Any])?["info"] as? [[String: Any]]) ?? []
        let status = Self.integer(root["status"])
        let errorCode = Self.integer(root["error_code"]) ?? -1
        Task { @MainActor in
            DiagnosticLogStore.shared.append(level: status == 1 ? .info : .warning, category: "Kugou", message: "收藏歌单读取(get_all_list)",
                                             detail: "status=\(status.map(String.init) ?? "-") error_code=\(errorCode) rows=\(rows.count) keys=\((rows.first ?? [:]).keys.sorted().joined(separator: ","))")
        }
        if let status, status != 1 {
            throw APIError.serverMessage("酷狗收藏歌单读取失败（error_code \(errorCode)）")
        }
        return rows.compactMap { item in
            guard let name = Self.text(in: item, keys: ["name", "listname"]), !name.isEmpty else { return nil }
            let createUserID = Self.text(in: item, keys: ["list_create_userid", "create_userid", "userid"]) ?? ""
            let cover = Self.text(in: item, keys: ["pic", "img", "create_user_pic"])?
                .replacingOccurrences(of: "{size}", with: "400")
            return AccountListRow(
                listID: Self.text(in: item, keys: ["listid", "list_id"]) ?? "",
                gid: Self.text(in: item, keys: ["global_collection_id", "list_create_gid", "gid"]) ?? "",
                createUserID: createUserID,
                createListID: Self.text(in: item, keys: ["list_create_listid", "create_listid"]) ?? "",
                name: name,
                count: Self.integer(in: item, keys: ["count", "song_count"]) ?? 0,
                coverURL: cover,
                isOwn: createUserID.isEmpty || createUserID == auth.userID || createUserID == "0",
                isDefault: (Self.integer(in: item, keys: ["is_default", "isDefault"]) ?? 0) == 1)
        }
    }

    private static func randomLowercase(_ length: Int) -> String {
        let letters = Array("abcdefghijklmnopqrstuvwxyz")
        return String((0..<length).map { _ in letters[Int.random(in: 0..<letters.count)] })
    }

    private static func hexString(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    /// 关注的歌手列表（`/v4/follow_list`，x-router relationuser.kugou.com）。
    func followedSingers(cookie: String) async throws -> [SingerSummary] {
        let auth = try accountAuth(cookie: cookie)
        let clientTime = Int(Date().timeIntervalSince1970)
        let pPlain = "{\"clienttime\":\(clientTime),\"token\":\"\(Self.jsonEscaped(auth.token))\"}"
        guard let p = Self.rawRSAHex(Data(pPlain.utf8)) else {
            throw APIError.serverMessage("酷狗关注列表请求签名失败")
        }
        let body = "{\"merge\":2,\"need_iden_type\":1,\"ext_params\":\"k_pic,jumptype,singerid,score\",\"userid\":\(Int(auth.userID) ?? 0),\"type\":0,\"id_type\":0,\"p\":\"\(p)\"}"
        let root = try await androidRequest(
            path: "/v4/follow_list", method: "POST", query: ["plat": "1"],
            body: body, router: "relationuser.kugou.com", fields: auth.fields)
        let status = Self.integer(root["status"])
        let errorCode = Self.integer(root["error_code"]) ?? -1
        let data = root["data"] as? [String: Any] ?? [:]
        let rows = (data["info"] as? [[String: Any]])
            ?? (data["list"] as? [[String: Any]])
            ?? (data["follow_list"] as? [[String: Any]])
            ?? (root["info"] as? [[String: Any]]) ?? []
        Task { @MainActor in
            DiagnosticLogStore.shared.append(level: status == 1 ? .info : .warning, category: "Kugou", message: "关注歌手读取(follow_list)",
                                             detail: "status=\(status.map(String.init) ?? "-") error_code=\(errorCode) rows=\(rows.count) dataKeys=\(data.keys.sorted().joined(separator: ",")) rowKeys=\((rows.first ?? [:]).keys.sorted().joined(separator: ","))")
        }
        if let status, status != 1 {
            throw APIError.serverMessage("酷狗关注歌手列表读取失败（error_code \(errorCode)）")
        }
        var seen: Set<String> = []
        let singers: [SingerSummary] = rows.compactMap { item in
            guard let id = Self.text(in: item, keys: ["singerid", "singer_id", "id"]),
                  !id.isEmpty, id != "0", seen.insert(id).inserted else { return nil }
            let name = Self.text(in: item, keys: ["singername", "nickname", "name", "singer_name"]) ?? "酷狗歌手"
            let avatar = Self.text(in: item, keys: ["k_pic", "pic", "imgurl", "img", "avatar"])?
                .replacingOccurrences(of: "{size}", with: "400")
                .replacingOccurrences(of: "http://", with: "https://")
            return SingerSummary(id: id, name: name, avatarURL: avatar)
        }
        Task { @MainActor in
            DiagnosticLogStore.shared.append(level: .info, category: "Kugou", message: "关注歌手解析", detail: "parsed=\(singers.count) rows=\(rows.count)")
        }
        return singers
    }

    /// 关注 / 取消关注歌手（`/followservice/v3/follow_singer|unfollow_singer`）。
    /// 加密与官方客户端一致：params 为 AES-256-CBC（key=md5(tempKey) 的 hex 字符、
    /// iv 取后 16 字符），p 为 RSA-PKCS1。error_code 20028 是官方人机验证。
    func setSingerFollowed(id: String, followed: Bool, cookie: String) async throws {
        let auth = try accountAuth(cookie: cookie)
        guard let singerID = Int(id), singerID > 0 else {
            throw APIError.serverMessage("未能识别该歌手在酷狗的账号")
        }
        let clientTime = Int(Date().timeIntervalSince1970)
        let tempKey = Self.randomLowercase(16)
        let keyHex = Self.md5(tempKey)
        let paramsPlain = "{\"singerid\":\(singerID),\"token\":\"\(Self.jsonEscaped(auth.token))\"}"
        guard let paramsData = Self.aesCBC(Data(paramsPlain.utf8),
                                           key: Array(keyHex.utf8),
                                           iv: Array(keyHex.suffix(16).utf8),
                                           encrypt: true),
              let p = Self.rsaEncryptHex(Data("{\"clienttime\":\(clientTime),\"key\":\"\(tempKey)\"}".utf8)) else {
            throw APIError.serverMessage("酷狗关注请求签名失败")
        }
        let body = "{\"plat\":0,\"userid\":\(Int(auth.userID) ?? 0),\"singerid\":\(singerID),\"source\":7,\"p\":\"\(p)\",\"params\":\"\(Self.hexString(paramsData))\"}"
        let root = try await androidRequest(
            path: followed ? "/followservice/v3/follow_singer" : "/followservice/v3/unfollow_singer",
            method: "POST", query: ["clienttime": String(clientTime)],
            body: body, router: nil, fields: auth.fields)
        let writeStatus = Self.integer(root["status"])
        let writeCode = Self.integer(root["error_code"]) ?? -1
        Task { @MainActor in
            DiagnosticLogStore.shared.append(level: writeStatus == 1 ? .info : .warning, category: "Kugou", message: followed ? "关注歌手写入" : "取消关注歌手写入",
                                             detail: "status=\(writeStatus.map(String.init) ?? "-") error_code=\(writeCode)")
        }
        if writeStatus == 1 { return }
        let code = writeCode
        if code == 20028 {
            throw APIError.serverMessage("酷狗要求人机验证，暂时无法\(followed ? "关注" : "取消关注")歌手；可在酷狗官方 App 操作后回到这里刷新")
        }
        throw APIError.serverMessage("酷狗\(followed ? "关注" : "取消关注")歌手失败（error_code \(code)）")
    }

    /// Resolves a public special's creator triple (gid / creator userid) from
    /// the special page's `specialData` JSON; `add_list` needs all three.
    private func specialCreator(specialID: String, cookie: String) async throws -> (gid: String, creatorUserID: String) {
        let urls = [
            "https://www.kugou.com/yy/special/single/\(specialID).html",
            "http://www2.kugou.kugou.com/yueku/v9/special/single/\(specialID)-5-9999.html",
        ]
        for urlString in urls {
            guard let url = URL(string: urlString) else { continue }
            var request = URLRequest(url: url)
            request.timeoutInterval = 20
            request.setValue(cookie, forHTTPHeaderField: "Cookie")
            request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148",
                             forHTTPHeaderField: "User-Agent")
            guard let (data, response) = try? await session.data(for: request),
                  Self.isSuccess(response),
                  let html = String(data: data, encoding: .utf8) else { continue }
            if let object = Self.specialDataObject(in: html),
               let gid = Self.text(in: object, keys: ["global_collection_id", "gid", "globalCollectionId"]),
               !gid.isEmpty {
                let creator = Self.text(in: object, keys: ["userid", "user_id", "create_userid", "creator_id"]) ?? "0"
                return (gid, creator)
            }
            if let gid = Self.firstCapture(#""global_collection_id"\s*:\s*"?([A-Za-z0-9_]+)"?"#, in: html) {
                let creator = Self.firstCapture(#""userid"\s*:\s*"?(\d+)"?"#, in: html) ?? "0"
                return (gid, creator)
            }
        }
        throw APIError.serverMessage("酷狗未返回该歌单的收藏标识，暂时无法收藏")
    }

    private static func specialDataObject(in html: String) -> [String: Any]? {
        guard let marker = html.range(of: "specialData") else { return nil }
        let tail = html[marker.upperBound...]
        guard let open = tail.firstIndex(of: "{") else { return nil }
        var depth = 0
        var inString = false
        var escaped = false
        var end: String.Index?
        var index = open
        while index < tail.endIndex {
            let char = tail[index]
            if escaped {
                escaped = false
            } else if char == "\\" && inString {
                escaped = true
            } else if char == "\"" {
                inString.toggle()
            } else if !inString {
                if char == "{" { depth += 1 }
                if char == "}" {
                    depth -= 1
                    if depth == 0 { end = index; break }
                }
            }
            index = tail.index(after: index)
        }
        guard let end,
              let data = String(tail[open...end]).data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return object
    }

    private static func firstCapture(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }

    /// 收藏 / 取消收藏歌单。收藏走 `/cloudlist.service/v5/add_list`（type=1）；
    /// 取消走 `/v2/delete_list`（AES-128 加密 body + RSA p，响应同样加密）。
    func setPlaylistCollected(specialID: String, name: String, collected: Bool, cookie: String) async throws {
        let auth = try accountAuth(cookie: cookie)
        if collected {
            let creator = try await specialCreator(specialID: specialID, cookie: cookie)
            let body = "{\"userid\":\(Int(auth.userID) ?? 0),\"token\":\"\(Self.jsonEscaped(auth.token))\",\"total_ver\":0,\"name\":\"\(Self.jsonEscaped(name))\",\"type\":1,\"source\":1,\"is_pri\":0,\"list_create_userid\":\(Int(creator.creatorUserID) ?? 0),\"list_create_listid\":\(Int(specialID) ?? 0),\"list_create_gid\":\"\(Self.jsonEscaped(creator.gid))\",\"from_shupinmv\":0}"
            let root = try await androidRequest(
                path: "/cloudlist.service/v5/add_list", method: "POST",
                query: [:], body: body, router: nil, fields: auth.fields)
            let addStatus = Self.integer(root["status"])
            let addCode = Self.integer(root["error_code"]) ?? -1
            Task { @MainActor in
                DiagnosticLogStore.shared.append(level: addStatus == 1 ? .info : .warning, category: "Kugou", message: "收藏歌单写入(add_list)",
                                                 detail: "status=\(addStatus.map(String.init) ?? "-") error_code=\(addCode)")
            }
            if addStatus == 1 { return }
            throw APIError.serverMessage("酷狗收藏歌单失败（error_code \(addCode)）")
        }

        let rows = try await accountListRows(cookie: cookie)
        guard let own = rows.first(where: { !$0.isOwn && ($0.createListID == specialID || $0.gid == specialID) }),
              let ownListID = Int(own.listID), ownListID > 0 else {
            throw APIError.serverMessage("酷狗账号里没有找到这张收藏歌单")
        }
        let clientTime = Int(Date().timeIntervalSince1970)
        let key6 = Self.randomLowercase(6)
        let keyHex = Self.md5(key6)
        let key = Array(keyHex.prefix(16).utf8)
        let iv = Array(keyHex.suffix(16).utf8)
        let plain = "{\"listid\":\(ownListID),\"total_ver\":0,\"type\":1}"
        guard let cipher = Self.aesCBC(Data(plain.utf8), key: key, iv: iv, encrypt: true),
              let p = Self.rsaEncryptHex(Data("{\"aes\":\"\(key6)\",\"uid\":\(Int(auth.userID) ?? 0),\"token\":\"\(Self.jsonEscaped(auth.token))\"}".utf8)) else {
            throw APIError.serverMessage("酷狗取消收藏请求签名失败")
        }
        let signKey = Self.md5("1005" + "OIlwieks28dk2k092lksi2UIkp" + "20489" + String(clientTime))
        let data = try await androidRawRequest(
            path: "/v2/delete_list", method: "POST",
            query: ["clienttime": String(clientTime), "key": signKey, "last_area": "gztx",
                    "clientver": "20489", "appid": "1005", "last_time": String(clientTime),
                    "p": p.uppercased()],
            body: cipher.base64EncodedString(), router: "cloudlist.service.kugou.com", fields: auth.fields)
        // The answer is base64 AES ciphertext under the same key/iv.
        let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let cipherData = Data(base64Encoded: text),
           let plainData = Self.aesCBC(cipherData, key: key, iv: iv, encrypt: false),
           let root = Self.jsonObject(from: plainData) {
            if Self.integer(root["status"]) == 1 { return }
            let code = Self.integer(root["error_code"]) ?? -1
            throw APIError.serverMessage("酷狗取消收藏失败（error_code \(code)）")
        }
        if let root = Self.jsonObject(from: data), Self.integer(root["status"]) == 1 { return }
        throw APIError.serverMessage("酷狗取消收藏响应无法识别")
    }

    /// 热门歌手（`/ocean/v6/singer/list`），供推荐页「推荐歌手」分区。
    func hotSingers(cookie: String?) async throws -> [SingerSummary] {
        let fields = cookie.map { Self.cookieFields($0) } ?? [:]
        let root = try await androidRequest(
            path: "/ocean/v6/singer/list", method: "GET",
            query: ["hotsize": "200", "musician": "0", "sextype": "0", "showtype": "2", "type": "0"],
            body: nil, router: nil, fields: fields)
        let data = root["data"] as? [String: Any] ?? [:]
        let rows = (data["info"] as? [[String: Any]])
            ?? (data["list"] as? [[String: Any]])
            ?? (root["info"] as? [[String: Any]]) ?? []
        var seen: Set<String> = []
        return rows.compactMap { item in
            guard let id = Self.text(in: item, keys: ["singerid", "singer_id", "id"]),
                  !id.isEmpty, id != "0", seen.insert(id).inserted else { return nil }
            let name = Self.text(in: item, keys: ["singername", "name", "nickname"]) ?? "酷狗歌手"
            let avatar = Self.text(in: item, keys: ["imgurl", "img", "pic", "avatar"])?
                .replacingOccurrences(of: "{size}", with: "400")
                .replacingOccurrences(of: "http://", with: "https://")
            return SingerSummary(id: id, name: name, avatarURL: avatar)
        }
    }

    // MARK: - 每日推荐（推荐页官方数据）

    /// 酷狗官方每日推荐：gateway `/everyday/v1/get_song_recommend`
    /// （x-router: everyday.kugou.com，与 KuGouMusicApi 的
    /// everyday_recommend 同路由）。未登录也能拉（按设备 mid
    /// 出推荐），登录后带 token/userid 出个性化结果。路由被拒
    /// 时再试一次不带 x-router 的同路径；两路都空则返回空，
    /// 由推荐页退回歌单广场派生。歌曲行复用目录层解析，
    /// 与榜单/搜索同一套 Track 形态。
    func everydayRecommendTracks(cookie: String?) async -> [Track] {
        let fields = cookie.map { Self.cookieFields($0) } ?? [:]
        for router in ["everyday.kugou.com", nil] as [String?] {
            do {
                let root = try await androidRequest(
                    path: "/everyday/v1/get_song_recommend", method: "GET",
                    query: ["platform": "ios"], body: nil, router: router, fields: fields)
                let data = root["data"] as? [String: Any] ?? [:]
                let rows = (data["song_list"] as? [[String: Any]])
                    ?? (data["list"] as? [[String: Any]])
                    ?? (data["songs"] as? [[String: Any]])
                    ?? (data["info"] as? [[String: Any]])
                    ?? (root["song_list"] as? [[String: Any]]) ?? []
                var seen: Set<String> = []
                let tracks: [Track] = rows.compactMap { row in
                    var item = row
                    // 每日推荐行与榜单行同形：filename 是「歌手 - 歌名」。
                    let parts = (Self.text(in: row, keys: ["filename"]) ?? "").components(separatedBy: " - ")
                    if parts.count >= 2 {
                        item["singername"] = parts[0]
                        item["songname"] = parts.dropFirst().joined(separator: " - ")
                    }
                    if let hash = Self.text(in: row, keys: ["320hash"]), !hash.isEmpty { item["hash_320"] = hash }
                    if let hash = Self.text(in: row, keys: ["sqhash"]), !hash.isEmpty { item["hash_flac"] = hash }
                    if let cover = Self.text(in: row, keys: ["album_sizable_cover"]) { item["img"] = cover }
                    return LXCatalogService.parseTrack(item, source: .kg)
                }.filter { seen.insert($0.playbackKey).inserted }
                Task { @MainActor in
                    DiagnosticLogStore.shared.append(level: tracks.isEmpty ? .warning : .info, category: "Kugou", message: "每日推荐(everyday)", detail: "interface=/everyday/v1/get_song_recommend router=\(router ?? "none") rows=\(rows.count) parsed=\(tracks.count) dataKeys=\(data.keys.sorted().joined(separator: ","))")
                }
                if !tracks.isEmpty { return tracks }
            } catch {
                Task { @MainActor in
                    DiagnosticLogStore.shared.append(level: .warning, category: "Kugou", message: "每日推荐(everyday)失败", detail: "interface=/everyday/v1/get_song_recommend router=\(router ?? "none") error=\(error.localizedDescription)")
                }
            }
        }
        return []
    }

    private func baseParameters(clientTime: Int) -> [String: String] {
        [
            "dfid": "-",
            "mid": deviceMid,
            "uuid": "-",
            "appid": "1005",
            "clientver": "20489",
            "clienttime": String(clientTime),
        ]
    }

    private static func request(endpoint: URL, parameters: [String: String]) throws -> URLRequest {
        var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)!
        components.queryItems = parameters
            .sorted { $0.key < $1.key }
            .map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = components.url else { throw APIError.invalidResponse }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        request.setValue("https://www.kugou.com/", forHTTPHeaderField: "Referer")
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
                         forHTTPHeaderField: "User-Agent")
        request.setValue("1", forHTTPHeaderField: "kg-rc")
        request.setValue("5d816a0", forHTTPHeaderField: "kg-thash")
        request.setValue("1", forHTTPHeaderField: "kg-rec")
        request.setValue("B9EDA08A64250DEFFBCADDEE00F8F25F", forHTTPHeaderField: "kg-rf")
        if let dfid = parameters["dfid"] { request.setValue(dfid, forHTTPHeaderField: "dfid") }
        if let clientTime = parameters["clienttime"] { request.setValue(clientTime, forHTTPHeaderField: "clienttime") }
        if let mid = parameters["mid"] { request.setValue(mid, forHTTPHeaderField: "mid") }
        return request
    }

    private func cookieHeader() -> String {
        (cookieStorage.cookies ?? [])
            .sorted { $0.name < $1.name }
            .map { "\($0.name)=\($0.value)" }
            .joined(separator: "; ")
    }

    private static func signature(_ parameters: [String: String]) -> String {
        let joined = parameters
            .map { "\($0.key)=\($0.value)" }
            .sorted()
            .joined()
        return md5("NVPh5oo715z5DIWAeQlhMDsWXXQV4hwt\(joined)NVPh5oo715z5DIWAeQlhMDsWXXQV4hwt")
    }

    private static func md5(_ value: String) -> String {
        Insecure.MD5.hash(data: Data(value.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private static func isSuccess(_ response: URLResponse) -> Bool {
        (response as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } == true
    }

    private static func jsonObject(from data: Data) -> [String: Any]? {
        try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private static func text(_ value: Any?) -> String? {
        if let value = value as? String, !value.isEmpty { return value }
        if let value = value as? NSNumber { return value.stringValue }
        return nil
    }

    private static func firstURL(in value: Any) -> String? {
        if let string = value as? String,
           let url = URL(string: string),
           let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
            return string
        }
        if let object = value as? [String: Any] {
            let preferredKeys = ["url", "play_url", "playUrl", "audio_url", "audioUrl",
                                 "backup_url", "backupUrl", "file_url", "fileUrl"]
            for key in preferredKeys where object[key] != nil {
                if let result = firstURL(in: object[key]!) { return result }
            }
            for child in object.values {
                if let result = firstURL(in: child) { return result }
            }
        }
        if let array = value as? [Any] {
            for child in array {
                if let result = firstURL(in: child) { return result }
            }
        }
        return nil
    }

    private static func randomDfid() -> String {
        let characters = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        return String((0..<24).compactMap { _ in characters.randomElement() })
    }

    private static func qualityToken(for value: String) -> String {
        switch value.lowercased().replacingOccurrences(of: " ", with: "") {
        case "standard", "128", "128k": return "128"
        case "higher", "exhigh", "320", "320k": return "320"
        case "lossless", "flac": return "flac"
        case "hires", "flac24bit", "highres": return "high"
        case "atmos": return "viper_atmos"
        case "master", "jymaster": return "viper_clear"
        case "dolby", "surround": return "dolby"
        default: return value
        }
    }

    private static func canonicalQuality(_ value: String) -> String {
        switch value.lowercased().replacingOccurrences(of: " ", with: "") {
        case "128", "128k", "mp3": return "128k"
        case "320", "320k": return "320k"
        case "flac", "lossless": return "flac"
        case "high", "hires", "flac24", "flac24bit": return "flac24bit"
        case "viper_atmos", "atmos": return "atmos"
        case "viper_clear", "master": return "jymaster"
        case "dolby": return "dolby"
        default: return value
        }
    }

    /// The requested quality is not proof of what the tracker returned. Some
    /// KuGou responses omit the quality field altogether, so keep that result
    /// explicitly unknown instead of turning a Master request into a false
    /// Master badge.
    private static func resolvedQuality(in payload: Any) -> String {
        guard let object = payload as? [String: Any] else { return "unknown" }
        if let returned = text(in: object, keys: [
            "quality", "type", "format", "ext", "extension"
        ]) {
            return canonicalQuality(returned)
        }
        if let bitrate = integer(in: object, keys: ["bitrate", "bit_rate", "br"]) {
            let bits = bitrate < 1_000 ? bitrate * 1_000 : bitrate
            switch bits {
            case 900_000...: return "flac24bit"
            case 600_000..<900_000: return "flac"
            case 300_000..<600_000: return "320k"
            case 100_000..<160_000: return "128k"
            default: return "unknown"
            }
        }
        return "unknown"
    }

    private static func integer(_ value: Any?) -> Int? {
        if let value = value as? NSNumber { return value.intValue }
        if let value = value as? String { return Int(value) }
        return nil
    }

    private static func cookieFields(_ cookie: String) -> [String: String] {
        cookie.split(separator: ";").reduce(into: [String: String]()) { result, item in
            let pair = item.split(separator: "=", maxSplits: 1).map(String.init)
            guard pair.count == 2 else { return }
            result[pair[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] =
                pair[1].trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private static func formEncoded(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? value
    }

    private static func jsonEscaped(_ value: String) -> String {
        // `["value"]` -> `value`: strip the array brackets AND the string's own quotes. Callers put the value
        // inside quotes of their own; keeping these made the register / playlist requests invalid JSON
        // (`"token":""abc""`), which Kugou answered with a 500.
        guard let data = try? JSONSerialization.data(withJSONObject: [value]),
              let encoded = String(data: data, encoding: .utf8),
              encoded.hasPrefix("[\""), encoded.hasSuffix("\"]") else { return value }
        return String(encoded.dropFirst(2).dropLast(2))
    }

    /// KuGou's user-center request uses a raw RSA operation over a 1024-bit
    /// public key, represented as uppercase hexadecimal. Security.framework
    /// performs the operation locally; the Cookie and token never leave the
    /// request that is already being made to KuGou.
    private static func rawRSAHex(_ data: Data) -> String? {
        let modulusBase64 = "MIGfMA0GCSqGSIb3DQEBAQUAA4GNADCBiQKBgQDIAG7QOELSYoIJvTFJhMpe1s/gbjDJX51HBNnEl5HXqTW6lQ7LC8jr9fWZTwusknp+sVGzwd40MwP6U5yDE27M/X1+UR4tvOGOqp94TJtQ1EPnWGWXngpeIW5GxoQGao1rmYWAu6oi1z9XkChrsUdC6DJE5E221wf/4WLFxwAtRQIDAQAB"
        // The constant is an X.509 SubjectPublicKeyInfo; SecKeyCreateWithData wants the bare
        // PKCS#1 key, so drop the 22-byte SPKI header. Passing the full SPKI made key creation
        // fail, every profile request was skipped and the account showed no nickname.
        guard let spki = Data(base64Encoded: modulusBase64), spki.count > 22 else { return nil }
        let der = Data(spki.dropFirst(22))
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPublic,
            kSecAttrKeySizeInBits as String: 1024,
        ]
        guard let key = SecKeyCreateWithData(der as CFData, attributes as CFDictionary, nil),
              SecKeyIsAlgorithmSupported(key, .encrypt, .rsaEncryptionRaw) else { return nil }
        let keyLength = SecKeyGetBlockSize(key)
        guard data.count <= keyLength else { return nil }
        var padded = Data(repeating: 0, count: keyLength)
        // Match KuGou's client implementation: the payload occupies the
        // leading bytes and the remaining block is zero-filled.
        padded.replaceSubrange(0..<data.count, with: data)
        var error: Unmanaged<CFError>?
        guard let encrypted = SecKeyCreateEncryptedData(
            key, .rsaEncryptionRaw, padded as CFData, &error
        ) as Data? else { return nil }
        return encrypted.map { String(format: "%02X", $0) }.joined()
    }

    private static func text(in object: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let value = object[key] as? String,
               !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return value }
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

    private static func mergedCookie(original: String, response: HTTPURLResponse?) -> String? {
        guard let response,
              let header = response.allHeaderFields.first(where: {
                  String(describing: $0.key).lowercased() == "set-cookie"
              })?.value else { return nil }
        var values = cookieFields(original)
        for part in String(describing: header).split(separator: ",") {
            let pair = part.split(separator: ";", maxSplits: 1).first.map(String.init) ?? ""
            let fields = pair.split(separator: "=", maxSplits: 1).map(String.init)
            if fields.count == 2 { values[fields[0].trimmingCharacters(in: .whitespaces)] = fields[1] }
        }
        return values.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
    }

}

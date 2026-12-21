import CommonCrypto
import CryptoKit
import Foundation
import Security

/// Host-direct NetEase comment like/unlike (fix184).
///
/// Why host-direct: the plugin path (`coda.comments@1
/// likeComment`) was rejected by NetEase risk control with
/// 「系统检测到您的设备存在安全风险，请更换设备后再尝试
/// 操作哦」 (user report 2026-12-20). The host cannot see
/// or change how the plugin builds its request; what the
/// host pushes into the plugin session is the desktop
/// cookie profile (`NeteaseCookieJar.pluginSessionCookies`:
/// `os=pc`, desktop `appver`, the shared fallback
/// `clientSign`), while community request layers of this
/// family regenerate `NMTID` per request and mix client
/// identities (iPhone UA over a PC header and the like) —
/// exactly the device-fingerprint inconsistency the
/// official risk control flags. The QQ comment writes
/// already moved host-direct in this same fix; the
/// NetEase like follows, reusing the two host precedents
/// that already speak to NetEase directly: the NCBL
/// reporter's stable device identity (same
/// `desktopCookiePairs()` source) and the pre-stage-4
/// built-in client's eapi/weapi transports, whose comment
/// writer already handled this same device rejection by
/// trying the other transport once and then stopping.
///
/// Transport plan (community-canonical route, both
/// transports): `POST /api/v1/comment/like|unlike` with
/// `{threadId: "R_SO_4_<songID>", commentId}`.
/// 1. eapi (primary): `interface.music.163.com/eapi/...`
///    with a self-consistent iPhone header identity —
///    UA, `os`/`appver`/`osver`/`channel` and the stable
///    jar `deviceId` all describe the same client, and
///    `NMTID`/`_ntes_nuid`/`WNMCID` ride along unchanged
///    across requests instead of being regenerated.
/// 2. weapi (single fallback, only after a device-risk
///    rejection on eapi): `music.163.com/weapi/...` with
///    `csrf_token` in body and query, the web cookie
///    header (`webCookieHeader()`), browser UA and
///    Referer. A second device-risk rejection stops the
///    chain: repeated hits only worsen the account risk
///    score (the pre-stage-4 writer's rule).
/// Any other business rejection surfaces as-is; a
/// transport failure is `.uncertain` and is never resent
/// (the sheet rolls its optimistic update back and the
/// user can tap again deliberately).
///
/// fix211: the two transports also serve host-direct
/// reads the plugin cannot supply (account followers,
/// cumulative listen time) through `readJSON`, under
/// the same one-fallback risk discipline.
enum NeteaseCommentLikeError: Error, LocalizedError {
    case notLoggedIn
    /// Official risk control refused this device. The
    /// server wording is preserved when present.
    case deviceRisk(message: String?)
    /// Server rejected with a business code.
    case rejected(code: Int, message: String?)
    /// Transport failed after the request may have
    /// landed: never resent automatically.
    case uncertain(String)

    var errorDescription: String? {
        switch self {
        case .notLoggedIn:
            return "网易云登录已过期"
        case .deviceRisk(let message):
            return message ?? "系统检测到您的设备存在安全风险，请更换设备后再尝试操作哦"
        case .rejected(_, let message):
            return message ?? "点赞操作被拒绝"
        case .uncertain(let detail):
            return detail
        }
    }
}

@MainActor
enum NeteaseCommentLike {
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.timeoutIntervalForRequest = 15
        return URLSession(configuration: config)
    }()

    /// Set-state like/unlike for one NetEase song comment.
    /// `commentID` is the plugin comment id (the official
    /// numeric comment id as a string).
    static func setCommentLiked(
        songID: Int, commentID: String, liked: Bool
    ) async throws {
        let jar = NeteaseCookieJar.shared
        guard jar.isLoggedIn, let pairs = jar.desktopCookiePairs() else {
            throw NeteaseCommentLikeError.notLoggedIn
        }
        let action = liked ? "like" : "unlike"
        let uri = "/api/v1/comment/\(action)"
        let commentValue: Any = Int(commentID).map { $0 as Any } ?? commentID
        let data: [String: Any] = [
            "threadId": "R_SO_4_\(songID)",
            "commentId": commentValue,
        ]
        do {
            _ = try await eapiLike(uri: uri, data: data, pairs: pairs)
            log(level: .info, message: "网易云评论点赞成功",
                detail: "action=\(action) transport=eapi songID=\(songID)")
            return
        } catch let error as NeteaseCommentLikeError {
            guard case .deviceRisk = error else { throw error }
            log(level: .warning, message: "网易云评论点赞被风控拦截，改走 weapi 一次",
                detail: "action=\(action) transport=eapi songID=\(songID)")
        }
        do {
            _ = try await weapiLike(uri: uri, data: data, jar: jar)
            log(level: .info, message: "网易云评论点赞成功",
                detail: "action=\(action) transport=weapi songID=\(songID)")
        } catch let error as NeteaseCommentLikeError {
            if case .deviceRisk = error {
                log(level: .warning, message: "网易云评论点赞被风控拦截",
                    detail: "action=\(action) transport=weapi songID=\(songID)")
            }
            throw error
        }
    }

    /// Host-direct read over the same two transports
    /// (fix211: account followers and cumulative listen
    /// time, which the plugin cannot supply). Same risk
    /// discipline as the like writer: eapi first, one
    /// weapi attempt after a device-risk rejection, a
    /// second rejection stops the chain — reads are
    /// user-initiated and low-frequency, never retried
    /// in a loop. Returns the decoded response object.
    static func readJSON(
        uri: String, data: [String: Any], operation: String
    ) async throws -> [String: Any] {
        let jar = NeteaseCookieJar.shared
        guard jar.isLoggedIn, let pairs = jar.desktopCookiePairs() else {
            throw NeteaseCommentLikeError.notLoggedIn
        }
        do {
            return try await eapiLike(uri: uri, data: data, pairs: pairs, uncertainPrefix: "网络请求失败")
        } catch let error as NeteaseCommentLikeError {
            guard case .deviceRisk = error else { throw error }
            log(level: .warning, message: "网易云宿主直连读侧被风控拦截，改走 weapi 一次",
                detail: "operation=\(operation) transport=eapi")
        }
        do {
            return try await weapiLike(uri: uri, data: data, jar: jar, uncertainPrefix: "网络请求失败")
        } catch let error as NeteaseCommentLikeError {
            if case .deviceRisk = error {
                log(level: .warning, message: "网易云宿主直连读侧被风控拦截",
                    detail: "operation=\(operation) transport=weapi")
            }
            throw error
        }
    }

    // MARK: - eapi transport

    private static func eapiLike(
        uri: String, data: [String: Any],
        pairs: [(key: String, value: String)],
        uncertainPrefix: String = "网络请求失败，点赞结果不明"
    ) async throws -> [String: Any] {
        func pairValue(_ key: String) -> String {
            pairs.first(where: { $0.key == key })?.value ?? ""
        }
        // One self-consistent iPhone identity: the header,
        // the UA and the device cookies all describe the
        // same client. deviceId/NMTID/_ntes_nuid/WNMCID
        // come from the jar's stable synthetic identity
        // (the same values the NCBL reporter sends), never
        // regenerated per request.
        let header: [String: String] = [
            "osver": "16.2",
            "deviceId": pairValue("deviceId"),
            "os": "iPhone OS",
            "appver": "9.0.90",
            "versioncode": "140",
            "mobilename": "",
            "buildver": String(Int(Date().timeIntervalSince1970)),
            "resolution": "1920x1080",
            "__csrf": pairValue("__csrf"),
            "channel": "distribution",
            "requestId": "\(timestampMilliseconds)_\(randomDigits(length: 4))",
            "MUSIC_U": pairValue("MUSIC_U"),
        ]
        var requestData = data
        requestData["header"] = header
        requestData["e_r"] = false
        let json = try jsonString(requestData)
        let digest = Insecure.MD5.hash(
            data: Data("nobody\(uri)use\(json)md5forencrypt".utf8))
            .map { String(format: "%02x", $0) }.joined()
        let payload = "\(uri)-36cd479b6b5-\(json)-36cd479b6b5-\(digest)"
        let params = try aesECB(Data(payload.utf8), key: "e82ckenh8dichen8")
            .map { String(format: "%02X", $0) }.joined()

        let path = uri.replacingOccurrences(of: "/api/", with: "/eapi/")
        guard let url = URL(string: "https://interface.music.163.com\(path)") else {
            throw NeteaseCommentLikeError.uncertain("请求构造失败")
        }
        var cookieValues = header
        cookieValues["NMTID"] = pairValue("NMTID")
        cookieValues["_ntes_nuid"] = pairValue("_ntes_nuid")
        cookieValues["WNMCID"] = pairValue("WNMCID")
        cookieValues["WEVNSM"] = pairValue("WEVNSM")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue(
            "application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue(
            "NeteaseMusic 9.0.90/5038 (iPhone; iOS 16.2; zh_CN)",
            forHTTPHeaderField: "User-Agent")
        request.setValue(
            encodedCookieHeader(cookieValues), forHTTPHeaderField: "Cookie")
        request.httpBody = formEncodedData(["params": params])
        return try await send(request, uncertainPrefix: uncertainPrefix)
    }

    // MARK: - weapi transport

    private static func weapiLike(
        uri: String, data: [String: Any], jar: NeteaseCookieJar,
        uncertainPrefix: String = "网络请求失败，点赞结果不明"
    ) async throws -> [String: Any] {
        let csrf = jar.csrfToken
        let path = uri.replacingOccurrences(of: "/api/", with: "/weapi/")
        // csrf_token rides in the query as well as the
        // body: write routes silently drop requests whose
        // query token is missing.
        guard let url = URL(
            string: "https://music.163.com\(path)?csrf_token=\(encodeURIComponent(csrf))")
        else {
            throw NeteaseCommentLikeError.uncertain("请求构造失败")
        }
        var requestData = data
        requestData["csrf_token"] = csrf
        let json = try jsonString(requestData)
        let secretKey = makeWeapiSecretKey()
        let firstPass = try aesCBC(Data(json.utf8), key: "0CoJUm6Qyw8W8jud")
            .base64EncodedString()
        let params = try aesCBC(Data(firstPass.utf8), key: secretKey)
            .base64EncodedString()
        let encSecKey = try rsaEncryptWeapiSecret(secretKey)

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue(
            "application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36 Edg/124.0.0.0",
            forHTTPHeaderField: "User-Agent")
        request.setValue("https://music.163.com", forHTTPHeaderField: "Referer")
        request.setValue(jar.webCookieHeader(), forHTTPHeaderField: "Cookie")
        request.httpBody = formEncodedData(
            ["params": params, "encSecKey": encSecKey])
        return try await send(request, uncertainPrefix: uncertainPrefix)
    }

    // MARK: - Response handling

    private static func send(_ request: URLRequest, uncertainPrefix: String) async throws -> [String: Any] {
        let body: Data
        let response: URLResponse
        do {
            (body, response) = try await session.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw NeteaseCommentLikeError.uncertain(
                "\(uncertainPrefix)：\(error.localizedDescription)")
        }
        guard let http = response as? HTTPURLResponse else {
            throw NeteaseCommentLikeError.uncertain("响应形态不识别")
        }
        guard !body.isEmpty else {
            // The web/eapi hosts answer 200 with an empty
            // body when the request lacks the device
            // cookies they expect; treat it as a device
            // rejection so the other transport gets its
            // single chance.
            throw NeteaseCommentLikeError.deviceRisk(message: nil)
        }
        let object = (try? JSONSerialization.jsonObject(with: body))
            as? [String: Any] ?? [:]
        let code = businessCode(from: object["code"]) ?? http.statusCode
        let message = (object["message"] as? String)
            ?? (object["msg"] as? String)
        if code == 200 {
            return object
        }
        if isDeviceRiskRejection(code: code, message: message) {
            throw NeteaseCommentLikeError.deviceRisk(message: message)
        }
        if code == 301 || code == 401 || code == 403 {
            throw NeteaseCommentLikeError.notLoggedIn
        }
        throw NeteaseCommentLikeError.rejected(code: code, message: message)
    }

    /// Device-risk wording, ported from the pre-stage-4
    /// comment writer's detector plus this report's exact
    /// official sentence. Code -460 is the network-risk
    /// sibling (「检测到您的网络环境存在风险」).
    private static func isDeviceRiskRejection(code: Int, message: String?) -> Bool {
        if code == -460 || code == 512 { return true }
        guard let message else { return false }
        let text = message.lowercased()
        return text.contains("更换设备")
            || text.contains("切换设备")
            || text.contains("换个设备")
            || text.contains("安全风险")
            || text.contains("安全验证")
            || text.contains("安全使用")
            || text.contains("网络环境存在风险")
            || text.contains("device")
            || text.contains("risk")
    }

    private static func businessCode(from value: Any?) -> Int? {
        if let number = value as? NSNumber { return number.intValue }
        if let string = value as? String { return Int(string) }
        return nil
    }

    // MARK: - Encoding helpers

    private static func jsonString(_ object: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(
            withJSONObject: object, options: [.sortedKeys])
        guard let string = String(data: data, encoding: .utf8) else {
            throw NeteaseCommentLikeError.uncertain("请求构造失败")
        }
        return string
    }

    private static func formEncodedData(_ form: [String: String]) -> Data {
        Data(form.keys.sorted().map { key in
            "\(encodeURIComponent(key))=\(encodeURIComponent(form[key] ?? ""))"
        }.joined(separator: "&").utf8)
    }

    private static func encodedCookieHeader(_ values: [String: String]) -> String {
        values.keys.sorted().map { key in
            "\(encodeURIComponent(key))=\(encodeURIComponent(values[key] ?? ""))"
        }.joined(separator: "; ")
    }

    private static func encodeURIComponent(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-_.!~*'()")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    private static var timestampMilliseconds: Int64 {
        Int64(Date().timeIntervalSince1970 * 1_000)
    }

    private static func randomDigits(length: Int) -> String {
        var generator = SystemRandomNumberGenerator()
        return String((0..<length).compactMap { _ in
            "0123456789".randomElement(using: &generator)
        })
    }

    // MARK: - Crypto (ported from the pre-stage-4 client)

    private static func aesECB(_ data: Data, key: String) throws -> Data {
        var output = Data(count: data.count + kCCBlockSizeAES128)
        let outputCapacity = output.count
        var outputLength = 0
        let status = output.withUnsafeMutableBytes { outputBytes in
            data.withUnsafeBytes { dataBytes in
                key.withCString { keyBytes in
                    CCCrypt(
                        CCOperation(kCCEncrypt),
                        CCAlgorithm(kCCAlgorithmAES),
                        CCOptions(kCCOptionPKCS7Padding) | CCOptions(kCCOptionECBMode),
                        keyBytes,
                        kCCKeySizeAES128,
                        nil,
                        dataBytes.baseAddress,
                        data.count,
                        outputBytes.baseAddress,
                        outputCapacity,
                        &outputLength)
                }
            }
        }
        guard status == kCCSuccess else {
            throw NeteaseCommentLikeError.uncertain("请求构造失败")
        }
        output.removeSubrange(outputLength..<output.count)
        return output
    }

    private static func aesCBC(_ data: Data, key: String) throws -> Data {
        let iv = "0102030405060708"
        var output = Data(count: data.count + kCCBlockSizeAES128)
        let outputCapacity = output.count
        var outputLength = 0
        let status = output.withUnsafeMutableBytes { outputBytes in
            data.withUnsafeBytes { dataBytes in
                key.withCString { keyBytes in
                    iv.withCString { ivBytes in
                        CCCrypt(
                            CCOperation(kCCEncrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyBytes,
                            kCCKeySizeAES128,
                            ivBytes,
                            dataBytes.baseAddress,
                            data.count,
                            outputBytes.baseAddress,
                            outputCapacity,
                            &outputLength)
                    }
                }
            }
        }
        guard status == kCCSuccess else {
            throw NeteaseCommentLikeError.uncertain("请求构造失败")
        }
        output.removeSubrange(outputLength..<output.count)
        return output
    }

    private static func makeWeapiSecretKey() -> String {
        let characters = Array(
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        var generator = SystemRandomNumberGenerator()
        return String((0..<16).compactMap { _ in
            characters.randomElement(using: &generator)
        })
    }

    private static func rsaEncryptWeapiSecret(_ secret: String) throws -> String {
        guard let subjectPublicKeyInfo = Data(base64Encoded: weapiPublicKey),
              subjectPublicKeyInfo.count > 22 else {
            throw NeteaseCommentLikeError.uncertain("请求构造失败")
        }
        let pkcs1Key = subjectPublicKeyInfo.dropFirst(22)
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass: kSecAttrKeyClassPublic,
            kSecAttrKeySizeInBits: 1_024,
        ]
        var keyError: Unmanaged<CFError>?
        guard let publicKey = SecKeyCreateWithData(
            Data(pkcs1Key) as CFData,
            attributes as CFDictionary,
            &keyError)
        else {
            throw NeteaseCommentLikeError.uncertain("请求构造失败")
        }
        let message = Data(String(secret.reversed()).utf8)
        let blockSize = SecKeyGetBlockSize(publicKey)
        guard message.count <= blockSize else {
            throw NeteaseCommentLikeError.uncertain("请求构造失败")
        }
        var paddedMessage = Data(repeating: 0, count: blockSize)
        paddedMessage.replaceSubrange(
            (blockSize - message.count)..<blockSize,
            with: message)
        var encryptionError: Unmanaged<CFError>?
        guard let encrypted = SecKeyCreateEncryptedData(
            publicKey,
            .rsaEncryptionRaw,
            paddedMessage as CFData,
            &encryptionError) as Data?
        else {
            throw NeteaseCommentLikeError.uncertain("请求构造失败")
        }
        return encrypted.map { String(format: "%02x", $0) }.joined()
    }

    private static let weapiPublicKey =
        "MIGfMA0GCSqGSIb3DQEBAQUAA4GNADCBiQKBgQDgtQn2JZ34ZC28NWYpAUd98iZ37BUrX/aKzmFbt7clFSs6sXqHauqKWqdtLkF2KexO40H1YTX8z2lSgBBOAxLsvaklV8k4cBFK9snQXE9/DDaFt6Rr7iVZMldczhC0JNgTz+SHXT6CBHuX3e9SdB1Ua44oncaTWz7OBGLbCiK45wIDAQAB"

    private static func log(
        level: DiagnosticLogStore.Level, message: String, detail: String
    ) {
        DiagnosticLogStore.shared.append(
            level: level, category: "网易云评论", message: message,
            detail: detail, runCategory: .network)
    }
}

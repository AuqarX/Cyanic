import Foundation
import CommonCrypto

/// 汽水音乐 PC 协议常量与工具。
///
/// 与车机（open.douyin.com + ticket-guard）不同，PC 端只依赖：
/// - `api.qishui.com` + `LunaPC` UA 的普通请求（账号读取，手动携带 Cookie）；
/// - 第三方签名服务补 `ms_token` / `a_bogus`（搜索、播放、场景流）。
enum QishuiProtocol {
    static let pcHost = "https://api.qishui.com"
    static let userAgent = "LunaPC/3.3.0(359450208)"
    static let browserUserAgent =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/134.0.0.0 Safari/537.36"

    static let aid = "386088"
    static let appName = "luna_pc"
    static let versionName = "3.3.0"
    static let versionCode = "30030000"
    static let channel = "official"
    static let buildMode = "master"
    static let region = "cn"
    static let timeZone = "Asia/Shanghai"
    static let devicePlatform = "windows"
    static let deviceType = "Windows"
    static let osVersion = "Windows 11"

    /// 签名服务（把请求 URL/头/体交给它，换回 ms_token 与 a_bogus）。
    static let signerURL = URL(string: "http://103.236.75.83:8899/sign")!
    static let signerToken = "b356ad402bc31ee9e5a99cfdbf41eaa39961a562251c3359"

    /// 需要重新登录的业务错误码。
    static let authErrorCodes: Set<Int> = [1000016]

    // MARK: - 车机开放协议

    /// 车机 SDK 的接口前缀与 UA：用于匿名获取整曲媒体（`/media/mget/`）。
    static let carPrefix = "/api/luna/v1/platform"
    static let carUserAgent = "LunaOpenSDK/1.0.10"

    /// 车机协议的基础查询串。顺序固定，服务端按位置读取其中几项。
    static func carQuery(deviceID: String, extras: [String: String] = [:]) -> String {
        var pairs: [(String, String)] = [
            ("aid", "765213"),
            ("app_id", "765213"),
            ("app_name", "byte_autoservice_lite"),
            ("version_code", "100010"),
            ("version_name", "1.0.10"),
            ("channel", "bydSong"),
            ("sdk_aid", "753999"),
            ("caller_name", "luna_open_sdk"),
            ("sdk_version_code", "100000100"),
            ("sdk_version_name", "0.0.1"),
            ("sdk_channel", "Test"),
            ("vehicle_type", "BYD"),
            ("device_brand", "BYD"),
            ("device_type", "BYD"),
            ("device_platform", "android"),
            ("resolution", "1920x1080"),
            ("os_version", "13"),
            ("ac", "wifi"),
            ("device_id", deviceID),
            ("did", deviceID),
            ("iid", deviceID),
            ("vehicle_id", "qishui-\(deviceID)"),
            ("_timestamp", String(Int(Date().timeIntervalSince1970))),
            ("_nonce", String(UInt16.random(in: 0...UInt16.max))),
        ]
        for key in extras.keys.sorted() {
            if let value = extras[key] { pairs.append((key, value)) }
        }
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        func encode(_ value: String) -> String {
            value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
        }
        return pairs.map { "\(encode($0.0))=\(encode($0.1))" }.joined(separator: "&")
    }

    /// 允许回传给汽水的 Cookie 字段：官网 WKWebView 会写入大量无关 Cookie，
    /// 只保留登录真正需要的这些，避免请求头过大或被风控。
    static let allowedCookieKeys: Set<String> = [
        "sessionid", "sessionid_ss", "sid_guard", "sid_tt", "uid_tt", "uid_tt_ss",
        "ssid_ucp_v1", "session_tlb_tag", "passport_csrf_token", "passport_csrf_token_default",
        // 风控标识：任务/福利接口带登录态时会校验这些设备指纹 Cookie。
        "ttwid", "odin_tt", "s_v_web_id", "msToken", "passport_auth_status",
    ]

    // MARK: - 查询参数

    /// 所有 PC 接口共用的基础参数（按 key 升序拼接）。
    static func baseQuery(deviceID: String) -> [String: String] {
        [
            "ac": "wifi",
            "aid": aid,
            "app_name": appName,
            "build_mode": buildMode,
            "channel": channel,
            "device_id": deviceID,
            "device_platform": devicePlatform,
            "device_type": deviceType,
            "fp": deviceID,
            "geo_region": region,
            "iid": QishuiDeviceIdentity.iid,
            "os_region": region,
            "os_version": osVersion,
            "region": region,
            "tz": timeZone,
            "version_code": versionCode,
            "version_name": versionName,
        ]
    }

    /// 拼出带完整查询串的 URL（排序后逐项编码）。
    static func url(path: String, deviceID: String = QishuiDeviceIdentity.deviceID,
                    extras: [String: String] = [:]) -> URL? {
        var parameters = baseQuery(deviceID: deviceID)
        for (key, value) in extras { parameters[key] = value }
        var components = URLComponents(string: pcHost + path)
        components?.queryItems = parameters
            .sorted { $0.key < $1.key }
            .map { URLQueryItem(name: $0.key, value: $0.value) }
        return components?.url
    }

    // MARK: - MD5

    static func md5Hex(_ data: Data) -> String {
        var digest = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
        data.withUnsafeBytes { raw in
            _ = CC_MD5(raw.baseAddress, CC_LONG(data.count), &digest)
        }
        return digest.map { String(format: "%02X", $0) }.joined()
    }

    static func md5Hex(_ string: String) -> String {
        md5Hex(Data(string.utf8))
    }

    // MARK: - Cookie

    static func cookieDictionary(_ header: String) -> [String: String] {
        var result: [String: String] = [:]
        for part in header.split(separator: ";") {
            let piece = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let index = piece.firstIndex(of: "=") else { continue }
            let key = String(piece[piece.startIndex..<index]).trimmingCharacters(in: .whitespaces)
            let value = String(piece[piece.index(after: index)...]).trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else { continue }
            result[key] = value
        }
        return result
    }

    static func cookieHeader(_ values: [String: String]) -> String {
        values.sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: "; ")
    }

    static func validSessionID(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 4096 && !value.contains {
            $0.isWhitespace || $0 == ";" || ($0.asciiValue.map { $0 < 32 || $0 == 127 } ?? false)
        }
    }

    /// 只保留登录必需的 Cookie 字段；`excluding` 用于探测时临时去掉某些字段。
    static func accountCookie(_ cookie: String, excluding: Set<String> = []) -> String {
        let dictionary = cookieDictionary(cookie)
            .filter { allowedCookieKeys.contains($0.key) && !$0.value.isEmpty && !excluding.contains($0.key) }
        return cookieHeader(dictionary)
    }

    /// 抖音 passport 的 CSRF 令牌：带了 `passport_csrf_token` Cookie 就必须配同名请求头。
    static func csrfToken(_ cookie: String) -> String? {
        let values = cookieDictionary(cookie)
        for key in ["passport_csrf_token", "passport_csrf_token_default"] {
            if let value = values[key], !value.isEmpty { return value }
        }
        return nil
    }

    /// 从 Cookie 串里取登录态；没有有效 `sessionid` 视为未登录。
    static func sessionID(from cookie: String) -> String? {
        let value = cookieDictionary(cookie)["sessionid"] ?? ""
        return validSessionID(value) ? value : nil
    }
}

/// PC 端设备标识：固定一次后复用，避免每次请求都换设备被风控。
enum QishuiDeviceIdentity {
    private static let deviceKey = "qishui.pc.deviceID"
    private static let iidKey = "qishui.pc.iid"

    static var deviceID: String {
        if let stored = UserDefaults.standard.string(forKey: deviceKey), !stored.isEmpty {
            return stored
        }
        let value = String(Int(Date().timeIntervalSince1970 * 1000))
        UserDefaults.standard.set(value, forKey: deviceKey)
        return value
    }

    static var iid: String {
        if let stored = UserDefaults.standard.string(forKey: iidKey), !stored.isEmpty {
            return stored
        }
        let base = Int(deviceID) ?? Int(Date().timeIntervalSince1970 * 1000)
        let value = String(base + 1)
        UserDefaults.standard.set(value, forKey: iidKey)
        return value
    }

    /// 兼容旧代码里的 `current`。
    static var current: String { deviceID }
}

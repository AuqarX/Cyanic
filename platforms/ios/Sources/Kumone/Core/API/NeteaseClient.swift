import Foundation
import os.log

enum NeteaseAPIError: LocalizedError {
    case http(Int)
    case business(code: Int, message: String?)
    case needLogin
    case decoding(String)
    /// HTTP 2xx with an empty body. NetEase's web endpoints do this when the
    /// request lacks the browser/device cookies they expect; callers use it
    /// as the signal to retry or switch transport (weapi → eapi).
    case emptyResponse(Int)

    var errorDescription: String? {
        switch self {
        case .http(let status): return String(localized: "网络错误 (\(status))")
        case .business(let code, let message): return message ?? String(localized: "接口错误 (\(code))")
        case .needLogin: return String(localized: "需要登录")
        case .decoding: return String(localized: "数据加载失败，请稍后重试")
        case .emptyResponse: return String(localized: "数据加载失败，请稍后重试")
        }
    }
}

/// Transport layer for NetEase Cloud Music. Owns the cookie jar and performs
/// weapi / eapi encrypted requests.
///
/// The request shape follows the reference direct-client implementation:
/// weapi requests carry a fully processed browser cookie set (device id,
/// `_ntes_nuid`/`_ntes_nnid`, `WNMCID`, `NMTID`, client profile fields) —
/// forwarding only `MUSIC_U` makes several web endpoints answer HTTP 200
/// with an empty body. eapi requests carry an iOS client header; signed-in
/// ("authenticated") eapi calls send that header as the cookie header too.
final class NeteaseClient: @unchecked Sendable {
    static let shared = NeteaseClient()

    private static let log = Logger(subsystem: "im.missuo.kumone", category: "api")
    private static let weapiUserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36 Edg/124.0.0.0"
    private static let eapiUserAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148"
    private static let eapiAuthenticatedUserAgent =
        "NeteaseMusic 9.0.90/5038 (iPhone; iOS 16.2; zh_CN)"
    private static let plainUserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/125.0.0.0 Safari/537.36"

    private let session: URLSession
    private let cookieLock = NSLock()
    private var cookies: [String: String] = [:]
    private let cookieFileURL: URL

    /// Synthetic device identity used when the stored session has none.
    /// Generated once per client (i.e. per app launch), like the reference.
    private let syntheticDeviceID: String
    private let syntheticWNMCID: String

    private init() {
        let config = URLSessionConfiguration.default
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.timeoutIntervalForRequest = 15
        session = URLSession(configuration: config)

        syntheticDeviceID = Self.randomString(length: 52, characters: "0123456789ABCDEF")
        syntheticWNMCID = "\(Self.randomString(length: 6, characters: "abcdefghijklmnopqrstuvwxyz")).\(Self.timestampMilliseconds).01.0"

        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Kumone", isDirectory: true)
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        cookieFileURL = support.appendingPathComponent("cookies.json")
        if let data = try? Data(contentsOf: cookieFileURL),
           let stored = try? JSONDecoder().decode([String: String].self, from: data) {
            cookies = stored
        }
    }

    // MARK: - Cookies

    var isLoggedIn: Bool { cookie(named: "MUSIC_U") != nil }

    func cookie(named name: String) -> String? {
        cookieLock.lock(); defer { cookieLock.unlock() }
        return cookies[name]
    }

    func setCookies(_ new: [String: String]) {
        cookieLock.lock()
        for (k, v) in new { cookies[k] = v }
        let snapshot = cookies
        cookieLock.unlock()
        persist(snapshot)
    }

    /// Ingests a `;;`-joined raw cookie string as returned by the QR login check.
    func ingestCookieString(_ raw: String) {
        var parsed: [String: String] = [:]
        for cookie in raw.components(separatedBy: ";;") {
            guard let pair = cookie.components(separatedBy: ";").first,
                  let eq = pair.firstIndex(of: "=") else { continue }
            let name = pair[..<eq].trimmingCharacters(in: .whitespaces)
            let value = String(pair[pair.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, !value.isEmpty else { continue }
            parsed[name] = value
        }
        setCookies(parsed)
    }

    func clearAuthCookies() {
        cookieLock.lock()
        cookies.removeValue(forKey: "MUSIC_U")
        cookies.removeValue(forKey: "__csrf")
        let snapshot = cookies
        cookieLock.unlock()
        persist(snapshot)
    }

    private func persist(_ snapshot: [String: String]) {
        if let data = try? JSONEncoder().encode(snapshot) {
            try? data.write(to: cookieFileURL, options: .atomic)
        }
    }

    private var cookieValues: [String: String] {
        cookieLock.lock(); defer { cookieLock.unlock() }
        return cookies
    }

    private var csrfToken: String {
        cookie(named: "__csrf") ?? ""
    }

    private func absorbSetCookies(from response: HTTPURLResponse, url: URL) {
        guard let fields = response.allHeaderFields as? [String: String] else { return }
        let parsed = HTTPCookie.cookies(withResponseHeaderFields: fields, for: url)
        guard !parsed.isEmpty else { return }
        var new: [String: String] = [:]
        for c in parsed where !c.value.isEmpty && c.value != "\"\"" {
            new[c.name] = c.value
        }
        if !new.isEmpty { setCookies(new) }
    }

    // MARK: - Cookie headers

    private struct CookieProfile {
        let os: String
        let appVersion: String
        let osVersion: String
        let channel: String
    }

    private static func cookieProfile(for os: String?) -> CookieProfile {
        switch os {
        case "linux":
            CookieProfile(os: "linux", appVersion: "1.2.1.0428", osVersion: "Deepin 20.9", channel: "netease")
        case "android":
            CookieProfile(os: "android", appVersion: "8.20.20.231215173437", osVersion: "14", channel: "xiaomi")
        case "iphone":
            CookieProfile(os: "iPhone OS", appVersion: "9.0.90", osVersion: "16.2", channel: "distribution")
        default:
            CookieProfile(os: "pc", appVersion: "3.1.17.204416", osVersion: "Microsoft-Windows-10-Professional-build-19045-64bit", channel: "netease")
        }
    }

    /// The processed cookie header for weapi requests. The web endpoints
    /// return HTTP 200 with an empty body when some of these browser/device
    /// cookies are missing, so forwarding only `MUSIC_U` is not sufficient.
    private func processedWeapiCookieHeader(for path: String, overrides: [String: String]) -> String {
        var values = cookieValues
        let profile = Self.cookieProfile(for: values["os"])
        let generatedNuid = Self.randomHex(byteCount: 32)

        values["__remember_me"] = "true"
        values["ntes_kaola_ad"] = "1"
        setDefault("_ntes_nuid", value: generatedNuid, in: &values)
        setDefault("_ntes_nnid", value: "\(generatedNuid),\(Self.timestampMilliseconds)", in: &values)
        setDefault("WNMCID", value: syntheticWNMCID, in: &values)
        setDefault("WEVNSM", value: "1.0.0", in: &values)
        setDefault("osver", value: profile.osVersion, in: &values)
        setDefault("deviceId", value: syntheticDeviceID, in: &values)
        setDefault("os", value: profile.os, in: &values)
        setDefault("channel", value: profile.channel, in: &values)
        setDefault("appver", value: profile.appVersion, in: &values)

        if !path.contains("login") {
            values["NMTID"] = Self.randomHex(byteCount: 16)
        }
        for (k, v) in overrides { values[k] = v }

        return values.keys.sorted().map { key in
            "\(Self.encodeURIComponent(key))=\(Self.encodeURIComponent(values[key] ?? ""))"
        }.joined(separator: "; ")
    }

    /// Cookie header for unauthenticated eapi requests: the stored session
    /// plus iOS client defaults.
    private func eapiCookieHeader(overrides: [String: String]) -> String {
        var values = cookieValues
        values["os"] = values["os"] ?? "ios"
        values["appver"] = values["appver"] ?? "9.0.90"
        values["__remember_me"] = "true"
        for (k, v) in overrides { values[k] = v }
        return values.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
    }

    private func encodedCookieHeader(_ values: [String: String]) -> String {
        values.keys.sorted().map { key in
            "\(Self.encodeURIComponent(key))=\(Self.encodeURIComponent(values[key] ?? ""))"
        }.joined(separator: "; ")
    }

    private func setDefault(_ key: String, value: String, in values: inout [String: String]) {
        if values[key]?.isEmpty != false {
            values[key] = value
        }
    }

    // MARK: - eapi header

    private func eapiHeader(authenticated: Bool, cookieOS: String?) -> [String: String] {
        var header: [String: String]
        if authenticated {
            let values = cookieValues
            let profile = Self.cookieProfile(for: cookieOS ?? values["os"])
            header = [
                "osver": nonEmpty(values["osver"]) ?? profile.osVersion,
                "deviceId": nonEmpty(values["deviceId"]) ?? syntheticDeviceID,
                "os": cookieOS ?? nonEmpty(values["os"]) ?? profile.os,
                "appver": nonEmpty(values["appver"]) ?? profile.appVersion,
                "versioncode": nonEmpty(values["versioncode"]) ?? "140",
                "mobilename": nonEmpty(values["mobilename"]) ?? "",
                "buildver": nonEmpty(values["buildver"]) ?? String(Int(Date().timeIntervalSince1970)),
                "resolution": nonEmpty(values["resolution"]) ?? "1920x1080",
                "__csrf": csrfToken,
                "channel": nonEmpty(values["channel"]) ?? profile.channel,
                "requestId": "\(Self.timestampMilliseconds)_\(Self.randomString(length: 4, characters: "0123456789"))",
            ]
        } else {
            header = [
                "os": "ios",
                "appver": "9.0.90",
                "osver": "18.0",
                "buildver": String(Int(Date().timeIntervalSince1970)),
                "channel": "distribution",
                "requestId": "\(Self.timestampMilliseconds)_0000",
                "__csrf": csrfToken,
            ]
        }
        if let musicU = cookie(named: "MUSIC_U") {
            header["MUSIC_U"] = musicU
        }
        return header
    }

    private func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }

    // MARK: - Requests

    /// POST to `https://music.163.com/weapi<path>` with weapi encryption.
    /// Empty-body responses are retried a few times before surfacing as
    /// `NeteaseAPIError.emptyResponse`.
    func weapi(_ path: String, _ payload: [String: Any] = [:],
               cookieOverrides: [String: String] = [:]) async throws -> Data {
        let url = URL(string: "https://music.163.com/weapi\(path)")!
        let attempts = 3
        for attempt in 0..<attempts {
            var body = payload
            body["csrf_token"] = csrfToken
            let json = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
            let form = NeteaseCrypto.weapi(payload: json)

            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.httpShouldHandleCookies = false
            request.setValue(Self.weapiUserAgent, forHTTPHeaderField: "User-Agent")
            request.setValue("https://music.163.com", forHTTPHeaderField: "Referer")
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.setValue(processedWeapiCookieHeader(for: path, overrides: cookieOverrides),
                             forHTTPHeaderField: "Cookie")
            request.httpBody = Self.encodeForm(form)
            do {
                return try await perform(request)
            } catch NeteaseAPIError.emptyResponse(let status) {
                guard attempt + 1 < attempts else {
                    throw NeteaseAPIError.emptyResponse(status)
                }
                try await Task.sleep(for: .milliseconds(180 * (attempt + 1)))
            }
        }
        throw NeteaseAPIError.emptyResponse(200)
    }

    /// POST to `https://interface.music.163.com/eapi<path>` with eapi encryption.
    /// The digest is computed over the corresponding `/api<path>` path.
    /// `authenticated` requests use the signed-in client profile and send the
    /// eapi header itself as the cookie header, matching the reference client.
    func eapi(_ path: String, _ payload: [String: Any] = [:],
              authenticated: Bool = false,
              cookieOverrides: [String: String] = [:],
              domain: String = "https://interface.music.163.com",
              cookieOS: String? = nil) async throws -> Data {
        let apiPath = "/api" + path
        let header = eapiHeader(authenticated: authenticated, cookieOS: cookieOS ?? cookieOverrides["os"])
        var body = payload
        body["header"] = header
        body["e_r"] = false
        let json = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        let form = NeteaseCrypto.eapi(apiPath: apiPath, payload: json)

        let url = URL(string: "\(domain)/eapi\(path)")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue(authenticated ? Self.eapiAuthenticatedUserAgent : Self.eapiUserAgent,
                         forHTTPHeaderField: "User-Agent")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue(
            authenticated ? encodedCookieHeader(header) : eapiCookieHeader(overrides: cookieOverrides),
            forHTTPHeaderField: "Cookie"
        )
        request.httpBody = Self.encodeForm(form)
        return try await perform(request)
    }

    /// Unencrypted public API request. Kept for read-only metadata fallbacks
    /// outside the encrypted catalogue routes.
    func publicGet(_ path: String) async throws -> Data {
        let url = URL(string: "https://music.163.com/api\(path)")!
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue(Self.plainUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://music.163.com", forHTTPHeaderField: "Referer")
        return try await perform(request)
    }

    /// Same plain API, but with the signed-in cookie.
    func authedGet(_ path: String) async throws -> Data {
        let url = URL(string: "https://music.163.com/api\(path)")!
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue(Self.plainUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://music.163.com", forHTTPHeaderField: "Referer")
        request.setValue(eapiCookieHeader(overrides: [:]), forHTTPHeaderField: "Cookie")
        return try await perform(request)
    }

    private func perform(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw NeteaseAPIError.http(-1) }
        absorbSetCookies(from: http, url: request.url!)
        guard (200..<300).contains(http.statusCode) else {
            Self.log.error("HTTP \(http.statusCode) for \(request.url?.path ?? "?")")
            throw NeteaseAPIError.http(http.statusCode)
        }
        guard !data.isEmpty else {
            throw NeteaseAPIError.emptyResponse(http.statusCode)
        }
        return data
    }

    /// Performs a request and decodes the response, surfacing business-level errors.
    func decoded<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        guard !data.isEmpty else { throw NeteaseAPIError.emptyResponse(200) }
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let code = obj["code"] as? Int, code != 200 {
            if code == 301 { throw NeteaseAPIError.needLogin }
            let message = (obj["message"] as? String) ?? (obj["msg"] as? String)
            throw NeteaseAPIError.business(code: code, message: message)
        }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            Self.log.error("Decoding \(String(describing: T.self)) failed: \(error)")
            throw NeteaseAPIError.decoding(String(describing: error))
        }
    }

    // MARK: - Encoding helpers

    /// Form encoding must percent-encode '+' (Base64 payloads contain it and
    /// form decoders would otherwise read it as a space).
    private static func encodeForm(_ fields: [String: String]) -> Data {
        Data(fields.keys.sorted().map { key in
            "\(encodeURIComponent(key))=\(encodeURIComponent(fields[key] ?? ""))"
        }.joined(separator: "&").utf8)
    }

    private static func encodeURIComponent(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-_.!~*'()")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    private static func randomString(length: Int, characters: String) -> String {
        let characters = Array(characters)
        var generator = SystemRandomNumberGenerator()
        return String((0..<length).compactMap { _ in
            characters.randomElement(using: &generator)
        })
    }

    private static func randomHex(byteCount: Int) -> String {
        randomString(length: byteCount * 2, characters: "0123456789abcdef")
    }

    private static var timestampMilliseconds: Int64 {
        Int64(Date().timeIntervalSince1970 * 1_000)
    }
}

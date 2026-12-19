import CommonCrypto
import CryptoKit
import Foundation
import OSLog
import Security

/// Errors surfaced by the NetEase layer. The cases are the ones the rest of
/// the app already handles; the MeloX transport maps its failures onto them.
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
        case .business(let code, let message):
            if let message, !message.isEmpty {
                return "\(message) (接口错误 \(code))"
            }
            return String(localized: "接口错误 (\(code))")
        case .needLogin: return String(localized: "需要登录")
        case .decoding(let detail): return "数据加载失败：\(detail)"
        case .emptyResponse(let status): return "服务器返回空响应 (HTTP \(status))，请稍后重试"
        }
    }
}

/// Shared 405 cooldown for the whole NetEase transport. Any endpoint
/// whose response carries HTTP 405 or business code 405 arms the gate
/// (see `MeloXNeteaseDirectClient.decode`); search waits it out before
/// sending. Each consecutive arm doubles the window (4s → 8s → 16s
/// cap) with up to 25% random jitter, and a successful response resets
/// the doubling counter. Waiters loop: a gate re-armed while they slept
/// is re-checked instead of releasing everyone into the new window,
/// and each waiter's sleep carries its own stagger so the herd does
/// not wake in lockstep (the request semaphore caps the burst anyway).
actor NeteaseRateLimitGate {
    static let shared = NeteaseRateLimitGate()

    private var limitedUntil: ContinuousClock.Instant?
    private var consecutiveArms = 0

    private init() {}

    func noteRateLimited() {
        consecutiveArms += 1
        let exponent = min(consecutiveArms - 1, 2)
        let baseMS = 4_000 * (1 << exponent)
        let jitterMS = Int(Double(baseMS) * Double.random(in: 0...0.25))
        let until = ContinuousClock.now + .milliseconds(baseMS + jitterMS)
        if let current = limitedUntil, current > until {
            // An earlier arm already covers a longer window; keep it.
            return
        }
        limitedUntil = until
    }

    /// A clean response ends the doubling streak. The current window
    /// still runs to its end: the success may be a request that was
    /// already in flight when the 405 landed.
    func noteSuccess() {
        consecutiveArms = 0
    }

    /// Waits out the armed window, re-checking after every sleep in
    /// case a fresh 405 extended it. Returns how long the caller
    /// actually waited (zero when the gate was open) for diagnostics.
    /// Throws `CancellationError` if the waiting task is cancelled.
    ///
    /// The wait is capped (build126): a 405 storm re-arms the gate
    /// from other endpoints faster than the window drains, and an
    /// uncapped waiter looped for as long as the storm lasted —
    /// the search page sat on its skeleton with no way out. Past
    /// the cap the waiter fails as rate-limited instead, so the
    /// caller's bounded backoff (and ultimately its error state
    /// with a retry) takes over.
    func waitIfNeeded(maxWait: Duration = .seconds(12)) async throws -> Duration {
        var waited = Duration.zero
        let deadline = ContinuousClock.now + maxWait
        while let until = limitedUntil {
            let remaining = ContinuousClock.now.duration(to: until)
            guard remaining > .zero else { break }
            let budgetLeft = ContinuousClock.now.duration(to: deadline)
            guard budgetLeft > .zero else {
                throw NeteaseAPIError.business(
                    code: 405, message: "操作频繁，请稍候再试")
            }
            let staggerMS = Int.random(in: 0...600)
            let sleepFor = min(remaining + .milliseconds(staggerMS), budgetLeft)
            let sleepStart = ContinuousClock.now
            try await Task.sleep(for: sleepFor)
            waited += sleepStart.duration(to: ContinuousClock.now)
        }
        return waited
    }
}

/// FIFO counting semaphore capping concurrent NetEase requests
/// (eapi + weapi + plain sends share one budget of 3). A waiter
/// cancelled while queued removes itself without consuming a slot; a
/// waiter granted a slot in the same instant it was cancelled hands
/// the slot straight back, so slots never leak.
private actor NeteaseRequestSemaphore {
    private var available: Int
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []
    /// Waiters cancelled before their continuation was appended
    /// (build126): the cancellation handler can run ahead of the
    /// append, and a waiter that then queued anyway would sit in
    /// the queue until some unrelated release reached it. The
    /// append checks this set and fails the waiter immediately.
    private var cancelledWaiterIDs: Set<UUID> = []

    init(limit: Int) {
        available = limit
    }

    func acquire() async throws {
        try Task.checkCancellation()
        if available > 0, waiters.isEmpty {
            available -= 1
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if cancelledWaiterIDs.remove(id) != nil {
                    continuation.resume(throwing: CancellationError())
                } else {
                    waiters.append((id: id, continuation: continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
        // Granted. If cancellation landed between the grant and here,
        // pass the slot on instead of doing doomed work with it.
        cancelledWaiterIDs.remove(id)
        if Task.isCancelled {
            release()
            throw CancellationError()
        }
    }

    func release() {
        if waiters.isEmpty {
            available += 1
        } else {
            // Slot transfers directly to the longest-waiting caller.
            waiters.removeFirst().continuation.resume()
        }
    }

    private func cancelWaiter(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else {
            // Not queued yet: remember the cancellation so the
            // append that follows fails instead of queueing.
            cancelledWaiterIDs.insert(id)
            return
        }
        waiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }
}

/// NetEase Cloud Music direct client, ported from MeloX's
/// `NeteaseDirectClient`: eapi/weapi encryption, the processed browser
/// cookie header, the iOS eapi header profiles, empty-body retries and the
/// generic JSON decoding are MeloX's, unchanged.
///
/// The one deliberate adaptation is where the cookies live. MeloX reads a
/// pasted cookie string from its settings; Echo owns a login session, so the
/// cookie jar (persisted `cookies.json`, `Set-Cookie` absorption for the
/// QR/SMS login flows) stays Echo's and feeds the MeloX header builders.
/// The client is not `@MainActor` like MeloX's (that isolation exists there
/// for its observable settings store); the jar is lock-protected instead.
final class MeloXNeteaseDirectClient: @unchecked Sendable {
    static let shared = MeloXNeteaseDirectClient()

    private static let log = Logger(subsystem: "im.missuo.kumone", category: "api")

    /// One in-flight budget for every NetEase request this client
    /// sends, so search bursts and background matching cannot stack
    /// unbounded concurrency onto the rate limiter.
    private static let requestSemaphore = NeteaseRequestSemaphore(limit: 3)

    private let session: URLSession
    private let syntheticDeviceID: String
    private let syntheticWNMCID: String
    private let syntheticNMTID: String
    private let syntheticNuid: String

    private let cookieLock = NSLock()
    private var cookies: [String: String] = [:]
    /// False until the persisted jar has been read. The read
    /// starts on a background queue in `init`; the first
    /// synchronous access finishes it inline if the background
    /// read has not landed yet, so `isLoggedIn` semantics are
    /// unchanged while the common case keeps the file read off
    /// the launch path entirely.
    private var cookiesLoaded = false
    private let cookieFileURL: URL
    /// Serial queue for jar writes so a `Set-Cookie` absorption
    /// never writes the file on the caller's thread.
    private let persistQueue = DispatchQueue(label: "moumusic.netease.cookies",
                                             qos: .utility)

    private init() {
        let config = URLSessionConfiguration.default
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.timeoutIntervalForRequest = 15
        session = URLSession(configuration: config)

        // Persist the synthetic device identity across launches. MeloX
        // regenerates it per launch; a device id that changes on every
        // cold start is itself a risk-control signal, so Echo keeps one
        // stable value (a deviceId already present in the cookie jar
        // still wins via `setDefault`).
        syntheticDeviceID = Self.persistedSyntheticValue(key: "netease.syntheticDeviceID") {
            Self.randomString(length: 52, characters: "0123456789ABCDEF")
        }
        syntheticWNMCID = Self.persistedSyntheticValue(key: "netease.syntheticWNMCID") {
            "\(Self.randomString(length: 6, characters: "abcdefghijklmnopqrstuvwxyz")).\(Self.timestampMilliseconds).01.0"
        }
        // NMTID / _ntes_nuid are device fingerprints the official
        // clients keep stable for the life of an install. Regenerating
        // them per request (the previous behaviour) makes every call
        // look like a brand-new device, so persist one value each and
        // reuse it on every channel (weapi, eapi login, NCBL).
        syntheticNMTID = Self.persistedSyntheticValue(key: "netease.syntheticNMTID") {
            Self.randomHex(byteCount: 16)
        }
        syntheticNuid = Self.persistedSyntheticValue(key: "netease.syntheticNuid") {
            Self.randomHex(byteCount: 32)
        }

        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Kumone", isDirectory: true)
        cookieFileURL = support.appendingPathComponent("cookies.json")
        // Directory creation + jar read off the caller's thread:
        // this client is first touched while the root view is
        // being built (login-state reads), and neither belongs
        // on the first frame.
        persistQueue.async { [weak self] in
            try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
            self?.loadCookiesIfNeeded()
        }
    }

    /// Reads the persisted jar exactly once, under the lock, so
    /// a synchronous access racing the background read waits
    /// for the real jar instead of observing an empty one (a
    /// false "signed out" during bootstrap would stick). The
    /// jar is a few KB; the wait only ever happens inside the
    /// first moments after the client is created, and the
    /// background read normally wins. Values already in memory
    /// (a login completing before the read) are newer and win
    /// the merge.
    private func loadCookiesIfNeeded() {
        cookieLock.lock()
        defer { cookieLock.unlock() }
        guard !cookiesLoaded else { return }
        cookiesLoaded = true
        var merged: [String: String] = [:]
        if let data = try? Data(contentsOf: cookieFileURL),
           let stored = try? JSONDecoder().decode([String: String].self, from: data) {
            merged = stored
        }
        for (key, value) in cookies { merged[key] = value }
        cookies = merged
    }

    // MARK: - Cookie jar (Echo login-session storage)

    var isLoggedIn: Bool { cookie(named: "MUSIC_U") != nil }

    func cookie(named name: String) -> String? {
        loadCookiesIfNeeded()
        cookieLock.lock(); defer { cookieLock.unlock() }
        return cookies[name]
    }

    func setCookies(_ new: [String: String]) {
        loadCookiesIfNeeded()
        cookieLock.lock()
        for (key, value) in new { cookies[key] = value }
        let snapshot = cookies
        cookieLock.unlock()
        persist(snapshot)
    }

    func clearAuthCookies() {
        // Load first: clearing an unloaded jar would let the
        // pending background read resurrect the auth cookies.
        loadCookiesIfNeeded()
        cookieLock.lock()
        cookies.removeValue(forKey: "MUSIC_U")
        cookies.removeValue(forKey: "__csrf")
        let snapshot = cookies
        cookieLock.unlock()
        persist(snapshot)
    }

    private func persist(_ snapshot: [String: String]) {
        let url = cookieFileURL
        persistQueue.async {
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    private var cookieValues: [String: String] {
        loadCookiesIfNeeded()
        cookieLock.lock(); defer { cookieLock.unlock() }
        return cookies
    }

    private func absorbSetCookies(from response: HTTPURLResponse, url: URL) {
        guard let fields = response.allHeaderFields as? [String: String] else { return }
        let parsed = HTTPCookie.cookies(withResponseHeaderFields: fields, for: url)
        guard !parsed.isEmpty else { return }
        var new: [String: String] = [:]
        for cookie in parsed where !cookie.value.isEmpty && cookie.value != "\"\"" {
            new[cookie.name] = cookie.value
        }
        if !new.isEmpty { setCookies(new) }
    }

    // MARK: - MeloX transport

    func eapi<Response: Decodable>(
        _ uri: String,
        data: [String: Any] = [:],
        requiresCheckToken: Bool = false,
        authenticated: Bool = false,
        domain: String = "https://interface.music.163.com",
        cookieOS: String? = nil,
        bypassCache: Bool = false
    ) async throws -> Response {
        let path = uri.replacingOccurrences(of: "/api/", with: "/eapi/")
        guard let url = URL(string: "\(domain)\(path)") else {
            throw NeteaseAPIError.decoding("request encoding")
        }
        // eapi endpoints occasionally answer HTTP 200 with an empty body
        // through CFNetwork, the same failure weapi retries three times.
        // Retry once with a freshly built header (new requestId); callers
        // that switch transport on `emptyResponse` still see it after the
        // retry is exhausted.
        for attempt in 0..<2 {
            var requestData = data
            let header = eapiHeader(
                requiresCheckToken: requiresCheckToken,
                authenticated: authenticated,
                cookieOS: cookieOS
            )
            requestData["header"] = header
            requestData["e_r"] = false
            let json = try jsonString(requestData)
            let message = "nobody\(uri)use\(json)md5forencrypt"
            let digest = Insecure.MD5.hash(data: Data(message.utf8)).map { String(format: "%02x", $0) }.joined()
            let payload = "\(uri)-36cd479b6b5-\(json)-36cd479b6b5-\(digest)"
            let params = try aesECB(Data(payload.utf8), key: "e82ckenh8dichen8")
                .map { String(format: "%02X", $0) }
                .joined()
            do {
                return try await send(
                    url: url,
                    form: ["params": params],
                    userAgent: authenticated
                        ? "NeteaseMusic 9.0.90/5038 (iPhone; iOS 16.2; zh_CN)"
                        : "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148",
                    cookieHeaderOverride: authenticated ? encodedCookieHeader(header) : nil,
                    bypassCache: bypassCache
                )
            } catch NeteaseAPIError.emptyResponse(let statusCode) {
                guard attempt == 0 else {
                    throw NeteaseAPIError.emptyResponse(statusCode)
                }
                try await Task.sleep(for: .milliseconds(180))
            }
        }
        throw NeteaseAPIError.decoding("invalid response")
    }

    /// Raw-data variant of `eapi` for endpoints whose response
    /// shape is not publicly documented (the caller parses the
    /// JSON defensively). Cookies are still absorbed and the
    /// rate-limit gate still observes the business code.
    func eapiData(
        _ uri: String,
        data: [String: Any] = [:],
        authenticated: Bool = false,
        bypassCache: Bool = false
    ) async throws -> Data {
        let path = uri.replacingOccurrences(of: "/api/", with: "/eapi/")
        guard let url = URL(string: "https://interface.music.163.com\(path)") else {
            throw NeteaseAPIError.decoding("request encoding")
        }
        var requestData = data
        let header = eapiHeader(
            requiresCheckToken: false, authenticated: authenticated, cookieOS: nil)
        requestData["header"] = header
        requestData["e_r"] = false
        let json = try jsonString(requestData)
        let message = "nobody\(uri)use\(json)md5forencrypt"
        let digest = Insecure.MD5.hash(data: Data(message.utf8)).map { String(format: "%02x", $0) }.joined()
        let payload = "\(uri)-36cd479b6b5-\(json)-36cd479b6b5-\(digest)"
        let params = try aesECB(Data(payload.utf8), key: "e82ckenh8dichen8")
            .map { String(format: "%02X", $0) }
            .joined()
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.timeoutInterval = 15
        if bypassCache {
            request.cachePolicy = .reloadIgnoringLocalCacheData
        }
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue(
            authenticated
                ? "NeteaseMusic 9.0.90/5038 (iPhone; iOS 16.2; zh_CN)"
                : "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148",
            forHTTPHeaderField: "User-Agent")
        request.setValue(
            authenticated ? encodedCookieHeader(header) : cookieHeader(os: "ios", appVersion: "9.0.90"),
            forHTTPHeaderField: "Cookie")
        request.httpBody = Self.formEncodedData(["params": params])
        try await Self.requestSemaphore.acquire()
        do {
            let (body, response) = try await session.data(for: request)
            if let http = response as? HTTPURLResponse {
                absorbSetCookies(from: http, url: url)
                guard (200..<300).contains(http.statusCode) else {
                    if http.statusCode == 405 {
                        await NeteaseRateLimitGate.shared.noteRateLimited()
                    }
                    throw NeteaseAPIError.http(http.statusCode)
                }
            }
            if let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
               let code = Self.businessCode(from: object["code"]) {
                if code == 405 {
                    await NeteaseRateLimitGate.shared.noteRateLimited()
                } else if (200..<300).contains(code) {
                    await NeteaseRateLimitGate.shared.noteSuccess()
                }
            }
            await Self.requestSemaphore.release()
            return body
        } catch {
            await Self.requestSemaphore.release()
            throw error
        }
    }

    // MARK: - Desktop (PC) profile

    /// The one desktop-client identity shared by QR login and NCBL
    /// playback reporting, so the login session and the reporting
    /// device record describe the same PC client. Values mirror the
    /// community-verified desktop profile (api-enhanced
    /// `util/ncbl.js` defaults / `osMap.pc`).
    enum DesktopProfile {
        static let version = "3.1.35"
        static let versionCode = "205293"
        static let appVersion = "3.1.35.205293"
        static let os = "pc"
        static let osVersion = "Microsoft-Windows-10-Professional-build-19045-64bit"
        static let channel = "netease"
        static let userAgent =
            "Mozilla/5.0 (Windows NT 10.0; WOW64) AppleWebKit/537.36 (KHTML, like Gecko) Safari/537.36 Chrome/91.0.4472.164 NeteaseMusicDesktop/3.1.35"
        /// Fallback `clientSign` when the jar carries none (the
        /// community desktop profile constant).
        static let fallbackClientSign =
            "18:C0:4D:B9:8F:FE@@@453832335F384641365F424635335F303030315F303031425F343434415F343643365F333638332@@@@@@6ff673ef74955b38bce2fa8562d95c976ed4758b1227c4e9ee345987cee17bc9"
    }

    /// Ordered desktop cookie pairs for NCBL meta/Cookie use, or nil
    /// when the jar has no MUSIC_U (signed out). Jar values win;
    /// missing device fields fall back to the persisted synthetic
    /// identity so the profile is identical across launches.
    func desktopCookiePairs() -> [(key: String, value: String)]? {
        let values = cookieValues
        guard let musicU = nonEmpty(values["MUSIC_U"]) else { return nil }
        let nuid = nonEmpty(values["_ntes_nuid"]) ?? syntheticNuid
        return [
            ("JSESSIONID-WYYY", values["JSESSIONID-WYYY"] ?? ""),
            ("MUSIC_U", musicU),
            ("NMTID", nonEmpty(values["NMTID"]) ?? syntheticNMTID),
            ("WEVNSM", nonEmpty(values["WEVNSM"]) ?? "1.0.0"),
            ("WNMCID", nonEmpty(values["WNMCID"]) ?? syntheticWNMCID),
            ("__csrf", csrfToken),
            ("__remember_me", "true"),
            ("_iuqxldmzr_", "33"),
            ("_ntes_nnid", nonEmpty(values["_ntes_nnid"]) ?? "\(nuid),\(Self.timestampMilliseconds)"),
            ("_ntes_nuid", nuid),
            ("appver", DesktopProfile.appVersion),
            ("channel", DesktopProfile.channel),
            ("clientSign", nonEmpty(values["clientSign"]) ?? DesktopProfile.fallbackClientSign),
            ("deviceId", nonEmpty(values["deviceId"]) ?? syntheticDeviceID),
            ("mode", values["mode"] ?? ""),
            ("ntes_kaola_ad", "1"),
            ("os", DesktopProfile.os),
            ("osver", DesktopProfile.osVersion),
        ]
    }

    /// Read-only session export for the plugin account bridge
    /// (stage 3): the desktop cookie pairs as a credential map
    /// (`MUSIC_U` / `__csrf` plus the device pairs), or nil when
    /// signed out. Empty values are dropped so the map carries
    /// only cookies the jar actually holds; write-back goes
    /// through the existing `setCookies`.
    func pluginSessionCookies() -> [String: String]? {
        guard let pairs = desktopCookiePairs() else { return nil }
        var cookies: [String: String] = [:]
        for pair in pairs where !pair.value.isEmpty {
            cookies[pair.key] = pair.value
        }
        return cookies["MUSIC_U"] == nil ? nil : cookies
    }

    /// eapi over the desktop-client profile, used by QR login
    /// (`type=3` desktop channel). The session cookies the server
    /// issues are absorbed into the jar by `send`, and the eapi
    /// header carries the same deviceId the NCBL reporter uses, so
    /// the login session and the playback device record agree.
    func eapiDesktopLogin<Response: Decodable>(
        _ uri: String,
        data: [String: Any] = [:]
    ) async throws -> Response {
        let path = uri.replacingOccurrences(of: "/api/", with: "/eapi/")
        guard let url = URL(string: "https://interface.music.163.com\(path)") else {
            throw NeteaseAPIError.decoding("request encoding")
        }
        for attempt in 0..<2 {
            var requestData = data
            requestData["header"] = desktopEapiHeader()
            requestData["e_r"] = false
            let json = try jsonString(requestData)
            let message = "nobody\(uri)use\(json)md5forencrypt"
            let digest = Insecure.MD5.hash(data: Data(message.utf8)).map { String(format: "%02x", $0) }.joined()
            let payload = "\(uri)-36cd479b6b5-\(json)-36cd479b6b5-\(digest)"
            let params = try aesECB(Data(payload.utf8), key: "e82ckenh8dichen8")
                .map { String(format: "%02X", $0) }
                .joined()
            do {
                return try await send(
                    url: url,
                    form: ["params": params],
                    userAgent: DesktopProfile.userAgent,
                    cookieHeaderOverride: desktopCookieHeader()
                )
            } catch NeteaseAPIError.emptyResponse(let statusCode) {
                guard attempt == 0 else {
                    throw NeteaseAPIError.emptyResponse(statusCode)
                }
                try await Task.sleep(for: .milliseconds(180))
            }
        }
        throw NeteaseAPIError.decoding("invalid response")
    }

    private func desktopEapiHeader() -> [String: String] {
        let values = cookieValues
        var header: [String: String] = [
            "osver": DesktopProfile.osVersion,
            "deviceId": nonEmpty(values["deviceId"]) ?? syntheticDeviceID,
            "os": DesktopProfile.os,
            "appver": DesktopProfile.appVersion,
            "versioncode": DesktopProfile.versionCode,
            "mobilename": "",
            "buildver": String(Int(Date().timeIntervalSince1970)),
            "resolution": "1920x1080",
            "__csrf": csrfToken,
            "channel": DesktopProfile.channel,
            "requestId": "\(Self.timestampMilliseconds)_\(Self.randomDigits(length: 4))",
        ]
        if let musicU = values["MUSIC_U"] {
            header["MUSIC_U"] = musicU
        }
        return header
    }

    private func desktopCookieHeader() -> String {
        let values = cookieValues
        let nuid = nonEmpty(values["_ntes_nuid"]) ?? syntheticNuid
        let pairs: [(String, String)] = [
            ("__remember_me", "true"),
            ("ntes_kaola_ad", "1"),
            ("_ntes_nuid", nuid),
            ("_ntes_nnid", nonEmpty(values["_ntes_nnid"]) ?? "\(nuid),\(Self.timestampMilliseconds)"),
            ("WNMCID", nonEmpty(values["WNMCID"]) ?? syntheticWNMCID),
            ("WEVNSM", nonEmpty(values["WEVNSM"]) ?? "1.0.0"),
            ("osver", DesktopProfile.osVersion),
            ("deviceId", nonEmpty(values["deviceId"]) ?? syntheticDeviceID),
            ("os", DesktopProfile.os),
            ("channel", DesktopProfile.channel),
            ("appver", DesktopProfile.appVersion),
            ("NMTID", nonEmpty(values["NMTID"]) ?? syntheticNMTID),
        ]
        var merged: [String: String] = [:]
        for (key, value) in pairs { merged[key] = value }
        if let musicU = values["MUSIC_U"] { merged["MUSIC_U"] = musicU }
        if !csrfToken.isEmpty { merged["__csrf"] = csrfToken }
        return merged.keys.sorted().map { key in
            "\(Self.encodeURIComponent(key))=\(Self.encodeURIComponent(merged[key] ?? ""))"
        }.joined(separator: "; ")
    }

    func weapi<Response: Decodable>(
        _ uri: String,
        data: [String: Any] = [:],
        retryEmptyResponse: Bool = true,
        bypassCache: Bool = false
    ) async throws -> Response {
        let path = uri.replacingOccurrences(of: "/api/", with: "/weapi/")
        guard let url = URL(string: "https://music.163.com\(path)") else {
            throw NeteaseAPIError.decoding("request encoding")
        }

        let attempts = retryEmptyResponse ? 3 : 1
        for attempt in 0..<attempts {
            var requestData = data
            requestData["csrf_token"] = csrfToken
            let json = try jsonString(requestData)
            let secretKey = makeWeapiSecretKey()
            let firstPass = try aesCBC(Data(json.utf8), key: "0CoJUm6Qyw8W8jud")
                .base64EncodedString()
            let params = try aesCBC(Data(firstPass.utf8), key: secretKey)
                .base64EncodedString()
            let encSecKey = try rsaEncryptWeapiSecret(secretKey)

            do {
                return try await send(
                    url: url,
                    form: ["params": params, "encSecKey": encSecKey],
                    userAgent: "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36 Edg/124.0.0.0",
                    referer: "https://music.163.com",
                    cookieHeaderOverride: processedWeapiCookieHeader(for: uri),
                    bypassCache: bypassCache
                )
            } catch NeteaseAPIError.emptyResponse(let statusCode) {
                guard attempt + 1 < attempts else {
                    throw NeteaseAPIError.emptyResponse(statusCode)
                }
                try await Task.sleep(for: .milliseconds(180 * (attempt + 1)))
            }
        }

        throw NeteaseAPIError.decoding("invalid response")
    }

    func get<Response: Decodable>(
        _ url: URL,
        userAgent: String =
            "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148",
        referer: String? = nil,
        bypassCache: Bool = false
    ) async throws -> Response {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.timeoutInterval = 20
        if bypassCache {
            request.cachePolicy = .reloadIgnoringLocalCacheData
        }
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(referer, forHTTPHeaderField: "Referer")

        try await Self.requestSemaphore.acquire()
        do {
            let (data, response) = try await session.data(for: request)
            if let http = response as? HTTPURLResponse, let requestURL = request.url {
                absorbSetCookies(from: http, url: requestURL)
            }
            let decoded: Response = try await decode(data: data, response: response)
            await Self.requestSemaphore.release()
            return decoded
        } catch {
            await Self.requestSemaphore.release()
            throw error
        }
    }

    /// Lock-screen dynamic cover (`/api/songplay/dynamic-cover`): a plain
    /// form POST on the web host with the full login cookie header. The
    /// weapi transport would rewrite the path to `/weapi/...`, which this
    /// endpoint does not answer, so it goes through `send` directly with
    /// the processed web cookie profile. The returned `videoPlayUrl` is
    /// signed and short-lived; callers must download it immediately and
    /// never cache the URL itself.
    func dynamicArtwork(songID: Int) async throws -> NeteaseSongDynamicCoverResponse {
        guard let url = URL(string: "https://music.163.com/api/songplay/dynamic-cover") else {
            throw NeteaseAPIError.decoding("request encoding")
        }
        return try await send(
            url: url,
            form: ["songId": String(songID)],
            referer: "https://music.163.com",
            cookieHeaderOverride: processedWeapiCookieHeader(for: "/api/songplay/dynamic-cover")
        )
    }

    private func send<Response: Decodable>(
        url: URL,
        form: [String: String],
        userAgent: String = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148",
        referer: String? = nil,
        cookieOS: String = "ios",
        appVersion: String = "9.0.90",
        cookieHeaderOverride: String? = nil,
        bypassCache: Bool = false
    ) async throws -> Response {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.timeoutInterval = 15
        // 下拉刷新必须真发请求：默认会话带 URLCache，刷新路径
        // 显式绕开本地缓存，避免旧响应被直接复用。
        if bypassCache {
            request.cachePolicy = .reloadIgnoringLocalCacheData
        }
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(referer, forHTTPHeaderField: "Referer")
        request.setValue(
            cookieHeaderOverride ?? cookieHeader(os: cookieOS, appVersion: appVersion),
            forHTTPHeaderField: "Cookie"
        )
        request.httpBody = Self.formEncodedData(form)

        try await Self.requestSemaphore.acquire()
        do {
            let (data, response) = try await session.data(for: request)
            if let http = response as? HTTPURLResponse {
                absorbSetCookies(from: http, url: url)
            }
            let decoded: Response = try await decode(data: data, response: response)
            await Self.requestSemaphore.release()
            return decoded
        } catch {
            await Self.requestSemaphore.release()
            throw error
        }
    }

    // URL query encoding leaves '+' literal, but form decoders read it as a space.
    // WEAPI params contain Base64, so literal plus signs must be percent-encoded.
    static func formEncodedData(_ form: [String: String]) -> Data {
        Data(form.keys.sorted().map { key in
            "\(encodeURIComponent(key))=\(encodeURIComponent(form[key] ?? ""))"
        }.joined(separator: "&").utf8)
    }

    private func decode<Response: Decodable>(
        data: Data,
        response: URLResponse
    ) async throws -> Response {
        guard let httpResponse = response as? HTTPURLResponse else {
            throw NeteaseAPIError.http(-1)
        }
        guard (200..<300).contains(httpResponse.statusCode) else {
            Self.log.error("HTTP \(httpResponse.statusCode) for \(httpResponse.url?.path ?? "?")")
            if httpResponse.statusCode == 405 {
                await NeteaseRateLimitGate.shared.noteRateLimited()
            }
            throw NeteaseAPIError.http(httpResponse.statusCode)
        }
        // A whitespace-only body is the same empty-body failure as a
        // zero-byte one; both must reach callers as `emptyResponse` so the
        // weapi retry / transport-switch logic engages.
        let bodyText = String(data: data, encoding: .utf8) ?? ""
        let trimmedBody = bodyText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBody.isEmpty else {
            throw NeteaseAPIError.emptyResponse(httpResponse.statusCode)
        }
        // Peek at the business code before typed decoding: most MeloX
        // models decode a 405 payload successfully and let the caller
        // throw, so the rate-limit gate must arm here at the transport
        // layer for every endpoint, not just search. A clean code (or
        // none) resets the gate's doubling streak. Error envelopes are
        // tiny, so large payloads skip the extra parse and count as
        // successes once they decode.
        var payload: [String: Any]?
        var peekedCode: Int?
        if data.count <= 65_536 {
            payload = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])
            peekedCode = Self.businessCode(from: payload?["code"])
            if peekedCode == 405 {
                await NeteaseRateLimitGate.shared.noteRateLimited()
            } else if peekedCode == nil || (200..<300).contains(peekedCode ?? 0) {
                await NeteaseRateLimitGate.shared.noteSuccess()
            }
        }
        do {
            let decoded = try JSONDecoder().decode(Response.self, from: data)
            if data.count > 65_536 {
                await NeteaseRateLimitGate.shared.noteSuccess()
            }
            return decoded
        } catch {
            Self.log.error("Decoding \(String(describing: Response.self)) failed: \(error)")
            // `{}` / `null` bodies carry no payload at all: treat them as
            // empty responses so retries and transport switches engage
            // instead of surfacing a hard decoding failure.
            if trimmedBody == "{}" || trimmedBody == "null" {
                throw NeteaseAPIError.emptyResponse(httpResponse.statusCode)
            }
            if payload == nil {
                payload = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])
                peekedCode = Self.businessCode(from: payload?["code"])
                if peekedCode == 405 {
                    await NeteaseRateLimitGate.shared.noteRateLimited()
                }
            }
            let code = peekedCode
            let message = payload?["message"] as? String
                ?? payload?["msg"] as? String
            if let code, !(200..<300).contains(code) {
                if code == 301 { throw NeteaseAPIError.needLogin }
                throw NeteaseAPIError.business(code: code, message: message)
            }
            // The server answered success (or sent no business code) but
            // the payload did not match the model. That is a decoding
            // failure, not a business error — reporting it as
            // "接口错误 (200)" hid the real cause. Surface the server
            // code/message, a body excerpt and the decoding error so the
            // mismatch can be located from the error text alone.
            let excerpt = trimmedBody
                .replacingOccurrences(of: "\n", with: " ")
                .prefix(180)
            let decodeDetail = String(String(describing: error).prefix(160))
            var detail = "code=\(code.map(String.init) ?? "-")"
            if let message, !message.isEmpty { detail += " msg=\(message)" }
            detail += " body=\(excerpt) err=\(decodeDetail)"
            Self.log.error("Decoding \(String(describing: Response.self)) detail: \(detail)")
            throw NeteaseAPIError.decoding(detail)
        }
    }

    /// NetEase business codes arrive as JSON numbers on most routes but as
    /// strings on a few; accept both (and `NSNumber` bridging).
    private static func businessCode(from raw: Any?) -> Int? {
        switch raw {
        case let number as NSNumber:
            return number.intValue
        case let string as String:
            return Int(string)
        default:
            return nil
        }
    }

    private var csrfToken: String {
        cookieValues["__csrf"] ?? ""
    }

    private func cookieHeader(os: String, appVersion: String) -> String {
        var values = cookieValues
        values["os"] = values["os"] ?? os
        values["appver"] = values["appver"] ?? appVersion
        values["__remember_me"] = "true"
        return values.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
    }

    /// Mirrors `processCookieObject` and `cookieObjToString` from
    /// `@neteaseapireborn/api/util/request.js`. The web endpoints return an
    /// HTTP 200 with an empty body when some of these browser/device cookies
    /// are missing, so forwarding only MUSIC_U is not sufficient.
    private func processedWeapiCookieHeader(for uri: String) -> String {
        var values = cookieValues
        let profile = Self.weapiCookieProfile(for: values["os"])

        values["__remember_me"] = "true"
        values["ntes_kaola_ad"] = "1"
        setDefault("_ntes_nuid", value: syntheticNuid, in: &values)
        setDefault("_ntes_nnid", value: "\(syntheticNuid),\(Self.timestampMilliseconds)", in: &values)
        setDefault("WNMCID", value: syntheticWNMCID, in: &values)
        setDefault("WEVNSM", value: "1.0.0", in: &values)
        setDefault("osver", value: profile.osVersion, in: &values)
        setDefault("deviceId", value: syntheticDeviceID, in: &values)
        setDefault("os", value: profile.os, in: &values)
        setDefault("channel", value: profile.channel, in: &values)
        setDefault("appver", value: profile.appVersion, in: &values)
        // NMTID stays fixed for the life of the install (jar value
        // wins); a fresh fingerprint per request is a negative
        // device-consistency signal.
        setDefault("NMTID", value: syntheticNMTID, in: &values)

        return values.keys.sorted().map { key in
            "\(Self.encodeURIComponent(key))=\(Self.encodeURIComponent(values[key] ?? ""))"
        }.joined(separator: "; ")
    }

    private func setDefault(
        _ key: String,
        value: String,
        in values: inout [String: String]
    ) {
        if nonEmpty(values[key]) == nil {
            values[key] = value
        }
    }

    private func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }

    private static func weapiCookieProfile(for os: String?) -> WeapiCookieProfile {
        switch os {
        case "linux":
            WeapiCookieProfile(
                os: "linux",
                appVersion: "1.2.1.0428",
                osVersion: "Deepin 20.9",
                channel: "netease"
            )
        case "android":
            WeapiCookieProfile(
                os: "android",
                appVersion: "8.20.20.231215173437",
                osVersion: "14",
                channel: "xiaomi"
            )
        case "iphone":
            WeapiCookieProfile(
                os: "iPhone OS",
                appVersion: "9.0.90",
                osVersion: "16.2",
                channel: "distribution"
            )
        default:
            WeapiCookieProfile(
                os: "pc",
                appVersion: "3.1.17.204416",
                osVersion: "Microsoft-Windows-10-Professional-build-19045-64bit",
                channel: "netease"
            )
        }
    }

    private static func persistedSyntheticValue(
        key: String,
        generate: () -> String
    ) -> String {
        if let stored = UserDefaults.standard.string(forKey: key), !stored.isEmpty {
            return stored
        }
        let value = generate()
        UserDefaults.standard.set(value, forKey: key)
        return value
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

    private static func randomDigits(length: Int) -> String {
        randomString(length: length, characters: "0123456789")
    }

    private static func encodeURIComponent(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-_.!~*'()")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    private static var timestampMilliseconds: Int64 {
        Int64(Date().timeIntervalSince1970 * 1_000)
    }

    private func eapiHeader(
        requiresCheckToken: Bool,
        authenticated: Bool,
        cookieOS: String?
    ) -> [String: String] {
        var header: [String: String]
        if authenticated {
            let values = cookieValues
            let profile = Self.weapiCookieProfile(for: cookieOS ?? values["os"])
            header = [
                "osver": nonEmpty(values["osver"]) ?? profile.osVersion,
                "deviceId": nonEmpty(values["deviceId"]) ?? syntheticDeviceID,
                "os": cookieOS ?? nonEmpty(values["os"]) ?? profile.os,
                "appver": nonEmpty(values["appver"]) ?? profile.appVersion,
                "versioncode": nonEmpty(values["versioncode"]) ?? "140",
                "mobilename": nonEmpty(values["mobilename"]) ?? "",
                "buildver": nonEmpty(values["buildver"])
                    ?? String(Int(Date().timeIntervalSince1970)),
                "resolution": nonEmpty(values["resolution"]) ?? "1920x1080",
                "__csrf": csrfToken,
                "channel": nonEmpty(values["channel"]) ?? profile.channel,
                "requestId": "\(Self.timestampMilliseconds)_\(Self.randomDigits(length: 4))",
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

        if let musicU = cookieValues["MUSIC_U"] {
            header["MUSIC_U"] = musicU
        }
        if requiresCheckToken {
            header["X-antiCheatToken"] = Self.checkToken
        }
        return header
    }

    private func encodedCookieHeader(_ values: [String: String]) -> String {
        values.keys.sorted().map { key in
            "\(Self.encodeURIComponent(key))=\(Self.encodeURIComponent(values[key] ?? ""))"
        }.joined(separator: "; ")
    }

    private func jsonString(_ object: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        guard let string = String(data: data, encoding: .utf8) else {
            throw NeteaseAPIError.decoding("request encoding")
        }
        return string
    }

    private func aesECB(_ data: Data, key: String) throws -> Data {
        var output = Data(count: data.count + kCCBlockSizeAES128)
        let outputCapacity = output.count
        var outputLength = 0
        let status = output.withUnsafeMutableBytes { outputBytes in
            data.withUnsafeBytes { dataBytes in
                key.withCString { keyBytes in
                    return CCCrypt(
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
                        &outputLength
                    )
                }
            }
        }
        guard status == kCCSuccess else {
            throw NeteaseAPIError.decoding("request encoding")
        }
        output.removeSubrange(outputLength..<output.count)
        return output
    }

    private func aesCBC(_ data: Data, key: String) throws -> Data {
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
                            &outputLength
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess else {
            throw NeteaseAPIError.decoding("request encoding")
        }
        output.removeSubrange(outputLength..<output.count)
        return output
    }

    private func makeWeapiSecretKey() -> String {
        let characters = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        var generator = SystemRandomNumberGenerator()
        return String((0..<16).compactMap { _ in
            characters.randomElement(using: &generator)
        })
    }

    private func rsaEncryptWeapiSecret(_ secret: String) throws -> String {
        guard let subjectPublicKeyInfo = Data(base64Encoded: Self.weapiPublicKey),
              subjectPublicKeyInfo.count > 22 else {
            throw NeteaseAPIError.decoding("request encoding")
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
            &keyError
        ) else {
            if let error = keyError?.takeRetainedValue() {
                throw error
            }
            throw NeteaseAPIError.decoding("request encoding")
        }

        let message = Data(String(secret.reversed()).utf8)
        let blockSize = SecKeyGetBlockSize(publicKey)
        guard message.count <= blockSize else { throw NeteaseAPIError.decoding("request encoding") }
        var paddedMessage = Data(repeating: 0, count: blockSize)
        paddedMessage.replaceSubrange(
            (blockSize - message.count)..<blockSize,
            with: message
        )

        var encryptionError: Unmanaged<CFError>?
        guard let encrypted = SecKeyCreateEncryptedData(
            publicKey,
            .rsaEncryptionRaw,
            paddedMessage as CFData,
            &encryptionError
        ) as Data? else {
            if let error = encryptionError?.takeRetainedValue() {
                throw error
            }
            throw NeteaseAPIError.decoding("request encoding")
        }
        return encrypted.map { String(format: "%02x", $0) }.joined()
    }

    private static let weapiPublicKey = "MIGfMA0GCSqGSIb3DQEBAQUAA4GNADCBiQKBgQDgtQn2JZ34ZC28NWYpAUd98iZ37BUrX/aKzmFbt7clFSs6sXqHauqKWqdtLkF2KexO40H1YTX8z2lSgBBOAxLsvaklV8k4cBFK9snQXE9/DDaFt6Rr7iVZMldczhC0JNgTz+SHXT6CBHuX3e9SdB1Ua44oncaTWz7OBGLbCiK45wIDAQAB"

    static let checkToken = "9ca17ae2e6ffcda170e2e6ee8af14fbabdb988f225b3868eb2c15a879b9a83d274a790ac8ff54a97b889d5d42af0feaec3b92af58cff99c470a7eafd88f75e839a9ea7c14e909da883e83fb692a3abdb6b92adee9e"
}

private struct WeapiCookieProfile {
    let os: String
    let appVersion: String
    let osVersion: String
    let channel: String
}


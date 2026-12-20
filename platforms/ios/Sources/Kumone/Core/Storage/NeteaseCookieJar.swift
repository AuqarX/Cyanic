import Foundation

/// NetEase credential jar (stage 4): extracted from the
/// former NetEase direct client, whose HTTP transport is
/// deleted with the built-in NetEase stack. The jar is the single
/// credential store for the NetEase plugin session: the
/// account bridge derives plugin sessions from it and writes
/// renewed credentials back through `setCookies`.
///
/// Storage is unchanged from the built-in era: the same
/// `cookies.json` file (Application Support/Kumone, a flat
/// `[String: String]` JSON object) and the same persisted
/// synthetic device identity keys, so a signed-in user keeps
/// the session and device fingerprint across the extraction.
final class NeteaseCookieJar: @unchecked Sendable {
    static let shared = NeteaseCookieJar()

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
    /// Serial queue for jar writes so a credential write-back
    /// never writes the file on the caller's thread.
    private let persistQueue = DispatchQueue(label: "moumusic.netease.cookies",
                                             qos: .utility)

    private init() {
        // Persist the synthetic device identity across launches. MeloX
        // regenerates it per launch; a device id that changes on every
        // cold start is itself a risk-control signal, so Echo keeps one
        // stable value (a deviceId already present in the cookie jar
        // still wins in `desktopCookiePairs`).
        syntheticDeviceID = Self.persistedSyntheticValue(key: "netease.syntheticDeviceID") {
            Self.randomString(length: 52, characters: "0123456789ABCDEF")
        }
        syntheticWNMCID = Self.persistedSyntheticValue(key: "netease.syntheticWNMCID") {
            "\(Self.randomString(length: 6, characters: "abcdefghijklmnopqrstuvwxyz")).\(Self.timestampMilliseconds).01.0"
        }
        // NMTID / _ntes_nuid are device fingerprints the official
        // clients keep stable for the life of an install. Regenerating
        // them per request makes every call look like a brand-new
        // device, so persist one value each and reuse it everywhere.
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
        // this jar is first touched while the root view is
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
    /// first moments after the jar is created, and the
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

    // MARK: - Cookie jar (login-session storage)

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

    var cookieValues: [String: String] {
        loadCookiesIfNeeded()
        cookieLock.lock(); defer { cookieLock.unlock() }
        return cookies
    }

    var csrfToken: String {
        cookieValues["__csrf"] ?? ""
    }

    // MARK: - Desktop session export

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

    /// Processed web cookie header for the NetEase web host
    /// (`music.163.com/api/...`), restored with the dynamic
    /// cover leg (fix170): mirrors `processCookieObject` /
    /// `cookieObjToString` from the community web client —
    /// the web endpoints answer HTTP 200 with an empty body
    /// when the browser/device cookies are missing, so
    /// forwarding only MUSIC_U is not sufficient. Jar values
    /// win; missing device fields fall back to the persisted
    /// synthetic identity. Cover-only use: this header feeds
    /// the dynamic-cover lookup, never catalogue supply.
    func webCookieHeader() -> String {
        var values = cookieValues
        let profile = Self.webCookieProfile(for: values["os"])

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
        // NMTID stays fixed for the life of the install (jar
        // value wins); a fresh fingerprint per request is a
        // negative device-consistency signal.
        setDefault("NMTID", value: syntheticNMTID, in: &values)

        return values.keys.sorted().map { key in
            "\(Self.encodeURIComponent(key))=\(Self.encodeURIComponent(values[key] ?? ""))"
        }.joined(separator: "; ")
    }

    private struct WebCookieProfile {
        let os: String
        let appVersion: String
        let osVersion: String
        let channel: String
    }

    private static func webCookieProfile(for os: String?) -> WebCookieProfile {
        switch os {
        case "linux":
            WebCookieProfile(
                os: "linux",
                appVersion: "1.2.1.0428",
                osVersion: "Deepin 20.9",
                channel: "netease"
            )
        case "android":
            WebCookieProfile(
                os: "android",
                appVersion: "8.20.20.231215173437",
                osVersion: "14",
                channel: "xiaomi"
            )
        case "iphone":
            WebCookieProfile(
                os: "iPhone OS",
                appVersion: "9.0.90",
                osVersion: "16.2",
                channel: "distribution"
            )
        default:
            WebCookieProfile(
                os: "pc",
                appVersion: "3.1.17.204416",
                osVersion: "Microsoft-Windows-10-Professional-build-19045-64bit",
                channel: "netease"
            )
        }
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

    private static func encodeURIComponent(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-_.!~*'()")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    /// Read-only session export for the plugin account bridge:
    /// the desktop cookie pairs as a credential map (`MUSIC_U` /
    /// `__csrf` plus the device pairs), or nil when signed out.
    /// Empty values are dropped so the map carries only cookies
    /// the jar actually holds; write-back goes through
    /// `setCookies`.
    func pluginSessionCookies() -> [String: String]? {
        guard let pairs = desktopCookiePairs() else { return nil }
        var cookies: [String: String] = [:]
        for pair in pairs where !pair.value.isEmpty {
            cookies[pair.key] = pair.value
        }
        return cookies["MUSIC_U"] == nil ? nil : cookies
    }

    // MARK: - Synthetic device identity helpers

    private func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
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


    private static var timestampMilliseconds: Int64 {
        Int64(Date().timeIntervalSince1970 * 1_000)
    }
}

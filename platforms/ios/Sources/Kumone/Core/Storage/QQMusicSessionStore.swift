import Foundation
import Observation
import Combine

#if os(iOS) || os(macOS)
@MainActor
@Observable
final class QQMusicSessionStore {
    static let shared = QQMusicSessionStore()

    enum SessionError: LocalizedError {
        case emptyCookie
        case invalidCookie
        case validationFailed

        var errorDescription: String? {
            switch self {
            case .emptyCookie: return "请粘贴 QQ 音乐 Cookie"
            case .invalidCookie: return "Cookie 格式不正确，请粘贴 QQ 音乐网页中的完整 Cookie"
            case .validationFailed: return "QQ 音乐登录已失效或 Cookie 已过期"
            }
        }
    }

    private(set) var isLoggedIn = false
    private(set) var profileName: String?
    private(set) var avatarURL: String?
    /// nil until the membership lookup finishes (or when QQ does not answer).
    private(set) var isVIP: Bool?
    private(set) var level = 0
    private(set) var fans: Int?
    private(set) var follows: Int?
    private(set) var listenSongs: Int?
    /// Real membership tier label （豪华绿钻 / 绿钻）; nil when not a
    /// member or the tier lookup has not answered yet.
    private(set) var vipLabel: String?
    private(set) var profileError: String?
    private(set) var sessionRevision = 0

    var cookie: String? { storedCookie }

    @ObservationIgnored private let keychainService = "com.moumusic.qqmusic.session"
    @ObservationIgnored private var storedCookie: String?
    /// Single-flight musickey renewal plus its failure cooldown, so a
    /// rejected refresh is not retried on every collections load.
    @ObservationIgnored private var refreshTask: (id: UUID, task: Task<String?, Never>)?
    @ObservationIgnored private var refreshRetryAt: Date?
    /// Last successful renewal this launch. Renewal cannot mint an
    /// skey/p_skey (LoginServer only rotates the musickey), so a
    /// missing-skey session must not re-renew on every read.
    @ObservationIgnored private var lastRenewalAt: Date?

    /// Completes once the persisted cookie has been read back.
    /// Async entry points (`freshCookie`, `refreshProfile`) await
    /// it so playback never misses a session that is still being
    /// restored; synchronous readers simply see the signed-out
    /// state for the first moments after launch.
    @ObservationIgnored private var restoreTask: Task<Void, Never>?
    @ObservationIgnored private var profileRefreshTask: Task<Void, Never>?

    private init() {
        // A Keychain value is only a persisted candidate.  Do not expose it
        // as a valid account until QQ Music accepts the credential.
        isLoggedIn = false
        // The Keychain read used to run synchronously here, while
        // the root view was being built. Restore it in a task
        // instead: the interface comes up signed-out and the
        // session state lands right after, then profile
        // validation runs as before.
        let revisionAtStart = sessionRevision
        restoreTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let restored = ProviderSessionSupport.readCookie(service: self.keychainService)
            // A sign-in/out that raced the restore wins: both bump
            // `sessionRevision` and set `storedCookie` themselves.
            guard self.sessionRevision == revisionAtStart, self.storedCookie == nil else {
                self.restoreTask = nil
                return
            }
            self.storedCookie = restored
            self.restoreTask = nil
            if restored != nil {
                // Separate task: `refreshProfile` awaits the
                // restore, so awaiting it here would deadlock.
                Task { @MainActor [weak self] in
                    await self?.refreshProfile()
                }
            }
        }
    }

    private func awaitRestore() async {
        if let restoreTask { await restoreTask.value }
    }

    func signIn(cookie rawCookie: String) async throws {
        try await signIn(cookie: rawCookie, requireProfile: true)
    }

    /// A successful QQ QR callback already contains the Music credential.
    /// Persist it before asking the profile endpoint for optional metadata;
    /// the profile endpoint frequently lags behind the OAuth exchange.
    func signInFromQR(cookie rawCookie: String) async throws {
        try await signIn(cookie: rawCookie, requireProfile: false)
        Task { @MainActor [weak self] in
            await self?.refreshProfile()
        }
    }

    /// Web/phone login has already been completed by QQ Music.  The profile
    /// endpoint is only metadata and can lag behind a successful session
    /// exchange, so do not make it a prerequisite for saving the credential.
    func signInFromWeb(cookie rawCookie: String) async throws {
        try await signIn(cookie: rawCookie, requireProfile: false)
        Task { @MainActor [weak self] in
            await self?.refreshProfile()
        }
    }

    private func signIn(cookie rawCookie: String, requireProfile: Bool) async throws {
        let cookie = ProviderSessionSupport.normalizedCookie(rawCookie)
        guard !cookie.isEmpty else { throw SessionError.emptyCookie }
        guard ProviderSessionSupport.looksLikeCookie(cookie) else { throw SessionError.invalidCookie }
        var profile: QQMusicAPI.Profile?
        if requireProfile {
            profile = try? await QQMusicAPI.shared.profile(cookie: cookie)
        }
        if requireProfile, profile == nil {
            throw SessionError.validationFailed
        }
        do {
            try ProviderSessionSupport.writeCookie(cookie, service: keychainService)
        } catch {
            throw SessionError.validationFailed
        }
        storedCookie = cookie
        if let refreshedCookie = profile?.refreshedCookie {
            try? ProviderSessionSupport.writeCookie(refreshedCookie, service: keychainService)
            storedCookie = refreshedCookie
        }
        profileName = profile?.name ?? "QQ 音乐用户"
        avatarURL = profile?.avatarURL
        applyCounts(profile)
        isLoggedIn = true
        sessionRevision &+= 1
        DiagnosticLogStore.shared.append(level: .info, category: "QQ 音乐登录", message: "登录凭证完整性", detail: QQMusicAPI.credentialCompleteness(cookie: storedCookie ?? cookie).logDetail, runCategory: .network)
        // A fresh web/QR session may carry only a musickey; renew it
        // once in the background so collection reads start from a
        // complete, long-lived credential.
        Task { @MainActor [weak self] in
            _ = await self?.freshCookie()
        }
        refreshVIP()
    }

    private func refreshVIP() {
        guard let cookie = storedCookie else { return }
        Task { @MainActor [weak self] in
            let info = await QQMusicAPI.shared.vipInfo(cookie: cookie)
            self?.isVIP = info?.isVIP
            self?.vipLabel = info?.label
        }
    }

    /// Cookie for account reads, renewed first when the saved session
    /// is incomplete (no skey/p_skey) or its musickey is expired /
    /// near expiry and refresh material exists. Renewal goes through
    /// the official LoginServer route; on failure the saved cookie
    /// is returned unchanged and the caller surfaces QQ's rejection.
    func freshCookie() async -> String? {
        await awaitRestore()
        guard let storedCookie else { return nil }
        guard needsRenewal(storedCookie) else { return storedCookie }
        if let refreshTask { return await refreshTask.task.value ?? storedCookie }
        if let refreshRetryAt, refreshRetryAt > Date() { return storedCookie }
        let snapshot = storedCookie
        let task = Task { @MainActor [weak self] () -> String? in
            guard let self else { return nil }
            guard let renewed = await QQMusicAPI.shared.refreshSession(cookie: snapshot) else {
                if self.storedCookie == snapshot {
                    self.refreshRetryAt = Date().addingTimeInterval(300)
                }
                return nil
            }
            guard self.storedCookie == snapshot else { return self.storedCookie }
            try? ProviderSessionSupport.writeCookie(renewed, service: self.keychainService)
            self.storedCookie = renewed
            self.refreshRetryAt = nil
            self.lastRenewalAt = Date()
            self.sessionRevision &+= 1
            DiagnosticLogStore.shared.append(level: .info, category: "QQ 音乐登录", message: "凭证已自动续期", detail: QQMusicAPI.credentialCompleteness(cookie: renewed).logDetail, runCategory: .network)
            return renewed
        }
        let refreshID = UUID()
        refreshTask = (refreshID, task)
        defer {
            if refreshTask?.id == refreshID { refreshTask = nil }
        }
        return await task.value ?? storedCookie
    }

    /// Renew when the musickey is expired / within six hours of
    /// expiry, or when the ptlogin keys are missing (web/QR sessions
    /// that only carry a musickey) and the musickey is not fresh:
    /// renewal rotates the musickey and backfills euin/refresh
    /// fields, but it cannot mint an skey, so a just-renewed session
    /// must not renew again on the next read. Without refresh
    /// material there is nothing to renew with, so the saved cookie
    /// is used as-is.
    private func needsRenewal(_ cookie: String) -> Bool {
        let completeness = QQMusicAPI.credentialCompleteness(cookie: cookie)
        guard completeness.hasRefreshMaterial, completeness.hasMusicKey else { return false }
        let fields = cookie.split(separator: ";").reduce(into: [String: String]()) { result, item in
            let pair = item.split(separator: "=", maxSplits: 1).map(String.init)
            guard pair.count == 2 else { return }
            result[pair[0].trimmingCharacters(in: .whitespaces)] = pair[1].trimmingCharacters(in: .whitespaces)
        }
        let now = Date().timeIntervalSince1970
        // musickeyCreateTime is epoch seconds; tolerate a
        // millisecond value from a future server change.
        var created = (fields["musickeyCreateTime"] ?? fields["psrf_musickey_createtime"]).flatMap(Double.init)
        if let value = created, value > 1_000_000_000_000 { created = value / 1000 }
        let lifetime = fields["keyExpiresIn"].flatMap(Double.init)
        if let created, created > 0 {
            let expiry = created + (lifetime ?? 7 * 24 * 3600)
            if now + 6 * 3600 >= expiry { return true }
            if !completeness.hasSKey && !completeness.hasPSKey {
                let renewedRecently = lastRenewalAt.map { now - $0.timeIntervalSince1970 < 12 * 3600 } ?? false
                return now - created > 12 * 3600 && !renewedRecently
            }
            return false
        }
        // Unknown musickey age: renew a missing-skey session once
        // per launch to normalize it; a complete session with an
        // unknown age is left alone.
        if !completeness.hasSKey && !completeness.hasPSKey {
            return lastRenewalAt == nil
        }
        return false
    }

    /// Single-flight: the launch restore, the session-refresh
    /// coordinator and the profile page can all ask at once;
    /// they share one profile request instead of racing three.
    func refreshProfile() async {
        if let profileRefreshTask {
            await profileRefreshTask.value
            return
        }
        let task = Task { await performRefreshProfile() }
        profileRefreshTask = task
        await task.value
        profileRefreshTask = nil
    }

    private func performRefreshProfile() async {
        await awaitRestore()
        guard storedCookie != nil else { return }
        // Renew an incomplete/expired musickey first; the profile
        // endpoint rejecting an expired key must not strand the
        // session when QQ can still renew it.
        guard let storedCookie = await freshCookie() else { return }
        let revision = sessionRevision
        guard let profile = try? await QQMusicAPI.shared.profile(cookie: storedCookie) else {
            guard self.storedCookie == storedCookie, sessionRevision == revision else { return }
            profileError = "账号资料未获取，请刷新或重新登录"
            // QQ can issue a valid music credential before its legacy profile
            // endpoint is ready. Keep the credential usable for account audio
            // and retry enrichment on the next refresh instead of converting a
            // successful QR/phone login into “未登录”.
            guard Self.hasUsableCredential(storedCookie) else {
                signOut()
                return
            }
            profileName = profileName ?? "QQ 音乐用户"
            isLoggedIn = true
            sessionRevision &+= 1
            refreshVIP()
            return
        }
        guard self.storedCookie == storedCookie, sessionRevision == revision else { return }
        profileName = profile.name
        if let avatarURL = profile.avatarURL { self.avatarURL = avatarURL }
        applyCounts(profile)
        isLoggedIn = true
        sessionRevision &+= 1
        refreshVIP()
        if let refreshedCookie = profile.refreshedCookie {
            try? ProviderSessionSupport.writeCookie(refreshedCookie, service: keychainService)
            self.storedCookie = refreshedCookie
        }
    }

    func signOut() {
        refreshTask?.task.cancel()
        refreshTask = nil
        refreshRetryAt = nil
        lastRenewalAt = nil
        ProviderSessionSupport.deleteCookie(service: keychainService)
        storedCookie = nil
        profileName = nil
        avatarURL = nil
        isVIP = nil
        vipLabel = nil
        level = 0
        fans = nil
        follows = nil
        listenSongs = nil
        profileError = nil
        isLoggedIn = false
        sessionRevision &+= 1
    }

    private func applyCounts(_ profile: QQMusicAPI.Profile?) {
        level = profile?.level ?? 0
        fans = profile?.fans
        follows = profile?.follows
        listenSongs = profile?.listenSongs
        if profile == nil {
            profileError = "账号资料未获取，请刷新或重新登录"
        } else if fans == nil || follows == nil {
            profileError = "QQ 音乐未返回完整的粉丝/关注统计"
        } else {
            profileError = nil
        }
    }

    private static func hasUsableCredential(_ cookie: String) -> Bool {
        let fields = cookie.split(separator: ";").reduce(into: [String: String]()) { result, item in
            let pair = item.split(separator: "=", maxSplits: 1).map(String.init)
            guard pair.count == 2 else { return }
            result[pair[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] =
                pair[1].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let accountID = fields["uin"] ?? fields["p_uin"] ?? fields["pt2gguin"]
            ?? fields["qqmusic_uin"] ?? fields["loginuin"] ?? ""
        let credential = ["qqmusic_key", "qm_keyst", "musickey", "music_key",
                          "p_skey", "skey", "wxskey", "wx_skey",
                          "psrf_access_token", "psrf_qq_access_token"]
            .compactMap { fields[$0] }
            .first { !$0.isEmpty } ?? ""
        return !accountID.isEmpty && accountID != "0" && !credential.isEmpty
    }
}
#endif

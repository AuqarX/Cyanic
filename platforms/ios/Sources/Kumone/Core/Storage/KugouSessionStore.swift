import Foundation
import Combine

#if os(iOS) || os(macOS)
@MainActor
final class KugouSessionStore: ObservableObject {
    static let shared = KugouSessionStore()

    enum SessionError: LocalizedError {
        case emptyCookie
        case invalidCookie
        case validationFailed
        case storageFailed

        var errorDescription: String? {
            switch self {
            case .emptyCookie: return "请粘贴酷狗音乐 Cookie"
            case .invalidCookie: return "Cookie 格式不正确，请粘贴酷狗音乐网页中的完整 Cookie"
            case .validationFailed: return "酷狗音乐登录已失效或 Cookie 已过期"
            case .storageFailed: return "登录成功，但无法把登录信息保存到系统钥匙串（安装包没有签名时会这样）"
            }
        }
    }

    @Published private(set) var isLoggedIn = false
    @Published private(set) var profileName: String?
    @Published private(set) var avatarURL: String?
    @Published private(set) var isVIP = false
    @Published private(set) var level = 0
    @Published private(set) var fans: Int?
    @Published private(set) var follows: Int?
    @Published private(set) var listenSongs: Int?
    @Published private(set) var profileError: String?
    @Published private(set) var sessionRevision = 0

    var cookie: String? { storedCookie }

    private let keychainService = "com.moumusic.kugou.session"
    private var storedCookie: String?

    /// Completes once the persisted cookie has been read back;
    /// async entry points await it so playback never misses a
    /// session that is still being restored.
    private var restoreTask: Task<Void, Never>?
    private var profileRefreshTask: Task<Void, Never>?

    private init() {
        // A persisted cookie is only a candidate until the provider accepts it.
        isLoggedIn = false
        // Restore off the launch path (see QQMusicSessionStore):
        // the Keychain read no longer runs while the root view
        // is being built; the signed-out interface paints first
        // and the session lands right after.
        let revisionAtStart = sessionRevision
        restoreTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let restored = ProviderSessionSupport.readCookie(service: self.keychainService)
            guard self.sessionRevision == revisionAtStart, self.storedCookie == nil else {
                self.restoreTask = nil
                return
            }
            self.storedCookie = restored
            self.restoreTask = nil
            if restored != nil {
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

    /// QR and Web/phone login callbacks are provider-confirmed credentials.
    /// Save them first; profile enrichment is retried independently below.
    func signInFromQR(cookie rawCookie: String) async throws {
        try await signIn(cookie: rawCookie, requireProfile: false)
        Task { @MainActor [weak self] in
            await self?.refreshProfile()
        }
    }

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
        var profile: KugouAPI.Profile?
        if requireProfile {
            profile = try? await KugouAPI.shared.profile(cookie: cookie)
        }
        if requireProfile, profile == nil {
            throw SessionError.validationFailed
        }
        do {
            try ProviderSessionSupport.writeCookie(cookie, service: keychainService)
        } catch {
            throw SessionError.storageFailed
        }
        storedCookie = cookie
        if let refreshedCookie = profile?.refreshedCookie {
            try? ProviderSessionSupport.writeCookie(refreshedCookie, service: keychainService)
            storedCookie = refreshedCookie
        }
        profileName = profile?.name ?? "酷狗音乐用户"
        avatarURL = profile?.avatarURL
        isVIP = profile?.isVIP ?? false
        applyCounts(profile)
        isLoggedIn = true
        sessionRevision &+= 1
    }

    /// Single-flight, shared by the launch restore, the
    /// session-refresh coordinator and the profile page.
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
        let revision = sessionRevision
        // The signed gateway needs the registered device id, so register first.
        let storedCookie = (await cookieWithDevice()) ?? self.storedCookie ?? ""
        guard sessionRevision == revision, self.storedCookie == storedCookie else { return }
        guard let profile = try? await KugouAPI.shared.profile(cookie: storedCookie) else {
            guard sessionRevision == revision, self.storedCookie == storedCookie else { return }
            profileError = "账号资料未获取，请刷新或重新登录"
            // The login endpoints can return a valid playback token before
            // usercenter exposes nickname/avatar. Keep the account session and
            // let official playback validate it; a profile timeout must not
            // erase a successful QR/phone login.
            guard Self.hasUsableCredential(storedCookie) else {
                signOut()
                return
            }
            profileName = profileName ?? "酷狗音乐用户"
            isLoggedIn = true
            sessionRevision &+= 1
            return
        }
        guard sessionRevision == revision, self.storedCookie == storedCookie else { return }
        profileName = profile.name
        if let avatarURL = profile.avatarURL { self.avatarURL = avatarURL }
        isVIP = profile.isVIP
        applyCounts(profile)
        isLoggedIn = true
        // Parity with the failure branch (and QQ's store): consumers
        // key reloads off sessionRevision, so a login flip that does
        // not bump it leaves them stuck on their pre-login state.
        sessionRevision &+= 1
        if let refreshedCookie = profile.refreshedCookie {
            try? ProviderSessionSupport.writeCookie(refreshedCookie, service: keychainService)
            self.storedCookie = refreshedCookie
        }
    }

    /// Registers this device with Kugou (needed for the account playlist APIs) and keeps
    /// the resulting `dfid` with the session. Returns the cookie to use for requests.
    func cookieWithDevice() async -> String? {
        await awaitRestore()
        guard let cookie = storedCookie else { return nil }
        // Only our own registration counts: web cookies also carry `dfid`/`kg_dfid`,
        // but those belong to a browser device and the Android gateway rejects them (20010).
        if cookie.contains("kugou_api_guid=") { return cookie }
        guard let registered = await KugouAPI.shared.registerDevice(cookie: cookie) else { return cookie }
        let kept = cookie.split(separator: ";")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.lowercased().hasPrefix("dfid=") && !$0.lowercased().hasPrefix("kg_dfid=") }
            .joined(separator: "; ")
        let updated = kept + "; dfid=\(registered.dfid); kugou_api_guid=\(registered.guid)"
        try? ProviderSessionSupport.writeCookie(updated, service: keychainService)
        storedCookie = updated
        return updated
    }

    func signOut() {
        ProviderSessionSupport.deleteCookie(service: keychainService)
        storedCookie = nil
        profileName = nil
        avatarURL = nil
        isVIP = false
        level = 0
        fans = nil
        follows = nil
        listenSongs = nil
        profileError = nil
        isLoggedIn = false
        sessionRevision &+= 1
    }

    private func applyCounts(_ profile: KugouAPI.Profile?) {
        level = profile?.level ?? 0
        fans = profile?.fans
        follows = profile?.follows
        listenSongs = profile?.listenSongs
        if profile == nil {
            profileError = "账号资料未获取，请刷新或重新登录"
        } else if fans == nil || follows == nil {
            profileError = "酷狗未返回完整的粉丝/关注统计"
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
        let token = fields["token"] ?? fields["login_token"] ?? fields["kugou_token"] ?? fields["kg_token"] ?? ""
        let userID = fields["userid"] ?? fields["user_id"] ?? fields["kugooid"]
            ?? fields["kugoo_id"] ?? fields["kg_mid"] ?? fields["mid"] ?? ""
        return !token.isEmpty && !userID.isEmpty
    }
}
#endif

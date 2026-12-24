import Foundation
import Observation
import Combine

#if os(iOS) || os(macOS)
/// QQ account facade. Plugin stage 4: the QQ plugin is the
/// only supplier — the published account fields come from the
/// plugin (`sessionProfile` / `profileStatistics` /
/// `membership`), `isLoggedIn` mirrors the plugin session, and
/// session renewal belongs to the plugin's
/// `auth@1.refreshSession`. With no enabled plugin the facade
/// presents the signed-out state. The `cookie` surface stays
/// available for host-only faces (dynamic cover, account
/// fingerprints): the plugin session credentials recomposed
/// into a cookie string, or the persisted keychain candidate
/// while no plugin session exists. Credential derivation and
/// write-back stay with `PluginAccountBridge`; sign-in
/// adoption goes through the bridge (see `signIn`).
@MainActor
@Observable
final class QQMusicSessionStore {
    static let shared = QQMusicSessionStore()

    enum SessionError: LocalizedError {
        case emptyCookie
        case invalidCookie
        case validationFailed
        case pluginUnavailable

        var errorDescription: String? {
            switch self {
            case .emptyCookie: return "请粘贴 QQ 音乐 Cookie"
            case .invalidCookie: return "Cookie 格式不正确，请粘贴 QQ 音乐网页中的完整 Cookie"
            case .validationFailed: return "QQ 音乐登录已失效或 Cookie 已过期"
            case .pluginUnavailable: return "QQ 插件未启用，无法登录"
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
    /// 宿主官方读侧的今日有效听歌秒数 / 累计时长秒数
    /// （fix170，SoundPower）：取不到为 nil，不编数。
    private(set) var officialTodaySeconds: Int?
    private(set) var officialTotalSeconds: Int?
    /// fix191：累计是否为今日下限兜底（年报腿未取到终身
    /// 累计时累计=今日秒数）。UI 须明示「今日下限」，
    /// 不冒充终身累计。
    private(set) var officialTotalIsTodayFloor = false
    /// Official SoundPower level/title (fix176): kept
    /// optional apart from `level` so a real level 0
    /// (S0) renders instead of reading as missing.
    private(set) var officialLevel: Int?
    private(set) var officialLevelName: String?
    private(set) var officialLevelIconURL: String?
    /// Weekly rank/report summaries (fix176) for the
    /// account-page rows; nil renders "—".
    private(set) var officialRankTopTitle: String?
    private(set) var officialRankTopCount: Int?
    private(set) var officialReportWeekSeconds: Int?
    private(set) var officialReportWeekCount: Int?
    /// Official homepage background image (fix173 header
    /// read); nil when the header did not carry one.
    private(set) var officialBackgroundURL: String?
    /// Real membership tier label （豪华绿钻 / 绿钻）; nil when not a
    /// member or the tier lookup has not answered yet.
    private(set) var vipLabel: String?
    private(set) var profileError: String?
    /// fix267: true only when forced renewal proved
    /// the refresh credential itself is dead (plugin
    /// auth-required / expired-token, or unchanged
    /// credentials after a server expired-code).
    /// Transient renewal failures never set this —
    /// they back off and retry silently. The account
    /// card surfaces it; a successful renewal or a
    /// fresh login clears it.
    private(set) var sessionNeedsRelogin = false
    private(set) var sessionRevision = 0

    var cookie: String? { storedCookie }

    /// The enabled QQ plugin, looked up fresh on every use.
    var pluginPlatform: ScriptPlatform? { PluginManager.shared.platform(for: .qq) }

    @ObservationIgnored private var pluginCancellables: Set<AnyCancellable> = []

    @ObservationIgnored private let keychainService = ProviderSessionSupport.qqKeychainService
    @ObservationIgnored private var storedCookie: String?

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
        observePluginPlatformChanges()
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

    /// Plugin arrive / stop / three-state switches refresh the
    /// facade from the (possibly new) supplier. The refresh hops
    /// through a task so a session restored inside the same
    /// registration turn is already visible.
    private func observePluginPlatformChanges() {
        PluginManager.shared.$platforms
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    await self?.handlePluginPlatformChange()
                }
            }
            .store(in: &pluginCancellables)
        PluginManager.shared.$states
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    await self?.handlePluginPlatformChange()
                }
            }
            .store(in: &pluginCancellables)
    }

    @ObservationIgnored private var lastPluginFingerprint: String?

    /// Refresh hook for plugin platform / account changes.
    /// Deduplicated by supplier fingerprint so unrelated plugin
    /// registrations and the publishers' initial values do not
    /// refresh the profile; the account bridge calls
    /// `handlePluginAccountChange` when the signed-in account
    /// itself changes under the same plugin.
    func handlePluginPlatformChange() async {
        await Task.yield()
        let fingerprint = pluginPlatform.map { "plugin:\($0.sessionFingerprint ?? "nosession")" } ?? "noplugin"
        guard fingerprint != lastPluginFingerprint else { return }
        lastPluginFingerprint = fingerprint
        await refreshProfile()
    }

    func handlePluginAccountChange() async {
        lastPluginFingerprint = nil
        await handlePluginPlatformChange()
    }

    /// The plugin's saved-account shape for membership queries,
    /// assembled from the live plugin session.
    private func pluginSavedAccount(_ plugin: ScriptPlatform) -> PluginSavedAccount {
        PluginSavedAccount(
            sourceID: plugin.sourceID,
            userID: plugin.activeUserID,
            nickname: plugin.sessionProfile?.nickname ?? "",
            avatarURL: plugin.sessionProfile?.avatarUrl,
            credentials: plugin.sessionCredentials)
    }

    /// Cookie string recomposed from the plugin session
    /// credentials. The QQ plugin's credentials are a key map
    /// (`uin` / `str_musicid` / `musickey` / `qm_keyst` /
    /// `qqmusic_key` / refresh material and aliases); host
    /// faces that still consume a cookie header get the same
    /// pairs back, with the `uin` aliases filled when only one
    /// spelling is present.
    private func pluginSessionCookie(_ plugin: ScriptPlatform) -> String? {
        var fields = plugin.sessionCredentials.filter { !$0.value.isEmpty }
        guard !fields.isEmpty else { return nil }
        let accountID = fields["uin"] ?? fields["str_musicid"] ?? fields["qqmusic_uin"] ?? fields["wxuin"]
        if let accountID {
            if fields["uin"] == nil { fields["uin"] = accountID }
            if fields["qqmusic_uin"] == nil { fields["qqmusic_uin"] = accountID }
        }
        let cookie = fields.keys.sorted().map { "\($0)=\(fields[$0] ?? "")" }.joined(separator: "; ")
        return cookie.isEmpty ? nil : cookie
    }

    /// Counts landing line (fix170): which source fed the
    /// account card and what landed, so a device log can
    /// tell official QQ counts from a plugin capability
    /// gap without guessing.
    private func logCountsOutcome(source: String) {
        DiagnosticLogStore.shared.append(
            level: .info, category: "QQ 音乐",
            message: "QQ 账号计数已落地",
            detail: "来源=\(source) 关注=\(follows.map(String.init) ?? "—") 粉丝=\(fans.map(String.init) ?? "—") 听歌=\(listenSongs.map(String.init) ?? "—") 等级=\(level) 今日有效时长=\(officialTodaySeconds.map { "\($0)秒" } ?? "—") 累计时长=\(officialTotalSeconds.map { "\($0)秒" } ?? "—")",
            runCategory: .network)
    }

    /// 本机统计的 QQ 听歌歌曲数（去重曲目数）：官方
    /// 统计取不到时的兜底显示，口径为本机逐曲事件，
    /// 不冒充官方累计。无本机事件时 nil（卡面「—」）。
    var localListenSongCount: Int? {
        #if os(iOS)
        // 渲染期每帧可能读两次（生效值+口径标记）：
        // 按事件账本指纹缓存去重结果，账本变化
        // （新增/修剪）指纹必变。
        let events = ListeningStatsStore.shared.events
        let fingerprint = "\(events.count)|\(events.first?.track.playbackKey ?? "")|\(events.last?.track.playbackKey ?? "")"
        if localListenCacheFingerprint == fingerprint {
            return localListenCacheValue
        }
        let keys = Set(events
            .filter { $0.platformKey == "tx" }
            .map { $0.track.playbackKey })
        let value = keys.isEmpty ? nil : keys.count
        localListenCacheFingerprint = fingerprint
        localListenCacheValue = value
        return value
        #else
        return nil
        #endif
    }

    @ObservationIgnored private var localListenCacheFingerprint: String?
    @ObservationIgnored private var localListenCacheValue: Int?

    /// 账号卡听歌格的生效值：官方数优先，官方缺失
    /// 时本机统计兜底（`listenSongsIsLocal` 标记口径）。
    var effectiveListenSongs: Int? { listenSongs ?? localListenSongCount }
    var listenSongsIsLocal: Bool { listenSongs == nil && localListenSongCount != nil }

    private func logPluginFailure(_ operation: String, _ error: Error) {
        // A capability the plugin never registered is not a read
        // failure: the feature simply does not exist under this
        // plugin, so this stays an info line instead of a warning.
        if let platformError = error as? PluginPlatformError,
           case .unsupported = platformError {
            DiagnosticLogStore.shared.append(
                level: .info, category: "插件",
                message: "QQ 插件未声明该能力",
                detail: "operation=\(operation) error=\(error.localizedDescription)",
                runCategory: .source)
            return
        }
        DiagnosticLogStore.shared.append(
            level: .warning, category: "插件",
            message: "QQ 插件读取失败",
            detail: "operation=\(operation) error=\(error.localizedDescription)",
            runCategory: .source)
    }

    /// Paste-a-cookie sign-in: the credential is handed to the
    /// account bridge, whose plugin `identify` confirms it
    /// before anything is persisted. With no QQ plugin there
    /// is no way to verify the credential, so nothing is
    /// written and `SessionError.pluginUnavailable` is thrown.
    func signIn(cookie rawCookie: String) async throws {
        try await signInViaBridge(cookie: rawCookie)
    }

    /// Adoption entry for a credential the bridge has already
    /// confirmed and persisted (the bridge calls this back
    /// from `persistCredentials` on login / account change):
    /// sync the in-memory facade only — the keychain write is
    /// the bridge's, and profile metadata lands through
    /// `refreshProfile`.
    func signInFromQR(cookie rawCookie: String) async throws {
        let cookie = ProviderSessionSupport.normalizedCookie(rawCookie)
        guard !cookie.isEmpty else { throw SessionError.emptyCookie }
        guard ProviderSessionSupport.looksLikeCookie(cookie) else { throw SessionError.invalidCookie }
        adoptPersistedCookie(cookie)
        Task { @MainActor [weak self] in
            await self?.refreshProfile()
        }
    }

    /// Web/phone login has already been completed by QQ Music;
    /// like the paste path, the credential is confirmed by the
    /// plugin through the bridge before it is persisted.
    func signInFromWeb(cookie rawCookie: String) async throws {
        try await signInViaBridge(cookie: rawCookie)
    }

    private func signInViaBridge(cookie rawCookie: String) async throws {
        let cookie = ProviderSessionSupport.normalizedCookie(rawCookie)
        guard !cookie.isEmpty else { throw SessionError.emptyCookie }
        guard ProviderSessionSupport.looksLikeCookie(cookie) else { throw SessionError.invalidCookie }
        do {
            _ = try await PluginAccountBridge.completeSignIn(
                provider: .qq,
                result: PluginLoginResult(
                    credentials: PluginAccountBridge.qqCredentialMap(fromCookie: cookie),
                    nickname: ""))
        } catch let error as PluginAccountBridge.BridgeError {
            switch error {
            case .platformUnavailable:
                throw SessionError.pluginUnavailable
            case .signInSyncFailed:
                throw SessionError.validationFailed
            }
        }
        // The bridge persisted the credential and adopted it
        // back into this store (`signInFromQR`); refresh the
        // profile fields behind the sign-in.
        Task { @MainActor [weak self] in
            await self?.refreshProfile()
        }
    }

    /// Syncs a bridge-persisted credential into the in-memory
    /// facade. The keychain copy is written by the bridge;
    /// this only mirrors it for synchronous `cookie` readers
    /// and seeds the display fields from the plugin session.
    func adoptPersistedCookie(_ cookie: String) {
        // fix267: a freshly adopted credential clears
        // any proven-dead-session notice.
        sessionNeedsRelogin = false
        storedCookie = cookie
        if let profile = pluginPlatform?.sessionProfile, !profile.nickname.isEmpty {
            profileName = profile.nickname
            if let avatar = profile.avatarUrl { avatarURL = avatar }
        } else if profileName == nil {
            profileName = "QQ 音乐用户"
        }
        isLoggedIn = pluginPlatform?.hasSession ?? false
        sessionRevision &+= 1
        // Stage 4 review H1: a freshly adopted session must
        // not inherit source misses remembered under the
        // previous one.
        Task { await AudioSourceFailureMemory.shared.removeAll() }
        DiagnosticLogStore.shared.append(level: .info, category: "QQ 音乐登录", message: "登录凭证完整性", detail: ProviderSessionSupport.qqCredentialCompleteness(cookie: cookie).logDetail, runCategory: .network)
    }

    private func refreshVIP() {
        guard let plugin = pluginPlatform, plugin.hasSession else {
            isVIP = nil
            vipLabel = nil
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let membership = try? await plugin.membership(of: self.pluginSavedAccount(plugin))
            self.isVIP = membership?.isMember
            self.vipLabel = (membership?.isMember == true && !(membership?.name.isEmpty ?? true))
                ? membership?.name : nil
        }
    }

    /// Cookie for account reads: the plugin session credentials
    /// recomposed into a cookie string, after one immediate
    /// renewal check (`prepareSession` runs the plugin's
    /// `auth@1.refreshSession` when registered; the bridge
    /// maintenance loop writes a renewed credential back to
    /// the keychain). The in-memory copy keeps synchronous
    /// `cookie` readers current without writing the keychain
    /// from here. With no plugin session the persisted
    /// keychain candidate is returned unchanged.
    func freshCookie() async -> String? {
        await awaitRestore()
        guard let plugin = pluginPlatform, plugin.hasSession else { return storedCookie }
        await plugin.prepareSession()
        guard let cookie = pluginSessionCookie(plugin) else { return storedCookie }
        if storedCookie != cookie {
            storedCookie = cookie
            sessionRevision &+= 1
        }
        return cookie
    }

    /// Forced-renewal cookie (fix266): after the server
    /// answers an expired-session code, the plugin's
    /// due-window renewal is not enough — force one
    /// real renewal through `auth@1.refreshSession`
    /// (see `ScriptPlatform.forceRenewSession`) and
    /// return the resulting cookie. `renewed` is false
    /// when the plugin has no refresh capability or
    /// the renewal did not land fresh credentials;
    /// callers must not treat the returned cookie as
    /// healed in that case.
    func forceFreshCookie() async -> (cookie: String?, renewed: Bool) {
        await awaitRestore()
        guard let plugin = pluginPlatform, plugin.hasSession else {
            return (storedCookie, false)
        }
        // fix267 classified outcome: this entry point is
        // only reached after a server expired-code (or
        // an equivalent host rejection), so unchanged
        // credentials here mean the refresh credential
        // is dead, not merely not-due.
        let outcome = await plugin.forceRenewSessionOutcome()
        let renewed = outcome == .renewed
        switch outcome {
        case .renewed:
            sessionNeedsRelogin = false
            // Persist the renewed credential to the
            // keychain now; the maintenance loop only
            // writes back renewals it initiates itself.
            await PluginAccountBridge.shared.writeBack(
                credentials: plugin.sessionCredentialsSnapshot,
                nickname: nil, for: .qq)
        case .authDead(let reason):
            markSessionNeedsRelogin(reason: reason)
        case .unchanged:
            markSessionNeedsRelogin(
                reason: "服务端已判会话过期，强制续期未换新凭证")
        case .transientFailure(let reason):
            DiagnosticLogStore.shared.append(
                level: .warning, category: "QQ 音乐登录",
                message: "QQ 会话续期暂时失败，将退避重试",
                detail: reason, runCategory: .network)
        case .notDue, .unsupported:
            break
        }
        guard let cookie = pluginSessionCookie(plugin) else {
            return (storedCookie, renewed)
        }
        if storedCookie != cookie {
            storedCookie = cookie
            sessionRevision &+= 1
        }
        return (cookie, renewed)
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
        guard let plugin = pluginPlatform else {
            // No plugin: the facade is signed out. The keychain
            // candidate stays for the bridge to derive a session
            // from when the plugin arrives.
            clearProfileFields()
            profileError = nil
            isLoggedIn = false
            sessionRevision &+= 1
            return
        }
        await performRefreshProfilePlugin(plugin)
    }

    private func clearProfileFields() {
        profileName = nil
        avatarURL = nil
        isVIP = nil
        vipLabel = nil
        level = 0
        fans = nil
        follows = nil
        listenSongs = nil
        officialTodaySeconds = nil
        officialTotalSeconds = nil
        officialTotalIsTodayFloor = false
        officialLevel = nil
        officialLevelName = nil
        officialLevelIconURL = nil
        officialRankTopTitle = nil
        officialRankTopCount = nil
        officialReportWeekSeconds = nil
        officialReportWeekCount = nil
        officialBackgroundURL = nil
    }

    /// Plugin profile refresh: name/avatar from the plugin
    /// session profile, counts from `profileStatistics` when
    /// the plugin registered it, membership from `membership`.
    /// Without the statistics capability (or when it fails)
    /// the counts degrade to whatever the session profile
    /// carries (`> 0` adopted, otherwise nil — the account
    /// card shows "—", never an invented number). A live
    /// session whose profile has not landed yet keeps the
    /// account signed in with a retryable profile error
    /// instead of flipping to signed-out.
    private func performRefreshProfilePlugin(_ plugin: ScriptPlatform) async {
        guard plugin.hasSession else {
            clearProfileFields()
            profileError = nil
            isLoggedIn = false
            sessionRevision &+= 1
            return
        }
        _ = await plugin.refreshSessionProfile()
        let profile = plugin.sessionProfile
        // 宿主官方读侧优先（fix170）：主页头计数 +
        // SoundPower 等级/今日/累计时长由宿主直读
        // 官方接口；QQ 插件无 getProfileStatistics
        // 且 getProfile 不带计数，官方读侧是四格的
        // 首要来源。逐字段回退：官方读侧 → 插件
        // 官方统计 → 插件资料计数 → 听歌本机统计。
        let official = await QQDurationReporter.shared.readOfficialCounts()
        var statistics: PluginProfileStatistics?
        var statisticsFailed = false
        if plugin.hasCapability("coda.stats@1", "getProfileStatistics") {
            do {
                statistics = try await plugin.profileStatistics(userID: plugin.activeUserID)
            } catch {
                if error is CancellationError { return }
                statisticsFailed = true
                logPluginFailure("profileStatistics", error)
            }
        }
        if profile != nil || official != nil || statistics != nil {
            profileName = (profile?.nickname.isEmpty == false)
                ? profile?.nickname
                : (official?.nickname ?? "QQ 音乐用户")
            if let avatar = profile?.avatarUrl ?? official?.avatarURL { avatarURL = avatar }
            if let background = official?.backgroundURL { officialBackgroundURL = background }
            applyCounts(level: official?.level ?? statistics?.level ?? profile?.level ?? 0,
                        fans: official?.fans ?? statistics?.followeds
                            ?? (profile.flatMap { $0.followeds > 0 ? $0.followeds : nil }),
                        follows: official?.follows ?? statistics?.follows
                            ?? (profile.flatMap { $0.follows > 0 ? $0.follows : nil }),
                        listenSongs: official?.listenSongs ?? statistics?.listenSongs
                            ?? (profile.flatMap { $0.listenSongs > 0 ? $0.listenSongs : nil }))
            officialTodaySeconds = official?.todaySeconds
            officialTotalSeconds = official?.totalDurationSeconds
            officialTotalIsTodayFloor = official?.totalIsTodayFloor ?? false
            officialLevel = official?.level
            officialLevelName = official?.levelName
            officialLevelIconURL = official?.levelIconURL
            officialRankTopTitle = official?.rankTopTitle
            officialRankTopCount = official?.rankTopCount
            officialReportWeekSeconds = official?.reportWeekSeconds
            officialReportWeekCount = official?.reportWeekCount
            // 来源标注区分计数与资料（fix173）：官方
            // 读侧只回资料（昵称/头像/背景）而计数全
            // 靠插件兜底时，不冒充官方计数来源。
            let officialHasCounts = official.map {
                $0.follows != nil || $0.fans != nil || $0.level != nil
                    || $0.todaySeconds != nil || $0.totalDurationSeconds != nil
            } ?? false
            logCountsOutcome(source: officialHasCounts
                ? "宿主官方读侧"
                : official != nil
                    ? "宿主官方资料+插件计数兜底"
                    : statistics != nil
                        ? "插件官方统计"
                        : statisticsFailed
                            ? "插件资料兜底（官方统计调用失败）"
                            : "插件资料（无官方统计能力）")
        } else {
            // 官方读侧本轮无数：清掉上一轮官方秒数，
            // 不残留旧值（fix170 复核 S9）。
            officialTodaySeconds = nil
            officialTotalSeconds = nil
            officialTotalIsTodayFloor = false
            officialLevel = nil
            officialLevelName = nil
            officialLevelIconURL = nil
            officialRankTopTitle = nil
            officialRankTopCount = nil
            officialReportWeekSeconds = nil
            officialReportWeekCount = nil
            guard applySessionProfileCounts(profile, plugin: plugin) else { return }
            logCountsOutcome(source: statisticsFailed
                ? "插件资料兜底（官方统计调用失败）"
                : "插件资料（无官方统计能力）")
        }
        isLoggedIn = true
        sessionRevision &+= 1
        // Keep the synchronous cookie surface on the plugin session.
        _ = await freshCookie()
        refreshVIP()
    }

    /// Degraded counts from the session profile itself.
    /// Returns false when there is no profile and the session
    /// credential is not usable either — the facade has been
    /// cleared to signed-out and the caller must stop.
    private func applySessionProfileCounts(_ profile: UserProfile?, plugin: ScriptPlatform) -> Bool {
        if let profile {
            profileName = profile.nickname.isEmpty ? "QQ 音乐用户" : profile.nickname
            if let avatar = profile.avatarUrl { avatarURL = avatar }
            applyCounts(level: profile.level,
                        fans: profile.followeds > 0 ? profile.followeds : nil,
                        follows: profile.follows > 0 ? profile.follows : nil,
                        listenSongs: profile.listenSongs > 0 ? profile.listenSongs : nil)
            return true
        }
        // QQ can hold a valid music credential before its
        // profile is readable. Keep the credential usable and
        // retry enrichment on the next refresh instead of
        // converting a live session into "未登录".
        guard let sessionCookie = pluginSessionCookie(plugin),
              Self.hasUsableCredential(sessionCookie) else {
            clearProfileFields()
            profileError = nil
            isLoggedIn = false
            sessionRevision &+= 1
            return false
        }
        profileName = profileName ?? "QQ 音乐用户"
        level = 0
        fans = nil
        follows = nil
        listenSongs = nil
        profileError = "账号资料未获取，请刷新或重新登录"
        return true
    }

    func signOut() {
        // Logout always goes through the account bridge: plugin
        // revoke/clear plus clearing the keychain session, so a
        // later plugin arrival cannot resurrect the signed-out
        // account. Local state clears synchronously below for
        // the interface (the bridge's keychain delete is
        // idempotent with the one here).
        Task { @MainActor in
            await PluginAccountBridge.logout(provider: .qq)
        }
        ProviderSessionSupport.deleteCookie(service: keychainService)
        storedCookie = nil
        clearProfileFields()
        profileError = nil
        sessionNeedsRelogin = false
        isLoggedIn = false
        sessionRevision &+= 1
    }

    /// fix267: name a dead refresh credential in the
    /// log and on the account card. Called only on
    /// proof of death, never on transient failure.
    private func markSessionNeedsRelogin(reason: String) {
        guard !sessionNeedsRelogin else { return }
        sessionNeedsRelogin = true
        profileError = "QQ 登录已失效，请重新登录"
        DiagnosticLogStore.shared.append(
            level: .warning, category: "QQ 音乐登录",
            message: "QQ 会话刷新凭证已失效，需重新登录",
            detail: reason, runCategory: .network)
    }

    private func applyCounts(level: Int, fans: Int?, follows: Int?, listenSongs: Int?) {
        self.level = level
        self.fans = fans
        self.follows = follows
        self.listenSongs = listenSongs
        // Counts that did not arrive render as "—" on the
        // card; a missing count is not a profile error and
        // no longer raises the legacy "未返回完整的粉丝/
        // 关注统计" copy (fix173). profileError stays for
        // a profile that could not be read at all.
        profileError = nil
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

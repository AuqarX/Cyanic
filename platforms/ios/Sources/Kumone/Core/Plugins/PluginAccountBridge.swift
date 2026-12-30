// PluginAccountBridge.swift
// Cyanic 插件阶段3 批次A：宿主账号桥
//
// 单一事实源 = 宿主凭证存储（阶段3规格「凭证」节，阶段4不变）：
// - QQ：钥匙串 service `com.moumusic.qqmusic.session` / account `cookie`
//   （经 ProviderSessionSupport 读写，与 QQMusicSessionStore 同一存储）。
// - 网易云：NeteaseCookieJar 的 cookies.json 罐
//   （经其只读导出 pluginSessionCookies() 与既有 setCookies 读写）。
// 本桥不另建凭证副本：PluginSavedAccount 一律由宿主存储现派生；
// 只把 userID / nickname / avatarURL 元数据存
// Application Support/Cyanic/plugin-accounts.json，供派生时补齐
// 网易云 userid 与展示名（凭证本体永不进该文件）。
//
// 对外契约（其他批次按此引用，签名见批次A报告）：
// - install()：IOSMainWindow 在 PluginManager.bootstrap() 之前调用一次。
// - completeSignIn(provider:result:)（静态，抛错）：登录 UI（批次F）
//   在 QR/SMS/网页登录成功后调用；adoptLoginResult(_:for:) 为其
//   不抛错的实例别名。
// - signOut(provider:) / logout(provider:)（静态）：登出统一入口，
//   批次D门面与批次F路由按此名调用；实例 logout(for:) 同义。
// - deriveAccount(for:) / currentAccount(for:) / pluginSessionActive(for:)：
//   门面现查插件账号（判定现查、禁止缓存平台实例的账号侧对应物）。
// - writeBack(credentials:nickname:for:)：插件续期等外部凭证回写入口。
// - maintainSessionsIfNeeded()：续期回路重挂+即时续期检查
//   （MusicSessionRefreshCoordinator 周期调用，阶段4新增）。
// - invalidateCaches(for:reason:)：账号/平台变化时的缓存失效统一入口。
// - accountDidChangeNotification / lyricsCacheInvalidationNotification：
//   门面刷新与歌词缓存失效的订阅点（userInfo 键 providerKey / reasonKey）。
// 门面刷新走既有 API（AccountStore.bootstrap /
// QQMusicSessionStore.refreshProfile，批次D版本插件感知），不直调
// 批次D新增的 handlePluginAccountChange——批次A单独整合时该符号
// 尚不存在；D 的指纹去重使重复刷新无害。
//
// 失效分工（已核实既有 API）：HomeRecommendationCache 按平台逐键
// invalidate、AggregateSourceGate 以 recordSuccess 重置对应腿、
// CloudFavoriteStore 以 refreshIfNeeded(force:) 重建（阶段4起
// 其重建先剔除未登录平台的云端分片，登出后红心不残留）；
// 歌词缓存失效批次B以缓存键的供应方戳记
// （neteasePluginSupply / usesQQMusic 门）覆盖启停与更新，账号
// 变化不改变歌词内容，本桥另发 lyricsCacheInvalidationNotification
// 作可选订阅点，MeloX 歌词内部零改动。

import Foundation

@MainActor
final class PluginAccountBridge {
    static let shared = PluginAccountBridge()

    // MARK: - Notifications (contract for other batches)

    /// 账号或平台可用性变化：门面（批次D/E）订阅后刷新账号页与库数据。
    static let accountDidChangeNotification =
        Notification.Name("Cyanic.PluginAccountBridge.accountDidChange")
    /// 歌词缓存须失效：批次B订阅后清 LyricsService 选择缓存。
    static let lyricsCacheInvalidationNotification =
        Notification.Name("Cyanic.PluginAccountBridge.lyricsCacheInvalidation")
    /// userInfo 键：MusicProvider.rawValue。
    static let providerKey = "provider"
    /// userInfo 键：InvalidationReason.rawValue。
    static let reasonKey = "reason"

    enum InvalidationReason: String, Sendable {
        case platformArrived
        case platformDeparted
        case signedIn
        case signedOut
        case accountChanged
        case stateChanged
    }

    // MARK: - Constants

    /// 与 QQMusicSessionStore 同一钥匙串存储（常量单一事实源
    /// 在 ProviderSessionSupport）。
    static let qqKeychainService = ProviderSessionSupport.qqKeychainService
    /// QQ 清单声明的 legacy 钥匙串键（plugin.json legacy.qq.keychain）。
    static let qqLegacyCookieKey = "beans.qqmusic.cookie.v1"
    /// 汽水凭证宿主钥匙串 service（第三登录平台无旧宿主存储，
    /// 凭证字典 JSON 存此，单一事实源同网易/QQ 口径）。
    static var qishuiKeychainService: String {
        CyanicIdentity.keychainService("account.qishui")
    }
    static let qqLegacyNicknameKey = "beans.qqmusic.nickname.v1"

    /// QQ 插件回传凭证的白名单（按 qq/index.js collectionCredentialOf
    /// 实际读取键 + loginResponseToCredentials / exchangeQQCode 写入键
    /// + 网页完整性键并集，见 ProviderSessionSupport.qqCredentialCompleteness）：
    /// QQ 扫码回传整份 sess.cookies（含 qrsig / pt_login_sig 等过程
    /// cookie），回写宿主钥匙串前只保留下表键，顺序即重组 cookie
    /// 串的顺序。skey / p_skey 必须保留：插件网页路线靠它们算
    /// g_tk（见 qqCredentialCompleteness 的 missingWebKeys）。
    static let qqCredentialWhitelist: [String] = [
        "uin", "qqmusic_uin", "str_musicid", "pt2gguin", "p_uin", "loginuin",
        "wxuin", "wxopenid", "encryptUin", "euin", "encrypt_uin", "openid", "unionid",
        "musickey", "qqmusic_key", "qm_keyst", "music_key", "wxskey", "wx_skey",
        "skey", "p_skey", "pt4_token", "psrf_access_token", "psrf_qq_access_token",
        "refresh_token", "refresh_key", "psrf_qqrefresh_token", "wxrefresh_token",
        "musickeyCreateTime", "psrf_musickey_createtime", "keyExpiresIn",
        "music_login_type", "tmeLoginType", "logo", "nick",
    ]

    /// 网易云插件凭证里可写回 cookie 罐的键（AUTH_COOKIES + 桌面
    /// 设备对，与 NeteaseCookieJar.desktopCookiePairs 同集）；
    /// userid / nickname / avatar 是元数据，不进罐。
    static let neteaseCookieKeys: Set<String> = [
        "MUSIC_U", "__csrf", "MUSIC_A_T", "JSESSIONID-WYYY", "NMTID", "WNMCID",
        "WEVNSM", "_ntes_nnid", "_ntes_nuid", "clientSign", "deviceId",
        "appver", "os", "osver", "channel", "mode", "ntes_kaola_ad",
        "_iuqxldmzr_", "__remember_me",
    ]

    // MARK: - State

    private var installed = false
    /// Last restored session fingerprint per provider: a
    /// re-arrival carrying the identical session (plugin
    /// restart, state toggle round-trip) must not re-run the
    /// full cache invalidation + facade refresh chain, which
    /// chained library refreshes into NetEase rate limiting.
    private var lastRestoredFingerprints: [String: String] = [:]
    private var changeObserver: NSObjectProtocol?
    private var maintainTasks: [String: Task<Void, Never>] = [:]
    private var restoreTasks: [String: Task<Void, Never>] = [:]
    private var logoutInProgress: Set<String> = []

    private struct AccountMetadata: Codable {
        var userID: String
        var nickname: String
        var avatarURL: String?
        var updatedAt: Date
    }

    private struct MetadataFile: Codable {
        var version: Int = 1
        var accounts: [String: AccountMetadata] = [:]
    }

    private var metadataLoaded = false
    private var metadata: [String: AccountMetadata] = [:]

    private init() {}

    // MARK: - Install

    /// 接线入口（幂等）：赋值 PluginManager.onPlatformArrived 并订阅
    /// 平台变化通知。必须在 PluginManager.bootstrap() 之前调用——
    /// bootstrap 期间 start → registered 同步触发到达回调，赋值晚于
    /// bootstrap 会漏掉冷启动到达。IOSMainWindow 启动段是唯一调用点。
    func install() {
        guard !installed else { return }
        installed = true
        loadMetadataIfNeeded()
        PluginManager.shared.onPlatformArrived = { provider in
            PluginAccountBridge.shared.handlePlatformArrived(provider)
        }
        changeObserver = NotificationCenter.default.addObserver(
            forName: PluginManager.platformsDidChangeNotification,
            object: nil, queue: .main
        ) { note in
            guard let raw = note.userInfo?[PluginManager.platformProviderKey] as? String,
                  let provider = MusicProvider(rawValue: raw),
                  let kindRaw = note.userInfo?[PluginManager.platformChangeKindKey] as? String,
                  let kind = PluginManager.PlatformChangeKind(rawValue: kindRaw) else { return }
            let stateRaw = note.userInfo?[PluginManager.platformStateKey] as? String ?? ""
            let state = PluginSourceState(rawValue: stateRaw) ?? .disabled
            Task { @MainActor in
                PluginAccountBridge.shared.handlePlatformChange(provider: provider, kind: kind, state: state)
            }
        }
    }

    // MARK: - Platform arrival

    /// onPlatformArrived 的同步入口：同平台恢复进行中则不重复派生
    /// （恢复任务执行时现派生，覆盖本次到达）。
    func handlePlatformArrived(_ provider: MusicProvider) {
        guard restoreTasks[provider.rawValue] == nil else { return }
        restoreTasks[provider.rawValue] = Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await self.restoreDerivedSession(for: provider)
            self.restoreTasks[provider.rawValue] = nil
        }
    }

    /// enabled 到达的完整流程：派生 → validity 验活 → restoreSession
    /// → 元数据刷新 → legacy 桥写入 → maintainSession 启动 → 缓存失效。
    /// 验活判定 invalid 时不恢复、宿主存储不动（插件呈未登录态）；
    /// unknown（含验活抛错）按可恢复处理并记日志，插件业务调用遇
    /// auth-required 时由各消费面按规格回退/报失败。
    @discardableResult
    func restoreDerivedSession(for provider: MusicProvider) async -> Bool {
        guard let platform = PluginManager.shared.platform(for: provider) else { return false }
        guard let account = deriveAccount(for: provider) else {
            journal(.info, "\(provider.rawValue)：无宿主凭证，插件保持未登录")
            return false
        }
        // 阶段4：euin 由 QQ 插件在 identify / getProfile 中自带
        // （白名单已含 euin / encryptUin，回写链通），宿主不再
        // 代为解析补齐。
        let restored = await restore(account: account, on: platform, provider: provider)
        guard restored, !Task.isCancelled else { return false }
        let fingerprint = ScriptPlatform.sessionFingerprint(
            sourceID: account.sourceID, credentials: account.credentials)
        if let fingerprint, lastRestoredFingerprints[provider.rawValue] == fingerprint {
            journal(.info, "\(provider.rawValue)：插件会话未变化，跳过缓存失效")
            return true
        }
        lastRestoredFingerprints[provider.rawValue] = fingerprint
        await refreshFacade(for: provider)
        writeLegacyCredentials(for: provider, account: account)
        invalidateCaches(for: provider, reason: .platformArrived)
        journal(.info, "\(provider.rawValue)：插件会话已恢复")
        return true
    }

    /// matchOnly 平台只供流/歌词/匹配，同样需要会话（VIP 流与逐字
    /// 歌词都靠登录态），但目录/账号/收藏面不供数：只恢复会话与
    /// 续期，不写 legacy、不失效账号缓存（歌词源集合变化由
    /// PluginManager.lyricProvidersDidChangeNotification 另行信号）。
    func ensureSession(for provider: MusicProvider) async {
        guard PluginManager.shared.state(of: provider.rawValue) == .matchOnly,
              let platform = PluginManager.shared.platforms[provider.rawValue],
              let account = deriveAccount(for: provider) else { return }
        _ = await restore(account: account, on: platform, provider: provider)
    }

    /// 验活 + 恢复的共用段。已恢复同指纹会话时只确保续期在跑。
    private func restore(account: PluginSavedAccount, on platform: ScriptPlatform,
                         provider: MusicProvider) async -> Bool {
        if platform.hasSession, fingerprintsMatch(platform: platform, account: account) {
            startMaintain(for: provider, platform: platform)
            return true
        }
        let validity: PluginAccountValidity
        do {
            validity = try await platform.validity(of: account)
        } catch {
            validity = .unknown
            journal(.warning, "\(provider.rawValue)：插件验活未完成（\(error.localizedDescription)），按未判定恢复")
        }
        guard !Task.isCancelled else { return false }
        if validity == .invalid {
            journal(.warning, "\(provider.rawValue)：插件验活判定宿主凭证已失效，保留宿主凭证不恢复")
            return false
        }
        platform.restoreSession(account)
        _ = await refreshMetadata(from: platform, provider: provider, fallback: account)
        guard !Task.isCancelled else { return false }
        startMaintain(for: provider, platform: platform)
        return true
    }

    private func fingerprintsMatch(platform: ScriptPlatform, account: PluginSavedAccount) -> Bool {
        let current = platform.sessionCredentials
        guard !current.isEmpty else { return false }
        if account.sourceID == MusicProvider.qq.rawValue {
            return Self.filteredQQCredentials(current) == Self.filteredQQCredentials(account.credentials)
        }
        return ScriptPlatform.sessionFingerprint(sourceID: account.sourceID, credentials: current)
            == ScriptPlatform.sessionFingerprint(sourceID: account.sourceID, credentials: account.credentials)
    }

    // MARK: - Derive (host storage -> PluginSavedAccount)

    /// 由宿主存储现派生插件账号；无可用宿主凭证时返回 nil。
    /// 不缓存结果：每次调用都重读钥匙串/cookie 罐。
    func deriveAccount(for provider: MusicProvider) -> PluginSavedAccount? {
        loadMetadataIfNeeded()
        switch provider {
        case .qq:
            guard let cookie = ProviderSessionSupport.readCookie(service: Self.qqKeychainService) else { return nil }
            let map = Self.qqCredentialMap(fromCookie: cookie)
            guard !map.isEmpty else { return nil }
            let meta = metadata[provider.rawValue]
            let mapUserID = Self.qqUserID(from: map)
            return PluginSavedAccount(
                sourceID: provider.rawValue,
                userID: mapUserID.isEmpty ? (meta?.userID ?? "") : mapUserID,
                nickname: meta?.nickname ?? QQMusicSessionStore.shared.profileName ?? "",
                avatarURL: meta?.avatarURL ?? QQMusicSessionStore.shared.avatarURL,
                credentials: map)
        case .netease:
            guard let cookies = NeteaseCookieJar.shared.pluginSessionCookies() else { return nil }
            let meta = metadata[provider.rawValue]
            let profile = AccountStore.shared.profile
            let userID = meta?.userID ?? profile.map { String($0.userId) } ?? ""
            var credentials = cookies
            if !userID.isEmpty { credentials["userid"] = userID }
            return PluginSavedAccount(
                sourceID: provider.rawValue,
                userID: userID,
                nickname: meta?.nickname ?? profile?.nickname ?? "",
                avatarURL: meta?.avatarURL ?? profile?.avatarUrl,
                credentials: credentials)
        case .qishui:
            guard let raw = ProviderSessionSupport.readCookie(
                    service: Self.qishuiKeychainService),
                  let data = raw.data(using: .utf8),
                  let credentials = try? JSONDecoder().decode(
                    [String: String].self, from: data),
                  !credentials.isEmpty else { return nil }
            let meta = metadata[provider.rawValue]
            let userID = credentials["userid"] ?? credentials["userId"]
                ?? meta?.userID ?? ""
            return PluginSavedAccount(
                sourceID: provider.rawValue,
                userID: userID,
                nickname: meta?.nickname ?? credentials["nickname"] ?? "",
                avatarURL: meta?.avatarURL ?? credentials["avatar"],
                credentials: credentials)
        default:
            return nil
        }
    }

    /// deriveAccount 的门面别名（批次D账号门面现查用）。
    func currentAccount(for provider: MusicProvider) -> PluginSavedAccount? {
        deriveAccount(for: provider)
    }

    /// 插件平台当前是否持有会话（enabled 且 hasSession）。
    func pluginSessionActive(for provider: MusicProvider) -> Bool {
        PluginManager.shared.platform(for: provider)?.hasSession ?? false
    }

    // MARK: - Login adoption / write-back

    /// 登录成功收尾失败（批次F据此停留在登录页报「账号同步失败」）。
    enum BridgeError: LocalizedError {
        case platformUnavailable(String)
        case signInSyncFailed(String)

        var errorDescription: String? {
            switch self {
            case .platformUnavailable(let provider): return "\(provider) 插件平台不在场"
            case .signInSyncFailed(let detail): return "登录凭证确认失败：\(detail)"
            }
        }
    }

    /// 插件登录成功（QR confirmed / SMS / 网页）的统一采纳入口
    /// （批次F按此静态签名调用）：identify 确认 → restoreSession
    /// 推回插件 → 回写宿主存储并刷新门面 → 元数据/legacy/续期。
    /// identify 失败抛错且不写宿主存储（未确认的凭证不落盘）。
    /// restoreSession 先于回写内的门面 bootstrap：批次D门面读
    /// 插件会话取资料，会话未推回时 bootstrap 只会得到未登录态。
    static func completeSignIn(provider: MusicProvider, result: PluginLoginResult) async throws -> PluginSavedAccount {
        try await shared.completeSignIn(provider: provider, result: result)
    }

    func completeSignIn(provider: MusicProvider, result: PluginLoginResult) async throws -> PluginSavedAccount {
        guard let platform = PluginManager.shared.platform(for: provider)
            ?? PluginManager.shared.platforms[provider.rawValue] else {
            journal(.error, "\(provider.rawValue)：插件平台不在场，登录结果无法采纳")
            throw BridgeError.platformUnavailable(provider.rawValue)
        }
        let credentials = provider == .qq
            ? Self.filteredQQCredentials(result.credentials)
            : result.credentials
        var account: PluginSavedAccount
        do {
            account = try await platform.identify(credentials: credentials, nickname: result.nickname)
        } catch {
            journal(.error, "\(provider.rawValue)：插件登录凭证确认失败（\(error.localizedDescription)）")
            throw BridgeError.signInSyncFailed(error.localizedDescription)
        }
        platform.restoreSession(account)
        var persistable = account.credentials
        if persistable["userid"] == nil, !account.userID.isEmpty {
            persistable["userid"] = account.userID
        }
        await persistCredentials(persistable, nickname: account.nickname, for: provider, reason: .login)
        account = await refreshMetadata(from: platform, provider: provider, fallback: account)
        writeLegacyCredentials(for: provider, account: account)
        startMaintain(for: provider, platform: platform)
        clearSourceMissMemories()
        journal(.info, "\(provider.rawValue)：插件登录已采纳")
        return account
    }

    /// completeSignIn 的不抛错别名（失败返回 nil）。
    func adoptLoginResult(_ result: PluginLoginResult, for provider: MusicProvider) async -> PluginSavedAccount? {
        try? await completeSignIn(provider: provider, result: result)
    }

    /// 恢复/登录后刷新账号门面（既有 API，批次D版本插件感知）：
    /// 门面在插件注册时已按未登录态刷新过一次，会话恢复后须再刷，
    /// 否则账号页停在未登录态。
    private func refreshFacade(for provider: MusicProvider) async {
        switch provider {
        case .netease:
            await AccountStore.shared.bootstrap()
            // 门面 bootstrap 是单飞的：注册时抢先启动的那次可能
            // 在会话恢复前就读到了未登录态，落地后与插件会话
            // 不一致时再跑一次（单飞任务已清，第二遍真刷新）。
            if pluginSessionActive(for: provider), AccountStore.shared.profile == nil {
                await AccountStore.shared.bootstrap()
            }
        case .qq:
            await QQMusicSessionStore.shared.refreshProfile()
            if pluginSessionActive(for: provider), !QQMusicSessionStore.shared.isLoggedIn {
                await QQMusicSessionStore.shared.refreshProfile()
            }
        default:
            break
        }
    }

    /// 插件凭证回写宿主存储的公开入口（续期等外部调用方用）；
    /// 登录采纳走 adoptLoginResult，不要绕过 identify 直接调此口。
    func writeBack(credentials: [String: String], nickname: String?, for provider: MusicProvider) async {
        await persistCredentials(credentials, nickname: nickname, for: provider, reason: .renewed)
    }

    private enum PersistReason {
        case login
        case renewed
    }

    private func persistCredentials(_ credentials: [String: String], nickname: String?,
                                    for provider: MusicProvider, reason: PersistReason) async {
        loadMetadataIfNeeded()
        let previousUserID = currentStoredUserID(for: provider)
        let newUserID: String
        switch provider {
        case .qq:
            let filtered = Self.filteredQQCredentials(credentials)
            newUserID = Self.qqUserID(from: filtered)
            guard !newUserID.isEmpty,
                  filtered.keys.contains(where: { ["musickey", "qqmusic_key", "qm_keyst", "music_key", "wxskey", "wx_skey"].contains($0) }) else {
                journal(.warning, "qq：回写凭证缺账号 id 或 musickey，拒绝覆盖宿主凭证")
                return
            }
            let cookie = Self.qqCookieString(from: filtered)
            do {
                try ProviderSessionSupport.writeCookie(cookie, service: Self.qqKeychainService)
            } catch {
                journal(.error, "qq：回写宿主钥匙串失败（\(error.localizedDescription)）")
                return
            }
            let accountChanged = !previousUserID.isEmpty && previousUserID != newUserID
            // QQMusicSessionStore 的内存态与钥匙串同步：首次登录/换号
            // 时经 signInFromQR 采纳（阶段4采纳语义：只同步内存，
            // 钥匙串已由本桥写入，资料经其 refreshProfile 落地）；
            // 同账号重登录（.login）同样采纳，让门面与内存 cookie
            // 刷新到新凭证；同账号续期只写钥匙串，内存 cookie 由
            // 其 freshCookie 从插件凭证重组刷新。
            if QQMusicSessionStore.shared.cookie == nil || accountChanged || previousUserID.isEmpty || reason == .login {
                do {
                    try await QQMusicSessionStore.shared.signInFromQR(cookie: cookie)
                } catch {
                    journal(.warning, "qq：会话存储采纳回写凭证未完成（\(error.localizedDescription)），钥匙串已更新")
                }
            }
            updateMetadata(for: provider, userID: newUserID,
                           nickname: nickname ?? filtered["nick"],
                           avatarURL: filtered["logo"])
        case .netease:
            var jarUpdate: [String: String] = [:]
            for (key, value) in credentials where Self.neteaseCookieKeys.contains(key) && !value.isEmpty {
                jarUpdate[key] = value
            }
            guard jarUpdate["MUSIC_U"] != nil else {
                journal(.warning, "netease：回写凭证缺 MUSIC_U，拒绝覆盖宿主 cookie 罐")
                return
            }
            newUserID = credentials["userid"] ?? previousUserID
            NeteaseCookieJar.shared.setCookies(jarUpdate)
            updateMetadata(for: provider, userID: newUserID,
                           nickname: nickname ?? credentials["nickname"],
                           avatarURL: credentials["avatar"])
            let accountChanged = !previousUserID.isEmpty && !newUserID.isEmpty && previousUserID != newUserID
            if reason == .login || accountChanged || previousUserID.isEmpty {
                await AccountStore.shared.bootstrap()
                let profileID = AccountStore.shared.profile.map { String($0.userId) }
                if profileID == nil || (!newUserID.isEmpty && profileID != newUserID) {
                    await AccountStore.shared.bootstrap()
                }
            }
        case .qishui:
            guard !credentials.isEmpty,
                  let data = try? JSONEncoder().encode(credentials),
                  let raw = String(data: data, encoding: .utf8) else {
                journal(.warning, "qishui：回写凭证为空或不可编码，拒绝覆盖宿主凭证")
                return
            }
            do {
                try ProviderSessionSupport.writeCookie(
                    raw, service: Self.qishuiKeychainService)
            } catch {
                journal(.error, "qishui：回写宿主钥匙串失败（\(error.localizedDescription)）")
                return
            }
            newUserID = credentials["userid"] ?? credentials["userId"]
                ?? previousUserID
            updateMetadata(for: provider, userID: newUserID,
                           nickname: nickname ?? credentials["nickname"],
                           avatarURL: credentials["avatar"])
        default:
            return
        }
        writeLegacyCredentials(for: provider, account: nil)
        let accountChanged = !previousUserID.isEmpty && !newUserID.isEmpty && previousUserID != newUserID
        if accountChanged {
            invalidateCaches(for: provider, reason: .accountChanged)
            journal(.info, "\(provider.rawValue)：账号已变更，缓存已失效")
        } else if reason == .login {
            // Same-account re-login still refreshes the facades:
            // the credential rotated even though the account did
            // not change.
            invalidateCaches(for: provider, reason: .signedIn)
        }
    }

    private func currentStoredUserID(for provider: MusicProvider) -> String {
        loadMetadataIfNeeded()
        if let meta = metadata[provider.rawValue], !meta.userID.isEmpty { return meta.userID }
        switch provider {
        case .qq:
            guard let cookie = ProviderSessionSupport.readCookie(service: Self.qqKeychainService) else { return "" }
            return Self.qqUserID(from: Self.qqCredentialMap(fromCookie: cookie))
        case .netease:
            return AccountStore.shared.profile.map { String($0.userId) } ?? ""
        default:
            return ""
        }
    }

    // MARK: - Logout

    /// 登出统一入口（批次D门面按 logout(provider:) 调用，
    /// 批次F路由按 signOut(provider:) 调用，两名同义）。
    static func logout(provider: MusicProvider) async {
        await shared.logout(for: provider)
    }

    static func signOut(provider: MusicProvider) async {
        await shared.logout(for: provider)
    }

    /// 插件在场时先 revokeSession（网易云真登出服务端，QQ 无
    /// revoke 成员时 revokeSession 为空操作）+ clearSession，再清
    /// 宿主存储防旧凭证复活，最后同步门面内存态。
    ///
    /// 门面同步防递归：批次D的 AccountStore.logout /
    /// QQMusicSessionStore.signOut 在插件接管时会反调本口。以
    /// logoutInProgress 重入守卫切断：第一遍走完整流程（含调
    /// 门面登出），反调的第二遍只做幂等的存储清理即返回，
    /// 门面自身的清态在第一遍调用返回后完成。
    func logout(for provider: MusicProvider) async {
        let isNested = logoutInProgress.contains(provider.rawValue)
        if !isNested { logoutInProgress.insert(provider.rawValue) }
        defer { if !isNested { logoutInProgress.remove(provider.rawValue) } }
        stopMaintain(for: provider)
        restoreTasks[provider.rawValue]?.cancel()
        restoreTasks[provider.rawValue] = nil
        let platform = PluginManager.shared.platforms[provider.rawValue]
        let hadSession = platform?.hasSession ?? false
        if let platform, hadSession {
            do {
                try await platform.revokeSession(platform.sessionCredentials)
            } catch {
                journal(.warning, "\(provider.rawValue)：插件 revoke 未完成（\(error.localizedDescription)），继续清本地会话")
            }
            platform.clearSession()
        }
        switch provider {
        case .qq:
            ProviderSessionSupport.deleteCookie(service: Self.qqKeychainService)
        case .netease:
            NeteaseCookieJar.shared.clearAuthCookies()
        case .qishui:
            ProviderSessionSupport.deleteCookie(service: Self.qishuiKeychainService)
        default:
            break
        }
        loadMetadataIfNeeded()
        metadata[provider.rawValue] = nil
        saveMetadata()
        removeLegacyCredentials(for: provider)
        guard !isNested else { return }
        // 门面同步只在仍有会话痕迹时触发：批次D的 QQ signOut 会
        // 另起任务反调本口，若无条件反调门面，两边会互相触发
        // 无限轮次；第二遍入口时插件会话已清且门面已清态，
        // 条件为假即终止。
        switch provider {
        case .qq:
            if hadSession || QQMusicSessionStore.shared.isLoggedIn {
                QQMusicSessionStore.shared.signOut()
            }
        case .netease:
            if hadSession || AccountStore.shared.profile != nil {
                await AccountStore.shared.logout()
            }
        default:
            break
        }
        invalidateCaches(for: provider, reason: .signedOut)
        clearSourceMissMemories()
        journal(.info, "\(provider.rawValue)：已登出")
    }

    // MARK: - Cache invalidation

    /// 账号/平台变化的缓存失效统一入口（规格「切换语义」四项）：
    /// HomeRecommendationCache 按平台逐键失效、AggregateSourceGate
    /// 对应腿重置（recordSuccess 即重置该腿状态）、CloudFavoriteStore
    /// 强制重建、歌词缓存发通知由批次B清。最后发
    /// accountDidChangeNotification 供门面刷新。
    func invalidateCaches(for provider: MusicProvider, reason: InvalidationReason) {
        if let code = provider.lxCatalogCode {
            for loggedIn in [true, false] {
                for mode in HomeRecommendationMode.allCases {
                    HomeRecommendationCache.shared.invalidate(
                        HomeRecommendationCache.Key(loggedIn: loggedIn, mode: mode.rawValue, platform: code))
                }
            }
            if let leg = LXCatalogPlatform(rawValue: code) {
                Task { await AggregateSourceGate.shared.recordSuccess(leg) }
            }
        }
        // Facade hooks (batch D): plugin session changes do not
        // republish PluginManager.platforms, so the stores'
        // platform observers alone would miss a sign-in/out on
        // an already-registered platform. The CloudFavoriteStore
        // hook subsumes the forced mirror rebuild (and clears
        // the signed-out shard via its fingerprint reset).
        Task { @MainActor in
            // 错峰串行化（fix166）：先让账号门面落地
            // （资料库刷新单飞合并），再延 2 秒重建
            // 收藏索引，避免登录采纳同秒内资料库 /
            // 收藏 / 推荐分区三路批量拉取叠加撞
            // 网易云「操作频繁」（build-165 日志
            // 02:00:30–35）。
            if provider == .netease {
                await AccountStore.shared.handlePluginAccountChange()
            } else if provider == .qq {
                await QQMusicSessionStore.shared.handlePluginAccountChange()
            }
            try? await Task.sleep(for: .seconds(2))
            await CloudFavoriteStore.shared.handlePluginAccountChange()
        }
        let userInfo: [String: String] = [Self.providerKey: provider.rawValue, Self.reasonKey: reason.rawValue]
        NotificationCenter.default.post(name: Self.lyricsCacheInvalidationNotification, object: self, userInfo: userInfo)
        NotificationCenter.default.post(name: Self.accountDidChangeNotification, object: self, userInfo: userInfo)
        journal(.info, "\(provider.rawValue)：缓存已失效（\(reason.rawValue)）")
    }

    // MARK: - Platform change handling

    private func handlePlatformChange(provider: MusicProvider, kind: PluginManager.PlatformChangeKind,
                                      state: PluginSourceState) {
        switch kind {
        case .arrived:
            break
        case .departed, .stopped, .uninstalled:
            lastRestoredFingerprints[provider.rawValue] = nil
            stopMaintain(for: provider)
            removeLegacyCredentials(for: provider)
            invalidateCaches(for: provider, reason: .platformDeparted)
        case .stateChanged:
            if state == .matchOnly {
                Task { @MainActor [weak self] in await self?.ensureSession(for: provider) }
            } else if state == .disabled {
                stopMaintain(for: provider)
                invalidateCaches(for: provider, reason: .stateChanged)
            }
        }
    }

    // MARK: - Session maintenance

    /// Re-hangs the renewal loops and runs one immediate
    /// renewal check per signed-in plugin (stage 4 entry for
    /// `MusicSessionRefreshCoordinator`): a maintenance loop
    /// ends when the plugin stops answering a next-check
    /// delay, so the coordinator's periodic pass restarts it
    /// here. A restarted loop renews immediately on its first
    /// iteration; when the plugin registered no
    /// `refreshSession` there is no loop to restart and
    /// `prepareSession` is the (no-op) check.
    /// Stage 4 review H1: a session change (login, logout,
    /// credential renewal) invalidates remembered source
    /// failures — the plugin-only chain has no built-in
    /// source left to mask a stale negative cache. Plugin
    /// misses key on the session fingerprint and need no
    /// clearing here.
    private func clearSourceMissMemories() {
        Task { await AudioSourceFailureMemory.shared.removeAll() }
    }

    func maintainSessionsIfNeeded() async {
        for provider in [MusicProvider.netease, .qq, .qishui] {
            guard let platform = PluginManager.shared.platform(for: provider),
                  platform.hasSession else { continue }
            if !startMaintain(for: provider, platform: platform) {
                await platform.prepareSession()
                clearSourceMissMemories()
            }
        }
    }

    /// Starts (or restarts) the plugin's renewal loop.
    /// Returns false when the plugin registered no
    /// `auth@1.refreshSession`, so no loop exists.
    @discardableResult
    private func startMaintain(for provider: MusicProvider, platform: ScriptPlatform) -> Bool {
        stopMaintain(for: provider)
        guard let task = platform.maintainSession(onRenewed: { [weak self] renewed in
            guard let self else { return }
            Task { @MainActor in
                await self.persistCredentials(renewed, nickname: nil, for: provider, reason: .renewed)
                self.clearSourceMissMemories()
            }
        }) else {
            journal(.info, "\(provider.rawValue)：插件未注册 refreshSession，会话续期由插件内部承担")
            return false
        }
        maintainTasks[provider.rawValue] = task
        return true
    }

    private func stopMaintain(for provider: MusicProvider) {
        maintainTasks[provider.rawValue]?.cancel()
        maintainTasks[provider.rawValue] = nil
    }

    // MARK: - Metadata

    /// 恢复/登录后以插件资料刷新元数据（activeUserID + sessionProfile）；
    /// 仍取不到 userID 时以 identify 兜底解析。返回补齐后的账号。
    private func refreshMetadata(from platform: ScriptPlatform, provider: MusicProvider,
                                 fallback: PluginSavedAccount) async -> PluginSavedAccount {
        var account = fallback
        _ = await platform.refreshSessionProfile()
        if !platform.activeUserID.isEmpty { account.userID = platform.activeUserID }
        if let profile = platform.sessionProfile {
            if !profile.nickname.isEmpty { account.nickname = profile.nickname }
            if let avatar = profile.avatarUrl { account.avatarURL = avatar }
        }
        if account.userID.isEmpty,
           let identified = try? await platform.identify(credentials: account.credentials, nickname: account.nickname) {
            account.userID = identified.userID
            if account.nickname.isEmpty { account.nickname = identified.nickname }
            if account.avatarURL == nil { account.avatarURL = identified.avatarURL }
        }
        if !account.userID.isEmpty {
            updateMetadata(for: provider,
                           userID: account.userID, nickname: account.nickname, avatarURL: account.avatarURL)
        }
        return account
    }

    private func updateMetadata(for provider: MusicProvider, userID: String, nickname: String?, avatarURL: String?) {
        loadMetadataIfNeeded()
        let existing = metadata[provider.rawValue]
        let resolvedNickname = nickname.flatMap { $0.isEmpty ? nil : $0 } ?? existing?.nickname ?? ""
        metadata[provider.rawValue] = AccountMetadata(
            userID: userID.isEmpty ? (existing?.userID ?? "") : userID,
            nickname: resolvedNickname,
            avatarURL: avatarURL ?? existing?.avatarURL,
            updatedAt: Date())
        saveMetadata()
    }

    private var metadataFileURL: URL {
        CyanicDirectories.applicationSupport().appendingPathComponent("plugin-accounts.json")
    }

    private func loadMetadataIfNeeded() {
        guard !metadataLoaded else { return }
        metadataLoaded = true
        if let data = try? Data(contentsOf: metadataFileURL),
           let file = try? JSONDecoder().decode(MetadataFile.self, from: data) {
            metadata = file.accounts
        }
    }

    private func saveMetadata() {
        let file = MetadataFile(version: 1, accounts: metadata)
        if let data = try? JSONEncoder().encode(file) {
            try? data.write(to: metadataFileURL, options: .atomic)
        }
    }

    // MARK: - Legacy bridge

    /// 清单声明且用户已授予承接的 legacy 键；未声明/未授予一律不写
    /// （网易云清单无 legacy 声明，以 restoreSession 直喂为准）。
    private func declaredLegacyKeys(for provider: MusicProvider) -> [String] {
        guard let plugin = PluginManager.shared.owner(ofSource: provider.rawValue),
              plugin.legacyGrants.contains(provider.rawValue) else { return [] }
        return plugin.manifest.legacy?[provider.rawValue]?.keychain ?? []
    }

    private func writeLegacyCredentials(for provider: MusicProvider, account: PluginSavedAccount?) {
        for key in declaredLegacyKeys(for: provider) {
            if let value = legacyValue(forKey: key, provider: provider, account: account), !value.isEmpty {
                CyanicCredentialDefaults.shared.set(value, forKey: key)
            }
        }
    }

    private func legacyValue(forKey key: String, provider: MusicProvider, account: PluginSavedAccount?) -> String? {
        if provider == .qq, key == Self.qqLegacyCookieKey {
            return ProviderSessionSupport.readCookie(service: Self.qqKeychainService)
        }
        if provider == .qq, key == Self.qqLegacyNicknameKey {
            loadMetadataIfNeeded()
            return account?.nickname ?? metadata[provider.rawValue]?.nickname ?? QQMusicSessionStore.shared.profileName
        }
        return nil
    }

    /// 移除 legacy 交接副本（登出/平台离开时）：副本可由宿主存储在
    /// 下次到达时重写，留置只会让已停用插件的旧凭证残留钥匙串。
    private func removeLegacyCredentials(for provider: MusicProvider) {
        for key in declaredLegacyKeys(for: provider) {
            CyanicCredentialDefaults.shared.removeObject(forKey: key)
        }
    }

    // MARK: - QQ credential mapping (contract helpers)

    /// 宿主 cookie 串 → 插件期望的键值 map（collectionCredentialOf
    /// 自行挑键，拆分保留全部键）。
    static func qqCredentialMap(fromCookie cookie: String) -> [String: String] {
        cookie.split(separator: ";").reduce(into: [String: String]()) { result, item in
            let pair = item.split(separator: "=", maxSplits: 1).map(String.init)
            guard pair.count == 2 else { return }
            let key = pair[0].trimmingCharacters(in: .whitespacesAndNewlines)
            let value = pair[1].trimmingCharacters(in: .whitespacesAndNewlines)
            if !key.isEmpty, !value.isEmpty { result[key] = value }
        }
    }

    /// 白名单过滤：只保留 qqCredentialWhitelist 键且值非空。
    static func filteredQQCredentials(_ credentials: [String: String]) -> [String: String] {
        let allowed = Set(qqCredentialWhitelist)
        return credentials.filter { allowed.contains($0.key) && !$0.value.isEmpty }
    }

    /// 凭证 map → 宿主 cookie 串（按白名单顺序重组）。
    static func qqCookieString(from credentials: [String: String]) -> String {
        qqCredentialWhitelist
            .compactMap { key in credentials[key].map { "\(key)=\($0)" } }
            .joined(separator: "; ")
    }

    /// 凭证 map 的账号 id（collectionCredentialOf 的 id 键序）；
    /// pt2gguin / wxuin 的 "o" 前缀在余下为纯数字时剥除。
    static func qqUserID(from credentials: [String: String]) -> String {
        for key in ["uin", "qqmusic_uin", "str_musicid", "pt2gguin", "p_uin", "loginuin", "wxuin"] {
            guard let value = credentials[key], !value.isEmpty, value != "0" else { continue }
            if value.hasPrefix("o"), value.dropFirst().allSatisfy(\.isNumber) {
                return String(value.dropFirst())
            }
            return value
        }
        return ""
    }

    // MARK: - Journal

    private func journal(_ level: DiagnosticLogStore.Level, _ message: String) {
        DiagnosticLogStore.shared.append(level: level, category: "插件", message: message, runCategory: .network)
    }
}

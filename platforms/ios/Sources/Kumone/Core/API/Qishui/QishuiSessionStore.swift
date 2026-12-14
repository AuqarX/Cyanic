import Foundation
import Combine

/// Persists the Qishui PC cookie. Playback and catalogue reads only receive
/// the filtered account cookie, never the whole website data store.
@MainActor
final class QishuiSessionStore: ObservableObject {
    static let shared = QishuiSessionStore()

    @Published private(set) var isLoggedIn = false
    @Published private(set) var profileName: String?
    @Published private(set) var avatarURL: String?
    @Published private(set) var isVIP = false
    @Published private(set) var follows: Int?
    @Published private(set) var fans: Int?
    @Published private(set) var sessionRevision = 0

    private(set) var credential: QishuiCredential?

    let deviceId = QishuiDeviceIdentity.current
    private let keychainService = "com.moumusic.qishui.session"

    /// Completes once the persisted credential has been read
    /// back; async entry points await it so playback never
    /// misses a session that is still being restored.
    private var restoreTask: Task<Void, Never>?
    private var profileRefreshTask: Task<Void, Never>?

    private init() {
        // Restore off the launch path: the Keychain read and
        // JSON decode used to run synchronously while the root
        // view was being built. The interface comes up
        // signed-out, the restored session lands right after
        // (bumping `sessionRevision` so revision-keyed loads
        // re-run), and profile validation follows as before.
        let revisionAtStart = sessionRevision
        restoreTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let restored = Self.decodePersisted(service: self.keychainService)
            guard self.sessionRevision == revisionAtStart, self.credential == nil else {
                self.restoreTask = nil
                return
            }
            self.restoreTask = nil
            guard let restored else { return }
            self.credential = restored
            let name = restored.nickname?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            self.profileName = name.isEmpty ? nil : name
            self.avatarURL = restored.avatarURL
            self.isVIP = restored.isVIP
            self.isLoggedIn = true
            self.sessionRevision &+= 1
            Task { @MainActor [weak self] in
                await self?.refreshProfile()
            }
        }
    }

    private func awaitRestore() async {
        if let restoreTask { await restoreTask.value }
    }

    /// The restored credential, waiting for the launch restore
    /// if it is still in flight.
    func restoredCredential() async -> QishuiCredential? {
        await awaitRestore()
        return credential
    }

    func apply(credential: QishuiCredential, profile: QishuiProfile) {
        var updated = credential
        updated.userId = profile.id
        updated.nickname = profile.nickname
        updated.avatarURL = profile.avatarURL
        updated.isVIP = profile.isVIP
        self.credential = updated
        profileName = profile.nickname.isEmpty ? "汽水音乐用户" : profile.nickname
        avatarURL = profile.avatarURL
        isVIP = profile.isVIP
        follows = profile.follows
        fans = profile.fans
        isLoggedIn = true
        persist(updated)
        sessionRevision &+= 1
    }

    /// Single-flight, shared by the launch restore and the
    /// profile page.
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
        guard credential != nil else { return }
        do {
            // refresh() 内部会把最新的昵称/VIP 状态写回本 store。
            _ = try await QishuiAuthService.shared.refresh()
        } catch let error as QishuiError where error.kind == .authRequired {
            // 服务端明确说登录失效才清凭证；网络/签名服务故障保留登录态，
            // 否则用户会莫名其妙退登录、VIP 歌也只能听 30 秒。
            signOut()
        } catch {
            // 网络失败 / 签名服务挂掉：cookie 大概率还是对的，不要动凭证。
            DiagnosticLogStore.shared.append(
                level: .warning, category: "汽水登录",
                message: "刷新个人信息失败（保留现有登录态）",
                detail: error.localizedDescription
            )
        }
    }

    func signOut() {
        credential = nil
        profileName = nil
        avatarURL = nil
        isVIP = false
        follows = nil
        fans = nil
        isLoggedIn = false
        ProviderSessionSupport.deleteCookie(service: keychainService)
        sessionRevision &+= 1
    }

    private static func decodePersisted(service: String) -> QishuiCredential? {
        guard let raw = ProviderSessionSupport.readCookie(service: service),
              let data = raw.data(using: .utf8),
              let stored = try? JSONDecoder().decode(QishuiCredential.self, from: data),
              stored.isValid else {
            return nil
        }
        return stored
    }

    private func persist(_ credential: QishuiCredential) {
        guard let data = try? JSONEncoder().encode(credential),
              let json = String(data: data, encoding: .utf8) else { return }
        try? ProviderSessionSupport.writeCookie(json, service: keychainService)
    }
}

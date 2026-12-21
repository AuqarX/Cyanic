import Foundation
import Observation
import Combine

/// Account state used for optional metadata synchronisation.
///
/// This store never supplies an audio URL. Online playback on iOS remains
/// exclusively the responsibility of the selected LX User API source. The
/// account is only used for profile data, daily recommendations, play records,
/// and listening-duration synchronisation.
///
/// Plugin stage 4: this store is the NetEase account facade and
/// the plugin is its only supplier. `profile` / `likedTrackIDs` /
/// `userPlaylists` / `likedAlbums` / `likedArtists` and the VIP
/// state are fed by the NetEase plugin (`sessionProfile` /
/// `profileStatistics` / `membership` / `userPlaylists` /
/// `likedSongs` / `savedAlbums` / `followedArtists`); with no
/// enabled plugin the facade presents the signed-out state and
/// never falls back to a built-in read. The plugin is looked up
/// fresh on every entry point, and plugin platform changes
/// refresh the facade. Credential derivation and write-back
/// stay with `PluginAccountBridge`; this store only consumes
/// the plugin session it restores.
@MainActor
@Observable
final class AccountStore {
    static let shared = AccountStore()

    var profile: UserProfile?
    var likedTrackIDs: Set<Int> = []
    /// True once the official liked-IDs fetch has succeeded at
    /// least once this session; distinguishes "likes nothing"
    /// from "not loaded yet" for index reconciliation.
    @ObservationIgnored private(set) var likedIDsLoaded = false
    /// 红心 ID 落地等待者（fix181）：资料先行恢复下
    /// bootstrap 在资料落地即返回、资料库在后台续拉，
    /// 依赖红心 ID 的冷启动消费者（喜爱推荐种子）须
    /// 等资料库真正落地再判定「无红心」，不得把
    /// 「还没拉到」当「没有」。等待在拉取成功（true）
    /// 或本轮拉取结束未成功（false：失败/限流/登出/
    /// 无会话）时恢复，调用方据此走重试而非合法清零。
    @ObservationIgnored private var likedIDsWaiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []

    /// 等红心 ID 本会话首次拉取落定；已落地立即返回
    /// true。返回 false 表示本轮拉取未成功落地，
    /// likedTrackIDs 仍不可作「无红心」判据。有界
    /// 等待：插件队列异常卡死时超时按未落地恢复，
    /// 调用方走重试链，不无限占位。注册时若无在途
    /// 拉取则主动起一轮（fix181 复核必挂 1）：冷
    /// 启动拉取可能在等待者注册前已快速失败，只
    /// 挂等待不拉取会等满超时且重试永远拉不到。
    /// 超时只恢复自己的等待者（必挂 2），不误伤
    /// 后续注册的新等待者。
    func awaitLikedIDsLoaded(timeout: Duration = .seconds(25)) async -> Bool {
        if likedIDsLoaded { return true }
        if libraryRefreshTask == nil {
            Task { @MainActor [weak self] in
                await self?.refreshLibrary(force: true)
            }
        }
        let waiterID = UUID()
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: timeout)
            guard let self else { return }
            self.resumeLikedIDsWaiter(id: waiterID, loaded: self.likedIDsLoaded)
        }
        return await withCheckedContinuation { continuation in
            likedIDsWaiters.append((id: waiterID, continuation: continuation))
        }
    }

    private func resumeLikedIDsWaiters(loaded: Bool) {
        let waiters = likedIDsWaiters
        likedIDsWaiters = []
        for waiter in waiters { waiter.continuation.resume(returning: loaded) }
    }

    private func resumeLikedIDsWaiter(id: UUID, loaded: Bool) {
        guard let index = likedIDsWaiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = likedIDsWaiters.remove(at: index)
        waiter.continuation.resume(returning: loaded)
    }
    var userPlaylists: [PlaylistSummary] = []
    var likedAlbums: [AlbumSummary] = []
    var likedArtists: [ArtistSummary] = []
    var isBootstrapped = false
    private(set) var isSyncingPlaylists = false
    private(set) var lastPlaylistSyncAt: Date?
    private(set) var lastPlaylistSyncError: String?

    struct PlaylistSyncReport: Equatable {
        let inserted: Int
        let updated: Int
        let unchanged: Int
        let failed: [String]

        var changedCount: Int { inserted + updated }
    }

    /// The enabled NetEase plugin, looked up fresh on every use.
    var pluginPlatform: ScriptPlatform? { PluginManager.shared.platform(for: .netease) }

    /// Signed in means the plugin holds a session. A credential
    /// still sitting in the jar without a plugin session is not
    /// a login (stage 4: no built-in path could serve it); the
    /// bridge restores it into a session when the plugin arrives.
    var isLoggedIn: Bool { pluginPlatform?.hasSession ?? false }
    /// Kept for the account-section gates that read it; in the
    /// plugin-only world it names the same fact as `isLoggedIn`.
    var hasAuthCookie: Bool { pluginPlatform?.hasSession ?? false }
    /// Profile `vipType`, raised to a VIP value when the membership endpoint says it is active
    /// (the profile field is 0 for some SVIP accounts, which blocked VIP songs).
    var vipType: Int {
        max(profile?.vipType ?? 0, (pluginMembership?.isMember ?? false) ? 11 : 0)
    }
    var vipStatusKnown: Bool { profile != nil }
    private(set) var pluginMembership: PluginMembershipInfo?
    /// Official membership level （壹…柒 as 1…7) and the
    /// official per-level badge image, from the host
    /// badge read (fix173); nil until it answers.
    private(set) var membershipLevel: Int?
    private(set) var membershipIconURL: String?
    var hasActiveVIP: Bool {
        (profile?.hasActiveVIP ?? false) || (pluginMembership?.isMember ?? false)
    }
    /// Plugin membership name (e.g. "黑胶 SVIP") when active,
    /// "会员" as the generic label, nil otherwise.
    var vipLabel: String? {
        if let membership = pluginMembership, membership.isMember == true, !membership.name.isEmpty {
            return membership.name
        }
        return hasActiveVIP ? "会员" : nil
    }

    var likedSongsPlaylist: PlaylistSummary? {
        userPlaylists.first(where: \.isLikedSongsList) ?? userPlaylists.first
    }

    var createdPlaylists: [PlaylistSummary] {
        guard let uid = profile?.userId else { return [] }
        return userPlaylists.filter { $0.creator?.userId == uid && !$0.isLikedSongsList }
    }

    var subscribedPlaylists: [PlaylistSummary] {
        guard let uid = profile?.userId else { return [] }
        return userPlaylists.filter { $0.creator?.userId != uid }
    }

    @ObservationIgnored private var pluginCancellables: Set<AnyCancellable> = []

    private init() {
        observePluginPlatformChanges()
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
    /// refresh the account; the account bridge calls
    /// `handlePluginAccountChange` when the signed-in account
    /// itself changes under the same plugin.
    func handlePluginPlatformChange() async {
        let fingerprint = pluginPlatform.map { "plugin:\($0.sessionFingerprint ?? "nosession")" } ?? "noplugin"
        guard fingerprint != lastPluginFingerprint else { return }
        lastPluginFingerprint = fingerprint
        pluginMembership = nil
        membershipLevel = nil
        membershipIconURL = nil
        await bootstrap()
    }

    func handlePluginAccountChange() async {
        // 让出一拍（build-164 崩溃修复）：插件状态变更的门面
        // 写不得落在 SwiftUI 视图更新同一轮内。
        await Task.yield()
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

    private func logPluginFailure(_ operation: String, _ error: Error) {
        // An unregistered capability is not a read failure:
        // the feature simply does not exist under this plugin
        // (info line only, previous values stay).
        if let platformError = error as? PluginPlatformError,
           case .unsupported = platformError {
            DiagnosticLogStore.shared.append(
                level: .info, category: "插件",
                message: "网易云插件未声明该能力",
                detail: "operation=\(operation) error=\(error.localizedDescription)",
                runCategory: .source)
            return
        }
        DiagnosticLogStore.shared.append(
            level: .warning, category: "插件",
            message: "网易云插件读取失败",
            detail: "operation=\(operation) error=\(error.localizedDescription)",
            runCategory: .source)
    }

    /// Membership is fetched after the profile; make sure it is known before premium tiers are
    /// requested or probed, otherwise a VIP account is treated as free and only sees basic tiers.
    func ensureVIPInfo() async {
        guard let plugin = pluginPlatform, plugin.hasSession, pluginMembership == nil else { return }
        pluginMembership = try? await plugin.membership(of: pluginSavedAccount(plugin))
        await refreshMembershipBadge()
    }

    /// Host badge-level read (fix173): fills the level
    /// suffix the plugin membership name cannot carry.
    /// Runs once per account; failures leave the generic
    /// tier badge in place.
    func refreshMembershipBadge() async {
        guard membershipLevel == nil, membershipIconURL == nil,
              let uid = profile?.userId, uid > 0 else { return }
        if let reading = await NeteaseMembershipBadgeReader.read(userID: uid) {
            membershipLevel = reading.level
            membershipIconURL = reading.iconURL
        }
    }

    /// In-flight bootstrap, shared by every caller: the launch
    /// coordinator and the scene-active handler used to start
    /// two overlapping bootstraps (profile + VIP + library
    /// fetched twice) because `profile` stays nil until the
    /// first one lands.
    @ObservationIgnored private var bootstrapTask: Task<Void, Never>?

    /// 最近一次 bootstrap 落地时刻与当时的供应方指纹
    /// （fix166）：登录采纳链上 refreshFacade / 回写 /
    /// handlePluginAccountChange 会在数秒内连调 bootstrap，
    /// 单飞只合并进行中的那次，顺序到达的后几次每次都
    /// 重跑 refreshLibrary(force:) 把账号打到「操作频繁」
    /// （build-165 日志 02:00:30–35 歌单列表发布 ×4）。
    /// 同指纹且资料已落地时 8 秒内直接复用；换号/换
    /// 供应方指纹变化，不合并。
    @ObservationIgnored private var lastBootstrapCompletedAt: Date?
    @ObservationIgnored private var lastBootstrapFingerprint: String?

    private var currentBootstrapFingerprint: String {
        pluginPlatform.map { "plugin:\($0.sessionFingerprint ?? "nosession")" }
            ?? "noplugin"
    }

    /// Called at launch and after login succeeds.
    func bootstrap() async {
        if let bootstrapTask {
            await bootstrapTask.value
            return
        }
        if profile != nil,
           let completedAt = lastBootstrapCompletedAt,
           Date().timeIntervalSince(completedAt) < 8,
           lastBootstrapFingerprint == currentBootstrapFingerprint {
            return
        }
        let task = Task { await performBootstrap() }
        bootstrapTask = task
        await task.value
        bootstrapTask = nil
    }

    private func performBootstrap() async {
        defer {
            isBootstrapped = true
            lastBootstrapCompletedAt = Date()
            lastBootstrapFingerprint = currentBootstrapFingerprint
        }
        guard let plugin = pluginPlatform else {
            profile = nil
            pluginMembership = nil
        membershipLevel = nil
        membershipIconURL = nil
            ListeningSyncStore.shared.markSignedOut()
            resumeLikedIDsWaiters(loaded: false)
            return
        }
        await performBootstrapPlugin(plugin)
    }

    /// Plugin bootstrap.
    ///
    /// Profile-first (fix168): the restored session profile
    /// lands synchronously, so account recovery completes as
    /// soon as the login state is known; the profile
    /// refresh, the statistics enrichment, the library
    /// refresh and the membership read then run behind it
    /// instead of serially gating the cold-start account
    /// segment (1.1–1.5s on build-166). The library still
    /// refreshes immediately — it just publishes when it
    /// lands, as it already did.
    ///
    /// A session whose profile cannot be produced yet keeps
    /// its credentials and its signed-in state (`isLoggedIn`
    /// follows `hasSession`); the profile is retried by the
    /// next bootstrap / `refreshForOpen` instead of signing
    /// the account out.
    private func performBootstrapPlugin(_ plugin: ScriptPlatform) async {
        guard plugin.hasSession else {
            profile = nil
            pluginMembership = nil
        membershipLevel = nil
        membershipIconURL = nil
            ListeningSyncStore.shared.markSignedOut()
            resumeLikedIDsWaiters(loaded: false)
            return
        }
        // 换号/换供应方（fix181）：旧账号的红心落地
        // 标记不得沿用，新账号资料库落地前等待者
        // 继续等新一轮拉取。
        if let lastBootstrapFingerprint,
           lastBootstrapFingerprint != currentBootstrapFingerprint {
            likedIDsLoaded = false
        }
        profile = plugin.sessionProfile
        if profile == nil {
            _ = await plugin.refreshSessionProfile()
            profile = plugin.sessionProfile
        }
        guard let profile else {
            DiagnosticLogStore.shared.append(
                level: .warning, category: "插件",
                message: "网易云插件会话无资料",
                detail: "operation=bootstrap",
                runCategory: .source)
            pluginMembership = nil
        membershipLevel = nil
        membershipIconURL = nil
            resumeLikedIDsWaiters(loaded: false)
            return
        }
        let account = pluginSavedAccount(plugin)
        let fingerprint = currentBootstrapFingerprint
        let uid = profile.userId
        Task { @MainActor [weak self] in
            guard let self else { return }
            // Generation guard (fix168 review): an account
            // switch or sign-out during the background work
            // must not let this task write the old account's
            // results back over the new state.
            // A closure, not a nested function: nested
            // functions do not inherit the enclosing
            // @MainActor isolation (fix168b first-compile
            // error), closures do.
            let isCurrent: @MainActor () -> Bool = {
                self.currentBootstrapFingerprint == fingerprint
                    && self.profile?.userId == uid
            }
            async let membership = try? plugin.membership(of: account)
            async let library: Void = self.refreshLibrary(force: true)
            _ = await plugin.refreshSessionProfile()
            let enriched = await plugin.enrichedSessionProfile()
            if isCurrent(), let enriched {
                self.profile = enriched
            }
            await library
            guard isCurrent() else { return }
            self.pluginMembership = await membership
            // fix212: the badge-level read must ride the
            // bootstrap landing — ensureVIPInfo() is
            // guarded on pluginMembership == nil, so once
            // this task sets it, nothing else ever asked
            // for the level and the account card kept the
            // generic tier badge.
            guard isCurrent() else { return }
            await self.refreshMembershipBadge()
            // Listening-record readback stays staggered
            // behind the library landing (fix166 intent).
            self.scheduleListeningSyncRefresh(uid: uid)
        }
    }

    /// 听歌记录远端回读错峰（fix166）：登录后批量拉取
    /// 串行化的一环——资料库落地后再延 3 秒拉远端
    /// 记录，不与 refreshLibrary / 收藏重建同秒并发。
    /// 回读是只读对账，延迟不影响 NCBL 上报通道。
    @ObservationIgnored private var listeningSyncTask: Task<Void, Never>?

    private func scheduleListeningSyncRefresh(uid: Int) {
        listeningSyncTask?.cancel()
        listeningSyncTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            self?.listeningSyncTask = nil
            await ListeningSyncStore.shared.refreshRemoteRecords(uid: uid)
        }
    }

    /// In-flight library refresh, shared by every caller. The 「我的」
    /// page alone used to trigger two or three overlapping refreshes
    /// (profile header, playlist section, account page), each paying
    /// the full request + mirror-sync cost.
    @ObservationIgnored private var libraryRefreshTask: Task<Void, Never>?

    /// Refresh pacing (plugin-arrival storms): repeated
    /// platform arrivals used to chain full library refreshes
    /// back to back until NetEase rate-limited the account
    /// （操作频繁）. A refresh that just landed satisfies
    /// callers for a short window, and a rate-limit answer
    /// opens a cooldown with one trailing retry instead of
    /// hammering the plugin path.
    @ObservationIgnored private var lastLibraryRefreshAt: Date?
    @ObservationIgnored private var libraryRateLimitUntil: Date?

    /// 资料库刷新是否处于限流冷却（复核 S-c）：冷却内
    /// likedTrackIDs 为旧数据，调用方不得当作新鲜回读。
    var isLibraryRateLimited: Bool {
        guard let until = libraryRateLimitUntil else { return false }
        return Date() < until
    }

    /// 限流冷却剩余秒数（fix166）：推荐页下拉刷新与
    /// 收藏重建据此给「稍后再试」提示并排定冷却后
    /// 的静默重试，不在冷却内继续打服务端。
    var libraryRateLimitRemaining: TimeInterval {
        guard let until = libraryRateLimitUntil else { return 0 }
        return max(0, until.timeIntervalSinceNow)
    }

    @ObservationIgnored private var libraryTrailingTask: Task<Void, Never>?
    private static let libraryRefreshMinInterval: TimeInterval = 10
    private static let libraryRateLimitCooldown: TimeInterval = 60

    /// `force` bypasses the min-interval coalescing (write
    /// verification reads must observe post-write state) but
    /// never the rate-limit cooldown.
    func refreshLibrary(force: Bool = false) async {
        if let inFlight = libraryRefreshTask {
            await inFlight.value
            // 单飞完成窗口补恢复（fix181 复核必挂 1）：
            // 在途任务可能在等待者注册前已走完恢复
            // 点，汇合返回前按当前落地状态再恢复一次。
            resumeLikedIDsWaiters(loaded: likedIDsLoaded)
            return
        }
        if let until = libraryRateLimitUntil, Date() < until {
            scheduleLibraryTrailingRefresh(at: until)
            resumeLikedIDsWaiters(loaded: likedIDsLoaded)
            return
        }
        if !force, let last = lastLibraryRefreshAt,
           Date().timeIntervalSince(last) < Self.libraryRefreshMinInterval {
            resumeLikedIDsWaiters(loaded: likedIDsLoaded)
            return
        }
        // force 的 2 秒硬下限（fix166）：登录采纳链上
        // 多次 force 顺序到达时折叠成一次真实拉取；
        // 刚成功落地过的刷新在 2 秒内可复用，写后回读
        // 的写入往返本身超过该窗口，不受影响。
        if force, likedIDsLoaded, let last = lastLibraryRefreshAt,
           Date().timeIntervalSince(last) < 2 {
            return
        }
        let task = Task { await performRefreshLibrary() }
        libraryRefreshTask = task
        await task.value
        libraryRefreshTask = nil
    }

    private func scheduleLibraryTrailingRefresh(at date: Date) {
        guard libraryTrailingTask == nil else { return }
        libraryTrailingTask = Task { @MainActor [weak self] in
            let delay = max(0, date.timeIntervalSinceNow)
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled else { return }
            self.libraryTrailingTask = nil
            self.libraryRateLimitUntil = nil
            await self.refreshLibrary()
        }
    }

    private static func isRateLimitError(_ error: Error) -> Bool {
        let text = error.localizedDescription.lowercased()
        return text.contains("操作频繁") || text.contains("过于频繁")
            || text.contains("请求频繁") || text.contains("too many requests")
            || text.contains("rate limit") || text.contains("frequency")
            || text.contains("429")
    }

    private func performRefreshLibrary() async {
        guard let plugin = pluginPlatform else {
            resumeLikedIDsWaiters(loaded: false)
            return
        }
        await performRefreshLibraryPlugin(plugin)
    }

    /// 按 id 去重保首现（build-165 崩溃修复）：插件歌单
    /// 列表直赋进 List，重复 id 会让 diffable 数据源
    /// 撞标识符。
    private static func dedupedPlaylists(_ playlists: [PlaylistSummary]) -> [PlaylistSummary] {
        var seen = Set<Int>()
        return playlists.filter { seen.insert($0.id).inserted }
    }

    /// Plugin library refresh: playlists and liked songs from
    /// the plugin, playlists published the moment they land.
    /// A failed read keeps the previous library and surfaces
    /// the retryable sync error; a rate-limit answer opens
    /// the cooldown with one trailing retry.
    private func performRefreshLibraryPlugin(_ plugin: ScriptPlatform) async {
        guard plugin.hasSession, profile != nil else {
            resumeLikedIDsWaiters(loaded: false)
            return
        }
        let started = Date()
        lastPlaylistSyncError = nil
        do {
            async let playlists = plugin.userPlaylists()
            async let liked = plugin.likedSongs()
            let fetchedPlaylists = try await playlists
            userPlaylists = Self.dedupedPlaylists(fetchedPlaylists)
            PlaylistLoadTiming.log(
                category: "我的页分区", message: "网易云歌单列表已发布",
                detail: "歌单数：\(fetchedPlaylists.count) · 网络耗时：\(PlaylistLoadTiming.milliseconds(since: started))ms")
            let fetchedLiked = try await liked
            likedTrackIDs = Set(fetchedLiked.map(\.id))
            likedIDsLoaded = true
            resumeLikedIDsWaiters(loaded: true)
            lastPlaylistSyncAt = .now
            lastLibraryRefreshAt = Date()
            Task { await syncImportedPlaylistCopies() }
        } catch {
            if error is CancellationError {
                resumeLikedIDsWaiters(loaded: false)
                return
            }
            if Self.isRateLimitError(error) {
                // Rate-limited: keep the stale library, open a
                // cooldown, and retry once after it.
                let until = Date().addingTimeInterval(Self.libraryRateLimitCooldown)
                libraryRateLimitUntil = until
                scheduleLibraryTrailingRefresh(at: until)
                DiagnosticLogStore.shared.append(
                    level: .info, category: "插件",
                    message: "网易云刷新被限流，冷却后重试",
                    detail: "operation=refreshLibrary error=\(error.localizedDescription)",
                    runCategory: .network)
                resumeLikedIDsWaiters(loaded: false)
                return
            }
            resumeLikedIDsWaiters(loaded: false)
            logPluginFailure("refreshLibrary", error)
            lastPlaylistSyncError = "云端歌单暂时无法获取，稍后可重试。"
        }
    }

    /// Refresh account-owned cloud playlists when the app comes back to the
    /// foreground. This never imports every remote playlist automatically:
    /// only copies explicitly selected by the user are updated.
    func refreshForOpen(force: Bool = false) async {
        guard hasAuthCookie else {
            profile = nil
            ListeningSyncStore.shared.markSignedOut()
            resumeLikedIDsWaiters(loaded: false)
            return
        }
        if profile == nil {
            await bootstrap()
            return
        }
        guard let plugin = pluginPlatform else {
            resumeLikedIDsWaiters(loaded: false)
            return
        }
        _ = await plugin.refreshSessionProfile()
        if let refreshed = await plugin.enrichedSessionProfile() ?? plugin.sessionProfile {
            profile = refreshed
        }
        await refreshLibrary(force: force)
        if let uid = profile?.userId {
            await ListeningSyncStore.shared.refreshRemoteRecords(uid: uid)
        }
    }

    /// Imports the selected cloud playlists into the app's local playlist
    /// page. The remote provider and ID are stored so later foreground opens
    /// can update the same local copy instead of creating duplicates.
    func importSelectedPlaylists(_ ids: Set<Int>) async -> PlaylistSyncReport {
        guard isLoggedIn else {
            return PlaylistSyncReport(inserted: 0, updated: 0, unchanged: 0,
                                      failed: ["请先登录网易云音乐"])
        }
        let selected = userPlaylists.filter { ids.contains($0.id) }
        return await syncPlaylists(selected, force: true)
    }

    func refreshSublists() async {
        // 限流冷却内不拉专辑/歌手子列表（fix166）：
        // 保留旧子列表，冷却结束后的下一次刷新自然补齐。
        guard !isLibraryRateLimited else { return }
        guard let plugin = pluginPlatform, plugin.hasSession else { return }
        async let albums = pluginSavedAlbums(plugin)
        async let artists = pluginFollowedArtists(plugin)
        likedAlbums = await albums ?? likedAlbums
        likedArtists = await artists ?? likedArtists
    }

    /// Plugin saved albums; a failed read returns nil so the
    /// caller keeps the previous sublist, journaled like every
    /// plugin read.
    private func pluginSavedAlbums(_ plugin: ScriptPlatform) async -> [AlbumSummary]? {
        do {
            return try await plugin.savedAlbums()
        } catch {
            if error is CancellationError { return nil }
            logPluginFailure("savedAlbums", error)
            return nil
        }
    }

    private func pluginFollowedArtists(_ plugin: ScriptPlatform) async -> [ArtistSummary]? {
        do {
            return try await plugin.followedArtists()
        } catch {
            if error is CancellationError { return nil }
            logPluginFailure("followedArtists", error)
            return nil
        }
    }

    func isLiked(_ trackID: Int) -> Bool {
        likedTrackIDs.contains(trackID)
    }

    /// Automatically mirrors newly added NetEase tracks to the account's
    /// official liked-songs playlist. Success is intentionally silent so
    /// adding a track remains a single action without another sync button.
    @discardableResult
    func syncAddedTracksToOfficialPlaylist(
        _ tracks: [Track],
        localPlaylistID: UUID
    ) async -> Int {
        guard isLoggedIn,
              let localPlaylist = LocalPlaylistStore.shared.playlist(id: localPlaylistID),
              let plugin = pluginPlatform else {
            return 0
        }
        return await syncAddedTracksPlugin(plugin, tracks: tracks, localPlaylist: localPlaylist)
    }

    /// Full sync exposed from a playlist's long-press menu.
    func syncLocalPlaylistToOfficialPlaylist(localPlaylistID: UUID) async {
        guard isLoggedIn else {
            FeedbackCenter.shared.show("登录网易云后才能同步官方歌单", kind: .failure)
            return
        }
        guard let localPlaylist = LocalPlaylistStore.shared.playlist(id: localPlaylistID),
              let plugin = pluginPlatform else {
            return
        }
        await syncLocalPlaylistPlugin(plugin, localPlaylist: localPlaylist)
    }

    /// NetEase tracks of a local playlist as plugin-ready
    /// tracks (normalized, NetEase-sourced only).
    private func neteaseTracks(for tracks: [Track]) -> [Track] {
        tracks.compactMap { track in
            let normalized = track.normalizedForLXPlayback()
            let source = (normalized.source ?? normalized.sourceMetadata["source"] ?? "wy").lowercased()
            guard source == "wy" || source == "netease" || source == "163" else { return nil }
            return normalized
        }
    }

    /// Plugin mirror of newly added tracks: into the mirrored
    /// official playlist when the local list has one, otherwise
    /// liked officially one by one (the same official act as
    /// adding to the liked-songs playlist). Write path: a
    /// plugin failure reports and returns 0.
    private func syncAddedTracksPlugin(_ plugin: ScriptPlatform, tracks: [Track],
                                       localPlaylist: LocalPlaylist) async -> Int {
        let candidates = neteaseTracks(for: tracks)
        guard !candidates.isEmpty else { return 0 }
        do {
            if let playlistID = officialPlaylistID(for: localPlaylist),
               localPlaylist.remoteSource == "netease" {
                for chunkStart in stride(from: 0, to: candidates.count, by: 100) {
                    let chunk = Array(candidates.dropFirst(chunkStart).prefix(100))
                    try await plugin.updatePlaylistTracks(id: playlistID, tracks: chunk, adding: true)
                }
            } else {
                for track in candidates {
                    try await plugin.setLiked(track, liked: true)
                }
            }
            return candidates.count
        } catch {
            FeedbackCenter.shared.show("本地已保存，网易云官方歌单同步失败", kind: .failure)
            return 0
        }
    }

    /// Plugin full sync of a local playlist: update the mirrored
    /// official playlist, or create a same-name official playlist
    /// first when the local list has no official counterpart yet
    /// and stamp the remote identity back onto the local copy.
    private func syncLocalPlaylistPlugin(_ plugin: ScriptPlatform, localPlaylist: LocalPlaylist) async {
        let candidates = neteaseTracks(for: localPlaylist.tracks)
        guard !candidates.isEmpty else {
            FeedbackCenter.shared.show("当前歌单没有可同步的网易云歌曲", kind: .failure)
            return
        }
        do {
            var playlistID = officialPlaylistID(for: localPlaylist)
            if localPlaylist.remoteSource != "netease" || playlistID == nil {
                let created = try await plugin.createPlaylist(name: localPlaylist.name, isPrivate: false)
                playlistID = created.id
                stampRemotePlaylist(localPlaylistID: localPlaylist.id, remoteID: created.id)
            }
            guard let playlistID else {
                FeedbackCenter.shared.show("网易云官方歌单暂时无法获取", kind: .failure)
                return
            }
            for chunkStart in stride(from: 0, to: candidates.count, by: 100) {
                let chunk = Array(candidates.dropFirst(chunkStart).prefix(100))
                try await plugin.updatePlaylistTracks(id: playlistID, tracks: chunk, adding: true)
            }
            FeedbackCenter.shared.show("已同步 \(candidates.count) 首歌曲到网易云官方歌单", kind: .success)
        } catch {
            FeedbackCenter.shared.show("官方歌单同步失败，歌曲仍保存在本地", kind: .failure)
        }
    }

    private func stampRemotePlaylist(localPlaylistID: UUID, remoteID: Int) {
        LocalPlaylistStore.shared.ensureLoaded()
        var playlists = LocalPlaylistStore.shared.playlists
        guard let index = playlists.firstIndex(where: { $0.id == localPlaylistID }) else { return }
        playlists[index].remoteSource = "netease"
        playlists[index].remotePlaylistID = String(remoteID)
        LocalPlaylistStore.shared.replacePlaylists(playlists)
    }

    private func officialPlaylistID(for localPlaylist: LocalPlaylist) -> Int? {
        if localPlaylist.remoteSource == "netease",
           let remoteID = localPlaylist.remotePlaylistID,
           let playlistID = Int(remoteID) {
            return playlistID
        }
        return userPlaylists.first(where: \.isLikedSongsList)?.id
    }

    func logout() async {
        // Logout always goes through the account bridge: plugin
        // revoke/clear plus clearing the credential jar, so a
        // later plugin arrival cannot resurrect the signed-out
        // account. The bridge clears the jar even with no
        // plugin platform present.
        await PluginAccountBridge.logout(provider: .netease)
        profile = nil
        likedTrackIDs = []
        likedIDsLoaded = false
        resumeLikedIDsWaiters(loaded: false)
        userPlaylists = []
        likedAlbums = []
        likedArtists = []
        pluginMembership = nil
        membershipLevel = nil
        membershipIconURL = nil
        isBootstrapped = true
        ListeningSyncStore.shared.markSignedOut()
    }

    private func syncImportedPlaylistCopies() async {
        // The local library decodes off the main actor at launch;
        // finish it before reading so a still-decoding library is
        // not mistaken for "no mirrored playlists".
        LocalPlaylistStore.shared.ensureLoaded()
        let mirrored = LocalPlaylistStore.shared.playlists.filter {
            $0.remoteSource == "netease" && $0.remotePlaylistID != nil
        }
        guard !mirrored.isEmpty else { return }

        let candidates = mirrored.compactMap { local -> PlaylistSummary? in
            guard let rawID = local.remotePlaylistID, let id = Int(rawID) else { return nil }
            return userPlaylists.first { $0.id == id }
        }
        guard !candidates.isEmpty else { return }
        _ = await syncPlaylists(candidates, force: false)
    }

    private func syncPlaylists(
        _ candidates: [PlaylistSummary],
        force: Bool
    ) async -> PlaylistSyncReport {
        LocalPlaylistStore.shared.ensureLoaded()
        guard !candidates.isEmpty else {
            lastPlaylistSyncAt = .now
            return PlaylistSyncReport(inserted: 0, updated: 0, unchanged: 0, failed: [])
        }

        isSyncingPlaylists = true
        lastPlaylistSyncError = nil
        defer {
            isSyncingPlaylists = false
            lastPlaylistSyncAt = .now
        }

        var inserted = 0
        var updated = 0
        var unchanged = 0
        var failed: [String] = []

        // Fetch phase runs bounded-parallel; the upserts below still
        // apply in candidate order so counts and failure names keep
        // their previous deterministic ordering.
        let toFetch = candidates.filter { summary in
            if !force,
               let local = LocalPlaylistStore.shared.playlists.first(where: {
                   $0.remoteSource == "netease"
                       && $0.remotePlaylistID == String(summary.id)
               }),
               summary.updateTime > 0,
               local.remoteRevision == summary.updateTime {
                return false
            }
            return true
        }
        unchanged += candidates.count - toFetch.count

        struct FetchOutcome: Sendable {
            let tracks: [Track]?
            let failed: Bool
        }
        let outcomes = await PlaylistLoadConcurrency.map(
            toFetch.map(\.id), maxConcurrent: 3
        ) { playlistID in
            do {
                return FetchOutcome(tracks: try await Self.fetchAllTracks(for: playlistID),
                                    failed: false)
            } catch {
                return FetchOutcome(tracks: nil, failed: true)
            }
        }

        for (summary, outcome) in zip(toFetch, outcomes) {
            guard !outcome.failed, let tracks = outcome.tracks else {
                failed.append(summary.name)
                continue
            }
            guard !tracks.isEmpty else {
                failed.append("\(summary.name)：没有可同步的歌曲")
                continue
            }
            let result = LocalPlaylistStore.shared.upsertRemotePlaylist(
                source: "netease",
                remoteID: summary.id,
                name: summary.name,
                coverURL: summary.coverURL,
                sourceName: "网易云",
                revision: summary.updateTime > 0 ? summary.updateTime : summary.trackCount,
                tracks: tracks
            )
            if result.inserted { inserted += 1 }
            else if result.changed { updated += 1 }
            else { unchanged += 1 }
        }

        if !failed.isEmpty {
            lastPlaylistSyncError = "部分歌单暂时无法同步"
        }
        return PlaylistSyncReport(
            inserted: inserted,
            updated: updated,
            unchanged: unchanged,
            failed: failed
        )
    }

    /// Full track list for one playlist, in official order.
    /// Routed through the catalogue funnel, whose NetEase leg
    /// is served by the plugin.
    private static func fetchAllTracks(for playlistID: Int) async throws -> [Track] {
        let tracks = try await LXCatalogService.fullPlaylistTracks(source: .wy, id: String(playlistID))
        return tracks.map { $0.normalizedForLXPlayback() }
    }
}

/// Local, credential-free mirror of the listening sync state shown on the
/// account page.
@MainActor
@Observable
final class ListeningSyncStore {
    static let shared = ListeningSyncStore()

    private(set) var syncedSeconds: Int
    private(set) var syncedTrackCount: Int
    private(set) var lastSyncedAt: Date?
    private(set) var lastSyncSucceeded: Bool?
    private(set) var recentTracks: [Track] = []
    private(set) var remotePlayCount = 0
    private(set) var remoteRecordsError: String?
    private(set) var isAuthenticated = false

    private init() {
        let defaults = UserDefaults.standard
        syncedSeconds = defaults.integer(forKey: "account.sync.syncedSeconds")
        syncedTrackCount = defaults.integer(forKey: "account.sync.syncedTrackCount")
        lastSyncedAt = defaults.object(forKey: "account.sync.lastSyncedAt") as? Date
        lastSyncSucceeded = defaults.object(forKey: "account.sync.lastSyncSucceeded") as? Bool
    }

    func markSignedOut() {
        isAuthenticated = false
        lastSyncSucceeded = nil
        recentTracks = []
        remotePlayCount = 0
        remoteRecordsError = nil
    }

    func markAuthenticated() {
        isAuthenticated = true
    }

    /// Reads the actual NetEase recent-play list through the
    /// plugin's weekly play ranking. A read failure must not
    /// erase a successfully submitted local listening interval.
    ///
    /// `uid` is a generation guard only (the plugin reads its
    /// own active account): a readback requested for an account
    /// that is no longer signed in lands nothing, so an account
    /// switch cannot mix one account's records into another's.
    func refreshRemoteRecords(uid: Int) async {
        guard AccountStore.shared.isLoggedIn,
              let plugin = AccountStore.shared.pluginPlatform else {
            markSignedOut()
            return
        }
        guard AccountStore.shared.profile?.userId == uid else { return }
        markAuthenticated()
        do {
            let records = try await plugin.playRanking(userID: plugin.activeUserID, week: true)
            guard AccountStore.shared.profile?.userId == uid else { return }
            recentTracks = records.map { $0.song.normalizedForLXPlayback() }
            remotePlayCount = records.reduce(0) { $0 + max(0, $1.playCount) }
            remoteRecordsError = nil
        } catch is CancellationError {
            return
        } catch {
            if let platformError = error as? PluginPlatformError,
               case .unsupported = platformError {
                DiagnosticLogStore.shared.append(
                    level: .info, category: "插件",
                    message: "网易云插件未声明该能力",
                    detail: "operation=playRanking error=\(error.localizedDescription)",
                    runCategory: .source)
                remoteRecordsError = "插件未提供听歌排行"
            } else {
                DiagnosticLogStore.shared.append(
                    level: .warning, category: "插件",
                    message: "网易云插件读取失败",
                    detail: "operation=playRanking error=\(error.localizedDescription)",
                    runCategory: .source)
                remoteRecordsError = error.localizedDescription
            }
        }
    }

    /// Applies weekly-ranking records fetched by the
    /// NCBL readback (fix223 B2 merge): the readback
    /// and `refreshRemoteRecords` read the same
    /// plugin weekly ranking, so one fetch now serves
    /// both — the readback checks membership for
    /// confirmation and hands the records here for
    /// the account page instead of a second fetch.
    /// Same uid generation guard as
    /// `refreshRemoteRecords`: records fetched for an
    /// account no longer signed in land nothing.
    /// Returns false when the guard rejected them.
    @discardableResult
    func applyRemoteRecords(_ records: [PlayRecordItem], uid: Int) -> Bool {
        guard AccountStore.shared.isLoggedIn,
              AccountStore.shared.profile?.userId == uid else { return false }
        markAuthenticated()
        recentTracks = records.map { $0.song.normalizedForLXPlayback() }
        remotePlayCount = records.reduce(0) { $0 + max(0, $1.playCount) }
        remoteRecordsError = nil
        return true
    }

    func record(seconds: Int) {
        guard seconds > 0 else { return }
        guard AccountStore.shared.isLoggedIn else {
            markSignedOut()
            return
        }
        markAuthenticated()
        syncedSeconds += seconds
        syncedTrackCount += 1
        lastSyncedAt = .now
        lastSyncSucceeded = true
        let defaults = UserDefaults.standard
        defaults.set(syncedSeconds, forKey: "account.sync.syncedSeconds")
        defaults.set(syncedTrackCount, forKey: "account.sync.syncedTrackCount")
        defaults.set(lastSyncedAt, forKey: "account.sync.lastSyncedAt")
        defaults.set(true, forKey: "account.sync.lastSyncSucceeded")
    }

    /// Keeps a failed server submission out of the local aggregate. This is
    /// intentionally separate from `record`: the UI must not claim that a
    /// listening interval was synced when NetEase rejected or never received
    /// the NCBL report.
    func recordFailure() {
        guard AccountStore.shared.isLoggedIn else {
            markSignedOut()
            return
        }
        markAuthenticated()
        lastSyncSucceeded = false
        UserDefaults.standard.set(false, forKey: "account.sync.lastSyncSucceeded")
    }

    var statusText: String {
        switch lastSyncSucceeded {
        case true: return "上报已接收"
        case false: return "同步失败"
        case nil: return "待同步"
        }
    }

    var platformStatusText: String {
        guard isAuthenticated else { return "网易云音乐 · 未登录" }
        if remoteRecordsError != nil {
            return "网易云音乐 · 读取失败"
        }
        switch lastSyncSucceeded {
        case true: return "网易云音乐 · 上报已接收"
        case false: return "网易云音乐 · 同步失败"
        case nil: return "网易云音乐 · 等待同步"
        }
    }

    var formattedDuration: String {
        let hours = syncedSeconds / 3600
        let minutes = (syncedSeconds % 3600) / 60
        if hours > 0 { return "\(hours)小时 \(minutes)分钟" }
        return "\(max(minutes, 1))分钟"
    }
}


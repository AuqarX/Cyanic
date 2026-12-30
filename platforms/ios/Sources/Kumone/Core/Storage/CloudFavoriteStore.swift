import Foundation
import Observation
import Combine

/// 云端收藏索引：把各音乐平台账号里的歌单（「我喜欢的音乐」+ 自己收藏/创建的歌单）
/// 以及已经同步到本地的平台歌单汇总成一组歌曲 key，供歌曲列表显示红心。
/// 只用于界面标记，不参与播放。
///
/// Plugin stage 4: the official liked list is read exclusively
/// through `OfficialCollectionsService.officialLikedKeys`, which
/// is served by the platform plugin. A plugin platform change
/// (arrive / stop / state switch) rebuilds the index, and a
/// platform that is no longer signed in has its shard stripped
/// so hearts never keep showing a departed account's likes.
@MainActor
@Observable
final class CloudFavoriteStore {
    static let shared = CloudFavoriteStore()

    private(set) var keys: Set<String> = []

    @ObservationIgnored private let storageKey = "moumusic.cloudFavorites.v1"
    @ObservationIgnored private let refreshInterval: TimeInterval = 600
    /// 落盘防抖（build130）：keys 可达万级，原实现
    /// 每次 applyTrack 全量 Array(keys) 写 defaults
    /// （并触发备份观察者）；改为 500ms 合并后
    /// 后台写，内存 keys 始终为会话内事实源。
    @ObservationIgnored private var persistTask: Task<Void, Never>?

    private func persistKeys() {
        persistTask?.cancel()
        let snapshot = Array(keys)
        let key = storageKey
        persistTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, let self else { return }
            self.persistTask = nil
            // 在主线程串行写：UserDefaults.set 本身是
            // 异步落盘的轻调用，串行写保证旧快照不
            // 覆盖新快照（build130 复核 P3-9）。
            UserDefaults.standard.set(snapshot, forKey: key)
        }
    }
    @ObservationIgnored private var lastRefreshAt: Date?

    /// 限流冷却（build-164）：插件到达后的批量读（资料库/
    /// 喜欢列表/收藏）曾同秒并发撞网易云「操作频繁」。
    /// 喜欢列表读到限流错误后该平台冷却 60 秒，冷却内
    /// 批量刷新跳过该平台保留旧分片；写后回读
    /// （refreshPlatform 单读）不受冷却限制。
    @ObservationIgnored private var rateLimitCooldownUntil: [LXCatalogPlatform: Date] = [:]
    @ObservationIgnored private var isRefreshing = false
    /// 本次运行内已成功回读过的平台：星星状态只对这些平台
    /// 把 contains 当官方事实，未回读过的平台状态未知。
    @ObservationIgnored private var loadedPlatforms: Set<LXCatalogPlatform> = []
    @ObservationIgnored private var pluginCancellables: Set<AnyCancellable> = []

    private init() {
        if let saved = UserDefaults.standard.stringArray(forKey: storageKey) {
            // 数据兼容：只保留当前平台的官方镜像分片。已移除
            // 平台的旧分片（平台 rawValue 已不在枚举内）在此
            // 丢弃——官方同步通道已不存在，留着只会让红心
            // 误报；本地收藏在 FavoritesStore，不受影响。
            let kept = Set(saved.filter { key in
                guard let prefix = key.split(separator: "|", maxSplits: 1).first else {
                    return false
                }
                return LXCatalogPlatform(rawValue: String(prefix)) != nil
            })
            keys = kept
            if kept.count != saved.count {
                UserDefaults.standard.set(Array(kept), forKey: storageKey)
            }
        }
        observePluginPlatformChanges()
    }

    /// Plugin arrive / stop / three-state switches rebuild the
    /// index through the (plugin-aware) official entry. The
    /// refresh hops through a task so a session restored inside
    /// the same registration turn is already visible.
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

    /// Rebuild hook for plugin platform / account changes.
    /// Deduplicated by supplier fingerprint so unrelated plugin
    /// registrations and the publishers' initial values do not
    /// rebuild the index; the account bridge calls
    /// `handlePluginAccountChange` when a signed-in account
    /// itself changes under the same plugin.
    private func currentPluginFingerprint() -> String {
        let wy = OfficialCollectionsService.pluginPlatform(.wy)
        let tx = OfficialCollectionsService.pluginPlatform(.tx)
        let qs = OfficialCollectionsService.pluginPlatform(.qs)
        return "wy:\(wy?.sessionFingerprint ?? "none")|tx:\(tx?.sessionFingerprint ?? "none")|qs:\(qs?.sessionFingerprint ?? "none")"
    }

    /// Strips the official-mirror shard of every platform that
    /// is no longer signed in (logout / plugin departure):
    /// keeping it would leave hearts lit for an account that
    /// is gone. Local favorites (`FavoritesStore`) are a
    /// separate store and stay untouched.
    private func stripSignedOutShards() {
        let signedOut = [LXCatalogPlatform.wy, .tx, .qs].filter {
            !OfficialCollectionsService.isLoggedIn($0)
        }
        guard !signedOut.isEmpty else { return }
        for platform in signedOut { loadedPlatforms.remove(platform) }
        let stripped = keys.filter { key in
            !signedOut.contains { key.hasPrefix("\($0.rawValue)|") }
        }
        guard stripped.count != keys.count else { return }
        keys = stripped
        persistKeys()
    }

    func handlePluginPlatformChange() async {
        let fingerprint = currentPluginFingerprint()
        guard fingerprint != lastPluginFingerprint else { return }
        lastPluginFingerprint = fingerprint
        loadedPlatforms.remove(.wy)
        loadedPlatforms.remove(.tx)
        loadedPlatforms.remove(.qs)
        stripSignedOutShards()
        await refreshIfNeeded(force: true)
    }

    func handlePluginAccountChange() async {
        await Task.yield()
        // 指纹未变时不重建（fix166）：同一次登录会连发
        // signedIn 与 platformArrived 两次失效，旧实现
        // 无条件清指纹导致收藏全量重读两遍，与资料库
        // 刷新同秒叠加撞限流。换号/换会话时指纹必变，
        // 重建照常。
        guard currentPluginFingerprint() != lastPluginFingerprint else { return }
        lastPluginFingerprint = nil
        await handlePluginPlatformChange()
    }

    func contains(_ track: Track) -> Bool {
        let key = Self.key(for: track)
        if keys.contains(key) { return true }
        // QQ 某些读路线只回数字 songId：以数字 ID 兜底匹配。
        if key.hasPrefix("tx|") {
            let numeric = track.sourceMetadata["id"] ?? (track.id > 0 ? String(track.id) : "")
            if !numeric.isEmpty, keys.contains("tx|id:\(numeric)") { return true }
        }
        return false
    }

    /// 显示口径的官方镜像命中：待删意图优先，官方列表
    /// 暂时还在也不许把红心顶回来。contains 本身保持
    /// 官方事实口径（写后回读验证用）。
    func displayContains(_ track: Track) -> Bool {
        if PendingFavoriteSyncStore.shared.intent(for: track) == false { return false }
        return contains(track)
    }

    /// 行已算好 playbackKey 时的 O(1) 显示口径：云端 key
    /// 由 playbackKey 直接派生（与 key(for:) 同源），省去
    /// 每行重复构造 playbackKey（拆分仍在派生内做）。
    func displayContains(playbackKey: String, track: Track) -> Bool {
        if PendingFavoriteSyncStore.shared.intent(playbackKey: playbackKey) == false {
            return false
        }
        let key = Self.key(playbackKey: playbackKey, hash: track.sourceMetadata["hash"])
        if keys.contains(key) { return true }
        if key.hasPrefix("tx|") {
            let numeric = track.sourceMetadata["id"] ?? (track.id > 0 ? String(track.id) : "")
            if !numeric.isEmpty, keys.contains("tx|id:\(numeric)") { return true }
        }
        return false
    }

    /// 该平台的官方喜欢索引是否已回读（本次运行刷新过，
    /// 或持久化索引里已有该平台的 key）。
    func hasLoaded(_ platform: LXCatalogPlatform) -> Bool {
        if loadedPlatforms.contains(platform) { return true }
        let prefix = "\(platform.rawValue)|"
        return keys.contains { $0.hasPrefix(prefix) }
    }

    /// 官方写入回读确认后，把单曲状态直接并入索引，
    /// 列表红心与星星立即跟随，不等下一轮全量刷新。
    func applyTrack(_ track: Track, liked: Bool) {
        let key = Self.key(for: track)
        if liked {
            keys.insert(key)
        } else {
            keys.remove(key)
        }
        persistKeys()
    }

    /// 只回读一个平台的官方「我喜欢」并替换该平台的索引
    /// 分片（星星官方写入后的回读验证用）。回读失败时
    /// 抛错且不改索引，调用方据此判定写入未生效。
    func refreshPlatform(_ platform: LXCatalogPlatform) async throws {
        let collected: Set<String>
        switch platform {
        case .wy, .tx, .qs:
            // Single official entry: the platform plugin's
            // `likedSongs`. Throws with the real failure (e.g.
            // QQ's 80105 credential hint) instead of a generic
            // read failure.
            collected = try await OfficialCollectionsService.officialLikedKeys(platform: platform)
        case .kg, .kw, .aggregate:
            return
        }
        let prefix = "\(platform.rawValue)|"
        keys = keys.filter { !$0.hasPrefix(prefix) }.union(collected)
        loadedPlatforms.insert(platform)
        persistKeys()
        // 回读成功后重试该平台待同步收藏（静默）。
        Task { await PendingFavoriteSyncStore.shared.retry(platform: platform) }
    }

    /// 与 `Track.playbackKey` 同源，只保留「来源 + 平台 ID」，因此同一首歌在
    /// 不同歌单里名称带后缀（Live、伴奏版等）也能匹配上。
    static func key(for track: Track) -> String {
        key(playbackKey: track.playbackKey, hash: track.sourceMetadata["hash"])
    }

    static func key(playbackKey: String, hash: String?) -> String {
        let parts = playbackKey.split(separator: ":", maxSplits: 2,
                                      omittingEmptySubsequences: false)
        // hash 参数保留给调用方签名兼容；键只由 playbackKey
        // 的「来源 + 平台 ID」两段构成（playbackKey 本身已
        // 优先取 songmid/songId/hash 作平台 ID）。
        return parts.prefix(2).joined(separator: "|")
    }

    private static func isRateLimited(_ error: Error) -> Bool {
        let text = error.localizedDescription.lowercased()
        return text.contains("操作频繁") || text.contains("过于频繁")
            || text.contains("请求频繁") || text.contains("too many requests")
            || text.contains("rate limit") || text.contains("frequency")
            || text.contains("429")
    }

    /// 限流冷却结束后的尾随重建（fix166）：单飞，
    /// 冷却内到达的刷新请求合并成冷却后的一次。
    @ObservationIgnored private var trailingRefreshTask: Task<Void, Never>?

    private func scheduleTrailingRefresh(after delay: TimeInterval) {
        guard trailingRefreshTask == nil else { return }
        trailingRefreshTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(max(0, delay)))
            guard let self, !Task.isCancelled else { return }
            self.trailingRefreshTask = nil
            await self.refreshIfNeeded(force: true)
        }
    }

    func refreshIfNeeded(force: Bool = false) async {
        guard !isRefreshing else { return }
        // 先占位再 await（fix166）：串行化等待期间
        // 并发调用须被 isRefreshing 挡住，不重入。
        isRefreshing = true
        defer { isRefreshing = false }
        // 登出/插件离开的平台先清分片（阶段4）：清分片是
        // 本地动作，不受下面的刷新间隔与限流冷却影响。
        stripSignedOutShards()
        // 与资料库刷新串行化（fix166）：强制重建（登录/
        // 平台到达）先等网易云资料库刷新落地再读喜欢
        // 列表，两路 likedSongs 不再同秒并发；资料库
        // 刷新本身单飞且带最小间隔，已落地时近乎零成本。
        if force, OfficialCollectionsService.isLoggedIn(.wy) {
            await AccountStore.shared.refreshLibrary()
        }
        if !force, let lastRefreshAt,
           Date().timeIntervalSince(lastRefreshAt) < refreshInterval {
            // 回前台等轻触发：索引不刷新也重试待同步队列。
            Task { await PendingFavoriteSyncStore.shared.retryQueued() }
            return
        }

        var collected = Set<String>()
        var succeeded: Set<LXCatalogPlatform> = []

        // 这里只收集「我喜欢的音乐」里的歌曲。此前把账号里每个歌单的曲目都
        // 塞进索引，导致「我的」页面里普通歌单的歌曲也全部显示红心。
        // Each platform's shard is replaced only after its
        // official liked list was genuinely read back through
        // the single official entry; a failed read keeps the
        // previous shard so stars never misreport.
        for platform in [LXCatalogPlatform.wy, .tx, .qs] where OfficialCollectionsService.isLoggedIn(platform) {
            if let until = rateLimitCooldownUntil[platform], Date() < until {
                continue
            }
            // 网易云资料库限流冷却与收藏冷却对齐（fix166）：
            // 资料库已被服务端限流时收藏读不再单独去撞，
            // 保留旧分片并排定冷却后的一次尾随重建。
            if platform == .wy, AccountStore.shared.isLibraryRateLimited {
                let remaining = AccountStore.shared.libraryRateLimitRemaining
                rateLimitCooldownUntil[.wy] = Date().addingTimeInterval(remaining)
                scheduleTrailingRefresh(after: remaining + 1)
                continue
            }
            do {
                let platformKeys = try await OfficialCollectionsService.officialLikedKeys(platform: platform)
                collected.formUnion(platformKeys)
                succeeded.insert(platform)
                loadedPlatforms.insert(platform)
            } catch {
                if Self.isRateLimited(error) {
                    rateLimitCooldownUntil[platform] = Date().addingTimeInterval(60)
                    DiagnosticLogStore.shared.append(
                        level: .info, category: "我的收藏",
                        message: "喜欢列表限流冷却 60 秒",
                        detail: "platform=\(platform.rawValue) error=\(error.localizedDescription)",
                        runCategory: .network)
                }
            }
        }

        // 没有任何平台读成功时保留旧索引（星星保持上次已知
        // 状态）；读失败的平台分片不清空，只替换读成功的。
        guard !succeeded.isEmpty else { return }
        let preserved = keys.filter { key in
            !succeeded.contains { key.hasPrefix("\($0.rawValue)|") }
        }
        keys = preserved.union(collected)
        lastRefreshAt = Date()
        persistKeys()
        // 全量回读后对账重试待同步收藏（静默）。
        Task { await PendingFavoriteSyncStore.shared.retryAll() }
    }

}

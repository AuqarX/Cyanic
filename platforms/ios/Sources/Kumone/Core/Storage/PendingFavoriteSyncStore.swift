import Foundation
import Observation

/// 收藏待同步队列：本地意图先落盘生效，官方同步失败的
/// 增/删意图（曲目/歌手/专辑/歌单）持久化排队，下次
/// 回读、重新登录、回前台时静默重试。显示状态以本地
/// 意图优先（待删意图盖过官方镜像），官方回读不许覆盖
/// 未同步的本地意图。
@MainActor
@Observable
final class PendingFavoriteSyncStore {
    static let shared = PendingFavoriteSyncStore()

    struct Entry: Codable {
        /// "track" 或 FavoriteCollectionKind 的 rawValue。
        var kind: String
        var track: Track?
        var source: String
        var providerID: String
        var name: String
        var coverURL: String?
        var subtitle: String?
        var liked: Bool
        var updatedAt: Date
        /// Retry backoff state (energy governance): consecutive
        /// official-sync failures and the earliest time the
        /// queued retry may run again. Optional so entries
        /// persisted before backoff existed still decode. A
        /// fresh user intent (upsert) resets both.
        var attemptCount: Int? = nil
        var nextRetryAt: Date? = nil
        /// Deterministic failure marker (privacy 401,
        /// membership, unsupported, attempts exhausted):
        /// the entry keeps the local intent but leaves the
        /// retry rotation until the user re-toggles it
        /// (upsert writes a fresh entry without the marker).
        var blockedReason: String? = nil

        var entityKey: String { "\(kind)|\(source)|\(providerID)" }
    }

    private(set) var entries: [Entry] = [] {
        didSet { rebuildIntentIndex() }
    }
    /// O(1) 意图索引（性能治理，审计 #3）：entityKey 与
    /// 曲目 playbackKey 两张表，随 entries 同步重建；
    /// entries 量级小，重建成本可忽略。语义与原线性
    /// first 查找一致（upsert 保证同 entityKey 唯一）。
    private var intentByEntityKey: [String: Bool] = [:]
    private var trackIntentByKey: [String: Bool] = [:]

    private func rebuildIntentIndex() {
        intentByEntityKey = Dictionary(entries.map { ($0.entityKey, $0.liked) },
                                       uniquingKeysWith: { first, _ in first })
        trackIntentByKey = Dictionary(
            entries.filter { $0.kind == "track" }.map { ($0.providerID, $0.liked) },
            uniquingKeysWith: { first, _ in first })
    }

    @ObservationIgnored private let storageKey = "moumusic.pendingFavoriteSync.v1"
    @ObservationIgnored private var retryingPlatforms: Set<LXCatalogPlatform> = []

    /// 队列上限（build130 长时退化治理）：官方同步
    /// 持续失败时意图只进不出，封顶 2000 条、90 天
    /// TTL；超限丢最旧的重试意图并记诊断日志——
    /// 本地收藏本体在 FavoritesStore 不受影响，对账
    /// 重试仍可按本地意图补加。
    private static let maxEntries = 2000
    private static let entryTTL: TimeInterval = 90 * 24 * 3600

    /// 重试批量清除（build130）：retry 期间成功条目
    /// 先攒键、结束统一移除+落盘，避免每清一条就
    /// 发布一次、触发资料库派生缓存全量重算 N 次。
    @ObservationIgnored private var batchingClearDepth = 0
    @ObservationIgnored private var pendingClears: [(key: String, liked: Bool)] = []

    /// Retry throttling (energy governance): a failing
    /// official endpoint must not be hammered by every
    /// foreground/login trigger. Failures back off per entry
    /// (1 min doubling to a 30 min cap) and one retry round
    /// attempts at most 20 entries, oldest first; the rest
    /// wait for the next trigger. User-initiated syncNow
    /// bypasses the due filter.
    private static let retryBatchLimit = 20
    /// Consecutive failures after which an entry is treated
    /// as deterministic and leaves the retry rotation.
    private static let maxSyncAttempts = 8
    private static let retryBackoffBase: TimeInterval = 60
    private static let retryBackoffCap: TimeInterval = 30 * 60
    /// 平台级限流冷却（fix170）：官方回「操作频繁」
    /// 时整平台暂停同步 60 秒——限流是平台状态而非
    /// 单条失败，不累加单条 attemptCount（不烧封顶
    /// 次数）、不逐条刷失败日志；冷却期内自动重试
    /// 直接跳过，用户手动 syncNow 单条仍可放行。
    private static let rateLimitCooldown: TimeInterval = 60
    /// 条目间间隔：冷启动重试风暴的突发请求本身会
    /// 触发限流，逐条平滑到 120ms 间隔。
    private static let retryEntryInterval: TimeInterval = 0.12
    @ObservationIgnored private var rateLimitCooldownUntil: [LXCatalogPlatform: Date] = [:]
    @ObservationIgnored private var pendingBackoffs: [(key: String, liked: Bool, updatedAt: Date,
                                    attemptCount: Int, nextRetryAt: Date)] = []

    @ObservationIgnored private var persistTask: Task<Void, Never>?

    private init() {
        if let data = UserDefaults.standard.data(forKey: storageKey),
           let saved = try? JSONDecoder().decode([Entry].self, from: data) {
            // 数据兼容：已移除平台的待同步条目无法再同步，
            // 加载时丢弃（平台 rawValue 已不在枚举内即丢弃）；
            // 本地收藏本身在 FavoritesStore，不受影响。
            entries = saved.filter { LXCatalogPlatform(rawValue: $0.source) != nil }
            pruneEntries()
            if entries.count != saved.count { persist() }
            // init 内赋值不触发 didSet，索引手动补建。
            rebuildIntentIndex()
        }
        // 重新登录触发重试（QQ 登录态翻转、网易云资料到达）。
        // #139：两 Store 为 @Observable，旧 $publisher sink 改
        // withObservationTracking 续订；QQ 侧以「上次登录态」
        // 守卫等价 removeDuplicates+filter(true)，网易云侧
        // profile 非空即重试（等价 compactMap 后逐次触发）。
        lastQQLoggedIn = QQMusicSessionStore.shared.isLoggedIn
        // 首发等价（#139 批 2 复核 P2-2）：旧 sink 订阅即
        // 发当前值，init 时已登录/profile 已到立即重试，
        // 不等下一次变化。
        if lastQQLoggedIn {
            Task { await PendingFavoriteSyncStore.shared.retry(platform: .tx, ignoreBackoff: true) }
        }
        lastNeteaseProfileUserID = AccountStore.shared.profile?.userId
        if AccountStore.shared.profile != nil {
            Task { await PendingFavoriteSyncStore.shared.retry(platform: .wy, ignoreBackoff: true) }
        }
        observeQQLogin()
        observeNeteaseProfile()
    }

    @ObservationIgnored private var lastQQLoggedIn = false
    @ObservationIgnored private var lastNeteaseProfileUserID: Int?

    private func observeQQLogin() {
        withObservationTracking {
            _ = QQMusicSessionStore.shared.isLoggedIn
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let loggedIn = QQMusicSessionStore.shared.isLoggedIn
                if loggedIn != self.lastQQLoggedIn {
                    self.lastQQLoggedIn = loggedIn
                    if loggedIn {
                        Task { await PendingFavoriteSyncStore.shared.retry(platform: .tx, ignoreBackoff: true) }
                    }
                }
                self.observeQQLogin()
            }
        }
    }

    private func observeNeteaseProfile() {
        withObservationTracking {
            _ = AccountStore.shared.profile
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // Only an identity change (sign-in / account
                // switch) justifies ignoring backoff; profile
                // republishes under the same account (plugin
                // arrivals, refreshes) used to re-fire the
                // whole queue every few seconds.
                let userID = AccountStore.shared.profile?.userId
                if userID != self.lastNeteaseProfileUserID {
                    self.lastNeteaseProfileUserID = userID
                    if userID != nil {
                        Task { await PendingFavoriteSyncStore.shared.retry(platform: .wy, ignoreBackoff: true) }
                    }
                }
                self.observeNeteaseProfile()
            }
        }
    }

    // MARK: - 意图读写

    func intent(for track: Track) -> Bool? {
        trackIntentByKey[track.playbackKey]
    }

    /// 已算好 playbackKey 的行走这里。
    func intent(playbackKey: String) -> Bool? {
        trackIntentByKey[playbackKey]
    }

    func intent(kind: FavoriteCollectionKind, source: String, providerID: String) -> Bool? {
        intentByEntityKey["\(kind.rawValue)|\(source)|\(providerID)"]
    }

    func record(_ track: Track, liked: Bool, platform: LXCatalogPlatform) {
        upsert(Entry(kind: "track", track: track, source: platform.rawValue,
                     providerID: track.playbackKey, name: track.name,
                     coverURL: nil, subtitle: nil, liked: liked, updatedAt: Date()))
    }

    func recordEntity(kind: FavoriteCollectionKind, platform: LXCatalogPlatform,
                      providerID: String, name: String, coverURL: String?,
                      subtitle: String?, liked: Bool) {
        upsert(Entry(kind: kind.rawValue, track: nil, source: platform.rawValue,
                     providerID: providerID, name: name, coverURL: coverURL,
                     subtitle: subtitle, liked: liked, updatedAt: Date()))
    }

    private func upsert(_ entry: Entry) {
        entries.removeAll { $0.entityKey == entry.entityKey }
        entries.append(entry)
        pruneEntries()
        persist()
    }

    /// 上限与 TTL 修剪（build130）：先删过期，再按
    /// 更新时间从旧到新删到上限内；丢弃只丢重试
    /// 意图并记诊断日志，本地收藏本体不动。
    private func pruneEntries() {
        let cutoff = Date().addingTimeInterval(-Self.entryTTL)
        var dropped = 0
        let before = entries.count
        entries.removeAll { $0.updatedAt < cutoff }
        dropped += before - entries.count
        if entries.count > Self.maxEntries {
            let sorted = entries.sorted { $0.updatedAt < $1.updatedAt }
            let excess = entries.count - Self.maxEntries
            let dropKeys = Set(sorted.prefix(excess).map(\.entityKey))
            entries.removeAll { dropKeys.contains($0.entityKey) }
            dropped += excess
        }
        if dropped > 0 {
            DiagnosticLogStore.shared.append(
                level: .warning, category: "收藏同步",
                message: "待同步队列修剪 \(dropped) 条（上限 \(Self.maxEntries) / 90 天）", runCategory: .system)
        }
    }

    func clear(_ track: Track) {
        remove(kind: "track", source: "", providerID: track.playbackKey, matchSource: false)
    }

    func clearEntity(kind: FavoriteCollectionKind, source: String, providerID: String) {
        remove(kind: kind.rawValue, source: source, providerID: providerID, matchSource: true)
    }

    private func remove(kind: String, source: String, providerID: String, matchSource: Bool) {
        let before = entries.count
        entries.removeAll {
            $0.kind == kind && $0.providerID == providerID && (!matchSource || $0.source == source)
        }
        if entries.count != before { persist() }
    }

    /// 落盘合并（build130）：500ms 防抖后后台编码写
    /// defaults，不再每次变更在主线程全量编码。
    /// 进程被杀时最多丢 500ms 内的队列变更，本地
    /// 收藏本体另有落盘、对账重试可补加。
    private func persist() {
        persistTask?.cancel()
        let snapshot = entries
        let key = storageKey
        persistTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, let self else { return }
            self.persistTask = nil
            Task.detached(priority: .utility) {
                if let data = try? JSONEncoder().encode(snapshot) {
                    UserDefaults.standard.set(data, forKey: key)
                }
            }
        }
    }

    // MARK: - 同步执行（按平台串行）

    /// 立即同步一条已记录的意图（点按后调用）。返回
    /// (是否成功, 失败原因)。与重试共用平台串行闸，
    /// 同一实体连点时以最新意图为准。
    func syncNow(kind: String, source: String, providerID: String) async -> (Bool, String?) {
        guard let platform = LXCatalogPlatform(rawValue: source) else { return (false, nil) }
        // 等待同平台在飞的同步结束，避免新旧意图竞态。
        var waited = 0
        while retryingPlatforms.contains(platform), waited < 300 {
            try? await Task.sleep(for: .milliseconds(100))
            waited += 1
        }
        guard !retryingPlatforms.contains(platform) else { return (false, nil) }
        retryingPlatforms.insert(platform)
        defer { retryingPlatforms.remove(platform) }
        guard let entry = entries.first(where: {
            $0.kind == kind && $0.source == source && $0.providerID == providerID
        }) else { return (true, nil) }
        let result = await performSync(entry)
        return (result.success, result.reason)
    }

    /// 执行一条同步：官方镜像已与意图一致时直接清队列；
    /// 成功清队列（意图中途被改则保留新意图待下轮）。
    /// rateLimited 表示官方限流：平台进入冷却、本轮
    /// 剩余条目应立即中止（重试循环据此 break）。
    private func performSync(_ entry: Entry) async -> (success: Bool, reason: String?, rateLimited: Bool) {
        guard let platform = LXCatalogPlatform(rawValue: entry.source) else { return (false, nil, false) }
        if await officialStateMatches(entry) {
            clearIfUnchanged(entry)
            return (true, nil, false)
        }
        do {
            try await OfficialCollectionsService.syncEntryOfficially(entry)
            clearIfUnchanged(entry)
            DiagnosticLogStore.shared.append(
                level: .info, category: "收藏同步",
                message: "官方同步成功",
                detail: "kind=\(entry.kind) platform=\(entry.source) liked=\(entry.liked) name=\(entry.name)", runCategory: .network)
            return (true, nil, false)
        } catch {
            if error is CancellationError { return (false, nil, false) }
            if Self.isRateLimitError(error) {
                rateLimitCooldownUntil[platform] = Date().addingTimeInterval(Self.rateLimitCooldown)
                let reason = "官方限流，已暂停该平台同步 \(Int(Self.rateLimitCooldown)) 秒"
                DiagnosticLogStore.shared.append(
                    level: .warning, category: "收藏同步",
                    message: "官方同步限流，平台冷却",
                    detail: "platform=\(entry.source) cooldown=\(Int(Self.rateLimitCooldown))s name=\(entry.name) \(error.localizedDescription)", runCategory: .network)
                return (false, reason, true)
            }
            if let reason = Self.deterministicFailureReason(error) {
                markBlocked(entry, reason: reason)
                DiagnosticLogStore.shared.append(
                    level: .warning, category: "收藏同步",
                    message: "官方同步不可重试，已封顶",
                    detail: "kind=\(entry.kind) platform=\(entry.source) liked=\(entry.liked) name=\(entry.name) \(reason)", runCategory: .network)
                return (false, reason, false)
            }
            if (entry.attemptCount ?? 0) + 1 >= Self.maxSyncAttempts {
                let reason = "重试 \(Self.maxSyncAttempts) 次仍未生效，已停止自动重试"
                markBlocked(entry, reason: reason)
                DiagnosticLogStore.shared.append(
                    level: .warning, category: "收藏同步",
                    message: "官方同步不可重试，已封顶",
                    detail: "kind=\(entry.kind) platform=\(entry.source) liked=\(entry.liked) name=\(entry.name) \(reason)（末次错误：\(error.localizedDescription)）", runCategory: .network)
                return (false, reason, false)
            }
            markRetryBackoff(entry)
            persistReconciledFailure(entry)
            DiagnosticLogStore.shared.append(
                level: .error, category: "收藏同步",
                message: "官方同步失败，保留队列",
                detail: "kind=\(entry.kind) platform=\(entry.source) liked=\(entry.liked) name=\(entry.name) \(error.localizedDescription)", runCategory: .network)
            return (false, error.localizedDescription, false)
        }
    }

    /// 官方限流分类（fix170）：网易云「操作频繁，
    /// 请稍候再试」/「请求频繁」、HTTP 429、网易云
    /// -460 风控码、英文 rate limit 文案。限流是
    /// 平台状态，继续逐条打只会延长封锁。
    private static func isRateLimitError(_ error: Error) -> Bool {
        let text = error.localizedDescription
        // 429/-460 按独立数字令牌匹配（fix170 复核）：
        // 裸子串会误伤含 429 的普通文案/编号。
        let tokens = text.split(whereSeparator: { !$0.isNumber && $0 != "-" })
            .map(String.init)
        if text.contains("频繁") || tokens.contains("429") || tokens.contains("-460") {
            return true
        }
        let lowered = text.lowercased()
        return lowered.contains("rate limit") || lowered.contains("too many requests")
    }

    private func clearIfUnchanged(_ entry: Entry) {
        if batchingClearDepth > 0 {
            // 批量模式：先记键，retry 结束时统一按
            // 「意图未被改」条件移除（见 applyPendingClears）。
            pendingClears.append((entry.entityKey, entry.liked))
            return
        }
        if let current = entries.first(where: { $0.entityKey == entry.entityKey }),
           current.liked == entry.liked {
            entries.removeAll { $0.entityKey == entry.entityKey }
            persist()
        }
    }

    /// 批量清除落地（build130）：一次移除+一次落盘，
    /// 只发布一次 entries 变化。
    private func applyPendingClears() {
        guard !pendingClears.isEmpty else { return }
        let clears = pendingClears
        pendingClears.removeAll()
        let clearByKey = Dictionary(clears.map { ($0.key, $0.liked) },
                                    uniquingKeysWith: { _, latest in latest })
        let before = entries.count
        entries.removeAll { entry in
            guard let liked = clearByKey[entry.entityKey] else { return false }
            return entry.liked == liked
        }
        if entries.count != before { persist() }
    }

    /// Records a failed attempt on the stored entry (only
    /// when the intent was not replaced mid-sync): the next
    /// queued retry waits out the backoff instead of
    /// re-hammering a failing endpoint on every trigger.
    /// Batched like clears during a retry round.
    private func markRetryBackoff(_ entry: Entry) {
        let attempts = (entry.attemptCount ?? 0) + 1
        let delay = min(Self.retryBackoffBase * pow(2, Double(attempts - 1)),
                        Self.retryBackoffCap)
        let nextRetryAt = Date().addingTimeInterval(delay)
        if batchingClearDepth > 0 {
            pendingBackoffs.append((entry.entityKey, entry.liked, entry.updatedAt,
                                    attempts, nextRetryAt))
            return
        }
        applyBackoff(key: entry.entityKey, liked: entry.liked,
                     updatedAt: entry.updatedAt,
                     attemptCount: attempts, nextRetryAt: nextRetryAt)
        persist()
    }

    /// Failures retrying cannot fix: privacy/permission
    /// answers and capability gaps. Returns the user-facing
    /// reason, or nil for transient failures.
    private static func deterministicFailureReason(_ error: Error) -> String? {
        if let platformError = error as? PluginPlatformError {
            switch platformError {
            case .membershipRequired:
                return "当前账号会员权限不足，官方同步已停止自动重试"
            case .unsupported:
                return "插件不支持该同步操作，已停止自动重试"
            case .notFound:
                return "官方内容不存在，已停止自动重试"
            case .authRequired, .malformed:
                return nil
            }
        }
        let text = error.localizedDescription
        if text.contains("隐私") || text.contains("401") {
            return "歌单创建者已设置隐私，官方同步已停止自动重试"
        }
        if text.contains("暂无官方") || text.contains("未能识别") {
            return "\(text)，已停止自动重试"
        }
        return nil
    }

    private func markBlocked(_ entry: Entry, reason: String) {
        if let index = entries.firstIndex(where: { $0.entityKey == entry.entityKey }) {
            guard entries[index].liked == entry.liked,
                  entries[index].updatedAt == entry.updatedAt else { return }
            entries[index].blockedReason = reason
            entries[index].nextRetryAt = nil
        } else {
            // Reconcile-synthesized entries are not stored
            // yet; persist the blocked marker so the next
            // reconcile round does not synthesize it again.
            var blocked = entry
            blocked.blockedReason = reason
            blocked.nextRetryAt = nil
            entries.append(blocked)
            pruneEntries()
        }
        persist()
    }

    private func applyBackoff(key: String, liked: Bool, updatedAt: Date,
                              attemptCount: Int, nextRetryAt: Date) {
        guard let index = entries.firstIndex(where: { $0.entityKey == key }),
              entries[index].liked == liked,
              entries[index].updatedAt == updatedAt else { return }
        entries[index].attemptCount = attemptCount
        entries[index].nextRetryAt = nextRetryAt
    }

    /// Backoff bookkeeping for reconcile-synthesized entries
    /// (not stored yet): persist them with their attempt
    /// state so the throttle and the attempt cap apply
    /// across rounds instead of resetting every trigger.
    private func persistReconciledFailure(_ entry: Entry) {
        guard entries.firstIndex(where: { $0.entityKey == entry.entityKey }) == nil else { return }
        var stored = entry
        stored.attemptCount = (entry.attemptCount ?? 0) + 1
        let delay = min(Self.retryBackoffBase * pow(2, Double((stored.attemptCount ?? 1) - 1)),
                        Self.retryBackoffCap)
        stored.nextRetryAt = Date().addingTimeInterval(delay)
        entries.append(stored)
        pruneEntries()
        persist()
    }

    private func applyPendingBackoffs() {
        guard !pendingBackoffs.isEmpty else { return }
        let backoffs = pendingBackoffs
        pendingBackoffs.removeAll()
        for backoff in backoffs {
            applyBackoff(key: backoff.key, liked: backoff.liked,
                         updatedAt: backoff.updatedAt,
                         attemptCount: backoff.attemptCount,
                         nextRetryAt: backoff.nextRetryAt)
        }
        persist()
    }

    /// 官方镜像是否已与意图一致（曲目看云端索引，实体看
    /// 官方状态回读；读不到状态时返回 false 走写入验证）。
    private func officialStateMatches(_ entry: Entry) async -> Bool {
        guard let platform = LXCatalogPlatform(rawValue: entry.source) else { return false }
        if entry.kind == "track" {
            guard let track = entry.track,
                  CloudFavoriteStore.shared.hasLoaded(platform) else { return false }
            return CloudFavoriteStore.shared.contains(track) == entry.liked
        }
        guard let kind = FavoriteCollectionKind(rawValue: entry.kind),
              let state = await OfficialCollectionsService.entityOfficialState(
                kind: kind, platform: platform, providerID: entry.providerID, name: entry.name)
        else { return false }
        return state == entry.liked
    }

    // MARK: - 重试

    /// 只重试队列内条目（回前台等轻触发用，不做对账补加）。
    func retryQueued() async {
        for platform in LXCatalogPlatform.allCases {
            await retry(platform: platform, reconcile: false)
        }
    }

    /// 全量重试：队列条目 + 对账补加（本地已收藏但官方
    /// 镜像暂无、且无待删意图的曲目/实体按本地意图补加）。
    func retryAll() async {
        for platform in LXCatalogPlatform.allCases {
            await retry(platform: platform, reconcile: true)
        }
    }

    /// `ignoreBackoff` is for login flips: a fresh login is
    /// exactly the event that can unblock entries whose
    /// failures were auth-shaped, so they retry immediately
    /// instead of waiting out the failure backoff.
    func retry(platform: LXCatalogPlatform, reconcile: Bool = true,
               ignoreBackoff: Bool = false) async {
        guard platform != .aggregate else { return }
        guard OfficialCollectionsService.isLoggedIn(platform) else { return }
        // 平台限流冷却（fix170）：冷却期内自动重试
        // 直接跳过，登录触发（ignoreBackoff）也不
        // 绕限流——限流与登录态无关，硬打只延长封锁。
        if let cooldownUntil = rateLimitCooldownUntil[platform], cooldownUntil > Date() {
            DiagnosticLogStore.shared.append(
                level: .info, category: "收藏同步",
                message: "待同步重试跳过（平台限流冷却中）",
                detail: "platform=\(platform.rawValue) 剩余冷却 \(Int(cooldownUntil.timeIntervalSinceNow)) 秒", runCategory: .network)
            return
        }
        guard !retryingPlatforms.contains(platform) else { return }
        retryingPlatforms.insert(platform)
        defer { retryingPlatforms.remove(platform) }

        var work = entries.filter { $0.source == platform.rawValue }
        if reconcile {
            let queuedKeys = Set(work.map(\.entityKey))
            for track in FavoritesStore.shared.tracks
            where OfficialCollectionsService.trackPlatform(track) == platform
                && !queuedKeys.contains("track|\(platform.rawValue)|\(track.playbackKey)")
                && intent(for: track) != false
                && !CloudFavoriteStore.shared.contains(track) {
                work.append(Entry(kind: "track", track: track, source: platform.rawValue,
                                  providerID: track.playbackKey, name: track.name,
                                  coverURL: nil, subtitle: nil, liked: true, updatedAt: Date()))
            }
            for item in FavoritesStore.shared.items
            where item.source == platform.rawValue
                && !queuedKeys.contains("\(item.kind.rawValue)|\(item.source)|\(item.providerID)")
                && intent(kind: item.kind, source: item.source, providerID: item.providerID) != false {
                work.append(Entry(kind: item.kind.rawValue, track: nil, source: item.source,
                                  providerID: item.providerID, name: item.name,
                                  coverURL: item.coverURL, subtitle: item.subtitle,
                                  liked: true, updatedAt: Date()))
            }
        }
        // Energy throttle: entries still inside their failure
        // backoff are skipped, and one round attempts at most
        // `retryBatchLimit` entries (oldest first) so a long
        // queue against a failing endpoint cannot turn one
        // foreground trigger into hundreds of requests.
        let now = Date()
        // Blocked entries (deterministic failures) never
        // re-enter the rotation, login flips included; a
        // fresh user toggle upserts an unblocked entry.
        let activeWork = work.filter { $0.blockedReason == nil }
        let dueWork = ignoreBackoff
            ? activeWork
            : activeWork.filter { ($0.nextRetryAt ?? .distantPast) <= now }
        let backoffSkipped = work.count - dueWork.count
        let orderedWork = dueWork.sorted { $0.updatedAt < $1.updatedAt }
        let batchWork = Array(orderedWork.prefix(Self.retryBatchLimit))
        let batchSkipped = orderedWork.count - batchWork.count
        if backoffSkipped > 0 || batchSkipped > 0 {
            DiagnosticLogStore.shared.append(
                level: .info, category: "收藏同步",
                message: "待同步重试节流（\(platform.rawValue)）",
                detail: "本轮尝试 \(batchWork.count) 条，退避中跳过 \(backoffSkipped) 条，超批量上限顺延 \(batchSkipped) 条", runCategory: .network)
        }

        // 批量清除（build130）：整轮重试只在结束时
        // 发布一次 entries 变化，资料库派生缓存不再
        // 被逐条清除触发全量重算。
        batchingClearDepth += 1
        for (index, entry) in batchWork.enumerated() {
            let result = await performSync(entry)
            if result.rateLimited {
                // 限流即中止本轮（fix170）：剩余条目
                // 不再逐条撞限流，冷却后下轮再试。
                DiagnosticLogStore.shared.append(
                    level: .warning, category: "收藏同步",
                    message: "本轮同步因限流中止（\(platform.rawValue)）",
                    detail: "已尝试 \(index + 1) 条，剩余 \(batchWork.count - index - 1) 条待冷却后重试", runCategory: .network)
                break
            }
            if index < batchWork.count - 1 {
                try? await Task.sleep(for: .seconds(Self.retryEntryInterval))
            }
        }
        batchingClearDepth -= 1
        if batchingClearDepth == 0 {
            applyPendingClears()
            applyPendingBackoffs()
        }
    }
}

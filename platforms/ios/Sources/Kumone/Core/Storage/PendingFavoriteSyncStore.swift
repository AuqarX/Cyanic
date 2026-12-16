import Foundation
import Combine

/// 收藏待同步队列：本地意图先落盘生效，官方同步失败的
/// 增/删意图（曲目/歌手/专辑/歌单）持久化排队，下次
/// 回读、重新登录、回前台时静默重试。显示状态以本地
/// 意图优先（待删意图盖过官方镜像），官方回读不许覆盖
/// 未同步的本地意图。
@MainActor
final class PendingFavoriteSyncStore: ObservableObject {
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

        var entityKey: String { "\(kind)|\(source)|\(providerID)" }
    }

    @Published private(set) var entries: [Entry] = [] {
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

    private let storageKey = "moumusic.pendingFavoriteSync.v1"
    private var retryingPlatforms: Set<LXCatalogPlatform> = []
    private var cancellables: Set<AnyCancellable> = []

    private init() {
        if let data = UserDefaults.standard.data(forKey: storageKey),
           let saved = try? JSONDecoder().decode([Entry].self, from: data) {
            // 数据兼容：已移除平台的待同步条目无法再同步，
            // 加载时丢弃（平台 rawValue 已不在枚举内即丢弃）；
            // 本地收藏本身在 FavoritesStore，不受影响。
            entries = saved.filter { LXCatalogPlatform(rawValue: $0.source) != nil }
            if entries.count != saved.count { persist() }
            // init 内赋值不触发 didSet，索引手动补建。
            rebuildIntentIndex()
        }
        // 重新登录触发重试（QQ 登录态翻转、网易云资料到达）。
        QQMusicSessionStore.shared.$isLoggedIn
            .removeDuplicates()
            .filter { $0 }
            .sink { _ in Task { await PendingFavoriteSyncStore.shared.retry(platform: .tx) } }
            .store(in: &cancellables)
        AccountStore.shared.$profile
            .compactMap { $0 }
            .sink { _ in Task { await PendingFavoriteSyncStore.shared.retry(platform: .wy) } }
            .store(in: &cancellables)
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
        persist()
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

    private func persist() {
        if let data = try? JSONEncoder().encode(entries) {
            UserDefaults.standard.set(data, forKey: storageKey)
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
        return await performSync(entry)
    }

    /// 执行一条同步：官方镜像已与意图一致时直接清队列；
    /// 成功清队列（意图中途被改则保留新意图待下轮）。
    private func performSync(_ entry: Entry) async -> (Bool, String?) {
        guard let platform = LXCatalogPlatform(rawValue: entry.source) else { return (false, nil) }
        if await officialStateMatches(entry) {
            clearIfUnchanged(entry)
            return (true, nil)
        }
        do {
            try await OfficialCollectionsService.syncEntryOfficially(entry)
            clearIfUnchanged(entry)
            DiagnosticLogStore.shared.append(
                level: .info, category: "收藏同步",
                message: "官方同步成功",
                detail: "kind=\(entry.kind) platform=\(entry.source) liked=\(entry.liked) name=\(entry.name)")
            return (true, nil)
        } catch {
            if error is CancellationError { return (false, nil) }
            DiagnosticLogStore.shared.append(
                level: .error, category: "收藏同步",
                message: "官方同步失败，保留队列",
                detail: "kind=\(entry.kind) platform=\(entry.source) liked=\(entry.liked) name=\(entry.name) \(error.localizedDescription)")
            return (false, error.localizedDescription)
        }
    }

    private func clearIfUnchanged(_ entry: Entry) {
        if let current = entries.first(where: { $0.entityKey == entry.entityKey }),
           current.liked == entry.liked {
            entries.removeAll { $0.entityKey == entry.entityKey }
            persist()
        }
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

    func retry(platform: LXCatalogPlatform, reconcile: Bool = true) async {
        guard platform != .aggregate else { return }
        guard OfficialCollectionsService.isLoggedIn(platform) else { return }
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
        for entry in work {
            _ = await performSync(entry)
        }
    }
}

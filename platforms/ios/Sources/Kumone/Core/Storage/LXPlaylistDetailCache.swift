import Foundation

// MARK: - Playlist loading infrastructure
//
// Shared by the 「我的」 playlist sections and the playlist detail pages:
// account-scoped stale-while-revalidate caches, in-flight request
// coalescing, bounded parallel fetching and per-stage timing logs.
// The caches only ever paint first; the official platform response
// always wins in the end.

/// Millisecond timing + diagnostic logging for playlist loads.
/// Categories follow the existing diagnostic taxonomy （我的页分区 /
/// 歌单详情） so the Settings diagnostics page groups them with the
/// rest of the playlist traffic.
@MainActor
enum PlaylistLoadTiming {
    static func milliseconds(since start: Date) -> String {
        String(format: "%.0f", Date().timeIntervalSince(start) * 1000)
    }

    static func log(category: String, message: String, detail: String) {
        // 歌单加载阶段耗时/缓存命中：界面类高频细节，归调试。
        DiagnosticLogStore.shared.append(
            level: .info, category: category, message: message, detail: detail,
            runCategory: .interface, importance: .debug)
    }

    static func warn(category: String, message: String, detail: String) {
        DiagnosticLogStore.shared.append(
            level: .warning, category: category, message: message, detail: detail,
            runCategory: .interface)
    }
}

/// Stable, non-secret account identity used to scope playlist caches.
/// A login / account switch changes the fingerprint, so a previous
/// account's cached playlists can never paint for the new account.
/// Cookie values themselves are never stored in the key: only the
/// platform's stable user-id field, or a process-local hash fallback.
enum PlaylistAccountFingerprint {
    static func netease(uid: Int?) -> String {
        uid.map { "wy:\($0)" } ?? "wy:anon"
    }

    static func cookie(platform: LXCatalogPlatform, cookie: String?) -> String {
        guard let cookie, !cookie.isEmpty else { return "\(platform.rawValue):anon" }
        var fields: [String: String] = [:]
        for part in cookie.split(separator: ";") {
            let pair = part.split(separator: "=", maxSplits: 1)
            guard pair.count == 2 else { continue }
            fields[pair[0].trimmingCharacters(in: .whitespaces).lowercased()] =
                pair[1].trimmingCharacters(in: .whitespaces)
        }
        let stableKeys: [String]
        switch platform {
        case .tx: stableKeys = ["qqmusic_uin", "uin", "wxuin", "loginuin", "p_uin"]
        default: stableKeys = ["userid", "user_id", "uin"]
        }
        for key in stableKeys {
            if let value = fields[key], !value.isEmpty, value != "0" {
                return "\(platform.rawValue):\(value)"
            }
        }
        var hasher = Hasher()
        hasher.combine(cookie)
        return "\(platform.rawValue):h\(hasher.finalize())"
    }
}

/// Bounded parallel map for playlist fetching. Results keep input
/// order; at most `maxConcurrent` transforms run at once so a large
/// playlist does not open dozens of sockets against one provider.
enum PlaylistLoadConcurrency {
    static func map<T: Sendable, R: Sendable>(
        _ items: [T],
        maxConcurrent: Int,
        _ transform: @escaping @Sendable (T) async -> R
    ) async -> [R] {
        await mapProgressive(items, maxConcurrent: maxConcurrent, transform) { _, _ in }
    }

    /// Same bounded map, reporting each result in completion order so
    /// callers can publish progressively (first screen first, then
    /// fill in) instead of waiting for the slowest chunk.
    @MainActor
    static func mapProgressive<T: Sendable, R: Sendable>(
        _ items: [T],
        maxConcurrent: Int,
        _ transform: @escaping @Sendable (T) async -> R,
        onResult: @escaping @MainActor (Int, R) -> Void
    ) async -> [R] {
        guard !items.isEmpty else { return [] }
        let limit = max(1, maxConcurrent)
        return await withTaskGroup(of: (Int, R).self) { group in
            var results: [Int: R] = [:]
            results.reserveCapacity(items.count)
            var nextIndex = 0
            func addNext() {
                guard nextIndex < items.count else { return }
                let index = nextIndex
                nextIndex += 1
                let item = items[index]
                group.addTask { (index, await transform(item)) }
            }
            for _ in 0..<min(limit, items.count) { addNext() }
            for await (index, result) in group {
                results[index] = result
                onResult(index, result)
                addNext()
            }
            return items.indices.map { results[$0]! }
        }
    }
}

// MARK: - Platform playlist list cache (「我的」 sections)

/// One account playlist as the 「我的」 sections need it, platform
/// agnostic. `ownerId` / `isLiked` carry meaning only for
/// platforms whose playlist rows expose them.
struct CachedPlaylistSummary: Hashable, Sendable {
    let id: String
    let name: String
    let coverURL: String?
    let trackCount: Int
    var ownerId: String = ""
    var isLiked: Bool = false
}

/// Session cache for account playlist lists, keyed by platform +
/// account. Also coalesces concurrent loads of the same list: the
/// 「我的」 header counts and the playlist section used to issue the
/// same `userPlaylists` request twice on every appearance.
@MainActor
final class PlatformPlaylistListCache {
    static let shared = PlatformPlaylistListCache()

    struct Entry {
        let summaries: [CachedPlaylistSummary]
        let savedAt: Date
    }

    /// Within the TTL a cached list paints and no request is made;
    /// past it the cache still paints first and revalidates behind.
    let ttl: TimeInterval = 5 * 60

    private var entries: [String: Entry] = [:]
    private var inFlight: [String: Task<[CachedPlaylistSummary], Error>] = [:]

    private init() {}

    func entry(platform: LXCatalogPlatform, account: String) -> Entry? {
        entries[key(platform: platform, account: account)]
    }

    func isFresh(_ entry: Entry, now: Date = Date()) -> Bool {
        now.timeIntervalSince(entry.savedAt) < ttl
    }

    func save(_ summaries: [CachedPlaylistSummary],
              platform: LXCatalogPlatform, account: String) {
        entries[key(platform: platform, account: account)] =
            Entry(summaries: summaries, savedAt: Date())
    }

    /// Loads through the coalescing table: concurrent callers for the
    /// same platform + account share one network request. The shared
    /// task is unstructured on purpose — one caller disappearing
    /// (view teardown) must not cancel the fetch another caller is
    /// still waiting on.
    func load(platform: LXCatalogPlatform, account: String,
              fetch: @escaping () async throws -> [CachedPlaylistSummary]
    ) async throws -> [CachedPlaylistSummary] {
        let cacheKey = key(platform: platform, account: account)
        if let existing = inFlight[cacheKey] {
            return try await existing.value
        }
        let task = Task { try await fetch() }
        inFlight[cacheKey] = task
        do {
            let summaries = try await task.value
            save(summaries, platform: platform, account: account)
            inFlight[cacheKey] = nil
            return summaries
        } catch {
            inFlight[cacheKey] = nil
            throw error
        }
    }

    func clear() {
        entries.removeAll(keepingCapacity: false)
    }

    private func key(platform: LXCatalogPlatform, account: String) -> String {
        "\(platform.rawValue)|\(account)"
    }
}

// MARK: - LX playlist detail cache

/// Session cache for LX playlist details.
///
/// A source-owned playlist can take several network requests to resolve. Keep
/// the last successful detail keyed by platform, source-owned ID and the
/// signed-in account, so a QQ ID can never collide with a
/// NetEase ID and one account's private playlist never paints for another.
@MainActor
final class LXPlaylistDetailCache {
    static let shared = LXPlaylistDetailCache()

    struct Entry {
        let detail: LXPlaylistDetail
        let savedAt: Date
    }

    let ttl: TimeInterval = 30 * 60

    private var entries: [String: Entry] = [:]

    private init() {}

    func cached(source: LXCatalogPlatform, id: String, account: String) -> Entry? {
        entries[key(source: source, id: id, account: account)]
    }

    func save(_ detail: LXPlaylistDetail, account: String) {
        entries[key(source: detail.source, id: detail.id, account: account)] = Entry(
            detail: detail,
            savedAt: Date()
        )
        prune()
    }

    /// 总曲目数上限（fix223 item X10）：条数封顶
    /// 挡不住大歌单——12 条千曲歌单即万余 Track
    /// 驻留。按总曲目数封顶 4000（约 8 张 500 曲
    /// 歌单），超限按保存时间淘汰最旧整条；单条
    /// 超上限时只留该条（当前页正在看的歌单）。
    private static let maximumTotalTracks = 4_000

    /// 条数上限（build130）：TTL 只读时判定不淘汰，
    /// 长时浏览新歌单会驻留全量曲目数组无限累积；
    /// 保存时清过期并封顶 12 条（最旧先出），再按
    /// 总曲目数封顶（fix223 item X10）。
    private func prune() {
        let now = Date()
        entries = entries.filter { now.timeIntervalSince($0.value.savedAt) < ttl }
        if entries.count > 12 {
            let oldest = entries.sorted { $0.value.savedAt < $1.value.savedAt }
            for entry in oldest.prefix(entries.count - 12) {
                entries[entry.key] = nil
            }
        }
        var totalTracks = entries.values.reduce(0) { $0 + $1.detail.tracks.count }
        guard totalTracks > Self.maximumTotalTracks, entries.count > 1 else { return }
        let oldest = entries.sorted { $0.value.savedAt < $1.value.savedAt }
        for entry in oldest {
            if totalTracks <= Self.maximumTotalTracks || entries.count <= 1 { break }
            entries[entry.key] = nil
            totalTracks -= entry.value.detail.tracks.count
        }
    }

    func isFresh(_ entry: Entry, now: Date = Date()) -> Bool {
        now.timeIntervalSince(entry.savedAt) < ttl
    }

    func clear() {
        entries.removeAll(keepingCapacity: false)
    }

    private func key(source: LXCatalogPlatform, id: String, account: String) -> String {
        "\(source.rawValue)|\(account)|\(id)"
    }
}

// MARK: - NetEase playlist detail cache

/// Session cache for NetEase playlist details, keyed by playlist ID +
/// account uid (subscription state is account-specific). Paints the
/// detail page instantly on re-entry while the official detail
/// revalidates behind it.
@MainActor
final class NeteasePlaylistDetailCache {
    static let shared = NeteasePlaylistDetailCache()

    struct Entry {
        let detail: PlaylistDetail
        let tracks: [Track]
        let savedAt: Date
    }

    let ttl: TimeInterval = 5 * 60

    private var entries: [String: Entry] = [:]

    private init() {}

    func entry(playlistID: Int, account: String) -> Entry? {
        entries[key(playlistID: playlistID, account: account)]
    }

    func save(detail: PlaylistDetail, tracks: [Track], account: String) {
        entries[key(playlistID: detail.id, account: account)] = Entry(
            detail: detail, tracks: tracks, savedAt: Date())
        prune()
    }

    /// 总曲目数上限（fix223 item X10，与 LX 详情
    /// 缓存同口径）：4000 曲封顶，超限淘汰最旧整条。
    private static let maximumTotalTracks = 4_000

    /// 条数上限（build130 封顶 30，fix166 内存治理
    /// 收至 12）：保存时清过期并封顶 12 条。单条可
    /// 含 522 首曲目表，会话内重进 12 个歌单外走
    /// 网络重拉，首屏即时上屏口径不变。再按总曲目
    /// 数封顶（fix223 item X10）。
    private func prune() {
        let now = Date()
        entries = entries.filter { now.timeIntervalSince($0.value.savedAt) < ttl }
        if entries.count > 12 {
            let oldest = entries.sorted { $0.value.savedAt < $1.value.savedAt }
            for entry in oldest.prefix(entries.count - 12) {
                entries[entry.key] = nil
            }
        }
        var totalTracks = entries.values.reduce(0) { $0 + $1.tracks.count }
        guard totalTracks > Self.maximumTotalTracks, entries.count > 1 else { return }
        let oldest = entries.sorted { $0.value.savedAt < $1.value.savedAt }
        for entry in oldest {
            if totalTracks <= Self.maximumTotalTracks || entries.count <= 1 { break }
            entries[entry.key] = nil
            totalTracks -= entry.value.tracks.count
        }
    }

    func isFresh(_ entry: Entry, now: Date = Date()) -> Bool {
        now.timeIntervalSince(entry.savedAt) < ttl
    }

    func clear() {
        entries.removeAll(keepingCapacity: false)
    }

    private func key(playlistID: Int, account: String) -> String {
        "\(account)|\(playlistID)"
    }
}

// MARK: - Account playlist tracks cache (account detail pages)

/// Session cache for the track lists behind `AccountPlaylistTracksView`.
/// Callers build the key from platform + account fingerprint +
/// playlist ID, so login changes miss the cache naturally.
@MainActor
final class AccountPlaylistTracksCache {
    static let shared = AccountPlaylistTracksCache()

    struct Entry {
        let tracks: [Track]
        let savedAt: Date
    }

    let ttl: TimeInterval = 5 * 60

    private var entries: [String: Entry] = [:]

    private init() {}

    func entry(key: String) -> Entry? {
        entries[key]
    }

    func save(_ tracks: [Track], key: String) {
        entries[key] = Entry(tracks: tracks, savedAt: Date())
        prune()
    }

    /// 总曲目数上限（fix223 item X10，与 LX 详情
    /// 缓存同口径）：4000 曲封顶，超限淘汰最旧整条。
    private static let maximumTotalTracks = 4_000

    /// 条数上限（build130 封顶 30，fix166 内存治理
    /// 收至 12）：保存时清过期并封顶 12 条。单条可
    /// 含 522 首曲目表，会话内重进 12 个歌单外走
    /// 网络重拉，首屏即时上屏口径不变。再按总曲目
    /// 数封顶（fix223 item X10）。
    private func prune() {
        let now = Date()
        entries = entries.filter { now.timeIntervalSince($0.value.savedAt) < ttl }
        if entries.count > 12 {
            let oldest = entries.sorted { $0.value.savedAt < $1.value.savedAt }
            for entry in oldest.prefix(entries.count - 12) {
                entries[entry.key] = nil
            }
        }
        var totalTracks = entries.values.reduce(0) { $0 + $1.tracks.count }
        guard totalTracks > Self.maximumTotalTracks, entries.count > 1 else { return }
        let oldest = entries.sorted { $0.value.savedAt < $1.value.savedAt }
        for entry in oldest {
            if totalTracks <= Self.maximumTotalTracks || entries.count <= 1 { break }
            entries[entry.key] = nil
            totalTracks -= entry.value.tracks.count
        }
    }

    func isFresh(_ entry: Entry, now: Date = Date()) -> Bool {
        now.timeIntervalSince(entry.savedAt) < ttl
    }

    func clear() {
        entries.removeAll(keepingCapacity: false)
    }
}

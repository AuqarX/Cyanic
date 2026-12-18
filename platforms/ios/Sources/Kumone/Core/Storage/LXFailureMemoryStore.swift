#if os(iOS)
import Foundation

/// LX 解析失败记忆（Coda 借鉴 #3）：同歌同源同平台
/// 的解析失败跨轮次、跨重启记忆——失败达阈值的
/// 候选在竞速的早期阶段降权跳过（与本轮超时
/// bench 同口径，128k 兜底阶段仍可尝试），解析
/// 成功即清除。带 TTL（7 天）与条目上限（2000，
/// 按最近失败淘汰），落盘于应用支持目录。
@MainActor
final class LXFailureMemoryStore {
    struct Entry: Codable {
        var count = 0
        var lastFailedAt = Date()
    }

    static let shared = LXFailureMemoryStore()

    /// 失败达此次数即 bench（早期阶段跳过）。
    static let benchThreshold = 2
    /// 记忆有效期：超过即视为未失败（源站恢复后
    /// 自动重新参与竞速）。
    static let ttl: TimeInterval = 7 * 24 * 3600
    static let maxEntries = 2000

    private var entries: [String: Entry] = [:]

    private init() {
        if let data = try? Data(contentsOf: Self.fileURL),
           let stored = try? JSONDecoder().decode([String: Entry].self, from: data) {
            entries = stored.filter {
                Date().timeIntervalSince($0.value.lastFailedAt) < Self.ttl
            }
        }
    }

    private func key(sourceID: String, platform: String, trackKey: String) -> String {
        "\(sourceID)|\(platform)|\(trackKey)"
    }

    /// 该候选是否被失败记忆 bench（早期阶段跳过，
    /// 兜底阶段不查本方法）。
    func isBenched(sourceID: String, platform: String, trackKey: String) -> Bool {
        guard let entry = entries[key(sourceID: sourceID, platform: platform, trackKey: trackKey)] else {
            return false
        }
        return entry.count >= Self.benchThreshold
            && Date().timeIntervalSince(entry.lastFailedAt) < Self.ttl
    }

    func recordFailure(sourceID: String, platform: String, trackKey: String) {
        let k = key(sourceID: sourceID, platform: platform, trackKey: trackKey)
        var entry = entries[k] ?? Entry()
        if Date().timeIntervalSince(entry.lastFailedAt) >= Self.ttl {
            entry.count = 0
        }
        entry.count += 1
        entry.lastFailedAt = Date()
        entries[k] = entry
        prune()
        persist()
    }

    /// 解析成功即清除该候选的失败记忆。
    func recordSuccess(sourceID: String, platform: String, trackKey: String) {
        let k = key(sourceID: sourceID, platform: platform, trackKey: trackKey)
        guard entries.removeValue(forKey: k) != nil else { return }
        persist()
    }

    private func prune() {
        let now = Date()
        entries = entries.filter { now.timeIntervalSince($0.value.lastFailedAt) < Self.ttl }
        guard entries.count > Self.maxEntries else { return }
        let sorted = entries.sorted { $0.value.lastFailedAt > $1.value.lastFailedAt }
        entries = Dictionary(uniqueKeysWithValues: Array(sorted.prefix(Self.maxEntries)))
    }

    private func persist() {
        try? FileManager.default.createDirectory(at: Self.directoryURL, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(entries) {
            try? data.write(to: Self.fileURL, options: .atomic)
        }
    }

    private static var directoryURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("EchoMusic", isDirectory: true)
    }

    private static var fileURL: URL {
        directoryURL.appendingPathComponent("lx-failure-memory.json")
    }
}
#endif

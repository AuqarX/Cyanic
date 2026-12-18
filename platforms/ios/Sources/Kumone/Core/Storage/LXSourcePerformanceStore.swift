#if os(iOS)
import Foundation
import Observation

/// Per-source playback statistics used by the "按成功率与速度智能排序"
/// action. The resolve path records every attempt; latency checks
/// from the source manager record too (a latency check is a real
/// resolve). Durations accumulate over successful attempts only, so
/// the average reflects how fast a source actually starts playback.
@MainActor
@Observable
final class LXSourcePerformanceStore {
    struct Stat: Codable, Equatable {
        var attempts = 0
        var successes = 0
        var totalDurationMs = 0
        var lastLatencyMs: Int?
        var updatedAt = Date()

        var successRate: Double {
            attempts > 0 ? Double(successes) / Double(attempts) : 0
        }

        var averageDurationMs: Double {
            successes > 0 ? Double(totalDurationMs) / Double(successes) : .greatestFiniteMagnitude
        }
    }

    static let shared = LXSourcePerformanceStore()

    private(set) var stats: [String: Stat] = [:]

    private init() {
        if let data = try? Data(contentsOf: Self.fileURL),
           let stored = try? JSONDecoder().decode([String: Stat].self, from: data) {
            stats = stored
        }
    }

    func record(sourceID: String, success: Bool, durationMs: Int) {
        var stat = stats[sourceID] ?? Stat()
        stat.attempts += 1
        if success {
            stat.successes += 1
            stat.totalDurationMs += max(durationMs, 0)
            stat.lastLatencyMs = durationMs
        }
        stat.updatedAt = Date()
        stats[sourceID] = stat
        persist()
    }

    func stat(for sourceID: String) -> Stat? {
        stats[sourceID]
    }

    /// How many of the given sources have any recorded statistics.
    func trackedCount(among ids: [String]) -> Int {
        ids.filter { (stats[$0]?.attempts ?? 0) > 0 }.count
    }

    /// Smart order: sources with statistics first (higher success
    /// rate, then lower average duration), sources without any
    /// statistics afterwards in their current relative order.
    func sortedIDs(_ ids: [String]) -> [String] {
        let tracked = ids.enumerated().filter { (stats[$0.element]?.attempts ?? 0) > 0 }
        let untracked = ids.filter { (stats[$0]?.attempts ?? 0) == 0 }
        let orderedTracked = tracked.sorted { lhs, rhs in
            let left = stats[lhs.element] ?? Stat()
            let right = stats[rhs.element] ?? Stat()
            if left.successRate != right.successRate {
                return left.successRate > right.successRate
            }
            if left.averageDurationMs != right.averageDurationMs {
                return left.averageDurationMs < right.averageDurationMs
            }
            return lhs.offset < rhs.offset
        }.map(\.element)
        return orderedTracked + untracked
    }

    private func persist() {
        try? FileManager.default.createDirectory(at: Self.directoryURL, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(stats) {
            try? data.write(to: Self.fileURL, options: .atomic)
        }
    }

    private static var directoryURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("EchoMusic", isDirectory: true)
    }

    private static var fileURL: URL {
        directoryURL.appendingPathComponent("lx-source-performance.json")
    }
}
#endif

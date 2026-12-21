#if os(iOS)
import Foundation
import os.log

// Ported from Coda 0.1.7 `CustomSourceStats.swift` (Wow-CaiCai/Coda,
// AGPL-3.0; see COPYING in the Coda repository), with the CodaChain
// prefix. It replaces the retired LX performance store:
// `LXHostCoordinator` records every real ask's outcome here. The
// The race's entry ordering reads `successRate` / `neverServes`
// (Coda's ask logic), and `CodaChainCustomSourcePriority` stages
// how many entries a resolve starts at once.

/// Per script and platform, how often a lookup worked (to try the likely one
/// first) and which tiers never come back (to stop asking for them).
@MainActor
final class CodaChainCustomSourceStats {
    static let shared = CodaChainCustomSourceStats()

    struct TokenStats: Codable, Equatable {
        var ok = 0
        var miss = 0
        var lastMiss: Date?
        // fix227 item 4: misses inside the current
        // 24 h window, so `neverServes` judges the
        // day's record (3+ misses within 24 h), not a
        // lifetime total with a recent last miss.
        var windowMiss = 0
        var windowStart: Date?

        init() {}

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            ok = try container.decodeIfPresent(Int.self, forKey: .ok) ?? 0
            miss = try container.decodeIfPresent(Int.self, forKey: .miss) ?? 0
            lastMiss = try container.decodeIfPresent(Date.self, forKey: .lastMiss)
            windowMiss = try container.decodeIfPresent(Int.self, forKey: .windowMiss) ?? 0
            windowStart = try container.decodeIfPresent(Date.self, forKey: .windowStart)
        }

        private enum CodingKeys: String, CodingKey {
            case ok, miss, lastMiss, windowMiss, windowStart
        }
    }

    struct PlatformStats: Codable, Equatable {
        var ok = 0
        var miss = 0
        var tokens: [String: TokenStats] = [:]
    }

    struct Entry: Codable, Equatable {
        var platforms: [String: PlatformStats] = [:]
        var lastUsed: Date?
    }

    private(set) var entries: [String: Entry] = [:]
    private let fileURL: URL
    private var saveTask: Task<Void, Never>?
    private static let log = Logger(subsystem: "cyanic.custom-source", category: "stats")

    init(fileURL: URL = CodaChainCustomSourceStore.customSourcesDirectory.appendingPathComponent("usage.json")) {
        self.fileURL = fileURL
        if let data = try? Data(contentsOf: fileURL),
           let stored = try? JSONDecoder().decode([String: Entry].self, from: data) {
            // Scripts not used for a month are gone or forgotten.
            let cutoff = Date().addingTimeInterval(-30 * 24 * 3600)
            entries = stored.filter { ($0.value.lastUsed ?? .distantPast) > cutoff }
        }
    }

    /// What a request found, for ranking platforms and tiers; nil records nothing.
    func note(_ id: String, platform: String, token: String, found: Bool?) {
        guard let found else { return }
        var stats = entries[id, default: Entry()].platforms[platform] ?? PlatformStats()
        var tier = stats.tokens[token] ?? TokenStats()
        if found {
            stats.ok += 1
            tier.ok += 1
        } else {
            stats.miss += 1
            tier.miss += 1
            let now = Date()
            tier.lastMiss = now
            if let start = tier.windowStart,
               now.timeIntervalSince(start) < 24 * 3600 {
                tier.windowMiss += 1
            } else {
                tier.windowStart = now
                tier.windowMiss = 1
            }
        }
        stats.tokens[token] = tier
        entries[id, default: Entry()].platforms[platform] = stats
        entries[id]?.lastUsed = Date()
        scheduleSave()
    }

    /// How likely a lookup on this platform is to work, from 0 to 1; one half
    /// when nothing is known.
    func successRate(_ id: String, platform: String) -> Double {
        guard let stats = entries[id]?.platforms[platform] else { return 0.5 }
        return Double(stats.ok + 1) / Double(stats.ok + stats.miss + 2)
    }

    /// A tier the script declares but has never served here, missed three
    /// times within 24 hours: not asked for again until the window passes
    /// (fix227 item 4: the window counts misses inside 24 h, and the
    /// stop applies to every tier, the last one included).
    func neverServes(_ id: String, platform: String, token: String) -> Bool {
        guard let tier = entries[id]?.platforms[platform]?.tokens[token] else { return false }
        guard tier.ok == 0, tier.windowMiss >= 3, let start = tier.windowStart else { return false }
        return Date().timeIntervalSince(start) < 24 * 3600
    }

    // MARK: - Storage

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self else { return }
            self.save()
        }
    }

    private func save() {
        do {
            let data = try JSONEncoder().encode(entries)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            Self.log.error("save stats error=\(error.localizedDescription, privacy: .public)")
        }
    }
}
#endif

/// How eagerly a resolve starts its entries (Coda
/// `CustomSourcePriority`): a user tap starts two entries and
/// hedges after a second (the playback race itself starts them
/// all at once — `LXHostCoordinator` applies Coda's override),
/// a prefetch starts one and hedges after two seconds, a
/// background resolve starts one and only starts another on
/// failure. The current priority rides a task-local so nested
/// resolves inherit the caller's eagerness.
enum CodaChainCustomSourcePriority: Int, Sendable {
    case background = 0
    case prefetch = 1
    case user = 2

    @TaskLocal static var current: CodaChainCustomSourcePriority = .user

    /// (entries started at once, hedge seconds) for `QualityRace`.
    var staging: (initial: Int, hedge: TimeInterval?) {
        switch self {
        case .user: return (2, 1)
        case .prefetch: return (1, 2)
        case .background: return (1, nil)
        }
    }
}

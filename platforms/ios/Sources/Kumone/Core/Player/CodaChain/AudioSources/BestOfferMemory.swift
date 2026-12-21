#if os(iOS)
import Foundation
import os.log

// 移植自 Coda 0.1.7 `BestOfferMemory.swift`。适配点：
// - 键由 Coda 的 Int trackID 改为 Cyanic `playbackKey`（跨平台 ID
//   会撞车，裸 id 不能作身份）。
// - Cyanic `AudioQuality` 未声明 Codable，Goal 以 rawValue 落盘。
// - 有效期沿用 Coda `AudioCache.bestLifetime`（3 天）；rank 走
//   `AudioSourceTiers.rank(token:)`。

/// For each song, the best tier the sources had for a playback
/// goal, as the last full resolution found it. A local copy at
/// least that good plays without asking the sources again until
/// the answer goes stale: a download of a song no source has at
/// the expected tier does not start a race every time it plays.
actor BestOfferMemory {
    static let shared = BestOfferMemory()

    struct Offer: Codable, Equatable, Sendable {
        var wantedRaw: String
        var strict: Bool
        var spatial: Bool
        /// The LX token the winning stream served; nil when unknown.
        var best: String?
        var checkedAt: Date
        // fix227 item 3: who served the best tier, so
        // a fresh memory can lock the next pre-resolve
        // straight to that source instead of running
        // the ladder again. `sourceRaw` is the
        // winner's `AudioSourceID`; the pin fields
        // name the custom script/platform/token when
        // the winner was a custom source.
        var sourceRaw: String?
        var pinSourceID: String?
        var pinSourceName: String?
        var pinPlatform: String?
        var pinToken: String?

        var goal: QualityRace.Goal {
            QualityRace.Goal(
                wanted: AudioQuality(rawValue: wantedRaw) ?? .standard,
                strict: strict, spatial: spatial)
        }

        /// The remembered custom pin, when the winner
        /// was a custom source.
        var pin: CustomSourcePin? {
            guard let pinSourceID, let pinSourceName,
                  let pinPlatform, let pinToken else { return nil }
            return CustomSourcePin(
                sourceID: pinSourceID, sourceName: pinSourceName,
                platform: pinPlatform, token: pinToken)
        }

        init(goal: QualityRace.Goal, best: String?, checkedAt: Date,
             sourceRaw: String? = nil, pin: CustomSourcePin? = nil) {
            wantedRaw = goal.wanted.rawValue
            strict = goal.strict
            spatial = goal.spatial
            self.best = best
            self.checkedAt = checkedAt
            self.sourceRaw = sourceRaw
            pinSourceID = pin?.sourceID
            pinSourceName = pin?.sourceName
            pinPlatform = pin?.platform
            pinToken = pin?.token
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            wantedRaw = try container.decodeIfPresent(String.self, forKey: .wantedRaw) ?? AudioQuality.standard.rawValue
            strict = try container.decodeIfPresent(Bool.self, forKey: .strict) ?? false
            spatial = try container.decodeIfPresent(Bool.self, forKey: .spatial) ?? false
            best = try container.decodeIfPresent(String.self, forKey: .best)
            checkedAt = try container.decodeIfPresent(Date.self, forKey: .checkedAt) ?? .distantPast
            sourceRaw = try container.decodeIfPresent(String.self, forKey: .sourceRaw)
            pinSourceID = try container.decodeIfPresent(String.self, forKey: .pinSourceID)
            pinSourceName = try container.decodeIfPresent(String.self, forKey: .pinSourceName)
            pinPlatform = try container.decodeIfPresent(String.self, forKey: .pinPlatform)
            pinToken = try container.decodeIfPresent(String.self, forKey: .pinToken)
        }

        private enum CodingKeys: String, CodingKey {
            case wantedRaw, strict, spatial, best, checkedAt
            case sourceRaw, pinSourceID, pinSourceName, pinPlatform, pinToken
        }
    }

    /// How long an offer stays believable (Coda's bestLifetime).
    static let lifetime: TimeInterval = 3 * 24 * 3600
    /// Songs remembered at most; the oldest go first.
    static let capacity = 3000

    private var offers: [String: Offer] = [:]
    private let fileURL: URL?
    /// Pending debounced write (perf fix 1.3): a burst of
    /// records coalesces into one encode+write, mirroring
    /// `CodaChainCustomSourceStats.scheduleSave`.
    private var saveTask: Task<Void, Never>?
    private nonisolated static let log = Logger(subsystem: "cyanic.audio-source", category: "best-offer")

    /// - Parameter fileURL: nil keeps the answers in memory only (tests).
    init(fileURL: URL? = BestOfferMemory.defaultFileURL, now: Date = Date()) {
        self.fileURL = fileURL
        if let fileURL {
            // The directory is created once here, not on
            // every save (perf fix 1.3).
            try? FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let data = try? Data(contentsOf: fileURL),
               let stored = try? JSONDecoder().decode([String: Offer].self, from: data) {
                offers = stored.filter { now.timeIntervalSince($0.value.checkedAt) < Self.lifetime }
            }
        }
    }

    private static var defaultFileURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("EchoMusic", isDirectory: true)
            .appendingPathComponent("Playback", isDirectory: true)
            .appendingPathComponent("best-offers.json")
    }

    /// A full resolution for `goal` chose a stream serving `best`.
    func record(playbackKey: String, goal: QualityRace.Goal, best: String?,
                sourceRaw: String? = nil, pin: CustomSourcePin? = nil,
                now: Date = Date()) {
        offers[playbackKey] = Offer(
            goal: goal, best: best, checkedAt: now,
            sourceRaw: sourceRaw, pin: pin)
        if offers.count > Self.capacity {
            let oldest = offers.sorted { $0.value.checkedAt < $1.value.checkedAt }
                .prefix(offers.count - Self.capacity)
            for (key, _) in oldest { offers[key] = nil }
        }
        scheduleSave()
    }

    /// The lowest rank a local copy needs to be as good as anything
    /// the sources had for `goal`; nil when nothing recent is known.
    func floor(playbackKey: String, goal: QualityRace.Goal, now: Date = Date()) -> Int? {
        guard let offer = offers[playbackKey],
              now.timeIntervalSince(offer.checkedAt) < Self.lifetime,
              offer.goal.covers(goal) else { return nil }
        return AudioSourceTiers.rank(token: offer.best) ?? -1
    }

    /// The remembered offer as the contract type, when recent and
    /// covering `goal`.
    func bestOffer(playbackKey: String, goal: QualityRace.Goal, now: Date = Date()) -> BestOffer? {
        guard let offer = offers[playbackKey],
              now.timeIntervalSince(offer.checkedAt) < Self.lifetime,
              offer.goal.covers(goal) else { return nil }
        return BestOffer(
            quality: offer.best.flatMap { AudioQuality(lxType: $0) },
            qualityToken: offer.best,
            checkedAt: offer.checkedAt,
            floorRank: AudioSourceTiers.rank(token: offer.best) ?? -1)
    }

    /// The remembered offer for a lock (fix227 item
    /// 3): recent, covering `goal`, and naming who
    /// served the best tier. A memory without a
    /// source (recorded before fix227) cannot lock —
    /// the caller runs the full ladder and the fresh
    /// record replaces it.
    func lockOffer(playbackKey: String, goal: QualityRace.Goal,
                   now: Date = Date()) -> Offer? {
        guard let offer = offers[playbackKey],
              now.timeIntervalSince(offer.checkedAt) < Self.lifetime,
              offer.goal.covers(goal),
              offer.sourceRaw != nil else { return nil }
        return offer
    }

    func removeAll() {
        offers.removeAll()
        persist()
    }

    /// Debounced write (perf fix 1.3): every successful
    /// resolution used to re-encode and rewrite the whole
    /// offer table inside the actor, queueing floor/bestOffer
    /// lookups behind it. Records now coalesce for 2 s and
    /// the encode+write runs detached, so the actor stays
    /// free for lookups.
    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self else { return }
            await self.persist()
        }
    }

    private func persist() {
        saveTask?.cancel()
        saveTask = nil
        guard let fileURL else { return }
        let snapshot = offers
        Task.detached(priority: .utility) {
            do {
                try JSONEncoder().encode(snapshot).write(to: fileURL, options: .atomic)
            } catch {
                Self.log.error("save best offers error=\(error.localizedDescription, privacy: .public)")
            }
        }
    }
}
#endif

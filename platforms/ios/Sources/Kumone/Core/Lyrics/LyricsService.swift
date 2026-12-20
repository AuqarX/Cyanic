import Foundation
#if os(iOS)
import UIKit
#endif

/// Cyanic lyric pipeline (fix175): five self-built
/// sources (NetEase plugin seam, QQ plugin, Kugou KRC,
/// AMLL TTML/LYS, LRCLIB) raced with measured-coverage
/// ranking, a two-level cache with negative entries, and
/// a pure-music verdict gated on every attempted source
/// settling without a hard failure.
@MainActor
final class LyricsService {
    private struct FetchEvent: Sendable {
        let source: LyricSource
        let candidate: CyanicLyricCandidate?
        let outcome: CyanicSourceOutcome
        let neteasePayload: NeteaseLyricPayload?
    }

    private struct PublishKey: Sendable {
        let tier: Int
        let score: Double
    }

    private let neteaseLyrics: @Sendable (Int) async throws -> NeteaseLyricPayload
    private let settings: AppSettings
    private let cache = CyanicLyricsCache()

    /// True when the most recent automatic load ran in the
    /// background and deferred supplemental lyric sources
    /// because the track's own platform already supplied
    /// substantive lyrics. The store re-runs the load on
    /// return to the foreground so the deferred quality
    /// upgrade still lands for the playing track.
    private(set) var lastLoadDeferredSupplemental = false

    private var isInBackground: Bool {
        #if os(iOS)
        UIApplication.shared.applicationState == .background
        #else
        false
        #endif
    }

    init(
        settings: AppSettings,
        neteaseLyrics: @escaping @Sendable (Int) async throws -> NeteaseLyricPayload
    ) {
        self.neteaseLyrics = neteaseLyrics
        self.settings = settings
    }

    func load(
        for song: LyricsSongMetadata,
        onUpdate: @MainActor (ResolvedLyrics) -> Void
    ) async throws -> ResolvedLyrics {
        lastLoadDeferredSupplemental = false
        let preference = settings.lyricsSourcePreference
        let cacheKey = makeCacheKey(song: song, preference: preference)

        if preference == .custom {
            guard let source = settings.customLyrics.selected else {
                throw URLError(.badURL)
            }
            if case .resolved(let cached) = cache.get(cacheKey) {
                onUpdate(cached)
                return cached
            }
            let resolved = try await CustomLyricsClient.load(source, for: song)
            cache.put(resolved, for: cacheKey)
            onUpdate(resolved)
            return resolved
        }

        var latest: ResolvedLyrics?
        var latestKey: PublishKey?
        switch cache.get(cacheKey) {
        case .resolved(let cached):
            latest = cached
            latestKey = await publishKey(forCached: cached, song: song)
            onUpdate(cached)
        case .negative:
            throw LyricSourceError.noLyrics
        case .none:
            break
        }

        let attempted = attemptedSources(preference: preference, song: song)
        var outcomes: [LyricSource: CyanicSourceOutcome] = [:]
        for source in [LyricSource.netease, .qqMusic, .kugou, .amll, .lrclib] {
            outcomes[source] = .skipped
        }
        var candidates: [CyanicLyricCandidate] = []
        var neteasePayload: NeteaseLyricPayload?
        var lastRanked: [CyanicRankedCandidate] = []
        var raceWinner: ResolvedLyrics?

        // Own-platform source first in automatic mode, so
        // lyrics appear without waiting for cross-platform
        // lookups. The pure-music gate stays closed until
        // every attempted source settles.
        var remaining = attempted
        if preference == .automatic, let own = ownSource(attempted: attempted, song: song) {
            let event = await Self.fetch(
                source: own, song: song, neteaseLyrics: neteaseLyrics
            )
            apply(event, outcomes: &outcomes, candidates: &candidates, neteasePayload: &neteasePayload)
            remaining.remove(own)
            let ranked = await rankOffMain(candidates: candidates, song: song)
            lastRanked = ranked.ranked
            raceWinner = ranked.winner
            publish(
                winner: ranked.winner, ranked: ranked.ranked,
                into: &latest, key: &latestKey, onUpdate: onUpdate
            )
            try Task.checkCancellation()

            // Background energy gate: when the own source
            // already supplied substantive lyrics, the
            // remaining cross-platform lookups are deferred
            // to the next foreground load. AMLL still runs:
            // it is a single exact-ID lookup carrying the
            // word timings the lock screen shows. When the
            // own source produced nothing substantive,
            // every supplemental source still runs.
            let ownHasSubstantive = event.candidate.map {
                CyanicLyricsRanking.hasSubstantiveLines($0.lines)
            } ?? false
            if isInBackground && ownHasSubstantive {
                lastLoadDeferredSupplemental = true
                remaining = remaining.intersection([.amll])
                for source in attempted where !remaining.contains(source) && source != own {
                    outcomes[source] = .skipped
                }
            }
        }

        if !remaining.isEmpty {
            let seam = neteaseLyrics
            await withTaskGroup(of: FetchEvent.self) { group in
                for source in remaining {
                    group.addTask {
                        await Self.fetch(source: source, song: song, neteaseLyrics: seam)
                    }
                }
                for await event in group {
                    guard !Task.isCancelled else { continue }
                    apply(
                        event, outcomes: &outcomes,
                        candidates: &candidates, neteasePayload: &neteasePayload
                    )
                    let ranked = await rankOffMain(candidates: candidates, song: song)
                    lastRanked = ranked.ranked
                    raceWinner = ranked.winner
                    publish(
                        winner: ranked.winner, ranked: ranked.ranked,
                        into: &latest, key: &latestKey, onUpdate: onUpdate
                    )
                }
            }
            try Task.checkCancellation()
        }

        // Explicit AMLL mode carries no pure-music evidence
        // of its own; borrow the NetEase payload for the
        // verdict only (it never joins the ranking), so an
        // instrumental track still reads as pure music
        // instead of falling through to the fallback legs.
        var verdictFetchFailed = false
        if preference == .amll, neteasePayload == nil, song.id > 0 {
            do {
                neteasePayload = try await neteaseLyrics(song.id)
            } catch {
                verdictFetchFailed = true
            }
            try Task.checkCancellation()
        }

        let gateAllowed = attempted.allSatisfy { outcomes[$0] != .failed }
            && !verdictFetchFailed
        let qqLines = candidates.first { $0.source == .qqMusic }?.lines ?? []

        if let latest, !latest.isPureMusic {
            if raceWinner != nil && !lastLoadDeferredSupplemental {
                cache.put(latest, for: cacheKey)
            }
            logVerdict(
                song: song, outcomes: outcomes,
                ranked: lastRanked, resolved: latest,
                gateAllowed: gateAllowed,
                neteasePayload: neteasePayload, qqLines: qqLines
            )
            return latest
        }

        if let pureMusic = CyanicLyricsRanking.resolvePureMusic(
            gateAllowed: gateAllowed,
            neteasePayload: neteasePayload,
            qqLines: qqLines
        ) {
            latest = pureMusic
            onUpdate(pureMusic)
            if !lastLoadDeferredSupplemental {
                cache.put(pureMusic, for: cacheKey)
            }
            logVerdict(
                song: song, outcomes: outcomes,
                ranked: lastRanked, resolved: pureMusic,
                gateAllowed: gateAllowed,
                neteasePayload: neteasePayload, qqLines: qqLines
            )
            return pureMusic
        }

        // A cached pure-music verdict under the same key
        // stands even when this run's sources hard-failed.
        if let latest {
            logVerdict(
                song: song, outcomes: outcomes,
                ranked: lastRanked, resolved: latest,
                gateAllowed: gateAllowed,
                neteasePayload: neteasePayload, qqLines: qqLines
            )
            return latest
        }

        let hasEvidence = CyanicLyricsRanking.hasPureMusicEvidence(
            neteasePayload: neteasePayload, qqLines: qqLines
        )
        if gateAllowed && !hasEvidence && !lastLoadDeferredSupplemental {
            cache.putNegative(for: cacheKey)
        }
        logVerdict(
            song: song, outcomes: outcomes,
            ranked: lastRanked, resolved: nil,
            gateAllowed: gateAllowed,
            neteasePayload: neteasePayload, qqLines: qqLines
        )
        throw LyricSourceError.noLyrics
    }

    // MARK: - Source selection

    private func attemptedSources(
        preference: LyricSourcePreference,
        song: LyricsSongMetadata
    ) -> Set<LyricSource> {
        switch preference {
        case .automatic:
            var attempted: Set<LyricSource> = []
            if song.id > 0 { attempted.insert(.netease) }
            if settings.lyricsQQMusicSourceEnabled { attempted.insert(.qqMusic) }
            if settings.lyricsKugouSourceEnabled { attempted.insert(.kugou) }
            if settings.lyricsAMLLSourceEnabled { attempted.insert(.amll) }
            if settings.lyricsLRCLIBSourceEnabled { attempted.insert(.lrclib) }
            return attempted
        case .amll:
            return [.amll]
        case .netease:
            return [.netease]
        case .qqMusic:
            return [.qqMusic]
        case .custom:
            return []
        }
    }

    private func ownSource(
        attempted: Set<LyricSource>,
        song: LyricsSongMetadata
    ) -> LyricSource? {
        if attempted.contains(.netease) { return .netease }
        if attempted.contains(.qqMusic), song.qqSongMid != nil { return .qqMusic }
        if attempted.contains(.kugou), song.kugouHash != nil { return .kugou }
        return nil
    }

    private func makeCacheKey(
        song: LyricsSongMetadata,
        preference: LyricSourcePreference
    ) -> CyanicLyricsCacheKey {
        CyanicLyricsCacheKey(
            song: song,
            preference: preference,
            amllEnabled: settings.lyricsAMLLSourceEnabled,
            qqEnabled: settings.lyricsQQMusicSourceEnabled,
            kugouEnabled: settings.lyricsKugouSourceEnabled,
            lrclibEnabled: settings.lyricsLRCLIBSourceEnabled,
            neteaseSupply: pluginSupply(for: .netease),
            qqSupply: pluginSupply(for: .qq),
            customSourceID: preference == .custom
                ? settings.customLyrics.selected.map {
                    "\($0.id.uuidString)#\(Self.templateFingerprint($0.template))"
                }
                : nil
        )
    }

    /// FNV-1a fingerprint of a custom source template, so
    /// editing the template of the same source (UUID
    /// unchanged) still changes the cache key.
    private static func templateFingerprint(_ template: String) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in template.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return String(hash, radix: 16)
    }

    private func pluginSupply(for provider: MusicProvider) -> String? {
        guard PluginManager.shared.canFetchLyrics(provider: provider) else { return nil }
        return PluginManager.shared.owner(ofSource: provider.rawValue)
            .map { "\($0.id)@\($0.manifest.version)" }
    }

    // MARK: - Fetch dispatch (off-main)

    private nonisolated static func fetch(
        source: LyricSource,
        song: LyricsSongMetadata,
        neteaseLyrics: @Sendable (Int) async throws -> NeteaseLyricPayload
    ) async -> FetchEvent {
        switch source {
        case .netease:
            let result = await CyanicLyricsFetchers.netease(song: song, using: neteaseLyrics)
            return FetchEvent(
                source: source, candidate: result.candidate,
                outcome: result.outcome, neteasePayload: result.payload
            )
        case .qqMusic:
            let result = await CyanicLyricsFetchers.qq(song: song)
            return FetchEvent(
                source: source, candidate: result.candidate,
                outcome: result.outcome, neteasePayload: nil
            )
        case .kugou:
            let result = await CyanicLyricsFetchers.kugou(song: song)
            return FetchEvent(
                source: source, candidate: result.candidate,
                outcome: result.outcome, neteasePayload: nil
            )
        case .amll:
            let result = await CyanicLyricsFetchers.amll(song: song)
            return FetchEvent(
                source: source, candidate: result.candidate,
                outcome: result.outcome, neteasePayload: nil
            )
        case .lrclib:
            let result = await CyanicLyricsFetchers.lrclib(song: song)
            return FetchEvent(
                source: source, candidate: result.candidate,
                outcome: result.outcome, neteasePayload: nil
            )
        case .custom, .local, .echoPlatform:
            return FetchEvent(
                source: source, candidate: nil,
                outcome: .skipped, neteasePayload: nil
            )
        }
    }

    private func apply(
        _ event: FetchEvent,
        outcomes: inout [LyricSource: CyanicSourceOutcome],
        candidates: inout [CyanicLyricCandidate],
        neteasePayload: inout NeteaseLyricPayload?
    ) {
        outcomes[event.source] = event.outcome
        if let candidate = event.candidate {
            candidates.removeAll { $0.source == event.source }
            candidates.append(candidate)
        }
        if let payload = event.neteasePayload {
            neteasePayload = payload
        }
    }

    // MARK: - Ranking and publishing

    /// Parsing already happened inside the fetchers off
    /// the main actor; ranking also runs detached so the
    /// track-change frame never pays for it.
    private func rankOffMain(
        candidates: [CyanicLyricCandidate],
        song: LyricsSongMetadata
    ) async -> (winner: ResolvedLyrics?, ranked: [CyanicRankedCandidate]) {
        await Task.detached(priority: .userInitiated) {
            CyanicLyricsRanking.rank(candidates: candidates, song: song)
        }.value
    }

    /// Monotonic publish: a new winner replaces the
    /// current one when its (tier, score) is not worse
    /// and its content actually changed, so the displayed
    /// lyrics never regress mid-race but same-key upgrades
    /// (translation / romanization completion from a
    /// later donor) still land.
    private func publish(
        winner: ResolvedLyrics?,
        ranked: [CyanicRankedCandidate],
        into latest: inout ResolvedLyrics?,
        key: inout PublishKey?,
        onUpdate: @MainActor (ResolvedLyrics) -> Void
    ) {
        guard let winner, let best = ranked.first else { return }
        let newKey = PublishKey(tier: best.tier, score: best.score)
        if let current = key {
            let notWorse = newKey.tier < current.tier
                || (newKey.tier == current.tier && newKey.score >= current.score)
            guard notWorse, winner != latest else { return }
        }
        latest = winner
        key = newKey
        onUpdate(winner)
    }

    /// Publish key for a cache hit, derived by ranking
    /// the cached lines as a single candidate. A cached
    /// pure-music verdict gets the weakest key so any
    /// substantive winner replaces it.
    private func publishKey(
        forCached cached: ResolvedLyrics,
        song: LyricsSongMetadata
    ) async -> PublishKey {
        guard !cached.isPureMusic else {
            return PublishKey(tier: Int.max, score: -1)
        }
        let synthetic = CyanicLyricCandidate(
            source: cached.source,
            lines: cached.lines,
            matchScore: 1.0,
            candidateDurationSeconds: nil,
            note: "缓存"
        )
        let ranked = await rankOffMain(candidates: [synthetic], song: song)
        guard let best = ranked.ranked.first else {
            return PublishKey(tier: Int.max, score: -1)
        }
        return PublishKey(tier: best.tier, score: best.score)
    }

    // MARK: - Diagnostics

    private func logVerdict(
        song: LyricsSongMetadata,
        outcomes: [LyricSource: CyanicSourceOutcome],
        ranked: [CyanicRankedCandidate],
        resolved: ResolvedLyrics?,
        gateAllowed: Bool,
        neteasePayload: NeteaseLyricPayload?,
        qqLines: [LyricLine]
    ) {
        func describe(_ outcome: CyanicSourceOutcome?) -> String {
            switch outcome {
            case .responded: return "有响应"
            case .empty: return "明确无歌词"
            case .failed: return "失败"
            case .skipped, nil: return "未尝试"
            }
        }
        var neteaseDetail = describe(outcomes[.netease])
        if let payload = neteasePayload {
            let yrcCount = payload.yrc?.count ?? 0
            let lrcCount = payload.lrc?.count ?? 0
            neteaseDetail += "(yrc \(yrcCount)字/lrc \(lrcCount)字"
            if payload.isPureMusic { neteaseDetail += "/官方纯音乐" }
            if payload.neteaseNoLyrics { neteaseDetail += "/未收录" }
            neteaseDetail += ")"
        }
        let verdict: String
        if let resolved, resolved.isPureMusic {
            verdict = "纯音乐（官方确认）"
        } else if let resolved {
            if let best = ranked.first {
                verdict = "\(resolved.source.title) \(resolved.lines.count)行 tier\(best.tier) 覆盖\(String(format: "%.2f", best.coverage)) 分\(String(format: "%.1f", best.score))"
            } else {
                verdict = "\(resolved.source.title) \(resolved.lines.count)行（缓存）"
            }
        } else if CyanicLyricsRanking.hasPureMusicEvidence(
            neteasePayload: neteasePayload, qqLines: qqLines
        ) {
            verdict = gateAllowed ? "纯音乐证据未判定" : "纯音乐被拦截（有源失败，待重试）"
        } else {
            verdict = "无歌词"
        }
        let rankingDetail = ranked.map { entry in
            "\(entry.candidate.source.title)[\(entry.note)]"
        }.joined(separator: " ")
        DiagnosticLogStore.shared.append(
            level: .info,
            category: "歌词",
            message: "歌词判定",
            detail: "\(song.title) · \(song.artist) · 网易云 \(neteaseDetail) · QQ \(describe(outcomes[.qqMusic])) · 酷狗 \(describe(outcomes[.kugou])) · AMLL \(describe(outcomes[.amll])) · LRCLIB \(describe(outcomes[.lrclib])) · 判定：\(verdict)\(rankingDetail.isEmpty ? "" : " · 排名：\(rankingDetail)")",
            runCategory: .lyrics)
    }
}

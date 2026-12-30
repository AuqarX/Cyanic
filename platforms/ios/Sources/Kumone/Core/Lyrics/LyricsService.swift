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
        for inputSong: LyricsSongMetadata,
        onUpdate: @MainActor (ResolvedLyrics) -> Void
    ) async throws -> ResolvedLyrics {
        // ID-direct first: enrich with mapped counterpart
        // IDs resolved by an earlier strict search match,
        // so NetEase/QQ/Kugou/AMLL fetch by exact ID.
        let song = CyanicLyricIDMapping.shared.enriched(inputSong)
        // fix222 面 C：取词并发计数（电池报告 §3.1-7
        // 峰值上下文）——load 入口 +1、出口 -1（defer
        // 覆盖全部 return/throw 路径，含缓存短路与
        // 纯音乐判定内的补取）。
        BatteryUsageStore.memoryContextFlags.adjustLyricsInFlight(by: 1)
        defer { BatteryUsageStore.memoryContextFlags.adjustLyricsInFlight(by: -1) }
        lastLoadDeferredSupplemental = false
        let preference = settings.lyricsSourcePreference
        let manualSource = preference.source
        let cacheKey = makeCacheKey(song: song, preference: preference)

        var latest: ResolvedLyrics?
        var latestKey: PublishKey?
        switch cache.get(cacheKey) {
        case .resolved(let cached):
            // fix222 面 C：取词缓存命中分桶（电池报告
            // §3.1-5）。resolved 与 negative 都由缓存
            // 直接应答（不发网络），记 hit；none 记 miss。
            BatteryUsageStore.shared.recordLyricsCache(hit: true)
            latest = cached
            latestKey = await publishKey(forCached: cached, song: song)
            onUpdate(cached)
            // fix222 面 C：逐字已达标短路——缓存胜者已
            // 是 tier 0（逐字覆盖率 ≥0.85）时不再补抓
            // 其余源整轮竞速（改前命中也整轮重跑五源）。
            // 手动钉源时不短路：fix178 语义要求钉源
            // 本轮新鲜应答强发布。缓存 TTL（30 天）
            // 到期后自然重竞速升级。
            if manualSource == nil, latestKey?.tier == 0 {
                return cached
            }
        case .negative:
            BatteryUsageStore.shared.recordLyricsCache(hit: true)
            throw LyricSourceError.noLyrics
        case .none:
            BatteryUsageStore.shared.recordLyricsCache(hit: false)
            break
        }

        var outcomes: [LyricSource: CyanicSourceOutcome] = [:]
        for source in [LyricSource.netease, .qqMusic, .kugou, .amll, .lrclib] {
            outcomes[source] = .skipped
        }
        var candidates: [CyanicLyricCandidate] = []
        var neteasePayload: NeteaseLyricPayload?
        var lastRanked: [CyanicRankedCandidate] = []
        var raceWinner: ResolvedLyrics?
        // fix178: a manually pinned source that yielded
        // nothing; the automatic race below then supplies
        // the lyrics and the winner is stamped with it.
        var fallbackFrom: LyricSource?

        // Manual preference (fix178): the pinned source
        // runs first and its substantive result is final,
        // whatever tier another source might have reached.
        // Only a pinned source with no substantive result
        // falls back to the automatic race, which then
        // covers the automatic set plus the pinned source
        // (already settled, never refetched).
        let attempted: Set<LyricSource>
        var remaining: Set<LyricSource>
        if let manualSource {
            attempted = automaticSources(song: song).union([manualSource])
            let event = await Self.fetch(
                source: manualSource, song: song, neteaseLyrics: neteaseLyrics
            )
            apply(event, outcomes: &outcomes, candidates: &candidates, neteasePayload: &neteasePayload)
            try Task.checkCancellation()
            let ranked = await rankOffMain(candidates: candidates, song: song)
            lastRanked = ranked.ranked
            if let winner = ranked.winner, let best = ranked.ranked.first {
                // Force-publish over any cached fallback
                // winner: the pinned source answering now
                // outranks a previous run's fallback.
                latest = winner
                latestKey = PublishKey(tier: best.tier, score: best.score)
                raceWinner = winner
                onUpdate(winner)
                cache.put(winner, for: cacheKey)
                logVerdict(
                    song: song, outcomes: outcomes,
                    ranked: lastRanked, resolved: winner,
                    gateAllowed: outcomes[manualSource] != .failed,
                    neteasePayload: neteasePayload,
                    qqLines: candidates.first { $0.source == .qqMusic }?.lines ?? [],
                    fallbackFrom: nil
                )
                return winner
            }
            // A pinned NetEase instrumental flag does not
            // settle the load here (fix178 review): like
            // the automatic flow, pure music is the last
            // verdict, so substantive lyrics from the
            // fallback race still win and the race-end
            // adjudication stamps the fallback.
            fallbackFrom = manualSource
            remaining = attempted.subtracting([manualSource])
        } else {
            attempted = automaticSources(song: song)
            remaining = attempted
        }

        // Own-platform source first in the automatic
        // race, so lyrics appear without waiting for
        // cross-platform lookups. The pure-music gate
        // stays closed until every attempted source
        // settles.
        if let own = ownSource(attempted: remaining, song: song) {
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
                fallbackFrom: fallbackFrom,
                into: &latest, key: &latestKey, onUpdate: onUpdate
            )
            try Task.checkCancellation()

            // fix222 面 C：逐字达标短路（竞速中）——当前
            // 最佳已 tier 0（覆盖率 ≥0.85）且网易云捐赠
            // 层已落定（网易云已应答/未参加/已有候选，
            // 翻译与罗马音补全不再等它）时，其余源不再
            // 补抓。未应答源记 skipped（非 failed），
            // 纯音乐门不受影响（已有逐字胜者时纯音乐
            // 裁定本就不达）。改前五源恒跑满。
            let donorSettled = !attempted.contains(.netease)
                || outcomes[.netease] != .skipped
                || candidates.contains { $0.source == .netease }
            if lastRanked.first?.tier == 0 && donorSettled {
                for source in remaining {
                    outcomes[source] = .skipped
                }
                remaining = []
            }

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
                // The pinned source already settled in the
                // manual phase; its outcome (including a
                // hard failure closing the pure-music
                // gate) must survive the deferral marking.
                for source in attempted
                where !remaining.contains(source) && source != own && source != manualSource {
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
                        fallbackFrom: fallbackFrom,
                        into: &latest, key: &latestKey, onUpdate: onUpdate
                    )
                    // fix222 面 C：逐字达标短路（竞速中）——
                    // 最佳已 tier 0 且网易云捐赠层落定时
                    // 取消其余在飞源，不再等跑满。被取消
                    // 源的事件不 apply（outcomes 保持
                    // skipped），纯音乐门不误关。
                    let donorSettled = !attempted.contains(.netease)
                        || outcomes[.netease] != .skipped
                        || candidates.contains { $0.source == .netease }
                    if lastRanked.first?.tier == 0 && donorSettled {
                        group.cancelAll()
                        break
                    }
                }
            }
            try Task.checkCancellation()

            // 若 AMLL 因原曲缺少跨平台 ID 而被跳过，复用 QQ/网易云搜索到的 ID 补查一次 TTML
            // （只限原曲确实缺 ID 的情况，避免并发短跳取消后重复请求 AMLL）
            if outcomes[.amll] == .skipped, remaining.contains(.amll),
               song.id <= 0, CyanicLyricsFetchers.normalizedText(song.qqSongMid) == nil {
                let resolvedQQMid = candidates.compactMap(\.resolvedQQMid).first
                let resolvedWyID = candidates.compactMap(\.resolvedNeteaseID).first
                if resolvedQQMid != nil || resolvedWyID != nil {
                    let enrichedSong = song.withResolvedIDs(
                        neteaseID: resolvedWyID,
                        qqMid: resolvedQQMid
                    )
                    let amllEvent = await Self.fetch(
                        source: .amll, song: enrichedSong, neteaseLyrics: seam
                    )
                    if !Task.isCancelled {
                        apply(
                            amllEvent, outcomes: &outcomes,
                            candidates: &candidates, neteasePayload: &neteasePayload
                        )
                        let ranked = await rankOffMain(candidates: candidates, song: song)
                        lastRanked = ranked.ranked
                        raceWinner = ranked.winner
                        publish(
                            winner: ranked.winner, ranked: ranked.ranked,
                            fallbackFrom: fallbackFrom,
                            into: &latest, key: &latestKey, onUpdate: onUpdate
                        )
                    }
                }
            }
        }

        // A pinned AMLL source carries no pure-music
        // evidence of its own; when the fallback race did
        // not already produce a NetEase payload, borrow
        // one for the verdict only (it never joins the
        // ranking), so an instrumental track still reads
        // as pure music instead of falling through to the
        // fallback legs.
        var verdictFetchFailed = false
        if manualSource == .amll, neteasePayload == nil, song.id > 0 {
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
                neteasePayload: neteasePayload, qqLines: qqLines,
                fallbackFrom: fallbackFrom
            )
            return latest
        }

        if var pureMusic = CyanicLyricsRanking.resolvePureMusic(
            gateAllowed: gateAllowed,
            neteasePayload: neteasePayload,
            qqLines: qqLines
        ) {
            pureMusic.manualFallbackFrom = fallbackFrom
            latest = pureMusic
            onUpdate(pureMusic)
            if !lastLoadDeferredSupplemental {
                cache.put(pureMusic, for: cacheKey)
            }
            logVerdict(
                song: song, outcomes: outcomes,
                ranked: lastRanked, resolved: pureMusic,
                gateAllowed: gateAllowed,
                neteasePayload: neteasePayload, qqLines: qqLines,
                fallbackFrom: fallbackFrom
            )
            return pureMusic
        }

        // A cached pure-music verdict under the same key
        // stands even when this run's sources hard-failed.
        if var latest {
            // fix178: a cached winner written before this
            // run's pinned source fell back carries no
            // stamp; add this run's so the menu names the
            // fallback instead of presenting the cached
            // lyrics as the pinned source's own.
            if let fallbackFrom, latest.manualFallbackFrom == nil {
                latest.manualFallbackFrom = fallbackFrom
                onUpdate(latest)
                if !lastLoadDeferredSupplemental {
                    cache.put(latest, for: cacheKey)
                }
            }
            logVerdict(
                song: song, outcomes: outcomes,
                ranked: lastRanked, resolved: latest,
                gateAllowed: gateAllowed,
                neteasePayload: neteasePayload, qqLines: qqLines,
                fallbackFrom: fallbackFrom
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
            neteasePayload: neteasePayload, qqLines: qqLines,
            fallbackFrom: fallbackFrom
        )
        throw LyricSourceError.noLyrics
    }

    // MARK: - Source selection

    /// Sources joining the automatic race (fix178): the
    /// settings toggles gate QQ / Kugou / AMLL / LRCLIB,
    /// NetEase attempts whenever an ID resolved. A
    /// manually pinned source is attempted on top of
    /// this set regardless of its toggle.
    private func automaticSources(
        song: LyricsSongMetadata
    ) -> Set<LyricSource> {
        var attempted: Set<LyricSource> = []
        if song.id > 0 {
            attempted.insert(.netease)
        } else if PluginManager.shared.canSearchSongs(provider: .netease),
                  PluginManager.shared.canFetchLyrics(provider: .netease) {
            // 跨平台/本地曲目：网易云插件可搜索时也加入竞速，反搜官方 YRC 逐字与翻译/音译
            attempted.insert(.netease)
        }
        if settings.lyricsQQMusicSourceEnabled { attempted.insert(.qqMusic) }
        if settings.lyricsKugouSourceEnabled { attempted.insert(.kugou) }
        if settings.lyricsAMLLSourceEnabled { attempted.insert(.amll) }
        if settings.lyricsLRCLIBSourceEnabled { attempted.insert(.lrclib) }
        return attempted
    }

    private func ownSource(
        attempted: Set<LyricSource>,
        song: LyricsSongMetadata
    ) -> LyricSource? {
        if attempted.contains(.netease), song.id > 0 { return .netease }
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
            qqSupply: pluginSupply(for: .qq)
        )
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
        case .local, .echoPlatform:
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
        fallbackFrom: LyricSource?,
        into latest: inout ResolvedLyrics?,
        key: inout PublishKey?,
        onUpdate: @MainActor (ResolvedLyrics) -> Void
    ) {
        guard var winner, let best = ranked.first else { return }
        // fix178: stamp the pinned source that fell back
        // so the store and cache carry the fallback
        // notice with the lyrics themselves.
        winner.manualFallbackFrom = fallbackFrom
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
        qqLines: [LyricLine],
        fallbackFrom: LyricSource?
    ) {
        CyanicLyricIDMapping.shared.record(
            song: song,
            neteaseID: ranked.compactMap(\.candidate.resolvedNeteaseID).first,
            qqMid: ranked.compactMap(\.candidate.resolvedQQMid).first,
            kugouHash: ranked.compactMap(\.candidate.resolvedKugouHash).first
        )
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
        let fallbackDetail = fallbackFrom.map {
            " · 手动源\($0.title)无结果，回落自动优选"
        } ?? ""
        DiagnosticLogStore.shared.append(
            level: .info,
            category: "歌词",
            message: "歌词判定",
            detail: "\(song.title) · \(song.artist) · 网易云 \(neteaseDetail) · QQ \(describe(outcomes[.qqMusic])) · 酷狗 \(describe(outcomes[.kugou])) · AMLL \(describe(outcomes[.amll])) · LRCLIB \(describe(outcomes[.lrclib])) · 判定：\(verdict)\(fallbackDetail)\(rankingDetail.isEmpty ? "" : " · 排名：\(rankingDetail)")",
            runCategory: .lyrics)
    }
}

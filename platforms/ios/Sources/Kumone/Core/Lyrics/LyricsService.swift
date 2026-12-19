import Foundation
#if os(iOS)
import UIKit
#endif

@MainActor
final class LyricsService {
    private enum FetchEvent: Sendable {
        case amll(String)
        case amllYRC(String)
        case amllEmpty
        case amllFailed
        case netease(NeteaseLyricPayload)
        case neteaseEmpty
        case neteaseFailed
        case qqMusic(QQLyricPayload)
        case qqEmpty
        case qqFailed
        case kugou(KugouLyricPayload)
        case kugouEmpty
        case kugouFailed
        case kuwo(String)
        case kuwoEmpty
        case kuwoFailed
        case lrclib(String)
        case lrclibEmpty
        case lrclibFailed
    }

    private struct CacheKey: Hashable {
        let song: LyricsSongMetadata
        let preference: LyricSourcePreference
        let usesAMLL: Bool
        let usesQQMusic: Bool
        let customSource: CustomLyricsSource?
        /// Stage 3: which supply fills the NetEase seam — nil
        /// for the built-in supply, `<plugin>@<version>` while
        /// the NetEase plugin answers. Plugin start/stop, state
        /// flips and updates change the key, so lyrics cached
        /// under the other supply are never served.
        let neteasePluginSupply: String?
    }

    // Echo integration seam: the NetEase lyric fetch is injected as a
    // closure (wired to EchoLyricsSupplyAdapter) instead of MeloX's
    // concrete NetEase API type.
    private let neteaseLyrics: @Sendable (Int) async throws -> NeteaseLyricPayload
    private let settings: AppSettings
    private let amllClient: AMLLLyricsClient
    private let qqMusicClient: QQMusicLyricsClient
    private var cache: [CacheKey: ResolvedLyrics] = [:]
    private var cacheOrder: [CacheKey] = []

    /// True when the most recent automatic load ran in the
    /// background and deferred supplemental lyric sources
    /// (cross-platform and aggregate lookups) because the
    /// track's own platform already supplied lyrics. The
    /// store re-runs the load on return to the foreground so
    /// the deferred quality upgrade still lands for the
    /// playing track.
    private(set) var lastLoadDeferredSupplemental = false

    private enum OwnLyricSource {
        case netease
        case qq
        case kugou
        case kuwo
        case none
    }

    private var isInBackground: Bool {
        #if os(iOS)
        UIApplication.shared.applicationState == .background
        #else
        false
        #endif
    }

    init(
        settings: AppSettings,
        neteaseLyrics: @escaping @Sendable (Int) async throws -> NeteaseLyricPayload,
        amllClient: AMLLLyricsClient = AMLLLyricsClient(),
        qqMusicClient: QQMusicLyricsClient = QQMusicLyricsClient()
    ) {
        self.neteaseLyrics = neteaseLyrics
        self.settings = settings
        self.amllClient = amllClient
        self.qqMusicClient = qqMusicClient
    }

    /// Per-source fetch outcome for the pure-music verdict
    /// gate and diagnostics (build130). `empty` means the
    /// source answered "no lyrics"; `failed` means network /
    /// decode / timeout, which must never be read as
    /// "instrumental".
    private enum SourceOutcome: Sendable {
        case responded
        case empty
        case failed
        case skipped
    }

    func load(
        for song: LyricsSongMetadata,
        onUpdate: @MainActor (ResolvedLyrics) -> Void
    ) async throws -> ResolvedLyrics {
        // Echo integration seam: MeloX's local-music-library lyrics
        // branch is removed; Echo has no local music library lyrics.
        lastLoadDeferredSupplemental = false
        let preference = settings.lyricsSourcePreference
        // Build131: the AMLL database is also indexed by QQ
        // songmid, so QQ-origin tracks use it even without a
        // resolved NetEase ID.
        let usesAMLL = (song.id > 0 || song.qqSongMid != nil) && preference.usesSource(
            .amll,
            enabledInAuto: settings.lyricsAMLLSourceEnabled
        )
        // Stage 3 host gate: while the QQ plugin is enabled it
        // supplies QQ lyrics through the host fallback leg, so
        // this pipeline's built-in QQ leg stands down (the gate
        // value is synthesized in AppSettings, the host settings
        // layer; the merger, parser and QRC decoder below are
        // untouched). The cache key carries `usesQQMusic`, so a
        // gate flip never serves lyrics cached under the other
        // supply.
        let usesQQMusic = preference.usesSource(
            .qqMusic,
            enabledInAuto: settings.lyricsQQMusicSourceEnabled
        ) && !settings.qqMusicLyricsSuppliedByPlugin
        // The track's own platform, mirroring the own-first
        // fetch order below. Background deferral keys off it:
        // supplemental sources only run behind the lock screen
        // when this source produced nothing.
        let ownSource: OwnLyricSource
        if song.qqSongID != nil, usesQQMusic {
            ownSource = .qq
        } else if song.kugouHash != nil {
            ownSource = .kugou
        } else if song.kuwoRID != nil {
            ownSource = .kuwo
        } else if song.id > 0 {
            ownSource = .netease
        } else {
            ownSource = .none
        }
        let neteasePluginSupply: String? = PluginManager.shared.canFetchLyrics(provider: .netease)
            ? PluginManager.shared.owner(ofSource: MusicProvider.netease.rawValue)
                .map { "\($0.id)@\($0.manifest.version)" }
            : nil
        let cacheKey = CacheKey(
            song: song,
            preference: preference,
            usesAMLL: usesAMLL,
            usesQQMusic: usesQQMusic,
            customSource: preference == .custom ? settings.customLyrics.selected : nil,
            neteasePluginSupply: neteasePluginSupply
        )
        if preference == .custom {
            guard let source = cacheKey.customSource else { throw URLError(.badURL) }
            if let cached = cache[cacheKey] { return cached }
            let resolved = try await CustomLyricsClient.load(source, for: song)
            store(resolved, for: cacheKey)
            onUpdate(resolved)
            return resolved
        }
        var latest = cache[cacheKey]
        if let cached = latest {
            onUpdate(cached)
        }

        let neteaseLyrics = neteaseLyrics
        let amllClient = amllClient
        let qqMusicClient = qqMusicClient
        var sources = LyricSourceCollection()
        var neteaseOutcome: SourceOutcome = song.id > 0 ? .failed : .skipped
        var amllOutcome: SourceOutcome = usesAMLL ? .failed : .skipped
        var qqOutcome: SourceOutcome = usesQQMusic ? .failed : .skipped
        // Built-in aggregate sources (build131) join the
        // automatic race; explicit single-source
        // preferences keep their single-source semantics.
        var kugouOutcome: SourceOutcome = preference == .automatic ? .failed : .skipped
        var kuwoOutcome: SourceOutcome = preference == .automatic ? .failed : .skipped
        var lrclibOutcome: SourceOutcome = preference == .automatic ? .failed : .skipped

        // Fetch helpers classify outcomes instead of collapsing
        // every failure to nil: the pure-music verdict may only
        // be reached when no attempted source hard-failed.
        let fetchNetease: @Sendable () async -> (NeteaseLyricPayload?, SourceOutcome) = {
            await Self.fetchNetease(songID: song.id, using: neteaseLyrics)
        }
        let fetchAMLL: @Sendable () async -> (ttml: String?, yrc: String?, outcome: SourceOutcome) = {
            await Self.fetchAMLL(song: song, using: amllClient)
        }
        let fetchQQ: @Sendable () async -> (QQLyricPayload?, SourceOutcome) = {
            await Self.fetchQQ(song: song, using: qqMusicClient)
        }
        let fetchKugou: @Sendable () async -> (KugouLyricPayload?, SourceOutcome) = {
            await Self.fetchKugou(song: song)
        }
        let fetchKuwo: @Sendable () async -> (String?, SourceOutcome) = {
            await Self.fetchKuwo(song: song)
        }
        let lrclibClient = LRCLIBLyricsClient()
        let fetchLRCLIB: @Sendable () async -> (String?, SourceOutcome) = {
            await Self.fetchLRCLIB(song: song, using: lrclibClient)
        }
        if preference == .automatic {
            // Own-platform source first (build130): QQ-origin
            // tracks fetch QQ by exact song ID before the
            // NetEase-first race, because NetEase may not carry
            // the recording at all (e.g. 周杰伦 catalogue).
            if song.qqSongID != nil, usesQQMusic {
                let (payload, outcome) = await fetchQQ()
                qqOutcome = outcome
                if let payload {
                    sources.qqMusic = payload
                    publish(
                        await resolveOffMain(sources, preference: .qqMusic, song: song),
                        into: &latest,
                        onUpdate: onUpdate
                    )
                }
                try Task.checkCancellation()
            } else if song.kugouHash != nil {
                // Kugou-origin track: its own KRC first
                // (build131), same own-platform rule as QQ.
                let (payload, outcome) = await fetchKugou()
                kugouOutcome = outcome
                if let payload {
                    sources.kugou = payload
                    publish(
                        await resolveOffMain(sources, preference: .automatic, song: song),
                        into: &latest,
                        onUpdate: onUpdate
                    )
                }
                try Task.checkCancellation()
            } else if song.kuwoRID != nil {
                let (line, outcome) = await fetchKuwo()
                kuwoOutcome = outcome
                if let line {
                    sources.kuwoLine = line
                    publish(
                        await resolveOffMain(sources, preference: .automatic, song: song),
                        into: &latest,
                        onUpdate: onUpdate
                    )
                }
                try Task.checkCancellation()
            } else if song.id > 0 {
                // Load NetEase first so lyrics appear immediately
                // instead of waiting for the slower third-party
                // lookups. Pure-music verdicts stay gated off
                // until every source settles.
                let (payload, outcome) = await fetchNetease()
                neteaseOutcome = outcome
                if let payload {
                    sources.netease = payload
                    publish(
                        await resolveOffMain(sources, preference: .netease, song: song),
                        into: &latest,
                        onUpdate: onUpdate
                    )
                }
                try Task.checkCancellation()
            }

            // Background energy gate: when the track's own
            // platform already supplied lyrics, the remaining
            // cross-platform and aggregate lookups (each a
            // search plus a lyric fetch on the radio) are
            // deferred to the next foreground load instead of
            // racing behind the lock screen for a quality
            // upgrade nobody can see. AMLL still runs: it is a
            // single exact-ID lookup and carries the word
            // timings the lock screen and Live Activity show.
            // When the own source produced nothing, every
            // supplemental source still runs so lock-screen
            // lyrics never regress.
            // Payload existence is not enough to defer: an
            // official pure-music flag or a placeholder-only
            // payload carries no substantive lines, and
            // deferring on it would let the pure-music verdict
            // land without cross-source verification. Defer
            // only when the own source alone already resolves
            // to substantive, non-pure-music lyrics (the
            // verdict gate stays closed for this probe, so
            // pure-music evidence resolves to nil here).
            let ownResolved = await resolveOffMain(
                sources, preference: .automatic, song: song
            )
            let ownHasSubstantiveLyrics = ownResolved != nil
                && !(ownResolved?.isPureMusic ?? false)
            let deferredSupplemental = isInBackground && ownHasSubstantiveLyrics
            lastLoadDeferredSupplemental = deferredSupplemental
            if deferredSupplemental {
                if ownSource != .netease { neteaseOutcome = .skipped }
                if ownSource != .qq { qqOutcome = .skipped }
                if ownSource != .kugou { kugouOutcome = .skipped }
                if ownSource != .kuwo { kuwoOutcome = .skipped }
                lrclibOutcome = .skipped
            }

            // Wait for every remaining source before re-running
            // the normal automatic quality ranking with the
            // complete collection.
            let needsNetease = song.id > 0 && sources.netease == nil
                && neteaseOutcome == .failed
            let needsQQ = usesQQMusic && sources.qqMusic == nil
                && qqOutcome == .failed
            let needsKugou = sources.kugou == nil && kugouOutcome == .failed
            let needsKuwo = sources.kuwoLine == nil && kuwoOutcome == .failed
            let needsLRCLIB = sources.lrclibSynced == nil && lrclibOutcome == .failed
            if usesAMLL || needsNetease || needsQQ || needsKugou || needsKuwo || needsLRCLIB {
                await withTaskGroup(of: FetchEvent?.self) { group in
                    if needsNetease {
                        group.addTask {
                            let (payload, outcome) = await fetchNetease()
                            guard let payload else {
                                return outcome == .skipped ? .neteaseEmpty : (outcome == .empty ? .neteaseEmpty : .neteaseFailed)
                            }
                            return .netease(payload)
                        }
                    }
                    if usesAMLL {
                        group.addTask {
                            let result = await fetchAMLL()
                            if let ttml = result.ttml { return .amll(ttml) }
                            if let yrc = result.yrc { return .amllYRC(yrc) }
                            return result.outcome == .empty ? .amllEmpty : .amllFailed
                        }
                    }
                    if needsQQ {
                        group.addTask {
                            let (payload, outcome) = await fetchQQ()
                            guard let payload else {
                                return outcome == .empty ? .qqEmpty : .qqFailed
                            }
                            return .qqMusic(payload)
                        }
                    }
                    if needsKugou {
                        group.addTask {
                            let (payload, outcome) = await fetchKugou()
                            guard let payload else {
                                return outcome == .empty ? .kugouEmpty : .kugouFailed
                            }
                            return .kugou(payload)
                        }
                    }
                    if needsKuwo {
                        group.addTask {
                            let (line, outcome) = await fetchKuwo()
                            guard let line else {
                                return outcome == .empty ? .kuwoEmpty : .kuwoFailed
                            }
                            return .kuwo(line)
                        }
                    }
                    if needsLRCLIB {
                        group.addTask {
                            let (synced, outcome) = await fetchLRCLIB()
                            guard let synced else {
                                return outcome == .empty ? .lrclibEmpty : .lrclibFailed
                            }
                            return .lrclib(synced)
                        }
                    }
                    for await event in group {
                        guard !Task.isCancelled, let event else { continue }
                        switch event {
                        case .netease(let payload):
                            sources.netease = payload
                            neteaseOutcome = .responded
                        case .neteaseEmpty:
                            neteaseOutcome = .empty
                        case .neteaseFailed:
                            neteaseOutcome = .failed
                        case .amll(let ttml):
                            sources.amllTTML = ttml
                            amllOutcome = .responded
                        case .amllYRC(let yrc):
                            sources.amllYRC = yrc
                            amllOutcome = .responded
                        case .amllEmpty:
                            amllOutcome = .empty
                        case .amllFailed:
                            amllOutcome = .failed
                        case .qqMusic(let payload):
                            sources.qqMusic = payload
                            qqOutcome = .responded
                        case .qqEmpty:
                            qqOutcome = .empty
                        case .qqFailed:
                            qqOutcome = .failed
                        case .kugou(let payload):
                            sources.kugou = payload
                            kugouOutcome = .responded
                        case .kugouEmpty:
                            kugouOutcome = .empty
                        case .kugouFailed:
                            kugouOutcome = .failed
                        case .kuwo(let line):
                            sources.kuwoLine = line
                            kuwoOutcome = .responded
                        case .kuwoEmpty:
                            kuwoOutcome = .empty
                        case .kuwoFailed:
                            kuwoOutcome = .failed
                        case .lrclib(let synced):
                            sources.lrclibSynced = synced
                            lrclibOutcome = .responded
                        case .lrclibEmpty:
                            lrclibOutcome = .empty
                        case .lrclibFailed:
                            lrclibOutcome = .failed
                        }
                    }
                }
                try Task.checkCancellation()
            }

            sources.pureMusicVerdictAllowed = Self.verdictAllowed(
                netease: neteaseOutcome,
                amll: amllOutcome,
                qq: qqOutcome,
                kugou: kugouOutcome,
                kuwo: kuwoOutcome,
                lrclib: lrclibOutcome,
                payload: sources.netease
            )
            publish(
                await resolveOffMain(sources, preference: .automatic, song: song),
                into: &latest,
                onUpdate: onUpdate
            )
        } else {
            await withTaskGroup(of: FetchEvent?.self) { group in
                group.addTask {
                    let (payload, outcome) = await fetchNetease()
                    guard let payload else {
                        return outcome == .skipped ? .neteaseEmpty : (outcome == .empty ? .neteaseEmpty : .neteaseFailed)
                    }
                    return .netease(payload)
                }
                if usesAMLL {
                    group.addTask {
                        let result = await fetchAMLL()
                        if let ttml = result.ttml { return .amll(ttml) }
                        if let yrc = result.yrc { return .amllYRC(yrc) }
                        return result.outcome == .empty ? .amllEmpty : .amllFailed
                    }
                }
                if usesQQMusic {
                    group.addTask {
                        let (payload, outcome) = await fetchQQ()
                        guard let payload else {
                            return outcome == .empty ? .qqEmpty : .qqFailed
                        }
                        return .qqMusic(payload)
                    }
                }

                for await event in group {
                    guard !Task.isCancelled, let event else { continue }
                    switch event {
                    case .netease(let payload):
                        sources.netease = payload
                        neteaseOutcome = .responded
                    case .neteaseEmpty:
                        neteaseOutcome = .empty
                        continue
                    case .neteaseFailed:
                        neteaseOutcome = .failed
                        continue
                    case .amll(let ttml):
                        sources.amllTTML = ttml
                        amllOutcome = .responded
                    case .amllYRC(let yrc):
                        sources.amllYRC = yrc
                        amllOutcome = .responded
                    case .amllEmpty:
                        amllOutcome = .empty
                        continue
                    case .amllFailed:
                        amllOutcome = .failed
                        continue
                    case .kugou, .kugouEmpty, .kugouFailed,
                         .kuwo, .kuwoEmpty, .kuwoFailed,
                         .lrclib, .lrclibEmpty, .lrclibFailed:
                        // Aggregate sources only join the
                        // automatic race; explicit preferences
                        // never emit these events.
                        continue
                    case .qqMusic(let payload):
                        sources.qqMusic = payload
                        qqOutcome = .responded
                    case .qqEmpty:
                        qqOutcome = .empty
                        continue
                    case .qqFailed:
                        qqOutcome = .failed
                        continue
                    }
                    publish(
                        await resolveOffMain(
                            sources,
                            preference: preference,
                            song: song
                        ),
                        into: &latest,
                        onUpdate: onUpdate
                    )
                }
            }

            try Task.checkCancellation()
            sources.pureMusicVerdictAllowed = Self.verdictAllowed(
                netease: neteaseOutcome,
                amll: amllOutcome,
                qq: qqOutcome,
                kugou: kugouOutcome,
                kuwo: kuwoOutcome,
                lrclib: lrclibOutcome,
                payload: sources.netease
            )
            publish(
                await resolveOffMain(sources, preference: preference, song: song),
                into: &latest,
                onUpdate: onUpdate
            )
        }

        try Task.checkCancellation()
        logVerdict(
            song: song,
            sources: sources,
            neteaseOutcome: neteaseOutcome,
            amllOutcome: amllOutcome,
            qqOutcome: qqOutcome,
            kugouOutcome: kugouOutcome,
            kuwoOutcome: kuwoOutcome,
            lrclibOutcome: lrclibOutcome,
            resolved: latest
        )
        guard let latest else { throw LyricSourceError.noLyrics }
        // Cache only confirmed verdicts: a pure-music result
        // reaches `latest` solely through the gated path, so
        // storing it is safe; failure-derived emptiness throws
        // above and is never cached. A background load that
        // deferred supplemental sources is not stored either:
        // the foreground refresh must re-run the full race
        // instead of treating the own-platform result as the
        // confirmed final ranking.
        if !lastLoadDeferredSupplemental {
            store(latest, for: cacheKey)
        }
        return latest
    }

    private nonisolated static func fetchNetease(
        songID: Int,
        using neteaseLyrics: @Sendable (Int) async throws -> NeteaseLyricPayload
    ) async -> (NeteaseLyricPayload?, SourceOutcome) {
        guard songID > 0 else { return (nil, .skipped) }
        do {
            return (try await neteaseLyrics(songID), .responded)
        } catch {
            return (nil, .failed)
        }
    }

    /// AMLL fetch (build131): NetEase-ID TTML, then
    /// QQ-songmid TTML, then the GitHub-raw `.lys`
    /// fallbacks converted to YRC. The outcome is `.empty`
    /// only when every attempted route answered "no
    /// entry"; any hard failure without a hit stays
    /// `.failed` so the pure-music gate remains honest.
    private nonisolated static func fetchAMLL(
        song: LyricsSongMetadata,
        using amllClient: AMLLLyricsClient
    ) async -> (ttml: String?, yrc: String?, outcome: SourceOutcome) {
        var sawFailure = false
        if song.id > 0 {
            do {
                return (try await amllClient.lyrics(songID: song.id), nil, .responded)
            } catch LyricSourceError.noLyrics {
            } catch {
                sawFailure = true
            }
        }
        if let mid = song.qqSongMid, !mid.isEmpty {
            do {
                return (try await amllClient.lyrics(qqSongMid: mid), nil, .responded)
            } catch LyricSourceError.noLyrics {
            } catch {
                sawFailure = true
            }
        }
        if song.id > 0 {
            do {
                return (nil, try await amllClient.lyricsYRC(index: "ncm-lyrics", key: String(song.id)), .responded)
            } catch LyricSourceError.noLyrics {
            } catch {
                sawFailure = true
            }
        }
        if let mid = song.qqSongMid, !mid.isEmpty {
            do {
                return (nil, try await amllClient.lyricsYRC(index: "qq-lyrics", key: mid), .responded)
            } catch LyricSourceError.noLyrics {
            } catch {
                sawFailure = true
            }
        }
        return (nil, nil, sawFailure ? .failed : .empty)
    }

    /// Kugou KRC fetch (build131): by hash for Kugou-origin
    /// tracks, otherwise search + matcher first (a search
    /// throw is a hard failure; a searched-but-no-lyric
    /// result is `.empty`).
    private nonisolated static func fetchKugou(
        song: LyricsSongMetadata
    ) async -> (KugouLyricPayload?, SourceOutcome) {
        do {
            var hash = song.kugouHash ?? ""
            if hash.isEmpty {
                let keyword = "\(song.artist) \(song.title)"
                let candidates = try await KugouCatalogClient.searchSongs(
                    keyword: keyword, page: 1, limit: 12).tracks
                guard let matched = aggregateLyricMatch(song: song, candidates: candidates),
                      let matchedHash = matched.sourceMetadata["hash"],
                      !matchedHash.isEmpty else {
                    return (nil, .empty)
                }
                hash = matchedHash
            }
            let result = try await KugouCatalogClient.lyricKRC(
                hash: hash, durationMS: song.durationSeconds * 1000)
            let payload = KugouLyricPayload(
                wordLyric: result.wordLyric,
                lineLyric: result.lineLyric)
            guard payload.wordLyric != nil || payload.lineLyric != nil else {
                return (nil, .empty)
            }
            return (payload, .responded)
        } catch is CancellationError {
            return (nil, .failed)
        } catch {
            return (nil, .failed)
        }
    }

    /// Kuwo line-lyric fetch (build131): by rid for
    /// Kuwo-origin tracks, otherwise search + matcher.
    private nonisolated static func fetchKuwo(
        song: LyricsSongMetadata
    ) async -> (String?, SourceOutcome) {
        do {
            var rid = song.kuwoRID ?? ""
            if rid.isEmpty {
                let keyword = "\(song.artist) \(song.title)"
                let candidates = try await KuwoCatalogClient.searchSongs(
                    keyword: keyword, page: 1, limit: 12).tracks
                guard let matched = aggregateLyricMatch(song: song, candidates: candidates),
                      let matchedRID = matched.sourceMetadata["copyrightId"]
                        ?? matched.sourceMetadata["songmid"],
                      !matchedRID.isEmpty else {
                    return (nil, .empty)
                }
                rid = matchedRID
            }
            guard let line = try await KuwoCatalogClient.lyricLine(rid: rid),
                  !line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return (nil, .empty)
            }
            return (line, .responded)
        } catch is CancellationError {
            return (nil, .failed)
        } catch {
            return (nil, .failed)
        }
    }

    private nonisolated static func fetchLRCLIB(
        song: LyricsSongMetadata,
        using client: LRCLIBLyricsClient
    ) async -> (String?, SourceOutcome) {
        do {
            return (try await client.syncedLyrics(for: song), .responded)
        } catch LyricSourceError.noLyrics {
            return (nil, .empty)
        } catch {
            return (nil, .failed)
        }
    }

    /// Aggregate lyric matcher (build131, #130 rules):
    /// normalized title agreement, artist compatibility,
    /// duration within ±3s when both sides know it, and
    /// accompaniment / piano / cover variants rejected
    /// unless the playing track is itself such a variant.
    private nonisolated static func aggregateLyricMatch(
        song: LyricsSongMetadata, candidates: [Track]
    ) -> Track? {
        let titleKey = AggregateSearchService.normalized(song.title)
        let artistKeys = song.artist
            .split(separator: ",")
            .map { AggregateSearchService.normalized(String($0)) }
            .filter { !$0.isEmpty }
        let variantMarkers = ["伴奏", "钢琴版", "钢琴演奏", "演奏版", "翻唱",
                              "instrumental", "karaoke", "off vocal"]
        let songIsVariant = variantMarkers.contains {
            song.title.lowercased().contains($0)
        }
        var best: (track: Track, score: Int)?
        for candidate in candidates {
            guard AggregateSearchService.normalized(candidate.name) == titleKey else { continue }
            if !songIsVariant,
               variantMarkers.contains(where: { candidate.name.lowercased().contains($0) }) {
                continue
            }
            let candidateArtists = candidate.artists.map {
                AggregateSearchService.normalized($0.name)
            }
            guard artistKeys.isEmpty
                || candidateArtists.contains(where: { artistKeys.contains($0) })
            else { continue }
            var score = 0
            if song.durationSeconds > 0, candidate.durationMS > 0 {
                let diff = abs(candidate.durationMS / 1000 - song.durationSeconds)
                guard diff <= 3 else { continue }
                score += 10 - diff
            }
            if best == nil || score > best!.score {
                best = (candidate, score)
            }
        }
        return best?.track
    }

    private nonisolated static func fetchQQ(
        song: LyricsSongMetadata,
        using qqMusicClient: QQMusicLyricsClient
    ) async -> (QQLyricPayload?, SourceOutcome) {
        do {
            return (try await qqMusicClient.lyrics(for: song), .responded)
        } catch LyricSourceError.noLyrics {
            return (nil, .empty)
        } catch {
            return (nil, .failed)
        }
    }

    /// Pure-music verdict gate (build130): no attempted
    /// source may have hard-failed. Whether pure-music
    /// evidence exists (NetEase official flag or QQ
    /// placeholder-only payload) is judged by the merger.
    private static func verdictAllowed(
        netease: SourceOutcome,
        amll: SourceOutcome,
        qq: SourceOutcome,
        kugou: SourceOutcome,
        kuwo: SourceOutcome,
        lrclib: SourceOutcome,
        payload: NeteaseLyricPayload?
    ) -> Bool {
        netease != .failed && amll != .failed && qq != .failed
            && kugou != .failed && kuwo != .failed && lrclib != .failed
    }

    private func logVerdict(
        song: LyricsSongMetadata,
        sources: LyricSourceCollection,
        neteaseOutcome: SourceOutcome,
        amllOutcome: SourceOutcome,
        qqOutcome: SourceOutcome,
        kugouOutcome: SourceOutcome,
        kuwoOutcome: SourceOutcome,
        lrclibOutcome: SourceOutcome,
        resolved: ResolvedLyrics?
    ) {
        func describe(_ outcome: SourceOutcome) -> String {
            switch outcome {
            case .responded: return "有响应"
            case .empty: return "明确无歌词"
            case .failed: return "失败"
            case .skipped: return "未尝试"
            }
        }
        var neteaseDetail = describe(neteaseOutcome)
        if let payload = sources.netease {
            let yrcCount = payload.yrc?.count ?? 0
            let lrcCount = payload.lrc?.count ?? 0
            neteaseDetail += "(yrc \(yrcCount)字/lrc \(lrcCount)字"
            if payload.isPureMusic { neteaseDetail += "/官方纯音乐" }
            if payload.neteaseNoLyrics { neteaseDetail += "/未收录" }
            neteaseDetail += ")"
        }
        var qqDetail = describe(qqOutcome)
        if let payload = sources.qqMusic {
            let kind = payload.verbatim != nil ? "逐字" : "逐行"
            qqDetail += "(\(kind)"
            if let matched = payload.matchedSongID {
                qqDetail += "/QQ \(matched)"
            }
            qqDetail += ")"
        }
        let verdict: String
        if let resolved {
            verdict = resolved.isPureMusic
                ? "纯音乐（官方确认）"
                : (resolved.plainText != nil
                    ? "\(resolved.source.title) 纯文本"
                    : "\(resolved.source.title) \(resolved.lines.count)行")
        } else if LyricSourceMerger.hasPureMusicEvidence(sources) {
            verdict = "纯音乐被拦截（有源失败，待重试）"
        } else {
            verdict = "无歌词"
        }
        var kugouDetail = describe(kugouOutcome)
        if let payload = sources.kugou {
            kugouDetail += "(\(payload.wordLyric != nil ? "逐字" : "逐行"))"
        }
        DiagnosticLogStore.shared.append(
            level: .info,
            category: "歌词",
            message: "歌词判定",
            detail: "\(song.title) · \(song.artist) · 网易云 \(neteaseDetail) · AMLL \(describe(amllOutcome)) · QQ \(qqDetail) · 酷狗 \(kugouDetail) · 酷我 \(describe(kuwoOutcome)) · LRCLIB \(describe(lrclibOutcome)) · 判定：\(verdict)", runCategory: .lyrics)
    }

    /// Parsing (TTML/YRC/LRC/QRC) is the heavy part of a lyric load and
    /// must not run on the main actor: it lands exactly on the
    /// track-change frame. The whole parse graph is nonisolated and
    /// the inputs/outputs are Sendable values, so resolution hops to a
    /// detached task and only the result comes back for publishing.
    private func resolveOffMain(
        _ sources: LyricSourceCollection,
        preference: LyricSourcePreference,
        song: LyricsSongMetadata
    ) async -> ResolvedLyrics? {
        await Task.detached(priority: .userInitiated) {
            var sources = sources
            // AMLL is keyed by the NetEase song ID, but a few files in
            // its database carry different metadata. Never let a
            // mismatched TTML win automatic priority.
            if let ttml = sources.amllTTML,
               let metadata = AMLLLyricMetadata(ttml: ttml),
               !metadata.matches(song: song) {
                sources.amllTTML = nil
            }
            return LyricSourceMerger.resolve(sources, preference: preference)
        }.value
    }

    private func publish(
        _ resolved: ResolvedLyrics?,
        into latest: inout ResolvedLyrics?,
        onUpdate: @MainActor (ResolvedLyrics) -> Void
    ) {
        guard let resolved else { return }
        guard latest.map({
            resolved != $0 && resolved.quality.rawValue >= $0.quality.rawValue
        }) ?? true else { return }
        latest = resolved
        onUpdate(resolved)
    }

    private func store(_ lyrics: ResolvedLyrics, for key: CacheKey) {
        cache[key] = lyrics
        cacheOrder.removeAll { $0 == key }
        cacheOrder.append(key)
        while cacheOrder.count > 48 {
            cache.removeValue(forKey: cacheOrder.removeFirst())
        }
    }
}

private extension LyricSourcePreference {
    func usesSource(
        _ source: LyricSource,
        enabledInAuto: Bool
    ) -> Bool {
        switch self {
        case .automatic:
            enabledInAuto
        case .amll:
            source == .amll
        case .netease:
            source == .netease
        case .custom:
            false
        case .qqMusic:
            source == .qqMusic
        }
    }
}

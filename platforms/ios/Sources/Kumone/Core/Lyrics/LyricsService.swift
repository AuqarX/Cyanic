import Foundation

@MainActor
final class LyricsService {
    private enum FetchEvent: Sendable {
        case amll(String)
        case amllEmpty
        case amllFailed
        case netease(NeteaseLyricPayload)
        case neteaseEmpty
        case neteaseFailed
        case qqMusic(QQLyricPayload)
        case qqEmpty
        case qqFailed
    }

    private struct CacheKey: Hashable {
        let song: LyricsSongMetadata
        let preference: LyricSourcePreference
        let usesAMLL: Bool
        let usesQQMusic: Bool
        let customSource: CustomLyricsSource?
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
        let preference = settings.lyricsSourcePreference
        let usesAMLL = song.id > 0 && preference.usesSource(
            .amll,
            enabledInAuto: settings.lyricsAMLLSourceEnabled
        )
        let usesQQMusic = preference.usesSource(
            .qqMusic,
            enabledInAuto: settings.lyricsQQMusicSourceEnabled
        )
        let cacheKey = CacheKey(
            song: song,
            preference: preference,
            usesAMLL: usesAMLL,
            usesQQMusic: usesQQMusic,
            customSource: preference == .custom ? settings.customLyrics.selected : nil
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

        // Fetch helpers classify outcomes instead of collapsing
        // every failure to nil: the pure-music verdict may only
        // be reached when no attempted source hard-failed.
        let fetchNetease: @Sendable () async -> (NeteaseLyricPayload?, SourceOutcome) = {
            await Self.fetchNetease(songID: song.id, using: neteaseLyrics)
        }
        let fetchAMLL: @Sendable () async -> (String?, SourceOutcome) = {
            await Self.fetchAMLL(songID: song.id, using: amllClient)
        }
        let fetchQQ: @Sendable () async -> (QQLyricPayload?, SourceOutcome) = {
            await Self.fetchQQ(song: song, using: qqMusicClient)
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

            // Wait for every remaining source before re-running
            // the normal automatic quality ranking with the
            // complete collection.
            let needsNetease = song.id > 0 && sources.netease == nil
                && neteaseOutcome == .failed
            let needsQQ = usesQQMusic && sources.qqMusic == nil
                && qqOutcome == .failed
            if usesAMLL || needsNetease || needsQQ {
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
                            let (ttml, outcome) = await fetchAMLL()
                            guard let ttml else {
                                return outcome == .empty ? .amllEmpty : .amllFailed
                            }
                            return .amll(ttml)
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
                        }
                    }
                }
                try Task.checkCancellation()
            }

            sources.pureMusicVerdictAllowed = Self.verdictAllowed(
                netease: neteaseOutcome,
                amll: amllOutcome,
                qq: qqOutcome,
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
                        let (ttml, outcome) = await fetchAMLL()
                        guard let ttml else {
                            return outcome == .empty ? .amllEmpty : .amllFailed
                        }
                        return .amll(ttml)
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
                    case .amllEmpty:
                        amllOutcome = .empty
                        continue
                    case .amllFailed:
                        amllOutcome = .failed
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
            resolved: latest
        )
        guard let latest else { throw LyricSourceError.noLyrics }
        // Cache only confirmed verdicts: a pure-music result
        // reaches `latest` solely through the gated path, so
        // storing it is safe; failure-derived emptiness throws
        // above and is never cached.
        store(latest, for: cacheKey)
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

    private nonisolated static func fetchAMLL(
        songID: Int,
        using amllClient: AMLLLyricsClient
    ) async -> (String?, SourceOutcome) {
        do {
            return (try await amllClient.lyrics(songID: songID), .responded)
        } catch LyricSourceError.noLyrics {
            return (nil, .empty)
        } catch {
            return (nil, .failed)
        }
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
        payload: NeteaseLyricPayload?
    ) -> Bool {
        netease != .failed && amll != .failed && qq != .failed
    }

    private func logVerdict(
        song: LyricsSongMetadata,
        sources: LyricSourceCollection,
        neteaseOutcome: SourceOutcome,
        amllOutcome: SourceOutcome,
        qqOutcome: SourceOutcome,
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
                : "\(resolved.source.title) \(resolved.lines.count)行"
        } else if LyricSourceMerger.hasPureMusicEvidence(sources) {
            verdict = "纯音乐被拦截（有源失败，待重试）"
        } else {
            verdict = "无歌词"
        }
        DiagnosticLogStore.shared.append(
            level: .info,
            category: "歌词",
            message: "歌词判定",
            detail: "\(song.title) · \(song.artist) · 网易云 \(neteaseDetail) · AMLL \(describe(amllOutcome)) · QQ \(qqDetail) · 判定：\(verdict)"
        )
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

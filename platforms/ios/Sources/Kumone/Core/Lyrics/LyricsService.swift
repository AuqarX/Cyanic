import Foundation

@MainActor
final class LyricsService {
    private enum FetchEvent: Sendable {
        case amll(String)
        case netease(NeteaseLyricPayload)
        case qqMusic(QQLyricPayload)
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

        if preference == .automatic {
            // Load NetEase first so lyrics appear immediately instead of
            // waiting for the slower third-party lookups.
            if song.id > 0, let payload = try? await neteaseLyrics(song.id) {
                sources.netease = payload
                publish(
                    await resolveOffMain(sources, preference: .netease, song: song),
                    into: &latest,
                    onUpdate: onUpdate
                )
            }
            try Task.checkCancellation()

            // Wait for every remaining source before re-running the normal
            // automatic quality ranking with the complete collection.
            if usesAMLL || usesQQMusic {
                await withTaskGroup(of: FetchEvent?.self) { group in
                    if usesAMLL {
                        group.addTask {
                            guard let ttml = try? await amllClient.lyrics(songID: song.id) else {
                                return nil
                            }
                            return .amll(ttml)
                        }
                    }
                    if usesQQMusic {
                        group.addTask {
                            guard let payload = try? await qqMusicClient.lyrics(for: song) else {
                                return nil
                            }
                            return .qqMusic(payload)
                        }
                    }

                    for await event in group {
                        guard !Task.isCancelled, let event else { continue }
                        merge(event, into: &sources)
                    }
                }
                try Task.checkCancellation()
            }

            publish(
                await resolveOffMain(sources, preference: .automatic, song: song),
                into: &latest,
                onUpdate: onUpdate
            )
        } else {
            await withTaskGroup(of: FetchEvent?.self) { group in
                group.addTask {
                    guard song.id > 0, let payload = try? await neteaseLyrics(song.id) else {
                        return nil
                    }
                    return .netease(payload)
                }
                if usesAMLL {
                    group.addTask {
                        guard let ttml = try? await amllClient.lyrics(songID: song.id) else {
                            return nil
                        }
                        return .amll(ttml)
                    }
                }
                if usesQQMusic {
                    group.addTask {
                        guard let payload = try? await qqMusicClient.lyrics(for: song) else {
                            return nil
                        }
                        return .qqMusic(payload)
                    }
                }

                for await event in group {
                    guard !Task.isCancelled, let event else { continue }
                    guard merge(event, into: &sources) else {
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
        }

        try Task.checkCancellation()
        guard let latest else { throw LyricSourceError.noLyrics }
        store(latest, for: cacheKey)
        return latest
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

    @discardableResult
    private func merge(
        _ event: FetchEvent,
        into sources: inout LyricSourceCollection
    ) -> Bool {
        switch event {
        case .amll(let ttml):
            sources.amllTTML = ttml
        case .netease(let payload):
            sources.netease = payload
        case .qqMusic(let payload):
            sources.qqMusic = payload
        }
        return true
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

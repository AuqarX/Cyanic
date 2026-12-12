// Adapted from WXRIW/Lyricify-Lyrics-Helper (Apache-2.0).
// Swift port of QQMusic/LRCLIB/Kugou providers and KRC decoding; see ThirdPartyNotices.
// Echo adaptation (from AuqarX/Coda, AGPL-3.0-or-later): the candidate
// supply runs over Echo's own catalogue layer instead of Coda's provider
// clients — NeteaseAPI.lyric/matchingSong, LXCatalogService search +
// nativeLyrics, QQQRCLyrics QRC and QishuiCatalogService — and every raw
// payload is normalized to a LyricResponse through LyricsSupplyAdapter, so
// LyricsMatching.score/best ranks exactly what the parser will render.
// Bodian maps to Echo's Kuwo (kw) catalogue, which serves the same
// word-timed lrcx payloads Bodian re-serves. Coda's QQ PlayLyricInfo and
// KRC byte decoding are not re-ported: QQQRCLyrics and the Kugou adapter's
// KRC plaintext + LyricsSupplyAdapter.krcResponse already cover them.
import Foundation

enum LyricsSource: String, CaseIterable, Identifiable {
    case automatic, netease, qqMusic, kugou, qishui, bodian, lrclib
    static let providers: [Self] = [.netease, .qqMusic, .kugou, .qishui, .bodian, .lrclib]
    var id: String { rawValue }
    var title: String {
        switch self {
        case .automatic: return "自动优选"
        case .netease: return "网易云音乐"
        case .qqMusic: return "QQ 音乐"
        case .kugou: return "酷狗音乐"
        case .qishui: return "汽水音乐"
        case .bodian: return "波点音乐"
        case .lrclib: return "LRCLIB"
        }
    }

    /// Per-track source memory. Echo tracks are identified by playbackKey
    /// (source + provider id + title/artists), not by a bare numeric id,
    /// so the same dictionary Coda keeps is keyed by that string.
    static func saved(for playbackKey: String, defaults: UserDefaults = .standard) -> Self {
        let sources = defaults.dictionary(forKey: "lyrics.trackSources") as? [String: String] ?? [:]
        return sources[playbackKey].flatMap(Self.init(rawValue:)) ?? .automatic
    }

    func save(for playbackKey: String, defaults: UserDefaults = .standard) {
        var sources = defaults.dictionary(forKey: "lyrics.trackSources") as? [String: String] ?? [:]
        sources[playbackKey] = self == .automatic ? nil : rawValue
        defaults.set(sources, forKey: "lyrics.trackSources")
    }
}

extension LyricsSource {
    /// The toast for a failed lyrics load. A source with no lyrics for the
    /// song is only worth saying when the user picked that source; automatic
    /// loads on every track change stay quiet about it.
    func failureToast(for error: Error, userInitiated: Bool, keptLyrics: Bool) -> String? {
        guard (error as? AlternativeLyricsAPI.Failure) == .noMatch else {
            return String(localized: "\(title)：\(error.localizedDescription)")
        }
        guard userInitiated else { return nil }
        if self == .automatic { return String(localized: "未找到这首歌的同步歌词") }
        return keptLyrics
            ? String(localized: "\(title)没有这首歌的歌词，已保留当前歌词")
            : String(localized: "\(title)没有这首歌的歌词，可尝试其他来源")
    }
}

enum AlternativeLyricsAPI {
    enum Failure: LocalizedError {
        case noMatch, invalidResponse
        var errorDescription: String? {
            switch self {
            case .noMatch: return "此来源没有找到匹配的同步歌词，请尝试其他来源。"
            case .invalidResponse: return "歌词来源暂时不可用，请稍后重试或切换来源。"
            }
        }
    }

    static func resolve(track: Track, source: LyricsSource,
                        onUpdate: (@Sendable (LyricsSelection) async -> Void)? = nil) async throws -> LyricsSelection {
        try Task.checkCancellation()
        if source == .automatic {
            if let cached = await LyricsSelectionCache.shared.value(for: track) { return cached }
            let selection = try await automatic(track: track, onUpdate: onUpdate) { source in
                try await candidates(track: track, source: source)
            }
            try Task.checkCancellation()
            await LyricsSelectionCache.shared.store(selection, for: track)
            return selection
        }
        let results = try await candidates(track: track, source: source)
        try Task.checkCancellation()
        guard let selection = LyricsMatching.best(results, for: track) else { throw Failure.noMatch }
        return selection
    }

    /// Each provider runs independently with a deadline. Arrival order does not
    /// affect ranking, and a missing or broken provider cannot discard good hits.
    static func automatic(track: Track, timeout: TimeInterval = 12,
                          onUpdate: (@Sendable (LyricsSelection) async -> Void)? = nil,
                          loader: @escaping @Sendable (LyricsSource) async throws -> [LyricsCandidate]) async throws -> LyricsSelection {
        let results = await withTaskGroup(of: [LyricsCandidate].self) { group in
            for source in LyricsSource.providers {
                group.addTask {
                    await withTaskGroup(of: [LyricsCandidate].self) { race in
                        race.addTask { (try? await loader(source)) ?? [] }
                        race.addTask {
                            try? await Task.sleep(nanoseconds: UInt64(max(0, timeout) * 1_000_000_000))
                            return []
                        }
                        let first = await race.next() ?? []
                        race.cancelAll()
                        return first
                    }
                }
            }
            var all: [LyricsCandidate] = []
            var previousSource: LyricsSource?
            for await candidates in group {
                all.append(contentsOf: candidates)
                if !Task.isCancelled, let best = LyricsMatching.best(all, for: track), best.source != previousSource {
                    previousSource = best.source
                    await onUpdate?(best)
                }
            }
            return all
        }
        try Task.checkCancellation()
        guard let selection = LyricsMatching.best(results, for: track) else { throw Failure.noMatch }
        return selection
    }

    private static func candidates(track: Track, source: LyricsSource) async throws -> [LyricsCandidate] {
        try Task.checkCancellation()
        switch source {
        case .automatic: return []
        case .netease: return try await netease(track)
        case .qqMusic: return try await qqMusic(track)
        case .kugou: return try await kugou(track)
        case .qishui: return try await qishui(track)
        case .bodian: return try await bodian(track)
        case .lrclib: return try await lrclib(track)
        }
    }

    // MARK: - Candidate supply (Echo catalogue layer)

    private static func sourceKey(of track: Track) -> String {
        (track.source ?? track.sourceMetadata["source"] ?? "").lowercased()
    }

    /// A candidate the track's own catalogue id vouches for.
    private static func ownCandidate(source: LyricsSource, id: String, track: Track,
                                     response: LyricResponse) -> LyricsCandidate {
        LyricsCandidate(source: source, id: id, title: track.name,
                        artists: track.artists.map(\.name), album: track.album.name,
                        duration: track.duration, response: response, matchedByID: true)
    }

    private static func hitID(_ hit: Track) -> String {
        hit.sourceMetadata["songmid"] ?? hit.sourceMetadata["id"]
            ?? hit.sourceMetadata["hash"] ?? String(hit.id)
    }

    private static func rankedSearch(_ track: Track, platform: LXCatalogPlatform) async throws -> [Track] {
        let hits = try await LXCatalogService.search(
            LyricsTitle.searchKeyword(for: track), platform: platform, limit: 15)
        return await rankedHits(hits, track: track) {
            ($0.name, $0.artists.map(\.name), $0.album.name, $0.duration)
        }
    }

    private static func netease(_ track: Track) async throws -> [LyricsCandidate] {
        // A QQ, Kugou or Qishui track's id is a local handle, not a Netease id:
        // only a Netease track may be fetched by id; the rest go through the
        // catalogue match first.
        if ["", "wy", "netease", "163"].contains(sourceKey(of: track)) {
            let response = try await NeteaseAPI.lyric(id: track.id)
            return [ownCandidate(source: .netease, id: String(track.id), track: track, response: response)]
        }
        guard let matched = try await NeteaseAPI.matchingSong(for: track) else { return [] }
        try Task.checkCancellation()
        let response = try await NeteaseAPI.lyric(id: matched.id)
        guard let candidate = makeCandidate(source: .netease, id: String(matched.id), title: matched.name,
                                            artists: matched.artists.map(\.name), album: matched.album.name,
                                            duration: matched.duration, response: response, track: track)
        else { return [] }
        return [candidate]
    }

    private static func qqMusic(_ track: Track) async throws -> [LyricsCandidate] {
        // A QQ Music track names its own recording; no search can do better.
        // If that fetch fails, searching remains possible.
        if ["tx", "qq", "qqmusic"].contains(sourceKey(of: track)),
           let response = await qqResponse(for: track) {
            return [ownCandidate(source: .qqMusic, id: hitID(track), track: track, response: response)]
        }
        var results: [LyricsCandidate] = []
        for hit in try await rankedSearch(track, platform: .tx).prefix(3) {
            try Task.checkCancellation()
            guard let response = await qqResponse(for: hit),
                  let candidate = makeCandidate(source: .qqMusic, id: hitID(hit), title: hit.name,
                                                artists: hit.artists.map(\.name), album: hit.album.name,
                                                duration: hit.duration, response: response, track: track)
            else { continue }
            results.append(candidate)
        }
        return results
    }

    /// QQ word-timed QRC first, with the line endpoint's translation merged
    /// in; the line payload alone when QRC is unavailable.
    private static func qqResponse(for track: Track) async -> LyricResponse? {
        let native = try? await LXCatalogService.nativeLyrics(for: track)
        if let musicID = track.sourceMetadata["id"], !musicID.isEmpty,
           let qrc = await QQQRCLyrics.lyricResponse(musicID: musicID) {
            if qrc.pureMusic != true, let translation = native?.tlyric, !translation.isEmpty {
                return LyricsSupplyAdapter.makeResponse(lrc: qrc.lrc?.lyric, tlyric: translation,
                                                         yrc: qrc.yrc?.lyric)
            }
            return qrc
        }
        guard let native else { return nil }
        return response(from: native)
    }

    private static func kugou(_ track: Track) async throws -> [LyricsCandidate] {
        // A Kugou track's hash names its recording; those hits need no
        // metadata match (they are often titled without the "(Live)" the
        // track carries). The catalogue adapter already resolves the hash
        // to KRC plaintext, which response(from:) turns into word timing.
        if ["kg", "kugou"].contains(sourceKey(of: track)),
           let native = try? await LXCatalogService.nativeLyrics(for: track),
           let response = response(from: native) {
            return [ownCandidate(source: .kugou, id: hitID(track), track: track, response: response)]
        }
        var results: [LyricsCandidate] = []
        for hit in try await rankedSearch(track, platform: .kg).prefix(3) {
            try Task.checkCancellation()
            guard let native = try? await LXCatalogService.nativeLyrics(for: hit),
                  let response = response(from: native),
                  let candidate = makeCandidate(source: .kugou, id: hitID(hit), title: hit.name,
                                                artists: hit.artists.map(\.name), album: hit.album.name,
                                                duration: hit.duration, response: response, track: track)
            else { continue }
            results.append(candidate)
        }
        return results
    }

    private static func qishui(_ track: Track) async throws -> [LyricsCandidate] {
        if ["sd", "qishui", "soda", "sodamusic", "qishui-music"].contains(sourceKey(of: track)),
           let response = await qishuiResponse(for: track) {
            return [ownCandidate(source: .qishui, id: hitID(track), track: track, response: response)]
        }
        var results: [LyricsCandidate] = []
        for hit in try await rankedSearch(track, platform: .sd).prefix(3) {
            try Task.checkCancellation()
            guard let response = await qishuiResponse(for: hit),
                  let candidate = makeCandidate(source: .qishui, id: hitID(hit), title: hit.name,
                                                artists: hit.artists.map(\.name), album: hit.album.name,
                                                duration: hit.duration, response: response, track: track)
            else { continue }
            results.append(candidate)
        }
        return results
    }

    private static func qishuiResponse(for track: Track) async -> LyricResponse? {
        let id = track.sourceMetadata["songmid"] ?? track.sourceMetadata["songId"] ?? String(track.id)
        guard !id.isEmpty, let payload = try? await QishuiCatalogService.lyrics(id: id) else { return nil }
        // The verbatim half rides in lxlyric so response(from:) classifies
        // it (YRC/QRC/LX/KRC) instead of trusting a format label.
        return response(from: LXCatalogService.NativeLyrics(
            lyric: payload.lrc, tlyric: nil, rlyric: nil, lxlyric: payload.yrc))
    }

    /// Bodian serves Kuwo's word-timed lyrics to anyone; Echo's Kuwo (kw)
    /// catalogue is that same supply. A Kuwo track names its own recording,
    /// others are matched by search.
    private static func bodian(_ track: Track) async throws -> [LyricsCandidate] {
        if ["kw", "kuwo"].contains(sourceKey(of: track)),
           let native = try? await LXCatalogService.nativeLyrics(for: track),
           let response = response(from: native) {
            return [ownCandidate(source: .bodian, id: hitID(track), track: track, response: response)]
        }
        var results: [LyricsCandidate] = []
        for hit in try await rankedSearch(track, platform: .kw).prefix(3) {
            try Task.checkCancellation()
            guard let native = try? await LXCatalogService.nativeLyrics(for: hit),
                  let response = response(from: native), response.nolyric != true,
                  let candidate = makeCandidate(source: .bodian, id: hitID(hit), title: hit.name,
                                                artists: hit.artists.map(\.name), album: hit.album.name,
                                                duration: hit.duration, response: response, track: track)
            else { continue }
            results.append(candidate)
        }
        return results
    }

    // MARK: - Response normalization

    /// LX catalogue payload → unified response, mirroring parseLX's
    /// classification: verbatim payloads (YRC/QRC/LX/KRC) become YRC, the
    /// main body stays LRC, translation/romaji ride along. Untimed bodies
    /// yield nil — a candidate must be scoreable, and plain text is not.
    static func response(from native: LXCatalogService.NativeLyrics) -> LyricResponse? {
        let mainLyric = LyricsSupplyAdapter.normalizedBody(native.lyric)
        var verbatimYRC: String?
        var verbatimFromMainLyric = false
        let candidates: [(body: String?, isMainLyric: Bool)] = [
            (native.lxlyric, false), (mainLyric, true),
        ]
        for candidate in candidates {
            guard let body = candidate.body.map(LyricsSupplyAdapter.normalizedBody),
                  !body.isEmpty else { continue }
            switch LyricsSupplyAdapter.classifyVerbatim(body) {
            case .krc:
                if let krc = LyricsSupplyAdapter.krcResponse(body) {
                    // KRC carries its own translation; an explicit catalogue
                    // translation/romaji still wins when present.
                    let translation = native.tlyric?.isEmpty == false ? native.tlyric : krc.tlyric?.lyric
                    return validated(LyricsSupplyAdapter.makeResponse(
                        lrc: krc.lrc?.lyric, tlyric: translation,
                        romalrc: native.rlyric, yrc: krc.yrc?.lyric,
                        pureMusic: krc.pureMusic))
                }
            case .yrc:
                verbatimYRC = body
                verbatimFromMainLyric = candidate.isMainLyric
            case .qrc:
                verbatimYRC = QRCLyricNormalizer.normalize(body)
                verbatimFromMainLyric = candidate.isMainLyric
            case .lxVerbatim:
                verbatimYRC = LyricsSupplyAdapter.convertLXVerbatimToYRC(body)
                verbatimFromMainLyric = candidate.isMainLyric
            case .none:
                continue
            }
            if verbatimYRC != nil { break }
        }

        let timedMain = TimedLyricParser.parseLRC(LyricsParser.shiftingLRCOffset(mainLyric))
            .filter { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }
        var lrc = mainLyric
        if verbatimFromMainLyric || timedMain.isEmpty {
            if let verbatimYRC, let generated = LyricsSupplyAdapter.generatedLRC(fromYRC: verbatimYRC) {
                lrc = generated
            } else if timedMain.isEmpty {
                return nil
            }
        }
        return validated(LyricsSupplyAdapter.makeResponse(
            lrc: lrc, tlyric: native.tlyric, romalrc: native.rlyric, yrc: verbatimYRC))
    }

    private static func validated(_ response: LyricResponse) -> LyricResponse? {
        let parsed = LyricsParser.parse(response)
        return (!parsed.isEmpty || parsed.isInstrumental) ? response : nil
    }

    static func response(lrc: String, translation: String? = nil, yrc: String? = nil) throws -> LyricResponse {
        guard !LyricsParser.parseLRC(lrc).isEmpty else { throw Failure.noMatch }
        return LyricsSupplyAdapter.makeResponse(lrc: lrc, tlyric: translation, yrc: yrc)
    }

    /// The shared instrumental marker, for platforms that flag instrumentals
    /// outside the lyric text (LRCLIB's instrumental) or in their own
    /// wording (QQ Music, handled by the supply adapter).
    static func instrumentalResponse() -> LyricResponse {
        LyricsSupplyAdapter.makeResponse(lrc: "[00:00.00]纯音乐，请欣赏", pureMusic: true)
    }

    // MARK: - Ranking

    /// Ranks search hits by metadata. When some hit names the song but none
    /// is accepted, the track's catalog aliases are loaded once (cached per
    /// artist) and the hits ranked again: "李闰珉" may be "Yiruma".
    static func rankedHits<Hit>(_ hits: [Hit], track: Track,
                                metadata: (Hit) -> (title: String, artists: [String], album: String?, duration: Double?)) async -> [Hit] {
        func ranked() -> [Hit] {
            hits.compactMap { hit -> (Hit, Double)? in
                let item = metadata(hit)
                return LyricsMatching.metadataScore(title: item.title, artists: item.artists, album: item.album,
                                                    duration: item.duration, track: track).map { (hit, $0) }
            }.sorted { $0.1 > $1.1 }.map(\.0)
        }
        let first = ranked()
        guard first.isEmpty, hits.contains(where: { LyricsMatching.titleMatch(metadata($0).title, track: track) != nil }) else {
            return first
        }
        await LyricsArtistAliases.shared.load(for: track)
        return ranked()
    }

    static func matchScore(title: String, artist: String, duration: Double, track: Track) -> Double? {
        guard LyricsMatching.metadataScore(title: title, artists: [artist], album: nil, duration: duration,
                                          track: track, instrumental: false) != nil else { return nil }
        return abs(duration - track.duration)
    }

    private static func makeCandidate(source: LyricsSource, id: String, title: String, artists: [String],
                                      album: String?, duration: Double?, response: LyricResponse, track: Track,
                                      matchedByID: Bool = false) -> LyricsCandidate? {
        let candidate = LyricsCandidate(source: source, id: id, title: title, artists: artists,
                                        album: album, duration: duration, response: response, matchedByID: matchedByID)
        return LyricsMatching.score(candidate, for: track) == nil ? nil : candidate
    }

    // MARK: - LRCLIB

    private static func lrclib(_ track: Track) async throws -> [LyricsCandidate] {
        // Search exposes album and duration for every recording. The exact get
        // endpoint can hide a better album match behind its single result.
        let search = try await request("https://lrclib.net/api/search", query: ["track_name": track.name,
            "artist_name": track.artists.first?.name ?? track.artistNames])
        return (search["results"] as? [[String: Any]] ?? []).compactMap { item in
            let instrumental = item["instrumental"] as? Bool == true
            guard let response = instrumental ? instrumentalResponse()
                    : try? response(lrc: item["syncedLyrics"] as? String ?? "") else { return nil }
            return makeCandidate(source: .lrclib, id: String(describing: item["id"] ?? ""),
                title: item["trackName"] as? String ?? "", artists: [item["artistName"] as? String ?? ""],
                album: item["albumName"] as? String, duration: (item["duration"] as? NSNumber)?.doubleValue,
                response: response, track: track)
        }
    }

    private static func request(_ base: String, query: [String: String] = [:]) async throws -> [String: Any] {
        var components = URLComponents(string: base)!
        if !query.isEmpty { components.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) } }
        var request = URLRequest(url: components.url!, timeoutInterval: 18)
        // Third-party requests never share the music account's cookies.
        request.httpShouldHandleCookies = false
        request.setValue("EchoMusic/1.0", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw Failure.invalidResponse }
        if http.statusCode == 404 { throw Failure.noMatch }
        guard (200..<300).contains(http.statusCode) else { throw Failure.invalidResponse }
        let json = try JSONSerialization.jsonObject(with: data)
        if let object = json as? [String: Any] { return object }
        if let list = json as? [[String: Any]] { return ["results": list] }
        throw Failure.invalidResponse
    }
}

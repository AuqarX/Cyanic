import Foundation

/// Outcome of one lyric source attempt (fix175 Cyanic
/// pipeline). `responded` means the source returned parsed
/// lyric lines; `empty` means it answered "no lyrics";
/// `failed` means a hard failure (network, decode, plugin
/// error) that must never be read as "instrumental";
/// `skipped` means the source was not attempted (disabled,
/// missing identifier, or no plugin supply).
nonisolated enum CyanicSourceOutcome: Sendable {
    case responded
    case empty
    case failed
    case skipped
}

/// One source's parsed lyric candidate, ready for ranking.
/// `matchScore` is the version-match confidence in 0...1
/// (exact-ID routes score 1.0; search routes score by
/// title/artist/duration/album agreement). `note` is a
/// short diagnostic explanation of the match.
nonisolated struct CyanicLyricCandidate: Sendable {
    let source: LyricSource
    let lines: [LyricLine]
    let matchScore: Double
    let candidateDurationSeconds: Int?
    let note: String
    var resolvedNeteaseID: Int? = nil
    var resolvedQQMid: String? = nil
    var resolvedKugouHash: String? = nil
}

/// Result of one fetcher run: a candidate when the source
/// produced parsed lines, plus the classified outcome.
nonisolated struct CyanicFetchResult: Sendable {
    let candidate: CyanicLyricCandidate?
    let outcome: CyanicSourceOutcome
}

/// NetEase fetch result. The payload rides along even when
/// no candidate was produced, because the pure-music
/// verdict reads the official instrumental flag from it.
nonisolated struct NeteaseFetchResult: Sendable {
    let candidate: CyanicLyricCandidate?
    let payload: NeteaseLyricPayload?
    let outcome: CyanicSourceOutcome
}

/// The five Cyanic lyric fetchers (fix175). Each fetcher
/// parses inside the fetch and returns only parsed lines;
/// an empty parse is `.empty`, never a candidate. All
/// fetchers are nonisolated and safe to run in a task
/// group off the main actor.
nonisolated enum CyanicLyricsFetchers {

    // MARK: - NetEase (plugin seam)

    static func netease(
        song: LyricsSongMetadata,
        using seam: @Sendable (Int) async throws -> NeteaseLyricPayload
    ) async -> NeteaseFetchResult {
        if song.id > 0 {
            BatteryUsageStore.shared.noteLyricFetch()
            let payload: NeteaseLyricPayload?
            do {
                payload = try await seam(song.id)
            } catch {
                payload = nil
            }
            if let payload, payload.isPureMusic {
                return NeteaseFetchResult(candidate: nil, payload: payload, outcome: .empty)
            }
            let lines = payload.map(parseNetease) ?? []
            if lines.isEmpty {
                // Exact-ID route produced nothing (plugin
                // failure or no collected lyric): fall
                // through to the strict search route below
                // instead of giving up on this source.
            } else if let payload {
            let shape = normalizedText(payload.yrc) != nil ? "YRC 逐字" : "LRC 逐行"
            let candidate = CyanicLyricCandidate(
                source: .netease,
                lines: lines,
                matchScore: 1.0,
                candidateDurationSeconds: song.durationSeconds > 0 ? song.durationSeconds : nil,
                note: "网易云 ID 精确命中（\(shape)）",
                resolvedNeteaseID: song.id
            )
            return NeteaseFetchResult(candidate: candidate, payload: payload, outcome: .responded)
            }
        }

        // 跨平台曲目（QQ/酷狗/本地）：反搜网易云获取官方 YRC 逐字与翻译/音译
        let canSearch = await MainActor.run {
            PluginManager.shared.canSearchSongs(provider: .netease)
                && PluginManager.shared.canFetchLyrics(provider: .netease)
        }
        guard canSearch else {
            return NeteaseFetchResult(candidate: nil, payload: nil, outcome: .skipped)
        }
        let manager = await MainActor.run { PluginManager.shared }
        BatteryUsageStore.shared.noteLyricFetch()
        do {
            let keyword = CyanicLyricMatching.searchKeyword(artist: song.artist, title: song.title)
            let results = try await manager.searchSongs(
                provider: .netease, keyword: keyword, limit: 12
            )
            let candidates = bestNeteaseMatches(song: song, results: results, limit: 2)
            guard !candidates.isEmpty else {
                return NeteaseFetchResult(candidate: nil, payload: nil, outcome: .empty)
            }
            var fallback: (candidate: CyanicLyricCandidate, payload: NeteaseLyricPayload)?
            var lastPayload: NeteaseLyricPayload?
            for matched in candidates {
                let neteaseID = matched.song.id
                guard neteaseID > 0 else { continue }
                let payload = try await seam(neteaseID)
                lastPayload = payload
                let lines = parseNetease(payload)
                guard !lines.isEmpty else { continue }
                let hasVerbatim = normalizedText(payload.yrc) != nil
                    && lines.contains(where: { !$0.syllables.isEmpty })
                let shape = hasVerbatim ? "YRC 逐字" : "LRC 逐行"
                let duration = matched.song.duration > 0
                    ? Int(matched.song.duration.rounded()) : nil
                let candidate = CyanicLyricCandidate(
                    source: .netease,
                    lines: lines,
                    matchScore: matched.score,
                    candidateDurationSeconds: duration,
                    note: "\(matched.note)（\(shape)）",
                    resolvedNeteaseID: neteaseID
                )
                if hasVerbatim {
                    return NeteaseFetchResult(candidate: candidate, payload: payload, outcome: .responded)
                }
                if fallback == nil {
                    fallback = (candidate, payload)
                }
            }
            if let fallback {
                return NeteaseFetchResult(
                    candidate: fallback.candidate, payload: fallback.payload, outcome: .responded
                )
            }
            return NeteaseFetchResult(candidate: nil, payload: lastPayload, outcome: .empty)
        } catch {
            return NeteaseFetchResult(candidate: nil, payload: nil, outcome: .failed)
        }
    }

    private static func bestNeteaseMatches(
        song: LyricsSongMetadata,
        results: [ProviderSong],
        limit: Int
    ) -> [(song: ProviderSong, score: Double, note: String)] {
        var scored: [(song: ProviderSong, score: Double, note: String)] = []
        for result in results {
            guard result.id > 0 else { continue }
            let duration = result.duration > 0 ? Int(result.duration.rounded()) : nil
            guard let match = CyanicLyricMatching.score(
                song: song,
                candidateTitle: result.name,
                candidateArtists: CyanicLyricMatching.artistNames(from: result.artists),
                candidateAlbum: result.album,
                candidateDurationSeconds: duration,
                durationTolerance: 3
            ) else { continue }
            scored.append((result, match.score, "网易云搜索匹配：\(match.note)"))
        }
        scored.sort { $0.score > $1.score }
        return Array(scored.prefix(limit))
    }

    private static func parseNetease(_ payload: NeteaseLyricPayload) -> [LyricLine] {
        if let yrc = normalizedText(payload.yrc) {
            return LyricParser.parse(
                yrc: yrc,
                lrc: payload.lrc ?? "",
                translatedYRC: payload.translatedYRC ?? "",
                translatedLRC: payload.translatedLRC ?? "",
                romanizedYRC: payload.romanizedYRC ?? "",
                romanizedLRC: payload.romanizedLRC ?? ""
            )
        }
        guard let lrc = normalizedText(payload.lrc) else { return [] }
        return LyricParser.parse(
            yrc: "",
            lrc: lrc,
            translatedLRC: payload.translatedLRC ?? "",
            romanizedLRC: payload.romanizedLRC ?? ""
        )
    }

    // MARK: - QQ (plugin)

    static func qq(song: LyricsSongMetadata) async -> CyanicFetchResult {
        BatteryUsageStore.shared.noteLyricFetch()
        let manager = await MainActor.run { PluginManager.shared }
        let canFetch = await MainActor.run {
            PluginManager.shared.canFetchLyrics(provider: .qq)
        }
        guard canFetch else {
            return CyanicFetchResult(candidate: nil, outcome: .skipped)
        }
        do {
            if let mid = normalizedText(song.qqSongMid), !mid.allSatisfy({ $0.isNumber }) {
                let target = ProviderSong(
                    id: Int(song.qqSongID ?? 0),
                    name: song.title,
                    artists: song.artist,
                    album: song.album,
                    coverURL: nil,
                    duration: TimeInterval(song.durationSeconds),
                    reference: .qq(QQTrackReference(
                        mid: mid, mediaMid: nil, albumMID: nil, artists: nil
                    ))
                )
                let response = try? await manager.lyrics(provider: .qq, song: target)
                let lines = response.map(parseQQ) ?? []
                if lines.isEmpty, let response {
                    _ = response
                    // Exact-mid route empty: fall through to
                    // strict search below.
                } else if let response {
                let shape = normalizedText(response.yrc?.lyric) != nil ? "QRC 逐字" : "LRC 逐行"
                let candidate = CyanicLyricCandidate(
                    source: .qqMusic,
                    lines: lines,
                    matchScore: 1.0,
                    candidateDurationSeconds: song.durationSeconds > 0 ? song.durationSeconds : nil,
                    note: "QQ songmid 精确命中（\(shape)）",
                    resolvedQQMid: mid
                )
                return CyanicFetchResult(candidate: candidate, outcome: .responded)
                }
            }
            do {
                let canSearch = await MainActor.run {
                    PluginManager.shared.canSearchSongs(provider: .qq)
                }
                guard canSearch else {
                    return CyanicFetchResult(candidate: nil, outcome: .skipped)
                }
                let keyword = CyanicLyricMatching.searchKeyword(artist: song.artist, title: song.title)
                let results = try await manager.searchSongs(
                    provider: .qq, keyword: keyword, limit: 12
                )
                let matchedList = bestQQMatches(song: song, results: results, limit: 2)
                guard !matchedList.isEmpty else {
                    return CyanicFetchResult(candidate: nil, outcome: .empty)
                }
                var fallbackCandidate: CyanicLyricCandidate?
                var lastFailure: Error?
                for matched in matchedList {
                    do {
                        guard let response = try await manager.lyrics(provider: .qq, song: matched.song) else {
                            continue
                        }
                        let lines = parseQQ(response)
                        guard !lines.isEmpty else { continue }
                        let hasVerbatim = normalizedText(response.yrc?.lyric) != nil
                            && lines.contains(where: { !$0.syllables.isEmpty })
                        let shape = hasVerbatim ? "QRC 逐字" : "LRC 逐行"
                        let candidateDuration = matched.song.duration > 0
                            ? Int(matched.song.duration.rounded()) : nil
                        let candidate = CyanicLyricCandidate(
                            source: .qqMusic,
                            lines: lines,
                            matchScore: matched.score,
                            candidateDurationSeconds: candidateDuration,
                            note: "\(matched.note)（\(shape)）",
                            resolvedQQMid: normalizedText(matched.song.qq?.mid)
                        )
                        if hasVerbatim {
                            return CyanicFetchResult(candidate: candidate, outcome: .responded)
                        }
                        if fallbackCandidate == nil {
                            fallbackCandidate = candidate
                        }
                    } catch {
                        if error is CancellationError || Task.isCancelled {
                            return CyanicFetchResult(candidate: nil, outcome: .failed)
                        }
                        lastFailure = error
                    }
                }
                if let fallbackCandidate {
                    return CyanicFetchResult(candidate: fallbackCandidate, outcome: .responded)
                }
                if let lastFailure {
                    await journalQQFailure(song: song, error: lastFailure)
                    return CyanicFetchResult(candidate: nil, outcome: .failed)
                }
                return CyanicFetchResult(candidate: nil, outcome: .empty)
            }
        } catch {
            if error is CancellationError || Task.isCancelled {
                return CyanicFetchResult(candidate: nil, outcome: .failed)
            }
            await journalQQFailure(song: song, error: error)
            return CyanicFetchResult(candidate: nil, outcome: .failed)
        }
    }

    private static func parseQQ(_ response: LyricResponse) -> [LyricLine] {
        if let yrc = normalizedText(response.yrc?.lyric) {
            return LyricParser.parse(
                yrc: yrc,
                lrc: response.lrc?.lyric ?? "",
                translatedYRC: response.ytlrc?.lyric ?? "",
                translatedLRC: response.tlyric?.lyric ?? "",
                romanizedYRC: response.yromalrc?.lyric ?? "",
                romanizedLRC: response.romalrc?.lyric ?? ""
            )
        }
        guard let lrc = normalizedText(response.lrc?.lyric) else { return [] }
        return LyricParser.parse(
            yrc: "",
            lrc: lrc,
            translatedLRC: response.tlyric?.lyric ?? "",
            romanizedLRC: response.romalrc?.lyric ?? ""
        )
    }

    private static func bestQQMatches(
        song: LyricsSongMetadata,
        results: [ProviderSong],
        limit: Int
    ) -> [(song: ProviderSong, score: Double, note: String)] {
        var scored: [(song: ProviderSong, score: Double, note: String)] = []
        for result in results {
            let duration = result.duration > 0 ? Int(result.duration.rounded()) : nil
            guard let match = CyanicLyricMatching.score(
                song: song,
                candidateTitle: result.name,
                candidateArtists: CyanicLyricMatching.artistNames(from: result.artists),
                candidateAlbum: result.album,
                candidateDurationSeconds: duration,
                durationTolerance: 3
            ) else { continue }
            scored.append((result, match.score, "QQ 搜索匹配：\(match.note)"))
        }
        scored.sort { $0.score > $1.score }
        return Array(scored.prefix(limit))
    }

    private static func journalQQFailure(song: LyricsSongMetadata, error: Error) async {
        await MainActor.run {
            DiagnosticLogStore.shared.append(
                level: .warning, category: "插件",
                message: "QQ 插件歌词失败，QQ 歌词源无供给",
                detail: "歌曲：《\(song.title)》 \(song.artist)\n插件原因：\(PlaybackFailure.describe(error))",
                runCategory: .lyrics)
        }
    }

    // MARK: - Kugou (KRC)

    static func kugou(song: LyricsSongMetadata) async -> CyanicFetchResult {
        BatteryUsageStore.shared.noteLyricFetch()
        do {
            if let directHash = normalizedText(song.kugouHash) {
                let candidateDuration = song.durationSeconds > 0 ? song.durationSeconds : nil
                let lyric = try? await KugouCatalogClient.lyricKRC(
                    hash: directHash, durationMS: song.durationSeconds * 1000
                )
                let lines = lyric.map {
                    parseKugou(wordLyric: $0.wordLyric, lineLyric: $0.lineLyric)
                } ?? []
                if !lines.isEmpty {
                let shape = normalizedText(lyric?.wordLyric) != nil ? "KRC 逐字" : "LRC 逐行"
                let candidate = CyanicLyricCandidate(
                    source: .kugou,
                    lines: lines,
                    matchScore: 1.0,
                    candidateDurationSeconds: candidateDuration,
                    note: "酷狗 hash 精确命中（\(shape)）",
                    resolvedKugouHash: directHash
                )
                return CyanicFetchResult(candidate: candidate, outcome: .responded)
                }
            }
            do {
                let keyword = CyanicLyricMatching.searchKeyword(artist: song.artist, title: song.title)
                let tracks = try await KugouCatalogClient.searchSongs(
                    keyword: keyword, page: 1, limit: 12
                ).tracks
                let matchedList = bestKugouMatches(song: song, tracks: tracks, limit: 2)
                guard !matchedList.isEmpty else {
                    return CyanicFetchResult(candidate: nil, outcome: .empty)
                }
                var fallbackCandidate: CyanicLyricCandidate?
                var sawFailure = false
                for matched in matchedList {
                    do {
                        let durationSec = matched.durationSeconds ?? song.durationSeconds
                        let lyric = try await KugouCatalogClient.lyricKRC(
                            hash: matched.hash, durationMS: max(durationSec, 0) * 1000
                        )
                        let lines = parseKugou(wordLyric: lyric.wordLyric, lineLyric: lyric.lineLyric)
                        guard !lines.isEmpty else { continue }
                        let hasVerbatim = normalizedText(lyric.wordLyric) != nil
                            && lines.contains(where: { !$0.syllables.isEmpty })
                        let shape = hasVerbatim ? "KRC 逐字" : "LRC 逐行"
                        let candidate = CyanicLyricCandidate(
                            source: .kugou,
                            lines: lines,
                            matchScore: matched.score,
                            candidateDurationSeconds: matched.durationSeconds,
                            note: "\(matched.note)（\(shape)）",
                            resolvedKugouHash: matched.hash
                        )
                        if hasVerbatim {
                            return CyanicFetchResult(candidate: candidate, outcome: .responded)
                        }
                        if fallbackCandidate == nil {
                            fallbackCandidate = candidate
                        }
                    } catch {
                        if error is CancellationError || Task.isCancelled {
                            return CyanicFetchResult(candidate: nil, outcome: .failed)
                        }
                        sawFailure = true
                    }
                }
                if let fallbackCandidate {
                    return CyanicFetchResult(candidate: fallbackCandidate, outcome: .responded)
                }
                return CyanicFetchResult(candidate: nil, outcome: sawFailure ? .failed : .empty)
            }
        } catch {
            return CyanicFetchResult(candidate: nil, outcome: .failed)
        }
    }

    private static func parseKugou(wordLyric: String?, lineLyric: String?) -> [LyricLine] {
        if let word = normalizedText(wordLyric) {
            return LyricParser.parse(yrc: word, lrc: lineLyric ?? "")
        }
        guard let line = normalizedText(lineLyric) else { return [] }
        return LyricParser.parse(yrc: "", lrc: line)
    }

    private static func bestKugouMatches(
        song: LyricsSongMetadata,
        tracks: [Track],
        limit: Int
    ) -> [(hash: String, score: Double, note: String, durationSeconds: Int?)] {
        var scored: [(hash: String, score: Double, note: String, durationSeconds: Int?)] = []
        for track in tracks {
            guard let hash = normalizedText(track.sourceMetadata["hash"]) else { continue }
            let duration = track.durationMS > 0 ? track.durationMS / 1000 : nil
            guard let match = CyanicLyricMatching.score(
                song: song,
                candidateTitle: track.name,
                candidateArtists: track.artists.map(\.name),
                candidateAlbum: track.album.name,
                candidateDurationSeconds: duration,
                durationTolerance: 3
            ) else { continue }
            scored.append((hash, match.score, "酷狗搜索匹配：\(match.note)", duration))
        }
        scored.sort { $0.score > $1.score }
        return Array(scored.prefix(limit))
    }

    // MARK: - AMLL (TTML mirror + raw LYS fallback)

    static func amll(song: LyricsSongMetadata) async -> CyanicFetchResult {
        let mid = normalizedText(song.qqSongMid)
        guard song.id > 0 || mid != nil else {
            return CyanicFetchResult(candidate: nil, outcome: .skipped)
        }
        BatteryUsageStore.shared.noteLyricFetch()
        var sawHardFailure = false

        // Route 1+2: TTML from the mirror, NetEase index first.
        var ttmlRoutes: [(index: String, key: String, label: String)] = []
        if song.id > 0 {
            ttmlRoutes.append((index: "ncm-lyrics", key: String(song.id), label: "ncm"))
        }
        if let mid {
            ttmlRoutes.append((index: "qq-lyrics", key: mid, label: "qq"))
        }
        // Routes whose TTML metadata proved the entry does
        // not belong to this song; the LYS form of the same
        // entry must not slip past the guard.
        var metadataRejectedRoutes: Set<String> = []
        for route in ttmlRoutes {
            switch await fetchAMLLTTML(index: route.index, key: route.key) {
            case .found(let ttml):
                let metadata = AMLLLyricMetadata(ttml: ttml)
                if let metadata, !metadata.matches(song: song) {
                    metadataRejectedRoutes.insert("\(route.index)/\(route.key)")
                    continue
                }
                let lines = TTMLLyricParser.parse(ttml)
                guard !lines.isEmpty else { continue }
                let corroborated = metadata != nil
                let candidate = CyanicLyricCandidate(
                    source: .amll,
                    lines: lines,
                    matchScore: corroborated ? 1.0 : 0.95,
                    candidateDurationSeconds: song.durationSeconds > 0 ? song.durationSeconds : nil,
                    note: corroborated
                        ? "AMLL \(route.label) TTML（ID 与元数据一致）"
                        : "AMLL \(route.label) TTML（ID 命中）"
                )
                return CyanicFetchResult(candidate: candidate, outcome: .responded)
            case .noEntry:
                continue
            case .hardFailure:
                sawHardFailure = true
                continue
            }
        }

        // Route 3+4: raw .lys from the upstream repository.
        for route in ttmlRoutes
        where !metadataRejectedRoutes.contains("\(route.index)/\(route.key)") {
            switch await fetchAMLLLYS(index: route.index, key: route.key) {
            case .found(let yrc):
                let lines = LyricParser.parse(yrc: yrc, lrc: "")
                guard !lines.isEmpty else { continue }
                let candidate = CyanicLyricCandidate(
                    source: .amll,
                    lines: lines,
                    matchScore: 0.95,
                    candidateDurationSeconds: song.durationSeconds > 0 ? song.durationSeconds : nil,
                    note: "AMLL \(route.label) LYS 逐字（ID 命中）"
                )
                return CyanicFetchResult(candidate: candidate, outcome: .responded)
            case .noEntry:
                continue
            case .hardFailure:
                sawHardFailure = true
                continue
            }
        }

        return CyanicFetchResult(
            candidate: nil,
            outcome: sawHardFailure ? .failed : .empty
        )
    }

    private enum AMLLRouteResult {
        case found(String)
        case noEntry
        case hardFailure
    }

    private static func fetchAMLLTTML(index: String, key: String) async -> AMLLRouteResult {
        guard let url = URL(string: "https://amlldb.bikonoo.com/\(index)/\(key).ttml") else {
            return .hardFailure
        }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue(
            "application/ttml+xml, application/xml;q=0.9, text/xml;q=0.8",
            forHTTPHeaderField: "Accept"
        )
        // fix222 面 C：歌词分桶（lyrics）迁移——新 API
        // 一次记请求/字节/失败并入总计数，不再叠加
        // noteNetwork*。404 为「无条目」正常应答，
        // 不记 failed；取消不记 failed（请求已计）。
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            BatteryUsageStore.shared.recordNetwork(
                bucket: .lyrics, bytesIn: Int64(data.count), bytesOut: 0,
                failed: !(200..<300).contains(status) && status != 404)
            try Task.checkCancellation()
            guard let http = response as? HTTPURLResponse else { return .hardFailure }
            if http.statusCode == 404 { return .noEntry }
            guard (200..<300).contains(http.statusCode) else { return .hardFailure }
            guard let source = String(data: data, encoding: .utf8) else { return .hardFailure }
            let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
            guard source.contains("<tt"), trimmed != "歌词不存在" else { return .noEntry }
            return .found(source)
        } catch is CancellationError {
            BatteryUsageStore.shared.recordNetwork(
                bucket: .lyrics, bytesIn: 0, bytesOut: 0, failed: false)
            return .hardFailure
        } catch {
            BatteryUsageStore.shared.recordNetwork(
                bucket: .lyrics, bytesIn: 0, bytesOut: 0, failed: true)
            return .hardFailure
        }
    }

    private static func fetchAMLLLYS(index: String, key: String) async -> AMLLRouteResult {
        guard let url = URL(
            string: "https://raw.githubusercontent.com/amll-dev/amll-ttml-db/main/\(index)/\(key).lys"
        ) else {
            return .hardFailure
        }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("text/plain", forHTTPHeaderField: "Accept")
        // fix222 面 C：歌词分桶迁移（口径同 fetchAMLLTTML）。
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            BatteryUsageStore.shared.recordNetwork(
                bucket: .lyrics, bytesIn: Int64(data.count), bytesOut: 0,
                failed: !(200..<300).contains(status) && status != 404)
            try Task.checkCancellation()
            guard let http = response as? HTTPURLResponse else { return .hardFailure }
            if http.statusCode == 404 { return .noEntry }
            guard (200..<300).contains(http.statusCode) else { return .hardFailure }
            guard let lys = String(data: data, encoding: .utf8) else { return .hardFailure }
            guard let yrc = convertLYSToYRC(lys) else { return .noEntry }
            return .found(yrc)
        } catch is CancellationError {
            BatteryUsageStore.shared.recordNetwork(
                bucket: .lyrics, bytesIn: 0, bytesOut: 0, failed: false)
            return .hardFailure
        } catch {
            BatteryUsageStore.shared.recordNetwork(
                bucket: .lyrics, bytesIn: 0, bytesOut: 0, failed: true)
            return .hardFailure
        }
    }

    /// Converts AMLL `.lys` word-timed lines to YRC text.
    /// A lys line is `[voice]word(startMS,durationMS)...`;
    /// zero-timed segments (spaces) fold into the previous
    /// segment so no `(0,0)` timing reaches the parser.
    /// Returns nil when no timed segment survives.
    static func convertLYSToYRC(_ lys: String) -> String? {
        var output: [String] = []
        for rawLine in lys.split(separator: "\n", omittingEmptySubsequences: true) {
            var line = String(rawLine)
            if line.hasPrefix("["), let close = line.firstIndex(of: "]") {
                line = String(line[line.index(after: close)...])
            }
            var segments: [(start: Int, duration: Int, text: String)] = []
            var cursor = line.startIndex
            while cursor < line.endIndex {
                guard let open = line[cursor...].firstIndex(of: "("),
                      let close = line[open...].firstIndex(of: ")") else { break }
                let text = String(line[cursor..<open])
                let timingText = line[line.index(after: open)..<close]
                let parts = timingText.split(separator: ",")
                if parts.count == 2,
                   let start = Int(parts[0].trimmingCharacters(in: .whitespaces)),
                   let duration = Int(parts[1].trimmingCharacters(in: .whitespaces)) {
                    if start == 0 && duration == 0 {
                        if !segments.isEmpty {
                            segments[segments.count - 1].text += text
                        }
                    } else {
                        segments.append((start: start, duration: duration, text: text))
                    }
                }
                cursor = line.index(after: close)
            }
            guard let first = segments.first, let last = segments.last else { continue }
            let lineDuration = max(last.start + last.duration - first.start, 0)
            var yrc = "[\(first.start),\(lineDuration)]"
            for segment in segments {
                yrc += "(\(segment.start),\(segment.duration),0)\(segment.text)"
            }
            output.append(yrc)
        }
        return output.isEmpty ? nil : output.joined(separator: "\n")
    }

    // MARK: - LRCLIB

    static func lrclib(song: LyricsSongMetadata) async -> CyanicFetchResult {
        BatteryUsageStore.shared.noteLyricFetch()
        do {
            if let hit = try await lrclibGet(song: song) {
                return hit
            }
            if let hit = try await lrclibSearch(song: song) {
                return hit
            }
            return CyanicFetchResult(candidate: nil, outcome: .empty)
        } catch is CancellationError {
            return CyanicFetchResult(candidate: nil, outcome: .failed)
        } catch {
            return CyanicFetchResult(candidate: nil, outcome: .failed)
        }
    }

    private struct LRCLIBPayload: Decodable {
        let trackName: String?
        let artistName: String?
        let albumName: String?
        let duration: Double?
        let instrumental: Bool?
        let syncedLyrics: String?
    }

    private static func lrclibGet(song: LyricsSongMetadata) async throws -> CyanicFetchResult? {
        var components = URLComponents(string: "https://lrclib.net/api/get")!
        var items = [
            URLQueryItem(name: "track_name", value: song.title),
            URLQueryItem(name: "artist_name", value: song.artist),
        ]
        if !song.album.isEmpty {
            items.append(URLQueryItem(name: "album_name", value: song.album))
        }
        if song.durationSeconds > 0 {
            items.append(URLQueryItem(name: "duration", value: String(song.durationSeconds)))
        }
        components.queryItems = items
        guard let url = components.url else { throw LyricSourceError.invalidResponse }
        guard let data = try await lrclibData(url) else { return nil }
        guard let payload = try? JSONDecoder().decode(LRCLIBPayload.self, from: data) else {
            throw LyricSourceError.invalidResponse
        }
        guard let synced = syncedText(from: payload) else { return nil }
        let lines = LyricParser.parse(yrc: "", lrc: synced)
        guard !lines.isEmpty else { return nil }
        let match = CyanicLyricMatching.score(
            song: song,
            candidateTitle: payload.trackName ?? song.title,
            candidateArtists: CyanicLyricMatching.artistNames(from: payload.artistName ?? song.artist),
            candidateAlbum: payload.albumName ?? song.album,
            candidateDurationSeconds: payload.duration.map { Int($0.rounded()) },
            durationTolerance: 2
        )
        let candidate = CyanicLyricCandidate(
            source: .lrclib,
            lines: lines,
            matchScore: match?.score ?? 0.9,
            candidateDurationSeconds: payload.duration.map { Int($0.rounded()) },
            note: "LRCLIB /api/get 精确命中"
        )
        return CyanicFetchResult(candidate: candidate, outcome: .responded)
    }

    private static func lrclibSearch(song: LyricsSongMetadata) async throws -> CyanicFetchResult? {
        var components = URLComponents(string: "https://lrclib.net/api/search")!
        components.queryItems = [
            URLQueryItem(name: "track_name", value: song.title),
            URLQueryItem(name: "artist_name", value: song.artist),
        ]
        guard let url = components.url else { throw LyricSourceError.invalidResponse }
        guard let data = try await lrclibData(url) else { return nil }
        guard let rows = try? JSONDecoder().decode([LRCLIBPayload].self, from: data) else {
            throw LyricSourceError.invalidResponse
        }
        var best: (payload: LRCLIBPayload, synced: String, score: Double, note: String)?
        for row in rows {
            guard let synced = syncedText(from: row) else { continue }
            guard let match = CyanicLyricMatching.score(
                song: song,
                candidateTitle: row.trackName ?? "",
                candidateArtists: CyanicLyricMatching.artistNames(from: row.artistName ?? ""),
                candidateAlbum: row.albumName ?? "",
                candidateDurationSeconds: row.duration.map { Int($0.rounded()) },
                durationTolerance: 2
            ) else { continue }
            if best == nil || match.score > best!.score {
                best = (row, synced, match.score, match.note)
            }
        }
        guard let best else { return nil }
        let lines = LyricParser.parse(yrc: "", lrc: best.synced)
        guard !lines.isEmpty else { return nil }
        let candidate = CyanicLyricCandidate(
            source: .lrclib,
            lines: lines,
            matchScore: best.score,
            candidateDurationSeconds: best.payload.duration.map { Int($0.rounded()) },
            note: "LRCLIB 搜索匹配：\(best.note)"
        )
        return CyanicFetchResult(candidate: candidate, outcome: .responded)
    }

    /// Returns response data on 2xx, nil on 404; throws on
    /// any other status so a hard failure is never read as
    /// "no lyrics".
    private static func lrclibData(_ url: URL) async throws -> Data? {
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("Cyanic (iOS music player)", forHTTPHeaderField: "User-Agent")
        // fix222 面 C：歌词分桶迁移。lrclibData 以 throw
        // 表达失败：传输 throw 在 catch 内记 failed 后
        // 原样上抛；拿到响应后按状态记一次（404 记
        // 非 failed，与 AMLL 两路同口径）。
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            let cancelled = error is CancellationError
                || (error as? URLError)?.code == .cancelled
            BatteryUsageStore.shared.recordNetwork(
                bucket: .lyrics, bytesIn: 0, bytesOut: 0, failed: !cancelled)
            throw error
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        BatteryUsageStore.shared.recordNetwork(
            bucket: .lyrics, bytesIn: Int64(data.count), bytesOut: 0,
            failed: !(200..<300).contains(status) && status != 404)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else {
            throw LyricSourceError.invalidResponse
        }
        if http.statusCode == 404 { return nil }
        guard (200..<300).contains(http.statusCode) else {
            throw LyricSourceError.invalidResponse
        }
        return data
    }

    private static func syncedText(from payload: LRCLIBPayload) -> String? {
        guard payload.instrumental != true else { return nil }
        return normalizedText(payload.syncedLyrics)
    }

    // MARK: - Shared helpers

    static func normalizedText(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// Version matching shared by the search-based fetchers
/// (QQ, Kugou, LRCLIB). A candidate must agree on the
/// normalized title, carry a compatible artist, and sit
/// within the duration tolerance when both durations are
/// known; accompaniment / piano / cover variants are
/// rejected unless the playing track is itself such a
/// variant. The score weights title 0.4, artist 0.3,
/// duration 0.25 (linearly decaying with the difference),
/// and album 0.05.
nonisolated enum CyanicLyricMatching {
    struct Match: Sendable {
        let score: Double
        let note: String
    }

    /// Variant markers rejected unless the playing track
    /// is itself that variant. Latin markers carry a
    /// boundary prefix so titles merely containing the
    /// letters ("Alive", "Deliver") are not rejected.
    private static let variantMarkers = [
        "伴奏", "钢琴版", "钢琴演奏", "演奏版", "翻唱",
        "instrumental", "karaoke", "off vocal",
        "现场", "演唱会", "sped up", "slowed",
        "(live", "（live", "[live", "【live", "- live",
        " live版", " live 版", "live ver",
        "(remix", "（remix", "[remix", "【remix", "- remix",
        " remix版", " remix 版",
        "(dj", "（dj", "[dj", "【dj", "- dj", " dj版", " dj 版",
    ]

    static func score(
        song: LyricsSongMetadata,
        candidateTitle: String,
        candidateArtists: [String],
        candidateAlbum: String,
        candidateDurationSeconds: Int?,
        durationTolerance: Int
    ) -> Match? {
        let titleKey = AggregateSearchService.normalized(song.title)
        let candidateTitleKey = AggregateSearchService.normalized(candidateTitle)
        let coreTitleKey = AggregateSearchService.normalized(coreTitle(song.title))
        let candidateCoreKey = AggregateSearchService.normalized(coreTitle(candidateTitle))
        let exactTitle = !titleKey.isEmpty && candidateTitleKey == titleKey
        let coreMatch = !exactTitle && !coreTitleKey.isEmpty && candidateCoreKey == coreTitleKey
        guard exactTitle || coreMatch else {
            return nil
        }
        let songIsVariant = variantMarkers.contains {
            song.title.lowercased().contains($0)
        }
        if !songIsVariant,
           variantMarkers.contains(where: { candidateTitle.lowercased().contains($0) }) {
            return nil
        }

        var notes = [exactTitle ? "标题相等" : "主标题相等"]
        let songArtists = artistNames(from: song.artist)
            .map { AggregateSearchService.normalized($0) }
            .filter { !$0.isEmpty }
        let candidateKeys = candidateArtists
            .map { AggregateSearchService.normalized($0) }
            .filter { !$0.isEmpty }
        let artistCredit: Double
        if songArtists.isEmpty || candidateKeys.isEmpty {
            artistCredit = 0.15
            notes.append("歌手未知")
        } else if candidateKeys.contains(where: { songArtists.contains($0) }) {
            artistCredit = 0.3
            notes.append("歌手相等")
        } else if candidateKeys.contains(where: { candidate in
            songArtists.contains { $0.contains(candidate) || candidate.contains($0) }
        }) {
            artistCredit = 0.22
            notes.append("歌手包含")
        } else {
            return nil
        }

        let durationCredit: Double
        if song.durationSeconds > 0, let candidateDuration = candidateDurationSeconds,
           candidateDuration > 0 {
            let diff = abs(candidateDuration - song.durationSeconds)
            guard diff <= durationTolerance else { return nil }
            durationCredit = 0.25 * (1.0 - Double(diff) / Double(durationTolerance + 1))
            notes.append("时长差 \(diff)s")
        } else {
            durationCredit = 0.125
            notes.append("时长未知")
        }

        let albumCredit: Double
        let songAlbumKey = AggregateSearchService.normalized(song.album)
        let candidateAlbumKey = AggregateSearchService.normalized(candidateAlbum)
        if !songAlbumKey.isEmpty && songAlbumKey == candidateAlbumKey {
            albumCredit = 0.05
            notes.append("专辑相等")
        } else if songAlbumKey.isEmpty || candidateAlbumKey.isEmpty {
            albumCredit = 0.025
        } else {
            albumCredit = 0
            notes.append("专辑不同")
        }

        let total = min(0.4 + artistCredit + durationCredit + albumCredit - (exactTitle ? 0 : 0.05), 1.0)
        return Match(score: max(total, 0), note: notes.joined(separator: "·"))
    }

    static func searchKeyword(artist: String, title: String) -> String {
        let stripped = coreTitle(title)
        let useTitle = stripped.isEmpty ? title : stripped
        let trimmedArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedArtist.isEmpty ? useTitle : "\(trimmedArtist) \(useTitle)"
    }

    /// Strips non-variant decorative suffixes such as `(feat. ...)`,
    /// `(Remaster)`, `[Explicit]`, or `- 2022 Remastered` so cross-platform
    /// matches don't fail on formatting differences while variant markers
    /// (live/dj/remix/伴奏/翻唱) stay checked separately.
    static func coreTitle(_ title: String) -> String {
        var result = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let patterns = [
            #"\s*[\(\[（【](?:feat\.?|ft\.?|with|prod\.?|remaster(?:ed)?|explicit|deluxe|bonus|original|album\s*version|\d{4}\s*版?)[^)\]）】]*[\)\]）】]"#,
            #"\s*[-–—]\s*(?:remaster(?:ed)?(?:\s*\d{4})?|\d{4}\s*(?:remaster(?:ed)?|版)|explicit).*$"#,
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                let range = NSRange(result.startIndex..., in: result)
                result = regex.stringByReplacingMatches(in: result, options: [], range: range, withTemplate: "")
            }
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Splits a joined artist string ("A,B" / "A/B" / "A、B")
    /// into individual names.
    static func artistNames(from joined: String) -> [String] {
        joined
            .components(separatedBy: CharacterSet(charactersIn: ",，、/&"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}

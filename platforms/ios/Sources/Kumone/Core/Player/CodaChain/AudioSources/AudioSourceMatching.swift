#if os(iOS)
import Foundation

// 移植自 Coda 0.1.7 `AudioSourceMatching.swift` + `AudioSourceTrackMatcher.swift`。
// Coda 的 `RecordingMatcher` 在 Cyanic 对应既有 `NeteaseTrackMatcher`
// （标题/歌手/时长严格匹配，含伴奏版排除）；本层只做适配，不改匹配规则本身。

/// Tier helpers shared by the platforms' playback sources.
enum AudioSourceTiers {
    /// Basic tiers every platform understands; the platform-specific
    /// mixes map to Hi-Res when another platform is asked.
    static func basic(_ quality: AudioQuality) -> AudioQuality {
        switch quality {
        case .standard, .higher, .exhigh, .lossless, .hires: return quality
        case .master, .atmos, .dolby, .surround: return .hires
        }
    }

    /// Comparable rank of a tier, higher is better (Coda's 0-5
    /// bands): the spatial mixes and the master tier share the
    /// top band, so a race judges them by the goal's spatial
    /// rule, not by an invented order among them.
    static func rank(_ quality: AudioQuality) -> Int {
        switch quality {
        case .standard: return 0
        case .higher: return 1
        case .exhigh: return 2
        case .lossless: return 3
        case .hires: return 4
        case .master, .atmos, .dolby, .surround: return 5
        }
    }

    /// Rank of an LX token / provider label; nil when unjudgeable.
    static func rank(token: String?) -> Int? {
        guard let token, !token.isEmpty else { return nil }
        if let named = LXQualityToken.named(token.lowercased()) {
            if named.token == "192k" { return 1 }
            return rank(named.tier)
        }
        if let quality = AudioQuality(lxType: token) { return rank(quality) }
        if let quality = AudioQuality(neteaseLevel: token) { return rank(quality) }
        return nil
    }

    /// The tier a measured bitrate actually serves, for checking a
    /// server-named tier against its file.
    static func tier(forBitrate bitrate: Int) -> AudioQuality? {
        switch bitrate {
        case ..<160_000: return .standard
        case ..<260_000: return .higher
        case ..<500_000: return .exhigh
        case ..<1_500_000: return .lossless
        default: return .hires
        }
    }

    /// Asks a source for each tier and keeps the distinct tiers it
    /// actually serves. A platform that refuses this account
    /// everything throws `CodaChainResolveError.noPermission`.
    static func probe(_ source: any AudioSource, _ query: AudioSourceQuery,
                      _ tiers: [AudioQuality]) async throws -> [SourceQualityOption] {
        var options: [SourceQualityOption] = []
        var refusal: String?
        for tier in tiers {
            let stream: AudioSourceStream?
            let askedAt = Date()
            do {
                stream = try await source.resolve(query, quality: tier)
            } catch let miss as AudioSourceMiss {
                if case .noStream(let reason) = miss { refusal = refusal ?? reason }
                if case .noPermission(let reason) = miss { refusal = refusal ?? reason }
                continue
            } catch {
                continue
            }
            guard let stream, let served = stream.quality, !stream.isTrial else { continue }
            // A tier named by the server is checked against its
            // bitrate as well; distinct served tiers only.
            let option = SourceQualityOption(
                quality: served, token: stream.qualityToken ?? served.lxType,
                title: SourceQualityOption.unifiedTitle(
                    quality: served, provider: source.id.platformCode,
                    bitrate: stream.bitrate),
                sourceID: source.id, bitrate: stream.bitrate,
                format: stream.format,
                responseTimeMS: Int(Date().timeIntervalSince(askedAt) * 1000)
            ).checked(bitrate: stream.bitrate)
            guard !options.contains(where: { $0.effectiveQuality == option.effectiveQuality })
            else { continue }
            options.append(option)
        }
        // Nothing plays and the platform said why: no permission, not "not found".
        if options.isEmpty, let refusal {
            throw CodaChainResolveError.noPermission(source: source.id, reason: refusal)
        }
        return options
    }
}

/// Picks the search hit on another platform that is the same
/// recording, under the strict playback policy: playing nothing
/// beats playing the wrong version. Cyanic 的严格规则在
/// `NeteaseTrackMatcher.bestCandidate`（标题归一 + 歌手交集 +
/// 时长门控 + 伴奏版排除），本层直接复用。
enum AudioSourceTrackMatcher {
    /// The hits of one search page considered. Some platforms rank
    /// covers above the original, which the identity checks turn away.
    static let candidateLimit = 10

    /// The matched track on another platform, or nil. Goes through
    /// the shared match cache so playback, tier switches and the
    /// quality menu search each platform once.
    static func matchedTrack(_ query: AudioSourceQuery, on platformCode: String) async -> Track? {
        if platformCode == query.originCode { return query.track }
        return await AudioSourceMatchCache.shared.track(
            platformCode: platformCode, query: query) {
            await LXCatalogService.matchingTrack(query.track, on: platformCode)
        }
    }

    /// The best acceptable candidate, or nil when none passes.
    static func best<Payload>(_ query: AudioSourceQuery,
                              in candidates: [AudioSourceCandidate<Payload>]) -> Payload? {
        candidates.prefix(candidateLimit)
            .compactMap { candidate in score(query, candidate).map { (candidate.payload, $0) } }
            .max { $0.1 < $1.1 }?.0
    }

    /// Nil rejects the candidate; a higher score is a closer match.
    /// Strict playback policy: normalized titles must match (exact or
    /// one containing the other with a matching artist), artists must
    /// overlap when both sides name them, and durations must agree
    /// within 12 s when both are known.
    static func score<Payload>(_ query: AudioSourceQuery,
                               _ candidate: AudioSourceCandidate<Payload>) -> Double? {
        let targetTitle = normalize(query.title)
        let candidateTitle = normalize(candidate.title)
        guard !targetTitle.isEmpty, !candidateTitle.isEmpty else { return nil }
        guard !isInstrumentalVariant(candidate.title, target: query.title) else { return nil }
        let titleExact = targetTitle == candidateTitle
        let titleContains = targetTitle.contains(candidateTitle)
            || candidateTitle.contains(targetTitle)
        guard titleExact || titleContains else { return nil }

        let targetArtists = artistTokens(query.artists.joined(separator: " / "))
        let candidateArtists = artistTokens(candidate.artist)
        let artistMatch = !targetArtists.isDisjoint(with: candidateArtists)
        if !targetArtists.isEmpty, !candidateArtists.isEmpty, !artistMatch {
            return nil
        }
        if !titleExact, !artistMatch { return nil }

        var score = titleExact ? 100.0 : 60.0
        if artistMatch { score += 40 }
        if query.durationMS > 0, candidate.durationMS > 0 {
            let diff = abs(query.durationMS - candidate.durationMS)
            guard diff <= 12_000 else { return nil }
            score += max(0, 20 - Double(diff) / 1000)
        }
        if !query.album.isEmpty, normalize(query.album) == normalize(candidate.album) {
            score += 10
        }
        return score
    }

    private static func normalize(_ text: String) -> String {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .joined()
    }

    private static func artistTokens(_ text: String) -> Set<String> {
        Set(text.lowercased()
            .components(separatedBy: CharacterSet(charactersIn: "/、,&+·・"))
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty })
    }

    private static func isInstrumentalVariant(_ candidateTitle: String, target: String) -> Bool {
        let markers = ["伴奏", "纯音乐", "钢琴版", "钢琴演奏", "演奏版", "轻音乐",
                       "无人声", "instrumental", "karaoke", "off vocal", "offvocal",
                       "piano version", "piano cover"]
        let candidate = candidateTitle.lowercased()
        let target = target.lowercased()
        return markers.contains { candidate.contains($0) && !target.contains($0) }
    }
}

/// The matched track per platform, so playback, tier switches and
/// the quality menu search each platform once.
actor AudioSourceMatchCache {
    static let shared = AudioSourceMatchCache()
    private static let lifetime: TimeInterval = 10 * 60

    private struct Key: Hashable {
        let platformCode: String
        let playbackKey: String
    }

    private var entries: [Key: (expiry: Date, track: Track?)] = [:]

    func track(platformCode: String, query: AudioSourceQuery,
               search: @Sendable () async -> Track?) async -> Track? {
        let key = Key(platformCode: platformCode, playbackKey: query.playbackKey)
        let now = Date()
        if let entry = entries[key], entry.expiry > now { return entry.track }
        let track = await search()
        if entries.count > 300 { entries = entries.filter { $0.value.expiry > now } }
        entries[key] = (now.addingTimeInterval(Self.lifetime), track)
        return track
    }

    func removeAll() {
        entries.removeAll()
    }
}
#endif

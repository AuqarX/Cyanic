import Foundation

/// Matches a track from an LX provider to the corresponding NetEase song.
///
/// LX song IDs are provider-specific, so using the ID directly against a
/// NetEase endpoint can return a different song or a 404.  Matching by title,
/// artist and duration keeps lyric/comment metadata attached to the right
/// recording.
enum NeteaseTrackMatcher {
    private struct ScoredCandidate {
        let candidate: Track
        let score: Int
    }

    static func bestCandidate(for track: Track, in candidates: [Track]) -> Track? {
        bestCandidate(for: track, in: candidates, requireDuration: true)
    }

    /// Metadata such as comments can still be useful when an LX provider's
    /// recording duration differs from NetEase's edit by more than 12 seconds.
    /// Keep the exact title/artist checks, but do not reject that version solely
    /// because of duration.
    static func bestMetadataCandidate(for track: Track, in candidates: [Track]) -> Track? {
        bestCandidate(for: track, in: candidates, requireDuration: false)
    }

    /// Last-resort metadata match used for public comments. Some providers
    /// include a translated artist string, featured-artist suffix, or an
    /// empty artist field even though the title is exact. Comments are read
    /// only, so retaining an exact-title match is more useful than failing
    /// the entire comments sheet on an artist formatting difference.
    ///
    /// Build130 tightening: a title-only match must still be
    /// artist-compatible (or duration-close when an artist is
    /// unknown) and must not be an instrumental cover. The
    /// previous first-title-match picked a piano cover of
    /// 周杰伦《发如雪》 whose NetEase payload is officially
    /// pure-music, which then surfaced as 「纯音乐，请欣赏」
    /// for the vocal QQ recording.
    static func bestTitleCandidate(for track: Track, in candidates: [Track]) -> Track? {
        let title = normalizedTitle(track.name)
        guard !title.isEmpty else { return nil }
        let targetArtists = artistTokens(track.artistNames)
        return candidates.first { candidate in
            guard normalizedTitle(candidate.name) == title else { return false }
            guard !isInstrumentalVariant(candidate.name, target: track.name) else {
                return false
            }
            let candidateArtists = artistTokens(candidate.artistNames)
            if !targetArtists.isEmpty, !candidateArtists.isEmpty {
                return !targetArtists.isDisjoint(with: candidateArtists)
            }
            // Artist unknown on one side: require a close
            // duration so a same-title recording by someone
            // else is not adopted blindly.
            guard track.duration > 0, candidate.duration > 0 else {
                return false
            }
            return abs(track.duration - candidate.duration) <= 8
        }
    }

    /// Titles marking an instrumental / accompaniment variant
    /// of a song. A candidate carrying one of these markers
    /// while the target does not is a different recording for
    /// lyric purposes.
    private static func isInstrumentalVariant(
        _ candidateTitle: String,
        target targetTitle: String
    ) -> Bool {
        let markers = [
            "伴奏", "纯音乐", "钢琴版", "钢琴演奏", "演奏版", "轻音乐",
            "无人声", "instrumental", "karaoke", "off vocal", "offvocal",
            "piano version", "piano cover",
        ]
        let candidate = candidateTitle.lowercased()
        let target = targetTitle.lowercased()
        return markers.contains {
            candidate.contains($0) && !target.contains($0)
        }
    }

    private static func bestCandidate(for track: Track, in candidates: [Track],
                                      requireDuration: Bool) -> Track? {
        let targetTitle = normalizedTitle(track.name)
        guard !targetTitle.isEmpty else { return nil }

        return candidates.compactMap { candidate -> ScoredCandidate? in
            guard let score = score(track: track, candidate: candidate,
                                    targetTitle: targetTitle,
                                    requireDuration: requireDuration) else { return nil }
            return ScoredCandidate(candidate: candidate, score: score)
        }
        .max { lhs, rhs in lhs.score < rhs.score }
        .map(\.candidate)
    }

    private static func score(track: Track, candidate: Track,
                              targetTitle: String, requireDuration: Bool) -> Int? {
        guard normalizedTitle(candidate.name) == targetTitle else { return nil }
        guard !isInstrumentalVariant(candidate.name, target: track.name) else {
            return nil
        }

        let targetArtists = artistTokens(track.artistNames)
        let candidateArtists = artistTokens(candidate.artistNames)
        if !targetArtists.isEmpty && !candidateArtists.isEmpty,
           targetArtists.isDisjoint(with: candidateArtists) {
            return nil
        }

        var result = 100
        if !targetArtists.isEmpty && !candidateArtists.isEmpty {
            result += targetArtists.intersection(candidateArtists).count * 60
        }

        if track.duration > 0, candidate.duration > 0 {
            let difference = abs(track.duration - candidate.duration)
            if requireDuration { guard difference <= 12 else { return nil } }
            result += max(0, 30 - Int(difference.rounded()) * 3)
        }

        return result
    }

    private static func normalizedTitle(_ value: String) -> String {
        // Traditional→Simplified first (build131 review
        // P1-7): Apple Music TW titles are Traditional
        // (髮如雪) and must match Simplified targets.
        let simplified = value.applyingTransform(
            StringTransform(rawValue: "Hant-Hans"), reverse: false) ?? value
        var title = simplified.folding(
            options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive],
            locale: .current
        )
        // Featured-artist suffixes are release metadata, not a
        // different song: "Song (feat. X)" and "Song feat. X"
        // both normalize to "song" (build130).
        title = title.replacingOccurrences(
            of: #"(?i)[\(（\[][^\]）\)]*(feat\.?|ft\.?|featuring)[^\]）\)]*[\)）\]]"#,
            with: "",
            options: .regularExpression
        )
        title = title.replacingOccurrences(
            of: #"(?i)\s+(feat\.?|ft\.?|featuring)\s+.*$"#,
            with: "",
            options: .regularExpression
        )
        // Treat common release labels as version metadata, not a different
        // song.  This still requires the actual title to match exactly.
        for marker in ["(live)", "（live）", "(remix)", "（remix）",
                       "(dj)", "（dj）", "(伴奏)", "（伴奏）",
                       "伴奏", "(纯音乐)", "（纯音乐）", "纯音乐"] {
            title = title.replacingOccurrences(of: marker, with: "")
        }
        // Bare version words only as standalone tokens, so
        // titles like "Alive" are not mangled (build130).
        title = title.replacingOccurrences(
            of: #"(?i)\b(live|remix|dj)\b"#,
            with: "",
            options: .regularExpression
        )
        return title
            .lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .joined()
    }

    private static func artistTokens(_ value: String) -> Set<String> {
        let featuredSplit = value.replacingOccurrences(
            of: #"(?i)\s+(feat\.?|ft\.?|featuring|with)\s+"#,
            with: ",",
            options: .regularExpression
        )
        return Set(featuredSplit
            .components(separatedBy: CharacterSet(charactersIn: "/&、,，;；\\×"))
            .map { normalizedTitle($0) }
            .filter { !$0.isEmpty })
    }
}

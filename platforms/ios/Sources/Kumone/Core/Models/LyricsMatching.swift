// Adapted from AuqarX/Coda, AGPL-3.0-or-later.
// Source: Coda/Sources/Coda/Core/Models/LyricsMatching.swift (HEAD 6bcc56c).
// Echo keeps its sequential supply orchestration (catalogue matching via
// LXCatalogService.matchingTrack / NeteaseAPI.matchingSong), so only the
// pure scoring helpers Coda's parser and title handling need are ported:
// normalization, title/artist identity and lyric quality scoring. Coda's
// concurrent candidate selection (LyricsCandidate/LyricsSelection/best and
// its cache) belongs to AlternativeLyricsAPI's automatic mode and is not
// adopted.
import Foundation

enum LyricsMatching {
    static func normalized(_ text: String) -> String {
        let simplified = text.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) ?? text
        return simplified.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                                  locale: Locale(identifier: "en_US_POSIX"))
            .filter { $0.isLetter || $0.isNumber }
    }

    static func artists(in text: String) -> [String] {
        text.components(separatedBy: CharacterSet(charactersIn: "/、,，;&＆"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    /// Whether a catalog title names the track's song and recording: equal
    /// base titles (or one's annotation or the track's alias naming the other)
    /// and exactly the same version tags. Annotations such as translations or
    /// "电视剧《X》插曲" never decide identity; Live, 伴奏 or Remix always do.
    ///
    /// Lyric catalogs often drop "(Live)" from a live recording's title
    /// (Kugou lists "出现又离开 (Live)" as "出现又离开"). An untagged title
    /// may therefore name a Live track, but only with near-identical duration
    /// (`needsDuration`). The reverse, a Live title for a studio track, and
    /// any other missing tag (伴奏 has the original's exact length) still fail.
    static func titleMatch(_ title: String, track: Track) -> (exact: Bool, sameBase: Bool, needsDuration: Bool)? {
        let found = LyricsTitle(title), own = LyricsTitle(track.name)
        let untaggedLive = found.versions.isEmpty && own.versions == ["live"]
        guard !found.base.isEmpty, found.versions == own.versions || untaggedLive else { return nil }
        if found.base == own.base { return (normalized(title) == normalized(track.name), true, untaggedLive) }
        let ownNames = own.names(aliases: track.alias + track.transNames)
        return found.names().isDisjoint(with: ownNames) ? nil : (false, false, untaggedLive)
    }

    /// Provider artist keys, split only when the whole string is not already
    /// one of the track's artists (band names may contain '&' or '/').
    private static func artistKeys(_ artists: [String], expected: [Set<String>]) -> Set<String> {
        Set(artists.flatMap { artist -> [String] in
            let key = LyricsArtistName.key(artist)
            return expected.contains { $0.contains(key) } ? [key] : self.artists(in: artist).map(LyricsArtistName.key)
        }.filter { !$0.isEmpty })
    }

    static func artistMatches(_ artists: [String], track: Track) -> Bool {
        let expected = LyricsArtistAliases.shared.keys(for: track)
        guard let primary = expected.first else { return false }
        return !primary.isDisjoint(with: artistKeys(artists, expected: expected))
    }

    /// Identity is a gate, rather than a bonus that word timing could outweigh.
    ///
    /// The primary artist must match by name or catalog alias. One narrow
    /// exception covers instrumentals that catalogs credit under another name
    /// ("Yiruma" / "李闰珉"): the same base title and version and a duration
    /// within two seconds. Sung lyrics never take it, even on the same album:
    /// covers reuse titles, lengths and album names. `instrumental` is nil
    /// while a provider pre-filters hits whose lyrics are not yet known. The
    /// path scores well below any artist match.
    static func metadataScore(title: String, artists: [String], album: String?,
                              duration: TimeInterval?, track: Track, instrumental: Bool? = nil) -> Double? {
        guard let match = titleMatch(title, track: track) else { return nil }
        var score: Double = 40 + (match.exact ? 4 : match.sameBase ? 0 : -4)
        var delta: TimeInterval?
        if let duration, duration.isFinite, duration > 0, track.duration > 0 {
            let difference = abs(duration - track.duration)
            // Short songs need a tighter bound; twelve seconds is the ceiling.
            guard difference <= min(12, max(3, track.duration * 0.04)) else { return nil }
            delta = difference
            score += max(0, 18 - difference * 2)
        }
        if match.needsDuration {
            guard let delta, delta <= 2 else { return nil }
            score -= 6
        }
        let albumKey = album.map { LyricsTitle($0).base } ?? ""
        let expectedAlbum = LyricsTitle(track.album.name).base
        let sameAlbum = !albumKey.isEmpty && albumKey == expectedAlbum
        if !albumKey.isEmpty, !expectedAlbum.isEmpty {
            score += sameAlbum ? 12 : -6
        }
        let expected = LyricsArtistAliases.shared.keys(for: track)
        let found = artistKeys(artists, expected: expected)
        let matched = expected.map { !$0.isDisjoint(with: found) }
        if matched.first == true {
            let artistScore = 30 * Double(matched.filter { $0 }.count) / Double(expected.count)
            // Extra artists can indicate a different duet or cover recording.
            let extras = found.filter { key in !expected.contains { $0.contains(key) } }.count
            return score + artistScore - min(8, Double(extras) * 4)
        }
        guard match.sameBase, let delta, delta <= 2, instrumental != false else { return nil }
        return score - 15
    }

    /// Score real word coverage rather than trusting a provider's format label.
    static func qualityScore(_ response: LyricResponse, duration: TimeInterval, track: Track? = nil) -> Double? {
        let parsed = LyricsParser.parse(response, track: track)
        if parsed.isInstrumental { return 0 }
        // Credit lines are already removed by the parser.
        let lines = parsed.lines.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !lines.isEmpty else { return nil }
        var previous: TimeInterval = -1
        for line in lines {
            guard line.time.isFinite, line.time >= 0, line.time >= previous,
                  duration <= 0 || line.time <= duration + 10 else { return nil }
            previous = line.time
        }
        let timed = lines.filter { line in
            guard let words = line.words, words.count > 1 else { return false }
            var end = line.time
            for word in words {
                guard word.start.isFinite, word.duration.isFinite, word.duration > 0,
                      word.start >= end - 0.05, duration <= 0 || word.end <= duration + 10 else { return false }
                end = word.end
            }
            return normalized(words.map(\.text).joined()) == normalized(line.text)
        }.count
        let wordBonus = 24 * Double(timed) / Double(lines.count)
        let translated = lines.filter { $0.translation?.isEmpty == false }.count
        return wordBonus + 2 * Double(translated) / Double(lines.count)
    }

    static func isInstrumental(_ response: LyricResponse) -> Bool {
        response.pureMusic == true || LyricsParser.parse(response).isInstrumental
    }
}

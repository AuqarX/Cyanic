import Foundation

/// Metadata embedded in the AMLL TTML header, extracted
/// with regular expressions over the `<meta>` tags so the
/// loader can reject a document keyed to the wrong track
/// before it can win priority (fix175).
nonisolated struct AMLLLyricMetadata: Sendable {
    let ncmMusicID: Int?
    let qqMusicID: Int64?
    let musicName: String?
    let artists: String?
    let album: String?

    init?(ttml: String) {
        let values = Self.metaValues(in: ttml)
        guard !values.isEmpty else { return nil }
        ncmMusicID = values["ncmMusicId"].flatMap {
            Int($0.trimmingCharacters(in: .whitespaces))
        }
        qqMusicID = values["qqMusicId"].flatMap {
            Int64($0.trimmingCharacters(in: .whitespaces))
        }
        musicName = Self.nonempty(values["musicName"])
        artists = Self.nonempty(values["artists"])
        album = Self.nonempty(values["album"])
    }

    func matches(song: LyricsSongMetadata) -> Bool {
        if let ncmMusicID, ncmMusicID != song.id {
            return false
        }

        let metaTitle = Self.normalized(musicName ?? "")
        let metaArtists = Self.normalized(artists ?? "")

        // Documents without embedded names carry no
        // title/artist signal; the server-side ID lookup
        // is all there is to go on.
        guard !metaTitle.isEmpty || !metaArtists.isEmpty else {
            return true
        }

        let songTitle = Self.normalized(song.title)
        let cleanedSongTitle = Self.normalized(
            Self.removingParentheticalContent(from: song.title)
        )

        var titlesMatch = false
        if !metaTitle.isEmpty {
            // The meta title is normalized before the
            // parenthetical pass, so brackets are already
            // gone on that side and the pass is a no-op;
            // the song side strips bracketed suffixes
            // (Live, Remix, ...) before normalizing.
            titlesMatch = Self.roughlyMatches(songTitle, metaTitle)
                || (!cleanedSongTitle.isEmpty
                    && Self.roughlyMatches(cleanedSongTitle, metaTitle))
        }

        let artistsMatch = metaArtists.isEmpty
            || song.artist.isEmpty
            || Self.sharesArtist(artists ?? "", with: song.artist)

        // The embedded NetEase ID is the strongest signal.
        // When both names are available, at least one of
        // title or artist must agree so a document for a
        // different track cannot win automatic priority.
        if metaTitle.isEmpty {
            return artistsMatch
        }
        if metaArtists.isEmpty {
            return titlesMatch
        }
        return titlesMatch || artistsMatch
    }

    // MARK: - Meta extraction

    private static let metaTagExpression = try! NSRegularExpression(
        pattern: #"<meta\b[^>]*>"#
    )
    private static let keyAttributeExpression = try! NSRegularExpression(
        pattern: #"\bkey\s*=\s*(?:"([^"]*)"|'([^']*)')"#
    )
    private static let valueAttributeExpression = try! NSRegularExpression(
        pattern: #"\bvalue\s*=\s*(?:"([^"]*)"|'([^']*)')"#
    )

    private static func metaValues(
        in ttml: String
    ) -> [String: String] {
        var values: [String: String] = [:]
        let fullRange = NSRange(ttml.startIndex..., in: ttml)
        for tagMatch in metaTagExpression.matches(in: ttml, range: fullRange) {
            guard let tagRange = Range(tagMatch.range, in: ttml) else {
                continue
            }
            let tag = String(ttml[tagRange])
            guard let key = attributeValue(
                      in: tag,
                      expression: keyAttributeExpression
                  ),
                  let value = attributeValue(
                      in: tag,
                      expression: valueAttributeExpression
                  ) else {
                continue
            }
            values[unescapedXML(key)] = unescapedXML(value)
        }
        return values
    }

    private static func attributeValue(
        in tag: String,
        expression: NSRegularExpression
    ) -> String? {
        let range = NSRange(tag.startIndex..., in: tag)
        guard let match = expression.firstMatch(in: tag, range: range) else {
            return nil
        }
        for group in 1..<match.numberOfRanges {
            let groupRange = match.range(at: group)
            if groupRange.location != NSNotFound,
               let swiftRange = Range(groupRange, in: tag) {
                return String(tag[swiftRange])
            }
        }
        return nil
    }

    private static func unescapedXML(_ value: String) -> String {
        guard value.contains("&") else { return value }
        var result = ""
        var index = value.startIndex
        while index < value.endIndex {
            let character = value[index]
            guard character == "&",
                  let semicolon = value[index...].firstIndex(of: ";") else {
                result.append(character)
                index = value.index(after: index)
                continue
            }
            let entity = String(
                value[value.index(after: index)..<semicolon]
            )
            if let decoded = decodedEntity(entity) {
                result += decoded
                index = value.index(after: semicolon)
            } else {
                result.append(character)
                index = value.index(after: index)
            }
        }
        return result
    }

    private static func decodedEntity(_ entity: String) -> String? {
        switch entity {
        case "amp":
            return "&"
        case "lt":
            return "<"
        case "gt":
            return ">"
        case "quot":
            return "\""
        case "apos":
            return "'"
        default:
            if entity.hasPrefix("#x") || entity.hasPrefix("#X") {
                guard let code = UInt32(entity.dropFirst(2), radix: 16),
                      let scalar = UnicodeScalar(code) else {
                    return nil
                }
                return String(scalar)
            }
            if entity.hasPrefix("#") {
                guard let code = UInt32(entity.dropFirst()),
                      let scalar = UnicodeScalar(code) else {
                    return nil
                }
                return String(scalar)
            }
            return nil
        }
    }

    // MARK: - Matching helpers

    private static func sharesArtist(
        _ candidate: String,
        with reference: String
    ) -> Bool {
        let candidateNames = artistNames(from: candidate)
        let referenceNames = artistNames(from: reference)
        guard !candidateNames.isEmpty, !referenceNames.isEmpty else {
            return false
        }
        return referenceNames.contains { referenceName in
            candidateNames.contains { candidateName in
                roughlyMatches(candidateName, referenceName)
            }
        }
    }

    private static func roughlyMatches(
        _ lhs: String,
        _ rhs: String
    ) -> Bool {
        guard !lhs.isEmpty, !rhs.isEmpty else { return false }
        return lhs == rhs || lhs.contains(rhs) || rhs.contains(lhs)
    }

    private static func artistNames(from source: String) -> [String] {
        source
            .components(
                separatedBy: CharacterSet(charactersIn: ",，、/&")
            )
            .map { normalized($0) }
            .filter { !$0.isEmpty }
    }

    /// Removes bracketed segments such as `(Live)`,
    /// `（伴奏）` or `【Remix】`, stopping at the first
    /// closing bracket of any kind.
    private static func removingParentheticalContent(
        from source: String
    ) -> String {
        let openers: Set<Character> = ["(", "（", "[", "【"]
        let closers: Set<Character> = [")", "）", "]", "】"]
        let chars = Array(source)
        var result: [Character] = []
        var index = 0
        while index < chars.count {
            if openers.contains(chars[index]) {
                var close = index + 1
                while close < chars.count, !closers.contains(chars[close]) {
                    close += 1
                }
                if close < chars.count {
                    index = close + 1
                    continue
                }
            }
            result.append(chars[index])
            index += 1
        }
        return String(result)
    }

    private static func normalized(_ source: String) -> String {
        let folded = source.folding(
            options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
            locale: nil
        )
        var result = ""
        result.reserveCapacity(folded.count)
        for scalar in folded.unicodeScalars
        where CharacterSet.alphanumerics.contains(scalar) {
            result.unicodeScalars.append(scalar)
        }
        return result
    }

    private static func nonempty(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

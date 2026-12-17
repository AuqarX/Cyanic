import Foundation

/// AMLL TTML database client (build131: NetEase ID and QQ
/// songmid indexes, mirror first with a GitHub-raw LYS
/// fallback converted to YRC).
///
/// The mirror (amlldb.bikonoo.com) serves generated TTML for
/// both indexes. The upstream repository stores `.lys`
/// word-timed lines instead of TTML, so the raw fallback
/// fetches `.lys` and converts it to the YRC shape the
/// lyric parser already understands.
nonisolated struct AMLLLyricsClient: Sendable {
    private let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    /// TTML by NetEase song ID (original MeloX route).
    func lyrics(songID: Int) async throws -> String {
        try await ttml(index: "ncm-lyrics", key: String(songID))
    }

    /// TTML by QQ songmid (build131).
    func lyrics(qqSongMid: String) async throws -> String {
        try await ttml(index: "qq-lyrics", key: qqSongMid)
    }

    /// Raw-fallback word-timed lyrics as YRC text, converted
    /// from the repository's `.lys` file. Throws
    /// `LyricSourceError.noLyrics` when the repository has
    /// no entry for the key.
    func lyricsYRC(index: String, key: String) async throws -> String {
        guard let url = URL(
            string: "https://raw.githubusercontent.com/amll-dev/amll-ttml-db/main/\(index)/\(key).lys"
        ) else {
            throw LyricSourceError.invalidResponse
        }
        var request = URLRequest(
            url: url,
            cachePolicy: .returnCacheDataElseLoad,
            timeoutInterval: 15
        )
        request.setValue("text/plain", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        try Task.checkCancellation()
        guard let httpResponse = response as? HTTPURLResponse,
              (200..<300).contains(httpResponse.statusCode),
              let lys = String(data: data, encoding: .utf8),
              let yrc = Self.convertLYStoYRC(lys) else {
            throw LyricSourceError.noLyrics
        }
        return yrc
    }

    private func ttml(index: String, key: String) async throws -> String {
        guard let url = URL(
            string: "https://amlldb.bikonoo.com/\(index)/\(key).ttml"
        ) else {
            throw LyricSourceError.invalidResponse
        }
        var request = URLRequest(
            url: url,
            cachePolicy: .returnCacheDataElseLoad,
            timeoutInterval: 15
        )
        request.setValue("application/ttml+xml, application/xml;q=0.9, text/xml;q=0.8", forHTTPHeaderField: "Accept")

        let (data, response) = try await session.data(for: request)
        try Task.checkCancellation()
        guard let httpResponse = response as? HTTPURLResponse,
              (200..<300).contains(httpResponse.statusCode),
              let source = String(data: data, encoding: .utf8),
              source.contains("<tt"),
              source != "歌词不存在" else {
            throw LyricSourceError.noLyrics
        }
        return source
    }

    /// Converts AMLL `.lys` lines to YRC. A lys line is
    /// `[voice]word(startMS,durationMS)...`; a YRC line is
    /// `[lineStart,lineDuration](start,duration,0)word...`.
    /// Zero-timed segments (spaces) fold into the previous
    /// segment's text so no `(0,0)` timing reaches the
    /// parser. Returns nil when no timed segment survives.
    static func convertLYStoYRC(_ lys: String) -> String? {
        var outputLines: [String] = []
        for rawLine in lys.split(separator: "\n", omittingEmptySubsequences: true) {
            var line = String(rawLine)
            // Strip the leading voice tag "[0]" / "[2]" etc.
            if line.hasPrefix("["), let close = line.firstIndex(of: "]") {
                line = String(line[line.index(after: close)...])
            }
            var segments: [(start: Int, duration: Int, text: String)] = []
            var cursor = line.startIndex
            while cursor < line.endIndex {
                guard let open = line[cursor...].firstIndex(of: "(") else { break }
                let text = String(line[cursor..<open])
                guard let close = line[open...].firstIndex(of: ")") else { break }
                let timing = line[line.index(after: open)..<close]
                let parts = timing.split(separator: ",")
                if parts.count == 2,
                   let start = Int(parts[0].trimmingCharacters(in: .whitespaces)),
                   let duration = Int(parts[1].trimmingCharacters(in: .whitespaces)) {
                    if start == 0, duration == 0 {
                        // Space segment: fold into previous text.
                        if !segments.isEmpty {
                            segments[segments.count - 1].text += text
                        }
                    } else {
                        segments.append((start, duration, text))
                    }
                }
                cursor = line.index(after: close)
            }
            guard let first = segments.first, let last = segments.last else { continue }
            let lineStart = first.start
            let lineDuration = max(last.start + last.duration - lineStart, 0)
            var yrc = "[\(lineStart),\(lineDuration)]"
            for segment in segments {
                yrc += "(\(segment.start),\(segment.duration),0)\(segment.text)"
            }
            outputLines.append(yrc)
        }
        return outputLines.isEmpty ? nil : outputLines.joined(separator: "\n")
    }
}

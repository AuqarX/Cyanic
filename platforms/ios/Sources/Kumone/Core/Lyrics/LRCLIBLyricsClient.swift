import Foundation

/// LRCLIB line-synced lyric source (build131 aggregate
/// fallback). `/api/get` matches by title + artist +
/// duration; a 404 falls back to `/api/search` with the
/// same duration tolerance (±2s) and normalized
/// title/artist agreement, so a same-titled different
/// recording never supplies the lyrics. Only synced
/// lyrics are returned — plain text without timestamps is
/// not presented as synchronized.
nonisolated struct LRCLIBLyricsClient: Sendable {
    private let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    func syncedLyrics(for song: LyricsSongMetadata) async throws -> String {
        if let synced = try await getLyrics(for: song) {
            return synced
        }
        guard let synced = try await searchLyrics(for: song) else {
            throw LyricSourceError.noLyrics
        }
        return synced
    }

    private func getLyrics(for song: LyricsSongMetadata) async throws -> String? {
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
        let payload = try await fetchPayload(url)
        return payload.flatMap { Self.syncedText(from: $0) }
    }

    private func searchLyrics(for song: LyricsSongMetadata) async throws -> String? {
        var components = URLComponents(string: "https://lrclib.net/api/search")!
        components.queryItems = [
            URLQueryItem(name: "track_name", value: song.title),
            URLQueryItem(name: "artist_name", value: song.artist),
        ]
        guard let url = components.url else { throw LyricSourceError.invalidResponse }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("Cyanic (iOS music player)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        try Task.checkCancellation()
        // Non-200 (429/5xx) is a hard failure, not "no
        // lyrics": misclassifying it as empty would let
        // the pure-music gate judge on a failed source.
        guard let http = response as? HTTPURLResponse else {
            throw LyricSourceError.invalidResponse
        }
        if http.statusCode == 404 { return nil }
        guard (200..<300).contains(http.statusCode) else {
            throw LyricSourceError.invalidResponse
        }
        guard let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw LyricSourceError.invalidResponse
        }
        let titleKey = AggregateSearchService.normalized(song.title)
        let artistKey = AggregateSearchService.normalized(song.artist)
        for row in rows {
            guard let synced = Self.syncedText(from: row) else { continue }
            let rowTitle = AggregateSearchService.normalized(row["trackName"] as? String ?? "")
            let rowArtist = AggregateSearchService.normalized(row["artistName"] as? String ?? "")
            guard rowTitle == titleKey, rowArtist == artistKey else { continue }
            if song.durationSeconds > 0,
               let duration = (row["duration"] as? NSNumber)?.doubleValue,
               abs(duration - Double(song.durationSeconds)) > 2 {
                continue
            }
            return synced
        }
        return nil
    }

    private func fetchPayload(_ url: URL) async throws -> [String: Any]? {
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("Cyanic (iOS music player)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else {
            throw LyricSourceError.invalidResponse
        }
        if http.statusCode == 404 { return nil }
        guard (200..<300).contains(http.statusCode) else {
            throw LyricSourceError.invalidResponse
        }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private static func syncedText(from payload: [String: Any]) -> String? {
        guard (payload["instrumental"] as? Bool) != true,
              let synced = payload["syncedLyrics"] as? String else { return nil }
        let trimmed = synced.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : synced
    }
}

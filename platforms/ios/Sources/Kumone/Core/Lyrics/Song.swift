// Echo integration glue: MeloX's Song/Artist/Album value types, reduced to
// the fields the MeloX lyrics sources use, plus a mapping from Echo's
// Track. Echo's own ArtistRef/AlbumRef keep their names; Artist/Album here
// are the MeloX-facing shapes.
import Foundation

nonisolated struct Artist: Codable, Hashable, Identifiable, Sendable {
    let id: Int
    let name: String
    let picUrl: String?

    init(id: Int, name: String, picUrl: String? = nil) {
        self.id = id
        self.name = name
        self.picUrl = picUrl
    }

    /// MeloX spelling of the artwork field.
    var picURL: String? { picUrl }

    var artworkURL: URL? {
        makeLyricsArtworkURL(from: picUrl)
    }
}

nonisolated struct Album: Codable, Hashable, Identifiable, Sendable {
    let id: Int
    let name: String
    let picUrl: String?

    init(id: Int, name: String, picUrl: String? = nil) {
        self.id = id
        self.name = name
        self.picUrl = picUrl
    }

    /// MeloX spelling of the artwork field.
    var picURL: String? { picUrl }

    var artworkURL: URL? {
        artworkURL(dimension: 1_024)
    }

    func artworkURL(dimension: Int) -> URL? {
        makeLyricsArtworkURL(from: picUrl, dimension: dimension)
    }
}

nonisolated struct Song: Codable, Hashable, Identifiable, Sendable {
    let id: Int
    let name: String
    let artists: [Artist]
    let album: Album?
    let durationMS: Int
    /// Exact QQ numeric song ID for QQ-origin tracks, carried so
    /// the QQ lyric source can fetch by ID (build130). Not part
    /// of MeloX's original Song shape.
    var qqSongID: Int64? = nil
    /// Platform lyric identifiers for the built-in aggregate
    /// lyric sources (build131): QQ songmid (AMLL qq-lyrics
    /// index), Kugou file hash (KRC), Kuwo rid (line lyrics).
    var qqSongMid: String? = nil
    var kugouHash: String? = nil
    var kuwoRID: String? = nil
    /// YouTube Music video ID for YTM-origin tracks, so
    /// the YTM plain-text lyric source can fetch directly
    /// (build131).
    var ytmVideoID: String? = nil

    var artistText: String {
        L10n.joined(
            artists.map(\.name),
            separatorKey: "ui.common.artist_separator"
        )
    }

    var durationText: String {
        let totalSeconds = durationMS / 1_000
        return String(format: "%d:%02d", totalSeconds / 60, totalSeconds % 60)
    }

    var durationSeconds: Int {
        max(durationMS / 1_000, 0)
    }

    /// Echo tracks are never podcast programs.
    var isPodcastProgram: Bool { false }

    init(
        id: Int,
        name: String,
        artists: [Artist],
        album: Album? = nil,
        durationMS: Int = 0
    ) {
        self.id = id
        self.name = name
        self.artists = artists
        self.album = album
        self.durationMS = durationMS
    }

    /// Maps an Echo track to the MeloX song shape. `neteaseID` is the
    /// resolved NetEase catalogue ID for non-NetEase tracks (supplied by
    /// the integration layer); without it, only NetEase-sourced tracks
    /// (source "wy" or unset) keep their numeric ID, since other
    /// catalogues reuse the same ID space.
    init(track: Track, neteaseID: Int? = nil) {
        let source = track.source?.lowercased()
        id = neteaseID ?? ((source == nil || source == "wy") ? track.id : 0)
        name = track.name
        artists = track.artists.map {
            Artist(id: $0.id, name: $0.name, picUrl: $0.picUrl)
        }
        album = (track.album.id == 0 && track.album.name.isEmpty)
            ? nil
            : Album(
                id: track.album.id,
                name: track.album.name,
                picUrl: track.album.picUrl
            )
        durationMS = track.durationMS
        qqSongID = (source == "tx" && track.id > 0) ? Int64(track.id) : nil
        qqSongMid = source == "tx" ? track.sourceMetadata["songmid"] : nil
        kugouHash = source == "kg" ? track.sourceMetadata["hash"] : nil
        kuwoRID = source == "kw"
            ? (track.sourceMetadata["copyrightId"] ?? track.sourceMetadata["songmid"])
            : nil
        ytmVideoID = source == "ytm" ? track.sourceMetadata["ytmVideoId"] : nil
    }
}

/// Trimmed copy of MeloX's makeArtworkURL(from:dimension:) (the picID
/// variant is unnecessary here: Echo's AlbumRef.picUrl is already a URL).
nonisolated func makeLyricsArtworkURL(
    from source: String?,
    dimension: Int = 1_024
) -> URL? {
    guard var source = source?.trimmingCharacters(in: .whitespacesAndNewlines),
          !source.isEmpty else { return nil }

    if source.hasPrefix("//") {
        source = "https:\(source)"
    } else if !source.contains("://") {
        source = "https://\(source)"
    }
    guard var components = URLComponents(string: source) else { return nil }
    if components.scheme?.lowercased() == "http" {
        components.scheme = "https"
    }
    components.query = nil
    components.queryItems = [
        URLQueryItem(name: "param", value: "\(dimension)y\(dimension)")
    ]
    return components.url
}

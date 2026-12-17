import Foundation

nonisolated enum LyricSource: String, Hashable, Sendable {
    case amll
    case netease
    case qqMusic
    case custom
    case local
    /// Echo seam: lyrics supplied by Echo's platform layer (LX
    /// scripts/catalogues) when MeloX's own sources
    /// find nothing. Not a MeloX case.
    case echoPlatform
    /// Built-in aggregate sources (build131).
    case kugou
    case kuwo
    case lrclib
    case ytm

    var title: String {
        switch self {
        case .amll: L10n.string("ui.lyrics.source.amll")
        case .netease: L10n.string("ui.lyrics.source.netease")
        case .qqMusic: L10n.string("ui.lyrics.source.qq_music")
        case .local: L10n.string("ui.lyrics.source.local")
        case .custom: L10n.string("ui.lyrics.source.custom")
        case .echoPlatform: "平台歌词"
        case .kugou: "酷狗音乐"
        case .kuwo: "酷我音乐"
        case .lrclib: "LRCLIB"
        case .ytm: "YouTube Music"
        }
    }
}

nonisolated enum LyricSourcePreference: String, CaseIterable, Identifiable, Hashable, Sendable {
    case automatic
    case amll
    case netease
    case qqMusic
    case custom

    var id: String { rawValue }

    var title: String {
        switch self {
        case .automatic: L10n.string("ui.lyrics.source.automatic")
        case .amll: L10n.string("ui.lyrics.source.amll_ttml")
        case .netease: L10n.string("ui.lyrics.source.netease")
        case .qqMusic: L10n.string("ui.lyrics.source.qq_music")
        case .custom: L10n.string("ui.lyrics.source.custom")
        }
    }

    var source: LyricSource? {
        switch self {
        case .automatic: nil
        case .amll: .amll
        case .netease: .netease
        case .qqMusic: .qqMusic
        case .custom: .custom
        }
    }
}

nonisolated struct ResolvedLyrics: Hashable, Sendable {
    let source: LyricSource
    let quality: LyricQuality
    let lines: [LyricLine]
    let isPureMusic: Bool
    var plainText: String? = nil
}

nonisolated enum LyricQuality: Int, Hashable, Sendable {
    case fallback = 0
    case lrclibLineSynchronized = 1
    case kuwoLineSynchronized = 2
    case qqMusicLineSynchronized = 3
    case neteaseLineSynchronized = 4
    case kugouVerbatim = 5
    case qqMusicVerbatim = 6
    case neteaseVerbatim = 7
    case amllTTML = 8
    case localSynchronized = 9
    case customSynchronized = 10
}

nonisolated struct LyricsSongMetadata: Hashable, Sendable {
    let id: Int
    let title: String
    let album: String
    let artist: String
    let durationSeconds: Int
    /// QQ-origin tracks carry their exact QQ numeric song ID so
    /// the QQ lyric source can fetch by ID instead of re-searching
    /// by metadata (build130: search misses were a false
    /// pure-music path for QQ songs NetEase does not carry).
    let qqSongID: Int64?
    /// Build131 aggregate lyric identifiers (see Song).
    let qqSongMid: String?
    let kugouHash: String?
    let kuwoRID: String?
    let ytmVideoID: String?

    init(song: Song) {
        id = song.id
        title = song.name
        album = song.album?.name ?? ""
        artist = song.artists.map(\.name).joined(separator: ",")
        durationSeconds = max(song.durationMS / 1_000, 0)
        qqSongID = song.qqSongID
        qqSongMid = song.qqSongMid
        kugouHash = song.kugouHash
        kuwoRID = song.kuwoRID
        ytmVideoID = song.ytmVideoID
    }
}

nonisolated struct NeteaseLyricPayload: Sendable {
    let yrc: String?
    let lrc: String?
    let translatedYRC: String?
    let translatedLRC: String?
    let romanizedYRC: String?
    let romanizedLRC: String?
    /// Official instrumental flag (`pureMusic`) only. The
    /// `nolyric` / `uncollected` flags mean NetEase has no lyric
    /// collected for the song, which is NOT an instrumental
    /// confirmation (build130: conflating them misjudged songs
    /// whose lyrics exist on other sources).
    let isPureMusic: Bool
    /// NetEase explicitly reports no collected lyric
    /// (`nolyric` or `uncollected`).
    let neteaseNoLyrics: Bool
}

nonisolated struct QQLyricPayload: Sendable {
    let verbatim: String?
    let lineSynchronized: String?
    let translation: String?
    let romanization: String?
    /// QQ numeric song ID the payload was fetched for
    /// (diagnostics only).
    let matchedSongID: Int64?
}

enum LyricSourceError: LocalizedError {
    case invalidResponse
    case noLyrics

    var errorDescription: String? {
        switch self {
        case .invalidResponse:
            L10n.string("ui.error.lyrics.invalid_response")
        case .noLyrics:
            L10n.string("ui.error.lyrics.unavailable")
        }
    }
}

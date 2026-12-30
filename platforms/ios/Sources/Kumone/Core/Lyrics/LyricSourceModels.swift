import Foundation

nonisolated enum LyricSource: String, Hashable, Sendable {
    case amll
    case netease
    case qqMusic
    case local
    /// Echo seam: lyrics supplied by Echo's platform layer (LX
    /// scripts/catalogues) when the Cyanic pipeline's own
    /// sources find nothing.
    case echoPlatform
    /// Cyanic pipeline aggregate sources (fix175).
    case kugou
    case lrclib

    var title: String {
        switch self {
        case .amll: L10n.string("ui.lyrics.source.amll")
        case .netease: L10n.string("ui.lyrics.source.netease")
        case .qqMusic: L10n.string("ui.lyrics.source.qq_music")
        case .local: L10n.string("ui.lyrics.source.local")
        case .echoPlatform: "平台歌词"
        case .kugou: "酷狗音乐"
        case .lrclib: "LRCLIB"
        }
    }
}

/// Lyric source preference (fix178): automatic ranking
/// over the five Cyanic pipeline sources, or one manual
/// source that is tried first and falls back to the
/// automatic race when it yields nothing. The former
/// custom-template preference is gone; a stored
/// `"custom"` raw value no longer decodes and loads as
/// `.automatic`.
nonisolated enum LyricSourcePreference: String, CaseIterable, Identifiable, Hashable, Sendable {
    case automatic
    case netease
    case qqMusic
    case kugou
    case amll
    case lrclib

    var id: String { rawValue }

    var title: String {
        switch self {
        case .automatic: L10n.string("ui.lyrics.source.automatic")
        case .netease: L10n.string("ui.lyrics.source.netease")
        case .qqMusic: L10n.string("ui.lyrics.source.qq_music")
        case .kugou: "酷狗音乐"
        case .amll: L10n.string("ui.lyrics.source.amll")
        case .lrclib: "LRCLIB"
        }
    }

    /// The manually pinned pipeline source, nil for the
    /// automatic race.
    var source: LyricSource? {
        switch self {
        case .automatic: nil
        case .netease: .netease
        case .qqMusic: .qqMusic
        case .kugou: .kugou
        case .amll: .amll
        case .lrclib: .lrclib
        }
    }
}

nonisolated struct ResolvedLyrics: Hashable, Sendable {
    let source: LyricSource
    let quality: LyricQuality
    let lines: [LyricLine]
    let isPureMusic: Bool
    var plainText: String? = nil
    /// Set when a manually pinned source yielded nothing
    /// and the automatic race supplied these lyrics
    /// (fix178); the source menu names the fallback
    /// instead of silently presenting another source's
    /// lyrics under the pinned choice.
    var manualFallbackFrom: LyricSource? = nil
}

nonisolated enum LyricQuality: Int, Hashable, Sendable {
    case fallback = 0
    case lrclibLineSynchronized = 1
    case kugouLineSynchronized = 2
    case qqMusicLineSynchronized = 3
    case neteaseLineSynchronized = 4
    case kugouVerbatim = 5
    case qqMusicVerbatim = 6
    case neteaseVerbatim = 7
    case amllTTML = 8
    case localSynchronized = 9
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
    /// Cyanic pipeline lyric identifiers (see Song).
    let qqSongMid: String?
    let kugouHash: String?

    init(song: Song) {
        id = song.id
        title = song.name
        album = song.album?.name ?? ""
        artist = song.artists.map(\.name).joined(separator: ",")
        durationSeconds = max(song.durationMS / 1_000, 0)
        qqSongID = song.qqSongID
        qqSongMid = song.qqSongMid
        kugouHash = song.kugouHash
    }

    private init(
        id: Int,
        title: String,
        album: String,
        artist: String,
        durationSeconds: Int,
        qqSongID: Int64?,
        qqSongMid: String?,
        kugouHash: String?
    ) {
        self.id = id
        self.title = title
        self.album = album
        self.artist = artist
        self.durationSeconds = durationSeconds
        self.qqSongID = qqSongID
        self.qqSongMid = qqSongMid
        self.kugouHash = kugouHash
    }

    func withResolvedIDs(
        neteaseID: Int?,
        qqMid: String?,
        kugouHash resolvedKugouHash: String? = nil
    ) -> LyricsSongMetadata {
        LyricsSongMetadata(
            id: id > 0 ? id : (neteaseID ?? id),
            title: title,
            album: album,
            artist: artist,
            durationSeconds: durationSeconds,
            qqSongID: qqSongID,
            qqSongMid: CyanicLyricsFetchers.normalizedText(qqSongMid)
                ?? CyanicLyricsFetchers.normalizedText(qqMid),
            kugouHash: CyanicLyricsFetchers.normalizedText(kugouHash)
                ?? CyanicLyricsFetchers.normalizedText(resolvedKugouHash)
        )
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

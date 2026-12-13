// SPDX-License-Identifier: GPL-3.0-only
// Adapted from youshen2/MeloX, commit a41ea0e1e1fa69fb543d827b853fe3aff5420951.
// Source: MeloX/Core/Notifications/LyricsNotificationPublication.swift
// Adapted for Echo Music system lyrics. See ThirdPartyNotices/MeloX.md.
#if os(iOS)
import Foundation

struct LyricsNotificationPublicationKey: Equatable {
    let songID: Int
    let lyricID: LyricLine.ID?
    let usesTrackFallback: Bool
}

struct LyricsNotificationPublication {
    let key: LyricsNotificationPublicationKey
    let text: LyricsNotificationText
    let artworkURL: URL?
    let isPreview: Bool
}

@MainActor
enum LyricsNotificationPublicationFactory {
    // Echo seam: MeloX resolves the current/next lyric from a playback
    // time through LyricPlaybackTimeline. The Echo entry point receives
    // the already-resolved highlightedID, so the context is derived from
    // it directly with the same next-line semantics.
    static func current(
        song: Song,
        lyrics: [LyricLine],
        highlightedID: LyricLine.ID?,
        preferences: LyricsNotificationPreferences
    ) -> LyricsNotificationPublication? {
        let context = lyricContext(
            lyrics: lyrics,
            highlightedID: highlightedID
        )
        guard context.current != nil
                || preferences
                    .showsTrackInfoWhenLyricsUnavailable else {
            return nil
        }
        return publication(
            songID: song.id,
            songTitle: song.name,
            songArtist: song.artistText,
            artworkURL: preferences.showsArtwork
                ? systemLyricsArtworkURL(from: song)
                : nil,
            currentLyric: context.current,
            nextLyric: context.next,
            preferences: preferences,
            isPreview: false
        )
    }

    static func preview(
        song: Song?,
        lyrics: [LyricLine],
        highlightedID: LyricLine.ID?,
        preferences: LyricsNotificationPreferences
    ) -> LyricsNotificationPublication {
        // Echo seam: MeloX builds a placeholder Song/Artist for the
        // preview. The Echo Song contract does not guarantee that
        // initializer, so the publication is assembled from plain
        // metadata strings instead.
        let context = lyricContext(
            lyrics: lyrics,
            highlightedID: highlightedID
        )
        let currentLyric = context.current ?? LyricLine(
            time: 0,
            text: localized(
                "ui.lyrics.notification.preview.current",
                fallback: "这是一条通知歌词预览"
            ),
            translation: localized(
                "ui.lyrics.notification.preview.translation",
                fallback: "This is a lyrics notification preview"
            )
        )
        let nextLyric = context.next ?? LyricLine(
            time: 4,
            text: localized(
                "ui.lyrics.notification.preview.next",
                fallback: "下一句歌词会显示在这里"
            )
        )
        return publication(
            songID: song?.id ?? -1,
            songTitle: song?.name ?? localized(
                "ui.lyrics.notification.preview.song",
                fallback: "示例歌曲"
            ),
            songArtist: song?.artistText ?? localized(
                "ui.lyrics.notification.preview.artist",
                fallback: "示例歌手"
            ),
            artworkURL: song.flatMap { previewSong in
                preferences.showsArtwork
                    ? systemLyricsArtworkURL(from: previewSong)
                    : nil
            },
            currentLyric: currentLyric,
            nextLyric: nextLyric,
            preferences: preferences,
            isPreview: true
        )
    }

    private static func publication(
        songID: Int,
        songTitle: String,
        songArtist: String,
        artworkURL: URL?,
        currentLyric: LyricLine?,
        nextLyric: LyricLine?,
        preferences: LyricsNotificationPreferences,
        isPreview: Bool
    ) -> LyricsNotificationPublication {
        let displaySettings =
            LyricsNotificationDisplaySettings(
                titleFormat: preferences.titleFormat,
                showsSubtitle:
                    preferences.showsSubtitle,
                subtitleFormat:
                    preferences.subtitleFormat,
                supplementaryContent:
                    preferences.supplementaryContent
            )
        let text = LyricsNotificationFormatter.text(
            songTitle: songTitle,
            songArtist: songArtist,
            currentLyric: currentLyric?.text,
            translation: currentLyric?.translation,
            nextLyric: nextLyric?.text,
            settings: displaySettings
        )
        return LyricsNotificationPublication(
            key: LyricsNotificationPublicationKey(
                songID: songID,
                lyricID: currentLyric?.id,
                usesTrackFallback: currentLyric == nil
            ),
            text: text,
            artworkURL: artworkURL,
            isPreview: isPreview
        )
    }

    private static func lyricContext(
        lyrics: [LyricLine],
        highlightedID: LyricLine.ID?
    ) -> (current: LyricLine?, next: LyricLine?) {
        let currentIndex = highlightedID.flatMap { lyricID in
            lyrics.firstIndex(where: { $0.id == lyricID })
        }
        let current = currentIndex.map { lyrics[$0] }
        let next: LyricLine? = if let currentIndex {
            lyrics.indices.contains(currentIndex + 1)
                ? lyrics[currentIndex + 1]
                : nil
        } else {
            lyrics.first
        }
        return (current, next)
    }

    private static func localized(
        _ key: String,
        fallback: String
    ) -> String {
        let value = L10n.string(key)
        return value == key ? fallback : value
    }
}
#endif

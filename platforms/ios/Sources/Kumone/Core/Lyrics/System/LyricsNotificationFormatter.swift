// SPDX-License-Identifier: GPL-3.0-only
// Adapted from youshen2/MeloX, commit a41ea0e1e1fa69fb543d827b853fe3aff5420951.
// Source: MeloX/Core/Notifications/LyricsNotificationFormatter.swift
// Adapted for Echo Music system lyrics. See ThirdPartyNotices/MeloX.md.
#if os(iOS)
import Foundation

struct LyricsNotificationText: Equatable, Sendable {
    let title: String
    let subtitle: String
    let body: String
}

struct LyricsNotificationDisplaySettings:
    Equatable,
    Sendable
{
    let titleFormat: String
    let showsSubtitle: Bool
    let subtitleFormat: String
    let supplementaryContent:
        LyricsNotificationSupplementaryContent
}

enum LyricsNotificationFormatter {
    static func text(
        songTitle: String,
        songArtist: String,
        currentLyric: String?,
        translation: String?,
        nextLyric: String?,
        settings: LyricsNotificationDisplaySettings
    ) -> LyricsNotificationText {
        let lyric = nonempty(currentLyric) ?? songTitle
        let replacements = lyricFormatReplacements(
            lyric: lyric,
            title: songTitle,
            artist: songArtist
        )

        var bodyLines = [lyric]
        if settings.supplementaryContent.includesTranslation,
           let translation = nonempty(translation),
           translation != lyric {
            bodyLines.append(translation)
        }
        if settings.supplementaryContent.includesNextLyric,
           let nextLyric = nonempty(nextLyric),
           nextLyric != lyric {
            bodyLines.append(nextLyricText(nextLyric))
        }

        return LyricsNotificationText(
            title: render(
                settings.titleFormat,
                replacements: replacements,
                fallback: songTitle
            ),
            subtitle: settings.showsSubtitle
                ? render(
                    settings.subtitleFormat,
                    replacements: replacements,
                    fallback: songArtist
                )
                : "",
            body: bodyLines.joined(separator: "\n")
        )
    }

    private static func render(
        _ format: String,
        replacements: [String: String],
        fallback: String
    ) -> String {
        let rendered = replacements.reduce(format) {
            result,
            replacement in
            result.replacingOccurrences(
                of: replacement.key,
                with: replacement.value
            )
        }
        return nonempty(rendered) ?? fallback
    }

    private static func nonempty(_ value: String?) -> String? {
        let value = value?.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        return value.flatMap { $0.isEmpty ? nil : $0 }
    }

    // Echo seam: MeloX resolves format tokens through
    // L10n.lyricFormatReplacements (localized token values). Echo only
    // guarantees L10n.string, so the zh-Hans/en token spellings from MeloX
    // are inlined here and any localized token L10n does provide is honored
    // as well.
    private static func lyricFormatReplacements(
        lyric: String,
        title: String,
        artist: String
    ) -> [String: String] {
        var replacements: [String: String] = [:]
        for token in ["{歌词}", "{Lyrics}"] {
            replacements[token] = lyric
        }
        for token in ["{歌名}", "{Title}"] {
            replacements[token] = title
        }
        for token in ["{作者}", "{Artist}"] {
            replacements[token] = artist
        }
        let lyricToken = L10n.string("ui.lyrics.format.token.lyrics")
        if lyricToken != "ui.lyrics.format.token.lyrics" {
            replacements[lyricToken] = lyric
        }
        let titleToken = L10n.string("ui.lyrics.format.token.title")
        if titleToken != "ui.lyrics.format.token.title" {
            replacements[titleToken] = title
        }
        let artistToken = L10n.string("ui.lyrics.format.token.artist")
        if artistToken != "ui.lyrics.format.token.artist" {
            replacements[artistToken] = artist
        }
        return replacements
    }

    // Echo seam: replaces MeloX L10n.format with L10n.string + String(format:).
    private static func nextLyricText(_ nextLyric: String) -> String {
        let format = L10n.string("ui.lyrics.notification.next")
        guard format != "ui.lyrics.notification.next",
              format.contains("%@") else {
            return "下一句：\(nextLyric)"
        }
        return String(format: format, nextLyric)
    }
}
#endif

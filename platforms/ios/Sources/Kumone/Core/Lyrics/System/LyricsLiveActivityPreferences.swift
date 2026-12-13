// SPDX-License-Identifier: GPL-3.0-only
// Adapted from youshen2/MeloX, commit a41ea0e1e1fa69fb543d827b853fe3aff5420951.
// Source: MeloX/Core/LiveActivity/LyricsLiveActivityPreferences.swift
// Adapted for Echo Music system lyrics. See ThirdPartyNotices/MeloX.md.
#if os(iOS)
import Foundation

// Forwarding snapshot only: every field is read from AppSettings'
// lyricsLiveActivity* preferences, which remain the source of truth.
struct LyricsLiveActivityPreferences: Equatable {
    let titleFormat: String
    let subtitleFormat: String
    let compactFormat: String
    let showsArtwork: Bool
    let showsNextLyric: Bool
    let showsProgress: Bool
    let scrollsCompactText: Bool
    let compactTextSize: LyricsLiveActivityCompactTextSize
    let scrollSpeed: Double
    let scrollPause: TimeInterval

    // AppSettings is @MainActor-isolated; every caller (the Live
    // Activity controller, the settings view) already runs on the main
    // actor, so the snapshot init is main-actor isolated too.
    @MainActor
    init(settings: AppSettings) {
        titleFormat = settings.lyricsLiveActivityTitleFormat
        subtitleFormat = settings.lyricsLiveActivitySubtitleFormat
        compactFormat = settings.lyricsLiveActivityCompactFormat
        showsArtwork = settings.lyricsLiveActivityShowsArtwork
        showsNextLyric = settings.lyricsLiveActivityShowsNextLyric
        showsProgress = settings.lyricsLiveActivityShowsProgress
        scrollsCompactText =
            settings.lyricsLiveActivityScrollsCompactText
        compactTextSize =
            settings.lyricsLiveActivityCompactTextSize
        scrollSpeed = settings.lyricsLiveActivityScrollSpeed
        scrollPause = settings.lyricsLiveActivityScrollPause
    }

    var presentation: LyricsLiveActivityPresentation {
        LyricsLiveActivityPresentation(
            showsArtwork: showsArtwork,
            showsNextLyric: showsNextLyric,
            showsProgress: showsProgress,
            scrollsCompactText: scrollsCompactText,
            compactTextSize: compactTextSize,
            scrollSpeed: scrollSpeed,
            scrollPause: scrollPause
        )
    }
}
#endif

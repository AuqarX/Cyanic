// SPDX-License-Identifier: GPL-3.0-only
// Adapted from AuqarX/Coda NowPlayingView.swift (LyricMainText /
// ActiveKaraokeLyricText), itself adapted from youshen2/MeloX. See
// ThirdPartyNotices/MeloX.md.
import SwiftUI

/// The main lyric line. Renders karaoke-style per-character highlighting from
/// verbatim (`yrc`) timings, driven live by the player, when the line is active
/// and verbatim data exists; otherwise a plain line.
///
/// Whether the line carries furigana is `LyricText`'s decision; the wipe is
/// handed down as per-character opacity so it reads the same either way.
struct LyricMainText: View {
    let line: LyricLine
    let isActive: Bool
    let size: CGFloat
    let weight: Font.Weight
    let verbatim: Bool
    var inactiveOpacity: Double = 0.45
    /// Base ink color. Coda hardcodes white for its dark player; Echo's
    /// macOS panel is adaptive, so the color is a parameter (default white).
    var color: Color = .white
    var alignment: NSTextAlignment = .left

    var body: some View {
        let words = line.words ?? []
        // Echo product rule kept from its previous renderer: only real
        // verbatim time axes animate; fabricated word arrays stay line-level.
        let wordTimed = verbatim && line.hasVerbatimTimings
        let karaoke = isActive && wordTimed
        // The same static Core Text typesetting owns row geometry in both
        // modes: SwiftUI's Text may wrap elsewhere, so the line would rewrap
        // when it activates. The resting ink also keeps one color; brightening
        // it while it fades out would flash the unsung words.
        LyricText(
            line: line, size: size, weight: weight,
            color: color.opacity(isActive && !wordTimed ? 1 : (verbatim ? min(inactiveOpacity, 0.25) : inactiveOpacity)),
            alignment: alignment,
            coreTextLayout: wordTimed
        )
        .opacity(karaoke ? 0 : 1)
        .overlay(alignment: .topLeading) {
            if karaoke {
                ActiveKaraokeLyricText(line: line, words: words, size: size, weight: weight, color: color, alignment: alignment)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityRepresentation { Text(line.text.isEmpty ? "♪" : line.text) }
    }

    /// One opacity per character of `line.text`: sung characters are bright,
    /// the current one fades in, unsung stay dim.
    static func alphas(for line: LyricLine, words: [LyricWord], at time: TimeInterval) -> [Double] {
        let syllables = words.map {
            LyricSyllable(text: $0.text, startTime: $0.start, endTime: $0.end)
        }
        let timing = TimedLyricTextBuilder.attributes(from: syllables)
        let alphas = timing.map {
            let progress = LyricHighlightRevealProgress.progress(
                playbackTime: time, timing: $0, detectionMode: .character,
                durationThreshold: 0.95)
            return 0.28 + 0.72 * progress
        }
        let joined = words.map(\.text).joined()
        guard joined.count != line.text.count else { return alphas }
        let leading = joined.count - joined.drop(while: \.isWhitespace).count
        return Array(alphas.dropFirst(leading).prefix(line.text.count))
    }
}

private struct ActiveKaraokeLyricText: View {
    let line: LyricLine
    let words: [LyricWord]
    let size: CGFloat
    let weight: Font.Weight
    var color: Color = .white
    var alignment: NSTextAlignment = .left
    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var cursor = PlayerService.shared.lyricsCursor
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.nowPlayingLyricsPresented) private var lyricsPresented

    private var allowsAnimation: Bool {
        #if os(iOS)
        // KaraokeLineView suspends on didEnterBackground and resumes on
        // didBecomeActive itself. On iPadOS 16 the scenePhase environment
        // inside the equatable lyric row stays `.background` after returning,
        // which froze the active line's wipe.
        return true
        #else
        // A visible Mac window keeps singing when another app takes focus.
        return scenePhase != .background
        #endif
    }

    var body: some View {
        // Native display-link drawing on iOS too: SwiftUI never receives a
        // playback tick or re-lays out LazyVStack during a karaoke wipe.
        KaraokeLyricLine(
            line: line, words: words, size: size, weight: weight,
            color: color, alignment: alignment,
            revision: cursor.seekRevision,
            // Echo has no MainWindowVisibility; the presented Now Playing
            // page is the visible surface (desktop lyrics pass their own
            // playing gate to KaraokeLyricLine directly).
            playing: lyricsPresented && player.isPlaying && player.showNowPlaying && allowsAnimation
        )
        .padding(-8) // Native drawing reserves room for glow and lifted ascenders.
    }
}


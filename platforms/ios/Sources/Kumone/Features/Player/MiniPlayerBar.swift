import SwiftUI

#if os(iOS)

// MiniPlayerBar — Cyanic's mini player, written from scratch
// (#115) on the iOS system-native pattern: the bar lives in
// the TabView's bottom accessory, the system supplies the
// liquid-glass capsule, the minimize/inline container
// animation and the zoom transition into Now Playing. Every
// element inside the capsule is a stock SwiftUI component
// (system fonts, SF Symbols, plain buttons); playback data
// comes only from Cyanic's PlayerService.
//
// Landing same-frame guarantee: the inline/expanded layout
// is driven by the accessory's measured width combined with
// the system placement, never by the placement value alone.
// The placement environment flips to `.expanded` measurably
// after the container geometry has settled on dismissal
// (#112 frame measurement: ~767 ms), which is what made the
// artist line and the next button pop in late when content
// was keyed on placement. Width is geometry: the dismissal
// lands in a full-width container, so the expanded content
// is already correct on the landing frame. Content is a
// value-typed, Equatable subview, so unrelated PlayerService
// publications cannot re-run the bar's layout mid-morph.
//
// #116 sizing follows the user's Apple Music reference
// images: expanded artwork 44 pt in a 56 pt bar, title
// 17 pt semibold over artist 15 pt, 26 pt control glyphs;
// inline artwork 36 pt, title 16 pt over artist 14 pt, and
// a 24 pt play glyph. Title and artist form one text-block
// view unit whose two lines are always laid out together
// in both forms, so landing never inserts the artist late.

struct MiniPlayerBar: View {
    @EnvironmentObject private var player: PlayerService

    let artworkTransitionID: String
    let artworkTransitionNamespace: Namespace.ID
    let onExpand: () -> Void

    var body: some View {
        if let track = player.currentTrack {
            MiniPlayerBarContent(
                title: track.name,
                artist: track.artistNames,
                artworkURL: track.album.picUrl?.resizedImageURL(128),
                isPlaying: player.isPlaying,
                isBuffering: player.isBuffering,
                artworkTransitionID: artworkTransitionID,
                artworkTransitionNamespace: artworkTransitionNamespace,
                onExpand: onExpand,
                onTogglePlayPause: { player.togglePlayPause() },
                onNext: { player.next() },
                onPrevious: { player.previous() }
            )
            .equatable()
        }
    }
}

private struct MiniPlayerBarContent: View, Equatable {
    let title: String
    let artist: String
    let artworkURL: URL?
    let isPlaying: Bool
    let isBuffering: Bool
    let artworkTransitionID: String
    let artworkTransitionNamespace: Namespace.ID
    let onExpand: () -> Void
    let onTogglePlayPause: () -> Void
    let onNext: () -> Void
    let onPrevious: () -> Void

    @Environment(\.tabViewBottomAccessoryPlacement) private var placement
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Last laid-out width of the bar. Zero until the first
    /// layout pass; treated as expanded so a cold start never
    /// flashes the inline form. The value survives the Now
    /// Playing presentation, so on dismissal the bar already
    /// knows it is full-width before the landing frame.
    @State private var measuredWidth: CGFloat = 0

    static func == (lhs: MiniPlayerBarContent, rhs: MiniPlayerBarContent) -> Bool {
        lhs.title == rhs.title
            && lhs.artist == rhs.artist
            && lhs.artworkURL == rhs.artworkURL
            && lhs.isPlaying == rhs.isPlaying
            && lhs.isBuffering == rhs.isBuffering
            && lhs.artworkTransitionID == rhs.artworkTransitionID
    }

    /// Inline (minimized tab bar) form only when the system
    /// reports the inline placement AND the container is
    /// actually narrow. On dismissal the container is full
    /// width while placement still reads `.inline` for a
    /// while, so the expanded content wins immediately.
    /// Outside an accessory (iPad sidebar) placement is nil
    /// and the expanded form always applies.
    private var isInline: Bool {
        placement == .inline && measuredWidth > 0 && measuredWidth < 300
    }

    // MARK: - Reference metrics (#116)

    /// The iPad sidebar is outside the bottom accessory, so
    /// placement is nil there. Its 232 pt column cannot fit
    /// the phone reference controls without crushing the
    /// text, so it keeps the compact #115 metrics; the phone
    /// accessory forms use the reference sizes below.
    private var isSidebarForm: Bool {
        placement == nil
    }

    private var artworkSize: CGFloat {
        if isInline { return 36 }
        return isSidebarForm ? 40 : 44
    }

    private var artworkTextSpacing: CGFloat {
        isInline || isSidebarForm ? 10 : 12
    }

    private var titleFont: Font {
        if isInline {
            return .system(size: 16, weight: .semibold)
        }
        return .system(size: isSidebarForm ? 15 : 17, weight: .semibold)
    }

    private var artistFont: Font {
        if isInline {
            return .system(size: 14, weight: .regular)
        }
        return .system(size: isSidebarForm ? 12 : 15, weight: .regular)
    }

    private var controlGlyphFont: Font {
        if isInline {
            return .system(size: 24, weight: .semibold)
        }
        return .system(size: isSidebarForm ? 20 : 26, weight: .semibold)
    }

    private var playButtonWidth: CGFloat {
        isSidebarForm ? 36 : 40
    }

    private var nextButtonWidth: CGFloat {
        isSidebarForm ? 36 : 48
    }

    private var controlButtonHeight: CGFloat {
        isSidebarForm ? 36 : 44
    }

    var body: some View {
        HStack(spacing: isInline ? 8 : 10) {
            expandButton
            playPauseButton
            if !isInline {
                nextButton
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, isInline ? 10 : (isSidebarForm ? 12 : 16))
        .padding(.vertical, isInline ? 4 : 6)
        .frame(maxWidth: .infinity)
        .contentShape(.rect)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            measuredWidth = width
        }
        .simultaneousGesture(trackSwipeGesture)
        .accessibilityActions {
            Button(L10n.string("ui.player.previous")) { onPrevious() }
            Button(L10n.string("ui.player.next")) { onNext() }
        }
    }

    // MARK: - Elements

    private var expandButton: some View {
        Button(action: onExpand) {
            HStack(spacing: artworkTextSpacing) {
                artwork
                textBlock
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: title))
        .accessibilityValue(Text(verbatim: artist))
    }

    private var artwork: some View {
        CachedAsyncImage(url: artworkURL, animated: false)
            .aspectRatio(1, contentMode: .fit)
            .frame(width: artworkSize, height: artworkSize)
            .clipShape(.rect(cornerRadius: isSidebarForm ? 6 : 7))
            .matchedTransitionSource(
                id: artworkTransitionID,
                in: artworkTransitionNamespace
            )
            .accessibilityHidden(true)
    }

    /// Title and artist are one display unit: both lines are
    /// always present and laid out in the same pass in the
    /// expanded and inline forms, with no conditional split
    /// that could let the artist appear a frame later.
    private var textBlock: some View {
        MiniPlayerTextBlock(
            title: title,
            artist: artist,
            titleFont: titleFont,
            artistFont: artistFont
        )
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var playPauseButton: some View {
        if isBuffering {
            ProgressView()
                .controlSize(.small)
                .frame(width: playButtonWidth, height: controlButtonHeight)
                .accessibilityLabel(Text(verbatim: L10n.string("ui.common.play")))
        } else {
            Button(action: onTogglePlayPause) {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    .font(controlGlyphFont)
                    .contentTransition(
                        reduceMotion
                            ? .identity
                            : .symbolEffect(
                                .replace.downUp.wholeSymbol,
                                options: .speed(1.6)
                            )
                    )
                    .frame(width: playButtonWidth, height: controlButtonHeight)
                    .contentShape(.circle)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(
                Text(
                    verbatim: L10n.string(
                        isPlaying ? "ui.player.pause" : "ui.common.play"
                    )
                )
            )
        }
    }

    private var nextButton: some View {
        Button(action: onNext) {
            Image(systemName: "forward.fill")
                .font(controlGlyphFont)
                .frame(width: nextButtonWidth, height: controlButtonHeight)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: L10n.string("ui.player.next")))
    }

    // MARK: - Gestures

    /// Horizontal swipe skips tracks, matching the system
    /// mini player's swipe-to-skip. Vertical-dominant drags
    /// are ignored so scrolling content underneath is never
    /// hijacked.
    private var trackSwipeGesture: some Gesture {
        DragGesture(minimumDistance: 24)
            .onEnded { value in
                guard abs(value.translation.width) > abs(value.translation.height) else { return }
                if value.translation.width < 0 {
                    onNext()
                } else {
                    onPrevious()
                }
            }
    }
}

/// Single text display layer for the bar: title over artist,
/// each truncated to one line. The two lines are built as
/// one view unit with no conditional rendering, so they are
/// measured and drawn together on every frame.
private struct MiniPlayerTextBlock: View {
    let title: String
    let artist: String
    let titleFont: Font
    let artistFont: Font

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(verbatim: title)
                .font(titleFont)
                .lineLimit(1)
                .truncationMode(.tail)

            Text(verbatim: artist)
                .font(artistFont)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }
}

#endif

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
// #116 sizing followed the user's Apple Music reference
// images; #118 redoes the proportions per the user's
// 2026-12-16 instruction: every element sits vertically
// centered in the capsule at roughly 3/5 of the bar
// height. Expanded: artwork 34 pt in a ~56 pt bar with a
// 17 pt leading inset, title 15 pt over artist 13 pt in
// the same color and weight, 20 pt control glyphs in
// 34 pt-tall frames. Inline: artwork 32 pt, title 14 pt
// over artist 12 pt, 20 pt play glyph. Title and artist
// form one text-block view unit whose two lines are
// always laid out together in both forms, so landing
// never inserts the artist late.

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
    /// Live horizontal offset of the bar content while a
    /// swipe-to-skip drag is in flight. Follows the finger
    /// with rubber-band damping, springs back when the
    /// drag ends below the skip threshold, and springs
    /// the incoming track's content in after a skip.
    @State private var dragOffset: CGFloat = 0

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

    // MARK: - Element proportions (#118)

    /// The iPad sidebar is outside the bottom accessory, so
    /// placement is nil there. Its 232 pt column takes the
    /// same 3/5 proportions at slightly smaller sizes; the
    /// phone accessory forms use the sizes below.
    private var isSidebarForm: Bool {
        placement == nil
    }

    /// Artwork height is about 3/5 of the bar height
    /// (expanded bar ~56 pt → 34 pt; inline ~48 pt → 32 pt,
    /// close to the expanded size as instructed).
    private var artworkSize: CGFloat {
        if isInline { return 32 }
        return isSidebarForm ? 32 : 34
    }

    private var artworkTextSpacing: CGFloat {
        10
    }

    /// Title and artist share one typeface, weight and
    /// color; only the size differs. The two lines plus
    /// their 1 pt spacing make a block about 3/5 of the
    /// bar height (expanded 15/13 → ~35 pt of ~56 pt).
    private var titleFont: Font {
        if isInline {
            return .system(size: 14, weight: .semibold)
        }
        return .system(size: isSidebarForm ? 14 : 15, weight: .semibold)
    }

    private var artistFont: Font {
        if isInline {
            return .system(size: 12, weight: .semibold)
        }
        return .system(size: isSidebarForm ? 12 : 13, weight: .semibold)
    }

    /// Control glyphs are sized so neither the glyph nor
    /// its frame approaches the capsule's top and bottom
    /// edges: 20 pt glyphs in frames about 3/5 of the bar
    /// height.
    private var controlGlyphFont: Font {
        .system(size: isSidebarForm ? 18 : 20, weight: .semibold)
    }

    private var playButtonWidth: CGFloat {
        isSidebarForm ? 32 : 34
    }

    private var nextButtonWidth: CGFloat {
        isSidebarForm ? 34 : 38
    }

    private var controlButtonHeight: CGFloat {
        if isInline { return 32 }
        return isSidebarForm ? 32 : 34
    }

    /// Leading inset keeps the artwork clear of the
    /// capsule's left edge.
    private var leadingInset: CGFloat {
        if isInline { return 14 }
        return isSidebarForm ? 12 : 17
    }

    var body: some View {
        HStack(alignment: .center, spacing: isInline ? 8 : 10) {
            expandButton
            playPauseButton
            if !isInline {
                nextButton
            }
        }
        .padding(.leading, leadingInset)
        .padding(.trailing, isInline ? 10 : (isSidebarForm ? 12 : 14))
        .padding(.vertical, isInline ? 4 : 6)
        .offset(x: dragOffset)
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

    /// Horizontal swipe skips tracks in both forms,
    /// matching the system mini player's swipe-to-skip:
    /// the content follows the finger with rubber-band
    /// damping, a drag past the threshold skips and the
    /// incoming track springs in from the swipe side, and
    /// a shorter drag springs back to rest. Skipping only
    /// changes the track; it never expands Now Playing.
    /// Vertical-dominant drags are ignored so scrolling
    /// content underneath is never hijacked, and the
    /// 12 pt minimum distance keeps taps on the expand
    /// button working as taps.
    private var trackSwipeGesture: some Gesture {
        DragGesture(minimumDistance: 12)
            .onChanged { value in
                guard !reduceMotion else { return }
                guard abs(value.translation.width) > abs(value.translation.height) else {
                    dragOffset = 0
                    return
                }
                dragOffset = rubberBanded(value.translation.width)
            }
            .onEnded { value in
                let width = value.translation.width
                guard abs(width) > abs(value.translation.height), abs(width) > 56 else {
                    springBackToRest()
                    return
                }
                if width < 0 {
                    onNext()
                } else {
                    onPrevious()
                }
                springInFromSwipeSide(width < 0 ? 1 : -1)
            }
    }

    /// Damps the drag so the content trails the finger
    /// elastically instead of tracking it one-to-one.
    private func rubberBanded(_ translation: CGFloat) -> CGFloat {
        let limit: CGFloat = 72
        let magnitude = abs(translation)
        let damped = limit * magnitude / (magnitude + limit)
        return translation < 0 ? -damped : damped
    }

    private func springBackToRest() {
        guard !reduceMotion else {
            dragOffset = 0
            return
        }
        withAnimation(.spring(response: 0.35, dampingFraction: 0.7)) {
            dragOffset = 0
        }
    }

    /// After a skip, the new track's content starts
    /// displaced toward the swipe side and springs to
    /// rest with a slight elastic overshoot.
    private func springInFromSwipeSide(_ direction: CGFloat) {
        guard !reduceMotion else {
            dragOffset = 0
            return
        }
        dragOffset = direction * 28
        DispatchQueue.main.async {
            withAnimation(.spring(response: 0.4, dampingFraction: 0.65)) {
                dragOffset = 0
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
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)

            Text(verbatim: artist)
                .font(artistFont)
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }
}

#endif

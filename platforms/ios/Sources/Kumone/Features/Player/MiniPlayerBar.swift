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

    var body: some View {
        HStack(spacing: isInline ? 8 : 10) {
            expandButton
            playPauseButton
            if !isInline {
                nextButton
            }
        }
        .padding(.horizontal, isInline ? 8 : 12)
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
            HStack(spacing: isInline ? 8 : 10) {
                artwork
                textColumn
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: title))
        .accessibilityValue(Text(verbatim: artist))
    }

    private var artwork: some View {
        let size: CGFloat = isInline ? 30 : 40
        return CachedAsyncImage(url: artworkURL, animated: false)
            .aspectRatio(1, contentMode: .fit)
            .frame(width: size, height: size)
            .clipShape(.rect(cornerRadius: 6))
            .matchedTransitionSource(
                id: artworkTransitionID,
                in: artworkTransitionNamespace
            )
            .accessibilityHidden(true)
    }

    private var textColumn: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(verbatim: title)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .truncationMode(.tail)

            if !isInline {
                Text(verbatim: artist)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var playPauseButton: some View {
        if isBuffering {
            ProgressView()
                .controlSize(.small)
                .frame(width: 36, height: 36)
                .accessibilityLabel(Text(verbatim: L10n.string("ui.common.play")))
        } else {
            Button(action: onTogglePlayPause) {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    .font(.title3.weight(.semibold))
                    .contentTransition(
                        reduceMotion
                            ? .identity
                            : .symbolEffect(
                                .replace.downUp.wholeSymbol,
                                options: .speed(1.6)
                            )
                    )
                    .frame(width: 36, height: 36)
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
                .font(.title3.weight(.semibold))
                .frame(width: 36, height: 36)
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

#endif

import SwiftUI

#if os(iOS)

// MiniPlayerView — verbatim port of MeloX (youshen2/MeloX,
// commit 0b5ee73a9d0adfc4e35620059c90db033efa0460,
// MeloX/Features/Player/MiniPlayer/MiniPlayerView.swift),
// licensed under GPL-3.0 (see MeloX LICENSE). Ported
// 2026-12-15 (#114) at the user's instruction to copy
// MeloX's mini player exactly, with no retained Cyanic
// adaptations: layout, sizes, padding, fonts, artwork
// size (40/30), single-line truncation, inline content
// and placement test, button sizes and colors, swipe
// gesture, and the matchedTransitionSource artwork are
// MeloX's line for line. The only wiring difference is
// the data source: `player` is Cyanic's MeloX-facing
// PlayerStore (Core/Lyrics/PlayerStore.swift), an
// @Observable mirror of PlayerService exposing the same
// currentSong / isPlaying / isLoading / togglePlayback
// / next / previous surface MeloX's PlayerStore exposes,
// so the view body needs no adaptation. ArtworkImage is
// MeloX's component backed by Cyanic's ImageCache
// instead of Nuke (see ArtworkImage.swift).
// `Song.markedTitle` / `accessibleName` are MeloX's
// ExplicitContent helpers; Cyanic's Song carries no
// `mark`, so the explicit badge never appears (see the
// extension at the bottom of this file).

struct MiniPlayerView: View {
    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement
    @Environment(PlayerStore.self) private var player

    let artworkTransitionID: String
    let artworkTransitionNamespace: Namespace.ID
    let onExpand: () -> Void

    var body: some View {
        if let song = player.currentSong {
            HStack(spacing: isInline ? 8 : 10) {
                Button(action: onExpand) {
                    HStack(spacing: isInline ? 8 : 10) {
                        ArtworkImage(url: song.album?.artworkURL, cornerRadius: 6)
                            .frame(width: artworkSize, height: artworkSize)
                            .matchedTransitionSource(
                                id: artworkTransitionID,
                                in: artworkTransitionNamespace
                            )

                        VStack(alignment: .leading, spacing: 1) {
                            song.markedTitle
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)

                            if !isInline {
                                Text(song.artistText)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(verbatim: song.accessibleName))
                .accessibilityValue(Text(verbatim: song.artistText))

                if player.isLoading {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 36, height: 36)
                } else {
                    Button {
                        player.togglePlayback()
                    } label: {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                            .font(.title3.weight(.semibold))
                            .contentTransition(
                                accessibilityReduceMotion
                                    ? .identity
                                    : .symbolEffect(
                                        .replace.downUp.wholeSymbol,
                                        options: .speed(1.6)
                                    )
                            )
                            .animation(
                                accessibilityReduceMotion
                                    ? nil
                                    : .snappy(duration: 0.2, extraBounce: 0),
                                value: player.isPlaying
                            )
                            .frame(width: 36, height: 36)
                            .contentShape(.circle)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(
                        player.isPlaying
                            ? L10n.string("ui.player.pause")
                            : L10n.string("ui.common.play")
                    )
                }

                if !isInline {
                    Button {
                        Task { await player.next() }
                    } label: {
                        Image(systemName: "forward.fill")
                            .font(.title3.weight(.semibold))
                            .frame(width: 36, height: 36)
                            .contentShape(.circle)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("ui.player.next")
                }
            }
            .padding(.horizontal, isInline ? 8 : 12)
            .padding(.vertical, isInline ? 3 : 6)
            .frame(maxWidth: .infinity)
            .contentShape(.rect)
            .simultaneousGesture(trackSwipeGesture)
            .accessibilityAction(named: L10n.string("ui.player.previous")) {
                Task { await player.previous() }
            }
            .accessibilityAction(named: L10n.string("ui.player.next")) {
                Task { await player.next() }
            }
        }
    }

    private var isInline: Bool {
        placement == .inline
    }

    private var artworkSize: CGFloat {
        isInline ? 30 : 40
    }

    private var trackSwipeGesture: some Gesture {
        DragGesture(minimumDistance: 28)
            .onEnded { value in
                guard abs(value.translation.width) > abs(value.translation.height) else { return }
                if value.translation.width < 0 {
                    Task { await player.next() }
                } else {
                    Task { await player.previous() }
                }
            }
    }
}

// MeloX's ExplicitContent helpers (MeloXShared/Playback/
// ExplicitContent.swift), reduced to what Cyanic's Song
// can answer: MeloX derives the explicit badge from
// `Song.mark` bit 20, but Cyanic's Track/Song carry no
// mark (sourcing it would require changing the NetEase
// model layer), so the badge never appears and the title
// is always the plain name. The view code above stays
// MeloX's line for line.
private extension Song {
    var accessibleName: String {
        name
    }

    var markedTitle: Text {
        Text(verbatim: name)
    }
}

#endif

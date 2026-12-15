import SwiftUI

#if os(iOS)

// MiniPlayerView — ported from MeloX (youshen2/MeloX,
// commit 0b5ee73a9d0adfc4e35620059c90db033efa0460,
// MeloX/Features/Player/MiniPlayer/MiniPlayerView.swift),
// licensed under GPL-3.0 (see MeloX LICENSE). Ported
// 2026-12-15 (#111) replacing Cyanic's in-hierarchy morph
// mini player. Adaptations to Cyanic: PlayerService /
// Track wiring, LoopMarqueeText for long title/artist,
// artwork sizes 36/28, artist line kept in inline state,
// play glyph larger than the gray next glyph, swipe-up
// to expand. The morph itself is MeloX's: the artwork is
// the matchedTransitionSource and the player is presented
// with fullScreenCover + navigationTransition(.zoom).

struct MiniPlayerView: View {
    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement
    @EnvironmentObject private var player: PlayerService

    let artworkTransitionID: String
    let artworkTransitionNamespace: Namespace.ID
    let onExpand: () -> Void

    /// 横滑切歌已接管本次触摸：点按展开须让路，避免滑完
    /// 切歌又误触发展开。拖动结束短暂保留后复位。
    @State private var swipeConsumed = false

    var body: some View {
        if let track = player.currentTrack {
            HStack(spacing: isInline ? 8 : 10) {
                Button(action: expandIfNotSwiped) {
                    HStack(spacing: isInline ? 8 : 10) {
                        CachedAsyncImage(url: track.album.picUrl?.resizedImageURL(128))
                            .frame(width: artworkSize, height: artworkSize)
                            .clipShape(.rect(cornerRadius: 6))
                            .matchedTransitionSource(
                                id: artworkTransitionID,
                                in: artworkTransitionNamespace
                            )

                        VStack(alignment: .leading, spacing: 1) {
                            // 长歌名溢出跑马灯（Cyanic 现行
                            // 规格）：展开与收缩两态均适用，
                            // 字号恒定、不截断。
                            LoopMarqueeText(
                                text: track.name,
                                font: isInline
                                    ? .caption.weight(.semibold)
                                    : .footnote.weight(.semibold),
                                uiFont: Self.titleUIFont(inline: isInline),
                                resetToken: track.playbackKey
                            )

                            // 歌手名两态恒渲染（Cyanic 规格：
                            // 收缩态为封面+歌名+歌手名两行+
                            // 播放键；MeloX 原版收缩态无歌手
                            // 名，本移植按用户要求补上），
                            // 溢出跑马灯。
                            LoopMarqueeText(
                                text: track.artistNames,
                                font: .caption2,
                                uiFont: Self.artistUIFont,
                                color: .secondary,
                                resetToken: track.playbackKey
                            )
                            .frame(height: 14, alignment: .top)
                            .clipped()
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(verbatim: track.name))
                .accessibilityValue(Text(verbatim: track.artistNames))
                .accessibilityHint("打开播放页")

                if player.isBuffering {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 44, height: 44)
                } else {
                    Button {
                        player.togglePlayPause()
                    } label: {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 20, weight: .semibold))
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
                            .frame(width: 44, height: 44)
                            .contentShape(.circle)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(
                        Text(
                            verbatim: player.isPlaying
                                ? L10n.string("ui.player.pause")
                                : L10n.string("ui.common.play")
                        )
                    )
                }

                if !isInline {
                    Button {
                        player.next()
                    } label: {
                        Image(systemName: "forward.fill")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 44, height: 44)
                            .contentShape(.circle)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(verbatim: L10n.string("ui.player.next")))
                }
            }
            .padding(.leading, isInline ? 12 : 17)
            .padding(.trailing, 12)
            .padding(.vertical, isInline ? 4 : 8)
            .frame(maxWidth: .infinity)
            .contentShape(.rect)
            .simultaneousGesture(trackSwipeGesture)
            .accessibilityActions {
                Button(L10n.string("ui.player.previous")) {
                    player.previous()
                }
                Button(L10n.string("ui.player.next")) {
                    player.next()
                }
            }
        }
    }

    private var isInline: Bool {
        placement == .inline
    }

    /// 封面尺寸保留 Cyanic 现行：展开态 36、收缩态 28
    /// （MeloX 原版 40/30）。
    private var artworkSize: CGFloat {
        isInline ? 28 : 36
    }

    /// 跑马灯量测字体（与文本样式同字号同字重，随
    /// Dynamic Type 取当前字号）。
    private static func titleUIFont(inline: Bool) -> PlatformFont {
        let base = PlatformFont.preferredFont(
            forTextStyle: inline ? .caption1 : .footnote
        )
        return PlatformFont.systemFont(ofSize: base.pointSize, weight: .semibold)
    }

    private static var artistUIFont: PlatformFont {
        PlatformFont.preferredFont(forTextStyle: .caption2)
    }

    private func expandIfNotSwiped() {
        if !swipeConsumed {
            onExpand()
        }
    }

    /// 横滑切歌（MeloX 原版手势：左滑下一首、右滑上一
    /// 首）+ 上滑展开（Cyanic 既有行为，MeloX 原版无，
    /// 本移植补上）。横向占优过阈值即标记 swipeConsumed，
    /// 松手时点按展开让路。
    private var trackSwipeGesture: some Gesture {
        DragGesture(minimumDistance: 12)
            .onChanged { value in
                let dx = value.translation.width
                let dy = value.translation.height
                if abs(dx) > 20, abs(dx) > abs(dy) * 1.2 {
                    swipeConsumed = true
                }
            }
            .onEnded { value in
                let dx = value.translation.width
                let dy = value.translation.height
                if dy < -24, abs(dy) > abs(dx) {
                    onExpand()
                } else if abs(dx) > 28, abs(dx) > abs(dy) {
                    if dx < 0 {
                        player.next()
                    } else {
                        player.previous()
                    }
                    Haptics.tap()
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    swipeConsumed = false
                }
            }
    }
}

#endif

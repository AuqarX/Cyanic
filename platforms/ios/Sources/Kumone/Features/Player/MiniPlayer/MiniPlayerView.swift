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
//
// #112 (2026-12-15, frame-measured against MeloX):
// Cyanic's bar lagged MeloX in two measured ways — the
// dismiss landing revealed artist/next 767ms late, and
// the expand zoom showed 3-5 artwork-less blob frames.
// The landing lag is the system placement environment
// flipping to .expanded ~0.75s after the accessory
// geometry has already settled at full width; content
// keyed only on placement therefore inserts late. The
// bar now derives its inline state from placement AND
// measured container width (the #98 dual signal): at
// landing the width is already full, so expanded content
// is present on the landing frame. Render isolation
// mirrors MeloX's @Observable granularity: the content
// view is Equatable over a value snapshot, so unrelated
// PlayerService publications (lyric lines, quality
// publishes) no longer re-run the bar body — MeloX gets
// the same effect from per-property observation. The
// marquees freeze while the player is presented, and
// the title font is constant across states (MeloX
// parity) so the placement flip no longer re-measures
// text mid-landing.

/// Value snapshot of everything the bar renders. The
/// content view compares snapshots to skip body
/// re-evaluation when PlayerService publishes unrelated
/// changes (ObservableObject invalidates on any of its
/// 41 @Published properties; MeloX's @Observable store
/// only invalidates on the three the bar reads).
private struct MiniPlayerSnapshot: Equatable {
    let playbackKey: String
    let name: String
    let artistNames: String
    let artworkURL: URL?
    let isPlaying: Bool
    let isBuffering: Bool
    /// Player presented: freeze marquees (bar is covered;
    /// per-frame marquee work would compete with the zoom).
    let isPresented: Bool
}

/// Swipe-consumption flag kept outside SwiftUI state:
/// writing it during a drag must not invalidate the bar
/// body (MeloX's gesture writes no state at all).
/// Touched only on the main actor (gesture callbacks
/// and the main-queue reset), hence unchecked Sendable.
private final class SwipeConsumptionFlag: @unchecked Sendable {
    var consumed = false
}

struct MiniPlayerView: View {
    @EnvironmentObject private var player: PlayerService

    let artworkTransitionID: String
    let artworkTransitionNamespace: Namespace.ID
    /// TabView (screen) width from the accessory gate,
    /// used with the measured bar width to decide the
    /// inline state. Zero (sidebar) falls back to the
    /// placement environment alone.
    var screenWidth: CGFloat = 0
    let onExpand: () -> Void

    var body: some View {
        if let track = player.currentTrack {
            MiniPlayerContentView(
                snapshot: MiniPlayerSnapshot(
                    playbackKey: track.playbackKey,
                    name: track.name,
                    artistNames: track.artistNames,
                    artworkURL: track.album.picUrl?.resizedImageURL(128),
                    isPlaying: player.isPlaying,
                    isBuffering: player.isBuffering,
                    isPresented: player.showNowPlaying
                ),
                screenWidth: screenWidth,
                artworkTransitionID: artworkTransitionID,
                artworkTransitionNamespace: artworkTransitionNamespace,
                onExpand: onExpand,
                onTogglePlayPause: { player.togglePlayPause() },
                onNext: { player.next() },
                onPrevious: { player.previous() }
            )
        }
    }
}

private struct MiniPlayerContentView: View, Equatable {
    let snapshot: MiniPlayerSnapshot
    let screenWidth: CGFloat
    let artworkTransitionID: String
    let artworkTransitionNamespace: Namespace.ID
    let onExpand: () -> Void
    let onTogglePlayPause: () -> Void
    let onNext: () -> Void
    let onPrevious: () -> Void

    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement

    /// Measured accessory container width. The placement
    /// environment flips to .expanded ~0.75s after the
    /// geometry settles on dismiss landing (#112 frame
    /// measurement); width is truthful on the landing
    /// frame, so inline requires both signals.
    @State private var barWidth: CGFloat = 0
    @State private var swipeFlag = SwipeConsumptionFlag()

    static func == (lhs: MiniPlayerContentView, rhs: MiniPlayerContentView) -> Bool {
        lhs.snapshot == rhs.snapshot
            && lhs.screenWidth == rhs.screenWidth
            && lhs.artworkTransitionID == rhs.artworkTransitionID
    }

    var body: some View {
        HStack(spacing: isInline ? 8 : 10) {
            Button(action: expandIfNotSwiped) {
                HStack(spacing: isInline ? 8 : 10) {
                    CachedAsyncImage(url: snapshot.artworkURL, animated: false)
                        .frame(width: artworkSize, height: artworkSize)
                        .clipShape(.rect(cornerRadius: 6))
                        .matchedTransitionSource(
                            id: artworkTransitionID,
                            in: artworkTransitionNamespace
                        )

                    VStack(alignment: .leading, spacing: 1) {
                        // 长歌名溢出跑马灯（Cyanic 现行
                        // 规格）：展开与收缩两态均适用，
                        // 字号恒定、不截断。字号两态恒定
                        // （MeloX 同口径），placement 翻转
                        // 时不重排文本。
                        LoopMarqueeText(
                            text: snapshot.name,
                            font: .footnote.weight(.semibold),
                            uiFont: Self.titleUIFont,
                            frozen: snapshot.isPresented,
                            resetToken: snapshot.playbackKey
                        )

                        // 歌手名两态恒渲染（Cyanic 规格：
                        // 收缩态为封面+歌名+歌手名两行+
                        // 播放键；MeloX 原版收缩态无歌手
                        // 名，本移植按用户要求补上），
                        // 溢出跑马灯。
                        LoopMarqueeText(
                            text: snapshot.artistNames,
                            font: .caption2,
                            uiFont: Self.artistUIFont,
                            color: .secondary,
                            frozen: snapshot.isPresented,
                            resetToken: snapshot.playbackKey
                        )
                        .frame(height: 14, alignment: .top)
                        .clipped()
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: snapshot.name))
            .accessibilityValue(Text(verbatim: snapshot.artistNames))
            .accessibilityHint("打开播放页")

            if snapshot.isBuffering {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 44, height: 44)
            } else {
                Button {
                    onTogglePlayPause()
                } label: {
                    Image(systemName: snapshot.isPlaying ? "pause.fill" : "play.fill")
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
                            value: snapshot.isPlaying
                        )
                        .frame(width: 44, height: 44)
                        .contentShape(.circle)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(
                    Text(
                        verbatim: snapshot.isPlaying
                            ? L10n.string("ui.player.pause")
                            : L10n.string("ui.common.play")
                    )
                )
            }

            if !isInline {
                Button {
                    onNext()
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
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            barWidth = width
        }
        .simultaneousGesture(trackSwipeGesture)
        .accessibilityActions {
            Button(L10n.string("ui.player.previous")) {
                onPrevious()
            }
            Button(L10n.string("ui.player.next")) {
                onNext()
            }
        }
    }

    /// Inline（收缩态）双信号判定：placement 环境为
    /// inline 且实测栏宽确实窄（< 屏宽 0.66）才算
    /// inline。收回落位时容器宽度先于 placement 环境
    /// 到位（实测环境滞后约 767ms），宽度信号使展开
    /// 内容在落位帧即完整呈现；真收缩（下滚最小化）
    /// 时宽度同步变窄，判定成立。宽度未测得（首帧）
    /// 或无屏宽参照（侧栏）时回退 placement 单信号。
    private var isInline: Bool {
        guard placement == .inline else { return false }
        guard barWidth > 0, screenWidth > 0 else { return true }
        return barWidth < screenWidth * 0.66
    }

    /// 封面尺寸保留 Cyanic 现行：展开态 36、收缩态 28
    /// （MeloX 原版 40/30）。
    private var artworkSize: CGFloat {
        isInline ? 28 : 36
    }

    /// 跑马灯量测字体（与文本样式同字号同字重，随
    /// Dynamic Type 取当前字号）。
    private static var titleUIFont: PlatformFont {
        let base = PlatformFont.preferredFont(forTextStyle: .footnote)
        return PlatformFont.systemFont(ofSize: base.pointSize, weight: .semibold)
    }

    private static var artistUIFont: PlatformFont {
        PlatformFont.preferredFont(forTextStyle: .caption2)
    }

    private func expandIfNotSwiped() {
        if !swipeFlag.consumed {
            onExpand()
        }
    }

    /// 横滑切歌（MeloX 原版手势：左滑下一首、右滑上一
    /// 首）+ 上滑展开（Cyanic 既有行为，MeloX 原版无，
    /// 本移植补上）。横向占优过阈值即标记已消费，松手
    /// 时点按展开让路；标记写在引用型 flag 上，不触发
    /// body 失效（MeloX 手势不写状态）。
    private var trackSwipeGesture: some Gesture {
        DragGesture(minimumDistance: 12)
            .onChanged { value in
                let dx = value.translation.width
                let dy = value.translation.height
                if abs(dx) > 20, abs(dx) > abs(dy) * 1.2 {
                    swipeFlag.consumed = true
                }
            }
            .onEnded { value in
                let dx = value.translation.width
                let dy = value.translation.height
                if dy < -24, abs(dy) > abs(dx) {
                    onExpand()
                } else if abs(dx) > 28, abs(dx) > abs(dy) {
                    if dx < 0 {
                        onNext()
                    } else {
                        onPrevious()
                    }
                    Haptics.tap()
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    swipeFlag.consumed = false
                }
            }
    }
}

#endif

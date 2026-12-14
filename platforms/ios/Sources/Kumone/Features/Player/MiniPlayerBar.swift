import SwiftUI

#if os(iOS)

/// 系统原生迷你播放器栏（#88 重做，替换 #86 的 MeloX 移植版）。
///
/// 挂载走 TabView 的 tabViewBottomAccessory，胶囊玻璃由系统
/// accessory 提供，栏体只排内容：封面（最左）、歌名（第一行）/
/// 歌手名（第二行）、播放/暂停、下一首（最右）。全部元素落在
/// 胶囊内边距内、栏高内上下居中；栏体 frame(maxWidth: .infinity)
/// 填满系统给 accessory 的提议宽度，expanded 态下该宽度即下方
/// 底栏胶囊宽度，左右端与底栏左右边缘对齐。
///
/// 展开走系统 zoom 整栏形变：matchedTransitionSource 登记在
/// 栏体容器（整栏）上，播放页以 navigationTransition(.zoom)
/// 承接（见 IOSMainWindow.zoomNowPlayingRoot）。点按栏体或上滑
/// 展开；横滑切歌与官方迷你栏一致。
struct MiniPlayerBar: View {
    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement
    @EnvironmentObject private var player: PlayerService

    let transitionID: String
    let transitionNamespace: Namespace.ID
    let onExpand: () -> Void

    var body: some View {
        if let track = player.currentTrack {
            barContent(track)
        }
    }

    private var isInline: Bool {
        placement == .inline
    }

    /// #90 调小：展开态封面 36（原 40，配合竖向内边距 8 不再
    /// 顶到胶囊上下边缘）；inline 态封面 28。
    private var artworkSize: CGFloat {
        isInline ? 28 : 36
    }

    private var buttonHitSize: CGFloat {
        isInline ? 36 : 44
    }

    /// 播放/暂停字形尺寸：恒大于下一首字形（层级差），
    /// inline 态整体再小一号。#91 再缩小一档（20/16）。
    private var playGlyphSize: CGFloat {
        isInline ? 16 : 20
    }

    private var nextGlyphSize: CGFloat {
        15
    }

    private func barContent(_ track: Track) -> some View {
        HStack(spacing: isInline ? 8 : 10) {
            Button(action: onExpand) {
                HStack(spacing: isInline ? 8 : 10) {
                    CachedAsyncImage(url: track.album.picUrl?.resizedImageURL(128))
                        .frame(width: artworkSize, height: artworkSize)
                        .clipShape(.rect(cornerRadius: 6))

                    VStack(alignment: .leading, spacing: 1) {
                        Text(track.name)
                            .font(isInline
                                  ? .caption.weight(.semibold)
                                  : .footnote.weight(.semibold))
                            .lineLimit(1)

                        if !isInline {
                            Text(track.artistNames)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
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
                    .frame(width: buttonHitSize, height: buttonHitSize)
            } else {
                Button {
                    player.togglePlayPause()
                } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: playGlyphSize, weight: .semibold))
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
                        .frame(width: buttonHitSize, height: buttonHitSize)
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
                    player.next()
                } label: {
                    Image(systemName: "forward.fill")
                        .font(.system(size: nextGlyphSize, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: buttonHitSize, height: buttonHitSize)
                        .contentShape(.circle)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L10n.string("ui.player.next"))
            }
        }
        // #91 左组（封面+歌名/歌手）整体右移：左内边距加大，
        // 右端按钮内边距与安全区口径不变。
        .padding(.leading, isInline ? 12 : 17)
        .padding(.trailing, isInline ? 8 : 12)
        .padding(.vertical, isInline ? 4 : 8)
        .frame(maxWidth: .infinity)
        .contentShape(.rect)
        .onTapGesture { onExpand() }
        .simultaneousGesture(barSwipeGesture)
        .accessibilityAction(named: L10n.string("ui.player.previous")) {
            player.previous()
        }
        .accessibilityAction(named: L10n.string("ui.player.next")) {
            player.next()
        }
        // zoom 源登记在整栏容器上（最外层修饰符）：点按时整条
        // 胶囊形变为全屏播放页，下滑收回时页面收缩回整栏。
        .matchedTransitionSource(id: transitionID, in: transitionNamespace)
    }

    /// 上滑展开、横滑切歌。simultaneous 与栏内按钮共存：
    /// 点按（无位移）走按钮/点按展开，拖动过阈值才触发滑动动作。
    private var barSwipeGesture: some Gesture {
        DragGesture(minimumDistance: 16)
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
                }
            }
    }
}

#endif

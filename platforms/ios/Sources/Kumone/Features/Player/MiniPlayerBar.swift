import SwiftUI

#if os(iOS)
import UIKit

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
///
/// 落位晚出现根治（#100）：#98 帧证据示落位后布局已
/// 展开、仅歌手名/下一首键不可见、0.80 秒后单帧跳回；
/// #99 去 opacity+呈现锁定后真机日志证明活视图状态层
/// 全程 expanded/isInline=false，仍晚，且翻转恒在形变
/// 结束+0.8~0.9 秒（非锁定 1.5 秒超时）。定论：zoom
/// 转场对源视图的快照渲染不继承活视图的 @State 与
/// 环境实测值——快照里锁定标记为初值、实测宽度为 0，
/// 旧双信号判定在快照里算出折叠态，快照持续绘制到
/// 转场+系统安定结束才换回活视图。故内容判定改为只
/// 依赖容器宽度信号（见 isInline）：快照提议=源帧
/// 全宽→展开，未测得时亦回退展开，快照与活视图
/// 渲染结果恒一致。
struct MiniPlayerBar: View {
    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement
    @EnvironmentObject private var player: PlayerService

    let transitionID: String
    let transitionNamespace: Namespace.ID
    let onExpand: () -> Void
    /// 宿主强制展开布局（#100）：iPad 侧栏实例容器
    /// 天然窄（侧栏宽 232），纯宽度判定会误折叠；
    /// 侧栏口径恒展开（旧 placement 口径下侧栏
    /// placement 为 nil、恒展开）。参数是视图输入、
    /// 快照重估时随构造继承，不属 @State 通道，
    /// 不破坏快照无关化。accessory 实例恒 false。
    var forceExpandedLayout: Bool = false

    /// 横滑切歌已接管本次触摸：点按展开须让路，避免滑完
    /// 切歌又误触发展开。拖动结束短暂保留后复位。
    @State private var swipeConsumed = false

    /// 栏体容器实测宽度（#100 判定唯一依据）：栏体
    /// frame(maxWidth: .infinity) 填满系统给 accessory
    /// 的提议宽度，onGeometryChange 测得的即容器
    /// 提议驱动的栏宽（真机日志两档：展开 398、
    /// 并排 260）。判定只看此宽度、不看 placement
    /// 环境与任何呈现状态（见 isInline）。
    @State private var measuredWidth: CGFloat = 0
    /// 宽度日志节流：仅宽度变化超过 40pt 时记一条。
    @State private var lastLoggedWidth: CGFloat = -1

    var body: some View {
        if let track = player.currentTrack {
            barContent(track)
        }
    }

    /// inline 判定只看容器宽度（#100，根治落位晚
    /// 出现）：容器宽确为并排窄宽时才折叠内容。
    /// 判定不读 placement 环境、不读任何呈现状态——
    /// zoom 转场快照渲染不继承活视图的 @State 与
    /// 环境实测值（#99 日志：活视图全程 expanded
    /// 仍晚，翻转恒在形变结束+0.8~0.9 秒）。快照
    /// 提议=源帧全宽，宽度信号在快照里测得全宽
    /// →展开；快照里几何回调未跑、宽度为 0 时亦
    /// 回退展开（旧口径回退 placement 单信号，
    /// 快照环境报 inline 即算出折叠，正是病灶）。
    /// 活视图真 inline（底栏收缩并排）容器宽
    /// 260 一档，折叠口径与 #95 键位不变；首帧
    /// 未测得时按展开渲染，几何回调在首个布局遍
    /// 即给出真值（冷启动与搜索武装挂载均为全宽
    /// 场景，无可见闪烁面）。
    private var isInline: Bool {
        if forceExpandedLayout { return false }
        guard measuredWidth > 0 else { return false }
        return measuredWidth < UIScreen.main.bounds.width * 0.66
    }

    /// 迷你栏落位诊断（#99 起，#100 改记容器宽度
    /// 判定）：只记状态翻转（呈现/收回/placement/
    /// 容器宽度跨档/inline 判定），每条带当时
    /// placement+容器宽+判定+呈现四元组。判定只依
    /// 容器宽（见 isInline），placement 仅作对照
    /// 记录。若真机仍有残余晚出现，日志能区分是
    /// 容器宽信号异常还是快照提议异常。类别
    /// 「迷你栏」，设置-诊断日志可导出。
    private func logBarEvent(_ message: String, detail: String? = nil) {
        // 状态串在当前隔离域内拼好，落盘走 MainActor
        // 任务只捕获 String（同 #98 logSearchParseMiss
        // 口径，避免把非 Sendable 值带进隔离闭包）。
        let state = "placement=\(String(describing: placement)) width=\(Int(measuredWidth)) isInline=\(isInline) showing=\(player.showNowPlaying)"
        let fullDetail = detail.map { "\($0) | \(state)" } ?? state
        Task { @MainActor in
            DiagnosticLogStore.shared.append(
                level: .info, category: "迷你栏",
                message: message, detail: fullDetail)
        }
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

                        // 歌手名常驻挂载（#97 起）：inline 态
                        // 只折叠高度并裁剪，不移除视图；
                        // 折叠不用 opacity（#99 起）。展开/
                        // 折叠只由容器宽判定（#100，见
                        // isInline）：快照提议全宽时帧高
                        // 14 同帧可见，不依赖任何状态。
                        Text(track.artistNames)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .frame(height: isInline ? 0 : 14, alignment: .top)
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

            transportButtons
        }
        // #91 左组（封面+歌名/歌手）整体右移：左内边距加大，
        // 右端按钮内边距与安全区口径不变。
        .padding(.leading, isInline ? 12 : 17)
        .padding(.trailing, isInline ? 12 : 12)
        .padding(.vertical, isInline ? 4 : 8)
        .frame(maxWidth: .infinity)
        .contentShape(.rect)
        .onTapGesture { if !swipeConsumed { onExpand() } }
        .highPriorityGesture(barSwipeGesture)
        .accessibilityAction(named: L10n.string("ui.player.previous")) {
            player.previous()
        }
        .accessibilityAction(named: L10n.string("ui.player.next")) {
            player.next()
        }
        // 容器宽驱动 inline 判定（#100 单信号，见
        // isInline）：栏体填满 accessory 提议宽度，
        // 此回调测得的即容器提议宽，布局遍内更新。
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            measuredWidth = width
            if abs(width - lastLoggedWidth) > 40 {
                lastLoggedWidth = width
                logBarEvent("栏宽变化", detail: "width=\(Int(width))")
            }
        }
        // inline↔expanded 内容切换不走隐式动画（#98）：
        // #97 的 snappy 动画让 placement 翻转后的展开
        // 变成可见的逐个冒出；系统 accessory 自身的
        // 形变动画已足够，内容必须同帧到位。
        .animation(nil, value: isInline)
        // 呈现/收回事件仅记日志（#100）：判定只依容器
        // 宽（见 isInline），呈现周期不设任何锁定状态
        // ——#99 的呈现锁定在快照渲染里不继承（快照
        // @State 为初值），锁定救不了快照，整体删除。
        .onChange(of: player.showNowPlaying) { _, show in
            logBarEvent(show ? "播放页呈现" : "播放页收回")
        }
        // placement 仅作对照记录，不参与判定（#100）：
        // 快照环境里的 placement 与活视图可能不一致，
        // 判定若读它，快照即算出折叠态（病灶）。
        .onChange(of: placement) { _, newPlacement in
            logBarEvent("placement 变化", detail: "placement=\(String(describing: newPlacement))")
        }
        .onChange(of: isInline) { _, inline in
            logBarEvent("inline 判定翻转", detail: "isInline=\(inline) width=\(Int(measuredWidth))")
        }
        // zoom 源登记在整栏容器上（最外层修饰符）：点按时整条
        // 胶囊形变为全屏播放页，下滑收回时页面收缩回整栏。
        // 快照渲染的判定只依容器宽（源帧全宽→展开），
        // 与活视图恒一致（#100，见 isInline）。
        .matchedTransitionSource(id: transitionID, in: transitionNamespace)
    }

    /// 播放/下一首键组：展开态播放字形在命中框内右对齐；
    /// inline 态（与底栏并排）字形居中、右内边距 12，字形
    /// 合计左移约 15pt 不再贴右边缘，命中框仍 36。组内
    /// 间距收紧，视觉间距约 18pt（#94 前居中字形间距
    /// 约 36pt 显得空）；命中框仍 44（inline 36），播放
    /// 字形恒大于下一首。缓冲转圈与播放字形同右对齐，
    /// 状态切换不跳位。
    private var transportButtons: some View {
        HStack(spacing: 4) {
            if player.isBuffering {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: buttonHitSize, height: buttonHitSize, alignment: isInline ? .center : .trailing)
            } else {
                playPauseButton
            }

            // 下一首键常驻挂载（同歌手名口径）：inline 态
            // 折叠宽度+裁剪+禁用，不移除视图；不用
            // opacity（#99，理由同歌手名：不给 zoom
            // 转场留下可捕获的透明度状态）。
            nextButton
                .frame(width: isInline ? 0 : buttonHitSize)
                // 折叠时抵消 HStack 的 8pt 间距，inline 态
                // 播放键位置与折叠前完全一致（#95 键位口径）。
                .padding(.leading, isInline ? -8 : 0)
                .clipped()
                .disabled(isInline)
                .accessibilityHidden(isInline)
        }
    }

    private var playPauseButton: some View {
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
                .frame(width: buttonHitSize, height: buttonHitSize, alignment: isInline ? .center : .trailing)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(
            player.isPlaying
                ? L10n.string("ui.player.pause")
                : L10n.string("ui.common.play")
        )
    }

    private var nextButton: some View {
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

    /// 上滑展开、横滑切歌（左滑下一首、右滑上一首）。
    /// 高优先级拖动：过最小距离即接管，栏内按钮的点按
    /// 随之取消，不会滑切歌时误触播放/展开；横向占优
    /// 过阈值即标记 swipeConsumed，松手时点按展开让路。
    /// 无位移点按拖动不识别，按钮与点按展开照常。
    private var barSwipeGesture: some Gesture {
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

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
struct MiniPlayerBar: View {
    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement
    @EnvironmentObject private var player: PlayerService

    let transitionID: String
    let transitionNamespace: Namespace.ID
    let onExpand: () -> Void

    /// 横滑切歌已接管本次触摸：点按展开须让路，避免滑完
    /// 切歌又误触发展开。拖动结束短暂保留后复位。
    @State private var swipeConsumed = false

    /// 栏体实测宽度（#98 双信号判定）：placement 报
    /// inline 且实测宽度确为并排窄宽时才折叠。宽度
    /// 是系统给 accessory 的提议宽度，与 placement
    /// 同源（#99 帧证据：落位后布局已展开、宽度
    /// 信号其实已翻转，滞后的是歌手名/下一首键的
    /// 不透明度——见 presentationHold）。
    @State private var measuredWidth: CGFloat = 0

    /// 呈现周期展开锁定（#99 根治落位晚出现）：#98
    /// 真机帧证据（30fps 逐帧量测）显示落位后栏体
    /// 布局已是展开态（封面/歌名/播放键位置与展开
    /// 后逐像素一致），但歌手名与下一首键不可见，
    /// 约 0.80 秒后单帧瞬变出现。布局与不透明度
    /// 脱钩说明：zoom 转场在收回开始时捕获了源视图
    /// 的可动画状态（当时 placement=.inline、歌手名/
    /// 下一首键 opacity=0），转场渲染在落位后仍按
    /// 捕获的不透明度绘制，直到转场完全结束（底栏/
    /// accessory 系统动画落定，约 0.8 秒）才换回实时
    /// 渲染。#97 常驻挂载与 #98 宽度信号都打不中
    /// 这一层：视图从未卸载、布局也已翻转，滞后的
    /// 只有被转场捕获的 opacity。
    /// 修法两路：①歌手名/下一首键的折叠不再用
    /// opacity（只用 frame 折叠+clipped），转场无
    /// opacity 可捕获；②呈现开始即锁定展开态渲染
    /// （本标记），收回后等 placement 真报 expanded
    /// 再释放（1.5 秒超时兜底），使转场捕获到的
    /// 源状态本身就是展开态。锁定只覆盖呈现周期，
    /// 日常滚动的 inline 折叠口径不变。
    @State private var presentationHold = false
    @State private var holdReleaseTask: Task<Void, Never>?
    /// 宽度日志节流：仅宽度变化超过 40pt 时记一条。
    @State private var lastLoggedWidth: CGFloat = -1

    var body: some View {
        if let track = player.currentTrack {
            barContent(track)
        }
    }

    /// inline 判定双信号（#98）：placement 报 inline
    /// 且实测宽度确为并排窄宽时才折叠内容。落位
    /// 瞬间 placement 滞后报 inline、但宽度已是
    /// 全宽 → 按展开态渲染，歌手名与下一首键与
    /// 歌名/封面/播放键同帧在位；真 inline（与
    /// 底栏并排）宽度明显窄于全宽，折叠口径与
    /// #95 键位不变。宽度未测得（首帧）时退回
    /// placement 单信号。
    private var isInline: Bool {
        // 呈现周期内恒展开（#99，见 presentationHold）：
        // 播放页打开与收回落位期间栏体几何恒为全宽
        // 展开态，inline 折叠只发生在日常滚动底栏
        // 收缩时。
        if presentationHold { return false }
        guard placement == .inline else { return false }
        guard measuredWidth > 0 else { return true }
        return measuredWidth < UIScreen.main.bounds.width * 0.66
    }

    /// 迷你栏落位诊断（#99）：只记状态翻转（呈现/收回/
    /// placement/宽度跨档/inline 判定/锁定释放），每条
    /// 带当时 placement+宽度+锁定+判定四元组。若真机
    /// 仍有残余晚出现，日志时间戳能直接定位是哪一环
    /// 滞后（placement 未翻、宽度未更新、还是锁定未
    /// 释放）。类别「迷你栏」，设置-诊断日志可导出。
    private func logBarEvent(_ message: String, detail: String? = nil) {
        // 状态串在当前隔离域内拼好，落盘走 MainActor
        // 任务只捕获 String（同 #98 logSearchParseMiss
        // 口径，避免把非 Sendable 值带进隔离闭包）。
        let state = "placement=\(String(describing: placement)) width=\(Int(measuredWidth)) hold=\(presentationHold) isInline=\(isInline) showing=\(player.showNowPlaying)"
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
                        // 只折叠高度并裁剪，不移除视图。
                        // #99 起折叠不用 opacity：zoom 转场
                        // 会捕获源视图的可动画状态，落位后
                        // 捕获的 opacity=0 能滞后约 0.8 秒
                        // 才换回实时渲染（帧证据见
                        // presentationHold）；frame 折叠+
                        // clipped 没有可被捕获的透明度，
                        // 展开态帧高 14 即同帧可见。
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
        // 实测栏宽驱动 inline 判定（#98 双信号，见
        // isInline）：宽度变化在布局遍内同步更新。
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
        // 呈现周期展开锁定（#99，见 presentationHold）：
        // 呈现开始即锁定，使 zoom 转场捕获的源状态为
        // 展开态；收回后 placement 一更新即释放，
        // 超时 1.5 秒兜底释放（底栏收缩的 inline
        // 折叠随即恢复正常判定）。
        .onChange(of: player.showNowPlaying) { _, show in
            if show {
                holdReleaseTask?.cancel()
                holdReleaseTask = nil
                presentationHold = true
                logBarEvent("播放页呈现·锁定展开态")
            } else {
                logBarEvent("播放页收回·等待 placement 展开")
                holdReleaseTask?.cancel()
                holdReleaseTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(1500))
                    guard !Task.isCancelled, !player.showNowPlaying else { return }
                    if presentationHold {
                        presentationHold = false
                        logBarEvent("展开锁定超时释放")
                    }
                }
            }
        }
        .onChange(of: placement) { _, newPlacement in
            logBarEvent("placement 变化", detail: "placement=\(String(describing: newPlacement))")
            // 收回后 placement 任一变化都说明系统已重新
            // 评估 accessory（转场捕获窗口结束）：释放
            // 锁定，inline 判定恢复双信号。落位常态是
            // 翻到 expanded；若用户落位后立刻滚动使
            // placement 翻 inline，同样释放，避免展开
            // 布局挤在并排窄宽里等超时。
            if !player.showNowPlaying, presentationHold {
                presentationHold = false
                holdReleaseTask?.cancel()
                holdReleaseTask = nil
                logBarEvent("placement 已更新·释放锁定")
            }
        }
        .onChange(of: isInline) { _, inline in
            logBarEvent("inline 判定翻转", detail: "isInline=\(inline)")
        }
        // 栏体在播放页已呈现时才挂载（呈现中途开始
        // 播放）：onChange 不会补发，挂载时同步锁定。
        .onAppear {
            if player.showNowPlaying, !presentationHold {
                presentationHold = true
                logBarEvent("挂载时播放页已呈现·锁定展开态")
            }
        }
        // zoom 源登记在整栏容器上（最外层修饰符）：点按时整条
        // 胶囊形变为全屏播放页，下滑收回时页面收缩回整栏。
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

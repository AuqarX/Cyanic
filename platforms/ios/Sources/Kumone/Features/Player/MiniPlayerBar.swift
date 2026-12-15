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
/// 展开走同层级卡片形变（#105，见 NowPlayingMorph.swift）：
/// 栏体实测 frame 与封面 frame 经回调上报宿主，形变卡片
/// 自栏框长成全屏、封面独立插值；形变期间栏体内容透明
/// 但保持挂载（frame 捕获与落位交换目标），落位帧卡内
/// 栏形态与本栏共用 MiniPlayerBarContent 同一布局，交换
/// 无跳变。点按栏体或上滑展开；横滑切歌与官方迷你栏一致。
///
/// 内容恒定化（#103）：展开全貌元素恒渲染、无 frame 0
/// 折叠通道，落位同帧全貌。收缩态按用户 2026-12-15
/// 18:51 修正规格为封面+歌名+歌手名（两行）+播放键，
/// 下一首键不挂载；下一首键显隐由尺寸档决定属规格本
/// 身，形变内由 inlineAmount 插值呈现（见
/// MiniPlayerBarContent）。
struct MiniPlayerBar: View {
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement
    @EnvironmentObject private var player: PlayerService

    let onExpand: () -> Void
    /// 宿主强制展开布局（#100，#103 后只管尺寸档）：
    /// iPad 侧栏实例容器天然窄（侧栏宽 232），纯
    /// 宽度判定会误入窄态尺寸档（封面 28、小字形）；
    /// 侧栏口径恒展开档（旧 placement 口径下侧栏
    /// placement 为 nil、恒展开）。accessory 实例
    /// 恒 false。内容恒定化后两态元素都在场，本
    /// 标记只影响尺寸档、不影响显隐。
    var forceExpandedLayout: Bool = false
    /// 同层级形变 frame 捕获（#105）：栏体全局 frame 与
    /// 封面全局 frame 变化时上报宿主，作为形变卡片与
    /// 封面插值的起点。侧栏实例不上报（双栏不形变）。
    var onFrameChange: ((CGRect) -> Void)? = nil
    var onCoverFrameChange: ((CGRect) -> Void)? = nil
    /// 形变期间跑马灯冻结（#106）：形变卡片覆盖栏体
    /// 时由宿主置真，落位交换后恢复滚动。
    var morphFrozen = false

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

    /// inline 判定只看容器宽度（#100 定版）：容器宽
    /// 确为并排窄宽时走窄态尺寸档。判定不读
    /// placement 环境、不读任何呈现状态：宽度是布局
    /// 遍内测得的容器提议宽，与环境值翻转时序无关。
    /// #103 内容恒定化后，本判定只管尺寸档，不再
    /// 折叠任何元素。首帧未测得时按展开档渲染，几何
    /// 回调在首个布局遍即给出真值（冷启动与搜索
    /// 武装挂载均为全宽场景，无可见闪烁面）。
    private var isInline: Bool {
        if forceExpandedLayout { return false }
        guard measuredWidth > 0 else { return false }
        return measuredWidth < UIScreen.main.bounds.width * 0.66
    }

    /// 迷你栏落位诊断（#99 起，#105 同层级形变）：
    /// 只记状态翻转（栏体出现/消失、呈现/收回、
    /// placement/容器宽度跨档/inline 判定、形变
    /// frame 捕获），每条带当时 placement+容器宽+
    /// 判定+呈现四元组。类别「迷你栏」，设置-诊断
    /// 日志可导出。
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

    private func barContent(_ track: Track) -> some View {
        MiniPlayerBarContent(
            track: track,
            inlineAmount: isInline ? 1 : 0,
            onExpand: onExpand,
            onCoverFrameChange: onCoverFrameChange,
            morphFrozen: morphFrozen
        )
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
        // 栏体全局 frame 同步上报宿主（#105 形变起点
        // 捕获：形变开始前实测值恒为最新布局帧）。
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .global)
        } action: { frame in
            measuredWidth = frame.width
            onFrameChange?(frame)
            if abs(frame.width - lastLoggedWidth) > 40 {
                lastLoggedWidth = frame.width
                logBarEvent("栏宽变化", detail: "width=\(Int(frame.width))")
            }
        }
        // inline↔expanded 内容切换不走隐式动画（#98）：
        // 系统 accessory 自身的形变动画已足够，内容
        // 必须同帧到位。
        .animation(nil, value: isInline)
        // 呈现/收回事件仅记日志（#105）：收回后四时点
        // 探针覆盖落位交换窗口（交换帧栏体全貌与否
        // 以日志时间戳与真机视频对齐判读）。
        .onChange(of: player.showNowPlaying) { _, show in
            logBarEvent(show ? "播放页呈现" : "播放页收回")
            if !show {
                for (delay, label) in [(0.1, "+0.1s"), (0.3, "+0.3s"), (0.6, "+0.6s"), (1.0, "+1.0s")] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                        logBarEvent("收回探针", detail: label)
                    }
                }
            }
        }
        // placement 仅作对照记录，不参与判定（#100）。
        .onChange(of: placement) { _, newPlacement in
            logBarEvent("placement 变化", detail: "placement=\(String(describing: newPlacement))")
        }
        .onChange(of: isInline) { _, inline in
            logBarEvent("inline 判定翻转", detail: "isInline=\(inline) width=\(Int(measuredWidth))")
        }
        // 实例身份事件（#103）：栏体出现/消失带时间戳
        // 落日志，与收回探针、守卫事件（IOSMainWindow
        // 侧同类日志）对齐，判读落位窗口内是否有
        // 实例重建/容器切换。
        .onAppear {
            logBarEvent("栏体出现")
        }
        .onDisappear {
            logBarEvent("栏体消失")
        }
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

/// 迷你栏内容（真实栏与同层级形变卡片栏形态共用，
/// #105）：布局常量单点定义，落位交换帧两处逐像素
/// 同布局。inlineAmount 驱动尺寸档与下一首键构成：
/// 0=展开全貌（封面 36+歌名/歌手两行+播放+下一首），
/// 1=收缩态（用户 2026-12-15 18:51 修正规格：封面
/// 28+歌名+歌手名两行+播放键，下一首键不挂载）。
/// 歌手名两态恒渲染。真实栏二值传入（容器宽判定）；
/// 形变卡片按进度插值传入，下一首键随卡片增宽在形
/// 变内淡入（非落位后翻转），amount=1 时下一首键不
/// 挂载、与真实 inline 栏逐像素一致。
struct MiniPlayerBarContent: View {
    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
    @EnvironmentObject private var player: PlayerService

    let track: Track
    let inlineAmount: CGFloat
    let onExpand: () -> Void
    var onCoverFrameChange: ((CGRect) -> Void)? = nil
    /// 跑马灯冻结（#106）：形变期间冻结偏移。
    var morphFrozen = false

    private var amt: CGFloat { min(1, max(0, inlineAmount)) }

    /// 封面尺寸随 amount 插值：展开 36、收缩 28。
    private var artworkSize: CGFloat {
        36 - 8 * amt
    }

    /// 命中区两态恒 44（收缩态播放键命中区规格 44）。
    private var buttonHitSize: CGFloat { 44 }

    /// 播放/暂停字形尺寸：恒大于下一首字形（层级差）。
    private var playGlyphSize: CGFloat { 20 }

    private var nextGlyphSize: CGFloat {
        15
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

    var body: some View {
        HStack(spacing: 10 - 2 * amt) {
            Button(action: onExpand) {
                HStack(spacing: 10 - 2 * amt) {
                    CachedAsyncImage(url: track.album.picUrl?.resizedImageURL(128))
                        .frame(width: artworkSize, height: artworkSize)
                        .clipShape(.rect(cornerRadius: 6))
                        // 封面全局 frame 上报（#105 形变封面
                        // 插值起点；形变卡片侧不上报）。
                        .onGeometryChange(for: CGRect.self) { proxy in
                            proxy.frame(in: .global)
                        } action: { frame in
                            onCoverFrameChange?(frame)
                        }

                    VStack(alignment: .leading, spacing: 1) {
                        // 歌名溢出跑马灯（#106）：展开与收缩
                        // 两态均适用，文本列宽按各自布局；
                        // 字号恒定、不截断。
                        LoopMarqueeText(
                            text: track.name,
                            font: amt > 0.5
                                ? .caption.weight(.semibold)
                                : .footnote.weight(.semibold),
                            uiFont: Self.titleUIFont(inline: amt > 0.5),
                            frozen: morphFrozen,
                            resetToken: track.playbackKey
                        )

                        // 歌手名两态恒渲染（用户 2026-12-15
                        // 18:51 修正规格：收缩态为封面+歌
                        // 名+歌手名两行+播放键），溢出跑
                        // 马灯；帧高恒 14。
                        LoopMarqueeText(
                            text: track.artistNames,
                            font: .caption2,
                            uiFont: Self.artistUIFont,
                            color: .secondary,
                            frozen: morphFrozen,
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

            transportButtons
        }
        // #91 左组（封面+歌名/歌手）整体右移：左内边距加大，
        // 右端按钮内边距与安全区口径不变。内边距随
        // amount 插值（展开 17/8、收缩 12/4）。
        .padding(.leading, 17 - 5 * amt)
        .padding(.trailing, 12)
        .padding(.vertical, 8 - 4 * amt)
        .frame(maxWidth: .infinity)
    }

    /// 播放/下一首键组：展开态播放字形在命中框内右对齐、
    /// 下一首键占右端；收缩态只有播放键（右内边距常
    /// 规位置、命中区 44、字形居中），下一首键不挂载
    /// （用户 18:51 规格）。形变中下一首键随 amount
    /// 增宽淡入/淡出。缓冲转圈与播放字形同对齐，状
    /// 态切换不跳位。
    private var transportButtons: some View {
        HStack(spacing: 4 * (1 - amt)) {
            if player.isBuffering {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: buttonHitSize, height: buttonHitSize, alignment: amt > 0.5 ? .center : .trailing)
            } else {
                playPauseButton
            }

            if amt < 1 {
                nextButton
                    .frame(width: buttonHitSize * (1 - amt))
                    .clipped()
                    .opacity(Double(1 - amt))
            }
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
                .frame(width: buttonHitSize, height: buttonHitSize, alignment: amt > 0.5 ? .center : .trailing)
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
}

#endif

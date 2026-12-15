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
/// 展开走系统 zoom 封面源形变（#101，MeloX 同款）：
/// matchedTransitionSource 只登记在封面视图上，播放页
/// 以 navigationTransition(.zoom) 承接（见
/// IOSMainWindow.zoomNowPlayingRoot）。栏体其余内容
/// （歌名/歌手名/键组/玻璃）不进转场快照、全程活
/// 渲染，落位同帧全对比度。点按栏体或上滑展开；
/// 横滑切歌与官方迷你栏一致。
///
/// 落位晚出现收尾（#101–#103）：#101 改封面源后
/// 残余淡入仍在，#102 定论为播放页玻璃形变层
/// 收回时涨满成半透明霜卡洗淡低对比元素，修
/// backdrop 后歌手名落位同帧全对比度（#102
/// 真机量测）；下一首键仍落位半亮、+0.9s 单步
/// 跳满。#103 按 Beans 路子做内容恒定化：歌手名
/// 与下一首键取消 frame 0 折叠（折叠修饰链是
/// 下一首键唯一与歌手名不同的通道），两态恒
/// 渲染、窄态靠截断挤压；容器宽判定只剩尺寸
/// 档用途。挂载守卫到期不再无条件翻状态（见
/// IOSMainWindow），收回全程同一实例同一容器。
struct MiniPlayerBar: View {
    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement
    @EnvironmentObject private var player: PlayerService

    let transitionID: String
    let transitionNamespace: Namespace.ID
    let onExpand: () -> Void
    /// 宿主强制展开布局（#100，#103 后只管尺寸档）：
    /// iPad 侧栏实例容器天然窄（侧栏宽 232），纯
    /// 宽度判定会误入窄态尺寸档（封面 28、小字形）；
    /// 侧栏口径恒展开档（旧 placement 口径下侧栏
    /// placement 为 nil、恒展开）。accessory 实例
    /// 恒 false。内容恒定化后两态元素都在场，本
    /// 标记只影响尺寸档、不影响显隐。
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

    /// inline 判定只看容器宽度（#100 定版）：容器宽
    /// 确为并排窄宽时走窄态尺寸档。判定不读
    /// placement 环境、不读任何呈现状态：宽度是布局
    /// 遍内测得的容器提议宽，与环境值翻转时序无关
    /// （#99 日志：placement 落位后约 0.7 秒才翻
    /// expanded）。#103 内容恒定化后，本判定只管
    /// 尺寸档（封面 28/36、字形与命中框大小、标题
    /// 字号、内边距与间距），不再折叠任何元素：
    /// 歌手名与下一首键两态恒渲染，窄态靠文本
    /// 截断挤压。首帧未测得时按展开档渲染，几何
    /// 回调在首个布局遍即给出真值（冷启动与搜索
    /// 武装挂载均为全宽场景，无可见闪烁面）。
    private var isInline: Bool {
        if forceExpandedLayout { return false }
        guard measuredWidth > 0 else { return false }
        return measuredWidth < UIScreen.main.bounds.width * 0.66
    }

    /// 迷你栏落位诊断（#99 起，#101 补封面源登记）：
    /// 只记状态翻转（封面形变源就绪/呈现/收回/
    /// placement/容器宽度跨档/inline 判定），每条带
    /// 当时 placement+容器宽+判定+呈现四元组。判定
    /// 只依容器宽（见 isInline），placement 仅作
    /// 对照记录。若真机仍有残余晚出现，日志能区分
    /// 是源登记缺失、容器宽信号异常还是转场本身。
    /// 类别「迷你栏」，设置-诊断日志可导出。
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
                        // zoom 形变源只登记封面（#101，MeloX
                        // MiniPlayerView 同款接法）：系统以此
                        // 封面帧为形变原点展开/收回播放页，
                        // 栏体其余内容不进转场快照、全程活
                        // 渲染，落位同帧全对比度。形变期间
                        // 系统接管源封面（源视图由系统隐藏、
                        // 快照在飞），栏内封面位不双显；
                        // inline 28 / expanded 36 两档源帧
                        // 系统均按当前帧形变。命名空间与
                        // ID 由 IOSMainWindow 注入，与播放页
                        // 目标 navigationTransition(.zoom)
                        // 共用同一实例（见 zoomNowPlayingRoot）。
                        .matchedTransitionSource(
                            id: transitionID,
                            in: transitionNamespace
                        )
                        .onAppear {
                            logBarEvent("封面形变源就绪", detail: "artwork=\(Int(artworkSize))")
                        }

                    VStack(alignment: .leading, spacing: 1) {
                        Text(track.name)
                            .font(isInline
                                  ? .caption.weight(.semibold)
                                  : .footnote.weight(.semibold))
                            .lineLimit(1)

                        // 歌手名恒渲染（#103 内容恒定化，
                        // Beans 同款）：inline 窄态不折叠
                        // 高度，靠 lineLimit 截断挤压，
                        // 帧高恒 14。折叠通道（frame 0+
                        // clipped）是落位晚出现的使能条件
                        // ——任何容器/实例时滞只显形在被
                        // 折叠元素上（#97–#102 五轮证据），
                        // 恒定化后无折叠可滞后。
                        Text(track.artistNames)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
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
        // 收回后加四时点探针（#102）：+0.1/+0.3/+0.6/
        // +1.0 秒各记一条 width/placement/isInline/
        // showing（状态串自带），覆盖落位淡入窗口，
        // 区分容器细粒度变化与转场本身；中途再次呈现
        // 则探针状态串 showing=true 自明，不中断记录。
        .onChange(of: player.showNowPlaying) { _, show in
            logBarEvent(show ? "播放页呈现" : "播放页收回")
            if !show {
                // 与 barSwipeGesture 相同的 asyncAfter 写法
                // （主队列、捕获视图值读活状态），不新增
                // Task 捕获面。
                for (delay, label) in [(0.1, "+0.1s"), (0.3, "+0.3s"), (0.6, "+0.6s"), (1.0, "+1.0s")] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                        logBarEvent("收回探针", detail: label)
                    }
                }
            }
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
        // zoom 形变源已改登记在封面视图上（#101，见上方
        // 封面处）：栏体容器不再作转场源，栏体内容全程
        // 活渲染、不进快照，落位同帧全对比度。
    }

    /// 播放/下一首键组：展开态播放字形在命中框内右对齐；
    /// inline 态（与底栏并排）字形居中、命中框 36，
    /// 下一首键恒在场占右端（#103 恒定化），播放键
    /// 不贴右边缘（#95 键位意图由下一首键在场自然
    /// 达成）。组内间距收紧，视觉间距约 18pt（#94 前
    /// 居中字形间距约 36pt 显得空）；命中框 44
    /// （inline 36），播放字形恒大于下一首。缓冲转圈
    /// 与播放字形同右对齐，状态切换不跳位。
    private var transportButtons: some View {
        HStack(spacing: 4) {
            if player.isBuffering {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: buttonHitSize, height: buttonHitSize, alignment: isInline ? .center : .trailing)
            } else {
                playPauseButton
            }

            // 下一首键恒渲染（#103 内容恒定化，同歌手名
            // 口径）：inline 窄态不折叠宽度、不禁用，
            // 与 Apple Music 并排态含下一首键一致。
            // #102 量测：下一首键落位亮度仅平台值一半、
            // +0.9s 单步跳满——折叠修饰链（frame 0+
            // clipped+disabled）是其唯一与歌手名不同
            // 的通道，恒定化整体摘除。
            nextButton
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

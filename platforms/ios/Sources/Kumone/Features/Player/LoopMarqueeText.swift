import SwiftUI

/// 播放页形变冻结标记：形变进度非 0/1 时为真，跑马灯
/// 冻结偏移、落位后恢复（#106）。由 NowPlayingView 按
/// morphProgress 注入；迷你栏侧经参数传入同一口径。
private struct NowPlayingMorphFrozenKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var nowPlayingMorphFrozen: Bool {
        get { self[NowPlayingMorphFrozenKey.self] }
        set { self[NowPlayingMorphFrozenKey.self] = newValue }
    }
}

/// 长文本跑马灯（#106，用户 2026-12-15 视频规格）：
/// 文本溢出容器时先静止停留约 3 秒（右端渐隐），然后
/// 匀速向左滚动（约 30pt/s），滚出后留约 40pt 间隔
/// 从右端续入、循环往复；滚动中左右两端均有约 12pt
/// 渐隐遮罩。短文本不滚动、静态显示。字号恒定（不缩
/// 字号、不省略号截断）；Reduce Motion 开启时静态尾部
/// 截断（无障碍回退）。切歌（resetToken/text 变化）重
/// 置到静止起点；frozen 时冻结偏移（形变期间），解除
/// 后自冻结处恢复。
struct LoopMarqueeText: View {
    let text: String
    let font: Font
    let uiFont: PlatformFont
    var color: Color = .primary
    var centered = false
    var frozen = false
    var resetToken: String? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    /// 已流逝的活跃时长（冻结时累积定格）。
    @State private var elapsedBase: TimeInterval = 0
    /// 本轮活跃计时的锚点。
    @State private var anchorDate = Date()

    private static let dwellDuration: TimeInterval = 3
    private static let scrollSpeed: CGFloat = 30
    private static let loopGap: CGFloat = 40
    private static let edgeFade: CGFloat = 12

    var body: some View {
        GeometryReader { geo in
            content(width: max(geo.size.width, 1))
        }
        .frame(maxWidth: .infinity)
        .frame(height: ceil(uiFont.lineHeight))
        .onAppear {
            elapsedBase = 0
            anchorDate = Date()
        }
        .onChange(of: text) { _, _ in resetClock() }
        .onChange(of: resetToken) { _, _ in resetClock() }
        .onChange(of: frozen) { _, isFrozen in
            if isFrozen {
                elapsedBase += Date().timeIntervalSince(anchorDate)
            } else {
                anchorDate = Date()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            // 退后台定格、回前台自定格处恢复，避免相位跳变。
            if phase != .active {
                if !frozen {
                    elapsedBase += Date().timeIntervalSince(anchorDate)
                }
            } else if !frozen {
                anchorDate = Date()
            }
        }
    }

    private func resetClock() {
        elapsedBase = 0
        anchorDate = Date()
    }

    @ViewBuilder
    private func content(width: CGFloat) -> some View {
        let needed = Self.measuredWidth(text, font: uiFont)
        if needed <= width {
            Text(text)
                .font(font)
                .foregroundStyle(color)
                .lineLimit(1)
                .frame(width: width, alignment: centered ? .center : .leading)
        } else if reduceMotion {
            Text(text)
                .font(font)
                .foregroundStyle(color)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(width: width, alignment: centered ? .center : .leading)
        } else {
            TimelineView(
                .animation(paused: frozen || scenePhase != .active)
            ) { timeline in
                let elapsed = elapsedBase
                    + (frozen ? 0 : timeline.date.timeIntervalSince(anchorDate))
                let scrollDistance = needed + Self.loopGap
                let cycle = Self.dwellDuration
                    + Double(scrollDistance / Self.scrollSpeed)
                let phase = max(0, elapsed)
                    .truncatingRemainder(dividingBy: cycle)
                let offset: CGFloat = phase < Self.dwellDuration
                    ? 0
                    : CGFloat(phase - Self.dwellDuration) * Self.scrollSpeed
                let fadeFraction = min(Self.edgeFade / width, 0.25)
                let leadingFades = offset > 0.5
                let rightEdgeContent = offset + width
                let trailingFades = !(rightEdgeContent >= needed
                    && offset <= needed + Self.loopGap - width)

                ZStack(alignment: .leading) {
                    marqueeCopy(needed: needed)
                        .offset(x: -offset)
                    marqueeCopy(needed: needed)
                        .offset(x: -offset + scrollDistance)
                        .accessibilityHidden(true)
                }
                .frame(width: width, alignment: .leading)
                .clipped()
                .mask {
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0),
                            .init(color: .black, location: leadingFades ? fadeFraction : 0),
                            .init(color: .black, location: trailingFades ? 1 - fadeFraction : 1),
                            .init(color: .clear, location: 1)
                        ],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                }
            }
        }
    }

    private func marqueeCopy(needed: CGFloat) -> some View {
        Text(text)
            .font(font)
            .foregroundStyle(color)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .frame(width: needed, alignment: .leading)
    }

    private static func measuredWidth(_ text: String, font: PlatformFont) -> CGFloat {
        max(ceil((text as NSString).size(withAttributes: [.font: font]).width), 1)
    }
}

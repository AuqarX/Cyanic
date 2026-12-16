import SwiftUI
#if os(iOS)
import UIKit
#endif

#if os(iOS)
/// 灵动岛播放进度环（QQ 音乐同款，#123）：应用内顶部正中椭圆环，
/// 环内放 Cyanic 图标 +「Cyanic」文字，环的描边弧线表示当前歌曲
/// 播放进度（已播段绿色、未播段浅灰，弧线自顶部正中顺时针推进）。
/// 真机上灵动岛正好盖住环内文字、只露出岛外一圈进度线——预期
/// 效果，文字仍绘制（截图与无岛设备可见）。纯应用内绘制，不改
/// ActivityKit / 锁屏歌词 Live Activity 逻辑。

/// 环的几何：按设备安全区与屏幕尺寸推导灵动岛位置与大小。
/// 灵动岛机型（safeAreaInsets.top ≈ 59）岛居中、126×37pt、顶距
/// 约 11pt（iPhone 14 Pro–16 Pro Max 同一档位）；环比岛大一圈使
/// 弧线完整露在岛外。无岛设备退化为安全区内居中胶囊。横屏返回
/// nil（岛在侧边，隐藏更稳妥）。
struct DynamicIslandRingLayout: Equatable {
    var size: CGSize
    /// 环中心距屏幕顶的距离（pt）。
    var centerY: CGFloat
    var isIslandMode: Bool

    static func resolve(safeAreaTop: CGFloat,
                        screenSize: CGSize,
                        isPhone: Bool) -> DynamicIslandRingLayout? {
        // 横屏隐藏（含 iPad 横屏双栏）。
        guard screenSize.width <= screenSize.height else { return nil }

        // 灵动岛判定：DI 机型 safeAreaInsets.top ≈ 59，刘海机型
        // 47–50，无刘海更小，54 为分界。
        if isPhone, safeAreaTop >= 54 {
            // Display Zoom 下逻辑点密度变化、岛在点坐标下等比
            // 放大，safeAreaTop 同比放大：以 safeAreaTop/59 缩放
            // 岛尺寸与顶距，环随之等比放大、仍完整包住岛。
            let scale = safeAreaTop / 59
            let islandWidth: CGFloat = 126 * scale
            let islandHeight: CGFloat = 37 * scale
            let islandTop: CGFloat = 11 * scale
            // 环宽 = 岛宽 + 8×scale（两侧各 4pt 间隙，线宽 2.5
            // 时线内缘距岛边 2.75pt）；环高 = 岛高 + 7×scale；
            // 环中心比岛中心低 1.5×scale（对照 QQ 参考图：下缘
            // 间隙大于上缘）。16 Pro Max 标准模式实测落位：环顶
            // 9pt（线 7.75–10.25，岛顶 11，完整露出）、环底
            // 53pt（岛底 48，间隙 5pt）、两侧间隙各 4pt，圆角
            // 处间隙约 3.5–4pt。
            let ringSize = CGSize(width: islandWidth + 8 * scale,
                                  height: islandHeight + 7 * scale)
            let centerY = islandTop + islandHeight / 2 + 1.5 * scale
            return DynamicIslandRingLayout(size: ringSize,
                                           centerY: centerY,
                                           isIslandMode: true)
        }

        // 无灵动岛：安全区内居中胶囊，图标+名字+进度环全可见。
        let capsuleSize = CGSize(width: 106, height: 34)
        let centerY = safeAreaTop + 4 + capsuleSize.height / 2
        return DynamicIslandRingLayout(size: capsuleSize,
                                       centerY: centerY,
                                       isIslandMode: false)
    }
}

/// 自顶部正中起、顺时针推进的胶囊周长进度路径。参数化逐点构造，
/// 不依赖 Capsule trim 的起始点约定；fraction 可动画插值。
struct CapsuleProgressShape: Shape {
    var fraction: Double

    var animatableData: Double {
        get { fraction }
        set { fraction = newValue }
    }

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let clamped = min(max(fraction, 0), 1)
        guard clamped > 0 else { return path }

        // 防御退化 rect（宽<高时按宽钳半径、纵向居中，现用
        // 尺寸恒宽>高、此分支不可达）。
        let radius = min(rect.width, rect.height) / 2
        guard radius > 0 else { return path }
        let rect = CGRect(x: rect.minX, y: rect.midY - radius,
                          width: rect.width, height: radius * 2)
        let straight = max(rect.width - rect.height, 0)
        let perimeter = straight * 2 + CGFloat.pi * rect.height
        let target = CGFloat(clamped) * perimeter
        let steps = 180
        let stepLength = perimeter / CGFloat(steps)

        path.move(to: point(at: 0, in: rect, radius: radius, straight: straight))
        var distance = stepLength
        while distance < target {
            path.addLine(to: point(at: distance, in: rect,
                                   radius: radius, straight: straight))
            distance += stepLength
        }
        path.addLine(to: point(at: target, in: rect,
                               radius: radius, straight: straight))
        if clamped >= 1 { path.closeSubpath() }
        return path
    }

    /// 周长上距起点（顶部正中）顺时针 distance 处的点。分段：
    /// 顶部直边右半 → 右半圆 → 底部直边 → 左半圆 → 顶部直边左半。
    private func point(at distance: CGFloat,
                       in rect: CGRect,
                       radius: CGFloat,
                       straight: CGFloat) -> CGPoint {
        let topStraightHalf = straight / 2
        let semicircle = CGFloat.pi * radius

        if distance < topStraightHalf {
            return CGPoint(x: rect.midX + distance, y: rect.minY)
        }
        if distance < topStraightHalf + semicircle {
            let angle = -CGFloat.pi / 2 + (distance - topStraightHalf) / radius
            let centerX = rect.maxX - radius
            return CGPoint(x: centerX + radius * cos(angle),
                           y: rect.midY + radius * sin(angle))
        }
        if distance < topStraightHalf + semicircle + straight {
            let along = distance - topStraightHalf - semicircle
            return CGPoint(x: rect.maxX - radius - along, y: rect.maxY)
        }
        if distance < topStraightHalf + semicircle * 2 + straight {
            let angle = CGFloat.pi / 2
                + (distance - topStraightHalf - semicircle - straight) / radius
            let centerX = rect.minX + radius
            return CGPoint(x: centerX + radius * cos(angle),
                           y: rect.midY + radius * sin(angle))
        }
        let along = distance - topStraightHalf - semicircle * 2 - straight
        return CGPoint(x: rect.minX + radius + along, y: rect.minY)
    }
}

struct DynamicIslandProgressRing: View {
    let layout: DynamicIslandRingLayout
    let duration: TimeInterval

    /// 只观察高频时钟（#120 隔离口径）：tick 只重绘本小子树，
    /// 不牵连整页。时长由父层以值传入，曲目变化时随父层更新。
    @ObservedObject private var clock = PlayerService.shared.clock
    @Environment(\.colorScheme) private var colorScheme

    private var fraction: Double {
        guard duration > 0 else { return 0 }
        return min(max(clock.progress / duration, 0), 1)
    }

    /// 已播弧线绿：QQ 参考图实测中位 RGB(4,204,114)。
    private var progressColor: Color {
        Color(red: 4 / 255, green: 204 / 255, blue: 114 / 255)
    }

    /// 未播段：浅色模式取参考图实测 #C8C8CA，深色模式用低透明白。
    private var trackColor: Color {
        colorScheme == .dark
            ? Color.white.opacity(0.28)
            : Color(red: 200 / 255, green: 200 / 255, blue: 202 / 255)
    }

    var body: some View {
        ZStack {
            if !layout.isIslandMode {
                // 无岛设备胶囊压在内容之上，加一层材质保证可读性；
                // 灵动岛模式与 QQ 一致不加底（岛外只见弧线）。
                Capsule().fill(.ultraThinMaterial)
            }
            Capsule()
                .stroke(trackColor, lineWidth: 2.5)
            CapsuleProgressShape(fraction: fraction)
                .stroke(progressColor,
                        style: StrokeStyle(lineWidth: 2.5, lineCap: .butt))
                .animation(.linear(duration: 0.12), value: fraction)
            HStack(spacing: 5) {
                icon
                Text("Cyanic")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary)
            }
        }
        .frame(width: layout.size.width, height: layout.size.height)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// 环内图标与设置页头同源（SettingsHeaderIcon 深浅两版）。
    @ViewBuilder
    private var icon: some View {
        if let image = SettingsHeaderIcon.image(for: colorScheme) {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: 18, height: 18)
                .clipShape(RoundedRectangle(cornerRadius: 4.5, style: .continuous))
        } else {
            Image(systemName: "music.note")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(.primary)
                .frame(width: 18, height: 18)
        }
    }
}
#endif

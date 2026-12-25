import SwiftUI
#if os(iOS)
import UIKit
#endif

#if os(iOS)
/// 灵动岛播放进度环（QQ 音乐同款，#123）：应用内顶部正中椭圆环，
/// 环内放 Cyanic 图标 +「Cyanic」文字，环的描边弧线表示当前歌曲
/// 播放进度（已播段蓝色、未播段浅灰，弧线自顶部正中顺时针推进）。
/// 真机上灵动岛正好盖住环内文字、只露出岛外一圈进度线——预期
/// 效果，文字仍绘制（截图与无岛 iPhone 可见）。纯应用内绘制，不改
/// ActivityKit / 锁屏歌词 Live Activity 逻辑。

/// 环的几何：按设备安全区与屏幕像素密度推导灵动岛位置与大小。
/// 灵动岛机型（safeAreaInsets.top 59–62）岛居中、126×37pt、顶距
/// 约 11pt（iPhone 14 Pro–16 Pro Max 同一档位）；环比岛大一圈使
/// 弧线完整露在岛外。无岛 iPhone 退化为安全区内居中胶囊。iPad
/// （非 phone idiom）无灵动岛、整环不渲染返回 nil；横屏同样返回
/// nil（岛在侧边，隐藏更稳妥）。
struct DynamicIslandRingLayout: Equatable {
    /// 环的外尺寸（描边外缘，pt）。描边以线宽/2 内缩绘制，
    /// 外缘与此尺寸严格一致。
    var size: CGSize
    /// 环中心距屏幕顶的距离（pt）。
    var centerY: CGFloat
    /// 环中心相对屏幕水平中线的偏移（pt）。
    var centerXOffset: CGFloat = 0
    var lineWidth: CGFloat
    var isIslandMode: Bool

    static func resolve(safeAreaTop: CGFloat,
                        screenSize: CGSize,
                        pixelScale: CGFloat,
                        nativeWidth: CGFloat,
                        isPhone: Bool,
                        customEnabled: Bool = false,
                        customWidth: CGFloat = 129,
                        customHeight: CGFloat = 41,
                        customLineWidth: CGFloat = 2.5,
                        offsetX: CGFloat = 0,
                        offsetY: CGFloat = 0) -> DynamicIslandRingLayout? {
        // iPad（非 phone idiom）无灵动岛，退化胶囊也不显示，
        // 整环不渲染（调用方以 userInterfaceIdiom == .phone
        // 传 isPhone，见 IOSMainWindow.dynamicIslandRing）。
        guard isPhone else { return nil }
        // 横屏隐藏（岛在侧边）。
        guard screenSize.width <= screenSize.height else { return nil }

        // Display Zoom 缩放：岛的物理像素尺寸恒定，放大显示
        // 只改变每 pt 的像素数。zoomScale = 当前逻辑宽×像素
        // 密度/物理像素宽，标准显示恒为 1（16 Pro Max：
        // 440×3/1320=1），放大显示 <1，几何量乘它后像素
        // 尺寸不变、仍与岛同比例。#124 曾用 safeAreaTop/59
        // 推缩放，但 16 Pro Max 的 safeAreaTop=62（非 59），
        // 标准显示下误放大 62/59≈1.0508 倍，真机量测环
        // 135.3×43.3pt（规格 129×41），#125 改此推导。
        let zoomScale: CGFloat = (nativeWidth > 0 && pixelScale > 0)
            ? screenSize.width * pixelScale / nativeWidth
            : 1

        // 灵动岛判定：DI 机型 safeAreaInsets.top 59–62（14/15
        // 系 59、16 系 62），刘海机型 47–50，无刘海更小，
        // 54 为分界。
        if safeAreaTop >= 54 {
            // 几何严格按 QQ 参考图量测（#124 复量，1320×2868
            // @3x、屏宽 440pt）：环外框 129.3×41.0pt、左
            // 155.3pt、顶 11.7pt、底 52.3pt、中心距顶
            // 32.0pt、线宽约 2.5pt。代码取整对齐：外宽
            // 129pt、外高 41pt、顶距 11.5pt（中心 = 11.5 +
            // 41/2 = 32.0pt，与量测一致）、线宽 2.5pt。岛
            // 126×37、顶距 11、底 48、水平居中（左 157pt）：
            // 环顶 11.5 比岛顶低 0.5pt，顶直段与上弧落在
            // 岛轮廓内被岛遮挡（与 QQ 同几何同效果，进度
            // 自右侧中段起显形）；两侧描边外缘距岛边
            // 1.5pt、可见线宽约 1.5pt；环底 52.5 对岛底
            // 48，底部间隙 4.5pt、描边完整露出。
            // 全部几何量乘 zoomScale（见上）：标准显示
            // zoomScale=1，渲染值即规格值 129×41/中心 32/
            // 线宽 2.5；放大显示下像素尺寸不变、与岛同比例。
            // #123 的 134×44（岛+8/+7）且描边居中外扩 2.5pt，
            // 真机实测约 143×49pt；#124 收紧到 129×41 但
            // 缩放误用 safeAreaTop/59，16 Pro Max 上仍放大
            // 1.0508 倍（实测 135.3×43.3pt），#125 修正。
            let baseSize = customEnabled
                ? CGSize(width: customWidth * zoomScale, height: customHeight * zoomScale)
                : CGSize(width: 129 * zoomScale, height: 41 * zoomScale)
            let baseCenterY = 32 * zoomScale
            let resolvedCenterY = baseCenterY + (customEnabled ? offsetY * zoomScale : 0)
            let resolvedLineWidth = (customEnabled ? customLineWidth : 2.5) * zoomScale
            return DynamicIslandRingLayout(size: baseSize,
                                           centerY: resolvedCenterY,
                                           centerXOffset: customEnabled ? offsetX * zoomScale : 0,
                                           lineWidth: resolvedLineWidth,
                                           isIslandMode: true)
        }

        // 无灵动岛 iPhone：安全区内居中胶囊，图标+名字+进度环全
        // 可见；宽高比与图二一致（129:41≈3.15，宽 110
        // 对应高 110×41/129≈35）。尺寸同乘 zoomScale，
        // 放大显示下与岛模式同比例（标准显示为 1、不变）。
        let capsuleSize = customEnabled
            ? CGSize(width: customWidth * zoomScale, height: customHeight * zoomScale)
            : CGSize(width: 110 * zoomScale, height: 35 * zoomScale)
        let baseCenterY = safeAreaTop + 4 + capsuleSize.height / 2
        let resolvedCenterY = baseCenterY + (customEnabled ? offsetY * zoomScale : 0)
        let resolvedLineWidth = (customEnabled ? customLineWidth : 2.5) * zoomScale
        return DynamicIslandRingLayout(size: capsuleSize,
                                       centerY: resolvedCenterY,
                                       centerXOffset: customEnabled ? offsetX * zoomScale : 0,
                                       lineWidth: resolvedLineWidth,
                                       isIslandMode: false)
    }
}

/// 自顶部正中起、顺时针推进的胶囊周长进度路径。参数化逐点构造，
/// 不依赖 Capsule trim 的起始点约定；fraction 可动画插值。
struct CapsuleProgressShape: Shape {
    var fraction: Double
    /// 描边线宽：路径以线宽/2 内缩，使描边外缘与 frame
    /// 严格一致（#124 外尺寸口径，描边不外扩）。
    var lineWidth: CGFloat = 2.5

    var animatableData: Double {
        get { fraction }
        set { fraction = newValue }
    }

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let clamped = min(max(fraction, 0), 1)
        guard clamped > 0 else { return path }

        let insetRect = rect.insetBy(dx: lineWidth / 2, dy: lineWidth / 2)

        // 防御退化 rect（宽<高时按宽钳半径、纵向居中，现用
        // 尺寸恒宽>高、此分支不可达）。
        let radius = min(insetRect.width, insetRect.height) / 2
        guard radius > 0 else { return path }
        let pathRect = CGRect(x: insetRect.minX, y: insetRect.midY - radius,
                              width: insetRect.width, height: radius * 2)
        let straight = max(pathRect.width - pathRect.height, 0)
        let perimeter = straight * 2 + CGFloat.pi * pathRect.height
        let target = CGFloat(clamped) * perimeter
        let steps = 180
        let stepLength = perimeter / CGFloat(steps)

        path.move(to: point(at: 0, in: pathRect, radius: radius, straight: straight))
        var distance = stepLength
        while distance < target {
            path.addLine(to: point(at: distance, in: pathRect,
                                   radius: radius, straight: straight))
            distance += stepLength
        }
        path.addLine(to: point(at: target, in: pathRect,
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

    /// 只观察高频时钟（#120 隔离口径）：fix227-C ⑦ 后
    /// 环面以 TimelineView 读外推时钟逐帧呈现（clock
    /// 仅供 isPlaying 显隐镜像），2Hz 发布不再决定
    /// 环面平滑度。时长由父层以值传入，曲目变化时
    /// 随父层更新。
    @State private var clock = PlayerService.shared.clock
    @Environment(\.colorScheme) private var colorScheme

    private func fraction(at date: Date) -> Double {
        guard duration > 0 else { return 0 }
        let value = PlayerService.shared.estimatedPlaybackTime(at: date)
        return min(max(value / duration, 0), 1)
    }

    /// 已播弧线蓝（#124 用户定版）：与底栏选中 tab 同一
    /// 来源——TabView 的 .tint(.blue)（IOSMainWindow），
    /// 系统蓝，不另调色。
    private var progressColor: Color {
        .blue
    }

    /// 未播段：浅色模式取参考图实测 #C8C8CA，深色模式用低透明白。
    private var trackColor: Color {
        colorScheme == .dark
            ? Color.white.opacity(0.28)
            : Color(red: 200 / 255, green: 200 / 255, blue: 202 / 255)
    }

    var body: some View {
        // 只在歌曲正在播放时显示（用户 2026-12-17 定版）：
        // 暂停、停止、无歌时隐藏，恢复播放再出现。状态取
        // clock 的窄口径镜像，与播放状态切换同帧翻转；
        // 缓冲卡住期间 isPlaying 保持 true，环保持显示、
        // 进度停住。淡入淡出沿用播放页两端既有的 0.25s
        // easeInOut，不硬切、不新加动画样式。
        Group {
            if clock.isPlaying {
                // fix227-C ⑦ 外推驱动：读外推值画弧；
                // 受限态（温控/低电量/省电）降至 12Hz。
                let interval = PowerConstraintPolicy.isConstrainedNow ? (0.85 / 12.0) : (0.85 / 30.0)
                TimelineView(.animation(minimumInterval: interval, paused: !clock.isPlaying)) { context in
                    ZStack {
                        if !layout.isIslandMode {
                            // 无岛设备胶囊压在内容之上，加一层材质保证可读性；
                            // 灵动岛模式与 QQ 一致不加底（岛外只见弧线）。
                            Capsule().fill(Theme.Glass.staticMaterial)
                        }
                        Capsule()
                            .strokeBorder(trackColor, lineWidth: layout.lineWidth)
                        CapsuleProgressShape(
                            fraction: fraction(at: context.date),
                            lineWidth: layout.lineWidth)
                            .stroke(progressColor,
                                    style: StrokeStyle(lineWidth: layout.lineWidth, lineCap: .butt))
                        HStack(spacing: Theme.Spacing.sm) {
                            icon
                            Text("Cyanic")
                                .font(AppFont.font(size: 13, weight: .semibold))
                                .foregroundStyle(.primary)
                        }
                    }
                }
                .frame(width: layout.size.width, height: layout.size.height)
                .transition(.opacity)
            }
        }
        .animation(Theme.Animation.standard, value: clock.isPlaying)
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
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.badge, style: .continuous))
        } else {
            Image(systemName: "music.note")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(.primary)
                .frame(width: 18, height: 18)
        }
    }
}
#endif

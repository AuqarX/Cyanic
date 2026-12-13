import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// 平台线条图标：网易云 / QQ / 酷狗 / 汽水各一枚简约线条标，
/// SwiftUI Shape 矢量绘制（不新增图片资源），24 网格统一
/// 线宽（尺寸的 8.2%）、圆角端点与连接、单色。
///
/// 颜色不写死：描边与填充都走前景色语义（foregroundStyle），
/// 深色场景下为白、浅色场景下为黑，菜单内跟随系统菜单前景色；
/// 需要固定颜色的场景（封面角标、选中胶囊等）由调用处
/// 显式设置 foregroundStyle。平台切换按钮本体与菜单内各行
/// 共用同一套图标，切平台后按钮图标随之更新。
struct PlatformGlyph: View {
    let platform: LXCatalogPlatform
    /// 图标边长（pt）。菜单小图标与按钮图标两档由调用处传入，
    /// 线宽随尺寸等比缩放，档位之间风格一致。
    var size: CGFloat = 20

    var body: some View {
        Group {
            switch platform {
            case .aggregate:
                // 聚合不是真实平台品牌，保持原有系统图标。
                Image(systemName: "square.stack.3d.up.fill")
                    .resizable()
                    .scaledToFit()
                    .frame(width: size, height: size)
                    .foregroundStyle(Theme.accent)
            default:
                ZStack {
                    PlatformLineShape(platform: platform)
                        .stroke(style: StrokeStyle(
                            lineWidth: size * 0.082,
                            lineCap: .round,
                            lineJoin: .round
                        ))
                    PlatformLineDotsShape(platform: platform)
                        .fill()
                }
                .frame(width: size, height: size)
            }
        }
        .accessibilityHidden(true)
    }
}

/// 未登录 / 头像加载中时替代平台头像的占位：浅色圆底 +
/// 居中线条图标，按前景色渲染（深色模式白、浅色模式黑）。
struct PlatformMarkPlaceholder: View {
    let platform: LXCatalogPlatform
    let size: CGFloat

    var body: some View {
        ZStack {
            Circle().fill(Color.secondary.opacity(0.14))
            PlatformGlyph(platform: platform, size: size * 0.58)
                .foregroundStyle(.primary)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

extension LXCatalogPlatform {
    /// 平台切换入口：汇总不是真实平台，其余（含汽水）都可以选择。
    static var switcherCases: [LXCatalogPlatform] {
        catalogueCases.filter { $0 != .aggregate }
    }
}

// MARK: - Line shapes (24 grid)

/// 24 网格到实际矩形的等比映射（居中，短边为准）。
private struct PlatformLineGrid {
    let scale: CGFloat
    let originX: CGFloat
    let originY: CGFloat

    init(rect: CGRect) {
        scale = min(rect.width, rect.height) / 24
        originX = rect.minX + (rect.width - 24 * scale) / 2
        originY = rect.minY + (rect.height - 24 * scale) / 2
    }

    func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
        CGPoint(x: originX + x * scale, y: originY + y * scale)
    }

    func circle(cx: CGFloat, cy: CGFloat, r: CGFloat) -> Path {
        Path(ellipseIn: CGRect(
            x: originX + (cx - r) * scale,
            y: originY + (cy - r) * scale,
            width: 2 * r * scale,
            height: 2 * r * scale
        ))
    }

    func roundedRect(x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat, r: CGFloat) -> Path {
        Path(roundedRect: CGRect(
            x: originX + x * scale,
            y: originY + y * scale,
            width: w * scale,
            height: h * scale
        ), cornerRadius: r * scale)
    }
}

/// 线条轮廓（描边部分）：网易云唱片纹、QQ 企鹅轮廓、
/// 酷狗耳机与狗耳、汽水气泡。
private struct PlatformLineShape: Shape {
    let platform: LXCatalogPlatform

    func path(in rect: CGRect) -> Path {
        let g = PlatformLineGrid(rect: rect)
        var path = Path()
        switch platform {
        case .wy:
            // 唱片：外圈 + 纹路内圈（中心点在填充层）。
            path.addPath(g.circle(cx: 12, cy: 12, r: 9.3))
            path.addPath(g.circle(cx: 12, cy: 12, r: 5.9))
        case .tx:
            // 企鹅：头身一体轮廓 + 肚皮弧 + 围巾弧 + 喙 + 脚。
            path.move(to: g.point(12, 3.0))
            path.addCurve(to: g.point(6.8, 7.6),
                          control1: g.point(9.2, 3.0), control2: g.point(6.8, 5.0))
            path.addCurve(to: g.point(6.2, 14.5),
                          control1: g.point(6.8, 10.2), control2: g.point(6.2, 12.2))
            path.addCurve(to: g.point(12, 20.2),
                          control1: g.point(6.6, 17.8), control2: g.point(9.0, 20.2))
            path.addCurve(to: g.point(17.8, 14.5),
                          control1: g.point(15.0, 20.2), control2: g.point(17.4, 17.8))
            path.addCurve(to: g.point(17.2, 7.6),
                          control1: g.point(17.8, 12.2), control2: g.point(17.2, 10.2))
            path.addCurve(to: g.point(12, 3.0),
                          control1: g.point(17.2, 5.0), control2: g.point(14.8, 3.0))
            path.closeSubpath()
            // 肚皮
            path.move(to: g.point(8.6, 19.6))
            path.addCurve(to: g.point(12, 14.4),
                          control1: g.point(8.4, 16.6), control2: g.point(9.8, 14.4))
            path.addCurve(to: g.point(15.4, 19.6),
                          control1: g.point(14.2, 14.4), control2: g.point(15.6, 16.6))
            // 围巾
            path.move(to: g.point(7.7, 12.1))
            path.addCurve(to: g.point(16.3, 12.1),
                          control1: g.point(9.8, 13.3), control2: g.point(14.2, 13.3))
            // 喙
            path.move(to: g.point(10.8, 9.2))
            path.addLine(to: g.point(12, 10.3))
            path.addLine(to: g.point(13.2, 9.2))
            // 脚
            path.move(to: g.point(8.3, 21.3))
            path.addLine(to: g.point(11.0, 21.3))
            path.move(to: g.point(13.0, 21.3))
            path.addLine(to: g.point(15.7, 21.3))
        case .kg:
            // 耳机：头梁 + 两侧耳罩，头梁上两只狗耳。
            path.move(to: g.point(5.2, 16.5))
            path.addLine(to: g.point(5.2, 12.8))
            path.addCurve(to: g.point(12, 5.6),
                          control1: g.point(5.2, 8.6), control2: g.point(8.2, 5.6))
            path.addCurve(to: g.point(18.8, 12.8),
                          control1: g.point(15.8, 5.6), control2: g.point(18.8, 8.6))
            path.addLine(to: g.point(18.8, 16.5))
            path.addPath(g.roundedRect(x: 3.1, y: 13.0, w: 4.2, h: 6.8, r: 2.0))
            path.addPath(g.roundedRect(x: 16.7, y: 13.0, w: 4.2, h: 6.8, r: 2.0))
            // 狗耳
            path.move(to: g.point(7.4, 6.6))
            path.addLine(to: g.point(8.4, 3.6))
            path.addLine(to: g.point(10.4, 5.4))
            path.move(to: g.point(16.6, 6.6))
            path.addLine(to: g.point(15.6, 3.6))
            path.addLine(to: g.point(13.6, 5.4))
        case .sd:
            // 气泡：大小三枚错落上升（小气泡点在填充层）。
            path.addPath(g.circle(cx: 10.2, cy: 14.6, r: 5.6))
            path.addPath(g.circle(cx: 16.8, cy: 8.6, r: 3.3))
            path.addPath(g.circle(cx: 18.3, cy: 15.7, r: 2.2))
        case .aggregate:
            break
        }
        return path
    }
}

/// 线条图标的填充点：唱片中心、企鹅眼睛、汽水小气泡。
private struct PlatformLineDotsShape: Shape {
    let platform: LXCatalogPlatform

    func path(in rect: CGRect) -> Path {
        let g = PlatformLineGrid(rect: rect)
        var path = Path()
        switch platform {
        case .wy:
            path.addPath(g.circle(cx: 12, cy: 12, r: 1.5))
        case .tx:
            path.addPath(g.circle(cx: 9.7, cy: 7.7, r: 0.85))
            path.addPath(g.circle(cx: 14.3, cy: 7.7, r: 0.85))
        case .sd:
            path.addPath(g.circle(cx: 6.8, cy: 6.6, r: 1.1))
        case .kg, .aggregate:
            break
        }
        return path
    }
}

// MARK: - Startup artwork

/// Official platform artwork bundled with the app (loaded from the package bundle).
/// Platform marks now use the vector line icons above; this loader remains
/// only for the startup artwork (`BrandAppIcon` / `BrandAppIconDark`) shown
/// by `IOSStartupSplashView`, which picks the light/dark file by color scheme.
enum BrandIcon {
    #if canImport(UIKit)
    private static var cache: [String: UIImage] = [:]

    static func image(_ name: String) -> UIImage? {
        if let cached = cache[name] { return cached }
        var image = UIImage(named: name, in: .module, compatibleWith: nil)
        if image == nil, let url = Bundle.module.url(forResource: name, withExtension: "png"),
           let data = try? Data(contentsOf: url) {
            image = UIImage(data: data)
        }
        if let image { cache[name] = image }
        return image
    }
    #endif
}

struct BrandIconView: View {
    let name: String
    var contentMode: ContentMode = .fit

    var body: some View {
        #if canImport(UIKit)
        if let image = BrandIcon.image(name) {
            Image(uiImage: image)
                .resizable()
                .aspectRatio(contentMode: contentMode)
        } else {
            Image(systemName: "music.note")
                .resizable()
                .aspectRatio(contentMode: contentMode)
                .foregroundStyle(.secondary)
        }
        #else
        Image(systemName: "music.note")
        #endif
    }
}

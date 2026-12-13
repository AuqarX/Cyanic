import Foundation
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// 平台线条图标：按用户提供的字形图重绘四枚简约线条标——
/// 酷狗 = 圆圈内字母 K、QQ = 八分音符、网易云 = 螺旋唱片纹、
/// 汽水 = 水滴。SwiftUI Shape 矢量绘制（不新增图片资源），
/// 24 网格统一线宽（尺寸的 8.2%）、圆角端点与连接、单色。
/// 图标裸显示，不自带圆圈衬底或玻璃容器（酷狗的圆是字形
/// 本身）；按钮的系统玻璃形态由调用处的工具栏/菜单负责。
///
/// 颜色不写死：描边走前景色语义（foregroundStyle），调用处
/// 以 .primary 渲染时浅色模式为黑、深色模式为白，并随 App
/// 内手动深浅切换（preferredColorScheme）同步变化；选中态
/// （强调色胶囊、菜单强调色、封面角标等）由调用处显式设置
/// foregroundStyle。平台切换按钮本体与菜单内各行共用同一套
/// 图标，切平台后按钮图标随之更新。
struct PlatformGlyph: View {
    let platform: LXCatalogPlatform
    /// 图标边长（pt）。菜单小图标与按钮图标两档由调用处传入，
    /// 线宽随尺寸等比缩放，档位之间风格一致。
    var size: CGFloat = 20

    var body: some View {
        Group {
            switch platform {
            case .aggregate:
                // 聚合不是真实平台品牌，保持原有系统图标；
                // 颜色同样走前景色语义，不再写死强调色。
                Image(systemName: "square.stack.3d.up.fill")
                    .resizable()
                    .scaledToFit()
                    .frame(width: size, height: size)
            default:
                PlatformLineShape(platform: platform)
                    .stroke(style: StrokeStyle(
                        lineWidth: size * 0.082,
                        lineCap: .round,
                        lineJoin: .round
                    ))
                    .frame(width: size, height: size)
            }
        }
        .accessibilityHidden(true)
    }
}

/// 未登录 / 头像加载中时替代平台头像的占位：裸线条图标
/// 居中，不画圆形衬底；调用处的圆形裁剪是头像照片的
/// 裁剪语义，与图标容器无关。按 .primary 渲染，深色
/// 模式白、浅色模式黑，随 App 内深浅切换同步变化。
struct PlatformMarkPlaceholder: View {
    let platform: LXCatalogPlatform
    let size: CGFloat

    var body: some View {
        PlatformGlyph(platform: platform, size: size * 0.72)
            .foregroundStyle(.primary)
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

    func ellipse(cx: CGFloat, cy: CGFloat, rx: CGFloat, ry: CGFloat) -> Path {
        Path(ellipseIn: CGRect(
            x: originX + (cx - rx) * scale,
            y: originY + (cy - ry) * scale,
            width: 2 * rx * scale,
            height: 2 * ry * scale
        ))
    }
}

/// 四枚平台字形（描边线条）：酷狗圆内 K、QQ 八分音符、
/// 网易云螺旋唱片纹、汽水水滴。
private struct PlatformLineShape: Shape {
    let platform: LXCatalogPlatform

    func path(in rect: CGRect) -> Path {
        let g = PlatformLineGrid(rect: rect)
        var path = Path()
        switch platform {
        case .kg:
            // 酷狗：圆圈（字形本身）+ 圈内字母 K。
            path.addPath(g.circle(cx: 12, cy: 12, r: 9.3))
            // K 竖画
            path.move(to: g.point(9.0, 7.0))
            path.addLine(to: g.point(9.0, 17.0))
            // K 上斜画
            path.move(to: g.point(9.0, 12.3))
            path.addLine(to: g.point(15.4, 7.0))
            // K 下斜画
            path.move(to: g.point(10.0, 11.7))
            path.addLine(to: g.point(15.6, 17.0))
        case .tx:
            // QQ：八分音符——符头椭圆 + 斜符干 + 旗形叶。
            path.addPath(g.ellipse(cx: 9.7, cy: 17.0, rx: 5.1, ry: 3.8))
            // 符干：符头右上斜升至旗根
            path.move(to: g.point(14.3, 15.8))
            path.addLine(to: g.point(16.6, 4.6))
            // 旗：上沿扫向右上尖端，下沿回落符干中段
            path.move(to: g.point(16.6, 4.6))
            path.addCurve(to: g.point(21.9, 3.1),
                          control1: g.point(18.6, 4.4), control2: g.point(20.4, 3.8))
            path.addCurve(to: g.point(17.0, 11.6),
                          control1: g.point(20.6, 5.8), control2: g.point(18.6, 9.2))
        case .wy:
            // 网易云：螺旋唱片纹。外端起于左上（225°），
            // 逆时针向内绕 630°（1.75 圈），半径 9.4→2.5，
            // 内端收在中心右上，中心留唱片孔。采样折线
            // 逼近阿基米德螺旋，圆角连接保证平滑。
            let steps = 120
            for step in 0...steps {
                let t = CGFloat(step) / CGFloat(steps)
                let angle = (225.0 - 630.0 * Double(t)) * Double.pi / 180.0
                let radius = 9.4 - 6.9 * t
                let point = g.point(12 + radius * CGFloat(cos(angle)),
                                    12.4 + radius * CGFloat(sin(angle)))
                if step == 0 {
                    path.move(to: point)
                } else {
                    path.addLine(to: point)
                }
            }
        case .sd:
            // 汽水：水滴——尖端在上、圆腹在下。
            path.move(to: g.point(12.7, 3.0))
            path.addCurve(to: g.point(19.6, 15.4),
                          control1: g.point(16.8, 7.6), control2: g.point(19.6, 11.0))
            path.addCurve(to: g.point(12.0, 20.6),
                          control1: g.point(19.6, 18.6), control2: g.point(16.4, 20.6))
            path.addCurve(to: g.point(4.6, 15.4),
                          control1: g.point(7.6, 20.6), control2: g.point(4.6, 18.6))
            path.addCurve(to: g.point(12.7, 3.0),
                          control1: g.point(4.6, 11.0), control2: g.point(8.2, 7.4))
            path.closeSubpath()
        case .aggregate:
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

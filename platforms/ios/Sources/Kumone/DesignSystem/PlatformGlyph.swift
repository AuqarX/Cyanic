import Foundation
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// 平台字形图标：四枚基准字形以模板图（template image）呈现——
/// 网易云 = 螺旋音符、QQ = 实心圆内音符镂空、酷狗 = 圆环内粗 K、
/// 汽水 = 音符剪影加闪电横切。512×512 白色字形 + 透明底 PNG
/// 放在 app target 的 Assets.xcassets（PlatformGlyphWy / Tx /
/// Kg / Sd imageset，template-rendering-intent: template），PNG
/// 本体由 Scripts/decode-icons.sh 从 icon-b64/ 解码生成。
///
/// 模板图只取 alpha 通道着色：颜色不写死，走调用处
/// foregroundStyle；.primary 时浅色模式为黑、深色模式为白，
/// 并随 App 内手动深浅切换（preferredColorScheme）同步变化；
/// 选中胶囊上的白图标等由调用处显式设置 foregroundStyle。
/// 图标裸显示，不自带圆圈衬底或玻璃容器（酷狗与 QQ 的圆是
/// 字形本身）；按钮的系统玻璃形态由调用处的工具栏/菜单负责。
/// 用真实 Image 而非自绘 Shape：系统 Menu 的 Label 图标位
/// 只认 Image / SF Symbol，自绘 Shape 会被丢弃只剩文字。
struct PlatformGlyph: View {
    let platform: LXCatalogPlatform
    /// 图标边长（pt）。菜单小图标与按钮图标两档由调用处传入，
    /// 模板图等比缩放，档位之间风格一致。
    var size: CGFloat = 20

    var body: some View {
        Group {
            if let assetName {
                // Image(_:) 查主包 asset catalog：imageset 在
                // app target 的 Assets.xcassets 中，包内代码
                // 亦可按名取到；.renderingMode(.template) 与
                // imageset 的 template-rendering-intent 双保险。
                Image(assetName)
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .frame(width: size, height: size)
            } else {
                // 聚合不是真实平台品牌，保持原有系统图标；
                // 颜色同样走前景色语义，不再写死强调色。
                Image(systemName: "square.stack.3d.up.fill")
                    .resizable()
                    .scaledToFit()
                    .frame(width: size, height: size)
            }
        }
        .accessibilityHidden(true)
    }

    /// 平台 → asset catalog 模板图名；聚合无品牌字形，返回
    /// nil 走系统图标。
    private var assetName: String? {
        switch platform {
        case .wy: return "PlatformGlyphWy"
        case .tx: return "PlatformGlyphTx"
        case .kg: return "PlatformGlyphKg"
        case .sd: return "PlatformGlyphSd"
        case .aggregate: return nil
        }
    }
}

/// 未登录 / 头像加载中时替代平台头像的占位：裸字形图标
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
        // 平台切换顺序（用户定版）：网易云、QQ、酷狗、汽水。
        [.wy, .tx, .kg, .sd]
    }
}

// MARK: - Startup artwork

/// Official platform artwork bundled with the app (loaded from the package bundle).
/// Platform marks now use the template images above; this loader remains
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

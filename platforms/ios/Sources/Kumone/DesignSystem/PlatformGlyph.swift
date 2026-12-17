import Foundation
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// 平台字形图标：两枚基准字形以模板图（template image）呈现——
/// 网易云 = 螺旋音符、QQ = 实心圆内音符镂空。512×512 白色
/// 字形 + 透明底 PNG 放在 app target 的 Assets.xcassets
/// （PlatformGlyphWy / Tx imageset，template-rendering-intent:
/// template），PNG 本体由 Scripts/decode-icons.sh 从
/// icon-b64/ 解码生成。
///
/// 模板图只取 alpha 通道着色：颜色不写死，走调用处
/// foregroundStyle；.primary 时浅色模式为黑、深色模式为白，
/// 并随 App 内手动深浅切换（preferredColorScheme）同步变化；
/// 选中胶囊上的白图标等由调用处显式设置 foregroundStyle。
/// 图标裸显示，不自带圆圈衬底或玻璃容器（QQ 的圆是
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
                Image(systemName: fallbackSymbol)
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
        case .kw: return "PlatformGlyphKw"
        case .am: return "PlatformGlyphAm"
        case .dz: return "PlatformGlyphDz"
        case .ytm: return "PlatformGlyphYtm"
        case .aggregate: return nil
        }
    }

    /// SF Symbol fallback for platforms without a template
    /// glyph (aggregate + the build131 search-only sources,
    /// pending user template artwork).
    private var fallbackSymbol: String {
        switch platform {
        case .aggregate: return "square.stack.3d.up.fill"
        case .kg: return "music.quarternote.3"
        case .kw: return "waveform"
        case .am: return "apple.logo"
        case .dz: return "antenna.radiowaves.left.and.right"
        case .ytm: return "play.rectangle.fill"
        case .wy, .tx: return "music.note"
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
    /// 平台切换入口：汇总不是真实平台，其余都可以选择。
    static var switcherCases: [LXCatalogPlatform] {
        // 平台切换顺序（用户定版）：网易云、QQ。
        [.wy, .tx]
    }
}


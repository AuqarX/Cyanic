#if os(iOS)
import SwiftUI

extension View {
    /// 底栏专用液态玻璃：iOS 26 用原生 `.regular` 玻璃材质
    /// （interactive 时按压/横滑高光折射跟着手指走），边缘
    /// 高光与折射全交给系统渲染，不垫自绘基底填充——上一版
    /// 垫半透明白基底 + .clear 玻璃，浅色模式下发奶白发糊，
    /// 就是“廉价感”的来源。每个元素独立一个
    /// GlassEffectContainer，相邻元素静止时不融合粘连。
    /// iOS 16–25 回落到材质。
    ///
    /// 跟 `Theme.compatGlass` 的区别：那套在壁纸开启时会把玻璃退化成全透明
    /// （`CompatGlassModifier.flatTint`），底栏在真机上就“不是玻璃”了；
    /// 液态玻璃本来就该折射身后的壁纸，所以底栏这里不跟那套逻辑。
    @ViewBuilder
    func liquidGlass(interactive: Bool = false, in shape: some Shape) -> some View {
        // #138 玻璃收一：走 compatGlass 并关壁纸压平（底栏
        // 保持玻璃浓度），液态开关覆盖自此统一；回落材质
        // 由 regularMaterial 并轨 ultraThinMaterial。
        if #available(iOS 26.0, *) {
            GlassEffectContainer {
                self.compatGlass(interactive: interactive, flattenOnWallpaper: false, in: shape)
            }
        } else {
            self.compatGlass(interactive: interactive, flattenOnWallpaper: false, in: shape)
        }
    }
}

#endif

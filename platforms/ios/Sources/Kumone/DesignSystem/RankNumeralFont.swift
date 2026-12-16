import CoreText
import Foundation
import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// 序号数字专用字体（build126）：OPPO Sans 4.0 粗体
/// 数字子集（仅 0-9，随包注册）。只用于单曲行序号
/// 与发现页排行榜名次，其余文字保持系统字体；用户
/// 导入的第三方字体不覆盖序号数字（导入字体只走
/// EchoCustomFontModifier 的环境默认字体，序号行
/// 显式指定本字体）。
enum RankNumeralFont {
    /// 子集字体的 PostScript 名（打包时固定，见
    /// Fonts/OPPOSans4-Digits.ttf 的 name 表）。
    static let postScriptName = "OPPOSans4.0-Digits"

    private static var registered = false

    /// 注册随包数字子集（进程作用域，重复调用无操作）。
    /// 注册失败时回退系统粗体窄体，序号不缺字。
    static func registerIfNeeded() {
        guard !registered else { return }
        registered = true
        guard let url = Bundle.module.url(
            forResource: "OPPOSans4-Digits", withExtension: "ttf",
            subdirectory: "Fonts") else { return }
        CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
    }

    static func font(size: CGFloat) -> Font {
        registerIfNeeded()
        #if os(iOS)
        let available = UIFont(name: postScriptName, size: size) != nil
        #else
        let available = NSFont(name: postScriptName, size: size) != nil
        #endif
        if available {
            return .custom(postScriptName, size: size)
        }
        return .system(size: size, weight: .bold).width(.condensed)
    }
}

import CoreText
import Foundation
import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Rank numerals (detail-page track rows and the Discover
/// chart rows) use the OPPO Sans 4.0 Bold digits subset
/// (build126, user request: numerals only, all other text
/// keeps the system font).
///
/// The subset (digits 0-9, wght 700 instance of the OPPO
/// Sans 4.0 variable font, 1,692 bytes) is embedded as
/// base64 so the repository stays text-only. License:
/// Fonts/LICENSE-OPPO-Sans.txt (OPPO Sans Fonts License
/// Agreement); the settings font section carries the
/// required prominent notice. Imported third-party fonts
/// do not override these numerals.
enum RankNumeralFont {
    static let postScriptName = "OPPOSans4.0-Digits"

    private static var didRegister = false

    static func registerIfNeeded() {
        guard !didRegister else { return }
        didRegister = true
        guard let data = Data(base64Encoded: Self.embeddedBase64),
              let provider = CGDataProvider(data: data as CFData),
              let font = CGFont(provider) else { return }
        CTFontManagerRegisterGraphicsFont(font, nil)
    }

    /// Bold, sized to sit with the row text (detail rows
    /// 15pt under the 16pt title, chart rows 16pt).
    /// Falls back to bold condensed system digits if the
    /// embedded font ever fails to register.
    static func font(size: CGFloat) -> Font {
        registerIfNeeded()
        #if os(iOS)
        if UIFont(name: postScriptName, size: size) != nil {
            return .custom(postScriptName, size: size)
        }
        #else
        if NSFont(name: postScriptName, size: size) != nil {
            return .custom(postScriptName, size: size)
        }
        #endif
        return .system(size: size, weight: .bold).width(.condensed)
    }

    private static let embeddedBase64 = [
        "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"
    ].joined()
}

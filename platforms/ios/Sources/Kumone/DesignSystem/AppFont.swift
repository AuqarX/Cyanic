import CoreText
import Foundation
import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Unified font resolution (build126: imported third-party
/// fonts cover the whole UI).
///
/// Every text font in the app resolves through here:
/// - No imported font: returns the exact system font the
///   call site asked for (size / weight / design / text
///   style), so the default appearance is unchanged.
/// - Imported font active: returns the imported family at
///   the requested size and the nearest available weight
///   face. Size-based fonts stay fixed-size (matching
///   `Font.system(size:)` behaviour); semantic styles keep
///   Dynamic Type scaling through `relativeTo:`.
/// - `.monospaced` design keeps the system monospaced font
///   even with an imported font: timers and progress
///   readouts depend on tabular digits, and imported
///   proportional fonts would make them jitter. Rounded
///   and serif designs use the imported font.
/// - SF Symbol glyphs keep `.system` at their call sites
///   (symbols need system font traits); they are icons,
///   not text, and are intentionally not routed here.
/// - Rank numerals keep OPPO Sans 4.0 (RankNumeralFont)
///   and are intentionally not routed here.
///
/// `version` increments on every import / clear so
/// Equatable row views can include it in their inputs and
/// re-render with the new font immediately.
enum AppFont {
    private static let lock = NSLock()
    private static var importedName: String?
    private static var importedFamily: String?
    private static var currentVersion = 0
    /// PostScript face names per weight trait bucket,
    /// resolved once when the imported font changes.
    private static var faceByWeightTrait: [Double: String] = [:]

    static var version: Int {
        lock.lock()
        defer { lock.unlock() }
        return currentVersion
    }

    static var hasImportedFont: Bool {
        lock.lock()
        defer { lock.unlock() }
        return importedName != nil
    }

    /// Family name of the imported font, for renderers
    /// that take a family (Melisma lyrics). Nil when no
    /// font is imported.
    static var importedFamilyName: String? {
        lock.lock()
        defer { lock.unlock() }
        return importedFamily
    }

    /// Called by AppFontStore after registration changes.
    /// `name` is the imported font's PostScript name.
    ///
    /// A name that does not resolve yet (font file not
    /// registered this launch) is treated as "no imported
    /// font" instead of caching CoreText's fallback face:
    /// CTFontCreateWithName silently substitutes a default
    /// font for unknown names, and caching that substitute
    /// would pin the wrong font for the whole session.
    /// Once registration lands, the next call resolves the
    /// real family and bumps the version.
    static func setImported(name: String?) {
        lock.lock()
        defer { lock.unlock() }
        let family = name.flatMap { resolvedFamily(forPostScriptName: $0) }
        let effectiveName = family == nil ? nil : name
        guard importedName != effectiveName || importedFamily != family else {
            return
        }
        importedName = effectiveName
        importedFamily = family
        faceByWeightTrait = [:]
        currentVersion += 1
    }

    /// Re-importing a different file under the same
    /// PostScript name keeps the name (and the in-process
    /// registered face), so setImported alone would not
    /// invalidate anything. Bump the version so caches
    /// and Equatable rows refresh consistently.
    static func invalidate() {
        lock.lock()
        defer { lock.unlock() }
        faceByWeightTrait = [:]
        currentVersion += 1
    }

    // MARK: - SwiftUI fonts

    static func font(
        size: CGFloat,
        weight: Font.Weight = .regular,
        design: Font.Design = .default
    ) -> Font {
        if design == .monospaced {
            return .system(size: size, weight: weight, design: .monospaced)
        }
        guard let face = face(forWeight: weight) else {
            return .system(size: size, weight: weight, design: design)
        }
        // fixedSize preserves Font.system(size:) behaviour
        // (no Dynamic Type scaling) and keeps SwiftUI
        // rendering consistent with UIKit measurement.
        return Font.custom(face.name, fixedSize: size)
    }

    /// Fixed system-font route (build130): tab root large
    /// titles and their collapsed small titles always render
    /// in the system font (PingFang on Chinese systems),
    /// exempt from imported-font coverage — the same
    /// exemption class as the rank numerals, which also
    /// bypass `font(...)`. With no imported font this is
    /// identical to the regular route.
    static func systemFont(
        _ style: Font.TextStyle,
        weight: Font.Weight
    ) -> Font {
        Font.system(style).weight(weight)
    }

    static func font(
        _ style: Font.TextStyle,
        weight: Font.Weight? = nil,
        design: Font.Design = .default
    ) -> Font {
        let resolvedWeight = weight ?? defaultWeight(for: style)
        if design == .monospaced {
            return Font.system(style, design: .monospaced)
                .weight(resolvedWeight)
        }
        guard let face = face(forWeight: resolvedWeight) else {
            if weight == nil {
                return Font.system(style, design: design)
            }
            return Font.system(style, design: design)
                .weight(resolvedWeight)
        }
        return Font.custom(
            face.name,
            size: baseSize(for: style),
            relativeTo: style
        )
    }

    // MARK: - Platform fonts (UIKit / AppKit text and measurement)

    static func uiFont(
        size: CGFloat,
        weight: PlatformFont.Weight = .regular
    ) -> PlatformFont {
        guard let face = face(forWeightTrait: Double(weight.rawValue)) else {
            return .systemFont(ofSize: size, weight: weight)
        }
        // No synthetic bold: SwiftUI does not synthesize
        // weight for custom fonts, so measurement must use
        // the same real face the renderer draws.
        #if os(iOS)
        return UIFont(
            descriptor: UIFontDescriptor(name: face.name, size: size),
            size: size
        )
        #else
        return NSFont(
            descriptor: NSFontDescriptor(name: face.name, size: size),
            size: size
        ) ?? .systemFont(ofSize: size, weight: weight)
        #endif
    }

    static func uiFont(
        forTextStyle style: PlatformFont.TextStyle,
        weight: PlatformFont.Weight? = nil
    ) -> PlatformFont {
        let resolvedWeight = weight ?? (style == .headline ? .semibold : .regular)
        #if os(iOS)
        guard face(forWeightTrait: Double(resolvedWeight.rawValue)) != nil else {
            if weight == nil {
                return .preferredFont(forTextStyle: style)
            }
            let descriptor = UIFontDescriptor
                .preferredFontDescriptor(withTextStyle: style)
                .addingAttributes([
                    .traits: [UIFontDescriptor.TraitKey.weight: resolvedWeight]
                ])
            return UIFont(descriptor: descriptor, size: 0)
        }
        let base = uiFont(size: baseSize(for: style), weight: resolvedWeight)
        return UIFontMetrics(forTextStyle: style).scaledFont(for: base)
        #else
        return uiFont(size: baseSize(for: style), weight: resolvedWeight)
        #endif
    }

    // MARK: - Face resolution

    private struct Face {
        let name: String
    }

    private static func face(forWeight weight: Font.Weight) -> Face? {
        face(forWeightTrait: weightTrait(for: weight))
    }

    private static func face(forWeightTrait trait: Double) -> Face? {
        lock.lock()
        defer { lock.unlock() }
        guard let family = importedFamily else { return nil }
        if let cached = faceByWeightTrait[trait] {
            return Face(name: cached)
        }
        // Ask CoreText for the nearest face of the family at
        // the requested weight trait.
        let traits: [CFString: Any] = [
            kCTFontWeightTrait: trait
        ]
        let attributes: [CFString: Any] = [
            kCTFontFamilyNameAttribute: family,
            kCTFontTraitsAttribute: traits
        ]
        let descriptor = CTFontDescriptorCreateWithAttributes(
            attributes as CFDictionary
        )
        let font = CTFontCreateWithFontDescriptor(descriptor, 12, nil)
        guard let name = CTFontCopyPostScriptName(font) as String?,
              (CTFontCopyFamilyName(font) as String?) == family else {
            // Descriptor matching fell back to another
            // family: use the imported face itself.
            guard let importedName else { return nil }
            faceByWeightTrait[trait] = importedName
            return Face(name: importedName)
        }
        faceByWeightTrait[trait] = name
        return Face(name: name)
    }

    /// Family of the named face, or nil when the name does
    /// not resolve to that exact face (not registered yet):
    /// CoreText substitutes a default font for unknown
    /// names, detectable by the PostScript name mismatch.
    private static func resolvedFamily(forPostScriptName name: String) -> String? {
        let font = CTFontCreateWithName(name as CFString, 12, nil)
        guard (CTFontCopyPostScriptName(font) as String?) == name else {
            return nil
        }
        return CTFontCopyFamilyName(font) as String?
    }

    private static func weightTrait(for weight: Font.Weight) -> Double {
        switch weight {
        case .ultraLight: return -0.8
        case .thin: return -0.6
        case .light: return -0.4
        case .regular: return 0
        case .medium: return 0.23
        case .semibold: return 0.3
        case .bold: return 0.4
        case .heavy: return 0.56
        case .black: return 0.62
        default: return 0
        }
    }

    private static func defaultWeight(for style: Font.TextStyle) -> Font.Weight {
        style == .headline ? .semibold : .regular
    }

    /// iOS default (large content size) point sizes, used
    /// as the base for `relativeTo:` Dynamic Type scaling.
    private static func baseSize(for style: Font.TextStyle) -> CGFloat {
        switch style {
        case .largeTitle: return 34
        case .title: return 28
        case .title2: return 22
        case .title3: return 20
        case .headline: return 17
        case .body: return 17
        case .callout: return 16
        case .subheadline: return 15
        case .footnote: return 13
        case .caption: return 12
        case .caption2: return 11
        @unknown default: return 17
        }
    }

    private static func baseSize(for style: PlatformFont.TextStyle) -> CGFloat {
        switch style {
        case .largeTitle: return 34
        case .title1: return 28
        case .title2: return 22
        case .title3: return 20
        case .headline: return 17
        case .body: return 17
        case .callout: return 16
        case .subheadline: return 15
        case .footnote: return 13
        case .caption1: return 12
        case .caption2: return 11
        default: return 17
        }
    }
}

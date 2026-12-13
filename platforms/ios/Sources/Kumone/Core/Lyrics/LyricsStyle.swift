import Foundation

enum LyricsStyle: String, CaseIterable, Identifiable {
    case appleMusic
    case standard

    var id: String { rawValue }

    var title: String {
        switch self {
        case .appleMusic: L10n.string("ui.settings.lyrics.style.apple_music")
        case .standard: L10n.string("ui.settings.lyrics.style.standard")
        }
    }

    var systemImage: String {
        switch self {
        case .appleMusic: "quote.bubble"
        case .standard: "text.alignleft"
        }
    }

    var description: String {
        switch self {
        case .appleMusic: L10n.string("ui.settings.lyrics.style.apple_music.detail")
        case .standard: L10n.string("ui.settings.lyrics.style.standard.detail")
        }
    }

    var usesMonochromePlayerBackground: Bool {
        switch self {
        case .appleMusic, .standard: false
        }
    }
}

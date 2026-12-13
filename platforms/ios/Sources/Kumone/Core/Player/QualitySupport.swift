import Foundation

/// Audio tiers are no longer filtered by a source-capability check: every tier can be chosen. Whether a song
/// really has a tier is decided when it is played (and by the per-song probe in the quality picker).
@MainActor
enum QualitySupport {
    private static let preferredKey = "moumusic.audioQuality.preferred"

    static func allowedTiers(for mode: PlaybackSourceMode, track: Track? = nil) -> Set<String> {
        Set(AudioQuality.allCases.map(\.lxType))
    }

    static func audioQualities(for mode: PlaybackSourceMode) -> [AudioQuality] {
        AudioQuality.allCases
    }

    /// Tiers offered by the quality menu, lowest to highest. The
    /// account (official) route and the LX route expose the same
    /// deduplicated tier ladder in this build — official requests
    /// map through `neteaseLevel`, LX requests through `lxType` —
    /// so both modes list `tiersLowToHigh`; the menu labels them
    /// per mode. Whether a given song really has a tier is still
    /// decided at playback time, with automatic fallback.
    static func menuTiers(for mode: PlaybackSourceMode) -> [AudioQuality] {
        AudioQuality.tiersLowToHigh
    }

    static func rememberChoice(_ quality: AudioQuality) {
        UserDefaults.standard.set(quality.rawValue, forKey: preferredKey)
    }

    /// An earlier version lowered the default quality when a source did not declare it; put the user's own
    /// choice back. With per-network tiers stored, the legacy choice
    /// only seeds tiers that were never set — it must not overwrite
    /// a Wi-Fi/cellular split the user already made.
    static func normalizeSelection() {
        guard let stored = UserDefaults.standard.string(forKey: preferredKey).flatMap(AudioQuality.init(rawValue:)) else { return }
        SettingsManager.shared.restoreLegacyPreferredQuality(stored)
    }
}

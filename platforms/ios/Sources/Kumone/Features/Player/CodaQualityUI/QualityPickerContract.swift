#if os(iOS)
import Foundation

/// What the source picker shows about the stream playing now
/// (Coda's current line): its description and, when the file
/// holds less than its label claims, the red warning.
struct QualityPickerCurrentState {
    var quality: AudioQuality?
    /// 「当前：…」 text (Coda `currentDescription`).
    var description: String?
    /// Red warning when the served file is below its label.
    var warning: String?
    var isTrial = false
    var isSwitching = false
    var mode: PlaybackSourceMode = .automatic
    /// The serving custom pin, when a script is playing.
    var servingPin: CustomSourcePin?
    /// The serving source id (local/cache marks).
    var servingSourceID: AudioSourceID?
    /// The stream's reported bitrate, when known.
    var servedBitrate: Int?
}

/// One row the picker renders (Coda's `SourceOptionLabel`
/// input): a tier, its marks, and the pick it lands.
struct QualityPickerOption: Identifiable, Hashable {
    var id: String
    var option: SourceQualityOption
    var choice: PlaybackSourceChoice
    var isCurrent = false
    var isBest = false
    /// The row's check against the playing file's measured
    /// bitrate (only the current row is checked).
    var checked: SourceQualityOption?

    var title: String { option.title }
    var detail: String? { option.detail }
    var isAvailable: Bool { option.available }
    /// The red line: the row's own warning, checked when this
    /// row is the one playing.
    var warning: String? { (checked ?? option).warning }
    /// A refusal line, red under the row.
    var unavailableReason: String? { option.unavailableReason }
}

/// The account line above the official tiers (Coda's
/// `PlaybackSourceAccountHeader` input).
struct QualityPickerAccount {
    var platformName: String
    var nickname: String?
    var avatarURL: URL?
    var memberBadge: String?
    var isLoggedIn: Bool
}

/// The picker's sections, fetched separately (Coda's
/// official/platform/local split).
struct QualityPickerSections {
    var official: PlaybackSourceResolver.SectionResult = .init()
    var platforms: [AudioSourceID: PlaybackSourceResolver.SectionResult] = [:]
    var local: [SourceQualityOption] = []
}

/// The bridge between the picker and the player: the picker
/// asks for rows and lands picks; the data source owns the
/// resolution and the switching.
@MainActor
protocol QualityPickerDataSource: AnyObject {
    func currentState(track: Track) -> QualityPickerCurrentState
    func officialQualities(track: Track) async -> PlaybackSourceResolver.SectionResult
    func platformQualities(track: Track, source id: AudioSourceID) async -> PlaybackSourceResolver.SectionResult
    func localQualities(track: Track) async -> [SourceQualityOption]
    func accountHeader(track: Track) -> QualityPickerAccount?
    func customSearch(track: Track) -> CodaChainCustomSourceSearch
    func switchSource(track: Track, choice: PlaybackSourceChoice, quality: AudioQuality) async
    func applyDesiredQuality(track: Track, quality: AudioQuality, alwaysHighest: Bool) async
    func measuredBitrate(track: Track) async -> Int?
}
#endif

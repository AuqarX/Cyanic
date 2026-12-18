#if os(iOS)
import Foundation

// 音源优选面板的数据契约（Coda 0.1.7 `PlaybackSourcePicker` 的
// 取数面，按 Cyanic 的 CodaChain 契约对齐）。
//
// 面板只依赖本文件的协议与行模型，不直接碰播放链：
// - `availableQualities(track:)` 对齐
//   `CodaChainSourceResolver.availableQualities(track:)`
//   （`[SourceQualityOption]`，含本地/官方/跨平台/自定义四类行，
//   不可用档位带原因灰显）；
// - `bestOffer(track:)` 对齐
//   `CodaChainSourceResolver.bestOffer(track:)`；
// - `switchSource(option:)` 对齐
//   `CodaChainSourceResolver.resolve(track:source:quality:)`
//   的切换动作，解析结果经 `PlayerService.switchSource`
//   落入播放链在当前进度续播（失败回滚原流）。

/// One row of the source picker: a tier one source can serve for
/// the playing song, titled and checked the way the panel shows it.
struct QualityPickerOption: Identifiable, Equatable, Sendable {
    /// Stable row identity (`source|token`, local copies carry
    /// their file identity in the token slot).
    let id: String
    let sourceID: AudioSourceID
    /// The tier the source names for this row.
    let quality: AudioQuality
    /// The LX token the tier is asked at (`320k`, `flac`, …).
    let token: String
    /// Row title: the unified tier name (with bitrate when known).
    let title: String
    /// Bits per second, when the source reported one.
    let bitrate: Int?
    /// Container / codec label (`flac`, `mp3`, …) when known.
    var format: String? = nil
    /// File size for local copies.
    var fileSizeBytes: Int64? = nil
    /// How long the source took to answer this row's probe.
    var responseTimeMS: Int? = nil
    /// Second line under the title （来源说明 / 已缓存 / 期望音质…);
    /// the panel fills the contextual marks, the data source the
    /// source's own facts.
    var detail: String = ""
    /// 实际音质核对： the tier the playing file actually holds,
    /// when a bitrate measurement checked the named tier down.
    var actualQuality: AudioQuality? = nil
    /// The red line for a file below the tier it is named.
    var warning: String? = nil
    /// Why the tier cannot play, when it cannot.
    var unavailableReason: String? = nil
    /// The panel's best row (highest effective tier; a local file
    /// wins a tie). Set by the panel after comparing all rows.
    var isBest: Bool = false
    /// The row that is playing now (the checkmark).
    var isCurrent: Bool = false

    var isAvailable: Bool { unavailableReason == nil }
    var isLocal: Bool { sourceID.isLocal }

    /// The tier this row really holds: the checked tier when the
    /// file was measured, else the named one. "Best" ranks by
    /// this, never by the name a source gives its file.
    var effectiveQuality: AudioQuality { actualQuality ?? quality }

    /// `128 kbps`-style bitrate text for the detail line.
    var bitrateText: String? {
        guard let bitrate, bitrate > 0 else { return nil }
        return "\(bitrate / 1000) kbps"
    }

    init(source: SourceQualityOption) {
        id = source.id
        sourceID = source.sourceID
        quality = source.quality
        token = source.token
        title = source.title
        bitrate = source.bitrate
        format = source.format
        fileSizeBytes = source.fileSizeBytes
        responseTimeMS = source.responseTimeMS
        detail = source.detail
        unavailableReason = source.available
            ? nil
            : (source.unavailableReason ?? source.unavailableKind?.panelLabel ?? "不可用")
    }

    /// `FLAC · 28.4 MB · 响应 320 ms`-style facts for the
    /// detail line, each present only when measured.
    var factsText: String? {
        var parts: [String] = []
        if let format, !format.isEmpty { parts.append(format.uppercased()) }
        if let fileSizeBytes, fileSizeBytes > 0 {
            parts.append(ByteCountFormatter.string(fromByteCount: fileSizeBytes, countStyle: .file))
        }
        if let responseTimeMS { parts.append("响应 \(responseTimeMS) ms") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// What is playing right now, for the panel's header and the
/// capsule: the served tier as measured, never the preference
/// presented as fact.
struct QualityPickerCurrentState: Equatable, Sendable {
    /// `当前：网易云 · 无损 · 1411 kbps`-style header line.
    var description: String = ""
    /// The red line under the header when the playing file holds
    /// less than the tier it is named.
    var warning: String? = nil
    /// The tier actually served; nil while unresolved or when the
    /// source did not report its encoding.
    var servedQuality: AudioQuality? = nil
    /// The playing file's average bitrate, when measured.
    var bitrate: Int? = nil
    /// A preview fragment is playing （试听）.
    var isTrial: Bool = false
    /// A source switch is in flight.
    var isSwitching: Bool = false
}

/// The outcome of a `switchSource` request.
enum QualityPickerSwitchResult: Equatable, Sendable {
    /// Playback moved to the picked row.
    case switched
    /// Offline: the pick was saved as the preference and the
    /// stream was left alone; carries the user-facing note.
    case savedPreferenceOnly(String)
    /// The switch failed; carries the reason to show.
    case failed(String)
}

/// The panel's data source. `CodaChainQualityPickerDataSource`
/// is the production adapter over `CodaChainSourceResolver` and
/// `PlayerService`; previews and tests can substitute their own.
@MainActor
protocol QualityPickerDataSource: AnyObject {
    /// Whether any custom (LX) source is enabled; without one the
    /// panel names none and hides the source-mode section.
    var hasCustomSources: Bool { get }

    /// The playing state for `track` (header line, served tier).
    func currentState(track: Track) -> QualityPickerCurrentState

    /// Every tier every source serves for `track`, grouped by the
    /// panel into local / official / other-platform / custom
    /// sections by `sourceID`. Unavailable tiers carry their
    /// reason instead of vanishing.
    func availableQualities(track: Track) async -> [QualityPickerOption]

    /// The remembered best offer for the song at the current
    /// desired tier, or nil when nothing recent is known. The
    /// panel seeds its best row with this while the full
    /// comparison loads.
    func bestOffer(track: Track) async -> BestOffer?

    /// Moves playback to the picked row at the current position.
    /// Picking an official tier also writes it as the current
    /// network's desired tier (Coda's `chooseOfficial`).
    func switchSource(option: QualityPickerOption) async -> QualityPickerSwitchResult

    /// The desired-quality slider committed on the active
    /// network: writes the preference and moves the playing song
    /// to it. Commits on the inactive network only write.
    func applyDesiredQuality(_ tier: DesiredQualityTier) async

    /// Asks the custom sources that have not answered yet
    /// （查询其余）; custom answers count against the sources'
    /// quotas, so the panel only calls this on request.
    func queryCustomSources(track: Track) async -> [QualityPickerOption]
}
#endif

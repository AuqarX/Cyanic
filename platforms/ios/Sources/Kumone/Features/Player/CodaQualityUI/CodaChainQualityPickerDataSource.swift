#if os(iOS)
import Foundation

/// The production `QualityPickerDataSource`: tiers and best
/// offers come from `CodaChainSourceResolver`, the playing state
/// from `PlayerService`'s served-quality publications.
///
/// Switching: a row on the song's own official source writes
/// the desired tier and lands through
/// `PlayerService.selectQuality`; rows on another platform, a
/// custom source, or a local copy land through
/// `PlayerService.switchSource(to:track:)` — the resolved
/// stream replaces the playing one at the live position, with
/// rollback to the previous stream on failure. The playing row
/// is matched exactly by the published serving `AudioSourceID`
/// plus tier.
@MainActor
final class CodaChainQualityPickerDataSource: QualityPickerDataSource {
    static let shared = CodaChainQualityPickerDataSource()

    private var player: PlayerService { PlayerService.shared }
    private var settings: SettingsManager { SettingsManager.shared }
    private var resolver: CodaChainSourceResolver { CodaChainSourceResolver.shared }

    private init() {}

    var hasCustomSources: Bool {
        CodaChainCustomSourceStore.shared.hasEnabledSources
    }

    // MARK: - Current state

    func currentState(track: Track) -> QualityPickerCurrentState {
        guard player.currentTrack?.playbackKey == track.playbackKey else {
            return QualityPickerCurrentState()
        }
        let served = player.currentServedQuality
        let isTrial = player.servedQuality == "preview"
        // The header names the served tier with its measured
        // bitrate only — a nominal rate is never presented as
        // the playing file's fact.
        var qualityText = served.map { tier in
            if let bitrate = player.currentServedBitrate, bitrate > 0 {
                return "\(tier.unifiedName) · \(bitrate / 1000) kbps"
            }
            return tier.unifiedName
        } ?? "未知音质"
        if isTrial { qualityText = "试听" }
        let sourceName = player.servingSourceID?.displayName
            ?? player.servedSourceLabel
            ?? ownSourceID(track: track).displayName
        var state = QualityPickerCurrentState(
            description: "当前：\(sourceName) · \(qualityText)",
            servedQuality: served,
            bitrate: player.currentServedBitrate,
            isTrial: isTrial,
            isSwitching: player.isSwitchingSource)
        // 试听受限： a preview fragment warns up front that
        // official tiers stay previews on this account, so the
        // user reaches for another platform or a custom source
        // instead of a futile official switch.
        if isTrial {
            state.warning = "当前账号只能试听这首歌，切换官方音质仍为试听片段；可尝试其他平台或自定义音源"
        }
        // 实际音质核对： the measured tier, when the file probe
        // landed one below the served label, is the header's
        // warning (the same fact the retired menu's notice used).
        if let served,
           let measuredRaw = player.servedQualityMeasuredTier,
           let measured = AudioQuality(lxType: measuredRaw),
           AudioSourceTiers.rank(measured) < AudioSourceTiers.rank(served) {
            state.warning = "实际音质为\(SourceQualityOption.unifiedTitle(quality: measured))，低于所标的\(served.displayName)"
        }
        return state
    }

    // MARK: - Tiers

    func availableQualities(track: Track) async -> [QualityPickerOption] {
        let options = await resolver.availableQualities(track: track, forPicker: true)
        return options.map { marked($0, track: track) }
    }

    func bestOffer(track: Track) async -> BestOffer? {
        await resolver.bestOffer(track: track)
    }

    func queryCustomSources(track: Track) async -> [QualityPickerOption] {
        // Opening the panel probes only official/local tiers;
        // the custom (LX script) probe runs here, on the user's
        // 「查询其余」 tap. The panel replaces its rows with the
        // returned list, so this returns the merged full set.
        async let base = resolver.availableQualities(track: track, forPicker: true)
        async let custom = resolver.customQualities(track: track)
        var merged: [SourceQualityOption] = []
        var seen = Set<String>()
        for option in await base + custom where seen.insert(option.id).inserted {
            merged.append(option)
        }
        return merged.map { marked($0, track: track) }
    }

    // MARK: - Switching

    func switchSource(option: QualityPickerOption) async -> QualityPickerSwitchResult {
        guard let track = player.currentTrack else {
            return .failed("当前没有正在播放的歌曲")
        }
        guard option.isAvailable else {
            return .failed(option.unavailableReason ?? "该音质不可用")
        }
        if option.isCurrent { return .switched }
        // Offline: the pick becomes the saved preference and
        // the stream is left alone; local rows still switch,
        // their files need no network.
        if settings.isOffline, !option.isLocal {
            if option.sourceID == ownSourceID(track: track) {
                settings.applyQualityChoice(option.quality)
            }
            return .savedPreferenceOnly("当前离线，已保存音质偏好，联网后按此播放")
        }
        if option.sourceID == ownSourceID(track: track) {
            // Official tier: becomes the current network's
            // desired tier and moves the playing song to it. A
            // manual pick bypasses the source mode (Coda
            // semantics), so the named official source resolves
            // directly instead of re-racing under the mode —
            // in third-party mode the race would never ask it.
            settings.applyQualityChoice(option.quality)
            return await player.switchSource(to: option, track: track)
        }
        // Cross-source and local rows: resolve the picked
        // source and land it on the chain at the live
        // position (rollback to the previous stream on
        // failure, inside PlayerService).
        return await player.switchSource(to: option, track: track)
    }

    func applyDesiredQuality(_ tier: DesiredQualityTier) async {
        settings.setDesiredQualityTier(tier, metered: settings.isCellularConnection)
        guard player.currentTrack != nil else { return }
        // Offline the slider only saves; the next online start
        // resolves at the new desired tier.
        guard !settings.isOffline else { return }
        // The active slider moves the playing song to the new
        // desired tier (`.highest` resolves through master).
        player.selectQuality(tier.requestedQuality)
    }

    // MARK: - Row marking

    /// The song's own platform source (the official section).
    func ownSourceID(track: Track) -> AudioSourceID {
        AudioSourceQuery(track: track).origin ?? .netease
    }

    /// Marks the playing row and checks its named tier against
    /// the measured tier, so the checkmark and the warning never
    /// present the preference as fact.
    private func marked(_ source: SourceQualityOption, track: Track) -> QualityPickerOption {
        var option = QualityPickerOption(source: source)
        guard player.currentTrack?.playbackKey == track.playbackKey,
              let served = player.currentServedQuality,
              served == source.quality else { return option }
        // Exact match: the published serving source id plus
        // the served tier names the playing row.
        guard let servingID = player.servingSourceID,
              source.sourceID == servingID else { return option }
        // Local copies share the .local id: the serving file
        // itself decides between the download and cache rows.
        if source.sourceID.isLocal {
            let servingDownload = DownloadManager.shared.record(for: track)?.fileURL
                == player.currentAudioSourceURL
            guard (source.token == "local-download") == servingDownload else { return option }
        }
        option.isCurrent = true
        if let measuredRaw = player.servedQualityMeasuredTier,
           let measured = AudioQuality(lxType: measuredRaw),
           AudioSourceTiers.rank(measured) < AudioSourceTiers.rank(served) {
            option.actualQuality = measured
            option.warning = "实际音质为\(SourceQualityOption.unifiedTitle(quality: measured))，低于所标的\(served.displayName)"
        }
        return option
    }
}
#endif

#if os(iOS)
import Foundation

/// The picker's data source: rows come from the Coda chain's
/// resolver sections, picks land through `PlayerService`'s
/// source switching, and the current line reads the serving
/// stream (pin, source, quality, bitrate).
@MainActor
final class CodaChainQualityPickerDataSource: QualityPickerDataSource {
    private let player: PlayerService
    private var searches: [String: CodaChainCustomSourceSearch] = [:]

    init(player: PlayerService) {
        self.player = player
    }

    func currentState(track: Track) -> QualityPickerCurrentState {
        let resolved = player.servingResolvedSource
        var state = QualityPickerCurrentState()
        state.quality = player.currentQuality
        state.isTrial = player.isTrial
        state.isSwitching = player.isSwitchingSource
        state.mode = SettingsManager.shared.playbackSourceMode
        state.servingPin = player.servingPin
        state.servingSourceID = player.servingSourceID
        state.servedBitrate = player.currentServedBitrate
        state.description = Self.description(
            resolved: resolved, pin: player.servingPin,
            sourceID: player.servingSourceID,
            quality: player.currentQuality, bitrate: player.currentServedBitrate)
        if let resolved {
            let quality = player.currentQuality
            let option = SourceQualityOption(
                quality: quality, token: resolved.qualityToken ?? quality.lxType,
                title: "", sourceID: resolved.sourceID)
                .served(quality)
            state.warning = option.checked(bitrate: player.currentServedBitrate).warning
        }
        return state
    }

    /// 「当前：…」 (Coda `currentDescription`): a download or
    /// cache copy names the file, a pin names script · platform,
    /// an external source its name, an official stream its
    /// platform; the tier carries the measured bitrate.
    private static func description(resolved: ResolvedSource?,
                                    pin: CustomSourcePin?,
                                    sourceID: AudioSourceID?,
                                    quality: AudioQuality?, bitrate: Int?) -> String? {
        let tier = quality.map { tier in
            CodaChainPlaybackBitrate.title(bitrate: bitrate)
                .map { "\(tier.unifiedName) · \($0)" } ?? tier.unifiedName
        }
        let suffix = tier.map { " · \($0)" } ?? ""
        switch sourceID {
        case .local:
            return "当前：已下载的文件\(suffix)"
        case .cache:
            return "当前：已缓存的文件\(suffix)"
        default:
            break
        }
        if let pin {
            return "当前：\(pin.sourceName) · \(pin.platformName)\(suffix)"
        }
        if let resolved, resolved.sourceID != .netease, resolved.sourceID != .qq {
            return "当前：\(resolved.displayName)\(suffix)"
        }
        if let resolved {
            return "当前：\(resolved.sourceID.displayName)\(suffix)"
        }
        return nil
    }

    func officialQualities(track: Track) async -> PlaybackSourceResolver.SectionResult {
        await CodaChainSourceResolver.shared.officialQualities(track: track)
    }

    func platformQualities(track: Track, source id: AudioSourceID) async -> PlaybackSourceResolver.SectionResult {
        await CodaChainSourceResolver.shared.platformQualities(track: track, source: id)
    }

    func localQualities(track: Track) async -> [SourceQualityOption] {
        await CodaChainSourceResolver.shared.localQualities(track: track)
    }

    func accountHeader(track: Track) -> QualityPickerAccount? {
        switch AudioSourceQuery(track: track).origin {
        case .netease:
            let store = AccountStore.shared
            return QualityPickerAccount(
                platformName: "网易云音乐",
                nickname: store.profile?.nickname,
                avatarURL: store.profile?.avatarUrl.flatMap { URL(string: $0) },
                memberBadge: store.isLoggedIn ? store.vipLabel : nil,
                isLoggedIn: store.isLoggedIn)
        case .qq:
            let store = QQMusicSessionStore.shared
            return QualityPickerAccount(
                platformName: "QQ 音乐",
                nickname: store.profileName,
                avatarURL: store.avatarURL.flatMap { URL(string: $0) },
                memberBadge: store.isLoggedIn ? store.vipLabel : nil,
                isLoggedIn: store.isLoggedIn)
        default:
            return nil
        }
    }

    func customSearch(track: Track) -> CodaChainCustomSourceSearch {
        if let existing = searches[track.playbackKey] { return existing }
        let search = CodaChainCustomSourceSearch(track: track)
        searches[track.playbackKey] = search
        return search
    }

    func switchSource(track: Track, choice: PlaybackSourceChoice, quality: AudioQuality) async {
        await player.switchSource(to: choice, quality: quality, track: track)
    }

    func applyDesiredQuality(track: Track, quality: AudioQuality, alwaysHighest: Bool) async {
        await player.selectQualityAndWait(quality, alwaysHighest: alwaysHighest, track: track)
    }

    func measuredBitrate(track: Track) async -> Int? {
        guard let resolved = player.servingResolvedSource else { return nil }
        guard track.duration > 0 else { return nil }
        return await CodaChainPlaybackBitrate.measure(
            url: resolved.url, durationSeconds: track.duration)
    }
}
#endif

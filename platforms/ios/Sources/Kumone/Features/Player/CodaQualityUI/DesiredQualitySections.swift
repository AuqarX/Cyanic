import SwiftUI

/// Where playback looks for audio: automatic, official only, or
/// the custom sources only (Coda `PlaybackSourceModeSection`).
/// Shown only in 音源优选 — the settings page no longer carries
/// the source preferences; the panel is where they live. The
/// fallback toggles that used to sit beside the picker in
/// settings moved here with it.
struct PlaybackSourceModeSection: View {
    @Environment(SettingsManager.self) private var settings
    let hasCustomSources: Bool

    @AppStorage("moumusic.vipThirdPartyFallback") private var vipThirdPartyFallback = false
    @AppStorage("moumusic.vipReminder") private var vipReminder = true

    var body: some View {
        @Bindable var settings = settings
        Section {
            Picker("音源", selection: $settings.playbackSourceMode) {
                ForEach(PlaybackSourceMode.allCases) { mode in
                    Text(mode.shortTitle).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("playbackSourceMode")
            .settingFeedback(of: settings.playbackSourceMode, message: { (mode: PlaybackSourceMode) in
                "播放来源已切换为\(mode.displayName)"
            })
            Toggle("播放失败时切换平台", isOn: $settings.enableSourcePlatformFallback)
                .settingFeedback(of: settings.enableSourcePlatformFallback, name: "播放失败时切换平台")
            Toggle("账号模式下用第三方音源播放会员歌曲", isOn: $vipThirdPartyFallback)
                .settingFeedback(of: vipThirdPartyFallback, name: "账号模式下用第三方音源播放会员歌曲")
            Toggle("第三方音源播放会员歌时提醒", isOn: $vipReminder)
                .settingFeedback(of: vipReminder, name: "第三方音源播放会员歌时提醒")
        } header: {
            Text("音源")
        } footer: {
            Text(footer)
        }
    }

    private var footer: String {
        var text = settings.playbackSourceMode.explanation + "。"
        if settings.playbackSourceMode == .automatic {
            text += "官方接口只返回试听片段或目标音质不可用时，再回退到已启用的三方音源，避免歌曲播放 30 秒后停止；最终显示以接口实际返回的音质为准。"
        }
        if settings.playbackSourceMode != .official, !hasCustomSources {
            text += settings.playbackSourceMode == .thirdParty
                ? "当前没有启用的自定义音源，歌曲将无法播放。"
                : "当前没有启用的自定义音源，只会使用官方接口。"
        }
        text += settings.enableSourcePlatformFallback
            ? "当前平台无法播放时，允许尝试其他平台的同名歌曲。"
            : "单平台模式：只使用歌曲标记的平台，不跨平台匹配。"
        text += "会员回退仅在账号模式、账号不是会员而歌曲需要会员时生效；官方只返回试听片段时会自动尝试第三方音源补完整版。已下载和已缓存的歌曲优先从本地播放。"
        return text
    }
}

extension PlaybackSourceMode {
    /// The segmented control's short label (the full
    /// `displayName` is too long for three segments).
    var shortTitle: String {
        switch self {
        case .automatic: return "自动"
        case .official: return "官方"
        case .thirdParty: return "第三方"
        }
    }
}

/// The expected quality on each kind of network (Coda
/// `PlaybackQualitySection`): the slider of the network the
/// device is on is the playback preference, and moving it
/// switches the song that is playing.
struct DesiredQualitySection: View {
    @Environment(SettingsManager.self) private var settings
    let onCommitActive: (DesiredQualityTier) -> Void

    @AppStorage("moumusic.qualityDowngradeNotice") private var qualityDowngradeNotice = true

    var body: some View {
        @Bindable var settings = settings
        Section {
            DesiredQualitySliderRow(metered: false, onCommitActive: onCommitActive)
            DesiredQualitySliderRow(metered: true, onCommitActive: onCommitActive)
            Toggle(isOn: $settings.preferSpatialAudio) {
                Label("优先全景声", systemImage: "headphones")
            }
            .accessibilityIdentifier("preferSpatialAudio")
            .settingFeedback(of: settings.preferSpatialAudio, name: "优先全景声")
            Toggle("音质降级时提示", isOn: $qualityDowngradeNotice)
                .settingFeedback(of: qualityDowngradeNotice, name: "音质降级时提示")
        } header: {
            Text("期望音质")
        } footer: {
            Text("按当前网络使用对应的期望音质：标准 128k、较高 192k、极高 320k、无损 16bit、Hi-Res 24bit；“母带”只在找不到母带时降级，“最高”为音源可提供的最高音质。音源达不到期望音质时，使用能找到的最高音质。开启“优先全景声”后先查找杜比全景声等全景声版本，没有时按期望音质播放，从下一首歌开始生效。音质降级提示在所选音质这首歌没有、改按较低音质播放时弹出，关闭后只在诊断日志里记录。音质受歌曲版权和账号权限限制；均衡器、左右声道或人声分离开启时按所选音质播放并实时处理。")
        }
    }
}

private struct DesiredQualitySliderRow: View {
    let metered: Bool
    let onCommitActive: (DesiredQualityTier) -> Void

    @Environment(SettingsManager.self) private var settings
    @State private var draft: Double?
    @State private var isEditing = false

    private static let levels = DesiredQualityTier.allCases

    private var stored: DesiredQualityTier {
        metered ? settings.desiredQualityTierCellular : settings.desiredQualityTierWifi
    }

    private var shown: DesiredQualityTier {
        draft.map { Self.levels[Self.index($0)] } ?? stored
    }

    private var isActive: Bool { settings.isCellularConnection == metered }

    private var title: String {
        metered ? "蜂窝网络" : "Wi-Fi"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            HStack(spacing: Theme.Spacing.sm) {
                Label(title, systemImage: metered ? "antenna.radiowaves.left.and.right" : "wifi")
                    .font(AppFont.font(.body))
                if isActive {
                    Text("当前网络")
                        .font(AppFont.font(.caption2, weight: .semibold))
                        .foregroundStyle(Theme.accent)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Theme.accent.opacity(0.12), in: Capsule())
                }
                Spacer(minLength: Theme.Spacing.md)
                Text(shown.title)
                    .font(AppFont.font(.body))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Slider(value: Binding(
                get: { draft ?? Double(Self.levels.firstIndex(of: stored) ?? 0) },
                set: { value in
                    draft = value
                    // Keyboard and VoiceOver adjust without an editing session.
                    if !isEditing { commit() }
                }
            ), in: 0...Double(Self.levels.count - 1), step: 1) { editing in
                isEditing = editing
                if !editing { commit() }
            }
            .accessibilityLabel(Text(verbatim: title))
            .accessibilityValue("\(shown.title)，\(shown.detail)")
            HStack(spacing: 0) {
                ForEach(Array(Self.levels.enumerated()), id: \.offset) { index, level in
                    Text(level.title)
                        .font(AppFont.font(.caption2))
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                        .foregroundStyle(level == shown ? .primary : .secondary)
                        .frame(maxWidth: .infinity, alignment: alignment(index))
                }
            }
            .accessibilityHidden(true)
        }
        .padding(.vertical, Theme.Spacing.xs)
    }

    private func alignment(_ index: Int) -> Alignment {
        index == 0 ? .leading : index == Self.levels.count - 1 ? .trailing : .center
    }

    private static func index(_ value: Double) -> Int {
        min(max(Int(value.rounded()), 0), levels.count - 1)
    }

    private func commit() {
        guard let draft else { return }
        let level = Self.levels[Self.index(draft)]
        self.draft = nil
        guard level != stored else { return }
        if isActive {
            // Writes the active slider through the preference and
            // moves the song that is playing to it.
            onCommitActive(level)
        } else {
            settings.setDesiredQualityTier(level, metered: metered)
        }
        FeedbackCenter.shared.show("\(title)期望音质已调整为\(level.title)", kind: .success)
    }
}

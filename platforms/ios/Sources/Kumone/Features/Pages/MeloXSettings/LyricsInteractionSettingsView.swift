import SwiftUI

#if os(iOS)
// MeloX LyricsInteractionSettingsView 移植：Form 分组改为 Echo 卡片
// 等价呈现（MeloXSettingsCard），绑定与逻辑原样。
struct LyricsInteractionSettingsView: View {
    @Environment(AppSettings.self) private var settings

    var body: some View {
        @Bindable var settings = settings

        MeloXSettingsScaffold(title: "ui.settings.lyrics.interaction.title") {
            MeloXSettingsCard(
                title: "ui.settings.lyrics.interaction.section.browse_seek",
                footerText: L10n.string("ui.settings.lyrics.interaction.auto_follow.footer")
            ) {
                Toggle(
                    settings.lyricsStyle == .appleMusic
                        ? L10n.string("ui.settings.lyrics.interaction.tap_to_seek")
                        : L10n.string("ui.settings.lyrics.interaction.double_tap_to_seek"),
                    isOn: $settings.lyricsTapToSeek
                )

                if settings.lyricsStyle == .appleMusic {
                    Toggle(
                        "ui.settings.lyrics.interaction.long_press_share",
                        isOn: $settings.lyricsLongPressToShare
                    )
                }

                Toggle(
                    "ui.settings.lyrics.interaction.auto_follow",
                    isOn: $settings.lyricsAutoFollow
                )

                if settings.lyricsAutoFollow {
                    valueSlider(
                        title: L10n.string("ui.settings.lyrics.interaction.follow_delay"),
                        value: $settings.lyricsFollowDelay,
                        range: 1...10,
                        step: 1,
                        valueText: L10n.format("ui.common.seconds", Int(settings.lyricsFollowDelay))
                    )
                }
            }

            MeloXSettingsCard(
                title: "ui.settings.lyrics.interaction.section.sync",
                footerText: L10n.string("ui.settings.lyrics.interaction.sync.footer")
            ) {
                valueSlider(
                    title: L10n.string("ui.settings.lyrics.interaction.advance_time"),
                    value: $settings.lyricsAdvanceTime,
                    range: 0...5,
                    step: 0.1,
                    valueText:
                        L10n.format("ui.common.seconds_decimal", settings.lyricsAdvanceTime)
                )

                Toggle(
                    "ui.settings.lyrics.interaction.advance_word_by_word",
                    isOn:
                        $settings
                            .lyricsAdvanceTimeAppliesToWordByWord
                )
            }

            if settings.lyricsStyle == .appleMusic {
                MeloXSettingsCard(
                    title: "ui.settings.lyrics.interaction.section.apple_music_interface",
                    footerText: L10n.string("ui.settings.lyrics.interaction.apple_music.footer")
                ) {
                    valueSlider(
                        title: L10n.string("ui.settings.lyrics.interaction.controls_auto_hide"),
                        value:
                            $settings
                                .appleMusicLyricsInterfaceAutoHideDelay,
                        range:
                            AppSettings
                                .appleMusicLyricsInterfaceAutoHideDelayRange,
                        step: 1,
                        valueText:
                            L10n.format("ui.common.seconds", Int(settings.appleMusicLyricsInterfaceAutoHideDelay))
                    )

                    valueSlider(
                        title: L10n.string("ui.settings.lyrics.interaction.scroll_hide_threshold"),
                        value:
                            $settings
                                .appleMusicLyricsScrollHideThreshold,
                        range:
                            AppSettings
                                .appleMusicLyricsScrollHideThresholdRange,
                        step: 10,
                        valueText:
                            L10n.format("ui.common.points", Int(settings.appleMusicLyricsScrollHideThreshold))
                    )
                }
            }
        }
    }

    private func valueSlider(
        title: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double,
        valueText: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            LabeledContent(title, value: valueText)
            Slider(value: value, in: range, step: step)
                .accessibilityLabel(title)
                .accessibilityValue(valueText)
        }
    }
}
#endif

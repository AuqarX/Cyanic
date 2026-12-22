import SwiftUI

#if os(iOS)
// MeloX LyricsLiveActivitySettingsView 移植：Form 分组改为 Echo 卡片
// 等价呈现（MeloXSettingsCard），绑定与逻辑原样。
struct LyricsLiveActivitySettingsView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(PlayerStore.self) private var player

    var body: some View {
        @Bindable var settings = settings
        let preferences = LyricsLiveActivityPreferences(
            settings: settings
        )

        MeloXSettingsScaffold(title: "ui.settings.live_activity.title") {
            MeloXSettingsCard(
                title: "ui.settings.live_activity.status.section"
            ) {
                Label(
                    "ui.settings.live_activity.warning.title",
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(AppFont.font(.headline))
                .foregroundStyle(.orange)

                Text("ui.settings.live_activity.warning.footer")
                    .font(AppFont.font(.subheadline))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            MeloXSettingsCard(
                title: "ui.settings.lyrics_format.section",
                footerText: L10n.string("ui.settings.live_activity.format.footer")
            ) {
                LabeledContent("ui.settings.system_lyrics.title_format") {
                    formatField(
                        L10n.string("ui.settings.system_lyrics.title_format"),
                        text: $settings.lyricsLiveActivityTitleFormat
                    )
                }

                SettingsItemDivider()
                LabeledContent("ui.settings.system_lyrics.subtitle_format") {
                    formatField(
                        L10n.string("ui.settings.system_lyrics.subtitle_format"),
                        text:
                            $settings
                                .lyricsLiveActivitySubtitleFormat
                    )
                }

                SettingsItemDivider()
                LabeledContent("ui.settings.live_activity.compact_format") {
                    formatField(
                        L10n.string("ui.settings.live_activity.compact_format"),
                        text:
                            $settings
                                .lyricsLiveActivityCompactFormat
                    )
                }
            }

            MeloXSettingsCard(
                title: "ui.settings.live_activity.compact.section",
                footerText: L10n.string("ui.settings.live_activity.compact.footer")
            ) {
                Toggle(
                    "ui.settings.live_activity.show_artwork",
                    isOn:
                        $settings
                            .lyricsLiveActivityShowsArtwork
                )
                .settingFeedback(
                    of: settings.lyricsLiveActivityShowsArtwork,
                    name: L10n.string("ui.settings.live_activity.show_artwork")
                )

                SettingsItemDivider()
                Picker(
                    "ui.settings.live_activity.text_size",
                    selection:
                        $settings
                            .lyricsLiveActivityCompactTextSize
                ) {
                    ForEach(
                        LyricsLiveActivityCompactTextSize.allCases
                    ) { size in
                        Text(size.title).tag(size)
                    }
                }
                .settingFeedback(of: settings.lyricsLiveActivityCompactTextSize) { size in
                    "\(L10n.string("ui.settings.live_activity.text_size"))：\(size.title)"
                }

                SettingsItemDivider()
                Toggle(
                    "ui.settings.live_activity.auto_scroll",
                    isOn:
                        $settings
                            .lyricsLiveActivityScrollsCompactText
                )
                .settingFeedback(
                    of: settings.lyricsLiveActivityScrollsCompactText,
                    name: L10n.string("ui.settings.live_activity.auto_scroll")
                )

                if settings.lyricsLiveActivityScrollsCompactText {
                    SettingsItemDivider()
                    valueSlider(
                        title: L10n.string("ui.settings.live_activity.scroll_speed"),
                        value:
                            $settings
                                .lyricsLiveActivityScrollSpeed,
                        range:
                            AppSettings
                                .lyricsLiveActivityScrollSpeedRange,
                        step: 1,
                        valueText:
                            L10n.format(
                                "ui.settings.live_activity.points_per_second",
                                Int(settings.lyricsLiveActivityScrollSpeed.rounded())
                            ),
                        feedbackText: { v in
                            L10n.format(
                                "ui.settings.live_activity.points_per_second",
                                Int(v.rounded())
                            )
                        }
                    )

                    valueSlider(
                        title: L10n.string("ui.settings.live_activity.start_pause"),
                        value:
                            $settings
                                .lyricsLiveActivityScrollPause,
                        range:
                            AppSettings
                                .lyricsLiveActivityScrollPauseRange,
                        step: 0.1,
                        valueText: L10n.format(
                            "ui.common.seconds_decimal",
                            settings.lyricsLiveActivityScrollPause
                        ),
                        feedbackText: { v in
                            L10n.format(
                                "ui.common.seconds_decimal",
                                v
                            )
                        }
                    )
                }
            }

            MeloXSettingsCard(
                title: "ui.settings.live_activity.expanded.section"
            ) {
                Toggle(
                    "ui.settings.live_activity.show_next",
                    isOn:
                        $settings
                            .lyricsLiveActivityShowsNextLyric
                )
                .settingFeedback(
                    of: settings.lyricsLiveActivityShowsNextLyric,
                    name: L10n.string("ui.settings.live_activity.show_next")
                )
                SettingsItemDivider()
                Toggle(
                    "ui.settings.live_activity.show_progress",
                    isOn:
                        $settings
                            .lyricsLiveActivityShowsProgress
                )
                .settingFeedback(
                    of: settings.lyricsLiveActivityShowsProgress,
                    name: L10n.string("ui.settings.live_activity.show_progress")
                )
            }
        }
        .onChange(of: preferences) {
            player.applyLyricsLiveActivityPreference()
        }
    }

    private func formatField(
        _ title: String,
        text: Binding<String>
    ) -> some View {
        TextField(title, text: text)
            .labelsHidden()
            .multilineTextAlignment(.trailing)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
    }

    private func valueSlider(
        title: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double,
        valueText: String,
        feedbackText: @escaping (Double) -> String
    ) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            LabeledContent(title, value: valueText)
            Slider(value: value, in: range, step: step) { editing in
                if !editing {
                    FeedbackCenter.shared.show("\(title)：\(feedbackText(value.wrappedValue))", kind: .success)
                }
            }
            .accessibilityLabel(Text(verbatim: title))
            .accessibilityValue(Text(verbatim: valueText))
        }
    }
}

private extension LyricsLiveActivityCompactTextSize {
    var title: String {
        switch self {
        case .small: L10n.string("ui.common.size.small")
        case .standard: L10n.string("ui.common.size.standard")
        case .large: L10n.string("ui.common.size.large")
        }
    }
}
#endif

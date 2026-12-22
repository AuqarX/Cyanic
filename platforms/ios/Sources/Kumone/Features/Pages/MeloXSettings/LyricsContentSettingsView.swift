import SwiftUI

#if os(iOS)
// MeloX LyricsContentSettingsView 移植：Form 分组改为 Echo 卡片
// 等价呈现（MeloXSettingsCard），绑定与逻辑原样。
struct LyricsContentSettingsView: View {
    @Environment(AppSettings.self) private var settings

    private var usesWordByWordPresentation: Bool {
        settings.lyricsWordByWord || settings.lyricsPseudoWordByWord
    }

    private var usesAppleMusic26Motion: Bool {
        settings.lyricsStyle == .appleMusic
            && settings.appleMusicLyrics.usesAppleMusic26Motion
    }

    private var usesCustomAppleMusicPresentation: Bool {
        settings.lyricsStyle == .appleMusic
            && !settings.appleMusicLyrics.usesAppleMusic26Motion
    }

    var body: some View {
        @Bindable var settings = settings

        MeloXSettingsScaffold(title: "ui.settings.lyrics.content.title") {
            MeloXSettingsCard(
                title: "ui.settings.lyrics.content.section.translation_pronunciation",
                footerText: L10n.string("ui.settings.lyrics.content.translation.footer")
            ) {
                Toggle(
                    "ui.settings.lyrics.content.show_romanization",
                    isOn: $settings.lyricsRomanizationEnabled
                )
                .settingFeedback(
                    of: settings.lyricsRomanizationEnabled,
                    name: L10n.string("ui.settings.lyrics.content.show_romanization")
                )

                SettingsItemDivider()
                Toggle(
                    "ui.settings.lyrics.content.show_translation",
                    isOn: $settings.lyricsTranslationEnabled
                )
                .settingFeedback(
                    of: settings.lyricsTranslationEnabled,
                    name: L10n.string("ui.settings.lyrics.content.show_translation")
                )

                if usesCustomAppleMusicPresentation,
                   settings.lyricsRomanizationEnabled {
                    SettingsItemDivider()
                    Picker(
                        "ui.settings.lyrics.content.romanization_display_range",
                        selection:
                            $settings
                                .lyricsRomanizationDisplayMode
                    ) {
                        ForEach(
                            LyricsTranslationDisplayMode.allCases
                        ) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .settingFeedback(of: settings.lyricsRomanizationDisplayMode) { mode in
                        "\(L10n.string("ui.settings.lyrics.content.romanization_display_range"))：\(mode.title)"
                    }
                }

                if usesCustomAppleMusicPresentation,
                   settings.lyricsTranslationEnabled {
                    SettingsItemDivider()
                    Picker(
                        "ui.settings.lyrics.content.translation_display_range",
                        selection:
                            $settings
                                .lyricsTranslationDisplayMode
                    ) {
                        ForEach(
                            LyricsTranslationDisplayMode.allCases
                        ) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .settingFeedback(of: settings.lyricsTranslationDisplayMode) { mode in
                        "\(L10n.string("ui.settings.lyrics.content.translation_display_range"))：\(mode.title)"
                    }
                }
            }

            if usesCustomAppleMusicPresentation,
               settings.lyricsRomanizationEnabled {
                MeloXSettingsCard(
                    title: "ui.settings.lyrics.content.section.romanization_style"
                ) {
                    valueSlider(
                        title: L10n.string("ui.settings.lyrics.content.romanization_size"),
                        value: $settings.lyricsRomanizationFontScale,
                        range: 0.5...0.8,
                        step: 0.05,
                        valueText:
                            L10n.percent(settings.lyricsRomanizationFontScale),
                        feedbackText: { v in L10n.percent(v) }
                    )

                    SettingsItemDivider()
                    valueSlider(
                        title: L10n.string("ui.settings.lyrics.content.romanization_brightness"),
                        value: $settings.lyricsRomanizationOpacity,
                        range: 0.4...0.9,
                        step: 0.05,
                        valueText:
                            L10n.percent(settings.lyricsRomanizationOpacity),
                        feedbackText: { v in L10n.percent(v) }
                    )
                }
            }

            if usesCustomAppleMusicPresentation,
               settings.lyricsTranslationEnabled {
                MeloXSettingsCard(
                    title: "ui.settings.lyrics.content.section.translation_style"
                ) {
                    valueSlider(
                        title: L10n.string("ui.settings.lyrics.content.translation_size"),
                        value: $settings.lyricsTranslationFontScale,
                        range: 0.5...0.8,
                        step: 0.05,
                        valueText:
                            L10n.percent(settings.lyricsTranslationFontScale),
                        feedbackText: { v in L10n.percent(v) }
                    )

                    SettingsItemDivider()
                    valueSlider(
                        title: L10n.string("ui.settings.lyrics.content.translation_brightness"),
                        value: $settings.lyricsTranslationOpacity,
                        range: 0.4...0.9,
                        step: 0.05,
                        valueText:
                            L10n.percent(settings.lyricsTranslationOpacity),
                        feedbackText: { v in L10n.percent(v) }
                    )
                }
            }

            MeloXSettingsCard(
                title: "ui.settings.lyrics.content.section.source",
                footerText: L10n.string("ui.settings.lyrics.content.source.footer")
            ) {
                Picker(
                    "ui.settings.lyrics.content.default_source",
                    selection: $settings.lyricsSourcePreference
                ) {
                    ForEach(LyricSourcePreference.allCases) { preference in
                        Text(preference.title).tag(preference)
                    }
                }
                .settingFeedback(of: settings.lyricsSourcePreference) { preference in
                    "\(L10n.string("ui.settings.lyrics.content.default_source"))：\(preference.title)"
                }

                SettingsItemDivider()
                Toggle(
                    "ui.settings.lyrics.content.amll_source",
                    isOn: $settings.lyricsAMLLSourceEnabled
                )
                .settingFeedback(
                    of: settings.lyricsAMLLSourceEnabled,
                    name: L10n.string("ui.settings.lyrics.content.amll_source")
                )

                // Cyanic pipeline source toggles (fix175):
                // which of the five sources join the
                // automatic race (NetEase always attempts
                // when an ID resolves).
                SettingsItemDivider()
                Toggle(
                    "QQ 音乐歌词源",
                    isOn: $settings.lyricsQQMusicSourceEnabled
                )
                .settingFeedback(
                    of: settings.lyricsQQMusicSourceEnabled,
                    name: "QQ 音乐歌词源"
                )

                SettingsItemDivider()
                Toggle(
                    "酷狗歌词源",
                    isOn: $settings.lyricsKugouSourceEnabled
                )
                .settingFeedback(
                    of: settings.lyricsKugouSourceEnabled,
                    name: "酷狗歌词源"
                )

                SettingsItemDivider()
                Toggle(
                    "LRCLIB 歌词源",
                    isOn: $settings.lyricsLRCLIBSourceEnabled
                )
                .settingFeedback(
                    of: settings.lyricsLRCLIBSourceEnabled,
                    name: "LRCLIB 歌词源"
                )

            }

            MeloXSettingsCard(
                title: "ui.settings.lyrics.content.section.performer_layout",
                footerText: L10n.string("ui.settings.lyrics.content.duet_layout.footer")
            ) {
                Toggle(
                    "ui.settings.lyrics.content.duet_layout",
                    isOn: $settings.lyricsDuetLayoutEnabled
                )
                .settingFeedback(
                    of: settings.lyricsDuetLayoutEnabled,
                    name: L10n.string("ui.settings.lyrics.content.duet_layout")
                )

                // 对唱说话人推断（fix174）：无 TTML
                // agent 标记时按说话人前缀推断声部，
                // 修复管线读取此开关。
                SettingsItemDivider()
                Toggle(
                    "ui.settings.lyrics.content.duet_inference",
                    isOn: $settings.melismaSpeakerDuetInferenceEnabled
                )
                .settingFeedback(
                    of: settings.melismaSpeakerDuetInferenceEnabled,
                    name: L10n.string("ui.settings.lyrics.content.duet_inference")
                )
            }

            MeloXSettingsCard(
                title: "ui.settings.lyrics.content.section.content_filter",
                footerText: L10n.string("ui.settings.lyrics.content.obscenity_filter.footer")
            ) {
                // 敏感词过滤（fix174）：Melisma 渲染器
                // 按档位遮罩，设置直映射 obscenityFilter。
                Picker(
                    "ui.settings.lyrics.content.obscenity_filter",
                    selection: $settings.melismaObscenityFilter
                ) {
                    ForEach(MelismaObscenityFilterSetting.allCases) { filter in
                        Text(filter.title).tag(filter)
                    }
                }
                .settingFeedback(of: settings.melismaObscenityFilter) { filter in
                    "\(L10n.string("ui.settings.lyrics.content.obscenity_filter"))：\(filter.title)"
                }
            }

            MeloXSettingsCard(
                title: "ui.settings.lyrics.content.section.word_by_word",
                footerText: L10n.string("ui.settings.lyrics.content.word_by_word.footer")
            ) {
                Toggle(
                    "ui.settings.lyrics.content.official_word_by_word",
                    isOn: $settings.lyricsWordByWord
                )
                .settingFeedback(
                    of: settings.lyricsWordByWord,
                    name: L10n.string("ui.settings.lyrics.content.official_word_by_word")
                )

                SettingsItemDivider()
                Toggle(
                    "ui.settings.lyrics.content.pseudo_word_by_word",
                    isOn: $settings.lyricsPseudoWordByWord
                )
                .settingFeedback(
                    of: settings.lyricsPseudoWordByWord,
                    name: L10n.string("ui.settings.lyrics.content.pseudo_word_by_word")
                )
            }

            if usesWordByWordPresentation {
                if usesAppleMusic26Motion {
                    MeloXSettingsCard(
                        title: "ui.settings.lyrics.content.section.apple_music_word_by_word",
                        footerText: L10n.string("ui.settings.lyrics.content.long_tone_threshold.footer")
                    ) {
                        LabeledContent(L10n.string("ui.settings.lyrics.content.highlight_gradient"), value: L10n.format("ui.common.points", 30))
                        SettingsItemDivider()
                        LabeledContent(L10n.string("ui.settings.lyrics.content.syllable_lift"), value: L10n.format("ui.common.points", 2))
                        SettingsItemDivider()
                        LabeledContent(L10n.string("ui.settings.lyrics.content.glow_radius"), value: L10n.format("ui.common.points", 5))
                        SettingsItemDivider()
                        LabeledContent(L10n.string("ui.settings.lyrics.content.long_tone_maximum_emphasis"), value: "114%")

                        SettingsItemDivider()
                        valueSlider(
                            title: L10n.string("ui.settings.lyrics.content.netease_yrc_long_tone_threshold"),
                            value:
                                $settings
                                    .lyricsLongSyllableDurationThreshold,
                            range:
                                AppSettings
                                    .lyricsLongSyllableDurationThresholdRange,
                            step: 0.05,
                            valueText:
                                L10n.format("ui.common.seconds_two_decimals", settings.lyricsLongSyllableDurationThreshold),
                            feedbackText: { v in L10n.format("ui.common.seconds_two_decimals", v) }
                        )
                    }
                }

                if !usesAppleMusic26Motion {
                    MeloXSettingsCard(
                        title: "ui.settings.lyrics.content.section.highlight",
                        footerText: L10n.string("ui.settings.lyrics.content.highlight.footer")
                    ) {
                        Picker(
                            "ui.settings.lyrics.content.lift_mode",
                            selection: $settings.lyricsLiftMode
                        ) {
                            ForEach(LyricsLiftMode.allCases) { mode in
                                Text(mode.title).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                        .settingFeedback(of: settings.lyricsLiftMode) { mode in
                            "\(L10n.string("ui.settings.lyrics.content.lift_mode"))：\(mode.title)"
                        }

                        SettingsItemDivider()
                        valueSlider(
                            title: L10n.string("ui.settings.lyrics.content.highlight_gradient_width"),
                            value:
                                $settings.lyricsHighlightGradientWidth,
                            range:
                                AppSettings
                                    .lyricsHighlightGradientWidthRange,
                            step: 0.1,
                            valueText:
                                L10n.format("ui.common.character_widths", settings.lyricsHighlightGradientWidth),
                            feedbackText: { v in L10n.format("ui.common.character_widths", v) }
                        )

                        SettingsItemDivider()
                        valueSlider(
                            title: L10n.string("ui.settings.lyrics.content.gradient_reduction"),
                            value:
                                $settings
                                    .lyricsHighlightGradientReduction,
                            range:
                                AppSettings
                                    .lyricsHighlightGradientReductionRange,
                            step: 0.05,
                            valueText: settings
                                .lyricsHighlightGradientReduction
                                .formatted(
                                    .percent.precision(
                                        .fractionLength(0)
                                    )
                                    .locale(L10n.locale)
                                ),
                            feedbackText: { v in
                                v.formatted(
                                    .percent.precision(
                                        .fractionLength(0)
                                    )
                                    .locale(L10n.locale)
                                )
                            }
                        )
                    }

                    MeloXSettingsCard(
                        title: "ui.settings.lyrics.content.section.long_tone_glow",
                        footerText: L10n.string("ui.settings.lyrics.content.long_tone_glow.footer")
                    ) {
                        Picker(
                            "ui.settings.lyrics.content.long_tone_detection",
                            selection:
                                $settings
                                    .lyricsLongSyllableDetectionMode
                        ) {
                            ForEach(
                                LyricsLongSyllableDetectionMode.allCases
                            ) { mode in
                                Text(mode.title).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                        .settingFeedback(of: settings.lyricsLongSyllableDetectionMode) { mode in
                            "\(L10n.string("ui.settings.lyrics.content.long_tone_detection"))：\(mode.title)"
                        }

                        SettingsItemDivider()
                        valueSlider(
                            title: L10n.string("ui.settings.lyrics.content.long_tone_threshold"),
                            value:
                                $settings
                                    .lyricsLongSyllableDurationThreshold,
                            range:
                                AppSettings
                                    .lyricsLongSyllableDurationThresholdRange,
                            step: 0.05,
                            valueText:
                                L10n.format("ui.common.seconds_two_decimals", settings.lyricsLongSyllableDurationThreshold),
                            feedbackText: { v in L10n.format("ui.common.seconds_two_decimals", v) }
                        )

                        SettingsItemDivider()
                        valueSlider(
                            title: L10n.string("ui.settings.lyrics.content.long_tone_expansion"),
                            value:
                                $settings
                                    .lyricsLongToneExpansionAmount,
                            range:
                                AppSettings
                                    .lyricsLongToneExpansionAmountRange,
                            step: 0.01,
                            valueText: settings
                                .lyricsLongToneExpansionAmount
                                .formatted(
                                    .percent.precision(
                                        .fractionLength(0)
                                    )
                                    .locale(L10n.locale)
                                ),
                            feedbackText: { v in
                                v.formatted(
                                    .percent.precision(
                                        .fractionLength(0)
                                    )
                                    .locale(L10n.locale)
                                )
                            }
                        )

                        SettingsItemDivider()
                        Toggle(
                            "ui.settings.lyrics.content.glow_effect",
                            isOn: $settings.lyricsGlowEnabled
                        )
                        .settingFeedback(
                            of: settings.lyricsGlowEnabled,
                            name: L10n.string("ui.settings.lyrics.content.glow_effect")
                        )

                        if settings.lyricsGlowEnabled {
                            SettingsItemDivider()
                            Toggle(
                                "ui.settings.lyrics.content.glow_long_tones_only",
                                isOn:
                                    $settings
                                        .lyricsGlowLongSyllablesOnly
                            )
                            .settingFeedback(
                                of: settings.lyricsGlowLongSyllablesOnly,
                                name: L10n.string("ui.settings.lyrics.content.glow_long_tones_only")
                            )

                            valueSlider(
                                title: L10n.string("ui.settings.lyrics.content.glow_intensity"),
                                value: $settings.lyricsGlowIntensity,
                                range: 0.4...1.6,
                                step: 0.1,
                                valueText:
                                    settings.lyricsGlowIntensity
                                        .formatted(
                                            .number.precision(
                                                .fractionLength(1)
                                            )
                                            .locale(L10n.locale)
                                        ),
                                feedbackText: { v in
                                    v.formatted(
                                        .number.precision(
                                            .fractionLength(1)
                                        )
                                        .locale(L10n.locale)
                                    )
                                }
                            )
                        }
                    }
                }
            }
        }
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
#endif

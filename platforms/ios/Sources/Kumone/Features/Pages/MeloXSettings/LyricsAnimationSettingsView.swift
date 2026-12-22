import SwiftUI

#if os(iOS)
// MeloX LyricsAnimationSettingsView 移植：Form 分组改为 Echo 卡片
// 等价呈现（MeloXSettingsCard），绑定与逻辑原样。
struct LyricsAnimationSettingsView: View {
    @Environment(AppSettings.self) private var settings

    var body: some View {
        @Bindable var settings = settings
        @Bindable var appleMusicLyrics = settings.appleMusicLyrics

        MeloXSettingsScaffold(title: "ui.settings.lyrics.animation.title") {
            // F4-09：Melisma 渲染时的参数适用范围明示
            // （落定时间/回弹已映射到 Melisma 弹簧，
            // 级联延迟类滑杆仅作用于内置渲染器）。
            if settings.usesMelismaRenderer {
                MeloXSettingsCard(
                    footerText: "当前使用 MelismaKit 渲染：「落定时间」与「回弹」已映射到 Melisma 弹簧动画；级联延迟、追赶、缩放回弹与焦点变色类滑杆仅作用于内置渲染器，Melisma 下调整不生效。"
                ) {
                    Label("MelismaKit 动画参数", systemImage: "sparkles")
                }
            }

            MeloXSettingsCard(
                title: "ui.settings.lyrics.animation.section.performance",
                footerText: L10n.string("ui.settings.lyrics.animation.performance.footer")
            ) {
                Picker(
                    "ui.settings.lyrics.animation.refresh_rate",
                    selection: $settings.lyricsRefreshRate
                ) {
                    ForEach(LyricsRefreshRate.allCases) { refreshRate in
                        Text(refreshRate.title).tag(refreshRate)
                    }
                }
                .settingFeedback(of: settings.lyricsRefreshRate) { refreshRate in
                    "\(L10n.string("ui.settings.lyrics.animation.refresh_rate"))：\(refreshRate.title)"
                }

                SettingsItemDivider()
                Toggle(
                    "静止帧跳过",
                    isOn: $settings.lyricsStaticFrameSkipEnabled
                )
                .settingFeedback(
                    of: settings.lyricsStaticFrameSkipEnabled,
                    name: "静止帧跳过"
                )
            }

            if settings.lyricsStyle == .appleMusic,
               appleMusicLyrics.motionPreset == .custom {
                MeloXSettingsCard(
                    title: "ui.settings.lyrics.animation.section.movement",
                    footerText: L10n.string("ui.settings.lyrics.animation.movement.footer")
                ) {
                    valueSlider(
                        title: L10n.string("ui.settings.lyrics.animation.base_cascade_delay"),
                        value: $settings.lyricsFocusCascadeDelay,
                        range: AppSettings.lyricsFocusCascadeDelayRange,
                        step: 0.001,
                        valueText:
                            L10n.format("ui.common.milliseconds", Int((settings.lyricsFocusCascadeDelay * 1_000).rounded())),
                        feedbackText: { v in L10n.format("ui.common.milliseconds", Int((v * 1_000).rounded())) }
                    )

                    SettingsItemDivider()
                    valueSlider(
                        title: L10n.string("ui.settings.lyrics.animation.cascade_increment"),
                        value: $settings.lyricsFocusCascadeDelayIncrease,
                        range:
                            AppSettings
                                .lyricsFocusCascadeDelayIncreaseRange,
                        step: 0.001,
                        valueText:
                            L10n.format("ui.common.milliseconds_per_line", Int((settings.lyricsFocusCascadeDelayIncrease * 1_000).rounded())),
                        feedbackText: { v in L10n.format("ui.common.milliseconds_per_line", Int((v * 1_000).rounded())) }
                    )

                    SettingsItemDivider()
                    valueSlider(
                        title: L10n.string("ui.settings.lyrics.animation.following_delay"),
                        value: $settings.lyricsFocusCascadeFollowingDelay,
                        range:
                            AppSettings
                                .lyricsFocusCascadeFollowingDelayRange,
                        step: 0.001,
                        valueText:
                            L10n.format("ui.common.milliseconds", Int((settings.lyricsFocusCascadeFollowingDelay * 1_000).rounded())),
                        feedbackText: { v in L10n.format("ui.common.milliseconds", Int((v * 1_000).rounded())) }
                    )

                    SettingsItemDivider()
                    valueSlider(
                        title: L10n.string("ui.settings.lyrics.animation.catch_up_ratio"),
                        value: $settings.lyricsFocusCascadeCatchUpRatio,
                        range:
                            AppSettings
                                .lyricsFocusCascadeCatchUpRatioRange,
                        step: 0.01,
                        valueText:
                            L10n.percent(settings.lyricsFocusCascadeCatchUpRatio),
                        feedbackText: { v in L10n.percent(v) }
                    )

                    SettingsItemDivider()
                    valueSlider(
                        title: L10n.string("ui.settings.lyrics.animation.chase_speed_gradient"),
                        value:
                            $settings
                                .lyricsFocusCascadeChaseSpeedGradient,
                        range:
                            AppSettings
                                .lyricsFocusCascadeChaseSpeedGradientRange,
                        step: 0.01,
                        valueText:
                            L10n.percent(settings.lyricsFocusCascadeChaseSpeedGradient),
                        feedbackText: { v in L10n.percent(v) }
                    )

                    SettingsItemDivider()
                    valueSlider(
                        title: L10n.string("ui.settings.lyrics.animation.settle_duration"),
                        value: $settings.lyricsFocusCascadeDuration,
                        range:
                            AppSettings
                                .lyricsFocusCascadeDurationRange,
                        step: 0.01,
                        valueText:
                            L10n.format("ui.common.seconds_two_decimals", settings.lyricsFocusCascadeDuration),
                        feedbackText: { v in L10n.format("ui.common.seconds_two_decimals", v) }
                    )

                    SettingsItemDivider()
                    valueSlider(
                        title: L10n.string("ui.settings.lyrics.animation.snap_threshold"),
                        value: $settings.lyricsFocusSnapThreshold,
                        range: AppSettings.lyricsFocusSnapThresholdRange,
                        step: 0.001,
                        valueText:
                            L10n.format("ui.common.milliseconds", Int((settings.lyricsFocusSnapThreshold * 1_000).rounded())),
                        feedbackText: { v in L10n.format("ui.common.milliseconds", Int((v * 1_000).rounded())) }
                    )
                }

                MeloXSettingsCard(
                    title: "ui.settings.lyrics.animation.section.bounce_focus",
                    footerText: L10n.string("ui.settings.lyrics.animation.bounce_focus.footer")
                ) {
                    Toggle(
                        "ui.settings.lyrics.animation.enable_movement_bounce",
                        isOn:
                            $settings
                                .lyricsFocusCascadeBounceEnabled
                    )
                    .settingFeedback(
                        of: settings.lyricsFocusCascadeBounceEnabled,
                        name: L10n.string("ui.settings.lyrics.animation.enable_movement_bounce")
                    )

                    if settings.lyricsFocusCascadeBounceEnabled {
                        SettingsItemDivider()
                        valueSlider(
                            title: L10n.string("ui.settings.lyrics.animation.maximum_bounce"),
                            value: $settings.lyricsFocusCascadeBounce,
                            range:
                                AppSettings
                                    .lyricsFocusCascadeBounceRange,
                            step: 0.01,
                            valueText:
                                L10n.percent(settings.lyricsFocusCascadeBounce),
                            feedbackText: { v in L10n.percent(v) }
                        )

                        valueSlider(
                            title: L10n.string("ui.settings.lyrics.animation.bounce_gradient"),
                            value:
                                $settings
                                    .lyricsFocusCascadeBounceGradient,
                            range:
                                AppSettings
                                    .lyricsFocusCascadeBounceGradientRange,
                            step: 0.01,
                            valueText:
                                L10n.percent(settings.lyricsFocusCascadeBounceGradient),
                            feedbackText: { v in L10n.percent(v) }
                        )
                    }

                    SettingsItemDivider()
                    Toggle(
                        "ui.settings.lyrics.animation.enable_scale_bounce",
                        isOn:
                            $settings
                                .lyricsFocusScaleBounceEnabled
                    )
                    .settingFeedback(
                        of: settings.lyricsFocusScaleBounceEnabled,
                        name: L10n.string("ui.settings.lyrics.animation.enable_scale_bounce")
                    )

                    if settings.lyricsFocusScaleBounceEnabled {
                        SettingsItemDivider()
                        valueSlider(
                            title: L10n.string("ui.settings.lyrics.animation.scale_bounce_duration"),
                            value:
                                $settings
                                    .lyricsFocusScaleBounceDuration,
                            range:
                                AppSettings
                                    .lyricsFocusScaleBounceDurationRange,
                            step: 0.01,
                            valueText:
                                L10n.format("ui.common.seconds_two_decimals", settings.lyricsFocusScaleBounceDuration),
                            feedbackText: { v in L10n.format("ui.common.seconds_two_decimals", v) }
                        )

                        valueSlider(
                            title: L10n.string("ui.settings.lyrics.animation.scale_bounce_elasticity"),
                            value: $settings.lyricsFocusScaleBounce,
                            range:
                                AppSettings
                                    .lyricsFocusScaleBounceRange,
                            step: 0.01,
                            valueText:
                                L10n.percent(settings.lyricsFocusScaleBounce),
                            feedbackText: { v in L10n.percent(v) }
                        )
                    }

                    SettingsItemDivider()
                    valueSlider(
                        title: L10n.string("ui.settings.lyrics.animation.focus_color_lead"),
                        value: $settings.lyricsFocusColorLeadTime,
                        range:
                            AppSettings
                                .lyricsFocusColorLeadTimeRange,
                        step: 0.005,
                        valueText:
                            L10n.format("ui.common.milliseconds", Int((settings.lyricsFocusColorLeadTime * 1_000).rounded())),
                        feedbackText: { v in L10n.format("ui.common.milliseconds", Int((v * 1_000).rounded())) }
                    )
                }
            } else if settings.lyricsStyle == .appleMusic {
                MeloXSettingsCard(
                    title: "ui.settings.lyrics.animation.section.apple_music_parameters",
                    footerText: L10n.string("ui.settings.lyrics.animation.apple_music.footer")
                ) {
                    LabeledContent(
                        L10n.string("ui.settings.lyrics.animation.forward_line_delay"),
                        value: L10n.format("ui.common.milliseconds", 50)
                    )
                    SettingsItemDivider()
                    LabeledContent(
                        L10n.string("ui.settings.lyrics.animation.reverse_line_delay"),
                        value: L10n.format("ui.common.milliseconds", 25)
                    )
                    SettingsItemDivider()
                    LabeledContent(
                        L10n.string("ui.settings.lyrics.animation.line_change_spring"),
                        value: "1 / 100 / 18"
                    )
                    SettingsItemDivider()
                    LabeledContent(
                        L10n.string("ui.settings.lyrics.animation.precise_word_line"),
                        value: L10n.string("ui.settings.lyrics.animation.dynamic_line_interval")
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

import SwiftUI
import MelismaFormats

#if os(iOS)
// MeloX LyricsAppearanceSettingsView 移植：Form 分组改为 Echo 卡片
// 等价呈现（MeloXSettingsCard），绑定与逻辑原样。
struct LyricsAppearanceSettingsView: View {
    @Environment(AppSettings.self) private var settings

    var body: some View {
        @Bindable var settings = settings
        @Bindable var appleMusicLyrics = settings.appleMusicLyrics
        @Bindable var interlude = settings.lyricsInterlude

        MeloXSettingsScaffold(title: "ui.settings.lyrics.appearance.title") {
            MeloXSettingsCard(
                title: "ui.settings.lyrics.appearance.section.style",
                footerText: styleDescription
            ) {
                Picker("ui.settings.lyrics.appearance.style", selection: $settings.lyricsStyle) {
                    ForEach(LyricsStyle.allCases) { style in
                        Label(style.title, systemImage: style.systemImage)
                            .tag(style)
                    }
                }
                .settingFeedback(of: settings.lyricsStyle) { style in
                    "\(L10n.string("ui.settings.lyrics.appearance.style"))：\(style.title)"
                }

                if settings.lyricsStyle == .appleMusic {
                    SettingsItemDivider()
                    Toggle(isOn: $settings.usesMelismaRenderer) {
                        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                            Text(verbatim: "MelismaKit")
                            Text("ui.settings.lyrics.appearance.melisma.description")
                                .font(AppFont.font(.caption))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .settingFeedback(of: settings.usesMelismaRenderer, name: "MelismaKit")
                    Toggle(isOn: $settings.melismaFormatsRepairEnabled) {
                        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                            Text(verbatim: "歌词解析修复")
                            Text(verbatim: "取词后经 MelismaFormats 修复时间与结构、合并双语辅轨；失败时自动回退原始歌词。")
                                .font(AppFont.font(.caption))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .settingFeedback(of: settings.melismaFormatsRepairEnabled, name: "歌词解析修复")
                    if settings.melismaFormatsRepairEnabled {
                        Toggle("清洗制作信息行", isOn: $settings.melismaStripCreditLines)
                            .settingFeedback(of: settings.melismaStripCreditLines, name: "清洗制作信息行")
                    }
                    Menu {
                        Button("复制为 LRC") { copyLyricsExport(.lrc) }
                        Button("复制为 LRC-A2（逐字）") { copyLyricsExport(.lrcA2) }
                        Button("复制为 TTML") { copyLyricsExport(.ttml) }
                    } label: {
                        Label("导出当前歌词", systemImage: "square.and.arrow.up.on.square")
                    }
                    .disabled(PlayerService.shared.lyricsStore.lyrics.isEmpty)
                    Picker(
                        "ui.settings.lyrics.appearance.motion_preset",
                        selection: $appleMusicLyrics.motionPreset
                    ) {
                        ForEach(AppleMusicLyricsMotionPreset.allCases) {
                            preset in
                            Text(preset.title).tag(preset)
                        }
                    }
                    .settingFeedback(of: appleMusicLyrics.motionPreset) { preset in
                        "\(L10n.string("ui.settings.lyrics.appearance.motion_preset"))：\(preset.title)"
                    }
                }
            }

            MeloXSettingsCard(
                title: "ui.settings.lyrics.appearance.section.typography",
                footerText: typographyDescription
            ) {
                if appleMusicLyrics.usesAppleMusic26Motion,
                   settings.lyricsStyle == .appleMusic {
                    LabeledContent(
                        L10n.string("ui.settings.lyrics.appearance.body_font_size"),
                        value: L10n.format("ui.common.points", 36)
                    )
                    LabeledContent(
                        L10n.string("ui.settings.lyrics.appearance.font_weight"),
                        value: L10n.string("ui.settings.font_weight.bold")
                    )
                } else {
                    valueSlider(
                        title: L10n.string("ui.settings.lyrics.appearance.font_size"),
                        value: $settings.lyricsFontSize,
                        range: 20...36,
                        step: 1,
                        valueText: L10n.format("ui.common.points", Int(settings.lyricsFontSize)),
                        feedbackText: { v in L10n.format("ui.common.points", Int(v)) }
                    )

                    Picker(
                        "ui.settings.lyrics.appearance.font_weight",
                        selection: $settings.lyricsFontWeight
                    ) {
                        ForEach(LyricsFontWeight.allCases) { weight in
                            Text(weight.title).tag(weight)
                        }
                    }
                    .settingFeedback(of: settings.lyricsFontWeight) { weight in
                        "\(L10n.string("ui.settings.lyrics.appearance.font_weight"))：\(weight.title)"
                    }
                }
            }

            if settings.lyricsStyle == .appleMusic {
                MeloXSettingsCard(
                    title: "ui.settings.lyrics.appearance.section.apple_music_layout",
                    footerText: interludeDescription
                ) {
                    Picker(
                        "ui.settings.lyrics.appearance.intro_interlude",
                        selection: $interlude.mode
                    ) {
                        ForEach(
                            LyricsInterludePresentationMode.allCases
                        ) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .settingFeedback(of: interlude.mode) { mode in
                        "\(L10n.string("ui.settings.lyrics.appearance.intro_interlude"))：\(mode.title)"
                    }

                    if interlude.mode == .automatic {
                        SettingsItemDivider()
                        valueSlider(
                            title: L10n.string("ui.settings.lyrics.appearance.minimum_lrc_gap"),
                            value:
                                $interlude
                                    .minimumInferredGapDuration,
                            range:
                                LyricsInterludePreferences
                                    .inferredGapDurationRange,
                            step: 0.5,
                            valueText:
                                L10n.format("ui.common.seconds_decimal", interlude.minimumInferredGapDuration),
                            feedbackText: { v in L10n.format("ui.common.seconds_decimal", v) }
                        )
                    }

                    if appleMusicLyrics.motionPreset == .custom {
                        SettingsItemDivider()
                        valueSlider(
                            title: L10n.string("ui.settings.lyrics.appearance.current_line_scale"),
                            value: $settings.lyricsCurrentLineScale,
                            range: AppSettings.lyricsCurrentLineScaleRange,
                            step: 0.01,
                            valueText:
                                L10n.percent(settings.lyricsCurrentLineScale),
                            feedbackText: { v in L10n.percent(v) }
                        )

                        valueSlider(
                            title: L10n.string("ui.settings.lyrics.appearance.line_spacing"),
                            value: $settings.lyricsLineSpacing,
                            range: 12...36,
                            step: 1,
                            valueText:
                                Int(settings.lyricsLineSpacing).formatted(
                                    .number.locale(L10n.locale)
                                ),
                            feedbackText: { v in
                                Int(v).formatted(
                                    .number.locale(L10n.locale)
                                )
                            }
                        )
                    } else {
                        LabeledContent(L10n.string("ui.settings.lyrics.appearance.unfocused_scale"), value: "98%")
                        LabeledContent(L10n.string("ui.settings.lyrics.appearance.line_spacing"), value: L10n.format("ui.common.points", 25))
                        LabeledContent(L10n.string("ui.settings.lyrics.appearance.paragraph_spacing"), value: L10n.format("ui.common.points", 39))
                        LabeledContent(L10n.string("ui.settings.lyrics.appearance.first_line_position"), value: L10n.format("ui.common.points", 60))
                        LabeledContent(L10n.string("ui.settings.lyrics.appearance.focus_vertical_position"), value: L10n.format("ui.common.from_top_percent", 12))
                    }

                    if appleMusicLyrics.motionPreset == .custom {
                        SettingsItemDivider()
                        valueSlider(
                            title: L10n.string("ui.settings.lyrics.appearance.focus_vertical_position"),
                            value: $settings.lyricsFocusPosition,
                            range: AppSettings.lyricsFocusPositionRange,
                            step: 0.01,
                            valueText:
                                L10n.format("ui.common.from_top_percent", Int(settings.lyricsFocusPosition * 100)),
                            feedbackText: { v in L10n.format("ui.common.from_top_percent", Int(v * 100)) }
                        )
                    }
                }

                MeloXSettingsCard(
                    title: "ui.settings.lyrics.appearance.section.apple_music_focus",
                    footerText: L10n.string("ui.settings.lyrics.appearance.focus.footer")
                ) {
                    if appleMusicLyrics.motionPreset == .custom {
                        valueSlider(
                            title: L10n.string("ui.settings.lyrics.appearance.base_blur"),
                            value: $settings.lyricsBlurIntensity,
                            range: 0...2,
                            step: 0.1,
                            valueText:
                                settings.lyricsBlurIntensity.formatted(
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
                    } else {
                        LabeledContent(L10n.string("ui.settings.lyrics.appearance.unfocused_blur"), value: L10n.format("ui.common.points", 3))
                        LabeledContent(L10n.string("ui.settings.lyrics.appearance.maximum_blur"), value: L10n.format("ui.common.points", 4))
                    }

                    SettingsItemDivider()
                    Toggle(
                        appleMusicLyrics.usesAppleMusic26Motion
                            ? L10n.string("ui.settings.lyrics.appearance.clear_blur_browsing")
                            : L10n.string("ui.settings.lyrics.appearance.uniform_dimming_browsing"),
                        isOn:
                            $settings
                                .lyricsUsesUniformDimmingWhileBrowsing
                    )
                    .settingFeedback(
                        of: settings.lyricsUsesUniformDimmingWhileBrowsing,
                        name: appleMusicLyrics.usesAppleMusic26Motion
                            ? L10n.string("ui.settings.lyrics.appearance.clear_blur_browsing")
                            : L10n.string("ui.settings.lyrics.appearance.uniform_dimming_browsing")
                    )

                    if appleMusicLyrics.motionPreset == .custom {
                        SettingsItemDivider()
                        valueSlider(
                            title: L10n.string("ui.settings.lyrics.appearance.distance_blur_scale"),
                            value: $settings.lyricsDistanceBlurScale,
                            range: AppSettings.lyricsDistanceBlurScaleRange,
                            step: 0.05,
                            valueText:
                                L10n.percent(settings.lyricsDistanceBlurScale),
                            feedbackText: { v in L10n.percent(v) }
                        )

                        valueSlider(
                            title: L10n.string("ui.settings.lyrics.appearance.hidden_ui_blur_scale"),
                            value:
                                $settings
                                    .lyricsHiddenInterfaceBlurScale,
                            range: AppSettings.lyricsDistanceBlurScaleRange,
                            step: 0.05,
                            valueText:
                                L10n.percent(settings.lyricsHiddenInterfaceBlurScale),
                            feedbackText: { v in L10n.percent(v) }
                        )
                    }

                    if appleMusicLyrics.motionPreset == .custom {
                        SettingsItemDivider()
                        valueSlider(
                            title: L10n.string("ui.settings.lyrics.appearance.unfocused_dimming"),
                            value: $settings.lyricsDimAmount,
                            range: 0...1,
                            step: 0.1,
                            valueText:
                                L10n.percent(settings.lyricsDimAmount),
                            feedbackText: { v in L10n.percent(v) }
                        )
                    } else {
                        LabeledContent(L10n.string("ui.settings.lyrics.appearance.unfocused_text"), value: "17.5%")
                        LabeledContent(L10n.string("ui.settings.lyrics.appearance.upcoming_text"), value: "35%")
                    }
                }
            }
        }
    }

    /// MelismaFormats 导出：当前歌词序列化为 LRC /
    /// LRC-A2 / TTML 并复制到剪贴板。
    private func copyLyricsExport(_ format: LyricsExportFormat) {
        let player = PlayerService.shared
        let lines = player.lyricsStore.lyrics
        let duration = TimeInterval(
            max(player.currentTrack?.durationMS ?? 0, 0)
        ) / 1000
        guard let text = MelismaFormatsBridge.exportText(
            lines: lines,
            duration: duration,
            format: format
        ) else {
            FeedbackCenter.shared.show("歌词导出失败", kind: .failure)
            return
        }
        UIPasteboard.general.string = text
        let formatName: String
        switch format {
        case .lrc: formatName = "LRC"
        case .lrcA2: formatName = "LRC-A2"
        case .ttml: formatName = "TTML"
        }
        FeedbackCenter.shared.show(
            "已复制 \(formatName) 歌词",
            kind: .success
        )
    }

    private var styleDescription: String {
        guard settings.lyricsStyle == .appleMusic else {
            return settings.lyricsStyle.description
        }
        return settings.lyricsStyle.description
            + "\n"
            + settings.appleMusicLyrics.motionPreset.description
    }

    private var typographyDescription: String {
        if settings.lyricsStyle == .appleMusic,
           settings.appleMusicLyrics.usesAppleMusic26Motion {
            return L10n.string("ui.settings.lyrics.appearance.typography.footer.fixed")
        }
        return L10n.string("ui.settings.lyrics.appearance.typography.footer")
    }

    private var interludeDescription: String {
        L10n.format(
            "ui.settings.lyrics.appearance.interlude.footer",
            settings.lyricsInterlude.mode.description
        )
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

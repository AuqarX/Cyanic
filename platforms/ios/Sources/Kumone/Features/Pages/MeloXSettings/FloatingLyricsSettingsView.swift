import SwiftUI

#if os(iOS)
// MeloX FloatingLyricsSettingsView 移植：Form 分组改为 Echo 卡片
// 等价呈现（MeloXSettingsCard），绑定与逻辑原样。
struct FloatingLyricsSettingsView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(FloatingLyricsController.self) private var floatingLyrics
    @State private var searchQuery = ""

    private func cardMatches(_ keywords: String) -> Bool {
        meloXSettingsMatches(query: searchQuery, keywords: keywords)
    }

    private var anyCardMatches: Bool {
        cardMatches(L10n.string("ui.common.display") + " " + L10n.string("ui.settings.floating_lyrics.pip") + " " + L10n.string("ui.settings.floating_lyrics.text_size"))
            || cardMatches(L10n.string("ui.settings.floating_lyrics.usage.section"))
    }

    var body: some View {
        @Bindable var preferences = settings.floatingLyrics

        MeloXSettingsScaffold(title: "ui.settings.catalog.floating.title", searchQuery: $searchQuery) {
            if !anyCardMatches {
                MeloXSettingsNoMatchText()
            }
            if cardMatches(L10n.string("ui.common.display") + " " + L10n.string("ui.settings.floating_lyrics.pip") + " " + L10n.string("ui.settings.floating_lyrics.text_size")) {
            MeloXSettingsCard(
                title: "ui.common.display",
                footerText: L10n.string("ui.settings.floating_lyrics.display.footer")
            ) {
                LabeledContent(
                    L10n.string("ui.settings.floating_lyrics.pip"),
                    value: floatingLyrics.isSupported
                        ? L10n.string("ui.common.supported")
                        : L10n.string("ui.common.unsupported")
                )

                SettingsItemDivider()
                Toggle(
                    "ui.settings.floating_lyrics.show_translation",
                    isOn: $preferences.showsTranslation
                )
                .settingFeedback(
                    of: preferences.showsTranslation,
                    name: L10n.string("ui.settings.floating_lyrics.show_translation")
                )
                SettingsItemDivider()
                Toggle(
                    "ui.settings.floating_lyrics.show_next",
                    isOn: $preferences.showsNextLine
                )
                .settingFeedback(
                    of: preferences.showsNextLine,
                    name: L10n.string("ui.settings.floating_lyrics.show_next")
                )

                SettingsItemDivider()
                VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                    LabeledContent(
                        L10n.string("ui.settings.floating_lyrics.text_size"),
                        value: L10n.percent(preferences.fontScale)
                    )
                    Slider(
                        value: $preferences.fontScale,
                        in: FloatingLyricsPreferences.fontScaleRange,
                        step: 0.05
                    ) { editing in
                        if !editing {
                            FeedbackCenter.shared.show(
                                "\(L10n.string("ui.settings.floating_lyrics.text_size"))：\(L10n.percent(settings.floatingLyrics.fontScale))",
                                kind: .success
                            )
                        }
                    }
                    .accessibilityLabel("ui.settings.floating_lyrics.text_size.accessibility")
                }
            }

            }

            if cardMatches(L10n.string("ui.settings.floating_lyrics.usage.section")) {
            MeloXSettingsCard(
                title: "ui.settings.floating_lyrics.usage.section"
            ) {
                Label(
                    "ui.settings.floating_lyrics.usage.description",
                    systemImage: "pip"
                )
                .fixedSize(horizontal: false, vertical: true)
            }
            }
        }
    }
}
#endif

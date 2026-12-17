import SwiftUI

#if os(iOS)
// MeloX LyricsSettingsView 移植：Form 分组改为 Echo 卡片等价呈现
// （MeloXSettingsListCard + MeloXSettingsNavRowLabel），绑定与逻辑原样。
struct LyricsSettingsView: View {
    @Environment(AppSettings.self) private var settings
    @State private var searchQuery = ""

    private func rowMatches(titleKey: String, subtitleKey: String) -> Bool {
        meloXSettingsMatches(
            query: searchQuery,
            keywords: L10n.string(titleKey) + " " + L10n.string(subtitleKey)
        )
    }

    private var anyRowMatches: Bool {
        rowMatches(titleKey: "ui.settings.lyrics.appearance.title", subtitleKey: "ui.settings.lyrics.appearance.subtitle")
            || rowMatches(titleKey: "ui.settings.lyrics.content.title", subtitleKey: "ui.settings.lyrics.content.subtitle")
            || rowMatches(titleKey: "ui.settings.lyrics.interaction.title", subtitleKey: "ui.settings.lyrics.interaction.subtitle")
            || rowMatches(titleKey: "ui.settings.lyrics.animation.title", subtitleKey: "ui.settings.lyrics.animation.subtitle")
    }

    var body: some View {
        MeloXSettingsScaffold(title: "ui.settings.lyrics.title", searchQuery: $searchQuery) {
            if !anyRowMatches {
                MeloXSettingsNoMatchText()
            }
            if anyRowMatches {
            MeloXSettingsListCard(
                title: "ui.settings.lyrics.section.portrait",
                footerText: L10n.format(
                    "ui.settings.lyrics.footer",
                    settings.lyricsStyle.title
                )
            ) {
                let showAppearance = rowMatches(titleKey: "ui.settings.lyrics.appearance.title", subtitleKey: "ui.settings.lyrics.appearance.subtitle")
                let showContent = rowMatches(titleKey: "ui.settings.lyrics.content.title", subtitleKey: "ui.settings.lyrics.content.subtitle")
                let showInteraction = rowMatches(titleKey: "ui.settings.lyrics.interaction.title", subtitleKey: "ui.settings.lyrics.interaction.subtitle")
                let showAnimation = rowMatches(titleKey: "ui.settings.lyrics.animation.title", subtitleKey: "ui.settings.lyrics.animation.subtitle")

                if showAppearance {
                    NavigationLink {
                        LyricsAppearanceSettingsView()
                    } label: {
                        MeloXSettingsNavRowLabel(
                            title: "ui.settings.lyrics.appearance.title",
                            subtitle: "ui.settings.lyrics.appearance.subtitle",
                            systemImage: "textformat.size"
                        )
                    }
                    .buttonStyle(.plain)
                }

                if showContent {
                    if showAppearance {
                        MeloXSettingsRowDivider()
                    }
                    NavigationLink {
                        LyricsContentSettingsView()
                    } label: {
                        MeloXSettingsNavRowLabel(
                            title: "ui.settings.lyrics.content.title",
                            subtitle: "ui.settings.lyrics.content.subtitle",
                            systemImage: "character.book.closed"
                        )
                    }
                    .buttonStyle(.plain)
                }

                if showInteraction {
                    if showAppearance || showContent {
                        MeloXSettingsRowDivider()
                    }
                    NavigationLink {
                        LyricsInteractionSettingsView()
                    } label: {
                        MeloXSettingsNavRowLabel(
                            title: "ui.settings.lyrics.interaction.title",
                            subtitle: "ui.settings.lyrics.interaction.subtitle",
                            systemImage: "hand.tap"
                        )
                    }
                    .buttonStyle(.plain)
                }

                if showAnimation {
                    if showAppearance || showContent || showInteraction {
                        MeloXSettingsRowDivider()
                    }
                    NavigationLink {
                        LyricsAnimationSettingsView()
                    } label: {
                        MeloXSettingsNavRowLabel(
                            title: "ui.settings.lyrics.animation.title",
                            subtitle: "ui.settings.lyrics.animation.subtitle",
                            systemImage: "sparkles"
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            }
        }
    }
}
#endif

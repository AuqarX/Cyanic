import SwiftUI

#if os(iOS)
// MeloX LyricsSettingsView 移植：Form 分组改为 Echo 卡片等价呈现
// （MeloXSettingsListCard + MeloXSettingsNavRowLabel），绑定与逻辑原样。
struct LyricsSettingsView: View {
    @Environment(AppSettings.self) private var settings

    var body: some View {
        MeloXSettingsScaffold(title: "ui.settings.lyrics.title") {
            MeloXSettingsListCard(
                title: "ui.settings.lyrics.section.portrait",
                footerText: L10n.format(
                    "ui.settings.lyrics.footer",
                    settings.lyricsStyle.title
                )
            ) {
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

                MeloXSettingsRowDivider()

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

                MeloXSettingsRowDivider()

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

                MeloXSettingsRowDivider()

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
#endif

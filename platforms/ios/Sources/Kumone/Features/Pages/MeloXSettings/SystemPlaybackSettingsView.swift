import SwiftUI
import UIKit

#if os(iOS)
// MeloX SystemPlaybackSettingsView 移植（系统歌词显示页，含
// systemNowPlayingLyrics 格式设置、歌词通知与实时活动入口）：
// Form 分组改为 Echo 卡片等价呈现（MeloXSettingsCard），绑定与
// 逻辑原样。Echo 锁屏外观设置（沉浸封面 / 动态效果 / 低分辨率）
// 非歌词设置，经 trailing 附加在本页下方（由 SettingsView 注入）。
struct SystemPlaybackSettingsView<Trailing: View>: View {
    @Environment(AppSettings.self) private var settings
    @Environment(PlayerStore.self) private var player
    @Environment(LyricsNotificationController.self)
    private var notifications
    @Environment(\.openURL) private var openURL

    @State private var showsNotificationPermissionAlert =
        false

    @ViewBuilder var trailing: () -> Trailing

    init(@ViewBuilder trailing: @escaping () -> Trailing = { EmptyView() }) {
        self.trailing = trailing
    }

    var body: some View {
        @Bindable var settings = settings

        MeloXSettingsScaffold(title: "ui.settings.catalog.system_lyrics.title") {
            MeloXSettingsCard(
                footerText: L10n.string("ui.settings.system_favorite.footer")
            ) {
                Toggle("ui.settings.system_favorite.enabled", isOn: $settings.systemFavoriteCommandEnabled)
            }

            if #available(iOS 26.0, *) {
                MeloXSettingsCard(
                    footerText: L10n.string("ui.settings.lock_screen_artwork.footer")
                ) {
                    Toggle(
                        "ui.settings.lock_screen_artwork.enabled",
                        isOn: $settings.lockScreenFullScreenArtworkEnabled
                    )
                }
            }

            MeloXSettingsCard(
                title: "ui.settings.system_lyrics.now_playing.section",
                footerText: L10n.string("ui.settings.system_lyrics.now_playing.footer")
            ) {
                Toggle(
                    "ui.settings.system_lyrics.enabled",
                    isOn: $settings.systemNowPlayingLyricsEnabled
                )

                if settings.systemNowPlayingLyricsEnabled {
                    LabeledContent("ui.settings.system_lyrics.title_format") {
                        formatField(
                            L10n.string("ui.settings.system_lyrics.title_format"),
                            text:
                                $settings
                                    .systemNowPlayingLyricsTitleFormat
                        )
                    }

                    LabeledContent("ui.settings.system_lyrics.subtitle_format") {
                        formatField(
                            L10n.string("ui.settings.system_lyrics.subtitle_format"),
                            text:
                                $settings
                                    .systemNowPlayingLyricsSubtitleFormat
                        )
                    }
                }
            }

            MeloXSettingsCard(
                title: "ui.settings.lyrics_notification.title",
                footerText: L10n.string("ui.settings.lyrics_notification.summary")
            ) {
                Toggle(
                    "ui.settings.lyrics_notification.title",
                    isOn: lyricsNotificationEnabledBinding
                )
                .disabled(
                    notifications.isRequestingAuthorization
                )

                if settings.lyricsNotifications.isEnabled {
                    NavigationLink {
                        LyricsNotificationSettingsView()
                    } label: {
                        MeloXSettingsLinkRowLabel(
                            title: "ui.settings.lyrics_notification.settings",
                            systemImage: "bell.badge"
                        )
                    }
                    .buttonStyle(.plain)

                    if notifications.authorizationStatus
                        == .denied {
                        Label(
                            "ui.settings.lyrics_notification.permission_disabled",
                            systemImage: "bell.slash.fill"
                        )
                        .foregroundStyle(.red)
                    }
                }
            }

            MeloXSettingsCard(
                title: "ui.settings.live_activity.section"
            ) {
                Toggle(
                    "ui.settings.live_activity.enabled_experimental",
                    isOn: $settings.lyricsLiveActivityEnabled
                )

                if settings.lyricsLiveActivityEnabled {
                    NavigationLink {
                        LyricsLiveActivitySettingsView()
                    } label: {
                        MeloXSettingsLinkRowLabel(
                            title: "ui.settings.live_activity.settings",
                            systemImage: "waveform.and.magnifyingglass"
                        )
                    }
                    .buttonStyle(.plain)
                }
            } footer: {
                VStack(alignment: .leading, spacing: 8) {
                    Label(
                        "ui.settings.live_activity.warning.title",
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .foregroundStyle(.orange)

                    Text("ui.settings.live_activity.warning.system_footer")
                }
            }

            MeloXSettingsCard(
                title: "ui.settings.lyrics_format.section"
            ) {
                Text("ui.settings.lyrics_format.footer")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            trailing()
        }
        .task {
            await notifications.refreshAuthorizationStatus()
        }
        .onChange(of: settings.systemNowPlayingLyricsEnabled) {
            player.applySystemNowPlayingLyricsPreference()
        }
        .onChange(of: settings.lockScreenFullScreenArtworkEnabled) {
            player.applyLockScreenArtworkPreference()
        }
        .onChange(of: settings.systemNowPlayingLyricsTitleFormat) {
            player.applySystemNowPlayingLyricsPreference()
        }
        .onChange(of: settings.systemNowPlayingLyricsSubtitleFormat) {
            player.applySystemNowPlayingLyricsPreference()
        }
        .onChange(of: settings.lyricsLiveActivityEnabled) {
            player.applyLyricsLiveActivityPreference()
        }
        .alert(
            "ui.settings.lyrics_notification.enable_failed.title",
            isPresented:
                $showsNotificationPermissionAlert
        ) {
            Button("ui.common.open_system_settings") {
                openNotificationSettings()
            }
            Button("ui.common.cancel", role: .cancel) {}
        } message: {
            Text("ui.settings.lyrics_notification.permission_required")
        }
    }

    private var lyricsNotificationEnabledBinding:
        Binding<Bool>
    {
        Binding {
            settings.lyricsNotifications.isEnabled
        } set: { isEnabled in
            if !isEnabled {
                settings.lyricsNotifications.isEnabled = false
                player.applyLyricsNotificationPreference()
                return
            }

            Task { @MainActor in
                guard await notifications
                    .requestAuthorization() else {
                    settings.lyricsNotifications.isEnabled =
                        false
                    showsNotificationPermissionAlert = true
                    return
                }
                settings.lyricsNotifications.isEnabled = true
                player.applyLyricsNotificationPreference()
            }
        }
    }

    private func openNotificationSettings() {
        guard let url = URL(
            string:
                UIApplication
                    .openNotificationSettingsURLString
        ) else {
            return
        }
        openURL(url)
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
}
#endif

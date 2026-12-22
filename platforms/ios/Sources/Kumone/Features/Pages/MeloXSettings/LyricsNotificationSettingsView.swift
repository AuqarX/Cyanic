import SwiftUI
import UIKit

#if os(iOS)
// MeloX LyricsNotificationSettingsView 移植：Form 分组改为 Echo 卡片
// 等价呈现（MeloXSettingsCard），绑定与逻辑原样。
struct LyricsNotificationSettingsView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(PlayerStore.self) private var player
    @Environment(LyricsNotificationController.self)
    private var notifications
    @Environment(\.openURL) private var openURL

    private var permissionStatus:
        LyricsNotificationAuthorizationStatus
    {
        notifications.authorizationStatus
    }

    var body: some View {
        @Bindable var preferences =
            settings.lyricsNotifications
        let deliveryPreferences =
            LyricsNotificationDeliveryPreferences(
                preferences: preferences
            )
        let contentPreferences =
            LyricsNotificationContentPreferences(
                preferences: preferences
            )

        MeloXSettingsScaffold(title: "ui.settings.lyrics_notification.title") {
            MeloXSettingsCard(
                title: "ui.settings.lyrics_notification.permission.section",
                footerText: L10n.string("ui.settings.lyrics_notification.permission.footer")
            ) {
                LabeledContent("ui.settings.lyrics_notification.permission") {
                    Label(
                        permissionStatus.title,
                        systemImage:
                            permissionStatus.systemImage
                    )
                    .foregroundStyle(
                        permissionStatus == .denied
                            ? .red
                            : .secondary
                    )
                }

                if permissionStatus == .denied {
                    SettingsItemDivider()
                    Button(
                        "ui.settings.lyrics_notification.open_settings",
                        systemImage: "gear"
                    ) {
                        openNotificationSettings()
                    }
                    .frame(minHeight: 44)
                }
            }

            MeloXSettingsCard(
                title: "ui.settings.lyrics_notification.content.section"
            ) {
                LabeledContent("ui.settings.system_lyrics.title_format") {
                    formatField(
                        L10n.string("ui.settings.system_lyrics.title_format"),
                        text: $preferences.titleFormat
                    )
                }

                SettingsItemDivider()
                Toggle(
                    "ui.settings.lyrics_notification.show_subtitle",
                    isOn: $preferences.showsSubtitle
                )
                .settingFeedback(
                    of: preferences.showsSubtitle,
                    name: L10n.string("ui.settings.lyrics_notification.show_subtitle")
                )

                if preferences.showsSubtitle {
                    SettingsItemDivider()
                    LabeledContent("ui.settings.system_lyrics.subtitle_format") {
                        formatField(
                            L10n.string("ui.settings.system_lyrics.subtitle_format"),
                            text:
                                $preferences.subtitleFormat
                        )
                    }
                }

                SettingsItemDivider()
                Toggle(
                    "ui.settings.lyrics_notification.show_artwork",
                    isOn: $preferences.showsArtwork
                )
                .settingFeedback(
                    of: preferences.showsArtwork,
                    name: L10n.string("ui.settings.lyrics_notification.show_artwork")
                )

                SettingsItemDivider()
                Picker(
                    "ui.settings.lyrics_notification.body_content",
                    selection:
                        $preferences.supplementaryContent
                ) {
                    ForEach(
                        LyricsNotificationSupplementaryContent
                            .allCases
                    ) { content in
                        Text(content.title).tag(content)
                    }
                }
                .settingFeedback(of: preferences.supplementaryContent) { content in
                    "\(L10n.string("ui.settings.lyrics_notification.body_content"))：\(content.title)"
                }

                SettingsItemDivider()
                Toggle(
                    "ui.settings.lyrics_notification.fallback_song_info",
                    isOn:
                        $preferences
                            .showsTrackInfoWhenLyricsUnavailable
                )
                .settingFeedback(
                    of: preferences.showsTrackInfoWhenLyricsUnavailable,
                    name: L10n.string("ui.settings.lyrics_notification.fallback_song_info")
                )
            } footer: {
                VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                    Text("ui.settings.lyrics_notification.content.format_footer")
                    Text("ui.settings.lyrics_notification.content.artwork_footer")
                }
            }

            MeloXSettingsCard(
                title: "ui.settings.lyrics_notification.scene.section"
            ) {
                Toggle(
                    "ui.settings.lyrics_notification.show_foreground",
                    isOn:
                        $preferences.showsInForeground
                )
                .settingFeedback(
                    of: preferences.showsInForeground,
                    name: L10n.string("ui.settings.lyrics_notification.show_foreground")
                )

                SettingsItemDivider()
                Toggle(
                    "ui.settings.lyrics_notification.show_background",
                    isOn:
                        $preferences.showsInBackground
                )
                .settingFeedback(
                    of: preferences.showsInBackground,
                    name: L10n.string("ui.settings.lyrics_notification.show_background")
                )

                if !preferences.showsInForeground
                    && !preferences.showsInBackground {
                    SettingsItemDivider()
                    Label(
                        "ui.settings.lyrics_notification.no_scene.warning",
                        systemImage:
                            "exclamationmark.triangle.fill"
                    )
                    .foregroundStyle(.orange)
                }
            }

            MeloXSettingsCard(
                title: "ui.settings.lyrics_notification.behavior.section",
                footerText: L10n.string("ui.settings.lyrics_notification.behavior.footer")
            ) {
                Toggle(
                    "ui.settings.lyrics_notification.dismiss_on_pause",
                    isOn:
                        $preferences.removesWhenPaused
                )
                .settingFeedback(
                    of: preferences.removesWhenPaused,
                    name: L10n.string("ui.settings.lyrics_notification.dismiss_on_pause")
                )
            }

            MeloXSettingsCard {
                Button(
                    "ui.settings.lyrics_notification.send_test",
                    systemImage: "bell.badge"
                ) {
                    presentPreview()
                }
                .disabled(
                    notifications.isRequestingAuthorization
                )
                .frame(minHeight: 44)
            } footer: {
                if let error =
                    notifications.lastErrorDescription {
                    Text(error)
                        .foregroundStyle(.red)
                } else {
                    Text("ui.settings.lyrics_notification.test.footer")
                }
            }
        }
        .task {
            await notifications.refreshAuthorizationStatus()
        }
        .onChange(of: deliveryPreferences) {
            player.refreshLyricsNotification()
        }
        .onChange(of: contentPreferences) {
            player.applyLyricsNotificationPreference()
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
            .submitLabel(.done)
            .onSubmit {
                player.applyLyricsNotificationPreference()
            }
    }

    private func presentPreview() {
        Task { @MainActor in
            guard await notifications
                .requestAuthorization() else {
                FeedbackCenter.shared.show("通知权限未开启，无法发送测试通知", kind: .failure)
                return
            }
            player.presentLyricsNotificationPreview()
            FeedbackCenter.shared.show("测试通知已发送", kind: .success)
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
}

private struct LyricsNotificationContentPreferences:
    Equatable
{
    let showsSubtitle: Bool
    let showsArtwork: Bool
    let supplementaryContent:
        LyricsNotificationSupplementaryContent

    // LyricsNotificationPreferences is @MainActor, so the snapshot
    // init is main-actor isolated too (call sites are in the view body).
    @MainActor
    init(preferences: LyricsNotificationPreferences) {
        showsSubtitle = preferences.showsSubtitle
        showsArtwork = preferences.showsArtwork
        supplementaryContent =
            preferences.supplementaryContent
    }
}

private struct LyricsNotificationDeliveryPreferences:
    Equatable
{
    let showsTrackInfoWhenLyricsUnavailable: Bool
    let showsInForeground: Bool
    let showsInBackground: Bool
    let removesWhenPaused: Bool

    // LyricsNotificationPreferences is @MainActor, so the snapshot
    // init is main-actor isolated too (call sites are in the view body).
    @MainActor
    init(preferences: LyricsNotificationPreferences) {
        showsTrackInfoWhenLyricsUnavailable =
            preferences.showsTrackInfoWhenLyricsUnavailable
        showsInForeground =
            preferences.showsInForeground
        showsInBackground =
            preferences.showsInBackground
        removesWhenPaused =
            preferences.removesWhenPaused
    }
}

private extension LyricsNotificationAuthorizationStatus {
    var title: String {
        switch self {
        case .notDetermined:
            L10n.string("ui.settings.notification_status.not_determined")
        case .denied:
            L10n.string("ui.settings.notification_status.denied")
        case .authorized:
            L10n.string("ui.settings.notification_status.authorized")
        case .provisional:
            L10n.string("ui.settings.notification_status.provisional")
        case .ephemeral:
            L10n.string("ui.settings.notification_status.ephemeral")
        }
    }

    var systemImage: String {
        switch self {
        case .notDetermined:
            "questionmark.circle"
        case .denied:
            "bell.slash"
        case .authorized, .provisional, .ephemeral:
            "checkmark.circle"
        }
    }
}
#endif

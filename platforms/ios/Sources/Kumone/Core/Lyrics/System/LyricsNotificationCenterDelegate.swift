// SPDX-License-Identifier: GPL-3.0-only
// Copied from youshen2/MeloX, commit a41ea0e1e1fa69fb543d827b853fe3aff5420951.
// Source: MeloX/Core/Notifications/LyricsNotificationCenterDelegate.swift
// Adapted for Echo Music system lyrics. See ThirdPartyNotices/MeloX.md.
#if os(iOS)
import Foundation
import UserNotifications

enum LyricsNotificationConstants {
    nonisolated static let notificationID =
        "melox.lyrics.current"
    nonisolated static let notificationThreadID =
        "melox.lyrics"
    nonisolated static let artworkAttachmentID =
        "melox.lyrics.artwork"
    nonisolated static let lyricsMarkerKey =
        "meloxLyricsNotification"
    nonisolated static let previewMarkerKey =
        "meloxLyricsNotificationPreview"
}

@MainActor
final class LyricsNotificationCenterDelegate:
    NSObject,
    UNUserNotificationCenterDelegate
{
    var foregroundPresentationEnabled = true

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        let userInfo = notification.request.content.userInfo
        guard userInfo[
            LyricsNotificationConstants.lyricsMarkerKey
        ] as? Bool == true else {
            return []
        }

        let isPreview = userInfo[
            LyricsNotificationConstants.previewMarkerKey
        ] as? Bool == true
        let shouldPresent = await MainActor.run {
            isPreview || foregroundPresentationEnabled
        }
        return shouldPresent ? [.banner, .list] : []
    }
}
#endif

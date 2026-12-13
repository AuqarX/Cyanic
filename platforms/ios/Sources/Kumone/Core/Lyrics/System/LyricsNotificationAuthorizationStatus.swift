// SPDX-License-Identifier: GPL-3.0-only
// Copied from youshen2/MeloX, commit a41ea0e1e1fa69fb543d827b853fe3aff5420951.
// Source: MeloX/Core/Notifications/LyricsNotificationAuthorizationStatus.swift
// Adapted for Echo Music system lyrics. See ThirdPartyNotices/MeloX.md.
#if os(iOS)
import UserNotifications

enum LyricsNotificationAuthorizationStatus:
    Equatable,
    Sendable
{
    case notDetermined
    case denied
    case authorized
    case provisional
    case ephemeral

    init(_ status: UNAuthorizationStatus) {
        switch status {
        case .notDetermined:
            self = .notDetermined
        case .denied:
            self = .denied
        case .authorized:
            self = .authorized
        case .provisional:
            self = .provisional
        case .ephemeral:
            self = .ephemeral
        @unknown default:
            self = .denied
        }
    }

    var allowsNotifications: Bool {
        switch self {
        case .authorized, .provisional, .ephemeral:
            true
        case .notDetermined, .denied:
            false
        }
    }
}
#endif

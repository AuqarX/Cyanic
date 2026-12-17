// Ported verbatim from MeloX/Core/System/ScreenAwakeCoordinator.swift
// (#131 player-appearance settings). The macOS branch is a no-op so the
// shared NowPlayingView compiles there; iOS behavior is MeloX's.
#if os(iOS)
import Observation
import SwiftUI
import UIKit

@MainActor
@Observable
final class ScreenAwakeCoordinator {
    @ObservationIgnored
    private var activeRequests: Set<UUID> = []

    func setKeepsScreenAwake(_ keepsScreenAwake: Bool, for requestID: UUID) {
        if keepsScreenAwake {
            activeRequests.insert(requestID)
        } else {
            activeRequests.remove(requestID)
        }

        // Low Power Mode releases the idle timer even while a
        // request is active: keeping the display lit is the
        // single largest foreground drain, and the request
        // re-applies automatically when Low Power Mode ends
        // (the modifier re-sends on the power-state change).
        UIApplication.shared.isIdleTimerDisabled =
            !activeRequests.isEmpty
            && !ProcessInfo.processInfo.isLowPowerModeEnabled
    }
}

extension View {
    func keepsScreenAwake(_ isEnabled: Bool) -> some View {
        modifier(KeepsScreenAwakeModifier(isEnabled: isEnabled))
    }
}

private struct KeepsScreenAwakeModifier: ViewModifier {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(ScreenAwakeCoordinator.self) private var coordinator

    let isEnabled: Bool

    @State private var requestID = UUID()
    @State private var isVisible = false

    func body(content: Content) -> some View {
        content
            .onAppear {
                isVisible = true
                updateRequest()
            }
            .onDisappear {
                isVisible = false
                coordinator.setKeepsScreenAwake(false, for: requestID)
            }
            .onChange(of: isEnabled) { _, _ in
                updateRequest()
            }
            .onChange(of: scenePhase) { _, _ in
                updateRequest()
            }
            .onReceive(
                NotificationCenter.default.publisher(
                    for: Notification.Name.NSProcessInfoPowerStateDidChange
                )
            ) { _ in
                updateRequest()
            }
    }

    private func updateRequest() {
        coordinator.setKeepsScreenAwake(
            isEnabled && isVisible && scenePhase == .active,
            for: requestID
        )
    }
}
#else
import Observation
import SwiftUI

@MainActor
@Observable
final class ScreenAwakeCoordinator {
    func setKeepsScreenAwake(_ keepsScreenAwake: Bool, for requestID: UUID) {}
}

extension View {
    func keepsScreenAwake(_ isEnabled: Bool) -> some View {
        self
    }
}
#endif

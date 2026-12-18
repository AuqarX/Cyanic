// SPDX-License-Identifier: GPL-3.0-only
// Build-145 parity addition for the Coda 0.1.7 AutoMix port:
// AirPlay / Bluetooth route awareness (item ⑪).
//
// Coda 0.1.7's AutoMix never looks at the audio route. A route
// change mid-preparation invalidates two things: the engine's
// output graph (rebuilt by the facade, single-flight) and the
// seam latency estimate (per-route buckets, item ③). This monitor
// watches `AVAudioSession` route changes, debounces them into one
// event, and hands the coordinator a stable route signature to
// key calibration and re-arm decisions on.

import AVFoundation
import Foundation

@MainActor
final class AutoMix017RouteMonitor {

    /// Fired (debounced) when the output route actually changed.
    var onRouteChanged: ((_ signature: String, _ isWireless: Bool) -> Void)?

    private(set) var currentSignature: String
    private(set) var isWirelessRoute: Bool

    private var observer: NSObjectProtocol?
    private var debounceTask: Task<Void, Never>?

    init() {
        currentSignature = Self.signature()
        isWirelessRoute = Self.isWireless()
        #if os(iOS)
        observer = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.scheduleCheck()
            }
        }
        #endif
    }

    deinit {
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
        debounceTask?.cancel()
    }

    /// A stable signature for the current output route: port types
    /// plus device UIDs, so two different Bluetooth headsets are
    /// different calibration buckets but a replug of the same one
    /// is not.
    static func signature() -> String {
        #if os(iOS)
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        guard !outputs.isEmpty else { return "default" }
        return outputs
            .map { "\($0.portType.rawValue):\($0.uid)" }
            .sorted()
            .joined(separator: "+")
        #else
        // macOS has no AVAudioSession route surface; the seam
        // calibration keeps a single bucket there.
        return "default"
        #endif
    }

    /// Whether the route leaves the device (AirPlay / Bluetooth /
    /// CarPlay) — the routes whose latency the seam learner must
    /// not confuse with the built-in speaker's.
    static func isWireless() -> Bool {
        #if os(iOS)
        return AVAudioSession.sharedInstance().currentRoute.outputs.contains {
            switch $0.portType {
            case .airPlay, .bluetoothA2DP, .bluetoothLE, .bluetoothHFP, .carAudio:
                return true
            default:
                return false
            }
        }
        #else
        return false
        #endif
    }

    /// Debounce: route changes arrive in bursts (AirPlay handoff
    /// posts several); coalesce into one check 300 ms after the
    /// last notification, and only report real signature changes.
    private func scheduleCheck() {
        debounceTask?.cancel()
        debounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard let self, !Task.isCancelled else { return }
            let signature = Self.signature()
            guard signature != self.currentSignature else { return }
            self.currentSignature = signature
            self.isWirelessRoute = Self.isWireless()
            PlaybackJournal.note(
                "automix017 route changed: \(signature) wireless=\(self.isWirelessRoute)")
            self.onRouteChanged?(signature, self.isWirelessRoute)
        }
    }
}

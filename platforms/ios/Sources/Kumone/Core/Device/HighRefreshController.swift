#if os(iOS)
import QuartzCore
import Observation
import SwiftUI
import UIKit

/// "强制 120Hz" switch. Off follows the system; on keeps a display link that
/// requests the maximum frame rate while the app is in the foreground.
@MainActor
@Observable
final class HighRefreshController: NSObject {
    static let shared = HighRefreshController()
    static let defaultsKey = "moumusic.forceHighRefresh"

    var isForced: Bool {
        didSet {
            UserDefaults.standard.set(isForced, forKey: Self.defaultsKey)
            apply()
        }
    }

    @ObservationIgnored private var link: CADisplayLink?

    private override init() {
        isForced = UserDefaults.standard.bool(forKey: Self.defaultsKey)
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(suspend), name: UIApplication.willResignActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(suspend), name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(apply), name: UIApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(apply), name: Notification.Name.NSProcessInfoPowerStateDidChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(apply), name: ProcessInfo.thermalStateDidChangeNotification, object: nil)
    }

    @objc private func suspend() {
        link?.invalidate()
        link = nil
    }

    @objc func apply() {
        link?.invalidate()
        link = nil
        // Forcing 120 Hz fights Low Power Mode and a critical
        // thermal state; the link re-applies when either ends.
        guard isForced, UIApplication.shared.applicationState == .active,
              !ProcessInfo.processInfo.isLowPowerModeEnabled,
              ProcessInfo.processInfo.thermalState != .critical else { return }
        let proxy = DisplayLinkProxy()
        let newLink = CADisplayLink(target: proxy, selector: #selector(DisplayLinkProxy.tick))
        // Heat fix H02: a serious thermal state caps
        // the forced rate at 60 Hz instead of holding
        // 120 Hz against a hot device (the thermal
        // observer above re-applies on every change).
        if ProcessInfo.processInfo.thermalState == .serious {
            newLink.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        } else {
            newLink.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        }
        newLink.add(to: .main, forMode: .common)
        link = newLink
    }
}

private final class DisplayLinkProxy: NSObject {
    @objc func tick() {}
}
#endif

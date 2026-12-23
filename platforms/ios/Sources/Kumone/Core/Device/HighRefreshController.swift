#if os(iOS)
import QuartzCore
import Observation
import SwiftUI
import UIKit

/// "强制 120Hz" switch. Off follows the system; on keeps a display link that
/// requests the maximum frame rate while the app is in the foreground.
///
/// 静止回落（fix223 F7）：强制链路常驻会把静置画面
/// 的刷新率钉在高位、ProMotion 无从回落。现加静止
/// 检测——无触摸活动 2 秒后临时 invalidate 链路，
/// 系统按内容自适应刷新率（滚动/动画自有显示链
/// 路驱动、不受影响）；下一次触摸在 touchesBegan
/// 同步恢复链路，首帧滚动即全帧。活动感知走挂在
/// key window 上的被动手势识别器（不取消、不延迟
/// 触摸，与所有识别器同时识别），不拦截任何交互。
@MainActor
@Observable
final class HighRefreshController: NSObject {
    static let shared = HighRefreshController()
    static let defaultsKey = "moumusic.forceHighRefresh"

    /// 静止判定窗口：末次触摸活动后 2 秒无新活动
    /// 即回落。滚动减速段不依赖本链路（滚动视图
    /// 自有显示链路按内容驱动刷新率），回落不打
    /// 断减速平滑度。
    private static let idleFallbackInterval: CFTimeInterval = 2.0

    var isForced: Bool {
        didSet {
            UserDefaults.standard.set(isForced, forKey: Self.defaultsKey)
            apply()
        }
    }

    @ObservationIgnored private var link: CADisplayLink?
    @ObservationIgnored private var lastActivityAt: CFTimeInterval = 0
    @ObservationIgnored private var activityRecognizer: ActivityGestureRecognizer?
    @ObservationIgnored private weak var activityWindow: UIWindow?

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
        removeActivityRecognizer()
    }

    @objc func apply() {
        link?.invalidate()
        link = nil
        // Forcing 120 Hz fights Low Power Mode and a critical
        // thermal state; the link re-applies when either ends.
        guard isForced, UIApplication.shared.applicationState == .active,
              !ProcessInfo.processInfo.isLowPowerModeEnabled,
              ProcessInfo.processInfo.thermalState != .critical else {
            removeActivityRecognizer()
            return
        }
        lastActivityAt = CACurrentMediaTime()
        let proxy = DisplayLinkProxy()
        proxy.controller = self
        let newLink = CADisplayLink(target: proxy, selector: #selector(DisplayLinkProxy.tick(_:)))
        // Heat fix H02+: fair/serious thermal state or app power-saving
        // caps the forced rate at 60 Hz instead of holding 120 Hz.
        let thermal = ProcessInfo.processInfo.thermalState
        if thermal == .serious || thermal == .fair || PowerConstraintPolicy.appPowerSavingEnabled {
            newLink.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        } else {
            newLink.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        }
        newLink.add(to: .main, forMode: .common)
        link = newLink
        installActivityRecognizerIfNeeded()
    }

    /// 触摸活动入口（被动识别器回调）：刷新活动
    /// 时刻；静止回落中则同步恢复强制链路。
    func noteActivity() {
        lastActivityAt = CACurrentMediaTime()
        if link == nil {
            apply()
        }
    }

    /// 显示链路每帧回调：静止满窗口即临时回落
    /// （链路销毁、识别器保留，下一次触摸恢复）。
    func displayLinkTick(timestamp: CFTimeInterval) {
        guard link != nil else { return }
        // 识别器尚未挂上（apply 时窗口未就绪）时
        // 不回落：逐帧重试安装，挂上前保持强制，
        // 避免回落后无触摸入口恢复。
        if activityRecognizer == nil {
            installActivityRecognizerIfNeeded()
            lastActivityAt = timestamp
            return
        }
        if timestamp - lastActivityAt >= Self.idleFallbackInterval {
            link?.invalidate()
            link = nil
        }
    }

    private func installActivityRecognizerIfNeeded() {
        guard activityRecognizer == nil else { return }
        let window = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)
            ?? UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap(\.windows)
                .first
        guard let window else { return }
        let recognizer = ActivityGestureRecognizer(target: nil, action: nil)
        recognizer.onActivity = { [weak self] in
            // 触摸回调恒在主线程（UIKit 事件派发），
            // assumeIsolated 与显示链路回调同口径。
            MainActor.assumeIsolated {
                self?.noteActivity()
            }
        }
        window.addGestureRecognizer(recognizer)
        activityRecognizer = recognizer
        activityWindow = window
    }

    private func removeActivityRecognizer() {
        if let activityRecognizer {
            activityWindow?.removeGestureRecognizer(activityRecognizer)
        }
        activityRecognizer = nil
        activityWindow = nil
    }
}

@MainActor
private final class DisplayLinkProxy: NSObject {
    weak var controller: HighRefreshController?

    // 链路挂在主运行循环，tick 恒在主线程派发，
    // 与 @MainActor 隔离一致。
    @objc func tick(_ link: CADisplayLink) {
        controller?.displayLinkTick(timestamp: link.timestamp)
    }
}

/// 被动触摸活动感知（fix223 F7）：只听触摸生命
/// 周期、不进入识别态、不取消不延迟触摸，与任
/// 何识别器同时识别，交互零影响。
private final class ActivityGestureRecognizer: UIGestureRecognizer, UIGestureRecognizerDelegate {
    var onActivity: (() -> Void)?

    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        delegate = self
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        onActivity?()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        onActivity?()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        onActivity?()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        onActivity?()
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        true
    }
}
#endif

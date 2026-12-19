import SwiftUI

/// 播放页全域收回手势的控件避让帧：进度条与音量条
/// 把自身全局帧上报到呈现层，收回 pan 起手落在帧内
/// 时横向让行（scrub/音量优先），竖向仍可收回（进度
/// 条自身已对竖向让行）。帧只读上报，不参与布局。
struct PlayerDismissExclusionFramesKey: PreferenceKey {
    static var defaultValue: [String: CGRect] { [:] }

    static func reduce(
        value: inout [String: CGRect],
        nextValue: () -> [String: CGRect]
    ) {
        value.merge(nextValue()) { _, new in new }
    }
}

#if os(iOS)
import UIKit
/// Shared geometry and interaction constants for the iPhone Now Playing
/// presentation. Keeping these values together makes the relationship between
/// the drag indicator and the track header explicit and regression-testable.
enum NowPlayingPresentationMetrics {
    /// The compact layout starts at the safe-area edge, which already sits
    /// about 12pt below the Dynamic Island. One additional point produces the
    /// same visible 13pt gap used below the indicator.
    static let dynamicIslandSafeAreaClearance: CGFloat = 12
    /// 收回手柄度量按官方播放页同款：胶囊距顶 8pt、
    /// 60×5、白色 52%；点按命中区全宽、高 34pt。头部
    /// 起始下移至 8+5+13=26，命中区下沿多出的 8pt 落
    /// 在封面顶部留白带，不延伸进标题/歌手行（歌手名
    /// 点按不被吞）；下滑收回走呈现层全域 pan，手柄
    /// 点按以 simultaneous 识别、不挡下滑拖拽起手。
    static let indicatorTopSpacing: CGFloat = 8
    static let indicatorToHeaderSpacing: CGFloat = 13
    static let indicatorWidth: CGFloat = 60
    static let indicatorHeight: CGFloat = 5
    static let indicatorHitHeight: CGFloat = 34

    /// A strong ease-out lets the lyrics reclaim space immediately, then
    /// settles gently instead of moving at a constant speed.
    static let controlsLayoutAnimation = Animation.timingCurve(
        0.16, 1, 0.3, 1,
        duration: 0.38
    )
    /// Motion and opacity deliberately use separate tracks. The spring gives
    /// the controls a restrained pop while the alpha curve fades them in
    /// quickly and eases through the final few percent.
    static let controlsRevealMotionAnimation = Animation.spring(
        response: 0.44,
        dampingFraction: 0.82,
        blendDuration: 0.08
    )
    static let controlsDismissMotionAnimation = Animation.timingCurve(
        0.16, 1, 0.3, 1,
        duration: 0.28
    )
    static let controlsFadeInAnimation = Animation.timingCurve(
        0.16, 1, 0.3, 1,
        duration: 0.24
    )
    static let controlsFadeOutAnimation = Animation.timingCurve(
        0.16, 1, 0.3, 1,
        duration: 0.18
    )

    static let presentationAnimation = Animation.spring(
        response: 0.52,
        dampingFraction: 0.9,
        blendDuration: 0.1
    )

    static var immersiveHeaderTopInset: CGFloat {
        indicatorTopSpacing + indicatorHeight + indicatorToHeaderSpacing
    }

    static var dynamicIslandToIndicatorSpacing: CGFloat {
        dynamicIslandSafeAreaClearance + indicatorTopSpacing
    }
}

/// 全域收回手势仲裁数值（播放页任意位置下滑/右滑
/// 交互收回，歌词滚动优先、到顶衔接）。方向锁：
/// 位移达 lockDistance 后按主导轴比 lockRatio 定轴
/// （下滑/右滑才收回，上滑/左滑永不收回）；斜向在
/// diagonalFallbackDistance 处按较大正分量定轴。
/// 静止达 longPressYieldDuration 仍未定轴视为长按
/// 意图（队列拖动排序、歌词长按分享/切样式），本轮
/// 触摸让行。松手判定：位移达 dismissDistance 或
/// 位移达 flickDistance 且速度达 flickVelocity。
enum NowPlayingDismissGestureMetrics {
    static let lockDistance: CGFloat = 10
    static let lockRatio: CGFloat = 1.35
    static let diagonalFallbackDistance: CGFloat = 24
    static let longPressYieldDuration: TimeInterval = 0.35
    static let verticalDismissDistance: CGFloat = 110
    static let verticalFlickDistance: CGFloat = 45
    static let verticalFlickVelocity: CGFloat = 650
    static let horizontalDismissDistance: CGFloat = 90
    static let horizontalFlickDistance: CGFloat = 40
    static let horizontalFlickVelocity: CGFloat = 650
    /// 跟手位移 1:1 到 knee，超出部分按 factor 衰减
    /// （橡皮筋），避免整页被拖离过远。
    static let resistanceKnee: CGFloat = 160
    static let resistanceFactor: CGFloat = 0.35
    /// 收回进行中整页轻微缩小（向迷你栏形变靠拢）。
    static let maxScaleReduction: CGFloat = 0.055
    static let scaleReductionDivisor: CGFloat = 1400
    static let cancelSpring = Animation.spring(
        response: 0.34,
        dampingFraction: 0.86,
        blendDuration: 0.05
    )
}

extension Notification.Name {
    /// 播放页收回拖动进行中（节流发送）：播放页据此
    /// 重置控件自动收起计时，与点按/控件回调同口径。
    static let cyanicNowPlayingInteraction = Notification.Name(
        "cyanic.nowPlayingInteraction"
    )
}

private struct DismissNowPlayingActionKey: EnvironmentKey {
    static let defaultValue: (() -> Void)? = nil
}

extension EnvironmentValues {
    var dismissNowPlayingAction: (() -> Void)? {
        get { self[DismissNowPlayingActionKey.self] }
        set { self[DismissNowPlayingActionKey.self] = newValue }
    }
}

/// Owns only presentation chrome for Now Playing: the top drag
/// indicator (tap to dismiss) and the whole-page swipe-to-dismiss
/// pan (drag down or right anywhere to dismiss interactively,
/// with lyrics/queue scrolling taking precedence until it reaches
/// the top). The presentation itself is the system zoom
/// (fullScreenCover + navigationTransition(.zoom) from the
/// mini player's artwork source), wired in `IOSMainWindow`;
/// the system's own swipe dismissal is disabled there so this
/// pan is the single interactive-dismissal path and the zoom
/// reverse morph runs on the programmatic dismiss. Playback
/// layout and safe areas remain in `NowPlayingView`; the pan
/// only offsets/scales the presented content as a transform.
struct IOSNowPlayingPresentation<Content: View>: View {
    /// 手势诊断日志（边缘手势挂载/触发/让行），宿主
    /// 接 DiagnosticLogStore；默认空实现。
    private let onGestureLog: (String) -> Void
    private let content: Content

    @Binding private var isPresented: Bool

    /// 手柄下滑信号节流（F4-10）：0.25s 内只发一次，
    /// Melisma 门时长 0.55s，拖动全程覆盖不重发
    /// 洪泛。
    @State private var lastDismissSignalAt = Date.distantPast

    /// 全域收回 pan 的跟手位移（纯变换，不改布局）；
    /// 取消时弹簧回零，收回时保持位移交给 zoom
    /// 反向形变。
    @State private var dragOffset = CGSize.zero
    /// 进度条/音量条上报的避让帧（全局坐标）。
    @State private var exclusionFrames: [String: CGRect] = [:]
    /// 收回拖动交互信号节流（控件计时重置）。
    @State private var lastInteractionSignalAt = Date.distantPast

    private var dragScale: CGFloat {
        let progress = max(dragOffset.width, dragOffset.height)
        let reduction = min(
            progress / NowPlayingDismissGestureMetrics.scaleReductionDivisor,
            NowPlayingDismissGestureMetrics.maxScaleReduction
        )
        return 1 - reduction
    }

    init(
        isPresented: Binding<Bool>,
        onGestureLog: @escaping (String) -> Void = { _ in },
        @ViewBuilder content: () -> Content
    ) {
        _isPresented = isPresented
        self.onGestureLog = onGestureLog
        self.content = content()
    }

    var body: some View {
        GeometryReader { proxy in
            // 顶部拖动条只在手机宽度出现（官方竖屏同款）；
            // 全域收回 pan 不分宽度（横屏/宽屏同样任意
            // 位置下滑/右滑收回），嵌入式 iPad 右栏不经
            // 此呈现、不受影响。
            let showsDismissalHandle = proxy.size.width < 720

            ZStack(alignment: .top) {
                content
                    .environment(\.dismissNowPlayingAction, dismiss)

                if showsDismissalHandle {
                    dismissalHandle
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // 跟手位移只作变换（#103 布局基准不动）：
            // 内容与手柄同移，底层页面透出。
            .offset(dragOffset)
            .scaleEffect(dragScale)
            .onAppear {
                // 收回后位移保留给 zoom 形变；再次呈现
                // 时归零（呈现起始内容尚在迷你尺寸，
                // 归零不可见）。
                dragOffset = .zero
            }
            .onPreferenceChange(PlayerDismissExclusionFramesKey.self) { frames in
                exclusionFrames = frames
            }
            .background {
                NowPlayingDismissPanInstaller(
                    exclusionFrames: exclusionFrames,
                    onOffsetChanged: { offset, engaged in
                        dragOffset = offset
                        if engaged {
                            signalDismissalDrag()
                            // 仅收回位移接管后才算交互信号：
                            // 纯滚动拖动由歌词层自身回调恢复
                            // 控件，避免滚动中途布局重排。
                            signalInteraction()
                        }
                    },
                    onEnded: { shouldDismiss in
                        if shouldDismiss {
                            dismiss()
                        } else {
                            withAnimation(NowPlayingDismissGestureMetrics.cancelSpring) {
                                dragOffset = .zero
                            }
                        }
                    },
                    onCancelled: {
                        withAnimation(NowPlayingDismissGestureMetrics.cancelSpring) {
                            dragOffset = .zero
                        }
                    },
                    onLog: onGestureLog
                )
            }
        }
    }

    private func signalInteraction() {
        let now = Date()
        guard now.timeIntervalSince(lastInteractionSignalAt) > 0.4 else { return }
        lastInteractionSignalAt = now
        NotificationCenter.default.post(
            name: .cyanicNowPlayingInteraction, object: nil)
    }

    /// 官方同款顶部拖动条：点按收回播放页（系统 zoom
    /// 反向形变回迷你栏）；下滑收回由全域 pan 接管
    /// （手柄区无滚动祖先、直接进入收回位移）。点按
    /// 以 simultaneous 识别，不延迟 pan 起手。
    private var dismissalHandle: some View {
        dragIndicatorSurface
            .contentShape(Rectangle())
            .simultaneousGesture(
                TapGesture().onEnded { dismiss() }
            )
            // 起手下滑信号（F4-10）：simultaneous 只发
            // 信号不消费，下滑拖拽照常进入全域 pan
            // 收回；Melisma 表面据此装转场模糊门。
            // 全域 pan 自身也在位移接管时发同一信号。
            .simultaneousGesture(
                DragGesture(minimumDistance: 6)
                    .onChanged { _ in signalDismissalDrag() }
            )
            .accessibilityElement()
            .accessibilityLabel("收起播放页")
            .accessibilityHint("点按收回迷你播放器")
            .accessibilityAction { dismiss() }
    }

    private var dragIndicatorSurface: some View {
        ZStack(alignment: .top) {
            Color.clear

            Capsule()
                .fill(.white.opacity(0.52))
                .frame(
                    width: NowPlayingPresentationMetrics.indicatorWidth,
                    height: NowPlayingPresentationMetrics.indicatorHeight
                )
                .padding(.top, NowPlayingPresentationMetrics.indicatorTopSpacing)
        }
        .frame(maxWidth: .infinity)
        .frame(
            height: NowPlayingPresentationMetrics.indicatorHitHeight
        )
        .accessibilityIdentifier("nowPlayingDismissIndicator")
    }

    private func signalDismissalDrag() {
        let now = Date()
        guard now.timeIntervalSince(lastDismissSignalAt) > 0.25 else { return }
        lastDismissSignalAt = now
        NotificationCenter.default.post(
            name: .cyanicNowPlayingDismissalBegan, object: nil)
    }

    private func dismiss() {
        // 收回信号（F4-10）：手柄点按、边缘手势与
        // 无障碍动作都经此处，Melisma 表面据此装
        // 转场模糊门。
        NotificationCenter.default.post(
            name: .cyanicNowPlayingDismissalBegan, object: nil)
        isPresented = false
    }
}

/// 全域收回 pan：播放页任意位置下滑/右滑交互收回。
/// 识别器挂 window（与迷你栏横滑同口径），以顶层祖先
/// 与呈现链限定作用域（播放页上盖 sheet/弹窗/菜单时
/// 让行）。与滚动视图 pan 同时识别：竖向先让滚动
/// （歌词/队列）滚回顶部，同一次手势的剩余位移衔接
/// 收回位移；横向（歌词无横向滚动）直接收回。
///
/// 仲裁顺序：点按（位移 < 定轴距离）不触发；静止
/// 0.35s 未定轴让长按（队列排序、歌词分享/切样式）；
/// 起手落在进度条/音量帧内时横向让 scrub/音量；
/// 上滑/左滑永不收回（左滑留队列移除等现行手势）。
/// 弹簧控件为 UIView touches：pan 定轴识别后取消
/// touches，点按不受影响、拖离按钮不误触。
private struct NowPlayingDismissPanInstaller: UIViewRepresentable {
    var exclusionFrames: [String: CGRect]
    var onOffsetChanged: (CGSize, Bool) -> Void
    var onEnded: (Bool) -> Void
    var onCancelled: () -> Void
    var onLog: (String) -> Void = { _ in }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> InstallerView {
        let view = InstallerView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        let coordinator = context.coordinator
        coordinator.installerView = view
        view.onWindowAttach = { [weak coordinator] in
            coordinator?.installIfNeeded()
        }
        return view
    }

    func updateUIView(_ uiView: InstallerView, context: Context) {
        context.coordinator.exclusionFrames = exclusionFrames
        context.coordinator.onOffsetChanged = onOffsetChanged
        context.coordinator.onEnded = onEnded
        context.coordinator.onCancelled = onCancelled
        context.coordinator.onLog = onLog
        context.coordinator.installIfNeeded()
    }

    static func dismantleUIView(_ uiView: InstallerView, coordinator: Coordinator) {
        coordinator.uninstall()
    }

    final class InstallerView: UIView {
        var onWindowAttach: (() -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil {
                onWindowAttach?()
            }
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var exclusionFrames: [String: CGRect] = [:]
        var onOffsetChanged: ((CGSize, Bool) -> Void)?
        var onEnded: ((Bool) -> Void)?
        var onCancelled: (() -> Void)?
        var onLog: (String) -> Void = { _ in }
        weak var installerView: InstallerView?

        private weak var recognizer: UIPanGestureRecognizer?
        private weak var hostView: UIView?

        private enum Axis {
            case undecided
            case vertical
            case horizontal
        }

        private enum Exclusion {
            case none
            case horizontalControl
        }

        // 本轮触摸状态（shouldReceive 捕获、began 启用）。
        private var touchStartedAt = Date.distantPast
        private var touchExclusion: Exclusion = .none
        private weak var hitScrollView: UIScrollView?
        private var axis: Axis = .undecided
        private var axisLockPoint = CGPoint.zero
        private var scrollTopOffsetY: CGFloat = 0
        private var scrollInitialOffsetY: CGFloat = 0
        private var scrollOriginalBounces = true
        private var scrollFrozen = false
        private var currentOffset = CGSize.zero
        private var currentRawExcess: CGFloat = 0

        func installIfNeeded() {
            guard let installerView, let window = installerView.window else { return }
            if hostView === window, recognizer != nil { return }
            uninstall()
            let pan = UIPanGestureRecognizer(
                target: self,
                action: #selector(handlePan(_:))
            )
            pan.maximumNumberOfTouches = 1
            // 定轴识别后取消控件 touches：拖离弹簧按钮/
            // 菜单项不误触；点按位移不足定轴距离、pan
            // 不识别，点按照常。滚动 pan 与本 pan 同时
            // 识别（delegate），取消 touches 不影响
            // 滚动识别器。
            pan.cancelsTouchesInView = true
            pan.delaysTouchesBegan = false
            pan.delaysTouchesEnded = false
            pan.delegate = self
            window.addGestureRecognizer(pan)
            recognizer = pan
            hostView = window
            onLog("全域收回识别器挂载 host=window")
        }

        func uninstall() {
            restoreScrollView()
            if let recognizer, let hostView {
                hostView.removeGestureRecognizer(recognizer)
            }
            recognizer = nil
            hostView = nil
        }

        // MARK: - 仲裁

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldReceive touch: UITouch
        ) -> Bool {
            guard let installerView, let window = installerView.window,
                  touch.window === window else {
                return false
            }
            // 已有触摸在跟踪时不让第二指改写本轮状态
            // （含 pan 尚 .possible 的阶段）。
            if let recognizer,
               recognizer.numberOfTouches > 0
                || recognizer.state == .began
                || recognizer.state == .changed {
                return false
            }
            let point = touch.location(in: window)
            guard let hit = window.hitTest(point, with: nil) else {
                return false
            }
            // 播放页上盖 sheet/弹窗/菜单时命中上层：
            // 顶层祖先不同即拒绝（与迷你栏横滑同仲裁）。
            guard topAncestor(of: hit, in: window)
                === topAncestor(of: installerView, in: window) else {
                return false
            }
            touchStartedAt = Date()
            touchExclusion = exclusion(at: point)
            hitScrollView = scrollViewAncestor(of: hit)
            // 滚动回顶距离以触摸起点偏移为准（pan
            // 定轴时滚动已跟手移动一段，以定轴时偏移
            // 计算会让收回位移提前接管、双重移动）。
            if let scrollView = hitScrollView {
                scrollTopOffsetY = -scrollView.adjustedContentInset.top
                scrollInitialOffsetY = scrollView.contentOffset.y
            }
            return true
        }

        func gestureRecognizerShouldBegin(
            _ gestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer,
                  let view = pan.view else {
                return false
            }
            if hasPresentedAbovePlayer() {
                onLog("全域收回让行 reason=有弹窗")
                return false
            }
            // 静止达长按时长才移动：让长按类交互
            // （队列拖动排序、歌词长按分享/切样式）。
            if Date().timeIntervalSince(touchStartedAt)
                >= NowPlayingDismissGestureMetrics.longPressYieldDuration {
                onLog("全域收回让行 reason=长按")
                return false
            }
            let translation = pan.translation(in: view)
            // 上滑/左滑不在此失败：定轴只认下滑/右滑
            // 正分量，上滑滚动后同触摸反向下滑仍可
            // 衔接收回；左滑漂移在 changed 中让行。
            // 起手在进度条/音量帧内且横向主导：让
            // scrub/音量（竖向仍可收回，进度条自身
            // 已对竖向让行）。
            if touchExclusion == .horizontalControl,
               lockedAxis(for: translation) == .horizontal {
                onLog("全域收回让行 reason=控件横向")
                return false
            }
            return true
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
        ) -> Bool {
            true
        }

        private func exclusion(at point: CGPoint) -> Exclusion {
            for frame in exclusionFrames.values where frame.contains(point) {
                return .horizontalControl
            }
            return .none
        }

        private func lockedAxis(for translation: CGPoint) -> Axis {
            // 定轴距离内不定轴：点按与微抖不触发收回。
            guard max(translation.y, translation.x)
                >= NowPlayingDismissGestureMetrics.lockDistance else {
                return .undecided
            }
            // 控件避让帧内竖轴比率与 scrubber 拒绝比率
            // 对齐（1.5），避免斜向冲突区双接管。
            let ratio = touchExclusion == .horizontalControl
                ? 1.5
                : NowPlayingDismissGestureMetrics.lockRatio
            if translation.y > 0,
               translation.y >= abs(translation.x) * ratio {
                return .vertical
            }
            if translation.x > 0,
               translation.x >= abs(translation.y) * ratio {
                return .horizontal
            }
            return .undecided
        }

        private func hasPresentedAbovePlayer() -> Bool {
            guard let installerView, let window = installerView.window else {
                return true
            }
            var topmost = window.rootViewController
            while let presented = topmost?.presentedViewController {
                topmost = presented
            }
            return topmost !== viewController(of: installerView)
        }

        private func viewController(of view: UIView) -> UIViewController? {
            var responder: UIResponder? = view
            while let current = responder {
                if let controller = current as? UIViewController {
                    return controller
                }
                responder = current.next
            }
            return nil
        }

        private func topAncestor(of view: UIView, in window: UIWindow) -> UIView {
            var current = view
            while let superview = current.superview, superview !== window {
                current = superview
            }
            return current
        }

        private func scrollViewAncestor(of view: UIView) -> UIScrollView? {
            var current: UIView? = view
            while let candidate = current {
                if let scrollView = candidate as? UIScrollView {
                    return scrollView
                }
                current = candidate.superview
            }
            return nil
        }

        // MARK: - 位移状态机

        @objc private func handlePan(_ pan: UIPanGestureRecognizer) {
            guard let view = pan.view else { return }
            let translation = pan.translation(in: view)

            switch pan.state {
            case .began:
                axis = .undecided
                axisLockPoint = .zero
                currentOffset = .zero
                currentRawExcess = 0
                if let scrollView = hitScrollView {
                    scrollOriginalBounces = scrollView.bounces
                    // 关橡皮筋：到顶后歌词停在顶部，剩余
                    // 位移全归收回位移，不双重移动。
                    scrollView.bounces = false
                }
            case .changed:
                // 收回位移尚未接管时上层呈现出现（如
                // Menu 按住拖选呈现）：本轮让上层。
                if currentRawExcess == 0, hasPresentedAbovePlayer() {
                    fail(pan, reason: "有弹窗")
                    return
                }
                // 左滑漂移让队列移除等现行横滑：收回
                // 位移尚未接管时左移达阈值即本轮让行。
                if currentRawExcess < 40, translation.x < -28 {
                    fail(pan, reason: "左滑漂移")
                    return
                }
                if axis == .undecided {
                    axis = lockedAxis(for: translation)
                    if axis == .undecided,
                       max(abs(translation.x), abs(translation.y))
                           >= NowPlayingDismissGestureMetrics.diagonalFallbackDistance {
                        // 斜向兜底：按较大正分量定轴（双
                        // 负分量不定轴，上滑/左滑不收回）。
                        if translation.y > 0,
                           translation.y >= abs(translation.x) {
                            axis = .vertical
                        } else if translation.x > 0 {
                            axis = .horizontal
                        }
                    }
                    if axis != .undecided {
                        // 长按微漂移复检：触摸后静止达长
                        // 按时长、仅微漂移才定轴的，视为
                        // 长按意图本轮让行（正常拖动在
                        // 0.35s 前已定轴，不受影响）。
                        if Date().timeIntervalSince(touchStartedAt)
                            >= NowPlayingDismissGestureMetrics.longPressYieldDuration,
                           max(abs(translation.x), abs(translation.y))
                            <= NowPlayingDismissGestureMetrics.diagonalFallbackDistance {
                            fail(pan, reason: "长按")
                            return
                        }
                        // 记定轴点：收回位移自定轴点起算，
                        // 定轴瞬间不跳变。
                        axisLockPoint = translation
                    }
                    if axis == .horizontal {
                        if touchExclusion == .horizontalControl {
                            // 斜向起手后才定横轴且起手在
                            // 控件帧内：本轮让控件。
                            fail(pan, reason: "控件横向")
                            return
                        }
                        // 横轴锁定：冻结滚动的竖向分量，
                        // 避免斜拖时歌词微滚。
                        hitScrollView?.isScrollEnabled = false
                        scrollFrozen = hitScrollView != nil
                        onLog("全域收回定轴 horizontal")
                    } else if axis == .vertical {
                        onLog("全域收回定轴 vertical scroll=\(hitScrollView != nil)")
                    }
                }
                if axis == .horizontal, scrollFrozen {
                    // SwiftUI 更新可能回写 isScrollEnabled，
                    // 横轴期间每事件重申冻结。
                    hitScrollView?.isScrollEnabled = false
                }
                updateOffset(for: translation)
                onOffsetChanged?(currentOffset, currentRawExcess > 0)
            case .ended:
                let velocity = pan.velocity(in: view)
                let shouldDismiss = dismissDecision(velocity: velocity)
                onLog(
                    "全域收回松手 axis=\(axis) offset=\(Int(max(currentOffset.width, currentOffset.height))) dismiss=\(shouldDismiss)"
                )
                restoreScrollView()
                onEnded?(shouldDismiss)
            case .cancelled, .failed:
                restoreScrollView()
                onCancelled?()
            default:
                break
            }
        }

        private func updateOffset(for translation: CGPoint) {
            switch axis {
            case .vertical:
                // 滚动优先：手指位移先抵滚动回顶所需
                // 距离（滚动 1:1 跟手），剩余衔接收回；
                // 起算点取回顶距离与定轴点的较大者，
                // 定轴与到顶两处都不跳变。反向拖回时
                // 位移减小、收回位移随之减小，滚动在
                // 位移低于回顶距离后自然恢复（滚动
                // pan 全程存活、偏移按绝对位移计算）。
                let distanceToTop: CGFloat
                if hitScrollView != nil {
                    distanceToTop = max(0, scrollInitialOffsetY - scrollTopOffsetY)
                } else {
                    distanceToTop = 0
                }
                let startPoint = max(distanceToTop, axisLockPoint.y)
                var rawExcess = max(0, translation.y - startPoint)
                // 滚动视图橡皮筋过冲量从收回位移中扣除：
                // 歌词净位移 = 页面位移 + 过冲量 = 手指
                // 剩余位移，不双重移动（SwiftUI 可能在
                // 更新中恢复 bounces，扣除法两种情况
                // 都连续）。
                if let scrollView = hitScrollView {
                    let overscroll = max(
                        0, scrollTopOffsetY - scrollView.contentOffset.y)
                    rawExcess = max(0, rawExcess - overscroll)
                }
                currentRawExcess = rawExcess
                currentOffset = CGSize(width: 0, height: resisted(currentRawExcess))
            case .horizontal:
                currentRawExcess = max(0, translation.x - axisLockPoint.x)
                currentOffset = CGSize(width: resisted(currentRawExcess), height: 0)
            case .undecided:
                currentRawExcess = 0
                currentOffset = .zero
            }
        }

        private func resisted(_ raw: CGFloat) -> CGFloat {
            let knee = NowPlayingDismissGestureMetrics.resistanceKnee
            guard raw > knee else { return raw }
            return knee + (raw - knee) * NowPlayingDismissGestureMetrics.resistanceFactor
        }

        private func dismissDecision(velocity: CGPoint) -> Bool {
            switch axis {
            case .vertical:
                return currentOffset.height
                    >= NowPlayingDismissGestureMetrics.verticalDismissDistance
                    || (currentOffset.height
                        >= NowPlayingDismissGestureMetrics.verticalFlickDistance
                        && velocity.y
                            >= NowPlayingDismissGestureMetrics.verticalFlickVelocity)
            case .horizontal:
                return currentOffset.width
                    >= NowPlayingDismissGestureMetrics.horizontalDismissDistance
                    || (currentOffset.width
                        >= NowPlayingDismissGestureMetrics.horizontalFlickDistance
                        && velocity.x
                            >= NowPlayingDismissGestureMetrics.horizontalFlickVelocity)
            case .undecided:
                return false
            }
        }

        private func fail(_ pan: UIPanGestureRecognizer, reason: String) {
            onLog("全域收回让行 reason=\(reason)")
            restoreScrollView()
            pan.isEnabled = false
            pan.isEnabled = true
            onCancelled?()
        }

        private func restoreScrollView() {
            if let scrollView = hitScrollView {
                scrollView.bounces = scrollOriginalBounces
                if scrollFrozen {
                    scrollView.isScrollEnabled = true
                }
            }
            scrollFrozen = false
            hitScrollView = nil
        }
    }
}

#endif

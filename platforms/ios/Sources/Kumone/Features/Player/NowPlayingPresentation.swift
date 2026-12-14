import SwiftUI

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
    static let indicatorTopSpacing: CGFloat = 1
    static let indicatorToHeaderSpacing: CGFloat = 13
    static let indicatorWidth: CGFloat = 44
    static let indicatorHeight: CGFloat = 5
    static let indicatorHitWidth: CGFloat = 180
    /// 拖动条的点按命中区只覆盖胶囊所在的顶部窄带，到头部
    /// 起始处（immersiveHeaderTopInset）为止。命中区若向下
    /// 延伸进标题/歌手行，居中排布的歌手名点按会被拖动条
    /// 的 onTapGesture 吞掉、误收起播放页（2026-12-14 反
    /// 馈：各样式点歌手名都只收回不跳转）。胶囊本体仍在
    /// 命中区内，点按收回行为不变；下滑收回走系统交互式
    /// zoom，不受命中区高度影响。
    static var indicatorHitHeight: CGFloat { immersiveHeaderTopInset }
    static let controlsRevealHitHeight: CGFloat = 132
    static let controlsTransitionOffset: CGFloat = 30
    static let controlsTransitionScale: CGFloat = 0.97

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

    static let dismissDistance: CGFloat = 110
    static let dismissPrediction: CGFloat = 190
    static let miniPlayerExpandDistance: CGFloat = 28
    static let miniPlayerExpandPrediction: CGFloat = 72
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

    static func shouldDismiss(
        translation: CGFloat,
        predictedTranslation: CGFloat
    ) -> Bool {
        translation > dismissDistance || predictedTranslation > dismissPrediction
    }

    /// 左边缘侧滑收回的触发带宽度（整高）。系统边缘手势的
    /// 触发区只有约 20pt，且本呈现内没有导航栈可供
    /// interactive pop，侧滑基本落不到收回上；自绘边缘
    /// pan 把触发带加宽到 32pt，左边缘任意纵向位置右滑
    /// 均可跟手收回。
    static let edgeDismissWidth: CGFloat = 32
    /// 松手收回阈值：位移过 72pt 或右滑速度过 550pt/s。
    /// 横滑意图比下滑更明确，阈值低于下滑收回的 110pt，
    /// 轻甩即可收回。
    static let edgeDismissDistance: CGFloat = 72
    static let edgeDismissVelocity: CGFloat = 550
    /// 方向锁定距离：手指移动达到此距离即判定方向并
    /// 接管/放弃。必须小于 UIScrollView pan 与系统 zoom
    /// 交互收回 pan 的起步阈值（约 10pt），边缘 pan 才
    /// 能在仲裁中先 begin、让对方 fail；竖向主导时在
    /// 此距离即 fail，歌词滚动在原有阈值处照常开始，
    /// 不增加可感知延迟。
    static let edgeDismissLockDistance: CGFloat = 8

    static func shouldEdgeDismiss(
        translation: CGFloat,
        velocity: CGFloat
    ) -> Bool {
        translation > edgeDismissDistance || velocity > edgeDismissVelocity
    }

    static func shouldExpandFromMiniPlayer(
        translation: CGFloat,
        predictedTranslation: CGFloat
    ) -> Bool {
        translation < -miniPlayerExpandDistance
            || predictedTranslation < -miniPlayerExpandPrediction
    }

    /// The system can briefly report no accessory placement while it reparents
    /// the view between the expanded and inline tab-bar containers. Prefer the
    /// compact layout during that undefined interval so a full-width player
    /// cannot be laid out inside the inline container for a transient frame.
    static func shouldUseInlineMiniPlayerLayout(
        placementIsInline: Bool?
    ) -> Bool {
        placementIsInline ?? true
    }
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

/// Owns only presentation mechanics for Now Playing: the drag indicator and
/// interactive dismissal offset. Playback layout and safe areas remain in
/// `NowPlayingView` and SwiftUI's presentation container.
struct IOSNowPlayingPresentation<Content: View>: View {
    private let mode: NowPlayingMode
    private let usesSystemInteractiveDismissal: Bool
    private let dismissAnimation: Animation?
    private let content: Content

    @Binding private var isPresented: Bool
    @State private var dragOffset: CGFloat = 0
    /// 左边缘侧滑的跟手位移（仅右移，左滑钳制为 0）。
    @State private var edgeDragOffset: CGFloat = 0
    /// 边缘收回已触发后锁定：系统交互收回与自绘边缘
    /// 手势可能同帧收尾，锁定后不再改位移、不重复收回。
    @State private var edgeDismissInFlight = false

    init(
        isPresented: Binding<Bool>,
        mode: NowPlayingMode,
        usesSystemInteractiveDismissal: Bool = false,
        dismissAnimation: Animation? = NowPlayingPresentationMetrics.presentationAnimation,
        @ViewBuilder content: () -> Content
    ) {
        _isPresented = isPresented
        self.mode = mode
        self.usesSystemInteractiveDismissal = usesSystemInteractiveDismissal
        self.dismissAnimation = dismissAnimation
        self.content = content()
    }

    var body: some View {
        GeometryReader { proxy in
            // MeloX 机制（usesSystemInteractiveDismissal）：
            // fullScreenCover + zoom 转场，下滑收回走系统交
            // 互式 zoom 收回（跟手拖拽、落回迷你播放器封
            // 面），本层只垫全屏底色并叠 MeloX 同款顶部拖
            // 动条（点按收回）；歌词滚动与收回的仲裁由系统
            // zoom 收回 + presentationContentInteraction
            // (.resizes) 处理（滚到顶继续下拉才收回）。
            // 自绘拖拽只留给 pre-iOS 18 的 legacy 呈现（部署
            // 目标 iOS 26，实际不可达，仅保编译与兜底）。
            // 左边缘侧滑收回另走自绘边缘 pan（整高 32pt
            // 触发带、右滑跟手、过阈值收回）：本呈现内没有
            // 导航栈，系统 interactive pop 无从触发，系统
            // zoom 收回又以纵向拖拽为主，侧滑此前基本无
            // 反应。收回仍经 dismiss() 置 isPresented=false，
            // 与下滑收回同一条 zoom 反向落回迷你播放器。
            let isInteractive = proxy.size.width < 720 && mode != .shelf
            let usesCustomDrag = isInteractive && !usesSystemInteractiveDismissal
            // 顶部拖动条只在手机宽度出现（MeloX 竖屏同款）；
            // 横屏靠系统下滑收回与页内关闭按钮。
            let showsDismissalHandle = usesSystemInteractiveDismissal
                && proxy.size.width < 720

            ZStack(alignment: .top) {
                content
                    .environment(\.dismissNowPlayingAction, dismiss)

                if usesCustomDrag {
                    dragIndicator
                } else if showsDismissalHandle {
                    dismissalHandle
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background { Color.black.ignoresSafeArea() }
            .offset(x: edgeDragOffset, y: usesCustomDrag ? dragOffset : 0)
            .background {
                NowPlayingEdgeDismissInstaller(
                    onDragChanged: updateEdgeDrag,
                    onDragEnded: finishEdgeDrag,
                    onDragCancelled: resetEdgeDrag
                )
            }
        }
    }

    private var dragIndicator: some View {
        dragIndicatorSurface
            .contentShape(Rectangle())
            .gesture(dismissGesture)
            .accessibilityLabel("下拉关闭播放页")
            .accessibilityAction(named: Text("关闭播放页"), dismiss)
    }

    /// MeloX 同款顶部拖动条：点按收回播放页（zoom 反向落
    /// 回迷你播放器封面）；下滑收回本身由系统交互式 zoom
    /// 收回接管，这里不挂拖拽手势、不与系统仲裁打架。
    private var dismissalHandle: some View {
        dragIndicatorSurface
            .contentShape(Rectangle())
            .onTapGesture { dismiss() }
            .accessibilityElement()
            .accessibilityLabel("收起播放页")
            .accessibilityHint("点按收回迷你播放器")
            .accessibilityAction { dismiss() }
    }

    private var dragIndicatorSurface: some View {
        ZStack(alignment: .top) {
            Color.clear

            Capsule()
                .fill(.white.opacity(0.38))
                .frame(
                    width: NowPlayingPresentationMetrics.indicatorWidth,
                    height: NowPlayingPresentationMetrics.indicatorHeight
                )
                .padding(.top, NowPlayingPresentationMetrics.indicatorTopSpacing)
        }
        .frame(
            width: NowPlayingPresentationMetrics.indicatorHitWidth,
            height: NowPlayingPresentationMetrics.indicatorHitHeight
        )
        .accessibilityIdentifier("nowPlayingDismissIndicator")
    }

    private var dismissGesture: some Gesture {
        // The surface itself moves during the drag. Measuring in global
        // coordinates keeps the gesture origin fixed and prevents feedback
        // oscillation between the finger and the moving hit target.
        DragGesture(minimumDistance: 3, coordinateSpace: .global)
            .onChanged { value in
                updateDismissDrag(value.translation.height)
            }
            .onEnded { value in
                finishDismissDrag(
                    value.translation.height,
                    value.predictedEndTranslation.height
                )
            }
    }

    private func updateDismissDrag(_ translation: CGFloat) {
        dragOffset = max(translation, 0)
    }

    private func finishDismissDrag(_ translation: CGFloat, _ predictedTranslation: CGFloat) {
        if NowPlayingPresentationMetrics.shouldDismiss(
            translation: translation,
            predictedTranslation: predictedTranslation
        ) {
            dismiss()
        } else {
            withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) {
                dragOffset = 0
            }
        }
    }

    /// 左边缘侧滑跟手：只跟右移，手指回拉过起点时钳制
    /// 为 0，页面不反向露出左侧空白。
    private func updateEdgeDrag(_ translation: CGFloat) {
        guard !edgeDismissInFlight else { return }
        edgeDragOffset = max(translation, 0)
    }

    /// 松手判定：位移或速度过阈值即收回（zoom 反向落回
    /// 迷你播放器，与下滑收回一致），未过阈值弹簧回弹。
    private func finishEdgeDrag(_ translation: CGFloat, _ velocity: CGFloat) {
        guard !edgeDismissInFlight else { return }
        if NowPlayingPresentationMetrics.shouldEdgeDismiss(
            translation: translation,
            velocity: velocity
        ) {
            edgeDismissInFlight = true
            dismiss()
        } else {
            resetEdgeDrag()
        }
    }

    private func resetEdgeDrag() {
        guard !edgeDismissInFlight else { return }
        withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) {
            edgeDragOffset = 0
        }
    }

    private func dismiss() {
        if let dismissAnimation {
            withAnimation(dismissAnimation) {
                isPresented = false
            }
        } else {
            isPresented = false
        }
    }
}

/// 带早期方向锁定的 pan：移动达到 edgeDismissLockDistance
/// 即按累计位移判定方向——右向横向主导立刻 begin，竖向
/// 主导或左滑立刻 fail。普通 UIPanGestureRecognizer 在
/// 约 10pt 处才 begin，与 UIScrollView pan、系统 zoom
/// 交互收回 pan 同阈值竞速且通常落败（对方先 begin 后
/// 本手势被 fail，整段触摸再无机会）；用瞬时速度在
/// gestureRecognizerShouldBegin 里判方向同样不可靠，
/// begin 决策瞬间速度常接近 0 或被纵向抖动主导。方向
/// 锁改用累计位移并提前到 8pt，先于对方 begin，靠
/// simultaneous=false 让对方 fail；竖滑在 8pt 处 fail，
/// 滚动仍在原阈值开始。begin 后交回 super 维护位移与
/// 速度采样，跟手与松手判定不变。
private final class EdgeDismissPanGestureRecognizer: UIPanGestureRecognizer {
    private var startLocation: CGPoint?
    private var directionLocked = false
    /// 方向锁定瞬间的横向累计位移。锁定那一帧不调用
    /// super.touchesMoved（保住 began 的单独投递），
    /// pan.translation 在 began 回调时尚未更新到锁定
    /// 点，协调器以此值作跟手零点，页面从 0 平滑跟起。
    private(set) var lockTranslationX: CGFloat = 0

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        directionLocked = false
        lockTranslationX = 0
        startLocation = touches.first?.location(in: view)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        if directionLocked {
            super.touchesMoved(touches, with: event)
            return
        }
        guard touches.count == 1,
              let startLocation,
              let touch = touches.first else {
            state = .failed
            return
        }
        let location = touch.location(in: view)
        let dx = location.x - startLocation.x
        let dy = location.y - startLocation.y
        guard max(abs(dx), abs(dy)) >= NowPlayingPresentationMetrics.edgeDismissLockDistance else {
            return
        }
        directionLocked = true
        if dx > 0, dx >= abs(dy) {
            lockTranslationX = dx
            state = .began
        } else {
            state = .failed
        }
    }

    override func reset() {
        super.reset()
        startLocation = nil
        directionLocked = false
        lockTranslationX = 0
    }
}

/// 左边缘侧滑收回的 UIKit pan 安装器：手势挂在播放页
/// 宿主视图（顶层 presented VC 的 view）上，与系统
/// zoom 收回 pan 同层级，再靠早期方向锁赢下仲裁；
/// 挂窗口层级太浅，歌词滚动与系统收回 pan 都更深、
/// 先 begin，窗口 pan 恒被 fail（#76 真机侧滑全失效
/// 的主因）。只接收左边缘触发带（edgeDismissWidth，
/// 整高）内起手的触摸，带外横滑（切歌、货架、进度
/// 拖动）完全不经过这条手势；横向主导才接管，竖滑
/// 留给歌词滚动。sheet/歌手页/弹窗盖在上层时其视图
/// 不在宿主视图子树内，触摸根本落不到这条手势，另
/// 有顶层守卫双保险。接管后把位移与速度回给呈现层
/// 做跟手与松手判定。
private struct NowPlayingEdgeDismissInstaller: UIViewControllerRepresentable {
    var onDragChanged: @MainActor (CGFloat) -> Void
    var onDragEnded: @MainActor (CGFloat, CGFloat) -> Void
    var onDragCancelled: @MainActor () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIViewController(context: Context) -> InstallerViewController {
        let viewController = InstallerViewController()
        viewController.coordinator = context.coordinator
        context.coordinator.onDragChanged = onDragChanged
        context.coordinator.onDragEnded = onDragEnded
        context.coordinator.onDragCancelled = onDragCancelled
        return viewController
    }

    func updateUIViewController(_ viewController: InstallerViewController, context: Context) {
        context.coordinator.onDragChanged = onDragChanged
        context.coordinator.onDragEnded = onDragEnded
        context.coordinator.onDragCancelled = onDragCancelled
        viewController.installIfNeeded()
    }

    static func dismantleUIViewController(
        _ viewController: InstallerViewController,
        coordinator: Coordinator
    ) {
        viewController.uninstall()
    }

    final class InstallerViewController: UIViewController {
        weak var coordinator: Coordinator?
        private var pan: EdgeDismissPanGestureRecognizer?
        private weak var installedView: UIView?

        override func loadView() {
            let installerView = InstallerView()
            installerView.onMoveToWindow = { [weak self] in
                self?.installIfNeeded()
            }
            view = installerView
        }

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .clear
            view.isUserInteractionEnabled = false
        }

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            installIfNeeded()
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            installIfNeeded()
        }

        // 入窗即装：didMove 时 view.window 常为 nil，
        // 只靠 didMove/viewDidAppear/update 三处重试仍
        // 可能错过窗口已就绪而 SwiftUI 不再 update 的
        // 时机；入窗的确定回调是 UIView.didMoveToWindow
        // （UIViewController 没有对应方法），由
        // InstallerView 在入窗时回调 installIfNeeded。

        func installIfNeeded() {
            guard pan == nil, let coordinator, let targetView = resolveTargetView() else { return }
            let recognizer = EdgeDismissPanGestureRecognizer(
                target: coordinator,
                action: #selector(Coordinator.handlePan(_:))
            )
            recognizer.delegate = coordinator
            recognizer.maximumNumberOfTouches = 1
            targetView.addGestureRecognizer(recognizer)
            pan = recognizer
            installedView = targetView
            coordinator.installerView = view
        }

        func uninstall() {
            if let pan {
                (installedView ?? pan.view)?.removeGestureRecognizer(pan)
            }
            pan = nil
            installedView = nil
        }

        /// 手势挂载点：顶层 presented VC 的 view（播放页
        /// 宿主视图）。与系统 zoom 收回 pan 同层级、且
        /// sheet 等上层呈现的视图不在其子树内，天然隔
        /// 离；解析不到（呈现链异常）时退回窗口，靠顶层
        /// 守卫兜底，行为不劣于旧实现。
        private func resolveTargetView() -> UIView? {
            guard let window = view.window else { return nil }
            var top = window.rootViewController
            while let presented = top?.presentedViewController {
                top = presented
            }
            if let topView = top?.view, view.isDescendant(of: topView) {
                return topView
            }
            return window
        }

        /// 入窗回调的载体：UIView.didMoveToWindow 是视图
        /// 进入窗口的确定时机，入窗时回调安装器装手势；
        /// 离窗不卸载（卸载由 dismantle 统一处理）。
        final class InstallerView: UIView {
            var onMoveToWindow: (() -> Void)?

            override func didMoveToWindow() {
                super.didMoveToWindow()
                if window != nil {
                    onMoveToWindow?()
                }
            }
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var onDragChanged: (@MainActor (CGFloat) -> Void)?
        var onDragEnded: (@MainActor (CGFloat, CGFloat) -> Void)?
        var onDragCancelled: (@MainActor () -> Void)?
        weak var installerView: UIView?
        /// 方向锁定瞬间的横向累计位移：跟手位移以它为
        /// 零点，页面从 0 平滑跟起，不跳锁定距离那一截。
        private var beginTranslationX: CGFloat = 0

        @objc func handlePan(_ pan: UIPanGestureRecognizer) {
            guard let hostView = pan.view else { return }
            let translation = pan.translation(in: hostView)
            switch pan.state {
            case .began:
                beginTranslationX = (pan as? EdgeDismissPanGestureRecognizer)?.lockTranslationX
                    ?? translation.x
            case .changed:
                MainActor.assumeIsolated { onDragChanged?(translation.x - beginTranslationX) }
            case .ended:
                MainActor.assumeIsolated {
                    onDragEnded?(
                        translation.x - beginTranslationX,
                        pan.velocity(in: hostView).x
                    )
                }
            case .cancelled, .failed:
                MainActor.assumeIsolated { onDragCancelled?() }
            default:
                break
            }
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldReceive touch: UITouch
        ) -> Bool {
            guard let hostView = gestureRecognizer.view else { return false }
            // 顶层守卫在收触摸时判定：sheet/歌手页/弹窗
            // 覆盖时直接不参与本段触摸的仲裁，不拖慢上层
            // 页面的滚动与返回手势。
            guard isPlayerTopmost(hostView: hostView) else { return false }
            // 只接左边缘触发带内起手的触摸：起手点在带外
            // 的横滑不进入这条手势，切歌/货架/进度不受影
            // 响；触发带整高，任意纵向位置起手均可。宿主
            // 视图满屏且不随跟手位移移动（位移在 SwiftUI
            // 内容层），坐标即屏幕坐标。
            return touch.location(in: hostView).x
                <= NowPlayingPresentationMetrics.edgeDismissWidth
        }

        func gestureRecognizerShouldBegin(
            _ gestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            // 方向已由 EdgeDismissPanGestureRecognizer 的
            // 累计位移锁判定（右向横向主导才置 began），
            // 这里不再用瞬时速度二次判方向——begin 决策
            // 瞬间速度常接近 0 或被纵向抖动主导，旧实现
            // 的速度门是侧滑大面积失效的另一主因。只复核
            // 顶层守卫，防收触摸到 begin 之间上层呈现变化。
            guard let hostView = gestureRecognizer.view else { return false }
            return isPlayerTopmost(hostView: hostView)
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            // 不与任何手势同时识别：本手势靠 8pt 方向锁
            // 先于滚动/系统收回 pan begin，begin 后对方被
            // fail；竖滑时本手势在 8pt 处先 fail，对方照
            // 常 begin。歌词纵向滚动、下滑收回、带外切歌
            // 均不受影响。
            false
        }

        /// 顶层 presented VC 的视图包含安装器视图，才说
        /// 明播放页宿主就是当前顶层（无 sheet/歌手页覆
        /// 盖）；呈现转场进行中不接管。手势挂在宿主视
        /// 图上时上层呈现的触摸本就落不到这里，此守卫
        /// 覆盖退回窗口挂载与呈现链变化的情形。
        private func isPlayerTopmost(hostView: UIView) -> Bool {
            guard let installerView, let window = hostView.window else { return false }
            var top = window.rootViewController
            while let presented = top?.presentedViewController {
                top = presented
            }
            guard let top, top.transitionCoordinator == nil else { return false }
            return installerView.isDescendant(of: top.view)
        }
    }
}
#endif

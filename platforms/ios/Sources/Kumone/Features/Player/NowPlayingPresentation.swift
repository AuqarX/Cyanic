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
    /// 收回手柄度量按官方播放页同款：胶囊距顶 8pt、
    /// 60×5、白色 52%；点按命中区全宽、高 34pt。头部
    /// 起始下移至 8+5+13=26，命中区下沿多出的 8pt 落
    /// 在封面顶部留白带，不延伸进标题/歌手行（歌手名
    /// 点按不被吞）；下滑收回走形变 scrub，手柄点按
    /// 以 simultaneous 识别、不挡下滑拖拽起手。
    static let indicatorTopSpacing: CGFloat = 8
    static let indicatorToHeaderSpacing: CGFloat = 13
    static let indicatorWidth: CGFloat = 60
    static let indicatorHeight: CGFloat = 5
    static let indicatorHitHeight: CGFloat = 34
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
    private let usesMorphDismissal: Bool
    private let dismissAnimation: Animation?
    private let onDismissRequest: (() -> Void)?
    /// 手势诊断日志（边缘手势挂载/触发/让行），宿主
    /// 接 DiagnosticLogStore；默认空实现。
    private let onGestureLog: (String) -> Void
    private let content: Content

    @Binding private var isPresented: Bool
    @State private var dragOffset: CGFloat = 0

    init(
        isPresented: Binding<Bool>,
        mode: NowPlayingMode,
        usesMorphDismissal: Bool = false,
        dismissAnimation: Animation? = NowPlayingPresentationMetrics.presentationAnimation,
        onDismissRequest: (() -> Void)? = nil,
        onGestureLog: @escaping (String) -> Void = { _ in },
        @ViewBuilder content: () -> Content
    ) {
        _isPresented = isPresented
        self.mode = mode
        self.usesMorphDismissal = usesMorphDismissal
        self.dismissAnimation = dismissAnimation
        self.onDismissRequest = onDismissRequest
        self.onGestureLog = onGestureLog
        self.content = content()
    }

    var body: some View {
        GeometryReader { proxy in
            // 同层级卡片形变（usesMorphDismissal，#105）：
            // 播放页内容挂在根层形变卡片内（见
            // NowPlayingMorph.swift），下滑 scrub 由形变层
            // 的 pan 手势驱动进度，本层只叠顶部拖动条
            // （点按收回）并安装左边缘收回手势，两者都经
            // onDismissRequest 触发形变反向收回；歌词滚动
            // 与收回的仲裁由 scrub 手势的滚动视图判定处
            // 理。自绘拖拽只留给 pre-iOS 18 的 legacy 呈
            // 现（部署目标 iOS 26，实际不可达，仅保编译
            // 与兜底）。
            let isInteractive = proxy.size.width < 720 && mode != .shelf
            let usesCustomDrag = isInteractive && !usesMorphDismissal
            // 顶部拖动条只在手机宽度出现（官方竖屏同款）；
            // 横屏靠 scrub 收回与页内关闭按钮。
            let showsDismissalHandle = usesMorphDismissal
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
            // 黑底只留给 pre-iOS 18 的自绘拖拽兜底路径；
            // 形变路径的卡面背景由形变层承接（玻璃底+
            // 播放页恒不透明沉浸背景）。
            .background {
                if usesCustomDrag {
                    Color.black.ignoresSafeArea()
                }
            }
            .background {
                if showsDismissalHandle {
                    NowPlayingEdgeDismissInstaller(
                        onTrigger: { dismiss() },
                        onLog: onGestureLog
                    )
                }
            }
            .offset(y: usesCustomDrag ? dragOffset : 0)
        }
    }

    private var dragIndicator: some View {
        dragIndicatorSurface
            .contentShape(Rectangle())
            .gesture(dismissGesture)
            .accessibilityLabel("下拉关闭播放页")
            .accessibilityAction(named: Text("关闭播放页"), dismiss)
    }

    /// 官方同款顶部拖动条：点按收回播放页（形变反向收
    /// 缩回迷你栏）；下滑收回本身由形变层 scrub 接管。
    /// 点按以 simultaneous 识别，手柄区起手的下滑拖拽不被
    /// 点按识别延迟、直接进入 scrub。
    private var dismissalHandle: some View {
        dragIndicatorSurface
            .contentShape(Rectangle())
            .simultaneousGesture(
                TapGesture().onEnded { dismiss() }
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

    private func dismiss() {
        // 形变路径：收回由宿主状态机驱动进度动画，呈现
        // 标志在落位交换时才翻转（见 IOSMainWindow）。
        if usesMorphDismissal, let onDismissRequest {
            onDismissRequest()
            return
        }
        if let dismissAnimation {
            withAnimation(dismissAnimation) {
                isPresented = false
            }
        } else {
            isPresented = false
        }
    }
}

/// 左边缘右滑收回：UIScreenEdgePanGestureRecognizer 装在播放页
/// 宿主视图上，与下滑 scrub 共存。边缘手势以小阈值触发
/// dismiss()，由形变状态机反向动画把卡片收缩回迷你栏
/// （与手柄点按同一路径）。
///
/// 灵敏度与仲裁：起手 8pt 内做方向锁——竖直主导立即失败让
/// 歌词滚动接管；水平主导后，位移 ≥20pt 或位移 ≥10pt 且
/// 速度 ≥450pt/s 即触发。播放页上有 sheet/弹窗时不触发
/// （presentedViewController 非空），避免误收播放页。
private struct NowPlayingEdgeDismissInstaller: UIViewRepresentable {
    let onTrigger: () -> Void
    var onLog: (String) -> Void = { _ in }

    func makeCoordinator() -> Coordinator {
        Coordinator(onTrigger: onTrigger, onLog: onLog)
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        context.coordinator.anchorView = view
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.onTrigger = onTrigger
        context.coordinator.onLog = onLog
        context.coordinator.attachIfNeeded()
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var onTrigger: () -> Void
        var onLog: (String) -> Void
        weak var anchorView: UIView?

        private weak var installedOn: UIView?
        private var recognizer: UIScreenEdgePanGestureRecognizer?
        private var triggered = false
        private var directionLocked = false

        init(
            onTrigger: @escaping () -> Void,
            onLog: @escaping (String) -> Void = { _ in }
        ) {
            self.onTrigger = onTrigger
            self.onLog = onLog
        }

        func attachIfNeeded() {
            // 识别器挂 window（#108）：原挂 anchor.superview
            // （background 分支容器），非内容祖先，边缘
            // 触摸永不达识别器（侧滑收回失效根因，与
            // scrub 同因）。window 挂载后以 edges=.left
            // 与弹窗仲裁限定作用域。
            guard let anchor = anchorView,
                  let host = anchor.window,
                  installedOn !== host else { return }
            detach()
            let edgePan = UIScreenEdgePanGestureRecognizer(
                target: self,
                action: #selector(handleEdgePan(_:))
            )
            edgePan.edges = .left
            edgePan.delegate = self
            edgePan.cancelsTouchesInView = false
            host.addGestureRecognizer(edgePan)
            recognizer = edgePan
            installedOn = host
            onLog("边缘识别器挂载 host=window")
        }

        func detach() {
            if let recognizer {
                installedOn?.removeGestureRecognizer(recognizer)
            }
            recognizer = nil
            installedOn = nil
        }

        @objc private func handleEdgePan(_ recognizer: UIScreenEdgePanGestureRecognizer) {
            guard let view = recognizer.view else { return }
            let translation = recognizer.translation(in: view)
            let velocity = recognizer.velocity(in: view)

            switch recognizer.state {
            case .began:
                triggered = false
                directionLocked = false
            case .changed:
                if !directionLocked {
                    if abs(translation.y) > 12,
                       abs(translation.y) > abs(translation.x) {
                        // 竖直主导：失败让歌词滚动接管。
                        recognizer.isEnabled = false
                        recognizer.isEnabled = true
                        return
                    }
                    if translation.x > 8 {
                        directionLocked = true
                    }
                }
                if !triggered,
                   translation.x >= 20
                    || (translation.x >= 10 && velocity.x >= 450) {
                    triggered = true
                    onLog("边缘收回触发 x=\(Int(translation.x))")
                    onTrigger()
                }
            default:
                break
            }
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            // 播放页上盖着 sheet/弹窗时，边缘手势归上层
            // 呈现，不收回播放页（window 挂载后以根控制
            // 器呈现链判定，#108）。
            let hasPresented = installedOn?.window?
                .rootViewController?.presentedViewController != nil
            if hasPresented {
                onLog("边缘让行 reason=有弹窗")
            }
            return !hasPresented
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }
    }
}

#endif

import SwiftUI

#if os(iOS)
import UIKit

extension Notification.Name {
    /// 封面以上拖动收起区点按（fix233）：拖动面盖住
    /// 背景层后，点按恢复控件经此通知回到播放页，
    /// 与原背景点按同口径。
    static let cyanicNowPlayingTopAreaTapped =
        Notification.Name("cyanic.nowPlayingTopAreaTapped")
}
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
    /// 点按不被吞）；手柄点按收回、下拉拖动收起
    /// （fix233，与封面以上区域同一手势），收起形变
    /// 仍走系统 zoom 反向。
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
/// indicator (tap or pull down to dismiss), the above-artwork
/// pull-down-to-dismiss surface, and the left-edge
/// swipe-to-dismiss recognizer. The presentation itself is the system zoom
/// (fullScreenCover + navigationTransition(.zoom) from the
/// mini player's artwork source, with
/// presentationContentInteraction(.resizes) providing the
/// interactive swipe-down dismissal), wired in
/// `IOSMainWindow`. Playback layout and safe areas remain in
/// `NowPlayingView`.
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

    /// 本次顶部拖动已锁定竖直主导（方向锁，水平主导
    /// 不收起，左边缘手势照常）。fix237：不再做内容
    /// offset 跟手下移——与原收起形态不一致（原收起
    /// 为整卡 zoom 缩小回迷你栏）；手势改 simultaneous
    /// 放行系统 .resizes 交互式缩放，阈值 dismiss
    /// 作系统未接管时的兜底，收起动画与原收起相同。
    @State private var topDragDirectionLocked = false
    @State private var dragOffset: CGFloat = 0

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
            // 横屏靠系统下滑收回与页内关闭按钮。下滑收回
            // 本身由 fullScreenCover 的 .resizes 交互接管
            // （系统 zoom 反向形变回迷你栏封面）。
            let showsDismissalHandle = proxy.size.width < 720 || UIDevice.current.userInterfaceIdiom == .pad

            ZStack(alignment: .top) {
                content
                    .environment(\.dismissNowPlayingAction, dismiss)
                    // 封面以上整片区域下拉收起（fix233）：
                    // 拖动面高度由展开封面锚点顶边定（歌词/
                    // 队列态展开锚点高为零、不挂面，顶部只
                    // 靠抓手条本体拖动，歌词滚动区不参与）。
                    // 面挂在 content 上、抓手条在其上层，
                    // 抓手条点按收回与拖动互不遮挡。
                    .overlayPreferenceValue(
                        ImmersiveArtworkFramePreferenceKey.self
                    ) { frames in
                        GeometryReader { proxy in
                            if let anchor = frames[.expanded] {
                                let artworkFrame = proxy[anchor]
                                if artworkFrame.height > 0 {
                                    topDragSurface(
                                        height: max(
                                            artworkFrame.minY,
                                            NowPlayingPresentationMetrics
                                                .indicatorHitHeight
                                        )
                                    )
                                }
                            }
                        }
                    }

                if showsDismissalHandle {
                    dismissalHandle
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .offset(y: dragOffset)
            .onChange(of: isPresented) { _, presented in
                if !presented { dragOffset = 0 }
            }
            .background {
                if showsDismissalHandle {
                    NowPlayingEdgeDismissInstaller(
                        onTrigger: { dismiss() },
                        onLog: onGestureLog
                    )
                }
            }
        }
    }

    /// 官方同款顶部拖动条：点按收回播放页（系统 zoom
    /// 反向形变回迷你栏）；下拉拖动同样收起（fix233
    /// 加、fix237 统一形态：与封面以上区域同一手势，
    /// 系统交互式缩放跟手、过阈值收起；歌词页顶部
    /// 靠此条拖动，歌词滚动区
    /// 只滚歌词）。点按以 simultaneous 识别，不被拖动
    /// 识别延迟；起手信号（F4-10）由拖动方向锁定时
    /// 发出，Melisma 表面据此装转场模糊门。
    private var dismissalHandle: some View {
        dragIndicatorSurface
            .contentShape(Rectangle())
            .simultaneousGesture(
                TapGesture().onEnded { dismiss() }
            )
            .simultaneousGesture(topDragGesture)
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

    /// 封面以上拖动面：全宽、顶边到封面顶边。点按
    /// 恢复控件（经通知回播放页，与原背景点按同口径，
    /// 控件渐隐行为不变）；下拉拖动收起。
    private func topDragSurface(height: CGFloat) -> some View {
        VStack(spacing: 0) {
            Color.clear
                .frame(maxWidth: .infinity)
                .frame(height: height)
                .contentShape(Rectangle())
                .simultaneousGesture(topDragGesture)
                .simultaneousGesture(
                    TapGesture().onEnded {
                        NotificationCenter.default.post(
                            name: .cyanicNowPlayingTopAreaTapped,
                            object: nil
                        )
                    }
                )
                .accessibilityHidden(true)
            Spacer(minLength: 0)
        }
    }

    /// 顶部下拉收起手势（抓手条与封面以上区域共用，
    /// 方案 A）：simultaneous 挂载放行系统 .resizes +
    /// .zoom 交互——拖动中完全交由系统原生交互式缩放
    /// 接管与收尾，不再在 onEnded 里手动调用 dismiss()
    /// 兜底，避免与系统 .zoom 收尾动画撞车引发二次跳变。
    /// 本手势仅负责在竖直拖动起手时发出 Melisma 模糊
    /// 门信号（F4-10）。
    private var topDragGesture: some Gesture {
        DragGesture(minimumDistance: 10)
            .onChanged { value in
                let translation = value.translation
                if !topDragDirectionLocked {
                    guard abs(translation.height)
                        > abs(translation.width) else { return }
                    topDragDirectionLocked = true
                    signalDismissalDrag()
                }
                dragOffset = max(0, translation.height)
            }
            .onEnded { value in
                let wasLocked = topDragDirectionLocked
                topDragDirectionLocked = false
                guard wasLocked else { return }
                let dy = value.translation.height
                let predicted = value.predictedEndTranslation.height
                if dy > 110 || predicted > 190 {
                    onGestureLog("顶部拖动收回 dy=\(Int(dy))")
                    let totalHeight = UIScreen.main.bounds.height
                    withAnimation(.easeOut(duration: 0.20)) {
                        dragOffset = totalHeight
                    } completion: {
                        var tx = Transaction()
                        tx.disablesAnimations = true
                        withTransaction(tx) {
                            isPresented = false
                        }
                    }
                } else {
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
                        dragOffset = 0
                    }
                }
            }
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

/// 左边缘右滑收回：UIScreenEdgePanGestureRecognizer 装在播放页
/// 宿主视图上，与系统下滑收回共存。边缘手势以小阈值触发
/// dismiss()，系统 zoom 反向形变回迷你栏封面（与手柄
/// 点按同一路径）。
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
            // 触摸永不达识别器（侧滑收回失效根因）。
            // window 挂载后以 edges=.left 与弹窗仲裁
            // 限定作用域。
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

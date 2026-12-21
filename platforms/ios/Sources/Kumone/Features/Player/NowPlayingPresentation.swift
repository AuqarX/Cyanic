import QuartzCore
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
    /// 点按不被吞）；下滑收回走系统 zoom 呈现的
    /// .resizes 交互，手柄点按以 simultaneous 识别、
    /// 不挡下滑拖拽起手。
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

/// fix207 overlay 形变期播放页分层时序（展开模型
/// 用：控件最后淡入、歌名随封面落位淡入、标题/
/// 控件组跟随封面底边上移；收起模型三值恒为
/// 1/1/0，整页刚性平移）。由 NowPlayingMorphCard
/// 按逐帧进度写入，NowPlayingView 分组读取——只
/// 触发读取分组重估，不牵连整页。
private struct NowPlayingMorphControlsOpacityKey: EnvironmentKey {
    static let defaultValue: Double = 1
}

private struct NowPlayingMorphTitleOpacityKey: EnvironmentKey {
    static let defaultValue: Double = 1
}

private struct NowPlayingMorphContentLiftKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

extension EnvironmentValues {
    var nowPlayingMorphControlsOpacity: Double {
        get { self[NowPlayingMorphControlsOpacityKey.self] }
        set { self[NowPlayingMorphControlsOpacityKey.self] = newValue }
    }

    var nowPlayingMorphTitleOpacity: Double {
        get { self[NowPlayingMorphTitleOpacityKey.self] }
        set { self[NowPlayingMorphTitleOpacityKey.self] = newValue }
    }

    var nowPlayingMorphContentLift: CGFloat {
        get { self[NowPlayingMorphContentLiftKey.self] }
        set { self[NowPlayingMorphContentLiftKey.self] = newValue }
    }
}

/// Owns only presentation chrome for Now Playing: the top drag
/// indicator (tap to dismiss) and the left-edge swipe-to-dismiss
/// recognizer. The presentation itself is the system zoom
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
            let showsDismissalHandle = proxy.size.width < 720

            ZStack(alignment: .top) {
                content
                    .environment(\.dismissNowPlayingAction, dismiss)

                if showsDismissalHandle {
                    dismissalHandle
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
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
    /// 反向形变回迷你栏）；下滑收回本身由系统 .resizes
    /// 交互接管。点按以 simultaneous 识别，手柄区起手
    /// 的下滑拖拽不被点按识别延迟、直接进入系统收回。
    private var dismissalHandle: some View {
        dragIndicatorSurface
            .contentShape(Rectangle())
            .simultaneousGesture(
                TapGesture().onEnded { dismiss() }
            )
            // 起手下滑信号（F4-10）：simultaneous 只发
            // 信号不消费，下滑拖拽照常进入系统
            // .resizes 收回；Melisma 表面据此装转场
            // 模糊门。非手柄区起手的系统下滑无钩子，
            // 不在此覆盖（残余）。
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

// MARK: - fix206 overlay 卡片形变转场（路线 B spike）

/// 播放页封面的目标几何（全局坐标）：layoutFrame 是封面
/// 槽位（未计暂停缩放），visualFrame 是计入暂停缩放后
/// 实际可见的封面帧，visualCornerRadius 是可见帧对应
/// 的圆角（layout 圆角乘缩放系数）。overlay 的单元素
/// 封面按 visualFrame 落位，起手/落位零跳变以此为准。
struct NowPlayingArtworkTargetGeometry: Equatable {
    var layoutFrame: CGRect
    var visualFrame: CGRect
    var visualCornerRadius: CGFloat

    static func == (
        lhs: NowPlayingArtworkTargetGeometry,
        rhs: NowPlayingArtworkTargetGeometry
    ) -> Bool {
        lhs.layoutFrame == rhs.layoutFrame
            && lhs.visualFrame == rhs.visualFrame
            && lhs.visualCornerRadius == rhs.visualCornerRadius
    }
}

/// 迷你栏 accessory（tabViewBottomAccessory 内容）的全局
/// 帧上报。底栏常态与滚动收缩态各报各的实际帧，overlay
/// 卡片起手直接用上报值，不做位置推算。
struct NowPlayingAccessoryFramePreferenceKey: PreferenceKey {
    static var defaultValue: CGRect = .zero

    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next.width > 0, next.height > 0 {
            value = next
        }
    }
}

/// 迷你栏封面位的全局帧上报（形变起手封面帧）。
struct NowPlayingMiniArtworkFramePreferenceKey: PreferenceKey {
    static var defaultValue: CGRect = .zero

    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next.width > 0, next.height > 0 {
            value = next
        }
    }
}

/// 播放页大封面的目标几何上报（形变落位封面帧）。
/// 紧凑布局经锚点换算、宽屏/横屏经封面背景几何，两条
/// 路共用此键；歌词/队列态锚点高度为 0 时不覆盖上一帧
/// 有效目标（保留展开态落位，供收起形变使用）。
struct NowPlayingArtworkTargetPreferenceKey: PreferenceKey {
    static var defaultValue: NowPlayingArtworkTargetGeometry? = nil

    static func reduce(
        value: inout NowPlayingArtworkTargetGeometry?,
        nextValue: () -> NowPlayingArtworkTargetGeometry?
    ) {
        if let next = nextValue(),
           next.visualFrame.width > 0,
           next.visualFrame.height > 0 {
            value = next
        }
    }
}

extension CGRect {
    /// 绕中心缩放后的帧（封面暂停缩放的可见帧换算）。
    func scaledAroundCenter(by factor: CGFloat) -> CGRect {
        let scaledWidth = width * factor
        let scaledHeight = height * factor
        return CGRect(
            x: midX - scaledWidth / 2,
            y: midY - scaledHeight / 2,
            width: scaledWidth,
            height: scaledHeight
        )
    }
}

#if os(iOS)
/// 形变期帧率探针（fix206）：只在形变/拖动期间运行，
/// 记录相邻帧间隔，结算时一次性经日志落诊断。回调只
/// 做时间戳减法与计数，不触碰视图树，自身开销可忽略；
/// 120Hz 下正常帧间隔约 8.33ms，>16.7ms 记为掉帧
/// （>2× 正常帧时长）。start 在已有会话运行时保留计
/// 数（拖动→收起动画衔接不丢帧样本），结算后下一次
/// start 重新计数。display link 挂主 runloop、启停
/// 均在主线程调用，计数状态只在主线程访问。
final class NowPlayingTransitionFrameProbe: NSObject {
    private var displayLink: CADisplayLink?
    private var lastTimestamp: CFTimeInterval = 0
    private var frameCount = 0
    private var droppedCount = 0
    private var worstIntervalMs: Double = 0
    private var totalIntervalMs: Double = 0
    private var intervalCount = 0

    func start() {
        guard displayLink == nil else { return }
        lastTimestamp = 0
        frameCount = 0
        droppedCount = 0
        worstIntervalMs = 0
        totalIntervalMs = 0
        intervalCount = 0
        let link = CADisplayLink(
            target: self,
            selector: #selector(handleFrame(_:))
        )
        link.preferredFrameRateRange = CAFrameRateRange(
            minimum: 80,
            maximum: 120,
            preferred: 120
        )
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    /// 停止并返回结算文案（帧数/最差间隔/掉帧次数/平均
    /// fps）；无有效采样时返回 nil，调用方不落日志。
    func stopAndSummarize() -> String? {
        stop()
        guard intervalCount > 0 else { return nil }
        let averageMs = totalIntervalMs / Double(intervalCount)
        let averageFPS = averageMs > 0 ? 1000.0 / averageMs : 0
        return "frames=\(frameCount) worst=\(String(format: "%.1f", worstIntervalMs))ms dropped=\(droppedCount) avgFPS=\(String(format: "%.1f", averageFPS))"
    }

    private func stop() {
        displayLink?.invalidate()
        displayLink = nil
    }

    @objc private func handleFrame(_ link: CADisplayLink) {
        let timestamp = link.timestamp
        frameCount += 1
        if lastTimestamp > 0 {
            let intervalMs = (timestamp - lastTimestamp) * 1000
            intervalCount += 1
            totalIntervalMs += intervalMs
            if intervalMs > worstIntervalMs {
                worstIntervalMs = intervalMs
            }
            if intervalMs > 16.7 {
                droppedCount += 1
            }
        }
        lastTimestamp = timestamp
    }
}

#endif

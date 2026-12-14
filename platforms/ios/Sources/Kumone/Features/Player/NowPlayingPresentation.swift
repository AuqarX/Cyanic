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
    /// 收回手柄度量按 MeloX dismissalHandle 原样
    /// （GPL-3.0）：胶囊距顶 8pt、60×5、白色 52%；
    /// 点按命中区全宽、高 34pt。头部起始下移至
    /// 8+5+13=26，命中区下沿多出的 8pt 落在封面顶部
    /// 留白带，不延伸进标题/歌手行（歌手名点按不被
    /// 吞，2026-12-14 反馈口径不变）；下滑收回走系统
    /// 交互式 zoom，不受命中区高度影响。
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
    private let usesSystemInteractiveDismissal: Bool
    private let dismissAnimation: Animation?
    private let content: Content

    @Binding private var isPresented: Bool
    @State private var dragOffset: CGFloat = 0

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
        if let dismissAnimation {
            withAnimation(dismissAnimation) {
                isPresented = false
            }
        } else {
            isPresented = false
        }
    }
}

#endif

import SwiftUI

#if os(iOS)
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
    static let indicatorHitHeight: CGFloat = 82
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
    /// Horizontal swipe-back thresholds, mirroring the vertical pair but a
    /// little more deliberate: the page has the full width to travel.
    static let swipeBackDismissDistance: CGFloat = 120
    static let swipeBackDismissPrediction: CGFloat = 240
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

    static func shouldSwipeBackDismiss(
        translation: CGFloat,
        predictedTranslation: CGFloat
    ) -> Bool {
        translation > swipeBackDismissDistance
            || predictedTranslation > swipeBackDismissPrediction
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

struct NowPlayingDismissDragAction {
    let onChanged: (CGFloat) -> Void
    let onEnded: (CGFloat, CGFloat) -> Void
}

private struct DismissNowPlayingDragActionKey: EnvironmentKey {
    static let defaultValue: NowPlayingDismissDragAction? = nil
}

extension EnvironmentValues {
    var dismissNowPlayingAction: (() -> Void)? {
        get { self[DismissNowPlayingActionKey.self] }
        set { self[DismissNowPlayingActionKey.self] = newValue }
    }

    var dismissNowPlayingDragAction: NowPlayingDismissDragAction? {
        get { self[DismissNowPlayingDragActionKey.self] }
        set { self[DismissNowPlayingDragActionKey.self] = newValue }
    }
}

/// Global frames of horizontal controls inside the player (progress
/// scrubber, volume, vocal slider) that must never start a swipe-back.
/// Controls register their window-space frame; the swipe-back gesture
/// checks its start location against these before engaging.
final class NowPlayingSwipeBackExclusionStore {
    static let shared = NowPlayingSwipeBackExclusionStore()

    private var frames: [String: CGRect] = [:]

    private init() {}

    func setFrame(_ rect: CGRect, for id: String) {
        frames[id] = rect
    }

    func removeFrame(for id: String) {
        frames[id] = nil
    }

    func contains(_ point: CGPoint) -> Bool {
        frames.values.contains { $0.insetBy(dx: -10, dy: -14).contains(point) }
    }
}

/// Attach as a background to a horizontal control so swipe-back ignores
/// touches that start on it.
struct NowPlayingSwipeBackExclusionReporter: View {
    let id: String

    var body: some View {
        GeometryReader { proxy in
            Color.clear
                .onAppear {
                    NowPlayingSwipeBackExclusionStore.shared.setFrame(
                        proxy.frame(in: .global),
                        for: id
                    )
                }
                .onChange(of: proxy.frame(in: .global)) { rect in
                    NowPlayingSwipeBackExclusionStore.shared.setFrame(rect, for: id)
                }
                .onDisappear {
                    NowPlayingSwipeBackExclusionStore.shared.removeFrame(for: id)
                }
        }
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
    @State private var swipeOffsetX: CGFloat = 0
    /// nil = axis undecided, true = horizontal swipe-back engaged,
    /// false = this drag belongs to something else (scroll, scrub, …).
    @State private var swipeAxisEngaged: Bool?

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
            // 唱片架自己处理左右滑动，不能让下滑关闭手势跟它抢。
            let isInteractive = proxy.size.width < 720 && mode != .classic && mode != .shelf
            let usesCustomDrag = isInteractive
            let swipeProgress = min(
                max(swipeOffsetX / max(proxy.size.width, 1), 0),
                1
            )

            ZStack(alignment: .top) {
                content
                    .environment(\.dismissNowPlayingAction, dismiss)
                    .environment(
                        \.dismissNowPlayingDragAction,
                        dismissDragAction(usesCustomDrag: usesCustomDrag)
                    )

                if isInteractive {
                    dragIndicator
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .scaleEffect(1 - 0.04 * swipeProgress)
            .clipShape(
                RoundedRectangle(
                    cornerRadius: 28 * swipeProgress,
                    style: .continuous
                )
            )
            .shadow(
                color: .black.opacity(0.25 * Double(swipeProgress)),
                radius: 24,
                x: -8,
                y: 0
            )
            .offset(
                x: usesCustomDrag ? swipeOffsetX : 0,
                y: usesCustomDrag ? dragOffset : 0
            )
            .simultaneousGesture(
                swipeBackGesture(enabled: isInteractive, width: proxy.size.width)
            )
            .interactiveDismissDisabled(usesCustomDrag)
            .onChange(of: isPresented) { presented in
                if !presented {
                    swipeOffsetX = 0
                    swipeAxisEngaged = nil
                }
            }
        }
    }

    @ViewBuilder
    private var dragIndicator: some View {
        if usesSystemInteractiveDismissal {
            dragIndicatorSurface
                .accessibilityLabel("下拉关闭播放页")
                .accessibilityAction(named: Text("关闭播放页"), dismiss)
        } else {
            dragIndicatorSurface
                .contentShape(Rectangle())
                .gesture(dismissGesture)
                .accessibilityLabel("下拉关闭播放页")
                .accessibilityAction(named: Text("关闭播放页"), dismiss)
        }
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

    private func dismissDragAction(usesCustomDrag: Bool) -> NowPlayingDismissDragAction {
        NowPlayingDismissDragAction(
            onChanged: { translation in
                guard usesCustomDrag else { return }
                updateDismissDrag(translation)
            },
            onEnded: { translation, predicted in
                guard usesCustomDrag else { return }
                finishDismissDrag(translation, predicted)
            }
        )
    }

    /// Anywhere rightward swipe: the page follows the finger, then either
    /// slides out (enough distance or velocity) or springs back. Engages
    /// only on a clearly horizontal drag, never from a registered
    /// horizontal control, and never while the vertical dismissal drag is
    /// already moving the page — the two axis rules are mutually exclusive.
    private func swipeBackGesture(enabled: Bool, width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 14, coordinateSpace: .global)
            .onChanged { value in
                guard enabled else { return }
                if swipeAxisEngaged == nil {
                    if NowPlayingSwipeBackExclusionStore.shared.contains(value.startLocation)
                        || dragOffset > 0 {
                        swipeAxisEngaged = false
                    } else if abs(value.translation.width) > abs(value.translation.height) * 1.2 {
                        swipeAxisEngaged = true
                    } else if abs(value.translation.height) > abs(value.translation.width) {
                        swipeAxisEngaged = false
                    }
                }
                guard swipeAxisEngaged == true else { return }
                swipeOffsetX = max(value.translation.width, 0)
            }
            .onEnded { value in
                let engaged = swipeAxisEngaged == true
                swipeAxisEngaged = nil
                guard enabled, engaged else { return }
                finishSwipeBack(
                    translation: value.translation.width,
                    predicted: value.predictedEndTranslation.width,
                    width: width
                )
            }
    }

    private func finishSwipeBack(translation: CGFloat, predicted: CGFloat, width: CGFloat) {
        if NowPlayingPresentationMetrics.shouldSwipeBackDismiss(
            translation: translation,
            predictedTranslation: predicted
        ) {
            // Slide out under our own spring first, then drop the
            // presentation without animation so the system zoom/slide
            // dismissal does not replay on top of the swipe.
            withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                swipeOffsetX = width
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.32) {
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    isPresented = false
                }
            }
        } else {
            withAnimation(.spring(response: 0.38, dampingFraction: 0.82)) {
                swipeOffsetX = 0
            }
        }
    }

    private func updateDismissDrag(_ translation: CGFloat) {
        guard swipeOffsetX == 0 else { return }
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

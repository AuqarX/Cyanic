import Observation
import SwiftUI

// MARK: - Shared cover rotation phase

/// One 4 s phase clock for every rotating cover (heat
/// fix H05): home cards and imported-playlist cells used
/// to run one sleep loop per grid cell. Views retain the
/// clock while visible and read `phase`; a single timer
/// advances the phase for all of them, and it stops in
/// the background or when nothing retains it.
@MainActor
@Observable
final class CoverRotationClock {
    static let shared = CoverRotationClock()

    private(set) var phase = 0

    @ObservationIgnored private var retainCount = 0
    @ObservationIgnored private var timer: Timer?
    #if os(iOS)
    @ObservationIgnored private var lifecycleObservers: [NSObjectProtocol] = []
    #endif

    private init() {
        #if os(iOS)
        let center = NotificationCenter.default
        lifecycleObservers.append(center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.stopTimer() }
        })
        lifecycleObservers.append(center.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.startTimerIfNeeded() }
        })
        #endif
    }

    func retain() {
        retainCount += 1
        startTimerIfNeeded()
    }

    func release() {
        retainCount = max(0, retainCount - 1)
        if retainCount == 0 { stopTimer() }
    }

    private func startTimerIfNeeded() {
        guard timer == nil, retainCount > 0 else { return }
        let timer = Timer(timeInterval: 4, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.phase += 1 }
        }
        // fix227-C ⑧ 封面轮换为非播放关键维护节拍：
        // tolerance 由 0.25 放宽到周期 20%（0.8s），
        // 允许系统合并唤醒，轮换相位视觉无感。
        timer.tolerance = 0.8
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }
}

// MARK: - Skeletons

/// 骨架流光相位（0..<1，1.5 秒一周期）：由
/// SkeletonTimelineScope 的单一 TimelineView 驱动
/// 并经环境下发，同屏全部骨架共享一条时间线、
/// 流光同步，不再每块骨架各带一个 30fps
/// TimelineView（#137 P5/A23）。
private struct SkeletonPhaseKey: EnvironmentKey {
    static let defaultValue: Double? = nil
}

extension EnvironmentValues {
    var skeletonPhase: Double? {
        get { self[SkeletonPhaseKey.self] }
        set { self[SkeletonPhaseKey.self] = newValue }
    }
}

/// 骨架时间线作用域：子树内只建一条 TimelineView。
/// 已有外层作用域时直接透传（嵌套不重复建线）；
/// 场景非活跃（后台/非活跃）或开启「减弱动态
/// 效果」时停帧，骨架静止呈现。离屏骨架随懒加载
/// 容器回收自然停帧。
struct SkeletonTimelineScope<Content: View>: View {
    @ViewBuilder var content: () -> Content

    @Environment(\.skeletonPhase) private var inheritedPhase
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if inheritedPhase != nil {
            content()
        } else {
            TimelineView(.animation(
                minimumInterval: 1 / 30,
                paused: scenePhase != .active || reduceMotion
            )) { context in
                content()
                    .environment(\.skeletonPhase, Self.phase(at: context.date))
            }
        }
    }

    private static func phase(at date: Date) -> Double {
        date.timeIntervalSinceReferenceDate
            .truncatingRemainder(dividingBy: 1.5) / 1.5
    }
}

struct SkeletonView: View {
    var cornerRadius: CGFloat = Theme.Radius.standard

    var body: some View {
        SkeletonTimelineScope {
            SkeletonShimmer(cornerRadius: cornerRadius)
        }
    }
}

/// 骨架流光本体：只读环境相位渲染，不自带时间线。
private struct SkeletonShimmer: View {
    var cornerRadius: CGFloat

    @Environment(\.skeletonPhase) private var phase

    var body: some View {
        let currentPhase = phase ?? 0
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(.quaternary.opacity(0.5))
            .overlay(
                GeometryReader { geo in
                    LinearGradient(
                        colors: [.clear, .primary.opacity(0.08), .clear],
                        startPoint: .leading, endPoint: .trailing
                    )
                    .frame(width: geo.size.width * 0.6)
                    .offset(x: (geo.size.width * 1.6) * currentPhase - geo.size.width * 0.6)
                }
            )
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

struct SkeletonCardView: View {
    var size: CGFloat = Theme.Layout.cardSize

    var body: some View {
        SkeletonTimelineScope {
            VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                SkeletonView().frame(width: size, height: size)
                SkeletonView(cornerRadius: Theme.Radius.badge).frame(width: size * 0.8, height: 12)
                SkeletonView(cornerRadius: Theme.Radius.badge).frame(width: size * 0.5, height: 10)
            }
        }
    }
}

struct SkeletonShelf: View {
    var body: some View {
        SkeletonTimelineScope {
            VStack(alignment: .leading, spacing: Theme.Spacing.xxl) {
                SkeletonView(cornerRadius: Theme.Radius.badge).frame(width: 120, height: 20)
                HStack(spacing: Theme.Spacing.page) {
                    ForEach(0..<6, id: \.self) { _ in
                        SkeletonCardView()
                    }
                }
            }
        }
    }
}

// MARK: - Staggered entrance

private enum AnimationCache {
    nonisolated(unsafe) static var animated = Set<String>()

    static func hasAnimated(_ key: String) -> Bool { animated.contains(key) }

    static func markAnimated(_ key: String) {
        if animated.count > 600 { animated.removeAll() }
        animated.insert(key)
    }
}

struct StaggeredAppearanceModifier: ViewModifier {
    let index: Int
    var itemID: String

    @State private var isVisible = false

    func body(content: Content) -> some View {
        content
            // Fade only: a vertical offset left cards at different heights when the
            // animation was interrupted (e.g. with a live wallpaper behind the page).
            .opacity(isVisible ? 1 : 0)
            .onAppear {
                if Platform.isReduceMotionEnabled
                    || AnimationCache.hasAnimated(itemID) {
                    isVisible = true
                    return
                }
                withAnimation(AppAnimation.snappy.delay(AppAnimation.stagger(for: index))) {
                    isVisible = true
                }
                AnimationCache.markAnimated(itemID)
            }
    }
}

extension View {
    func staggeredAppearance(index: Int, id: String) -> some View {
        modifier(StaggeredAppearanceModifier(index: index, itemID: id))
    }
}

// MARK: - Section header

struct SectionHeader: View {
    let title: LocalizedStringKey
    var subtitle: String?
    var action: (() -> Void)?
    /// value 导航目标（#123 栈序统一）：非空时标题行走
    /// NavigationLink 进当前栈，不再用 item 型呈现。
    var destination: Destination? = nil

    @State private var isHovering = false

    private var label: some View {
        HStack(spacing: Theme.Spacing.xs) {
            Text(title)
                .font(AppFont.font(.title2, weight: .semibold))
                .foregroundStyle(.primary)
            Image(systemName: "chevron.right")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.tertiary)
                .offset(x: isHovering ? 2 : 0)
        }
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            if let destination {
                NavigationLink(value: destination) { label }
                    .buttonStyle(.plain)
                    .onHover { hovering in
                        withAnimation(AppAnimation.quick) { isHovering = hovering }
                    }
            } else if let action {
                Button(action: action) { label }
                    .buttonStyle(.plain)
                    .onHover { hovering in
                        withAnimation(AppAnimation.quick) { isHovering = hovering }
                    }
            } else {
                Text(title)
                    .font(AppFont.font(.title2, weight: .semibold))
            }
            if let subtitle {
                Text(subtitle)
                    .font(AppFont.font(.subheadline))
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
    }
}

// MARK: - Badges

struct PlayCountBadge: View {
    let count: Int

    var body: some View {
        HStack(spacing: Theme.Spacing.xs) {
            Image(systemName: "play.fill")
                .font(.system(size: 8, weight: .bold))
            Text(Formatters.playCount(count))
                .font(AppFont.font(size: 10, weight: .semibold))
        }
        .foregroundStyle(.white)
        .padding(.horizontal, Theme.Spacing.md)
        .padding(.vertical, Theme.Spacing.xs)
        .background(.black.opacity(0.35), in: Capsule())
        .background(Theme.Glass.staticMaterial.opacity(0.6), in: Capsule())
    }
}

struct VIPBadge: View {
    /// 1 = 普通 VIP，2 = SVIP（「必须会员才能听」的版权歌）。
    var level: Int = 1

    private var isSVIP: Bool { level >= 2 }
    private var tint: Color {
        isSVIP
            ? Color(red: 0.83, green: 0.62, blue: 0.20)
            : Theme.accent
    }

    var body: some View {
        Text(isSVIP ? "SVIP" : "VIP")
            .font(AppFont.font(size: 8.5, weight: .bold))
            .foregroundStyle(tint)
            .padding(.horizontal, Theme.Spacing.xs)
            .padding(.vertical, Theme.Spacing.micro)
            .background(
                RoundedRectangle(cornerRadius: Theme.Radius.badge, style: .continuous)
                    .fill(tint.opacity(0.14))
            )
            .overlay(
                RoundedRectangle(cornerRadius: Theme.Radius.badge, style: .continuous)
                    .stroke(tint.opacity(isSVIP ? 1 : 0.8), lineWidth: 1)
            )
            .fixedSize()
    }
}

/// Styled membership title, such as 黑胶 VIP / 黑胶 SVIP. Song badges stay plain.
struct PlatformMembershipBadge: View {
    var title: String = "VIP"

    var body: some View {
        HStack(spacing: Theme.Spacing.xs) {
            Image(systemName: "crown.fill")
                .font(.system(size: 8, weight: .bold))
            Text(title)
                .font(AppFont.font(size: 10, weight: .heavy))
        }
        .foregroundStyle(
            LinearGradient(
                colors: [Color(red: 0.28, green: 0.14, blue: 0.02), Color(red: 0.55, green: 0.28, blue: 0.04)],
                startPoint: .top,
                endPoint: .bottom
            )
        )
        .padding(.horizontal, Theme.Spacing.md)
        .padding(.vertical, Theme.Spacing.xs)
        .background {
            Capsule()
                .fill(
                    LinearGradient(
                        colors: [
                            Color(red: 1.0, green: 0.96, blue: 0.78),
                            Color(red: 0.96, green: 0.78, blue: 0.34),
                            Color(red: 0.78, green: 0.52, blue: 0.14)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .overlay(alignment: .top) {
                    Capsule()
                        .fill(.white.opacity(0.55))
                        .frame(height: 6)
                        .offset(y: 1)
                }
        }
        .overlay {
            Capsule().strokeBorder(
                LinearGradient(
                    colors: [.white.opacity(0.9), Color(red: 0.55, green: 0.32, blue: 0.05).opacity(0.7)],
                    startPoint: .top,
                    endPoint: .bottom
                ),
                lineWidth: 0.8
            )
        }
        .shadow(color: Color(red: 0.72, green: 0.45, blue: 0.08).opacity(0.45), radius: 3, y: 1)
        .fixedSize()
    }
}

struct QualityTag: View {
    let text: String

    var body: some View {
        Text(text)
            .font(AppFont.font(size: 9, weight: .semibold))
            .foregroundStyle(Theme.accent)
            .padding(.horizontal, Theme.Spacing.sm)
            .padding(.vertical, Theme.Spacing.micro)
            .overlay(
                RoundedRectangle(cornerRadius: Theme.Radius.badge, style: .continuous)
                    .stroke(Theme.accent.opacity(0.7), lineWidth: 1)
            )
    }
}

// MARK: - Hover play overlay

struct PlayOverlayButton: View {
    var visible: Bool
    var size: CGFloat = 40
    let action: () -> Void

    var body: some View {
        #if os(macOS)
        Button(action: action) {
            Image(systemName: "play.fill")
                .font(.system(size: size * 0.38, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: size, height: size)
                .background(Theme.accent.opacity(0.92), in: Circle())
                .shadow(color: .black.opacity(0.3), radius: 8, y: 3)
        }
        .buttonStyle(.pressable)
        .opacity(visible ? 1 : 0)
        .scaleEffect(visible ? 1 : 0.7)
        .animation(AppAnimation.spring, value: visible)
        // Opacity alone leaves it clickable while invisible.
        .allowsHitTesting(visible)
        #else
        EmptyView()
        #endif
    }
}

// MARK: - Marquee

/// Scrolls text horizontally when it overflows, with faded edges.
///
/// Driven by Core Animation rather than SwiftUI. This view sits permanently in
/// the player bar, and a `repeatForever` SwiftUI animation keeps the entire view
/// graph re-rendering for as long as it runs — measured at ~15% of a core, for
/// as long as the current title happened to be long enough to scroll. A
/// `CABasicAnimation` is handed to the render server once and then costs this
/// process nothing.
struct MarqueeText: View {
    let text: String
    var fontSize: CGFloat = 13
    var fontWeight: PlatformFont.Weight = .medium

    var body: some View {
        MarqueeTextView.Representable(text: text, fontSize: fontSize, weight: fontWeight)
    }
}

final class MarqueeTextView: PlatformView {
    /// Gap between the two copies of the text.
    private static let gap: CGFloat = 32
    /// Points per second.
    private static let speed: CGFloat = 24
    /// Pause before a new title starts travelling, so it can be read first.
    private static let leadIn: CFTimeInterval = 1.6
    private static let fadeFraction = 0.06

    private let scroller = CALayer()
    private let first = CATextLayer()
    private let second = CATextLayer()
    private let fade = CAGradientLayer()

    private var text: String
    private var fontSize: CGFloat
    private var weight: PlatformFont.Weight
    private var fontVersion: Int = AppFont.version
    private var textWidth: CGFloat = 0
    /// Guards against re-running layout on every display cycle: the host view
    /// calls layout() each frame while an animation is in flight, and tearing
    /// the animation down and rebuilding it there costs more than the SwiftUI
    /// version ever did.
    private var laidOutFor: CGSize = .zero
    private var needsMarquee: Bool { textWidth > bounds.width + 1 }

    /// `NSView.layer` is optional (needs `wantsLayer`); `UIView.layer` is not.
    /// A single optional accessor lets the shared setup code work on both.
    private var hostLayer: CALayer? { layer }

    init(text: String, fontSize: CGFloat, weight: PlatformFont.Weight) {
        self.text = text
        self.fontSize = fontSize
        self.weight = weight
        super.init(frame: .zero)
        #if os(macOS)
        wantsLayer = true
        #endif
        hostLayer?.addSublayer(scroller)
        scroller.addSublayer(first)
        scroller.addSublayer(second)
        hostLayer?.mask = fade
        fade.startPoint = CGPoint(x: 0, y: 0.5)
        fade.endPoint = CGPoint(x: 1, y: 0.5)
        for textLayer in [first, second] {
            textLayer.contentsScale = 2
            textLayer.truncationMode = .none
            textLayer.isWrapped = false
        }
        applyText()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func update(text: String, fontSize: CGFloat, weight: PlatformFont.Weight) {
        let version = AppFont.version
        guard text != self.text || fontSize != self.fontSize || weight != self.weight
            || version != fontVersion else { return }
        self.text = text
        self.fontSize = fontSize
        self.weight = weight
        self.fontVersion = version
        applyText()
        relayout()
    }

    private var font: PlatformFont { AppFont.uiFont(size: fontSize, weight: weight) }

    private var labelColor: CGColor {
        #if os(macOS)
        return NSColor.labelColor.cgColor
        #else
        return UIColor.label.cgColor
        #endif
    }

    private func applyText() {
        let font = self.font
        textWidth = (text as NSString).size(withAttributes: [.font: font]).width.rounded(.up)
        for textLayer in [first, second] {
            textLayer.string = text
            textLayer.font = font
            textLayer.fontSize = fontSize
            textLayer.foregroundColor = labelColor
        }
    }

    #if os(macOS)
    override func layout() {
        super.layout()
        guard bounds.size != laidOutFor else { return }
        relayout()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        // A CGColor is a snapshot; unlike a dynamic NSColor it won't follow the
        // appearance on its own.
        first.foregroundColor = labelColor
        second.foregroundColor = labelColor
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let scale = window?.backingScaleFactor ?? 2
        first.contentsScale = scale
        second.contentsScale = scale
        relayout()
    }
    #else
    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.size != laidOutFor else { return }
        relayout()
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        first.foregroundColor = labelColor
        second.foregroundColor = labelColor
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        let scale = window?.screen.scale ?? 2
        first.contentsScale = scale
        second.contentsScale = scale
        relayout()
    }
    #endif

    private func relayout() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        laidOutFor = bounds.size
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let lineHeight = ceil(font.ascender - font.descender)
        let y = ((bounds.height - lineHeight) / 2).rounded()
        first.frame = CGRect(x: 0, y: y, width: textWidth, height: lineHeight)
        second.frame = CGRect(x: textWidth + Self.gap, y: y, width: textWidth, height: lineHeight)
        second.isHidden = !needsMarquee
        scroller.anchorPoint = .zero
        scroller.bounds = CGRect(x: 0, y: 0,
                                 width: textWidth * 2 + Self.gap, height: bounds.height)
        scroller.position = .zero
        fade.frame = bounds
        fade.colors = fadeColors()
        fade.locations = fadeLocations()

        CATransaction.commit()
        restartAnimation()
    }

    private func fadeColors() -> [CGColor] {
        let opaque = PlatformColor.black.cgColor
        let clear = PlatformColor.black.withAlphaComponent(0).cgColor
        guard needsMarquee else { return [opaque, opaque, opaque, opaque] }
        return [clear, opaque, opaque, clear]
    }

    private func fadeLocations() -> [NSNumber] {
        guard needsMarquee else { return [0, 0, 1, 1] }
        return [0, NSNumber(value: Self.fadeFraction),
                NSNumber(value: 1 - Self.fadeFraction), 1]
    }

    private func restartAnimation() {
        scroller.removeAnimation(forKey: "marquee")
        guard needsMarquee, !Platform.isReduceMotionEnabled else { return }

        let distance = textWidth + Self.gap
        let animation = CABasicAnimation(keyPath: "position.x")
        animation.byValue = -distance
        animation.duration = CFTimeInterval(distance / Self.speed)
        animation.repeatCount = .infinity
        animation.isRemovedOnCompletion = false
        animation.beginTime = CACurrentMediaTime() + Self.leadIn
        scroller.add(animation, forKey: "marquee")
    }

    // MARK: Bridge

    struct Representable: PlatformViewRepresentable {
        let text: String
        let fontSize: CGFloat
        let weight: PlatformFont.Weight

        #if os(macOS)
        func makeNSView(context: Context) -> MarqueeTextView {
            MarqueeTextView(text: text, fontSize: fontSize, weight: weight)
        }
        func updateNSView(_ view: MarqueeTextView, context: Context) {
            view.update(text: text, fontSize: fontSize, weight: weight)
        }
        #else
        func makeUIView(context: Context) -> MarqueeTextView {
            MarqueeTextView(text: text, fontSize: fontSize, weight: weight)
        }
        func updateUIView(_ view: MarqueeTextView, context: Context) {
            view.update(text: text, fontSize: fontSize, weight: weight)
        }
        #endif
    }
}


import SwiftUI
#if os(iOS)
import Observation
#endif

/// Design tokens: color, radius, spacing, layout metrics.
enum Theme {
    /// NetEase red, tuned slightly warmer for macOS.
    static var accent: Color { AppAccent.current.color }
    static var accentDeep: Color { AppAccent.current.deepColor }

    static var accentGradient: LinearGradient {
        LinearGradient(
            colors: [AppAccent.current.lightColor, accentDeep],
            startPoint: .topLeading, endPoint: .bottomTrailing
        )
    }

    /// 圆角档位（#138 收敛）：缩略图小圆角、行、卡片、面板、
    /// 大卡/设置卡五类语义对齐 Apple Music 同类控件；全部
    /// 配合 `.continuous` 使用。字面量映射见 #138 报告：
    /// ≤5→badge、6–7→small、8–9→standard、10–11→thumb、
    /// 12→large、14–18→card、19–22→panel、24–30→sheet。
    enum Radius {
        static let badge: CGFloat = 4
        static let small: CGFloat = 6
        static let standard: CGFloat = 8
        static let thumb: CGFloat = 10
        static let large: CGFloat = 12
        static let card: CGFloat = 16
        static let panel: CGFloat = 20
        static let sheet: CGFloat = 26
    }

    /// 间距档位（#138 收敛）：2pt 网格，奇数值归入相邻偶档；
    /// page 为页面左右边距、section 为分区纵向间隔、wide 为
    /// 大卡内距。布局偏移类大数值（安全区补偿、底部净空等
    /// >32 的字面量）不属间距体系，保留字面量。
    enum Spacing {
        static let none: CGFloat = 0
        static let micro: CGFloat = 2
        static let xs: CGFloat = 4
        static let sm: CGFloat = 6
        static let md: CGFloat = 8
        static let lg: CGFloat = 10
        static let xl: CGFloat = 12
        static let xxl: CGFloat = 14
        static let page: CGFloat = 16
        static let section: CGFloat = 20
        static let wide: CGFloat = 24
        static let huge: CGFloat = 32
    }

    /// 动画档位（#138 收敛）：微交互、标准转场、平滑交叉、
    /// 强调淡化、背景氛围五档 ease + 三档 spring（快弹、
    /// 标准、柔和）。手势物理类 spring（拖动跟手、横滑切歌）
    /// 不属本体系，保留字面量。Reduce Motion 门控走
    /// `gated(_:reduceMotion:)` 或 `gatedAnimation` 修饰符。
    enum Animation {
        static let micro = SwiftUI.Animation.easeOut(duration: 0.15)
        static let standard = SwiftUI.Animation.easeInOut(duration: 0.25)
        static let smooth = SwiftUI.Animation.easeInOut(duration: 0.35)
        static let emphasis = SwiftUI.Animation.easeInOut(duration: 0.5)
        static let ambient = SwiftUI.Animation.easeInOut(duration: 0.8)
        static let springSnappy = SwiftUI.Animation.spring(response: 0.28, dampingFraction: 0.85)
        static let springStandard = SwiftUI.Animation.spring(response: 0.35, dampingFraction: 0.86)
        static let springGentle = SwiftUI.Animation.spring(response: 0.45, dampingFraction: 0.8)

        /// Reduce Motion 开时降级为近瞬时淡化（0.01 秒），
        /// 关时原样返回。
        static func gated(_ animation: SwiftUI.Animation, reduceMotion: Bool) -> SwiftUI.Animation {
            reduceMotion ? .easeInOut(duration: 0.01) : animation
        }
    }

    /// 玻璃体系（#138 收敛）：交互面走 `compatGlass`
    /// （iOS 26 glassEffect 为主、回落 ultraThinMaterial）；
    /// 非交互装饰面走静态材质 `staticMaterial`，全仓只此
    /// 一种回落材质。壁纸压平与液态开关覆盖在 compatGlass
    /// 与静态入口内统一处理。
    enum Glass {
        static let staticMaterial: Material = .ultraThinMaterial
    }

    enum Layout {
        static let contentInset: CGFloat = 24
        static let cardSize: CGFloat = 160
        /// Row height for a shelf of cover cards: artwork, then up to two lines
        /// of title and one of subtitle.
        static let coverShelfHeight: CGFloat = 226
        /// Row height for a shelf of artist cards: circular artwork, one name.
        static let artistShelfHeight: CGFloat = 196
        static let sidebarWidth: CGFloat = 220
        static let playerBarHeight: CGFloat = 56
        /// Gap between the floating player bar and the window's bottom edge.
        /// Must match the bar's own `.padding(.bottom,)` in PlayerBar.
        static let playerBarBottomMargin: CGFloat = 10
        /// Bottom inset pages need so scrolled content clears the floating bar.
        static var playerChromeClearance: CGFloat { playerBarHeight + playerBarBottomMargin }
        static let minWindowWidth: CGFloat = 1020
        /// Width the split view's divider occupies between the two columns.
        static let splitDividerWidth: CGFloat = 8
        /// Window minimum while the sidebar is collapsed. The window-wide
        /// minimum is a *content* constraint, so with the sidebar hidden it
        /// lands entirely on the detail column; restoring the sidebar would
        /// then add its width on top and `.contentMinSize` would widen the
        /// window every time the now-playing page is dismissed (#19).
        /// Subtracting the sidebar here keeps the restored total at
        /// `minWindowWidth`.
        static var minWindowWidthSidebarCollapsed: CGFloat {
            minWindowWidth - sidebarWidth - splitDividerWidth
        }
        static let minWindowHeight: CGFloat = 640
        static let defaultWindowWidth: CGFloat = 1200
        static let defaultWindowHeight: CGFloat = 780
    }
}

/// Motion tokens (mirrors kaset's `AppAnimation`).
/// ease 三档与 Theme.Animation 同源（#138）；spring/bouncy/
/// snappy 为列表入场专用弹性档，保留原值。
enum AppAnimation {
    static let quick = Theme.Animation.micro
    static let standard = Theme.Animation.standard
    static let smooth = Theme.Animation.smooth
    static let spring = Animation.spring(response: 0.35, dampingFraction: 0.7)
    static let bouncy = Animation.spring(response: 0.4, dampingFraction: 0.6)
    static let snappy = Animation.spring(response: 0.25, dampingFraction: 0.8)

    static let staggerDelay = 0.04
    static let maxStaggerDelay = 0.4

    static func stagger(for index: Int) -> Double {
        min(Double(index) * staggerDelay, maxStaggerDelay)
    }
}

extension View {
    /// `scrollClipDisabled` is iOS 17 / macOS 14; older systems clip normally.
    @ViewBuilder
    func compatScrollClipDisabled() -> some View {
        if #available(iOS 17.0, macOS 14.0, *) { scrollClipDisabled() } else { self }
    }

    /// Hides the toolbar background; `toolbarBackgroundVisibility` is
    /// macOS 15+/iOS 18+, so iOS 17 falls back to `toolbarBackground`.
    @ViewBuilder
    func compatHiddenToolbarBackground() -> some View {
        #if os(macOS)
        toolbarBackgroundVisibility(.hidden, for: .automatic)
        #else
        if #available(iOS 18.0, *) {
            toolbarBackgroundVisibility(.hidden, for: .automatic)
        } else {
            toolbarBackground(.hidden, for: .navigationBar)
        }
        #endif
    }

    /// `presentationBackground` was added in iOS 16.4. Keep sheets usable on
    /// the iOS 16.0–16.3 deployment floor by leaving the system sheet surface
    /// unchanged on those releases.
    @ViewBuilder
    func compatPresentationBackground<S: ShapeStyle>(_ style: S) -> some View {
        #if os(iOS)
        if #available(iOS 16.4, *) {
            presentationBackground(style)
        } else {
            self
        }
        #else
        self
        #endif
    }

    /// Glass background with a graceful material fallback on macOS 15.
    /// `flattenOnWallpaper` 为假时静态壁纸下不压平（底栏等
    /// 必须保持玻璃浓度的面），液态开关覆盖不受影响。
    func compatGlass(interactive: Bool = false, flattenOnWallpaper: Bool = true, in shape: some Shape) -> some View {
        modifier(CompatGlassModifier(interactive: interactive, flattenOnWallpaper: flattenOnWallpaper, shape: AnyShape(shape)))
    }

    /// 非交互装饰面的静态材质入口（#138 玻璃分级）：统一
    /// ultraThinMaterial，静态壁纸下与玻璃面同口径压平。
    func cyanStaticSurface(in shape: some Shape) -> some View {
        mouMaterialBackground(Theme.Glass.staticMaterial, in: shape)
    }

    /// 带 Reduce Motion 门控的动画修饰符：Reduce Motion 开时
    /// 降级为近瞬时淡化，关时用传入动画。
    func gatedAnimation<V: Equatable>(_ animation: Animation, value: V) -> some View {
        modifier(GatedAnimationModifier(animation: animation, value: value))
    }
}

private struct GatedAnimationModifier<V: Equatable>: ViewModifier {
    let animation: Animation
    let value: V
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.animation(Theme.Animation.gated(animation, reduceMotion: reduceMotion), value: value)
    }
}

/// tab 切换过渡门控（fix176）：过渡进行中暂停非
/// 必要主线程/合成争抢——图片预取延后、播放进度
/// 发布放宽、玻璃面降级材质。由主窗口在过渡开始
/// /结束时置位；等待方有界（最长约 600ms）防卡死。
@MainActor
final class TabTransitionGate {
    static let shared = TabTransitionGate()

    /// 引用计数（复核建议）：begin/end 必须配平，
    /// 快速连点只在过渡真正起止时各记一次，计数
    /// 不会因重复 begin 泄漏或因多余 end 误关。
    private var beginCount = 0

    var isActive: Bool { beginCount > 0 }

    func begin() {
        beginCount += 1
    }

    func end() {
        beginCount = max(0, beginCount - 1)
    }

    /// 等待过渡结束（有界）：取消或超时即返回，
    /// 调用方照常执行，不饿死预取。
    func waitUntilIdle() async {
        var waited = 0
        while isActive, waited < 600 {
            try? await Task.sleep(for: .milliseconds(40))
            if Task.isCancelled { return }
            waited += 40
        }
    }
}

/// 滚动玻璃降级门控（fix241）：滚动中玻璃面逐
/// 帧重采样背后移动内容，是浏览段可控功耗主
/// 项之一；滚动期间 compatGlass 临时降静态材
/// 质（复用 tab 过渡降级机制：结构恒定只切参
/// 数），滚动停后恢复。感知不靠各滚动容器逐
/// 个接线——UIKit 滚动（含减速段）把主运行循
/// 环切到 tracking 模式，挂一个只听该模式
/// entry/exit 的 CFRunLoopObserver 即全局感知，
/// 非滚动期零唤醒、零周期任务。程序化滚动动
/// 画（scrollTo）不进 tracking 模式、不降级，
/// 时长短可接受；按钮按压等其它 tracking 段
/// 同样短暂降级，无观感害。恢复带 120ms 防抖，
/// 连滑/抬指再按之间不闪烁材质。
#if os(iOS)
@MainActor
@Observable
final class ScrollGlassDowngradeGate {
    static let shared = ScrollGlassDowngradeGate()

    private(set) var isScrolling = false

    @ObservationIgnored private var trackingDepth = 0
    @ObservationIgnored private var observerInstalled = false
    @ObservationIgnored private var restoreTask: Task<Void, Never>?

    /// 首个玻璃面出现时安装观察者（此后常驻，
    /// 非 tracking 期不产生任何回调）。
    func ensureInstalled() {
        guard !observerInstalled else { return }
        observerInstalled = true
        let activities = CFRunLoopActivity.entry.rawValue
            | CFRunLoopActivity.exit.rawValue
        let observer = CFRunLoopObserverCreateWithHandler(
            nil, activities, true, 0
        ) { _, activity in
            // 主运行循环回调恒在主线程派发。
            MainActor.assumeIsolated {
                ScrollGlassDowngradeGate.shared.noteTracking(
                    entry: activity == .entry
                )
            }
        }
        // UITrackingRunLoopMode 为 UIKit 公开常量的
        // 原始值；以字面量构造免为单个常量引入
        // UIKit 依赖面。
        CFRunLoopAddObserver(
            CFRunLoopGetMain(),
            observer,
            CFRunLoopMode(rawValue: "UITrackingRunLoopMode" as CFString)
        )
    }

    private func noteTracking(entry: Bool) {
        if entry {
            trackingDepth += 1
            restoreTask?.cancel()
            restoreTask = nil
            if !isScrolling { isScrolling = true }
        } else {
            trackingDepth = max(0, trackingDepth - 1)
            guard trackingDepth == 0 else { return }
            restoreTask?.cancel()
            restoreTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled, let self,
                      self.trackingDepth == 0 else { return }
                self.isScrolling = false
                self.restoreTask = nil
            }
        }
    }
}
#endif

/// tab 过渡进行中标记（fix176）：玻璃修饰符据此
/// 在过渡期降级为静态材质，避免整页移动时玻璃
/// 背板逐帧重渲染；过渡结束恢复玻璃。
private struct TabTransitionActiveKey: EnvironmentKey {
    static let defaultValue = false
}

/// tab 过渡背板抵消位移（fix186）：进入页整栈做
/// 方向微移时，壁纸/封面渐变背板层以等量反向
/// 位移抵消，背板在屏幕上纹丝不动、只有内容层
/// 微移；非过渡期与非进入页恒 0。
private struct TabBackdropCounterOffsetXKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

extension EnvironmentValues {
    var tabTransitionActive: Bool {
        get { self[TabTransitionActiveKey.self] }
        set { self[TabTransitionActiveKey.self] = newValue }
    }

    var tabBackdropCounterOffsetX: CGFloat {
        get { self[TabBackdropCounterOffsetXKey.self] }
        set { self[TabBackdropCounterOffsetXKey.self] = newValue }
    }
}

/// Glass background; "关闭液态模式" swaps it for a plain material.
private struct CompatGlassModifier: ViewModifier {
    let interactive: Bool
    let flattenOnWallpaper: Bool
    let shape: AnyShape
    @AppStorage(AppAppearanceKeys.disableLiquid) private var disableLiquid = false
    @Environment(\.tabTransitionActive) private var tabTransitionActive
    #if os(iOS)
    private var wallpaper = BackgroundImageStore.shared
    /// Flat tint only while the static wallpaper is the
    /// background actually shown.
    private var flatTint: Bool {
        flattenOnWallpaper && wallpaper.appWallpaperActive
    }
    #else
    private var flatTint: Bool { false }
    #endif

    /// 滚动降级（fix241）：可观察属性在 body 内
    /// 经本属性直读登记依赖，滚动起止直接失效
    /// 全部玻璃面；macOS 无 tracking 模式概念，
    /// 恒假维持原口径。
    private var isScrollingDowngrade: Bool {
        #if os(iOS)
        ScrollGlassDowngradeGate.shared.isScrolling
        #else
        false
        #endif
    }

    init(
        interactive: Bool,
        flattenOnWallpaper: Bool,
        shape: AnyShape
    ) {
        self.interactive = interactive
        self.flattenOnWallpaper = flattenOnWallpaper
        self.shape = shape
    }

    @ViewBuilder

    func body(content: Content) -> some View {
        // 结构恒定（复核建议）：背景材质层与
        // glassEffect 修饰符常驻，只切参数——降级
        // 时材质不透明度 1 + Glass.identity，正常
        // 时材质透明 + 常规玻璃。旧版在两种修饰符
        // 链之间分支切换，过渡起止两帧整页玻璃面
        // 结构重建、反成掉帧源。过渡期与关闭液态
        // 同口径降级静态材质：整页移动时玻璃背板
        // （模糊+折射）逐帧重渲染是切换掉帧主因
        // 之一（fix176）。
        let downgraded = disableLiquid || tabTransitionActive
            || isScrollingDowngrade
        stableGlass(content, downgraded: downgraded)
            .onAppear {
                #if os(iOS)
                ScrollGlassDowngradeGate.shared.ensureInstalled()
                #endif
            }
    }

    @ViewBuilder
    private func stableGlass(_ content: Content, downgraded: Bool) -> some View {
        #if os(macOS)
        if #available(macOS 26.0, *) {
            content
                .background {
                    shape.fill(Theme.Glass.staticMaterial)
                        .opacity(downgraded && !flatTint ? 1 : 0)
                }
                .glassEffect(
                    downgraded || flatTint
                        ? Glass.identity
                        : (interactive ? Glass.regular.interactive() : Glass.regular),
                    in: shape)
        } else {
            content.background {
                shape.fill(Theme.Glass.staticMaterial)
                    .opacity(flatTint ? 0 : 1)
            }
        }
        #elseif os(iOS)
        if #available(iOS 26.0, *) {
            content
                .background {
                    shape.fill(Theme.Glass.staticMaterial)
                        .opacity(downgraded && !flatTint ? 1 : 0)
                }
                .glassEffect(
                    downgraded || flatTint
                        ? Glass.identity
                        : (interactive ? Glass.regular.interactive() : Glass.regular),
                    in: shape)
        } else {
            content.background {
                shape.fill(Theme.Glass.staticMaterial)
                    .opacity(flatTint ? 0 : 1)
            }
        }
        #else
        content.background {
            shape.fill(Theme.Glass.staticMaterial)
                .opacity(flatTint ? 0 : 1)
        }
        #endif
    }
}

/// `.background(material, in:)` that turns into a flat translucent tint while a wallpaper is active.
struct MouMaterialBackground<S: Shape>: ViewModifier {
    let material: Material
    let shape: S
    #if os(iOS)
    private var wallpaper = BackgroundImageStore.shared
    /// Same rule as `CompatGlassModifier`: flat only
    /// while the static wallpaper is shown.
    private var staticWallpaperShown: Bool {
        wallpaper.appWallpaperActive
    }
    #endif

    init(material: Material, shape: S) {
        self.material = material
        self.shape = shape
    }

    @ViewBuilder

    func body(content: Content) -> some View {
        #if os(iOS)
        if staticWallpaperShown {
            content.background(Color.clear, in: shape)
        } else {
            content.background(material, in: shape)
        }
        #else
        content.background(material, in: shape)
        #endif
    }
}

extension View {
    func mouMaterialBackground<S: Shape>(_ material: Material, in shape: S) -> some View {
        modifier(MouMaterialBackground(material: material, shape: shape))
    }
}

extension View {
    /// `toolbar(_:for:)` 从 iOS 16 才有；更早的系统在 push 时本来就会隐藏标签栏。
    @ViewBuilder
    func hideTabBarCompat() -> some View {
        if #available(iOS 16.0, *) {
            toolbar(.hidden, for: .tabBar)
        } else {
            self
        }
    }

    /// 同上，用于隐藏导航栏。
    @ViewBuilder
    func hideNavigationBarCompat() -> some View {
        if #available(iOS 16.0, *) {
            toolbar(.hidden, for: .navigationBar)
        } else {
            self
        }
    }
}

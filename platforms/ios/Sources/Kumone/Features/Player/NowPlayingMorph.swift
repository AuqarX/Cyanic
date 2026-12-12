import SwiftUI

#if os(iOS)
import UIKit

/// 网易云 iOS 式迷你播放器 ↔ 全屏播放器连续形变。
///
/// 模型与底栏三态形变（`EchoBottomDock.DockLayout`）同一套路数：
/// 一份连续进度 `progress`（0 收起、1 全屏），所有视觉都是进度的
/// 纯函数——容器 frame、圆角、hero 封面/标题、背景缩放、控件淡入
/// 全部由 `NowPlayingMorphLayout.make` 一次算清。拖动时逐帧写进度
/// （无动画），松手挂弹簧；点按展开走呈现弹簧。播放器内容恒按
/// 全屏尺寸布局，容器只做裁剪与定位，形变中途不重排内容。
///
/// 手势分工（一次手势只有一个主人）：
/// - 展开 scrub 在迷你播放器自己的整胶囊手势里（轴锁定纵向后
///   跟手写进度，横向仍是原整胶囊切歌）；
/// - 下滑收回只挂在顶部安全区（指示条 + 标题 + 封面锚点）的
///   命中视图上，左边缘侧滑只挂在左边缘带（24pt，唱片架
///   16pt，扣除底部控件带）的命中视图上；歌词列、进度条、
///   底部控件完全不在收回手势的命中范围内，歌词区竖直拖动
///   永远只滚歌词（不做滚到顶的 overscroll 交接）；
/// - 拖动期间父级 `scrollDisabled` 冻结歌词列且内容恒按
///   全屏尺寸布局（容器只裁剪），弹回后滚动位置不丢；
///   sheet / 队列打开时收回手势整体禁用。

enum NowPlayingMorphDragMode {
    case none
    case expand
    case down
    case side
}

/// hero 封面的落点类型：普通封面槽位、黑胶转盘中心圆、无槽位
/// （AMLL 落向标题行、唱片架整面形变）。
enum NowPlayingMorphArtworkAnchorKind {
    case none
    case artwork
    case vinylCenter
}

/// 锚点上报的类别，播放器各布局用它把实测 frame 交给形变层。
enum NowPlayingMorphAnchorKey {
    case artwork(cornerRadius: CGFloat, visible: Bool)
    case vinyl
    case immersiveCompact
    case immersiveExpanded
    case title(fontSize: CGFloat, centered: Bool)
}

enum NowPlayingMorphMath {
    static func clamp(_ value: CGFloat, _ lower: CGFloat = 0, _ upper: CGFloat = 1) -> CGFloat {
        min(max(value, lower), upper)
    }

    static func lerp(_ from: CGFloat, _ to: CGFloat, _ progress: CGFloat) -> CGFloat {
        from + (to - from) * progress
    }

    static func lerp(_ from: CGRect, _ to: CGRect, _ progress: CGFloat) -> CGRect {
        CGRect(
            x: lerp(from.origin.x, to.origin.x, progress),
            y: lerp(from.origin.y, to.origin.y, progress),
            width: lerp(from.width, to.width, progress),
            height: lerp(from.height, to.height, progress)
        )
    }

    static func smoothstep(_ edge0: CGFloat, _ edge1: CGFloat, _ value: CGFloat) -> CGFloat {
        guard edge1 > edge0 else { return value >= edge1 ? 1 : 0 }
        let t = clamp((value - edge0) / (edge1 - edge0))
        return t * t * (3 - 2 * t)
    }
}

final class NowPlayingMorphStore: ObservableObject {
    static let shared = NowPlayingMorphStore()

    /// 连续形变进度：0 迷你胶囊、1 全屏；下滑上推过冲允许到 1.03。
    @Published private(set) var progress: CGFloat = 0
    /// 播放器是否挂载（p>0 或形变进行中）。收回落定后才卸载。
    @Published private(set) var isMounted = false
    @Published private(set) var isDragging = false
    @Published private(set) var dragMode: NowPlayingMorphDragMode = .none
    /// 侧滑权重：侧滑收回时 1，其余 0；驱动容器右移与圆角。
    @Published private(set) var sideWeight: CGFloat = 0
    /// 形变根是否在场（手机版式 iOS 18+）。iPad 分屏与旧系统
    /// 路径不启用，迷你播放器据此决定走 scrub 还是旧阈值展开。
    @Published private(set) var isEnabled = false
    @Published var reduceMotion = false

    // MARK: 实测几何（全局坐标，由 dock 与播放器布局上报）

    @Published private(set) var screenSize: CGSize = .zero
    @Published private(set) var safeAreaInsets = EdgeInsets()
    @Published private(set) var miniRect: CGRect?
    @Published private(set) var miniArtworkRect: CGRect?
    @Published private(set) var miniArtworkCornerRadius: CGFloat = 8
    @Published private(set) var miniTitleRect: CGRect?
    @Published private(set) var artworkAnchorRect: CGRect?
    @Published private(set) var artworkAnchorKind: NowPlayingMorphArtworkAnchorKind = .none
    @Published private(set) var artworkAnchorCornerRadius: CGFloat = 18
    @Published private(set) var artworkAnchorVisible = true
    @Published private(set) var immersiveCompactRect: CGRect?
    @Published private(set) var immersiveExpandedRect: CGRect?
    @Published private(set) var immersiveShowsExpanded = true
    @Published private(set) var titleAnchorRect: CGRect?
    @Published private(set) var titleAnchorFontSize: CGFloat = 21
    @Published private(set) var titleAnchorCentered = false

    /// 与播放器本体同一份 768 封面（`NowPlayingView.loadArtwork`
    /// 上报），hero 直接用它，形变中不闪图、不糊图。
    @Published private(set) var artworkImage: UIImage?
    @Published private(set) var artworkPlaybackKey: String?

    /// 形变期间的背景快照：展开瞬间抓一帧窗口图（裁掉底栏区），
    /// 形变全程只对这张图做 transform 缩放，活页面冻结在快照
    /// 后面——导航栏大标题、列表、玻璃底栏都不再逐帧重排版，
    /// 消掉重影与掉帧。收回落定后清除，下次展开重抓。
    @Published private(set) var backgroundSnapshot: UIImage?

    // MARK: 收回手势禁用（sheet / 队列 overlay 打开时）

    @Published private(set) var playerOverlayBlocksDismiss = false
    @Published private(set) var headerSheetBlocksDismiss = false
    @Published private(set) var infoRowSheetBlocksDismiss = false

    var dismissEnabled: Bool {
        !playerOverlayBlocksDismiss && !headerSheetBlocksDismiss && !infoRowSheetBlocksDismiss
    }

    /// UIKit 全屏返回手势的守卫：形变活跃时它必须让位。
    var isActive: Bool {
        isEnabled && (isMounted || progress > 0.001)
    }

    /// 本次拖动开始时的进度，手势按它换算跟手进度（展开动画
    /// 末段被抓住时也不跳变）。
    private(set) var dragStartProgress: CGFloat = 0
    private var generation = 0

    private init() {}

    // MARK: 启用与环境

    func setEnabled(_ enabled: Bool) {
        if isEnabled != enabled { isEnabled = enabled }
    }

    func reportScreen(size: CGSize, safeInsets: EdgeInsets) {
        if screenSize != size { screenSize = size }
        let current = safeAreaInsets
        if current.top != safeInsets.top || current.bottom != safeInsets.bottom
            || current.leading != safeInsets.leading
            || current.trailing != safeInsets.trailing {
            safeAreaInsets = safeInsets
        }
    }

    // MARK: 几何上报（值不变不发布，避免形变帧里空转重渲染）

    func reportMiniRect(_ rect: CGRect) {
        guard rect.width > 0, rect.height > 0, miniRect != rect else { return }
        miniRect = rect
    }

    func reportMiniArtwork(rect: CGRect, cornerRadius: CGFloat) {
        guard rect.width > 0, rect.height > 0 else { return }
        if miniArtworkRect != rect { miniArtworkRect = rect }
        if miniArtworkCornerRadius != cornerRadius { miniArtworkCornerRadius = cornerRadius }
    }

    func reportMiniTitle(rect: CGRect) {
        guard rect.width > 0, rect.height > 0, miniTitleRect != rect else { return }
        miniTitleRect = rect
    }

    func reportArtworkAnchor(rect: CGRect, kind: NowPlayingMorphArtworkAnchorKind,
                             cornerRadius: CGFloat, visible: Bool) {
        guard rect.width > 0, rect.height > 0 else { return }
        if artworkAnchorRect != rect { artworkAnchorRect = rect }
        if artworkAnchorKind != kind { artworkAnchorKind = kind }
        if artworkAnchorCornerRadius != cornerRadius { artworkAnchorCornerRadius = cornerRadius }
        if artworkAnchorVisible != visible { artworkAnchorVisible = visible }
    }

    func setArtworkAnchorVisible(_ visible: Bool) {
        if artworkAnchorVisible != visible { artworkAnchorVisible = visible }
    }

    func reportImmersiveCompact(rect: CGRect) {
        guard rect.width > 0, rect.height > 0, immersiveCompactRect != rect else { return }
        immersiveCompactRect = rect
    }

    func reportImmersiveExpanded(rect: CGRect) {
        guard rect.width > 0, rect.height > 0, immersiveExpandedRect != rect else { return }
        immersiveExpandedRect = rect
    }

    func reportImmersiveShowsExpanded(_ shows: Bool) {
        if immersiveShowsExpanded != shows { immersiveShowsExpanded = shows }
    }

    func reportTitleAnchor(rect: CGRect, fontSize: CGFloat, centered: Bool) {
        guard rect.width > 0, rect.height > 0 else { return }
        if titleAnchorRect != rect { titleAnchorRect = rect }
        if titleAnchorFontSize != fontSize { titleAnchorFontSize = fontSize }
        if titleAnchorCentered != centered { titleAnchorCentered = centered }
    }

    func reportArtworkImage(_ image: UIImage?, playbackKey: String?) {
        if artworkPlaybackKey != playbackKey { artworkPlaybackKey = playbackKey }
        artworkImage = image
    }

    func setPlayerOverlayBlocksDismiss(_ blocked: Bool) {
        if playerOverlayBlocksDismiss != blocked { playerOverlayBlocksDismiss = blocked }
    }

    func setHeaderSheetBlocksDismiss(_ blocked: Bool) {
        if headerSheetBlocksDismiss != blocked { headerSheetBlocksDismiss = blocked }
    }

    func setInfoRowSheetBlocksDismiss(_ blocked: Bool) {
        if infoRowSheetBlocksDismiss != blocked { infoRowSheetBlocksDismiss = blocked }
    }

    // MARK: 形变驱动

    private var expandAnimation: Animation {
        reduceMotion
            ? .easeInOut(duration: 0.22)
            : NowPlayingPresentationMetrics.presentationAnimation
    }

    private var settleDelay: TimeInterval { reduceMotion ? 0.3 : 0.9 }

    /// 点按展开 / 外部 `showNowPlaying = true`：挂载并弹簧到全屏。
    func expand() {
        captureBackgroundSnapshot()
        generation += 1
        isMounted = true
        isDragging = false
        dragMode = .none
        withAnimation(expandAnimation) {
            sideWeight = 0
            progress = 1
        }
    }

    /// 收回：弹簧到迷你原位，落定后才卸载并落 `showNowPlaying`。
    func collapse() {
        generation += 1
        let current = generation
        isDragging = false
        dragMode = .none
        withAnimation(expandAnimation) {
            progress = 0
        }
        scheduleFinish(generation: current)
    }

    /// 展开 scrub 松手未过阈值：弹回胶囊并卸载。
    func cancelExpand() {
        collapse()
    }

    func beginDrag(mode: NowPlayingMorphDragMode) {
        if mode == .expand { captureBackgroundSnapshot() }
        generation += 1
        isMounted = true
        isDragging = true
        dragMode = mode
        dragStartProgress = progress
        if mode != .side, sideWeight != 0 { sideWeight = 0 }
    }

    func updateDrag(progress newProgress: CGFloat, sideWeight newSideWeight: CGFloat? = nil) {
        let clamped = NowPlayingMorphMath.clamp(newProgress, 0, 1.03)
        if progress != clamped { progress = clamped }
        if let newSideWeight, sideWeight != newSideWeight { sideWeight = newSideWeight }
    }

    /// 松手判定完成收回：带初速度弹簧落回胶囊。
    func endDragToCollapse(velocity: CGFloat) {
        generation += 1
        let current = generation
        isDragging = false
        dragMode = .none
        withAnimation(dragSpring(velocity: velocity)) {
            progress = 0
        }
        scheduleFinish(generation: current)
    }

    /// 松手判定弹回全屏：带初速度弹簧回 p=1。
    func endDragToExpand(velocity: CGFloat) {
        generation += 1
        isDragging = false
        dragMode = .none
        withAnimation(dragSpring(velocity: velocity)) {
            sideWeight = 0
            progress = 1
        }
    }

    private func dragSpring(velocity: CGFloat) -> Animation {
        if reduceMotion { return .easeInOut(duration: 0.22) }
        return .interpolatingSpring(
            stiffness: 170,
            damping: 24,
            initialVelocity: NowPlayingMorphMath.clamp(velocity, -3, 3)
        )
    }

    private func scheduleFinish(generation expected: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + settleDelay) { [weak self] in
            guard let self, self.generation == expected, self.progress == 0 else { return }
            self.isMounted = false
            self.isDragging = false
            self.dragMode = .none
            self.sideWeight = 0
            self.backgroundSnapshot = nil
            if PlayerService.shared.showNowPlaying {
                PlayerService.shared.showNowPlaying = false
            }
        }
    }
    /// 展开瞬间抓背景快照（必须在挂载形变层之前调用，画面里
    /// 只有背景页与底栏）。底部裁掉底栏区：底栏由活 dock 自己
    /// 淡出下移，快照里留着它会双影。抓图失败就留空，背景层
    /// 退回活页面 transform 缩放。
    private func captureBackgroundSnapshot() {
        guard backgroundSnapshot == nil else { return }
        let window = UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow }
            .first
        guard let window, window.bounds.width > 0 else { return }
        let bounds = window.bounds
        let renderer = UIGraphicsImageRenderer(size: bounds.size)
        let image = renderer.image { _ in
            window.drawHierarchy(in: bounds, afterScreenUpdates: false)
        }
        let scale = image.scale
        let cropBottom = (safeAreaInsets.bottom + 150) * scale
        let cropHeight = image.size.height * scale - cropBottom
        guard cropHeight > 0, let cg = image.cgImage,
              let cropped = cg.cropping(to: CGRect(
                x: 0, y: 0, width: CGFloat(cg.width), height: cropHeight
              )) else {
            backgroundSnapshot = image
            return
        }
        backgroundSnapshot = UIImage(cgImage: cropped, scale: scale, orientation: .up)
    }
}

// MARK: - 布局（进度的纯函数）

struct NowPlayingMorphLayout {
    var progress: CGFloat
    var containerRect: CGRect
    var cornerRadius: CGFloat
    var sideOffsetX: CGFloat
    var glassOpacity: CGFloat
    var contentOpacity: CGFloat
    var backgroundScale: CGFloat
    var backgroundCornerRadius: CGFloat
    var dockOpacity: CGFloat
    var dockOffsetY: CGFloat
    var heroRect: CGRect?
    var heroCornerRadius: CGFloat
    var heroOpacity: CGFloat
    var titleRenderRect: CGRect?
    var titleFontSize: CGFloat
    var titleScale: CGFloat
    var titleCentered: Bool
    var titleOpacity: CGFloat
    var controlsOpacity: CGFloat

    static func make(store: NowPlayingMorphStore, mode: NowPlayingMode) -> NowPlayingMorphLayout {
        let raw = store.progress
        let p = NowPlayingMorphMath.clamp(raw)
        let screen = store.screenSize
        let width = max(screen.width, 1)
        let height = max(screen.height, 1)
        let safeTop = store.safeAreaInsets.top
        let safeBottom = store.safeAreaInsets.bottom
        let reduceMotion = store.reduceMotion

        let miniRect = store.miniRect ?? CGRect(
            x: 12, y: height - safeBottom - 130, width: width - 24, height: 52
        )
        let fullRect = CGRect(x: 0, y: 0, width: width, height: height)

        // 容器：迷你原位 ↔ 全屏；Reduce Motion 退化为纯淡化，
        // 容器恒全屏、背景不缩放。
        let containerRect = reduceMotion ? fullRect
            : NowPlayingMorphMath.lerp(miniRect, fullRect, p)
        let baseCorner = NowPlayingMorphMath.lerp(26, 0, p)
        let sideCorner = store.sideWeight * 30 * (1 - p)
        let cornerRadius = reduceMotion ? 0 : max(baseCorner, sideCorner)
        let sideOffsetX = reduceMotion ? 0
            : store.sideWeight * (1 - p) * width * 0.6
                * NowPlayingMorphMath.smoothstep(0.3, 1, p)

        let glassOpacity = 1 - NowPlayingMorphMath.smoothstep(0.1, 0.5, p)
        let contentOpacity = NowPlayingMorphMath.smoothstep(0.05, 0.5, p)

        // 锚点上报的是全局 frame，侧滑时容器右移会把锚点一起
        // 带偏；先扣掉 sideOffset 还原基准锚点，hero 定位时
        // 再统一加回，避免双倍偏移。
        func unshift(_ rect: CGRect?) -> CGRect? {
            rect?.offsetBy(dx: -sideOffsetX, dy: 0)
        }
        let artworkAnchor = unshift(store.artworkAnchorRect)
        let immersiveCompact = unshift(store.immersiveCompactRect)
        let immersiveExpanded = unshift(store.immersiveExpandedRect)
        let titleAnchorReported = unshift(store.titleAnchorRect)

        let backgroundScale = reduceMotion ? 1 : NowPlayingMorphMath.lerp(1, 0.92, p)
        let backgroundCorner = reduceMotion ? 0 : NowPlayingMorphMath.lerp(0, 24, p)
        let dockT = NowPlayingMorphMath.smoothstep(0, 0.35, p)
        let dockOpacity = 1 - dockT
        let dockOffsetY = 24 * dockT

        // MARK: hero 封面落点
        let miniArtwork = store.miniArtworkRect ?? CGRect(
            x: miniRect.minX + 12, y: miniRect.midY - 18, width: 36, height: 36
        )
        var heroTarget: CGRect?
        var heroTargetCorner: CGFloat = 18
        var heroFade: CGFloat = 1
        switch mode {
        case .classic, .minimal:
            heroTarget = artworkAnchor ?? fallbackArtworkRect(
                mode: mode, width: width, height: height, safeTop: safeTop
            )
            heroTargetCorner = artworkAnchor == nil ? 18
                : store.artworkAnchorCornerRadius
            if !store.artworkAnchorVisible { heroFade = 0 }
        case .immersive:
            if store.immersiveShowsExpanded {
                if let expanded = immersiveExpanded {
                    heroTarget = CGRect(
                        x: width / 2 - expanded.width / 2, y: expanded.minY,
                        width: expanded.width, height: expanded.height
                    )
                } else {
                    // 宽屏沉浸走 padSplitArtwork 的 artworkView
                    // 锚点，没有紧凑布局的展开锚点时用它。
                    heroTarget = artworkAnchor ?? fallbackArtworkRect(
                        mode: mode, width: width, height: height, safeTop: safeTop
                    )
                }
                heroTargetCorner = 18
            } else {
                heroTarget = immersiveCompact ?? artworkAnchor ?? CGRect(
                    x: 32, y: safeTop + NowPlayingPresentationMetrics.immersiveHeaderTopInset,
                    width: 62, height: 62
                )
                heroTargetCorner = 12
            }
        case .vinyl:
            if let turntable = artworkAnchor {
                // 转盘中心圆：取转盘 frame 中央约 38% 直径。
                let inset = turntable.width * 0.31
                heroTarget = turntable.insetBy(dx: inset, dy: inset)
                heroTargetCorner = heroTarget!.width / 2
            } else {
                let dim = min(width - 72, height * 0.43, 310)
                let center = CGRect(
                    x: width / 2 - dim / 2, y: safeTop + 120, width: dim, height: dim
                )
                let inset = dim * 0.31
                heroTarget = center.insetBy(dx: inset, dy: inset)
                heroTargetCorner = heroTarget!.width / 2
            }
            // 落到中心圆后与真实转盘交叉淡化（转盘定义在基底，
            // 中心圆比例是保守估计，靠淡化兜底不露馅）。
            heroFade = 1 - NowPlayingMorphMath.smoothstep(0.85, 1, p)
        case .lyrics, .amll:
            // 无大封面槽位：缩向标题行并在后段淡出。
            let title = titleAnchorReported ?? fallbackTitleRect(
                width: width, safeTop: safeTop
            )
            heroTarget = CGRect(x: title.minX, y: title.midY - 22, width: 44, height: 44)
            heroTargetCorner = 10
            heroFade = 1 - NowPlayingMorphMath.smoothstep(0.6, 1, p)
        case .shelf:
            // 无 hero：封面停在胶囊原位先行淡出，整面形变 +
            // 内容 0.5→1 淡入（内容淡化在播放器侧）。
            heroTarget = miniArtwork
            heroTargetCorner = store.miniArtworkCornerRadius
            heroFade = 1 - NowPlayingMorphMath.smoothstep(0.15, 0.45, p)
        }

        let heroRect: CGRect?
        let heroCorner: CGFloat
        if reduceMotion {
            heroRect = heroTarget
            heroCorner = heroTargetCorner
        } else if let heroTarget {
            heroRect = NowPlayingMorphMath.lerp(miniArtwork, heroTarget, p)
            heroCorner = NowPlayingMorphMath.lerp(
                store.miniArtworkCornerRadius, heroTargetCorner, p
            )
        } else {
            heroRect = nil
            heroCorner = 18
        }
        let heroOpacity = heroFade * (reduceMotion ? p : 1)

        // MARK: hero 标题
        let titleAnchor = titleAnchorReported ?? fallbackTitleRect(
            width: width, safeTop: safeTop
        )
        let miniTitle = store.miniTitleRect ?? CGRect(
            x: miniArtwork.maxX + 8, y: miniRect.minY + 8,
            width: max(miniRect.width - 150, 40), height: 17
        )
        let titleFontSize = max(store.titleAnchorFontSize, 1)
        let titleScale = reduceMotion ? 1
            : NowPlayingMorphMath.lerp(13.5 / titleFontSize, 1, p)
        let titleRenderRect: CGRect
        if reduceMotion {
            titleRenderRect = titleAnchor
        } else if store.titleAnchorCentered {
            let center = CGPoint(
                x: NowPlayingMorphMath.lerp(miniTitle.midX, titleAnchor.midX, p),
                y: NowPlayingMorphMath.lerp(miniTitle.midY, titleAnchor.midY, p)
            )
            titleRenderRect = CGRect(
                x: center.x - titleAnchor.width / 2,
                y: center.y - titleAnchor.height / 2,
                width: titleAnchor.width, height: titleAnchor.height
            )
        } else {
            titleRenderRect = CGRect(
                x: NowPlayingMorphMath.lerp(miniTitle.minX, titleAnchor.minX, p),
                y: NowPlayingMorphMath.lerp(miniTitle.minY, titleAnchor.minY, p),
                width: titleAnchor.width, height: titleAnchor.height
            )
        }
        // 末段与真实标题行（带 VIP 徽章/跑马灯）交叉淡化。
        let titleOpacity = 1 - NowPlayingMorphMath.smoothstep(0.92, 1, p)

        return NowPlayingMorphLayout(
            progress: p,
            containerRect: containerRect,
            cornerRadius: cornerRadius,
            sideOffsetX: sideOffsetX,
            glassOpacity: glassOpacity,
            contentOpacity: contentOpacity,
            backgroundScale: backgroundScale,
            backgroundCornerRadius: backgroundCorner,
            dockOpacity: dockOpacity,
            dockOffsetY: dockOffsetY,
            heroRect: heroRect,
            heroCornerRadius: heroCorner,
            heroOpacity: heroOpacity,
            titleRenderRect: titleRenderRect,
            titleFontSize: titleFontSize,
            titleScale: titleScale,
            titleCentered: store.titleAnchorCentered,
            titleOpacity: titleOpacity,
            controlsOpacity: NowPlayingMorphMath.smoothstep(0.55, 0.95, p)
        )
    }

    private static func fallbackArtworkRect(
        mode: NowPlayingMode, width: CGFloat, height: CGFloat, safeTop: CGFloat
    ) -> CGRect {
        let dim: CGFloat
        switch mode {
        case .classic: dim = min(width - 64, height * 0.38, 300)
        case .minimal: dim = min(width - 64, height * 0.52, 378)
        case .immersive: dim = min(width - 112, height * 0.3, 250)
        default: dim = min(width - 64, height * 0.38, 300)
        }
        return CGRect(
            x: width / 2 - dim / 2, y: safeTop + 120, width: dim, height: dim
        )
    }

    private static func fallbackTitleRect(width: CGFloat, safeTop: CGFloat) -> CGRect {
        CGRect(x: 32, y: safeTop + 40, width: max(width - 140, 80), height: 26)
    }
}

// MARK: - 环境值（播放器控件区读进度施加淡入）

private struct NowPlayingMorphProgressKey: EnvironmentKey {
    static let defaultValue: CGFloat = 1
}

private struct NowPlayingMorphActiveKey: EnvironmentKey {
    static let defaultValue = false
}

private struct NowPlayingMorphDraggingKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var nowPlayingMorphProgress: CGFloat {
        get { self[NowPlayingMorphProgressKey.self] }
        set { self[NowPlayingMorphProgressKey.self] = newValue }
    }

    var nowPlayingMorphActive: Bool {
        get { self[NowPlayingMorphActiveKey.self] }
        set { self[NowPlayingMorphActiveKey.self] = newValue }
    }

    var nowPlayingMorphDragging: Bool {
        get { self[NowPlayingMorphDraggingKey.self] }
        set { self[NowPlayingMorphDraggingKey.self] = newValue }
    }
}

/// 播放器控件后段淡入：进度条 / 传输 / 次级控件 / 菜单共用，
/// 位移与缩放沿用呈现指标的现成常量。
struct NowPlayingMorphControlsFade: ViewModifier {
    @Environment(\.nowPlayingMorphProgress) private var progress
    @Environment(\.nowPlayingMorphActive) private var active

    func body(content: Content) -> some View {
        let p = NowPlayingMorphMath.clamp(progress)
        let t = active ? NowPlayingMorphMath.smoothstep(0.55, 0.95, p) : 1
        return content
            .opacity(t)
            .offset(y: NowPlayingPresentationMetrics.controlsTransitionOffset * (1 - t))
            .scaleEffect(
                NowPlayingMorphMath.lerp(
                    NowPlayingPresentationMetrics.controlsTransitionScale, 1, t
                )
            )
            .allowsHitTesting(!active || p > 0.85)
    }
}

/// 歌词区淡入 + 形变期冻结：过渡中（0<p<1）歌词列栅格化成
/// 静态帧且禁止滚动，逐字渲染的逐帧重绘不再与形变抢帧；
/// 落定（p=1）恢复活渲染，滚动位置不丢。
struct NowPlayingMorphLyricsFade: ViewModifier {
    @Environment(\.nowPlayingMorphProgress) private var progress
    @Environment(\.nowPlayingMorphActive) private var active
    @Environment(\.nowPlayingMorphDragging) private var dragging

    func body(content: Content) -> some View {
        let p = NowPlayingMorphMath.clamp(progress)
        let t = active ? NowPlayingMorphMath.smoothstep(0.4, 0.9, p) : 1
        let transitioning = active && p > 0.001 && p < 0.999
        return Group {
            if transitioning {
                content.drawingGroup()
            } else {
                content
            }
        }
        .opacity(t)
        .allowsHitTesting(!active || p > 0.85)
        .scrollDisabled(active && (dragging || transitioning))
    }
}

extension View {
    func nowPlayingMorphControlsFade() -> some View {
        modifier(NowPlayingMorphControlsFade())
    }

    func nowPlayingMorphLyricsFade() -> some View {
        modifier(NowPlayingMorphLyricsFade())
    }

    /// 把本视图的全局 frame 上报为形变锚点。只在形变路径激活时
    /// 上报，iPad 常驻播放页等非形变路径不污染锚点。
    func nowPlayingMorphAnchor(_ key: NowPlayingMorphAnchorKey) -> some View {
        modifier(NowPlayingMorphAnchorReporter(key: key))
    }
}

private struct NowPlayingMorphAnchorReporter: ViewModifier {
    let key: NowPlayingMorphAnchorKey
    @Environment(\.nowPlayingMorphActive) private var active

    func body(content: Content) -> some View {
        content.background {
            GeometryReader { proxy in
                Color.clear
                    .onAppear { report(proxy.frame(in: .global)) }
                    .onChange(of: proxy.frame(in: .global)) { report($0) }
            }
        }
    }

    private func report(_ rect: CGRect) {
        guard active else { return }
        let store = NowPlayingMorphStore.shared
        // 拖动期冻结上报：拖动逐帧写进度，锚点的全局 frame 随
        // 容器位移漂移，上报会形成「上报→重渲染→再上报」的
        // 反馈环（重影来源）。展开/收回动画期模型进度已落定
        // （1 或 0），锚点是终态值，照常上报。
        guard !store.isDragging else { return }
        switch key {
        case .artwork(let cornerRadius, let visible):
            store.reportArtworkAnchor(
                rect: rect, kind: .artwork, cornerRadius: cornerRadius, visible: visible
            )
        case .vinyl:
            store.reportArtworkAnchor(
                rect: rect, kind: .vinylCenter, cornerRadius: rect.width / 2, visible: true
            )
        case .immersiveCompact:
            store.reportImmersiveCompact(rect: rect)
        case .immersiveExpanded:
            store.reportImmersiveExpanded(rect: rect)
        case .title(let fontSize, let centered):
            store.reportTitleAnchor(rect: rect, fontSize: fontSize, centered: centered)
        }
    }
}

/// 背景页形变效果：形变期间用展开瞬间抓的快照做 transform
/// 缩放，活页面只隐藏不重排版（导航大标题、列表、玻璃都不
/// 逐帧重算，也没有缩放导航栏的重影）。快照缺失时退回活
/// 页面缩放。静止态（p=0、未挂载）完全直通。
struct NowPlayingMorphBackgroundEffect: ViewModifier {
    @ObservedObject private var morph = NowPlayingMorphStore.shared

    func body(content: Content) -> some View {
        let p = NowPlayingMorphMath.clamp(morph.progress)
        let scale = morph.reduceMotion ? 1 : NowPlayingMorphMath.lerp(1, 0.92, p)
        let corner = morph.reduceMotion ? 0 : NowPlayingMorphMath.lerp(0, 24, p)
        let snapshotActive = morph.isMounted && morph.backgroundSnapshot != nil
        return ZStack(alignment: .topLeading) {
            content
                .scaleEffect(snapshotActive ? 1 : scale)
                .clipShape(
                    RoundedRectangle(cornerRadius: snapshotActive ? 0 : corner, style: .continuous)
                )
                .opacity(snapshotActive ? 0 : 1)
                .allowsHitTesting(!morph.isActive)

            if snapshotActive, let snapshot = morph.backgroundSnapshot {
                Image(uiImage: snapshot)
                    .resizable()
                    .frame(
                        width: max(morph.screenSize.width, 1),
                        height: max(
                            morph.screenSize.height
                                - morph.safeAreaInsets.bottom - 150,
                            1
                        )
                    )
                    .scaleEffect(scale)
                    .clipShape(
                        RoundedRectangle(cornerRadius: corner, style: .continuous)
                    )
                    .offset(
                        x: -morph.safeAreaInsets.leading,
                        y: -morph.safeAreaInsets.top
                    )
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }
}

/// 底栏形变淡出：修饰符内部观察进度，底栏本体不随形变帧
/// 重渲染。静止态偏移与透明度严格归零，底栏位置与形变前
/// 一致。
struct NowPlayingMorphDockFade: ViewModifier {
    @ObservedObject private var morph = NowPlayingMorphStore.shared

    func body(content: Content) -> some View {
        let t = morph.isEnabled
            ? NowPlayingMorphMath.smoothstep(0, 0.35, NowPlayingMorphMath.clamp(morph.progress))
            : 0
        return content
            .opacity(1 - t)
            .offset(y: 24 * t)
            .allowsHitTesting(morph.progress <= 0.05)
    }
}

extension View {
    func nowPlayingMorphBackgroundEffect() -> some View {
        modifier(NowPlayingMorphBackgroundEffect())
    }

    func nowPlayingMorphDockFade() -> some View {
        modifier(NowPlayingMorphDockFade())
    }
}

// MARK: - 形变层（容器 + hero + 收回手势）

struct NowPlayingMorphLayer<Content: View>: View {
    let screenSize: CGSize
    let safeInsets: EdgeInsets
    @ViewBuilder var content: () -> Content

    @ObservedObject private var morph = NowPlayingMorphStore.shared
    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var settings: SettingsManager
    @ObservedObject private var customCovers = CustomSongCoverStore.shared

    private enum DragPhase { case undecided, active, ignored }
    @State private var downPhase: DragPhase = .undecided
    @State private var sidePhase: DragPhase = .undecided

    var body: some View {
        let layout = NowPlayingMorphLayout.make(store: morph, mode: settings.nowPlayingMode)
        return ZStack(alignment: .topLeading) {
            // 形变期间全面接管触摸：容器外的点按不落到背景页。
            Color.clear
                .contentShape(Rectangle())

            container(layout)
            heroArtwork(layout)
            heroTitle(layout)
            dragIndicator(layout)

            // 收回手势的命中区只有这两块：顶部安全区（下滑）与
            // 左边缘带（侧滑）。歌词列、进度条、底部控件都不在
            // 命中范围内，它们的拖动永远不会被收回手势听见。
            topDragZone
            sideDragStrip
        }
        .frame(width: screenSize.width, height: screenSize.height, alignment: .topLeading)
        .environment(\.nowPlayingMorphProgress, morph.progress)
        .environment(\.nowPlayingMorphActive, true)
        .environment(\.nowPlayingMorphDragging, morph.isDragging)
        .environment(\.dismissNowPlayingAction, { morph.collapse() })
    }

    /// 收回命中区只在全屏态（或收回拖动中）接管触摸；展开
    /// 动画期间不抢触摸，容器与遮挡层负责吸收。
    private var dismissZonesHitTestable: Bool {
        morph.isMounted && (morph.progress > 0.9 || morph.isDragging)
    }

    /// 顶部安全区：指示条 + 标题行 + 封面锚点一带。区内用
    /// simultaneous 与封面点按、歌手按钮、菜单共存（区内没有
    /// 滚动视图）；区外（歌词列等）完全不命中。
    private var topDragZone: some View {
        Color.clear
            .frame(width: screenSize.width, height: topSafeDragBottom)
            .contentShape(Rectangle())
            .simultaneousGesture(topDownDragGesture)
            .position(x: screenSize.width / 2, y: topSafeDragBottom / 2)
            .allowsHitTesting(dismissZonesHitTestable)
            .accessibilityHidden(true)
    }

    /// 左边缘带：24pt（唱片架 16pt）全高，扣除底部控件带。
    /// 只认横向主导的右滑；竖直拖动（歌词滚动）相位直接忽略，
    /// simultaneous 保证滚动照常进行、收回进度恒为 0。
    private var sideDragStrip: some View {
        let edgeWidth: CGFloat = settings.nowPlayingMode == .shelf ? 16 : 24
        let stripHeight = max(screenSize.height - 250, 0)
        return Color.clear
            .frame(width: edgeWidth, height: stripHeight)
            .contentShape(Rectangle())
            .simultaneousGesture(sideDragGesture)
            .position(x: edgeWidth / 2, y: stripHeight / 2)
            .allowsHitTesting(dismissZonesHitTestable)
            .accessibilityHidden(true)
    }

    // MARK: 容器

    private func container(_ layout: NowPlayingMorphLayout) -> some View {
        let rect = layout.containerRect
        let overshoot = max(morph.progress - 1, 0)
        // 纯 transform 形变：容器恒全屏 frame，靠 scale + position
        // 模拟 miniRect↔全屏的矩形插值。逐帧改 frame 会让整棵
        // 播放器内容每帧重排版（卡顿主因）；transform 只走渲染
        // 合成，内容布局恒定。圆角在未缩放坐标里按比例放大，
        // 缩放后视觉圆角恰为 layout.cornerRadius。
        let scaleX = max(rect.width / max(screenSize.width, 1), 0.01)
        let scaleY = max(rect.height / max(screenSize.height, 1), 0.01)
        let cornerSize = CGSize(
            width: layout.cornerRadius / scaleX,
            height: layout.cornerRadius / scaleY
        )
        // 锚点缩放：布局 frame 恒在屏幕原点不动（安全区恒定、
        // 内容不重排版），缩放锚点按目标矩形反算，视觉矩形恰
        // 落在 rect 上。position 逐帧移动会改布局 frame、让内容
        // 安全区跟着漂，所以不用 position 驱动形变。
        let anchorX = scaleX < 1
            ? rect.minX / (screenSize.width * (1 - scaleX)) : 0.5
        let anchorY = scaleY < 1
            ? rect.minY / (screenSize.height * (1 - scaleY)) : 0.5
        return ZStack(alignment: .topLeading) {
            // 胶囊底：形变前段与播放器背景交叉淡化。用材质填充
            // 代替液态玻璃——玻璃逐帧重采样是形变卡顿的另一半。
            RoundedRectangle(cornerSize: cornerSize, style: .continuous)
                .fill(.ultraThinMaterial)
                .opacity(layout.glassOpacity)

            // 内容恒按全屏尺寸布局（与 fullScreenCover 时同一
            // 安全区），容器只做 transform 缩放与裁剪。
            content()
                .frame(width: screenSize.width, height: screenSize.height)
                .opacity(layout.contentOpacity)
        }
        .frame(width: screenSize.width, height: screenSize.height, alignment: .topLeading)
        .clipShape(RoundedRectangle(cornerSize: cornerSize, style: .continuous))
        .scaleEffect(
            x: scaleX * (1 + overshoot * 0.5),
            y: scaleY * (1 + overshoot * 0.5),
            anchor: UnitPoint(x: anchorX, y: anchorY)
        )
        .shadow(
            color: .black.opacity(0.22 * (1 - layout.progress)),
            radius: 18 * (1 - layout.progress), y: 6 * (1 - layout.progress)
        )
        .offset(x: layout.sideOffsetX)
        .position(x: screenSize.width / 2, y: screenSize.height / 2)
        .contentShape(Rectangle())
    }

    // MARK: hero 封面

    @ViewBuilder
    private func heroArtwork(_ layout: NowPlayingMorphLayout) -> some View {
        if let rect = layout.heroRect, rect.width > 0 {
            // 固定基准尺寸 + transform 缩放：逐帧改 frame 会让
            // 图片每帧重排版重采样；缩放走合成，768 原图直接
            // 缩放显示不糊。
            let base: CGFloat = 320
            let scale = rect.width / base
            Group {
                if let entry = customCovers.entry(for: player.currentTrack) {
                    CustomCoverMedia(entry: entry)
                } else if let image = morph.artworkImage,
                          morph.artworkPlaybackKey == player.currentTrack?.playbackKey {
                    Image(uiImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else {
                    // 768 尚未就绪时先用迷你播放器同源 128 缓存
                    // 顶住，避免展开首帧闪占位图。
                    CachedAsyncImage(
                        url: player.currentTrack?.album.picUrl?.resizedImageURL(128)
                    )
                }
            }
            .frame(width: base, height: base)
            .clipShape(
                RoundedRectangle(
                    cornerRadius: layout.heroCornerRadius / max(scale, 0.01),
                    style: .continuous
                )
            )
            .scaleEffect(
                scale * NowPlayingMorphMath.lerp(
                    1, player.isPlaying ? 1 : 0.95, layout.progress
                )
            )
            .shadow(
                color: .black.opacity(0.4 * layout.progress),
                radius: 30 * layout.progress, y: 14 * layout.progress
            )
            .animation(AppAnimation.bouncy, value: player.isPlaying)
            .opacity(layout.heroOpacity)
            .position(x: rect.midX + layout.sideOffsetX, y: rect.midY)
            // 全屏态下锚点切换（封面↔歌词页小封面、沉浸展开/
            // 紧凑）沿用沉浸锚点系统的 0.42s 曲线跟随。
            .animation(
                .timingCurve(0.16, 1, 0.3, 1, duration: 0.42),
                value: morph.artworkAnchorRect
            )
            .animation(
                .timingCurve(0.16, 1, 0.3, 1, duration: 0.42),
                value: morph.immersiveShowsExpanded
            )
            .animation(.easeInOut(duration: 0.22), value: morph.artworkAnchorVisible)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    // MARK: hero 标题

    @ViewBuilder
    private func heroTitle(_ layout: NowPlayingMorphLayout) -> some View {
        if let rect = layout.titleRenderRect {
            let name = player.currentTrack?.name ?? ""
            let darkOpacity = 1 - NowPlayingMorphMath.smoothstep(0.1, 0.5, layout.progress)
            ZStack(alignment: layout.titleCentered ? .center : .leading) {
                Text(name)
                    .font(.system(size: layout.titleFontSize, weight: .bold))
                    .foregroundStyle(.primary)
                    .opacity(darkOpacity)
                Text(name)
                    .font(.system(size: layout.titleFontSize, weight: .bold))
                    .foregroundStyle(.white)
                    .opacity(1 - darkOpacity)
            }
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(
                width: rect.width, height: rect.height,
                alignment: layout.titleCentered ? .center : .leading
            )
            .scaleEffect(
                layout.titleScale,
                anchor: layout.titleCentered ? .center : .topLeading
            )
            .opacity(layout.titleOpacity)
            .position(x: rect.midX + layout.sideOffsetX, y: rect.midY)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    // MARK: 指示条

    @ViewBuilder
    private func dragIndicator(_ layout: NowPlayingMorphLayout) -> some View {
        if settings.nowPlayingMode != .classic, settings.nowPlayingMode != .shelf {
            Capsule()
                .fill(.white.opacity(0.38))
                .frame(
                    width: NowPlayingPresentationMetrics.indicatorWidth,
                    height: NowPlayingPresentationMetrics.indicatorHeight
                )
                .opacity(layout.controlsOpacity)
                .position(
                    x: screenSize.width / 2 + layout.sideOffsetX,
                    y: safeInsets.top + NowPlayingPresentationMetrics.indicatorTopSpacing
                        + NowPlayingPresentationMetrics.indicatorHeight / 2
                )
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    // MARK: 下滑 / 侧滑收回

    /// 顶部安全拖动区的下边界：指示条区 + 标题行 + 封面锚点，
    /// 歌词展开时封面锚点收缩（小封面/隐藏），区域随之收缩，
    /// 歌词滚动区始终在区外。
    private var topSafeDragBottom: CGFloat {
        var bottom = safeInsets.top + NowPlayingPresentationMetrics.indicatorHitHeight
        if let title = morph.titleAnchorRect {
            bottom = max(bottom, title.maxY + 10)
        }
        switch settings.nowPlayingMode {
        case .classic, .minimal:
            if morph.artworkAnchorVisible, let artwork = morph.artworkAnchorRect {
                bottom = max(bottom, artwork.maxY + 12)
            }
        case .immersive:
            if morph.immersiveShowsExpanded, let expanded = morph.immersiveExpandedRect {
                bottom = max(bottom, expanded.maxY + 12)
            } else if let compact = morph.immersiveCompactRect {
                bottom = max(bottom, compact.maxY + 12)
            } else if let artwork = morph.artworkAnchorRect {
                // 宽屏沉浸没有紧凑锚点，用 artworkView 锚点。
                bottom = max(bottom, artwork.maxY + 12)
            }
        case .vinyl:
            if let turntable = morph.artworkAnchorRect {
                bottom = max(bottom, turntable.maxY + 12)
            }
        case .lyrics, .amll, .shelf:
            break
        }
        return min(bottom, screenSize.height * 0.62)
    }

    /// 顶部区下滑收回：只挂在顶部安全区命中视图上，歌词区
    /// 拖动根本进不了这个手势。不做歌词滚到顶的 overscroll
    /// 交接——歌词区下拉到顶也不收回，只认顶部区起始，换
    /// 手势归属绝对清晰。
    private var topDownDragGesture: some Gesture {
        DragGesture(minimumDistance: 10, coordinateSpace: .global)
            .onChanged { value in
                guard morph.dismissEnabled else { return }
                guard morph.progress > 0.99 || morph.isDragging else { return }
                let dx = value.translation.width
                let dy = value.translation.height

                if downPhase == .undecided {
                    // 另一收回手势已接管时不抢（左上斜拖只归一个主人）。
                    if morph.isDragging, morph.dragMode == .side {
                        downPhase = .ignored
                        return
                    }
                    if dy > 0, dy > abs(dx) * 1.2 {
                        downPhase = .active
                        morph.beginDrag(mode: .down)
                    } else if abs(dx) + abs(dy) > 24 {
                        downPhase = .ignored
                        return
                    } else {
                        return
                    }
                }
                guard downPhase == .active else { return }

                let travel = max(screenSize.height * 0.55, 1)
                let raw = morph.dragStartProgress - dy / travel
                // 上推过冲橡皮筋，上限 0.03。
                let progress = raw > 1 ? min(1.03, 1 + (raw - 1) * 0.25) : max(0, raw)
                morph.updateDrag(progress: progress)
            }
            .onEnded { value in
                let phase = downPhase
                downPhase = .undecided
                guard phase == .active else { return }
                let predicted = morph.dragStartProgress
                    - value.predictedEndTranslation.height
                        / max(screenSize.height * 0.55, 1)
                finishDismissDrag(predictedProgress: predicted)
            }
    }

    /// 左边缘右滑返回：只挂在左边缘带命中视图上，横向主导
    /// （|dx| > |dy| × 1.2）才接管；竖直拖动（歌词滚动）直接
    /// 忽略，页面纹丝不动。与下滑共用同一形变进度与落点。
    private var sideDragGesture: some Gesture {
        DragGesture(minimumDistance: 14, coordinateSpace: .global)
            .onChanged { value in
                guard morph.dismissEnabled else { return }
                guard morph.progress > 0.99 || morph.isDragging else { return }
                let dx = value.translation.width
                let dy = value.translation.height

                if sidePhase == .undecided {
                    if morph.isDragging, morph.dragMode == .down {
                        sidePhase = .ignored
                        return
                    }
                    if dx > 0, dx > abs(dy) * 1.2 {
                        sidePhase = .active
                        morph.beginDrag(mode: .side)
                    } else if abs(dx) + abs(dy) > 28 {
                        sidePhase = .ignored
                        return
                    } else {
                        return
                    }
                }
                guard sidePhase == .active else { return }

                morph.updateDrag(
                    progress: morph.dragStartProgress
                        - dx / max(screenSize.width * 0.8, 1),
                    sideWeight: 1
                )
            }
            .onEnded { value in
                let phase = sidePhase
                sidePhase = .undecided
                guard phase == .active else { return }
                let predicted = morph.dragStartProgress
                    - value.predictedEndTranslation.width
                        / max(screenSize.width * 0.8, 1)
                finishDismissDrag(predictedProgress: predicted)
            }
    }

    /// 松手判定（下滑/侧滑统一）：进度或预测进度 < 0.5 完成
    /// 收回，否则带初速度弹簧弹回全屏。
    private func finishDismissDrag(predictedProgress: CGFloat) {
        let velocity = (predictedProgress - morph.progress) * 3
        if morph.progress < 0.5 || predictedProgress < 0.5 {
            morph.endDragToCollapse(velocity: velocity)
        } else {
            morph.endDragToExpand(velocity: velocity)
        }
    }
}
#else
/// 非 iOS 平台无形变：环境值恒为已展开、修饰符全部直通，
/// 保证跨平台的播放器代码不用写条件编译。
private struct NowPlayingMorphProgressKey: EnvironmentKey {
    static let defaultValue: CGFloat = 1
}

private struct NowPlayingMorphActiveKey: EnvironmentKey {
    static let defaultValue = false
}

private struct NowPlayingMorphDraggingKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var nowPlayingMorphProgress: CGFloat {
        get { self[NowPlayingMorphProgressKey.self] }
        set { self[NowPlayingMorphProgressKey.self] = newValue }
    }

    var nowPlayingMorphActive: Bool {
        get { self[NowPlayingMorphActiveKey.self] }
        set { self[NowPlayingMorphActiveKey.self] = newValue }
    }

    var nowPlayingMorphDragging: Bool {
        get { self[NowPlayingMorphDraggingKey.self] }
        set { self[NowPlayingMorphDraggingKey.self] = newValue }
    }
}

enum NowPlayingMorphAnchorKey {
    case artwork(cornerRadius: CGFloat, visible: Bool)
    case vinyl
    case immersiveCompact
    case immersiveExpanded
    case title(fontSize: CGFloat, centered: Bool)
}

enum NowPlayingMorphMath {
    static func clamp(_ value: CGFloat, _ lower: CGFloat = 0, _ upper: CGFloat = 1) -> CGFloat {
        min(max(value, lower), upper)
    }

    static func lerp(_ from: CGFloat, _ to: CGFloat, _ progress: CGFloat) -> CGFloat {
        from + (to - from) * progress
    }

    static func smoothstep(_ edge0: CGFloat, _ edge1: CGFloat, _ value: CGFloat) -> CGFloat {
        guard edge1 > edge0 else { return value >= edge1 ? 1 : 0 }
        let t = clamp((value - edge0) / (edge1 - edge0))
        return t * t * (3 - 2 * t)
    }
}

extension View {
    func nowPlayingMorphControlsFade() -> some View { self }
    func nowPlayingMorphLyricsFade() -> some View { self }
    func nowPlayingMorphAnchor(_ key: NowPlayingMorphAnchorKey) -> some View { self }
    func nowPlayingMorphBackgroundEffect() -> some View { self }
    func nowPlayingMorphDockFade() -> some View { self }
}
#endif

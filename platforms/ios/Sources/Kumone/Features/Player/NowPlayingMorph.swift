import SwiftUI

/// 进度阈值平滑：p 在 [from, to] 间 0→1 平滑过渡。
/// 跨平台定义：NowPlayingView 的分段呈现不透明度在
/// macOS 编译路径同样引用（进度恒 1、恒全显）。
func morphSmoothstep(_ p: CGFloat, from: CGFloat, to: CGFloat) -> CGFloat {
    guard to > from else { return p >= to ? 1 : 0 }
    let t = min(1, max(0, (p - from) / (to - from)))
    return t * t * (3 - 2 * t)
}

/// 形变内容坐标空间名（跨平台定义：NowPlayingView 的
/// 封面帧上报在 macOS 编译路径同样引用类型，运行时
/// 恒不上报）。
enum NowPlayingMorphSpace {
    static let content = "nowPlayingMorphContent"
}

/// 封面帧上报：以背景 GeometryReader 量测宿主视图在形
/// 变内容坐标空间内的帧（背景帧即宿主布局帧，不受
/// scaleEffect 影响）。enabled 为假时直通（嵌入/桌面
/// 形态不上报）。
struct MorphArtworkFrameReporter: ViewModifier {
    let enabled: Bool
    let onChange: ((CGRect) -> Void)?

    func body(content: Content) -> some View {
        if enabled {
            content.background {
                GeometryReader { proxy in
                    Color.clear
                        .onChange(of: proxy.frame(in: .named(NowPlayingMorphSpace.content))) { _, frame in
                            onChange?(frame)
                        }
                        .onAppear {
                            onChange?(proxy.frame(in: .named(NowPlayingMorphSpace.content)))
                        }
                }
            }
        } else {
            content
        }
    }
}

#if os(iOS)
import UIKit

/// 同层级卡片形变（#105，对齐 Apple Music 官方模型）。
///
/// #104 帧证据定论：系统 zoom 呈现（fullScreenCover +
/// navigationTransition(.zoom)）在展开时对目标视图做快照
/// 交叉淡入（背景已恒不透明仍有 2–3 帧重影、封面双重
/// 曝光），收回落位后系统 tabViewBottomAccessory 容器先
/// 按 inline 宽度布局再扩到 expanded（迷你栏先单行、约
/// 0.8 秒后歌手名与下一首键才出现）——两处都是系统转场/
/// 容器行为，应用层守卫与背景修法改不掉。官方 Apple
/// Music 的播放卡在同一层级内从迷你栏框缩放长成全屏，
/// 无快照交换、无容器重排。
///
/// 本层实现：根层 ZStack 覆盖层盖在 TabView 之上，卡片
/// frame 由迷你栏实测 frame 插值到全屏 frame，圆角由栏
/// 胶囊圆角插值到 0；封面独立 frame 插值（栏小封面↔播
/// 放页大封面同一轨迹）；播放页内容以全屏尺寸底锚定在
/// 卡内、随卡生长揭示，背景不透明度随进度快速拉满（卡
/// 底先以系统玻璃承接、与真实栏同貌，交换无跳变）；落
/// 位帧卡内栏形态与真实迷你栏共用同一内容视图与布局常
/// 量（MiniPlayerBarContent），随后隐藏覆盖层、显示真实
/// 栏。真实栏仍挂 tabViewBottomAccessory（下滚并排
/// inline 保留），形变期间内容透明但保持挂载（frame 捕
/// 获与落位交换目标）。
// 播放页内容容器坐标空间见文件头 NowPlayingMorphSpace：
// 封面帧在此空间内上报，内容底锚定平移不影响上报帧，
// 形变终点帧恒定。

/// 形变阶段（IOSMainWindow 状态机驱动）。
enum NowPlayingMorphPhase {
    case hidden
    case expanding
    case presented
    case scrubbing
    case dismissing
}

private func morphLerp(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat {
    a + (b - a) * t
}

private func morphLerpRect(_ a: CGRect, _ b: CGRect, _ t: CGFloat) -> CGRect {
    CGRect(
        x: morphLerp(a.minX, b.minX, t),
        y: morphLerp(a.minY, b.minY, t),
        width: morphLerp(a.width, b.width, t),
        height: morphLerp(a.height, b.height, t)
    )
}

/// 同层级形变覆盖层：卡片（玻璃底 + 播放页内容 + 栏形
/// 态）与封面层。progress 由宿主状态机驱动（动画或
/// scrub 直接赋值）；本层只做几何插值与分层呈现，不持
/// 有阶段状态。
struct NowPlayingMorphOverlay<Content: View>: View {
    let progress: CGFloat
    let barFrame: CGRect
    let barCoverFrame: CGRect
    let playerCoverFrame: CGRect
    /// 形变起点/终点栏是否为收缩态（inline 两行无下
    /// 一首键）：卡内栏形态按此呈现——收缩起点无下
    /// 一首键起步、下一首随进度增宽淡入（歌手名两态
    /// 恒在）；展开起点全程全貌，落位帧与真实栏逐像
    /// 素一致（#105 落位防线）。
    let startInline: Bool
    let onScrubChanged: (CGFloat, CGFloat) -> Void
    let onScrubEnded: (CGFloat, CGFloat) -> Void
    /// 手势诊断日志（挂载/激活/仲裁让行），宿主接
    /// DiagnosticLogStore；默认空实现保其他调用点不变。
    var onGestureLog: (String) -> Void = { _ in }
    @ViewBuilder let content: () -> Content

    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var settings: SettingsManager
    @ObservedObject private var customCovers = CustomSongCoverStore.shared

    var body: some View {
        GeometryReader { proxy in
            let screen = CGRect(origin: .zero, size: proxy.size)
            // 安全区矩形（#108）：播放页内容原按
            // fullScreenCover 的安全区尺寸排版（布局以
            // geo.size 计算、chrome 顶部内边距相对安全区
            // 顶、底部控件锚安全区底）。覆盖层若给全帧
            // 尺寸，内容纵向拉伸、顶部钻灵动岛、底部贴
            // home 指示条。内容恒按安全区矩形排版（背景
            // 由内容内 ignoresSafeArea 全幅出血），形变只
            // 动卡片 frame 与内容位置，内容坐标系与终态
            // 一致、不缩放。
            let insets = proxy.safeAreaInsets
            let safeRect = CGRect(
                x: insets.leading,
                y: insets.top,
                width: max(0, screen.width - insets.leading - insets.trailing),
                height: max(0, screen.height - insets.top - insets.bottom)
            )
            let p = min(1, max(0, progress))
            // 卡片几何底锚定（#108）：顶边与横向随进度
            // 线性生长，底边前半程锚在栏底（卡片向上
            // 长、不提前盖住底栏成团块），后半程再降到
            // 屏底。起止帧与栏实测帧逐像素一致（冻结
            // 捕获见 IOSMainWindow）。
            let cardTop = morphLerp(barFrame.minY, screen.minY, p)
            let cardBottom = morphLerp(
                barFrame.maxY, screen.maxY,
                morphSmoothstep(p, from: 0.5, to: 1)
            )
            let cardFrame = CGRect(
                x: morphLerp(barFrame.minX, screen.minX, p),
                y: cardTop,
                width: morphLerp(barFrame.width, screen.width, p),
                height: max(0, cardBottom - cardTop)
            )
            let barRadius = barFrame.height / 2
            let cardRadius = min(
                morphLerp(barRadius, 0, p),
                cardFrame.height / 2
            )
            // 背景与栏形态不透明度分段（#108）：低进度
            // 段卡面=纯玻璃+全不透明栏形态（与真实栏同
            // 貌，落位无双影无亮度阶跃）；内容背景随后
            // 平滑拉满，玻璃层反向淡出，总亮度连续。
            let backdropRamp = morphSmoothstep(p, from: 0.12, to: 0.34)
            let barFormOpacity = 1 - morphSmoothstep(p, from: 0.12, to: 0.3)
            let glassOpacity = 1 - morphSmoothstep(p, from: 0.2, to: 0.45)
            // 封面进度按卡高比例（封面随卡缩放、与卡片
            // 同步，收回不滞留大尺寸）。
            let coverProgress: CGFloat = screen.height > barFrame.height
                ? min(1, max(0, (cardFrame.height - barFrame.height)
                    / (screen.height - barFrame.height)))
                : p

            ZStack(alignment: .topLeading) {
                // 触摸阻断层：形变期间页面不可交互（卡片
                // 外区域的点按不穿透到底层页面）；scrub
                // pan 为 UIKit 手势、仍可接收。
                Color.clear
                    .contentShape(Rectangle())
                    .frame(width: screen.width, height: screen.height)

                // 卡片：玻璃底（与真实栏系统玻璃同貌，落位
                // 交换承接）→ 播放页内容（全屏尺寸底锚定、
                // 随卡生长揭示，背景不透明度随进度拉满）
                // → 栏形态（落位帧与真实栏同布局）。
                ZStack(alignment: .topLeading) {
                    barGlassLayer(radius: cardRadius)
                        .frame(width: cardFrame.width, height: cardFrame.height)
                        .opacity(Double(glassOpacity))

                    content()
                        .frame(width: safeRect.width, height: safeRect.height)
                        .coordinateSpace(name: NowPlayingMorphSpace.content)
                        .position(
                            // 内容底锚定：底边贴卡底上移底部
                            // 安全区内边距（p=1 时内容恰落
                            // 安全区矩形，与 fullScreenCover
                            // 时代逐像素同布局）；横向与安全
                            // 区矩形对齐（卡片横移不拖偏内容）。
                            x: safeRect.midX - cardFrame.minX,
                            y: cardFrame.height - insets.bottom
                                - safeRect.height / 2
                        )
                        .opacity(Double(backdropRamp))
                        .allowsHitTesting(p > 0.85)

                    barFormLayer(barHeight: barFrame.height)
                        .frame(width: cardFrame.width, height: barFrame.height)
                        .position(
                            x: cardFrame.width / 2,
                            y: cardFrame.height - barFrame.height / 2
                        )
                        .opacity(Double(barFormOpacity))
                        .allowsHitTesting(false)
                }
                .frame(width: cardFrame.width, height: cardFrame.height)
                .clipShape(
                    RoundedRectangle(cornerRadius: cardRadius, style: .continuous)
                )
                .shadow(
                    color: .black.opacity(0.25 * Double(backdropRamp)),
                    radius: 24 * backdropRamp,
                    y: 8 * backdropRamp
                )
                .position(x: cardFrame.midX, y: cardFrame.midY)

                // 封面层：栏小封面↔播放页大封面 frame 插值，
                // 与卡片同一进度同一插值（凸组合保持封面
                // 恒在卡内）。落位帧（p=1）与播放页内部封面
                // 同帧同缩放，内部封面同帧接管、本层退场。
                if p < 0.999 {
                    morphCoverLayer(
                        progress: coverProgress,
                        morphProgress: p,
                        safeOrigin: safeRect.origin
                    )
                }
            }
            .frame(width: screen.width, height: screen.height)
            .background {
                NowPlayingScrubPanInstaller(
                    onChanged: onScrubChanged,
                    onEnded: onScrubEnded,
                    onLog: onGestureLog
                )
            }
        }
        .ignoresSafeArea()
    }

    /// 卡底玻璃：iOS 26 原生 Liquid Glass（与系统
    /// accessory 胶囊同材质），旧系统回落材质。形变
    /// 起止帧卡面即栏面，交换时与真实栏玻璃承接。
    @ViewBuilder
    private func barGlassLayer(radius: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        if #available(iOS 26.0, *) {
            GlassEffectContainer {
                Color.clear
                    .glassEffect(.regular, in: shape)
            }
        } else {
            Color.clear
                .background(.ultraThinMaterial, in: shape)
        }
    }

    /// 栏形态层：与真实迷你栏共用 MiniPlayerBarContent
    /// 与布局常量。inlineAmount 按起点形态与进度插值：
    /// 收缩起点 p=0 无下一首键、随卡片增宽下一首键
    /// 淡入（形变内呈现，歌手名两态恒在）；展开起点恒
    /// 全貌，落位帧与真实展开栏同帧同貌（落位防线）。
    /// 不可交互（形变中点按归手势层）。
    @ViewBuilder
    private func barFormLayer(barHeight: CGFloat) -> some View {
        if let track = player.currentTrack {
            let p = min(1, max(0, progress))
            let inlineAmount: CGFloat = startInline
                ? 1 - morphSmoothstep(p, from: 0.05, to: 0.35)
                : 0
            MiniPlayerBarContent(
                track: track,
                inlineAmount: inlineAmount,
                onExpand: {},
                onCoverFrameChange: nil,
                // 形变期间跑马灯冻结（#106）：卡内栏形
                // 态静止呈现，落位后真实栏恢复滚动。
                morphFrozen: p > 0.001 && p < 0.999
            )
            .frame(height: barHeight)
        }
    }

    /// 封面层：自定义动态封面与播放页同源（视频封面
    /// 形变中连续播放）；静态封面取 512 图。暂停缩放
    /// 0.733 与播放页内部封面同口径（布局帧不变、绕
    /// 中心缩放），落位交换同帧同貌。唱片模式圆角插值
    /// 到圆形并在终点前与唱盘交叉淡入（内部唱盘在
    /// p∈[0.9,1] 淡入，见 NowPlayingView）。
    @ViewBuilder
    private func morphCoverLayer(
        progress p: CGFloat,
        morphProgress: CGFloat,
        safeOrigin: CGPoint
    ) -> some View {
        if let track = player.currentTrack,
           barCoverFrame.width > 0,
           playerCoverFrame.width > 0 {
            // playerCoverFrame 在内容坐标空间（原点为安
            // 全区矩形左上）上报；本层在屏幕坐标定位，
            // 终点帧加安全区原点偏移（#108）。
            let targetFrame = playerCoverFrame.offsetBy(
                dx: safeOrigin.x, dy: safeOrigin.y
            )
            let frame = morphLerpRect(barCoverFrame, targetFrame, p)
            let isVinyl = settings.nowPlayingMode == .vinyl
            let endRadius: CGFloat = isVinyl ? frame.width / 2 : 12
            let radius = morphLerp(6, endRadius, p)
            let pausedScale: CGFloat = player.isPlaying ? 1 : 0.733
            // 末段交叉淡入：唱片方形→圆形唱盘、唱片架
            // 平面→倾斜唱片架封面，均在末段与内部封面
            // 交叉淡入（内部侧 morphArtworkOpacity 同
            // 区间反向），无一帧跳变（#108）。
            // ViewBuilder 内只能写表达式：用三目单表达式
            // 计算 endFade（语句级 if/else 赋值会被当作
            // buildExpression 的 () 表达式而报错）。
            let endFade: CGFloat = isVinyl
                ? 1 - morphSmoothstep(morphProgress, from: 0.9, to: 1)
                : settings.nowPlayingMode == .shelf
                    ? 1 - morphSmoothstep(morphProgress, from: 0.8, to: 1)
                    : 1
            // 封面全程不透明单调插值（#108）：p=0 帧与
            // 栏形态封面同帧同位精确覆盖，无半透明虚影
            // 段；高清图未就绪时由栏形态已缓存小图在
            // 同帧承接（本层占位透明见 CachedAsyncImage
            // 占位口径）。
            // 阴影与播放页内部封面同口径（沉浸样式按播
            // 放状态分档），落位交换无跳变。
            let shadowOpacity: Double = settings.nowPlayingMode == .immersive
                ? (player.isPlaying ? 0.38 : 0.28) : 0.35
            let shadowRadius: CGFloat = settings.nowPlayingMode == .immersive
                ? (player.isPlaying ? 30 : 20) : 28
            let shadowY: CGFloat = settings.nowPlayingMode == .immersive
                ? (player.isPlaying ? 14 : 9) : 12

            Group {
                if let entry = customCovers.entry(for: track) {
                    CustomCoverMedia(entry: entry)
                } else {
                    // 透明占位（#108）：高清图未就绪时由
                    // 栏形态已缓存小图在同帧承接，就绪后
                    // 同图高清版淡入覆盖，无占位闪烁。
                    CachedAsyncImage(
                        url: track.album.picUrl?.resizedImageURL(512)
                    ) {
                        Color.clear
                    }
                }
            }
            .frame(width: frame.width, height: frame.height)
            .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
            .shadow(
                color: .black.opacity(shadowOpacity * Double(p)),
                radius: shadowRadius * p,
                y: shadowY * p
            )
            .scaleEffect(morphLerp(1, pausedScale, p))
            .opacity(Double(endFade))
            .position(x: frame.midX, y: frame.midY)
            .allowsHitTesting(false)
        }
    }
}

/// 下滑 scrub 手势安装器：UIPanGestureRecognizer 装在覆
/// 盖层宿主视图上，与歌词/队列滚动仲裁——下滑主导且
/// （起手在顶部区：手柄/封面/标题带）或（触点下滚动视
/// 图已在顶部）或（触点下无滚动视图）时才开始；激活
/// 后禁用该滚动视图的滚动直至手势结束，避免歌词回弹
/// 与 scrub 叠加。回调只传位移与速度（CGFloat），状态
/// 机在宿主侧换算进度。
struct NowPlayingScrubPanInstaller: UIViewRepresentable {
    let onChanged: (CGFloat, CGFloat) -> Void
    let onEnded: (CGFloat, CGFloat) -> Void
    var onLog: (String) -> Void = { _ in }

    func makeCoordinator() -> Coordinator {
        Coordinator(onChanged: onChanged, onEnded: onEnded, onLog: onLog)
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        context.coordinator.anchorView = view
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.onChanged = onChanged
        context.coordinator.onEnded = onEnded
        context.coordinator.onLog = onLog
        context.coordinator.attachIfNeeded()
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var onChanged: (CGFloat, CGFloat) -> Void
        var onEnded: (CGFloat, CGFloat) -> Void
        var onLog: (String) -> Void
        weak var anchorView: UIView?

        private weak var installedOn: UIView?
        private var recognizer: UIPanGestureRecognizer?
        private var scrubbing = false
        private weak var lockedScrollView: UIScrollView?

        init(
            onChanged: @escaping (CGFloat, CGFloat) -> Void,
            onEnded: @escaping (CGFloat, CGFloat) -> Void,
            onLog: @escaping (String) -> Void = { _ in }
        ) {
            self.onChanged = onChanged
            self.onEnded = onEnded
            self.onLog = onLog
        }

        func attachIfNeeded() {
            // 识别器挂 window（#108）：原挂 anchor.superview
            // （background 分支容器），该容器不是内容视图
            // 的祖先，触摸命中内容时识别器永远收不到事件
            // （三样式下滑收回全失效的根因）。window 是
            // 全部视图的祖先，识别器恒可达；仲裁在
            // shouldBegin 内完成（方向/滚动位置/弹窗）。
            guard let anchor = anchorView,
                  let host = anchor.window,
                  installedOn !== host else { return }
            detach()
            let pan = UIPanGestureRecognizer(
                target: self,
                action: #selector(handlePan(_:))
            )
            pan.delegate = self
            pan.cancelsTouchesInView = false
            pan.maximumNumberOfTouches = 1
            host.addGestureRecognizer(pan)
            recognizer = pan
            installedOn = host
            onLog("scrub识别器挂载 host=window")
        }

        func detach() {
            if let recognizer {
                installedOn?.removeGestureRecognizer(recognizer)
            }
            recognizer = nil
            installedOn = nil
            restoreScrollView()
        }

        private func restoreScrollView() {
            lockedScrollView?.isScrollEnabled = true
            lockedScrollView = nil
        }

        @objc private func handlePan(_ recognizer: UIPanGestureRecognizer) {
            guard let view = recognizer.view else { return }
            let translation = recognizer.translation(in: view)
            let velocity = recognizer.velocity(in: view)

            switch recognizer.state {
            case .began:
                scrubbing = false
            case .changed:
                if !scrubbing {
                    guard translation.y > 6 else { return }
                    scrubbing = true
                    onLog("scrub激活 y=\(Int(translation.y))")
                    // 锁定触点下滚动视图：scrub 期间歌词/
                    // 队列不再滚动回弹，松手恢复。
                    let point = recognizer.location(in: view)
                    if let scrollView = scrollView(at: point, in: view) {
                        scrollView.isScrollEnabled = false
                        lockedScrollView = scrollView
                    }
                }
                onChanged(translation.y, velocity.y)
            case .ended, .cancelled, .failed:
                if scrubbing {
                    onEnded(translation.y, velocity.y)
                }
                scrubbing = false
                restoreScrollView()
            default:
                break
            }
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer,
                  let view = pan.view else { return false }
            // 播放页上盖着 sheet/弹窗时手势归上层呈现，
            // 不收回播放页（window 挂载后须显式仲裁，
            // #108）。
            if hasPresentedViewController(in: view) {
                onLog("scrub让行 reason=有弹窗")
                return false
            }
            // 下滑主导才接管；上滑/横滑归内容（歌词滚动、
            // 进度拖动等）。方向判定以位移为主（shouldBegin
            // 时刻速度可能尚未建立），速度为辅。
            let translation = pan.translation(in: view)
            let velocity = pan.velocity(in: view)
            let downwardByTranslation = translation.y > 2
                && abs(translation.y) > abs(translation.x) * 1.2
            let downwardByVelocity = velocity.y > 0
                && abs(velocity.y) > abs(velocity.x) * 1.2
            guard downwardByTranslation || downwardByVelocity else {
                onLog("scrub让行 reason=非下滑主导")
                return false
            }
            let point = pan.location(in: view)
            // 顶部区（手柄+封面/标题带）起手恒可收回，
            // 与歌词滚动位置无关（官方同款）。
            if point.y < 240 { return true }
            // 内容区：触点下无滚动视图、或滚动视图已在
            // 顶部（继续下拉即收回）才接管；否则归滚动。
            guard let scrollView = scrollView(at: point, in: view) else {
                return true
            }
            let atTop = scrollView.contentOffset.y
                <= -scrollView.adjustedContentInset.top + 2
            if !atTop {
                onLog("scrub让行 reason=滚动未到顶")
            }
            return atTop
        }

        /// window 根控制器呈现链上是否有 sheet/弹窗。
        private func hasPresentedViewController(in view: UIView) -> Bool {
            view.window?.rootViewController?.presentedViewController != nil
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }

        /// 触点下最深的滚动视图（坐标换算到各子视图）。
        private func scrollView(at point: CGPoint, in root: UIView) -> UIScrollView? {
            var found: UIScrollView?
            func visit(_ view: UIView) {
                let local = view.convert(point, from: root)
                guard view.bounds.contains(local), !view.isHidden else { return }
                if let scrollView = view as? UIScrollView {
                    found = scrollView
                }
                for subview in view.subviews {
                    visit(subview)
                }
            }
            visit(root)
            return found
        }
    }
}

#endif

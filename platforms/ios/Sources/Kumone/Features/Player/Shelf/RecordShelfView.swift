#if os(iOS)
import QuartzCore
import SceneKit
import SwiftUI
import UIKit

/// 原生 3D 唱片架：透视相机、立体封面盒、侧面书脊与接触阴影。
/// 平时是一排紧密的书脊，可左右滑动浏览；点中某张才转到正面展开。
@MainActor
struct RecordShelfView: UIViewRepresentable {
    let tracks: [Track]
    let currentIndex: Int
    let currentArtwork: PlatformImage?
    /// iPad 宽屏（左栏 + 右唱片架）用全屏参数；iPhone 用半屏参数。
    var wide: Bool = false
    var landscape: Bool = true
    var isPad: Bool = false
    /// 居中（展开）封面的播放/暂停缩放：播放 1、暂停 0.733，
    /// 与其他样式同弹簧；其余封面不动。
    var centerCoverScale: CGFloat = 1
    var onSelect: (Int) -> Void
    /// 滑动浏览时聚焦到哪张唱片（只切换标题/歌词，不触发播放）。
    var onFocus: ((Int) -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(wide: wide, landscape: landscape, isPad: isPad,
                    onSelect: onSelect, onFocus: onFocus)
    }

    func makeUIView(context: Context) -> SCNView {
        let view = SCNView()
        view.backgroundColor = .clear
        view.isOpaque = false
        view.allowsCameraControl = false
        view.antialiasingMode = ProcessInfo.processInfo.isLowPowerModeEnabled
            ? .none : .multisampling4X
        view.preferredFramesPerSecond = 0
        view.rendersContinuously = false
        view.isPlaying = false
        view.scene = context.coordinator.scene
        view.pointOfView = context.coordinator.cameraNode
        context.coordinator.installGestures(on: view)
        return view
    }

    func updateUIView(_ view: SCNView, context: Context) {
        context.coordinator.onSelect = onSelect
        context.coordinator.onFocus = onFocus
        context.coordinator.setCenterCoverScale(centerCoverScale)
        context.coordinator.configure(wide: wide, landscape: landscape, isPad: isPad)
        context.coordinator.sync(tracks: tracks, currentIndex: currentIndex, artwork: currentArtwork)
    }

    static func dismantleUIView(_ uiView: SCNView, coordinator: Coordinator) {
        coordinator.stop()
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var onSelect: (Int) -> Void
        var onFocus: ((Int) -> Void)?

        let scene = SCNScene()
        let cameraNode = SCNNode()

        private let albumRoot = SCNNode()
        private var albums: [ShelfAlbum] = []
        private var trackIDs: [Int] = []
        private var coverCache: [Int: UIImage] = [:]
        private var spineCache: [Int: UIImage] = [:]
        private var spineQueue: [(id: Int, title: String, artist: String)] = []
        private var spinePreparationScheduled = false
        private var isDragging = false
        private var pendingCovers: Set<Int> = []

        private var scroll: CGFloat = 0
        private var targetScroll: CGFloat = 0
        private var scrollVelocity: CGFloat = 0
        private var layoutMix: CGFloat = 0
        private var layoutVelocity: CGFloat = 0
        private var expandedIndex: Int?
        /// 直接点另一首歌时先收旧唱片，等收回动画结束再展开这一张。
        private var pendingExpand: Int?
        /// 收回动画期间继续用这个下标计算展开布局，避免瞬间跳回书脊位置。
        private var layoutIndex: Int?
        private var lastCurrent = -1
        private var lastFocus = -1
        private var windowCenter = -1
        private var didPosition = false
        /// 上次请求封面的锚点，滑到新位置时补拉附近封面。
        private var coverAnchor = -1000
        private var dragStart: CGFloat = 0
        private var displayLink: CADisplayLink?
        /// 居中封面缩放弹簧（response≈0.45、damping≈0.78）。
        private var centerScale: CGFloat = 1
        private var centerScaleVelocity: CGFloat = 0
        private var centerScaleTarget: CGFloat = 1
        private var centerScaleIndex: Int?

        func setCenterCoverScale(_ scale: CGFloat) {
            guard abs(scale - centerScaleTarget) > 0.0005 else { return }
            centerScaleTarget = scale
            wake()
        }
        /// 静止时停止重绘，交互时再唤醒（省电）。
        private weak var sceneView: SCNView?
        private var idleFrames = 0
        private var lastTickTime: CFTimeInterval = 0
        private var syncedTracks: [Track] = []
        private var configuration: (wide: Bool, landscape: Bool, isPad: Bool)?
        private var needsVisualUpdate = false
        private var observingLifecycle = false

        /// 与预览页一致的几何：宽屏（cinema）与半屏两套。
        private let albumSize: CGFloat = 0.62
        private let albumThickness: CGFloat = 0.62 / 22
        private var pitch: CGFloat = 0.17
        private var rightGap: CGFloat = 0.56
        private var leftGap: CGFloat = 0.65
        private let stackPitch: CGFloat = 0.19
        private let bodyZ: CGFloat = 0.32
        private let depthZ: CGFloat = 0.035
        private var albumScale: Float = 1.10
        /// 全屏时整排书架略微左移，给右侧留出呼吸空间。
        private var groupX: CGFloat = -0.18
        /// 封面盒在厚度方向的额外压缩。
        private var thicknessFactor: Float = 0.935
        private var cameraPosition = SCNVector3(-0.18, 0.07, 3.03)
        private let spineAngle = Float(87.5 * Double.pi / 180)
        private let frontAngle = Float(16 * Double.pi / 180)
        private let frontTiltX = Float(-15 * Double.pi / 180)
        private let frontTiltZ = Float(6 * Double.pi / 180)
        private let windowRadius = 10
        /// 拖动多少点换一张。
        private let dragStep: CGFloat = 70

        init(wide: Bool, landscape: Bool, isPad: Bool,
             onSelect: @escaping (Int) -> Void, onFocus: ((Int) -> Void)?) {
            self.onSelect = onSelect
            self.onFocus = onFocus
            super.init()
            buildScene()
            configure(wide: wide, landscape: landscape, isPad: isPad)
        }

        func configure(wide: Bool, landscape: Bool, isPad: Bool) {
            if let configuration, configuration.wide == wide,
               configuration.landscape == landscape, configuration.isPad == isPad { return }
            let initial = configuration == nil
            configuration = (wide, landscape, isPad)
            configurationFromLayout = SIMD4(Float(pitch), Float(rightGap), Float(leftGap), Float(groupX))
            configurationFromAppearance = SIMD4(albumScale, thicknessFactor, cameraPosition.x, cameraPosition.z)
            // 手机竖屏书脊排布更紧凑；横屏与 iPad 保持原样。
            configurationToLayout = SIMD4(isPad ? 0.17 : (landscape ? 0.25 : 0.195),
                                          wide ? 0.56 : 0.74,
                                          wide ? 0.65 : 0.76, wide ? -0.18 : 0)
            let baseScale: Float = wide ? 1.10 : 1.40
            configurationToAppearance = SIMD4(
                isPad ? baseScale * (landscape ? 1 : 0.93) : (landscape ? 1.65 : 0.98),
                isPad ? (wide ? 0.89 : 1.04) : 1.1,
                wide ? -0.18 : 0, wide ? 3.03 : 2.75)
            configurationElapsed = initial ? 0.62 : 0
            if initial { updateConfiguration(progress: 1) }
            wake()
        }

        private var configurationFromLayout = SIMD4<Float>(repeating: 0)
        private var configurationToLayout = SIMD4<Float>(repeating: 0)
        private var configurationFromAppearance = SIMD4<Float>(repeating: 0)
        private var configurationToAppearance = SIMD4<Float>(repeating: 0)
        private var configurationElapsed: CGFloat = 0.62

        private func updateConfiguration(progress: CGFloat) {
            let t = Float(progress * progress * (3 - 2 * progress))
            let layout = configurationFromLayout + (configurationToLayout - configurationFromLayout) * t
            let appearance = configurationFromAppearance + (configurationToAppearance - configurationFromAppearance) * t
            pitch = CGFloat(layout.x)
            rightGap = CGFloat(layout.y)
            leftGap = CGFloat(layout.z)
            groupX = CGFloat(layout.w)
            albumScale = appearance.x
            thicknessFactor = appearance.y
            cameraPosition = SCNVector3(appearance.z, 0.07, appearance.w)
            cameraNode.position = cameraPosition
        }

        func stop() {
            spineQueue = []
            isDragging = false
            pauseRendering()
            NotificationCenter.default.removeObserver(self)
            observingLifecycle = false
            sceneView = nil
        }

        @objc private func suspendRendering() {
            pauseRendering()
        }

        @objc private func resumeRendering() {
            if needsVisualUpdate { wake() }
        }

        /// Energy profile for the 3D shelf: Low Power Mode
        /// drops MSAA and caps the display link at 60 FPS, a
        /// serious thermal state caps at 60, critical at 30.
        /// The full 90 FPS + 4× MSAA profile returns when the
        /// pressure ends.
        private static func energyFrameRateRange() -> CAFrameRateRange {
            let processInfo = ProcessInfo.processInfo
            if processInfo.thermalState == .critical {
                return CAFrameRateRange(minimum: 24, maximum: 30, preferred: 30)
            }
            if processInfo.isLowPowerModeEnabled
                || processInfo.thermalState == .serious {
                return CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
            }
            return CAFrameRateRange(minimum: 60, maximum: 120, preferred: 90)
        }

        @objc private func applyEnergyProfile() {
            let processInfo = ProcessInfo.processInfo
            sceneView?.antialiasingMode =
                processInfo.isLowPowerModeEnabled
                ? .none : .multisampling4X
            // Cap SceneKit's own render loop too, not just
            // the driving display link (0 = native rate).
            sceneView?.preferredFramesPerSecond =
                processInfo.thermalState == .critical ? 30
                : (processInfo.isLowPowerModeEnabled
                    || processInfo.thermalState == .serious) ? 60 : 0
            displayLink?.preferredFrameRateRange = Self.energyFrameRateRange()
        }

        private func start() {
            guard displayLink == nil, sceneView != nil,
                  UIApplication.shared.applicationState == .active else { return }
            lastTickTime = 0
            sceneView?.rendersContinuously = true
            sceneView?.isPlaying = true
            let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
            link.preferredFrameRateRange = Self.energyFrameRateRange()
            link.add(to: .main, forMode: .common)
            displayLink = link
            idleFrames = 0
        }

        /// 唱片架静止时停掉 display link：3D 场景不再以 90fps 重绘，
        /// 这是播放页最耗电的一块（尤其 iPad 常驻右栏）。
        private func pauseRendering() {
            displayLink?.invalidate()
            displayLink = nil
            sceneView?.rendersContinuously = false
            sceneView?.isPlaying = false
            lastTickTime = 0
        }

        /// 只有视觉变化或尚未完成的动画才需要恢复绘制。
        private func wake() {
            needsVisualUpdate = true
            idleFrames = 0
            guard displayLink == nil else { return }
            start()
        }

        @objc private func tick(_ link: CADisplayLink) {
            guard UIApplication.shared.applicationState == .active else {
                pauseRendering()
                return
            }
            // 用真实帧间隔推进弹簧：掉帧时动画不会忽快忽慢。
            let now = link.timestamp
            let dt = lastTickTime == 0
                ? CGFloat(1.0 / 60.0)
                : CGFloat(min(max(now - lastTickTime, 1.0 / 120.0), 1.0 / 30.0))
            lastTickTime = now
            if configurationElapsed < 0.62 {
                configurationElapsed = min(0.62, configurationElapsed + dt)
                updateConfiguration(progress: configurationElapsed / 0.62)
            }

            // 展开时记住展开的下标；收回时继续用它算布局，直到动画结束，
            // 这样收回和展开一样是连续插值，而不是瞬间弹回书脊。
            if let expandedIndex { layoutIndex = expandedIndex }

            if !isDragging {
                let scrollStep = springStep(scroll, scrollVelocity, target: targetScroll, dt: dt,
                                            stiffness: 200, damping: 26)
                scroll = scrollStep.value
                scrollVelocity = scrollStep.velocity
            }

            // 选中区域滑到哪张，就把焦点同步给外面（标题/歌词跟着换，但不播放）。
            if !trackIDs.isEmpty {
                let focused = min(max(Int(scroll.rounded()), 0), trackIDs.count - 1)
                if focused != lastFocus {
                    lastFocus = focused
                    onFocus?(focused)
                }
            }

            let layoutStep = springStep(layoutMix, layoutVelocity,
                                        target: expandedIndex == nil ? 0 : 1, dt: dt,
                                        stiffness: 170, damping: 26)
            layoutMix = layoutStep.value
            layoutVelocity = layoutStep.velocity
            if expandedIndex == nil, layoutMix <= 0.0005 {
                layoutMix = 0
                layoutVelocity = 0
                layoutIndex = nil
                // 旧唱片已经缩回去，这时再展开新选中的那张。
                if let pending = pendingExpand {
                    pendingExpand = nil
                    expandedIndex = pending
                    layoutIndex = pending
                }
            }

            let centerStep = springStep(centerScale, centerScaleVelocity,
                                        target: centerScaleTarget, dt: dt,
                                        stiffness: 195, damping: 22)
            centerScale = centerStep.value
            centerScaleVelocity = centerStep.velocity
            centerScaleIndex = layoutIndex ?? (trackIDs.isEmpty ? nil : Int(scroll.rounded()))

            for album in albums {
                let want: CGFloat = album.index == expandedIndex ? 1 : 0
                let step = springStep(album.mix, album.velocity, target: want, dt: dt,
                                      stiffness: 190, damping: 24)
                album.mix = step.value
                album.velocity = step.velocity
                apply(album)
            }

            // 滑动浏览时按可见位置平移节点窗口：整张列表都能翻到，
            // 同时只保留有限个 3D 节点。
            let anchor = Int(scroll.rounded())
            ensureWindow(around: anchor, tracks: syncedTracks)
            // 滑动或切歌后补拉新进入视野的封面，避免后面的唱片一直是空白的。
            if abs(anchor - coverAnchor) >= 2 {
                coverAnchor = anchor
                loadVisibleCovers(around: anchor, in: syncedTracks)
            }

            // 全部静止后降温：连续 40 帧无运动就停掉渲染，交互时再唤醒。
            let moving = isDragging || abs(scrollVelocity) > 0.01 || abs(layoutVelocity) > 0.01
                || abs(centerScaleVelocity) > 0.01 || abs(centerScale - centerScaleTarget) > 0.0008
                || abs(scroll - targetScroll) > 0.0008
                || abs(layoutMix - (expandedIndex == nil ? 0 : 1)) > 0.0008
                || pendingExpand != nil || configurationElapsed < 0.62
                || albums.contains {
                    abs($0.velocity) > 0.01
                        || abs($0.mix - ($0.index == expandedIndex ? 1 : 0)) > 0.0008
                }
            if moving {
                idleFrames = 0
            } else {
                idleFrames += 1
                if idleFrames > 40 {
                    needsVisualUpdate = false
                    pauseRendering()
                }
            }
        }

        /// 轻阻尼弹簧：展开、收起和滑动都带一点回弹，不会生硬停住。
        private func springStep(_ value: CGFloat, _ velocity: CGFloat,
                                target: CGFloat, dt: CGFloat,
                                stiffness: CGFloat = 180,
                                damping: CGFloat = 22) -> (value: CGFloat, velocity: CGFloat) {
            var nextVelocity = velocity + ((target - value) * stiffness - velocity * damping) * dt
            var nextValue = value + nextVelocity * dt
            if abs(target - nextValue) < 0.0008, abs(nextVelocity) < 0.01 {
                nextValue = target
                nextVelocity = 0
            }
            return (nextValue, nextVelocity)
        }

        // MARK: - 场景

        private func buildScene() {
            scene.background.contents = UIColor.clear
            scene.rootNode.addChildNode(albumRoot)

            let camera = SCNCamera()
            camera.fieldOfView = 30
            camera.zNear = 0.01
            camera.zFar = 200
            cameraNode.camera = camera
            cameraNode.position = cameraPosition

            let target = SCNNode()
            target.position = SCNVector3(0, 0.02, 0)
            scene.rootNode.addChildNode(target)
            let look = SCNLookAtConstraint(target: target)
            look.isGimbalLockEnabled = true
            cameraNode.constraints = [look]
            scene.rootNode.addChildNode(cameraNode)

            let ambient = SCNNode()
            ambient.light = SCNLight()
            ambient.light?.type = .ambient
            ambient.light?.color = UIColor(white: 1, alpha: 1)
            ambient.light?.intensity = 620
            scene.rootNode.addChildNode(ambient)

            let key = SCNNode()
            key.light = SCNLight()
            key.light?.type = .directional
            key.light?.intensity = 760
            key.position = SCNVector3(0.5, 1.3, 3.6)
            key.eulerAngles = SCNVector3(-0.32, 0.14, 0)
            scene.rootNode.addChildNode(key)

            let warm = SCNNode()
            warm.light = SCNLight()
            warm.light?.type = .omni
            warm.light?.intensity = 220
            warm.light?.color = UIColor(red: 1, green: 0.96, blue: 0.90, alpha: 1)
            warm.position = SCNVector3(0.46, 0.87, 3.2)
            scene.rootNode.addChildNode(warm)

            let rim = SCNNode()
            rim.light = SCNLight()
            rim.light?.type = .directional
            rim.light?.intensity = 180
            rim.light?.color = UIColor(red: 0.68, green: 0.80, blue: 1, alpha: 1)
            rim.position = SCNVector3(-1.6, 0.9, 1.4)
            rim.eulerAngles = SCNVector3(-0.2, -0.7, 0)
            scene.rootNode.addChildNode(rim)
        }

        // MARK: - 手势

        func installGestures(on view: SCNView) {
            sceneView = view
            if !observingLifecycle {
                observingLifecycle = true
                let center = NotificationCenter.default
                center.addObserver(self, selector: #selector(suspendRendering),
                                   name: UIApplication.willResignActiveNotification, object: nil)
                center.addObserver(self, selector: #selector(suspendRendering),
                                   name: UIApplication.didEnterBackgroundNotification, object: nil)
                center.addObserver(self, selector: #selector(resumeRendering),
                                   name: UIApplication.didBecomeActiveNotification, object: nil)
                center.addObserver(self, selector: #selector(applyEnergyProfile),
                                   name: Notification.Name.NSProcessInfoPowerStateDidChange, object: nil)
                center.addObserver(self, selector: #selector(applyEnergyProfile),
                                   name: ProcessInfo.thermalStateDidChangeNotification, object: nil)
            }
            applyEnergyProfile()
            if needsVisualUpdate { wake() }
            let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
            view.addGestureRecognizer(tap)

            let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
            pan.delegate = self
            view.addGestureRecognizer(pan)
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
            let velocity = pan.velocity(in: pan.view)
            return abs(velocity.x) > abs(velocity.y)
        }

        @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
            guard let view = gesture.view as? SCNView else { return }
            let point = gesture.location(in: view)
            for hit in view.hitTest(point, options: [:]) {
                var node: SCNNode? = hit.node
                while let found = node {
                    if let name = found.name, name.hasPrefix("album:"),
                       let index = Int(name.dropFirst(6)) {
                        select(index)
                        return
                    }
                    node = found.parent
                }
            }
            // 点空白处收起展开的封面，回到书脊浏览状态。
            if expandedIndex != nil || pendingExpand != nil {
                expandedIndex = nil
                pendingExpand = nil
                wake()
            }
        }

        @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
            wake()
            guard let view = gesture.view else { return }
            switch gesture.state {
            case .began:
                expandedIndex = nil
                pendingExpand = nil
                isDragging = true
                dragStart = scroll
                targetScroll = scroll
                scrollVelocity = 0
            case .changed:
                let delta = gesture.translation(in: view).x
                targetScroll = dragStart - delta / dragStep
                clampScroll()
                scroll = targetScroll
                scrollVelocity = 0
            case .ended:
                isDragging = false
                let translation = gesture.translation(in: view).x
                let velocity = gesture.velocity(in: view).x
                // 甩动最多再带 2.5 张，避免一下滑太远。
                let fling = min(max(velocity / 700, -2.5), 2.5)
                targetScroll = dragStart - translation / dragStep - fling
                targetScroll = targetScroll.rounded()
                clampScroll()
            case .cancelled, .failed:
                isDragging = false
                targetScroll = scroll.rounded()
                scrollVelocity = 0
                clampScroll()
            default:
                break
            }
        }

        private func select(_ index: Int) {
            wake()
            if expandedIndex == index {
                expandedIndex = nil
                return
            }
            targetScroll = CGFloat(index)
            clampScroll()
            if expandedIndex != nil {
                // 先收回当前展开的唱片，动画结束后再展开新的一张。
                pendingExpand = index
                expandedIndex = nil
            } else {
                expandedIndex = index
            }
            onSelect(index)
        }

        private func clampScroll() {
            guard !trackIDs.isEmpty else { return }
            targetScroll = min(max(targetScroll, 0), CGFloat(trackIDs.count - 1))
        }

        // MARK: - 数据

        func sync(tracks: [Track], currentIndex: Int, artwork: PlatformImage?) {
            guard !tracks.isEmpty else {
                if !trackIDs.isEmpty {
                    albumRoot.childNodes.forEach { $0.removeFromParentNode() }
                    albums = []
                    trackIDs = []
                    syncedTracks = []
                    windowCenter = -1
                    coverAnchor = -1000
                    didPosition = false
                    expandedIndex = nil
                    pendingExpand = nil
                    layoutIndex = nil
                    layoutMix = 0
                    layoutVelocity = 0
                    scrollVelocity = 0
                    lastFocus = -1
                    wake()
                }
                return
            }
            var changed = false
            let center = min(max(currentIndex, 0), tracks.count - 1)
            let ids = tracks.map(\.id)
            // 保存整张列表：滑动时按可见位置平移节点窗口，不会只停在最初的几首。
            syncedTracks = tracks

            if !didPosition {
                changed = true
                didPosition = true
                scroll = CGFloat(center)
                targetScroll = CGFloat(center)
                lastCurrent = center
                windowCenter = -1
                // 打开唱片架时，当前播放的那张先展开。
                expandedIndex = center
            }
            if ids != trackIDs {
                changed = true
                trackIDs = ids
                windowCenter = -1
                coverAnchor = -1000
                let last = tracks.count - 1
                scroll = min(max(scroll, 0), CGFloat(last))
                clampScroll()
                if let expandedIndex, expandedIndex > last { self.expandedIndex = nil }
                if let pendingExpand, pendingExpand > last { self.pendingExpand = nil }
                if let layoutIndex, layoutIndex > last { self.layoutIndex = nil }
            }
            if center != lastCurrent {
                changed = true
                lastCurrent = center
                targetScroll = CGFloat(center)
                // 自动切歌或直接点另一首：旧的先缩回，再展开新的那一张。
                if pendingExpand != center {
                    if let expanded = expandedIndex, expanded != center {
                        pendingExpand = center
                        expandedIndex = nil
                    } else if expandedIndex == nil {
                        pendingExpand = center
                    } else {
                        expandedIndex = center
                    }
                }
            }
            ensureWindow(around: Int(scroll.rounded()), tracks: tracks)

            if let artwork {
                applyCover(artwork, for: tracks[center].id)
            }
            loadVisibleCovers(around: Int(scroll.rounded()), in: tracks)
            if changed { wake() }
        }

        private func ensureWindow(around center: Int, tracks: [Track]) {
            guard !tracks.isEmpty else { return }
            if windowCenter >= 0, abs(center - windowCenter) <= windowRadius / 2 { return }
            windowCenter = center
            rebuild(around: center, tracks: tracks)
        }

        private func rebuild(around center: Int, tracks: [Track]) {
            // 窗口两侧预留半径的一半，平移前仍覆盖可见区域。
            let retainedRadius = windowRadius + windowRadius / 2
            let lower = max(0, center - retainedRadius)
            let upper = min(tracks.count - 1, center + retainedRadius)
            let existing = Dictionary(uniqueKeysWithValues: albums.map { ($0.index, $0) })
            for album in albums where album.index < lower || album.index > upper
                || tracks[album.index].id != album.trackId {
                album.node.removeFromParentNode()
            }
            guard lower <= upper else {
                albums = []
                return
            }
            albums = (lower...upper).map { queueIndex in
                let track = tracks[queueIndex]
                if let album = existing[queueIndex], album.trackId == track.id {
                    apply(album)
                    return album
                }
                let album = ShelfAlbum(index: queueIndex, trackId: track.id,
                                       size: albumSize, thickness: albumThickness)
                if let cached = spineCache[track.id] {
                    album.spine.diffuse.contents = cached
                } else {
                    album.spine.diffuse.contents = UIColor(
                        hue: CGFloat(Self.seed(for: track.name) % 360) / 360,
                        saturation: 0.42, brightness: 0.58, alpha: 1)
                }
                album.node.name = "album:\(queueIndex)"
                if let cached = coverCache[track.id] {
                    album.front.diffuse.contents = cached
                    album.back.diffuse.contents = cached
                }
                albumRoot.addChildNode(album.node)
                apply(album)
                return album
            }
            prepareSpines(around: center, tracks: tracks)
            coverAnchor = center
            loadVisibleCovers(around: center, in: tracks)
        }

        private func apply(_ album: ShelfAlbum) {
            let offset = CGFloat(album.index) - scroll
            let spineX = offset * pitch
            let spineZ = bodyZ - depthZ * min(abs(offset), 4)

            var expandedX = spineX
            var expandedZ = spineZ
            // 用 layoutIndex 而不是 expandedIndex：收回动画期间仍按展开布局插值。
            if let expanded = layoutIndex {
                let distance = album.index - expanded
                let depth = CGFloat(min(abs(distance), 4))
                if distance == 0 {
                    expandedX = groupX
                    expandedZ = 0.48
                } else if configuration?.isPad == true {
                    if distance > 0 {
                        expandedX = groupX + rightGap + CGFloat(distance - 1) * stackPitch
                    } else {
                        expandedX = groupX - leftGap + CGFloat(distance + 1) * stackPitch
                    }
                    expandedZ = bodyZ - depthZ * depth
                } else {
                    let taper = max(0, CGFloat(windowRadius - abs(distance)) / CGFloat(windowRadius - 1))
                    let gap = distance > 0 ? rightGap : leftGap
                    expandedX = spineX + (distance > 0 ? 1 : -1) * (gap - pitch) * taper
                    expandedZ = bodyZ - depthZ * depth
                }
            }

            let x = spineX + (expandedX - spineX) * layoutMix
            let z = spineZ + (expandedZ - spineZ) * layoutMix
            let y: CGFloat = album.index == layoutIndex ? -0.01 * album.mix : 0
            let ry = spineAngle + (frontAngle - spineAngle) * Float(album.mix)

            album.node.position = SCNVector3(Float(x), Float(y), Float(z))
            album.node.eulerAngles = SCNVector3(frontTiltX * Float(album.mix),
                                                ry,
                                                frontTiltZ * Float(album.mix))
            // 展开时略微缩小，横屏里封面不会顶满画面。
            // 居中封面另乘播放/暂停缩放（绕自身中心，其余不动）。
            let centerFactor: Float = album.index == centerScaleIndex ? Float(centerScale) : 1
            let shrink = albumScale * (1 - 0.05 * Float(album.mix)) * centerFactor
            album.node.scale = SCNVector3(shrink, shrink, shrink * thicknessFactor)
            album.node.opacity = 1
            album.node.isHidden = abs(offset) > CGFloat(windowRadius)
        }

        private func loadVisibleCovers(around center: Int, in tracks: [Track]) {
            let lower = max(0, center - windowRadius)
            let upper = min(tracks.count - 1, center + windowRadius)
            guard lower <= upper else { return }
            let indices = (lower...upper).sorted {
                abs($0 - center) < abs($1 - center)
            }
            for index in indices {
                let track = tracks[index]
                if coverCache[track.id] != nil || pendingCovers.contains(track.id) { continue }
                guard let raw = track.album.picUrl, let url = raw.resizedImageURL(256) else { continue }
                pendingCovers.insert(track.id)
                Task { @MainActor in
                    let image = await ImageCache.shared.image(for: url)
                    self.pendingCovers.remove(track.id)
                    if let image {
                        self.applyCover(image, for: track.id)
                    }
                }
            }
            // 只淘汰已经不在架子上的封面，避免整片封面被清空后再也不回来。
            if coverCache.count > 120 {
                let liveIDs = Set(albums.map(\.trackId))
                let stale = coverCache.keys.filter { !liveIDs.contains($0) }
                for key in stale {
                    coverCache.removeValue(forKey: key)
                }
            }
        }

        private func applyCover(_ image: UIImage, for trackId: Int) {
            guard coverCache[trackId] !== image else { return }
            coverCache[trackId] = image
            var visible = false
            for album in albums where album.trackId == trackId {
                album.front.diffuse.contents = image
                album.back.diffuse.contents = image
                visible = true
            }
            if visible { wake() }
        }

        private static func seed(for title: String) -> Int {
            title.unicodeScalars.reduce(0) { $0 &+ Int($1.value) }
        }

        /// 主线程逐张异步准备，避免窗口重建时集中绘字，也无需跨隔离域传递 UIImage。
        private func prepareSpines(around center: Int, tracks: [Track]) {
            spineQueue = albums.sorted { abs($0.index - center) < abs($1.index - center) }
                .filter { spineCache[$0.trackId] == nil }
                .map { album in
                    let track = tracks[album.index]
                    return (id: track.id, title: track.name, artist: track.artistNames)
                }
            scheduleNextSpine()
        }

        private func scheduleNextSpine() {
            guard !spinePreparationScheduled, !spineQueue.isEmpty else { return }
            spinePreparationScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(8)) { [weak self] in
                guard let self else { return }
                self.spinePreparationScheduled = false
                guard self.sceneView != nil, !self.spineQueue.isEmpty else { return }
                let item = self.spineQueue.removeFirst()
                if self.spineCache[item.id] == nil {
                    let image = self.spineImage(title: item.title, artist: item.artist,
                                               seed: Self.seed(for: item.title))
                    self.spineCache[item.id] = image
                    let liveIDs = Set(self.albums.map(\.trackId))
                    while self.spineCache.count > 160,
                          let stale = self.spineCache.keys.first(where: { !liveIDs.contains($0) }) {
                        self.spineCache.removeValue(forKey: stale)
                    }
                    for album in self.albums where album.trackId == item.id {
                        album.spine.diffuse.contents = image
                    }
                    self.wake()
                }
                self.scheduleNextSpine()
            }
        }

        /// 书脊：底色 + 侧光渐变 + 竖排「歌名 · 歌手」。
        /// 纹理宽高比与书脊侧面一致（约 1:22），文字不会被压扁。
        private func spineImage(title: String, artist: String, seed: Int) -> UIImage {
            let size = CGSize(width: 48, height: 1024)
            let hue = CGFloat(seed % 360) / 360
            let base = UIColor(hue: hue, saturation: 0.42, brightness: 0.58, alpha: 1)
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let renderer = UIGraphicsImageRenderer(size: size, format: format)
            return renderer.image { context in
                let g = context.cgContext
                base.setFill()
                g.fill(CGRect(origin: .zero, size: size))
                let colors = [
                    UIColor.white.withAlphaComponent(0.22).cgColor,
                    UIColor.clear.cgColor,
                    UIColor.black.withAlphaComponent(0.30).cgColor,
                ] as CFArray
                if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                             colors: colors,
                                             locations: [0, 0.25, 1]) {
                    g.drawLinearGradient(gradient,
                                         start: .zero,
                                         end: CGPoint(x: size.width, y: 0),
                                         options: [])
                }
                // UIKit 纹理坐标中顺时针旋转，书脊文字从上往下阅读。
                g.translateBy(x: size.width / 2, y: size.height / 2)
                g.rotate(by: CGFloat.pi / 2)
                let paragraph = NSMutableParagraphStyle()
                paragraph.alignment = .center
                paragraph.lineBreakMode = .byTruncatingTail
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: AppFont.uiFont(size: 34, weight: .regular),
                    .foregroundColor: UIColor.white.withAlphaComponent(0.95),
                    .paragraphStyle: paragraph,
                ]
                let label = (artist.isEmpty ? title : "\(title)  ·  \(artist)") as NSString
                let rect = CGRect(x: -size.height / 2, y: -size.width / 2,
                                  width: size.height, height: size.width)
                label.draw(in: rect, withAttributes: attributes)
            }
        }
    }
}

/// 一张封面盒：正面封面、侧面书脊与背面封面。
@MainActor
final class ShelfAlbum {
    let node = SCNNode()
    let front = SCNMaterial()
    let back = SCNMaterial()
    let spine = SCNMaterial()
    let index: Int
    let trackId: Int
    /// 0 = 书脊，1 = 完全展开的封面。
    var mix: CGFloat = 0
    var velocity: CGFloat = 0

    init(index: Int, trackId: Int, size: CGFloat, thickness: CGFloat) {
        self.index = index
        self.trackId = trackId

        let box = SCNBox(width: size, height: size, length: thickness, chamferRadius: 0.004)
        let dark = SCNMaterial()
        dark.diffuse.contents = UIColor(white: 0.082, alpha: 1)
        dark.lightingModel = .lambert

        for material in [front, back, spine, dark] {
            material.lightingModel = .lambert
        }
        front.diffuse.contents = UIColor(white: 0.16, alpha: 1)
        back.diffuse.contents = UIColor(white: 0.5, alpha: 1)
        spine.diffuse.contents = UIColor(white: 0.3, alpha: 1)
        // SCNBox 材质顺序：正面、右、背面、左、顶、底。
        box.materials = [front, spine, back, spine, dark, dark]
        node.geometry = box
    }
}
#endif

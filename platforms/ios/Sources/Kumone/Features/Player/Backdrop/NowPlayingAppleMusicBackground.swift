// SPDX-License-Identifier: GPL-3.0-only
#if os(iOS)
import Combine
import Observation
import SwiftUI

/// 评论/队列态背景遮挡状态（fix241）：评论列/
/// 队列列大面积盖住背景 shader 时降帧。走共
/// 享可观察状态而非环境值——背景经 Equatable
/// 的 MeloXPlayerBackgroundView 隔离层挂载，
/// 环境变化可能被 == 短路挡在隔离层外；可观
/// 察属性在背景 body 内直读登记依赖，状态翻
/// 转直接失效背景 body。由 NowPlayingView 在
/// 评论/队列开合时同步（多实例并存时后写者
/// 为准，嵌入常驻与全屏同态翻转无冲突面）。
@MainActor
@Observable
final class PlayerBackdropOcclusionState {
    static let shared = PlayerBackdropOcclusionState()
    var isOccluded = false
}

struct NowPlayingAppleMusicBackground: View {
    private static let standardRenderDimension: CGFloat = 480
    private static let lowPowerRenderDimension: CGFloat = 320
    private static let pinchTransitionDuration: TimeInterval = 0.4

    @Environment(PlayerStore.self) private var player
    @Environment(AppSettings.self) private var settings
    @Environment(\.accessibilityDimFlashingLights)
    private var accessibilityDimFlashingLights
    @Environment(\.accessibilityReduceMotion)
    private var accessibilityReduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced
    @Environment(\.scenePhase) private var scenePhase

    let artworkImage: UIImage?
    let artworkKey: String?
    let isBehindLyrics: Bool
    let motionIntensity: Double
    let saturation: Double
    let audioResponseEnabled: Bool
    let renderQuality: PlayerBackgroundRenderQuality

    @State private var meshIndex = Int.random(in: 0..<5)
    @State private var pinchFrom: Float
    @State private var pinchTo: Float
    @State private var pinchStartedAt: Date?
    @State private var isLowPowerModeEnabled =
        ProcessInfo.processInfo.isLowPowerModeEnabled
    @State private var thermalState =
        ProcessInfo.processInfo.thermalState
    @State private var isObservingAudioSpectrum = false

    init(
        artworkImage: UIImage?,
        artworkKey: String?,
        isBehindLyrics: Bool,
        motionIntensity: Double,
        saturation: Double,
        audioResponseEnabled: Bool,
        renderQuality: PlayerBackgroundRenderQuality = .automatic
    ) {
        self.artworkImage = artworkImage
        self.artworkKey = artworkKey
        self.isBehindLyrics = isBehindLyrics
        self.motionIntensity = motionIntensity
        self.saturation = saturation
        self.audioResponseEnabled = audioResponseEnabled
        self.renderQuality = renderQuality
        let initialPinch: Float = isBehindLyrics ? 1 : 0
        _pinchFrom = State(initialValue: initialPinch)
        _pinchTo = State(initialValue: initialPinch)
    }

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let surfaceSize = renderPointSize(for: size)
            let isDownscaled = surfaceSize.width < size.width - 0.5
                || surfaceSize.height < size.height - 0.5

            AppleMusicBackdropArtwork(
                artworkImage: artworkImage,
                artworkKey: artworkKey,
                blurRadius: bakedBlurRadius,
                isLowPower: usesLowPowerArtwork
            ) { image in
                TimelineView(
                    .animation(
                        minimumInterval: frameInterval,
                        paused: pausesTimeline
                    )
                ) { context in
                    let time = animationTime(at: context.date)
                    let spectrum = effectiveSpectrum
                    let currentPinchMix = resolvedPinchMix(at: context.date)
                    let shader = AppleMusicBackdropShader.combined(
                        artwork: Image(uiImage: image),
                        size: surfaceSize,
                        time: time,
                        spectrum: spectrum,
                        saturation: saturation,
                        blackScrimAlpha: colorScheme == .dark ? 0.5 : 0.35,
                        motionIntensity: motionIntensity,
                        pinchMix: currentPinchMix,
                        meshIndex: meshIndex
                    )

                    if isDownscaled {
                        Color.white
                            .frame(
                                width: surfaceSize.width,
                                height: surfaceSize.height
                            )
                            .colorEffect(shader)
                            .drawingGroup(opaque: true)
                            .scaleEffect(
                                x: size.width / surfaceSize.width,
                                y: size.height / surfaceSize.height
                            )
                            .frame(width: size.width, height: size.height)
                    } else {
                        Color.white
                            .frame(width: size.width, height: size.height)
                            .colorEffect(shader)
                    }
                }
                .frame(width: size.width, height: size.height)
            }
            .frame(width: size.width, height: size.height)
            .clipped()
        }
        .onChange(of: isBehindLyrics) { _, newValue in
            beginPinchTransition(to: newValue ? 1 : 0)
        }
        .onChange(of: needsAudioSpectrum, initial: true) { _, needsSpectrum in
            updateAudioSpectrumObservation(needsSpectrum)
        }
        .onDisappear {
            updateAudioSpectrumObservation(false)
        }
        .onReceive(
            NotificationCenter.default.publisher(
                for: Notification.Name.NSProcessInfoPowerStateDidChange
            )
        ) { _ in
            isLowPowerModeEnabled =
                ProcessInfo.processInfo.isLowPowerModeEnabled
        }
        .onReceive(
            NotificationCenter.default.publisher(
                for: ProcessInfo.thermalStateDidChangeNotification
            )
        ) { _ in
            thermalState = ProcessInfo.processInfo.thermalState
        }
    }

    private var pausesAnimation: Bool {
        accessibilityReduceMotion
            || isLuminanceReduced
            || scenePhase != .active
            || !player.isPlaying
    }

    /// 低动态档（fix223 F2）：设置面运动强度下限为
    /// 0.4，旧「motion ≤ 0 停表复用」分支在可达
    /// 配置下恒假、收益为零。改口径：最低动态档
    /// （≤0.4）且无音频响应时不全停，帧率降到
    /// 15fps 保微动（见 frameInterval），shader
    /// 仍按播放进度推进、无跳帧感。
    private var usesLowMotionRate: Bool {
        motionIntensity <= 0.4 && !needsAudioSpectrum
    }

    private var pausesTimeline: Bool {
        if pinchStartedAt != nil { return false }
        return pausesAnimation
    }

    /// 统一受限判定（fix227-B）：系统低电量、热
    /// 状态 serious/critical、应用内省电开关任一
    /// 成立。读设置开关登记 @Observable 依赖，
    /// 开关切换即时重算本视图。
    private var isPowerConstrained: Bool {
        PowerConstraintPolicy.isConstrained(
            lowPower: isLowPowerModeEnabled,
            thermalState: thermalState,
            appPowerSaving: settings.powerSavingRenderEnabled || settings.globalPowerSavingEnabled
        )
    }

    private var usesLowPowerArtwork: Bool {
        isPowerConstrained
            || renderQuality == .low
    }

    private var bakedBlurRadius: Double {
        usesLowPowerArtwork ? 18 : 28
    }

    private var needsAudioSpectrum: Bool {
        audioResponseEnabled
            && !pausesAnimation
            && !accessibilityDimFlashingLights
    }

    private var effectiveSpectrum: PlaybackAudioSpectrumSnapshot {
        guard needsAudioSpectrum else { return .zero }
        return player.currentAudioSpectrum
    }

    private var frameInterval: TimeInterval {
        // 受限降档表（fix227-B ⑤）：受限时背景封
        // 顶 12fps（标准档 20→12、高帧档 60→12、
        // critical 15→12），捏合转场保 30fps。
        // 非受限走下方现行阶梯、正常态不变。
        if pinchStartedAt != nil {
            return RenderPowerPolicy.backgroundFrameInterval(
                constrained: isPowerConstrained,
                isTransition: true
            ) ?? 0.85 / 60.0
        }
        if let constrainedInterval =
            RenderPowerPolicy.backgroundFrameInterval(
                constrained: isPowerConstrained
            ) {
            return constrainedInterval
        }
        // 评论/队列态降帧（fix241）：背景被评论列/
        // 队列列透明层大面积遮挡，原先照常 20fps
        // （高帧/音频响应 60fps）渲染且玻璃面逐帧
        // 重采样移动背景；封 15fps 与低动态档同
        // 值，慢速形变观感近零差。捏合转场与受限
        // 档在上优先，转场平滑度不受影响。
        if PlayerBackdropOcclusionState.shared.isOccluded {
            return 0.85 / 15.0
        }
        // 低动态档（fix223 F2）：最低运动强度且无
        // 音频响应时降至 15fps，不全停、保微动；
        // 捏合转场与受限档在上优先。
        if usesLowMotionRate {
            return 0.85 / 15.0
        }
        if renderQuality == .low {
            return 0.85 / 20.0
        }
        let wantsHighRate = needsAudioSpectrum || renderQuality == .high
        // 歌词沉浸态（#139 路径 4 + fix223 F1）：
        // 背景被歌词层遮罩大面积覆盖，高帧档封顶
        // 24fps 让帧预算给歌词管线；标准档已是
        // 20fps、不反升。捏合转场期由首档保 60。
        if isBehindLyrics {
            return wantsHighRate ? 0.85 / 24.0 : 0.85 / 20.0
        }
        if wantsHighRate {
            return 0.85 / 60.0
        }
        // Heat fix H16: the default tier's drift is
        // slow enough that 20 fps is visually identical
        // to 30; spectrum/high tiers keep 60 above.
        return 0.85 / 20.0
    }

    /// 像素预算（fix227-B ⑥）：正常预算取现行长
    /// 边上限的等价像素量（高画质档为全幅），
    /// `sqrt(budget/area)` 反推的渲染尺寸与现行
    /// 长边封顶逐像素一致、正常态观感不变；受
    /// 限态按设备类×温控封顶（降一档、critical
    /// 再降一档），总像素量与屏幕宽高比无关。
    private func pixelBudget(for size: CGSize) -> Double {
        let normalBudget: Double
        switch renderQuality {
        case .high:
            normalBudget = RenderPowerPolicy.fullPixelArea(
                size: size,
                displayScale: displayScale
            )
        case .low:
            normalBudget = RenderPowerPolicy.budget(
                forLongEdgeCap: Self.lowPowerRenderDimension,
                size: size,
                displayScale: displayScale
            )
        case .automatic, .standard:
            normalBudget = RenderPowerPolicy.budget(
                forLongEdgeCap: Self.standardRenderDimension,
                size: size,
                displayScale: displayScale
            )
        }
        guard isPowerConstrained else { return normalBudget }
        return RenderPowerPolicy.constrainedBudget(
            normalBudget: normalBudget,
            deviceClass: RenderPowerPolicy.deviceClass(
                screenPixelArea: RenderPowerPolicy.fullPixelArea(
                    size: size,
                    displayScale: displayScale
                ),
                physicalMemory:
                    ProcessInfo.processInfo.physicalMemory
            ),
            critical: thermalState == .critical
        )
    }

    private func renderPointSize(for size: CGSize) -> CGSize {
        RenderPowerPolicy.renderPointSize(
            for: size,
            displayScale: displayScale,
            budget: pixelBudget(for: size)
        )
    }

    private func animationTime(at date: Date) -> TimeInterval {
        guard !pausesAnimation else {
            return player.estimatedProgress()
        }
        return player.estimatedProgress(at: date)
    }

    private func resolvedPinchMix(at date: Date) -> Float {
        guard let pinchStartedAt else { return pinchTo }
        let elapsed = date.timeIntervalSince(pinchStartedAt)
        let t = min(max(elapsed / Self.pinchTransitionDuration, 0), 1)
        let eased = t * t * (3 - 2 * t)
        return pinchFrom + (pinchTo - pinchFrom) * Float(eased)
    }

    private func beginPinchTransition(to target: Float) {
        let now = Date()
        let current = resolvedPinchMix(at: now)
        guard !accessibilityReduceMotion, abs(current - target) > 0.001 else {
            pinchFrom = target
            pinchTo = target
            pinchStartedAt = nil
            return
        }
        pinchFrom = current
        pinchTo = target
        pinchStartedAt = now
        let startedAt = now
        Task { @MainActor in
            try? await Task.sleep(
                for: .seconds(Self.pinchTransitionDuration + 0.05)
            )
            guard pinchStartedAt == startedAt else { return }
            pinchFrom = target
            pinchTo = target
            pinchStartedAt = nil
        }
    }

    private func updateAudioSpectrumObservation(_ shouldObserve: Bool) {
        guard shouldObserve != isObservingAudioSpectrum else { return }
        isObservingAudioSpectrum = shouldObserve
        if shouldObserve {
            player.beginAudioSpectrumObservation()
        } else {
            player.endAudioSpectrumObservation()
        }
    }
}
#endif

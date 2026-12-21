// SPDX-License-Identifier: GPL-3.0-only
#if os(iOS)
import Combine
import SwiftUI

struct NowPlayingAppleMusicBackground: View {
    private static let standardRenderDimension: CGFloat = 480
    private static let seriousRenderDimension: CGFloat = 384
    private static let lowPowerRenderDimension: CGFloat = 320
    private static let pinchTransitionDuration: TimeInterval = 0.4

    @Environment(PlayerStore.self) private var player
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

    private var usesLowPowerArtwork: Bool {
        isLowPowerModeEnabled
            || renderQuality == .low
            || thermalState == .critical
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
        if pinchStartedAt != nil {
            return 0.85 / 60.0
        }
        if thermalState == .critical {
            return 0.85 / 15.0
        }
        // 低动态档（fix223 F2）：最低运动强度且无
        // 音频响应时降至 15fps，不全停、保微动；
        // 捏合转场与 critical 热档在上优先。
        if usesLowMotionRate {
            return 0.85 / 15.0
        }
        if isLowPowerModeEnabled || renderQuality == .low {
            return 0.85 / 20.0
        }
        let wantsHighRate = needsAudioSpectrum || renderQuality == .high
        if thermalState == .serious {
            // serious 热档只封顶高帧档（60→24），
            // 标准档保持 20、不被热档反升（fix223）。
            return wantsHighRate ? 0.85 / 24.0 : 0.85 / 20.0
        }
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

    private var resolvedRenderPixelLimit: CGFloat? {
        // Pixel ceilings under power/thermal pressure: the
        // high tier previously rendered full-screen pixels
        // even in Low Power Mode, and automatic/serious only
        // lowered the frame rate.
        switch renderQuality {
        case .automatic:
            if isLowPowerModeEnabled || thermalState == .critical {
                return Self.lowPowerRenderDimension
            }
            if thermalState == .serious {
                return Self.seriousRenderDimension
            }
            return Self.standardRenderDimension
        case .high:
            if isLowPowerModeEnabled || thermalState == .critical
                || thermalState == .serious {
                return Self.standardRenderDimension
            }
            return nil
        case .standard:
            if isLowPowerModeEnabled || thermalState == .critical {
                return Self.lowPowerRenderDimension
            }
            return Self.standardRenderDimension
        case .low:
            return Self.lowPowerRenderDimension
        }
    }

    private func renderPointSize(for size: CGSize) -> CGSize {
        guard size.width > 0, size.height > 0 else {
            return CGSize(width: 1, height: 1)
        }
        guard let pixelLimit = resolvedRenderPixelLimit else {
            return size
        }
        let scale = max(displayScale, 1)
        let pixelWidth = size.width * scale
        let pixelHeight = size.height * scale
        let longestPixelEdge = max(pixelWidth, pixelHeight)
        guard longestPixelEdge > pixelLimit else {
            return size
        }
        let downscale = pixelLimit / longestPixelEdge
        return CGSize(
            width: max((size.width * downscale).rounded(.up), 1),
            height: max((size.height * downscale).rounded(.up), 1)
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

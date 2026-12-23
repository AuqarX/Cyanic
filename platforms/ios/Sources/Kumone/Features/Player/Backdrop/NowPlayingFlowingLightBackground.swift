// SPDX-License-Identifier: GPL-3.0-only
import Combine
import SwiftUI

struct NowPlayingFlowingLightBackground: View {
    private static let standardRenderDimension: CGFloat = 420
    private static let lowPowerRenderDimension: CGFloat = 280

    @Environment(PlayerStore.self) private var player
    @Environment(AppSettings.self) private var settings
    @Environment(\.accessibilityDimFlashingLights)
    private var accessibilityDimFlashingLights
    @Environment(\.accessibilityReduceMotion)
    private var accessibilityReduceMotion
    @Environment(\.displayScale) private var displayScale
    @Environment(\.isLuminanceReduced)
    private var isLuminanceReduced
    @Environment(\.scenePhase) private var scenePhase

    let size: CGSize
    let palette: ArtworkFlowingLightPalette
    /// 歌词沉浸态（#139 路径 4）：背景降帧让预算
    /// 给歌词管线。
    var isBehindLyrics = false
    let motionIntensity: Double
    let saturation: Double
    let beatEffectsEnabled: Bool
    let renderQuality: PlayerBackgroundRenderQuality

    @State private var motionField = FlowingLightMotionField(songID: 0)
    @State private var isLowPowerModeEnabled =
        ProcessInfo.processInfo.isLowPowerModeEnabled
    @State private var thermalState =
        ProcessInfo.processInfo.thermalState

    var body: some View {
        let colors = meshColors
        let luminousColor = color(from: palette.luminousRGB)
        let currentSongID = player.currentSong?.id ?? 0
        let activeMotionField = motionField.songID == currentSongID
            ? motionField
            : FlowingLightMotionField(songID: currentSongID)
        let surfaceSize = renderPointSize(for: size)
        let isDownscaled = surfaceSize.width < size.width - 0.5
            || surfaceSize.height < size.height - 0.5

        TimelineView(
            .animation(
                minimumInterval: frameInterval,
                paused: pausesAnimation
            )
        ) { context in
            let playbackTime = accessibilityReduceMotion
                ? 0
                : player.estimatedProgress(at: context.date)
            let vignettePulse = vignettePulse(at: playbackTime)
            let composedLayers = ZStack {
                MeshGradient(
                    width: ArtworkFlowingLightPalette.gridDimension,
                    height: ArtworkFlowingLightPalette.gridDimension,
                    points: meshPoints(
                        at: playbackTime,
                        motion: activeMotionField
                    ),
                    colors: colors
                )
                .saturation(max(saturation, 0))
                .contrast(1.02)
                .scaleEffect(1.03)

                flowingLightFields(
                    size: surfaceSize,
                    at: playbackTime,
                    motion: activeMotionField,
                    luminousColor: luminousColor,
                    secondaryColor: colors[5]
                )

                NowPlayingRhythmicVignette(
                    size: surfaceSize,
                    pulse: vignettePulse
                )
            }
            .frame(width: surfaceSize.width, height: surfaceSize.height)
            .clipped()

            if isDownscaled {
                composedLayers
                    .drawingGroup(opaque: true)
                    .scaleEffect(
                        x: size.width / surfaceSize.width,
                        y: size.height / surfaceSize.height
                    )
                    .frame(width: size.width, height: size.height)
            } else {
                composedLayers
                    .drawingGroup(opaque: true)
            }
        }
        .onChange(of: player.currentSong?.id, initial: true) { _, newSongID in
            let id = newSongID ?? 0
            if motionField.songID != id {
                motionField = FlowingLightMotionField(songID: id)
            }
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

    private var allowsBeatEffects: Bool {
        beatEffectsEnabled
            && player.isPlaying
            && !accessibilityReduceMotion
            && !accessibilityDimFlashingLights
            && !isLuminanceReduced
            && scenePhase == .active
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

    private var frameInterval: TimeInterval {
        // 受限降档表（fix227-B ⑤）：受限时封顶
        // 12fps（现行 critical 同值，低电量/
        // serious 由 15 降至 12）；非受限走现行
        // 阶梯、正常态不变。
        if let constrainedInterval =
            RenderPowerPolicy.backgroundFrameInterval(
                constrained: isPowerConstrained
            ) {
            return constrainedInterval
        }
        if renderQuality == .low {
            return 0.85 / 15.0
        }
        // 歌词沉浸态降至 12fps（#139 路径 4）。
        if isBehindLyrics {
            return 0.85 / 12.0
        }
        if allowsBeatEffects || renderQuality == .high {
            return 0.85 / 24.0
        }
        return 0.85 / 15.0
    }

    /// 像素预算（fix227-B ⑥）：正常预算取现行长
    /// 边上限的等价像素量（高画质档为全幅），
    /// 反推尺寸与现行封顶逐像素一致；受限态按
    /// 设备类×温控封顶（降一档、critical 再降
    /// 一档）。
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

    private var meshColors: [Color] {
        palette.displayColorsRGB.map(color(from:))
    }

    private func color(
        from rgb: SIMD3<Double>
    ) -> Color {
        Color(
            red: rgb.x,
            green: rgb.y,
            blue: rgb.z
        )
    }

    private func vignettePulse(
        at playbackTime: TimeInterval
    ) -> Double {
        guard allowsBeatEffects,
              let beatTimeline = player.currentBeatTimeline else {
            return 0
        }
        return beatTimeline.vignettePulse(
            at: playbackTime
        )
    }

    private func meshPoints(
        at playbackTime: TimeInterval,
        motion: FlowingLightMotionField
    ) -> [SIMD2<Float>] {
        let intensity = min(
            max(motionIntensity, 0),
            1.6
        )
        let travel = min(intensity * 1.25, 1.75)
        let phase =
            playbackTime
                * (0.40 + intensity * 0.15)

        let topX = boundedPoint(
            0.5 + motion.value(at: phase, channel: 0) * 0.14 * travel
        )
        let leftY = boundedPoint(
            0.5 + motion.value(at: phase, channel: 1) * 0.13 * travel
        )
        let centerX = boundedPoint(
            0.5 + motion.value(at: phase, channel: 2) * 0.18 * travel
        )
        let centerY = boundedPoint(
            0.5 + motion.value(at: phase, channel: 3) * 0.18 * travel
        )
        let rightY = boundedPoint(
            0.5 + motion.value(at: phase, channel: 4) * 0.14 * travel
        )
        let bottomX = boundedPoint(
            0.5 + motion.value(at: phase, channel: 5) * 0.15 * travel
        )

        return [
            SIMD2(0, 0),
            SIMD2(topX, 0),
            SIMD2(1, 0),
            SIMD2(0, leftY),
            SIMD2(centerX, centerY),
            SIMD2(1, rightY),
            SIMD2(0, 1),
            SIMD2(bottomX, 1),
            SIMD2(1, 1),
        ]
    }

    private func boundedPoint(_ value: Double) -> Float {
        Float(min(max(value, 0.16), 0.84))
    }

    private func flowingLightFields(
        size: CGSize,
        at playbackTime: TimeInterval,
        motion: FlowingLightMotionField,
        luminousColor: Color,
        secondaryColor: Color
    ) -> some View {
        let intensity = min(
            max(motionIntensity, 0),
            1.6
        )
        let travel = min(intensity * 2, 2.4)
        let phase =
            playbackTime
                * (0.36 + intensity * 0.12)
        let primaryCenter = unitPoint(
            x: 0.50 + motion.value(at: phase, channel: 6) * 0.30 * travel,
            y: 0.38 + motion.value(at: phase, channel: 7) * 0.22 * travel
        )
        let secondaryCenter = unitPoint(
            x: 0.50 + motion.value(at: phase, channel: 8) * 0.31 * travel,
            y: 0.62 + motion.value(at: phase, channel: 9) * 0.23 * travel
        )
        let shadowCenter = unitPoint(
            x: 0.50 + motion.value(at: phase, channel: 10) * 0.34 * travel,
            y: 0.52 + motion.value(at: phase, channel: 11) * 0.27 * travel
        )
        let breathing =
            1 + motion.value(at: phase, channel: 12) * 0.10

        return NowPlayingFlowingLightFields(
            size: size,
            primaryCenter: primaryCenter,
            secondaryCenter: secondaryCenter,
            shadowCenter: shadowCenter,
            luminousColor: luminousColor,
            secondaryColor: secondaryColor,
            expansion: breathing
        )
    }

    private func unitPoint(
        x: Double,
        y: Double
    ) -> UnitPoint {
        UnitPoint(
            x: min(max(x, -0.5), 1.5),
            y: min(max(y, -0.5), 1.5)
        )
    }
}

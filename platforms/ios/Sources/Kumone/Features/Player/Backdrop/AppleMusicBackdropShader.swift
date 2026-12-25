// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

enum AppleMusicBackdropShader {
    nonisolated struct FrameUniforms: Equatable, Sendable {
        let cos0: Float
        let sin0: Float
        let cos1: Float
        let sin1: Float
        let cos2: Float
        let sin2: Float
        let inverseAudioScale: Float
        let contrast: Float
        let effectiveSaturation: Float
        let warpMix: Float
        let brightnessPulse: Float
    }

    nonisolated static func frameUniforms(
        time: TimeInterval,
        spectrum: PlaybackAudioSpectrumSnapshot,
        saturation: Double,
        motionIntensity: Double
    ) -> FrameUniforms {
        let clampedTime = time.isFinite ? time : 0
        let effectiveTime = clampedTime * max(motionIntensity, 0)

        func cosSin(period: Double) -> (Float, Float) {
            let phase = effectiveTime.truncatingRemainder(dividingBy: period)
            let angle = -phase * (2 * .pi / period)
            return (Float(cos(angle)), Float(sin(angle)))
        }

        let (cos0, sin0) = cosSin(period: 120)
        let (cos1, sin1) = cosSin(period: 70)
        let (cos2, sin2) = cosSin(period: 90)

        // spectrum.low/mid 已是基线相对鼓点脉冲（见
        // AppleMusicBeatPulseTracker），鼓间近 0、鼓点
        // 冲 0.6–0.95。线性映射（旧版绝对包络再平方
        // 双重压缩增量）：缩放满幅 +38%、对比度满幅
        // +14%，典型鼓点缩放 +24–35%、鼓间回落 +2–5%。
        let beatPulse = min(
            max(Double(spectrum.low) * 0.9 + Double(spectrum.mid) * 0.1, 0),
            1
        )
        let audioScale = 1.0 + beatPulse * 0.38
        let inverseAudioScale = Float(1.0 / max(audioScale, 0.001))
        let contrast = Float(1.0 + beatPulse * 0.14)
        let effectiveSaturation = Float(
            saturation + beatPulse * 0.10 + Double(spectrum.high) * 0.08
        )
        // 亮度脉冲满幅 +10%：大模糊无边缘时缩放感知弱，
        // 亮度同相涨落补足呼吸感；封顶防频闪过强。
        let brightnessPulse = Float(beatPulse * 0.10)

        let warpPeriod = 2 * .pi * 3.5
        let warpPhase = clampedTime.truncatingRemainder(dividingBy: warpPeriod) / 3.5
        let warpMix = Float((sin(warpPhase) + 1.0) * 0.5)

        return FrameUniforms(
            cos0: cos0,
            sin0: sin0,
            cos1: cos1,
            sin1: sin1,
            cos2: cos2,
            sin2: sin2,
            inverseAudioScale: inverseAudioScale,
            contrast: contrast,
            effectiveSaturation: effectiveSaturation,
            warpMix: warpMix,
            brightnessPulse: brightnessPulse
        )
    }

    static func combined(
        artwork: Image,
        size: CGSize,
        time: TimeInterval,
        spectrum: PlaybackAudioSpectrumSnapshot,
        saturation: Double,
        blackScrimAlpha: Double,
        motionIntensity: Double,
        pinchMix: Float,
        meshIndex: Int
    ) -> Shader {
        let uniforms = frameUniforms(
            time: time,
            spectrum: spectrum,
            saturation: saturation,
            motionIntensity: motionIntensity
        )
        // Cyanic ships as the KumoneCore SPM module, so the
        // stitchable function resolves through the module bundle
        // (MeloX, an app target, uses the default library). The
        // `appleMusicBackdropCombined` function name is unchanged.
        return ShaderLibrary.bundle(.module).appleMusicBackdropCombined(
            .float2(size),
            .image(artwork),
            .float4(uniforms.cos0, uniforms.sin0, uniforms.cos1, uniforms.sin1),
            .float2(uniforms.cos2, uniforms.sin2),
            .float4(
                uniforms.inverseAudioScale,
                uniforms.contrast,
                uniforms.effectiveSaturation,
                uniforms.warpMix
            ),
            .float4(
                Float(blackScrimAlpha),
                pinchMix,
                Float(meshIndex),
                uniforms.brightnessPulse
            )
        )
    }
}

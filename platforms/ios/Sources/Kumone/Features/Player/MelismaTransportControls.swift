import SwiftUI
import MelismaControls

/// MelismaControls 接入（2026-12-18 MelismaKit 全量接入）：
/// 物理弹簧播放控件——播放/暂停矢量形变、上一曲/下一曲
/// 三箭头接力，弹簧与形变由 Core Animation 渲染服务器
/// 执行。几何口径与现行传输三键逐项对齐（#103 基准）：
/// iOS 播放页三键间距 48、上一首/下一首框 48×52、
/// 播放框 56×56（与经典版 CompactTransportControls
/// 逐项一致）；字形舞台按现行字形量测换算（播放舞台
/// =经典播放字形 42、跳曲单箭头约占舞台 60% 故舞台
/// =经典跳曲字形 28÷0.6≈47）。
/// 触觉与弹簧参数跟随设置；减少动态效果由控件内部按
/// 系统环境降级（reduceMotionBehavior = .system）。
enum MelismaTransport {

    /// 由设置生成控件配置。tint 为字形色（播放页白、
    /// 迷你栏墨色、macOS 白圆钮内深色）。
    @MainActor
    static func configuration(
        settings: AppSettings,
        tint: Color,
        hitSize: CGFloat,
        playSymbolSize: CGFloat,
        skipSymbolSize: CGFloat,
        spacing: CGFloat = 16
    ) -> ControlConfiguration {
        configuration(
            haptics: settings.melismaControlHaptics,
            springDuration: settings.melismaControlSpringDuration,
            springBounce: settings.melismaControlSpringBounce,
            tint: tint,
            hitSize: hitSize,
            playSymbolSize: playSymbolSize,
            skipSymbolSize: skipSymbolSize,
            spacing: spacing
        )
    }

    static func configuration(
        haptics: MelismaControlHaptics,
        springDuration: Double,
        springBounce: Double,
        tint: Color,
        hitSize: CGFloat,
        playSymbolSize: CGFloat,
        skipSymbolSize: CGFloat,
        spacing: CGFloat = 16,
        playAccessibilityLabel: String? = nil,
        pauseAccessibilityLabel: String? = nil
    ) -> ControlConfiguration {
        var style = ControlStyle.standard
        style.tintColor = ControlColor(tint)
        style.hapticFeedback = hapticFeedback(for: haptics)
        let motion = ControlMotionConfiguration.tuned(
            playPause: ControlSpringParameters(
                duration: springDuration,
                bounce: springBounce
            ),
            skipRelease: ControlSpringParameters(
                duration: min(springDuration * 1.33, 2.0),
                bounce: springBounce
            ),
            skipRelay: ControlSpringParameters(
                duration: springDuration * 1.07,
                bounce: min(springBounce + 0.05, 0.6)
            )
        )
        return ControlConfiguration(
            metrics: ControlMetrics(
                hitSize: hitSize,
                playSymbolSize: playSymbolSize,
                skipSymbolSize: skipSymbolSize,
                spacing: spacing
            ),
            style: style,
            motion: motion,
            accessibilityLabels: ControlAccessibilityLabels(
                play: playAccessibilityLabel
                    ?? L10n.string("ui.common.play"),
                pause: pauseAccessibilityLabel
                    ?? L10n.string("ui.player.pause"),
                previous: L10n.string("ui.player.previous"),
                next: L10n.string("ui.player.next")
            )
        )
    }

    private static func hapticFeedback(
        for haptics: MelismaControlHaptics
    ) -> ControlHapticFeedback {
        switch haptics {
        case .automatic: .automatic
        case .none: .none
        case .light: .light
        case .medium: .medium
        case .selection: .selection
        }
    }
}

/// iOS 播放页传输三键（Melisma 版）：与现行
/// CompactTransportControls 同几何（间距 48、跳曲
/// 48×52、播放 56×56），FM 模式上一曲位保留垃圾桶
/// （Melisma 无此字形，沿用现行按钮）。
#if os(iOS)
struct MelismaTransportControls: View {
    private var player = PlayerService.shared
    @Environment(AppSettings.self) private var settings
    /// 任意键点按的交互回调（播放页重置控件收起计时）。
    /// 整页 simultaneous TapGesture 已移除：其识别器会
    /// cancel 掉 Melisma 按钮 UIView 的 touches，
    /// touchesEnded 永不送达、动作不提交。
    var onInteraction: (() -> Void)? = nil
    /// 三键间距，与经典版同口径（iPad 横屏照 AM 传 66）。
    var keySpacing: CGFloat = 48
    /// 播放字形舞台：默认 42；iPad 横屏照 AM 传 38。
    var playSymbolSize: CGFloat = 42
    /// 跳曲字形舞台：默认 47；iPad 横屏传 65 放大到
    /// AM 量测宽约 43。
    var melismaSkipStage: CGFloat = 47

    init(
        onInteraction: (() -> Void)? = nil,
        keySpacing: CGFloat = 48,
        playSymbolSize: CGFloat = 42,
        melismaSkipStage: CGFloat = 47
    ) {
        self.onInteraction = onInteraction
        self.keySpacing = keySpacing
        self.playSymbolSize = playSymbolSize
        self.melismaSkipStage = melismaSkipStage
    }

    var body: some View {
        HStack(spacing: keySpacing) {
            if player.isFMMode {
                Button {
                    onInteraction?()
                    PlayerService.shared.fmTrash()
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 28, weight: .semibold))
                        .frame(width: 48, height: 52)
                }
                .buttonStyle(.pressable)
                .accessibilityLabel("不喜欢")
            } else {
                SkipButton(
                    direction: .previous,
                    configuration: skipConfiguration
                ) {
                    onInteraction?()
                    PlayerService.shared.previous()
                }
                .frame(width: 48, height: 52)
            }

            PlayPauseButton(
                isPlaying: player.isPlaying,
                configuration: playConfiguration
            ) {
                onInteraction?()
                PlayerService.shared.togglePlayPause()
            }
            .frame(width: 56, height: 56)

            SkipButton(
                direction: .next,
                configuration: skipConfiguration
            ) {
                onInteraction?()
                PlayerService.shared.next()
            }
            .frame(width: 48, height: 52)
        }
        .frame(maxWidth: .infinity)
        .foregroundStyle(.white)
    }

    private var playConfiguration: ControlConfiguration {
        MelismaTransport.configuration(
            settings: settings,
            tint: .white,
            hitSize: 56,
            playSymbolSize: playSymbolSize,
            skipSymbolSize: melismaSkipStage,
            spacing: keySpacing
        )
    }

    private var skipConfiguration: ControlConfiguration {
        // 命中方框取外框长边 52（经典跳曲框 48×52，
        // 横向溢出 2pt 落入键间距内，字形舞台 47）。
        MelismaTransport.configuration(
            settings: settings,
            tint: .white,
            hitSize: 52,
            playSymbolSize: playSymbolSize,
            skipSymbolSize: melismaSkipStage,
            spacing: keySpacing
        )
    }
}
#endif

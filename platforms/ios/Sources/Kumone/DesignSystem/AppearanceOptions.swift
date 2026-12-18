import SwiftUI

/// UserDefaults keys for the appearance options in 设置 → 外观与界面.
enum AppAppearanceKeys {
    static let accent = "moumusic.accentColor"
    static let disableLiquid = "moumusic.disableLiquidGlass"
    static let floatingEffects = "moumusic.floatingEffects"
    static let customFont = "moumusic.customFontPostScriptName"
}

/// Accent colour presets. The default keeps the original Moumusic red.
enum AppAccent: String, CaseIterable, Identifiable {
    case red, orange, yellow, green, teal, blue, purple, pink

    var id: String { rawValue }

    static var current: AppAccent {
        AppAccent(rawValue: UserDefaults.standard.string(forKey: AppAppearanceKeys.accent) ?? "") ?? .red
    }

    var displayName: String {
        switch self {
        case .red: return "红色"
        case .orange: return "橙色"
        case .yellow: return "黄色"
        case .green: return "绿色"
        case .teal: return "青色"
        case .blue: return "蓝色"
        case .purple: return "紫色"
        case .pink: return "粉色"
        }
    }

    private var rgb: (Double, Double, Double) {
        switch self {
        case .red: return (0.925, 0.286, 0.286)
        case .orange: return (0.97, 0.55, 0.16)
        case .yellow: return (0.93, 0.72, 0.12)
        case .green: return (0.22, 0.72, 0.42)
        case .teal: return (0.15, 0.68, 0.72)
        case .blue: return (0.20, 0.52, 0.95)
        case .purple: return (0.58, 0.38, 0.90)
        case .pink: return (0.93, 0.35, 0.62)
        }
    }

    var color: Color { Color(red: rgb.0, green: rgb.1, blue: rgb.2) }
    var lightColor: Color {
        Color(red: min(1, rgb.0 + 0.05), green: min(1, rgb.1 + 0.07), blue: min(1, rgb.2 + 0.07))
    }
    var deepColor: Color { Color(red: rgb.0 * 0.85, green: rgb.1 * 0.57, blue: rgb.2 * 0.57) }
}

/// Soft translucent orbs drifting across the whole app ("全局漂浮特效").
struct FloatingEffectOverlay: View {
    private struct Orb: Identifiable {
        let id: Int
        let x: Double
        let y: Double
        let size: Double
        let speed: Double
        let phase: Double
    }

    private static func makeOrbs() -> [Orb] {
        var result: [Orb] = []
        for index in 0..<9 {
            let x: Double = Double((index * 37) % 100) / 100.0
            let y: Double = Double((index * 53) % 100) / 100.0
            let size: Double = 70.0 + Double((index * 29) % 90)
            let speed: Double = 0.10 + Double(index % 4) * 0.04
            let phase: Double = Double(index) * 0.9
            result.append(Orb(id: index, x: x, y: y, size: size, speed: speed, phase: phase))
        }
        return result
    }

    private let orbs: [Orb] = FloatingEffectOverlay.makeOrbs()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var thermalState =
        ProcessInfo.processInfo.thermalState

    var body: some View {
        // 退到后台 / 开启减弱动态时停止重绘：这层是全屏模糊圆，
        // 一直跑着是待机耗电的大头。发热治理 H09：光晕
        // 漂移速度仅 0.10–0.22 rad/s，15fps 与 30fps
        // 无感差别；serious 热状态再降 10fps。
        TimelineView(.animation(minimumInterval: thermalState == .serious
                                    || thermalState == .critical
                                    ? 1.0 / 10.0 : 1.0 / 15.0,
                                paused: scenePhase != .active || reduceMotion)) { timeline in
            let time = timeline.date.timeIntervalSinceReferenceDate
            GeometryReader { proxy in
                ForEach(orbs) { orb in
                    // 径向渐变替代实时模糊（Coda 借鉴 #4）：
                    // 时间线驱动的光晕不再逐帧滤波，
                    // 渐变衰减与半径 18 模糊视觉等效。
                    Circle()
                        .fill(RadialGradient(
                            colors: [Theme.accent.opacity(0.10), Theme.accent.opacity(0)],
                            center: .center,
                            startRadius: 0,
                            endRadius: orb.size * 0.72))
                        .frame(width: orb.size * 1.44, height: orb.size * 1.44)
                        .position(position(for: orb, in: proxy.size, time: time))
                }
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .onReceive(
            NotificationCenter.default.publisher(
                for: ProcessInfo.thermalStateDidChangeNotification
            )
        ) { _ in
            thermalState = ProcessInfo.processInfo.thermalState
        }
    }

    private func position(for orb: Orb, in size: CGSize, time: TimeInterval) -> CGPoint {
        let dx: Double = 0.06 * sin(time * orb.speed + orb.phase)
        let dy: Double = 0.08 * cos(time * orb.speed * 0.8 + orb.phase)
        return CGPoint(x: Double(size.width) * (orb.x + dx), y: Double(size.height) * (orb.y + dy))
    }
}

#if os(iOS)
import UIKit

/// Haptic feedback gated by the 触感反馈 setting (default on).
enum Haptics {
    private static let impact = UIImpactFeedbackGenerator(style: .light)
    private static let selection = UISelectionFeedbackGenerator()

    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: "moumusic.hapticsEnabled") as? Bool ?? true
    }

    /// 复用同一组 generator 并提前 prepare：每次点击都新建会让震动比动画晚一拍。
    static func tap() {
        guard isEnabled else { return }
        impact.prepare()
        impact.impactOccurred()
    }

    static func tick() {
        guard isEnabled else { return }
        selection.prepare()
        selection.selectionChanged()
    }

    /// 分段/选项切换的语义触觉（#138 G7）：与 tick 同源
    /// selection 生成器，分段控件层统一调用此名。
    /// 不得命名 selection()：与上方 selection 生成器属性
    /// 同名重声明（#138 构建失败根因）。
    static func selectionHaptic() {
        tick()
    }
}
#else
/// macOS 无触觉引擎：与 iOS 同 API 的空实现（#139
/// 批 1 复核补齐——跨平台代码直接调用 Haptics，
/// 缺桩则 macOS 切片必挂）。
enum Haptics {
    static var isEnabled: Bool { false }
    static func tap() {}
    static func tick() {}
    static func selectionHaptic() {}
}
#endif


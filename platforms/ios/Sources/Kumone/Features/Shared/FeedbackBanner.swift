import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// MARK: - 操作反馈条（#96 第四批）
//
// 全软件操作结果反馈统一走这里：屏幕上方液态玻璃胶囊条，
// 图标 + 15pt semibold 文字，深浅自适应（.primary 系）；
// 圆角半径 = 条高的 38%（用户定的 76% 口径：半径取半高
// 的 76%），条宽随内容伸缩（最小 120、上限屏宽-32），
// 条高随行数自适应（单行约 44、上下内边距 12），长文案
// 最多两行。上方 spring 滑入，停留 3 秒原路渐隐滑出；
// 新提示替换当前并重置计时，尺寸变化带动画不跳变；
// 点按立即关闭。成功轻触感、失败警告级触感。
// 队列四按钮的模式说明横幅是官方深色样式，独立不并入。

enum FeedbackKind {
    case success
    case failure
    case info

    var icon: String {
        switch self {
        case .success: "checkmark.circle.fill"
        case .failure: "exclamationmark.triangle.fill"
        case .info: "info.circle.fill"
        }
    }

    var iconColor: Color {
        switch self {
        case .success: .green
        case .failure: .orange
        case .info: .secondary
        }
    }
}

struct FeedbackItem: Identifiable, Equatable {
    let id = UUID()
    let message: String
    let kind: FeedbackKind
}

@MainActor
final class FeedbackCenter: ObservableObject {
    static let shared = FeedbackCenter()

    @Published private(set) var current: FeedbackItem?
    private var dismissTask: Task<Void, Never>?

    /// 设置页批量变更（如恢复默认设置）期间置真，抑制
    /// 逐项设置反馈；批量变更结束由调用方复位。
    /// onChange 在批量赋值后的视图更新中才触发，复位
    /// 后保留 0.35 秒宽限窗（截止时间制），确保同批
    /// 联动反馈仍被抑制、不覆盖批量结果文案。
    var settingFeedbackSuppressed = false {
        didSet {
            settingFeedbackSuppressionDeadline = settingFeedbackSuppressed
                ? Date().addingTimeInterval(5)
                : Date().addingTimeInterval(0.35)
        }
    }
    private var settingFeedbackSuppressionDeadline: Date = .distantPast

    /// 当前是否处于设置反馈抑制窗内（含复位宽限窗）。
    var isSettingFeedbackSuppressed: Bool {
        Date() < settingFeedbackSuppressionDeadline
    }

    /// 横幅在窗口坐标系中的 frame（iOS 反馈窗口命中
    /// 测试用）：横幅呈现时由 FeedbackBannerOverlay 经
    /// onGeometryChange 写入，无横幅时为 .zero。非
    /// @Published——几何逐帧变化只供 hitTest 读取，
    /// 不驱动视图重绘。
    var bannerFrame: CGRect = .zero

    /// 呈现一条反馈：替换当前条并重置 3 秒计时。
    func show(_ message: String, kind: FeedbackKind = .info) {
        current = FeedbackItem(message: message, kind: kind)
        playHaptic(kind)
        #if canImport(UIKit)
        // VoiceOver 不会自动播报独立窗口的横幅，显式播报。
        UIAccessibility.post(notification: .announcement, argument: message)
        #endif
        #if os(iOS)
        // iOS 反馈条挂独立窗口最上层（见
        // FeedbackWindowController），覆盖 sheet 与
        // 全屏呈现；macOS 仍由 MainWindow 根层
        // overlay 呈现，不建窗口。
        FeedbackWindowController.shared.present()
        #endif
        dismissTask?.cancel()
        dismissTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { return }
            self?.clearCurrent()
        }
    }

    func dismiss() {
        dismissTask?.cancel()
        dismissTask = nil
        clearCurrent()
    }

    /// 清除当前反馈：横幅滑出，命中 frame 归零，
    /// iOS 反馈窗口延迟隐藏等滑出动画走完。
    private func clearCurrent() {
        current = nil
        bannerFrame = .zero
        #if os(iOS)
        FeedbackWindowController.shared.scheduleHide()
        #endif
    }

    private func playHaptic(_ kind: FeedbackKind) {
        #if canImport(UIKit)
        switch kind {
        case .success:
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        case .failure:
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
        case .info:
            break
        }
        #endif
    }
}

private struct FeedbackHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 44
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

struct FeedbackGlassModifier: ViewModifier {
    let cornerRadius: CGFloat

    @ViewBuilder
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        #if os(iOS)
        if #available(iOS 26.0, *) {
            GlassEffectContainer {
                content.glassEffect(.regular, in: shape)
            }
        } else {
            content
                .background(.regularMaterial, in: shape)
                .overlay { shape.stroke(Color.primary.opacity(0.10), lineWidth: 1) }
        }
        #elseif os(macOS)
        if #available(macOS 26.0, *) {
            GlassEffectContainer {
                content.glassEffect(.regular, in: shape)
            }
        } else {
            content
                .background(.regularMaterial, in: shape)
                .overlay { shape.stroke(Color.primary.opacity(0.10), lineWidth: 1) }
        }
        #else
        content
            .background(.regularMaterial, in: shape)
            .overlay { shape.stroke(Color.primary.opacity(0.10), lineWidth: 1) }
        #endif
    }
}

extension View {
    /// 液态玻璃面（评论卡/输入条等复用）：iOS/macOS 26 原生
    /// glassEffect，旧系统回落 regularMaterial。
    func liquidGlassSurface(cornerRadius: CGFloat) -> some View {
        modifier(FeedbackGlassModifier(cornerRadius: cornerRadius))
    }

    /// 设置项变更反馈：值变化时以成功条提示（文案由
    /// 调用方按新值生成）；批量变更抑制期间跳过。
    /// 设置页各行挂此修饰符，恢复默认等批量写入前
    /// 置 FeedbackCenter.settingFeedbackSuppressed。
    func settingFeedback<V: Equatable>(of value: V, message: @escaping (V) -> String) -> some View {
        onChange(of: value) { newValue in
            guard !FeedbackCenter.shared.isSettingFeedbackSuppressed else { return }
            FeedbackCenter.shared.show(message(newValue), kind: .success)
        }
    }

    /// Bool 设置项便捷版：文案「<名称>已开启/已关闭」。
    func settingFeedback(of value: Bool, name: String) -> some View {
        settingFeedback(of: value) { newValue in
            newValue ? "\(name)已开启" : "\(name)已关闭"
        }
    }
}

struct FeedbackBannerView: View {
    let item: FeedbackItem
    @State private var height: CGFloat = 44

    private var cornerRadius: CGFloat { height * 0.38 }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: item.kind.icon)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(item.kind.iconColor)
            Text(item.message)
                .font(AppFont.font(size: 15, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(minWidth: 120, maxWidth: 408)
        .background(
            GeometryReader { proxy in
                Color.clear.preference(key: FeedbackHeightKey.self, value: proxy.size.height)
            }
        )
        .onPreferenceChange(FeedbackHeightKey.self) { height = $0 }
        .modifier(FeedbackGlassModifier(cornerRadius: cornerRadius))
        // 高度恒为内容高度：窗口级挂载时提案为全屏，
        // 玻璃容器不得把横幅撑满全屏高。
        .fixedSize(horizontal: false, vertical: true)
        .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
        .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .onTapGesture { FeedbackCenter.shared.dismiss() }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(verbatim: item.message))
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: item)
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: height)
    }
}

/// 反馈层：观察共享中心，上方滑入/滑出。iOS 挂在
/// FeedbackWindowController 的独立窗口内（全屏顶部
/// 对齐容器），macOS 挂 MainWindow 根层 overlay。
/// 横幅的窗口坐标 frame 经 onGeometryChange 写回
/// FeedbackCenter.bannerFrame，供 iOS 窗口 hitTest
/// 判定触摸穿透范围；无横幅时归零。
struct FeedbackBannerOverlay: View {
    @ObservedObject private var center = FeedbackCenter.shared

    var body: some View {
        Group {
            if let item = center.current {
                FeedbackBannerView(item: item)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .onGeometryChange(for: CGRect.self) { proxy in
                        proxy.frame(in: .global)
                    } action: { newFrame in
                        FeedbackCenter.shared.bannerFrame = newFrame
                    }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: center.current)
        .onChange(of: center.current) { newValue in
            if newValue == nil {
                FeedbackCenter.shared.bannerFrame = .zero
            }
        }
    }
}

#if os(iOS)
// MARK: - iOS 反馈窗口（窗口级最上层挂载）
//
// 反馈条改挂独立 UIWindow（windowLevel .alert + 1），
// 覆盖主窗口内一切呈现层（设置 sheet、搜索与播放页
// 全屏呈现、播放页内歌手页 cover），不再依赖各页面
// 自带 overlay 挂载。窗口全屏透明，hitTest 只放行
// 横幅 frame（外扩 6pt）内的触摸，其余整页穿透到
// 下层窗口；无横幅时窗口延迟隐藏，滑出动画期间
// current 已为 nil、触摸照样穿透。窗口只用
// isHidden 显隐、永不 makeKey，不抢键盘与第一响应者。

@MainActor
final class FeedbackWindowController {
    static let shared = FeedbackWindowController()

    private var window: FeedbackWindow?
    private var hideTask: Task<Void, Never>?

    private init() {}

    /// 呈现反馈窗口：取消待隐藏，按当前活跃 scene
    /// 懒建窗口并显示。无可用 scene 时静默跳过本次
    /// 呈现（反馈计时照常走，下次 show 再试）。
    func present() {
        hideTask?.cancel()
        hideTask = nil
        guard let scene = Self.activeWindowScene() else { return }
        ensureWindow(in: scene).isHidden = false
    }

    /// 延迟隐藏：等横幅滑出动画（spring 约 0.35 秒）
    /// 走完再藏窗口；期间新 show 经 present 取消。
    func scheduleHide() {
        hideTask?.cancel()
        hideTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 450_000_000)
            guard !Task.isCancelled else { return }
            self?.window?.isHidden = true
        }
    }

    private func ensureWindow(in scene: UIWindowScene) -> FeedbackWindow {
        if let window, let currentScene = window.windowScene, currentScene === scene {
            return window
        }
        // scene 变化时先藏旧窗口，避免旧 scene 上残留可见层。
        window?.isHidden = true
        let hosting = UIHostingController(rootView: FeedbackBannerOverlay())
        hosting.view.backgroundColor = .clear
        hosting.view.isOpaque = false
        let newWindow = FeedbackWindow(windowScene: scene)
        newWindow.frame = scene.coordinateSpace.bounds
        newWindow.windowLevel = .alert + 1
        newWindow.backgroundColor = .clear
        newWindow.isOpaque = false
        newWindow.rootViewController = hosting
        self.window = newWindow
        return newWindow
    }

    /// 当前前台活跃的 window scene；无活跃者取第一个
    /// window scene；一个都没有返回 nil。
    private static func activeWindowScene() -> UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
    }
}

/// 反馈窗口：横幅外触摸全部穿透下层窗口。
private final class FeedbackWindow: UIWindow {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        // UIKit 保证 hitTest 在主线程调用；assumeIsolated
        // 让 @MainActor 的 FeedbackCenter 访问在静态隔离
        // 检查下也成立（为将来 Swift 6 模式留路）。
        MainActor.assumeIsolated {
            guard FeedbackCenter.shared.current != nil else { return nil }
            let frame = FeedbackCenter.shared.bannerFrame
            guard !frame.isEmpty, frame.insetBy(dx: -6, dy: -6).contains(point) else { return nil }
            return super.hitTest(point, with: event)
        }
    }
}
#endif

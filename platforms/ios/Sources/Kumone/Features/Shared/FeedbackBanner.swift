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

    /// 呈现一条反馈：替换当前条并重置 3 秒计时。
    func show(_ message: String, kind: FeedbackKind = .info) {
        current = FeedbackItem(message: message, kind: kind)
        playHaptic(kind)
        dismissTask?.cancel()
        dismissTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { return }
            self?.current = nil
        }
    }

    func dismiss() {
        dismissTask?.cancel()
        dismissTask = nil
        current = nil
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
        .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
        .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .onTapGesture { FeedbackCenter.shared.dismiss() }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(item.message))
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: item)
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: height)
    }
}

/// 挂在各窗口顶部的反馈层：观察共享中心，上方滑入/滑出。
struct FeedbackBannerOverlay: View {
    @ObservedObject private var center = FeedbackCenter.shared

    var body: some View {
        Group {
            if let item = center.current {
                FeedbackBannerView(item: item)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: center.current)
    }
}

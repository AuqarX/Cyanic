#if os(iOS)
import SwiftUI

extension View {
    /// 底栏专用液态玻璃：iOS 26+ 用原生 `.glassEffect`；iOS 16–25 回落到材质。
    ///
    /// 跟 `Theme.compatGlass` 的区别：那套在壁纸开启时会把玻璃退化成全透明
    /// （`CompatGlassModifier.flatTint`），底栏在真机上就“不是玻璃”了；
    /// 液态玻璃本来就该折射身后的壁纸，所以底栏这里不跟那套逻辑。
    @ViewBuilder
    func liquidGlass(interactive: Bool = false, in shape: some Shape) -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(interactive ? .regular.interactive() : .regular, in: shape)
        } else {
            self.background(.regularMaterial, in: shape)
        }
    }
}

/// 悬浮底栏胶囊（四个 tab，图标 + 文字），复刻参考视频的形态：
/// 选中只变红，没有滑动选中药丸；点按切换 tab。
///
///   • 56pt 内容 + 4pt 内边 = 64pt 高，跟底栏行高一致；
///   • 原生液态玻璃胶囊 + 细边 + 阴影，深色背景上看得出是玻璃；
///   • 下沉态不再由这条 tab 栏负责：底栏收起时整条收掉，只留一颗当前 tab
///     圆形按钮（见 `EchoBottomDock`）。
struct GlassTabBar: View {
    struct Item: Identifiable {
        let tab: IOSTab
        let title: String
        let icon: String
        var id: IOSTab { tab }
    }

    let items: [Item]
    @Binding var selection: IOSTab
    var onReselect: (IOSTab) -> Void = { _ in }

    @Environment(\.colorScheme) private var colorScheme

    private let innerInset: CGFloat = 4
    private let contentHeight: CGFloat = 56
    private let iconSize: CGFloat = 23
    private let settle = Animation.spring(response: 0.35, dampingFraction: 0.82)

    var body: some View {
        HStack(spacing: 0) {
            ForEach(items) { item in
                Button {
                    if selection == item.tab {
                        onReselect(item.tab)
                    } else {
                        withAnimation(settle) { selection = item.tab }
                    }
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: item.icon)
                            .font(.system(size: iconSize, weight: .semibold))
                            .symbolVariant(.fill)
                        Text(verbatim: item.title)
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundStyle(selection == item.tab
                                     ? AnyShapeStyle(Theme.accent)
                                     : AnyShapeStyle(Color.primary.opacity(0.8)))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .buttonStyle(.plain)
            }
        }
        .frame(height: contentHeight)
        .padding(innerInset)
        .liquidGlass(in: Capsule())
        .overlay {
            Capsule().strokeBorder(.white.opacity(colorScheme == .dark ? 0.16 : 0.22),
                                   lineWidth: 0.5)
        }
        .clipShape(Capsule())
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.28 : 0.10), radius: 12, y: 4)
    }
}
#endif

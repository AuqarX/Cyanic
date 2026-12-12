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
/// 选中项图标文字变红，底下有一块带阴影的液态玻璃衬底（原生底栏
/// 的选中透镜）。点按切换 tab，整格都可点；手指在底栏上横滑时
/// 衬底连续跟随手指、微微放大浮起、玻璃高光跟着手指走，滑到哪个
/// tab 就实时切到哪个，松手后衬底用弹簧落定到该 tab 中央。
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

    /// 横滑时手指在底栏内容坐标里的 x；不在滑动时为 nil。
    @State private var dragX: CGFloat?
    @State private var isDragging = false

    private let innerInset: CGFloat = 4
    private let contentHeight: CGFloat = 56
    private let iconSize: CGFloat = 23
    private let settle = Animation.spring(response: 0.35, dampingFraction: 0.82)

    var body: some View {
        GeometryReader { geo in
            let count = max(items.count, 1)
            let cellW = geo.size.width / CGFloat(count)
            let selectedIndex = items.firstIndex { $0.tab == selection } ?? 0
            let restX = cellW * (CGFloat(selectedIndex) + 0.5)
            // 滑动时衬底中心跟随手指（夹在首尾两格中心之间，不滑出底栏）；
            // 静止时停在选中 tab 中央。
            let pillX = isDragging
                ? min(max(dragX ?? restX, cellW / 2), geo.size.width - cellW / 2)
                : restX

            ZStack(alignment: .leading) {
                // 衬底要能收到触摸，交互液态玻璃的高光/形变才跟得上
                // 手指；横滑期间微微放大浮起，松手落定恢复原尺寸。
                selectionPill
                    .frame(width: cellW - 8, height: contentHeight)
                    .scaleEffect(isDragging ? 1.08 : 1.0)
                    .position(x: pillX, y: geo.size.height / 2)

                HStack(spacing: 0) {
                    ForEach(items) { item in
                        itemLabel(item)
                    }
                }
                // 标签层不挡触摸：点按/横滑本来就由整条底栏的容器
                // 手势处理，触摸穿过去给衬底，交互玻璃才有响应；
                // 整格可点的灵敏度不变。
                .allowsHitTesting(false)
            }
            // 整条底栏一个手势管点按 + 横滑：点哪切哪（整格可点，
            // 灵敏度跟上一轮修好的一致），滑到哪切到哪。不能保留
            // Button 再叠拖动手势——松手时 Button 的点按还会触发，
            // 会把滑动切好的 tab 又切回去。
            .contentShape(Rectangle())
            .gesture(slideGesture(cellW: cellW, count: count))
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

    private func itemLabel(_ item: GlassTabBar.Item) -> some View {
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
        // 整格可点：不加的话只有图标和文字字形能点中，格子空白点不中。
        .contentShape(Rectangle())
        .accessibilityLabel(item.title)
        .accessibilityAddTraits(selection == item.tab ? [.isButton, .isSelected] : [.isButton])
        .accessibilityAction {
            if selection == item.tab {
                onReselect(item.tab)
            } else {
                withAnimation(settle) { selection = item.tab }
            }
        }
    }

    /// 选中项底下的胶囊衬底：浅 tint 填充打底保证静止时看得清是
    /// 选中态，上面是原生交互液态玻璃（iOS 26+ glassEffect，手指
    /// 按下横滑时高光折射跟着走；以下版本回落材质），细边 + 柔和
    /// 阴影保留，是原生底栏选中透镜的那块“阴影”。
    private var selectionPill: some View {
        Capsule(style: .continuous)
            .fill(colorScheme == .dark
                  ? Color.white.opacity(0.14)
                  : Color.black.opacity(0.06))
            .liquidGlass(interactive: true, in: Capsule(style: .continuous))
            .overlay {
                Capsule(style: .continuous)
                    .strokeBorder(.white.opacity(colorScheme == .dark ? 0.18 : 0.35),
                                  lineWidth: 0.5)
            }
            .shadow(color: .black.opacity(colorScheme == .dark ? 0.35 : 0.18),
                    radius: 8, y: 2)
    }

    private func index(for x: CGFloat, cellW: CGFloat, count: Int) -> Int {
        min(max(Int(x / cellW), 0), count - 1)
    }

    private func slideGesture(cellW: CGFloat, count: Int) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard !items.isEmpty else { return }
                if !isDragging {
                    // 先确认是横滑意图再“抬起”衬底（放大浮起），普通
                    // 点按走 onEnded 的滑动落定，不会瞬移到手指底下。
                    guard abs(value.translation.width) >= 8 else { return }
                    withAnimation(.spring(response: 0.22, dampingFraction: 0.86)) {
                        isDragging = true
                        dragX = value.location.x
                    }
                } else {
                    dragX = value.location.x
                }
                // 实时切换：衬底滑到哪个 tab，页面就切到哪个。
                let tab = items[index(for: value.location.x, cellW: cellW, count: count)].tab
                if tab != selection { selection = tab }
            }
            .onEnded { value in
                guard !items.isEmpty else { return }
                let tab = items[index(for: value.location.x, cellW: cellW, count: count)].tab
                if isDragging {
                    // 松手落定：衬底从手指位置弹簧滑回该 tab 中央。
                    withAnimation(settle) {
                        selection = tab
                        dragX = nil
                        isDragging = false
                    }
                } else if tab == selection {
                    onReselect(tab)
                } else {
                    withAnimation(settle) { selection = tab }
                }
            }
    }
}
#endif

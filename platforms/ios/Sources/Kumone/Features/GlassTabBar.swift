#if os(iOS)
import SwiftUI

/// 液态玻璃基底填充（数值抄 Beans Music 的 beansGlassFill）：
/// `.glassEffect` 配全透明内容时玻璃无内容可采样，会渲染成灰糊块；
/// 先垫一层半透明基底色，.clear 玻璃才有折射和高光的依托，
/// 静止时元素也看得清。动态色跟随系统深浅色，不依赖环境值。
private enum LiquidGlassBase {
    static let fill = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(white: 0.07, alpha: 0.55)
            : UIColor(white: 0.96, alpha: 0.55)
    })
}

extension View {
    /// 底栏专用液态玻璃，材质配方抄 Beans Music 的 BeansGlass：
    /// 半透明基底填充打底 + GlassEffectContainer 包裹的 .clear 玻璃
    /// （interactive 时是 .clear.interactive()，按压/横滑时高光
    /// 折射跟着手指走）；iOS 16–25 回落到材质。每个元素独立一个
    /// container（Beans 也是这么做的），相邻元素静止时不融合粘连。
    ///
    /// 跟 `Theme.compatGlass` 的区别：那套在壁纸开启时会把玻璃退化成全透明
    /// （`CompatGlassModifier.flatTint`），底栏在真机上就“不是玻璃”了；
    /// 液态玻璃本来就该折射身后的壁纸，所以底栏这里不跟那套逻辑。
    @ViewBuilder
    func liquidGlass(interactive: Bool = false, in shape: some Shape) -> some View {
        if #available(iOS 26.0, *) {
            GlassEffectContainer {
                self
                    .background { shape.fill(LiquidGlassBase.fill) }
                    .glassEffect(interactive ? .clear.interactive() : .clear, in: shape)
            }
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
///   • 收缩时同一容器连续缩成当前 tab 的圆形按钮（见 collapseProgress）。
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
    /// 收缩形变进度：0 是展开的四 tab 胶囊，1 是左侧圆按钮。
    /// 父级按这个进度插值本视图的 frame（宽 312→60、高 64→60），
    /// 这里负责内部：四个标签的中心连续聚拢到容器中央，非选中
    /// 标签在容器内部缩小淡出，选中图标全程可见、最后停在圆心；
    /// 选中衬底随之收成圆并在末段让位给容器自身的玻璃。
    var collapseProgress: CGFloat = 0
    /// 展开态胶囊宽度（父级算好的上限宽），标签展开位置按它排，
    /// 形变中容器变窄时标签位置才有稳定的出发点。
    var expandedWidth: CGFloat = 312

    @Environment(\.colorScheme) private var colorScheme

    /// 横滑时手指在底栏内容坐标里的 x；不在滑动时为 nil。
    @State private var dragX: CGFloat?
    @State private var isDragging = false

    private let innerInset: CGFloat = 4
    private let settle = Animation.spring(response: 0.35, dampingFraction: 0.82)

    private var progress: CGFloat { min(max(collapseProgress, 0), 1) }
    private var contentHeight: CGFloat { 56 - 4 * progress }
    private var iconSize: CGFloat { 23 - progress }

    private func smoothstep(_ from: CGFloat, _ to: CGFloat, _ value: CGFloat) -> CGFloat {
        let t = min(max((value - from) / max(to - from, 0.001), 0), 1)
        return t * t * (3 - 2 * t)
    }

    var body: some View {
        GeometryReader { geo in
            let count = max(items.count, 1)
            // 标签的展开格宽按展开态宽度算，不随容器变窄而挤压变形。
            let cellW = max(expandedWidth - innerInset * 2, 0) / CGFloat(count)
            let selectedIndex = items.firstIndex { $0.tab == selection } ?? 0
            let expandedRestX = cellW * (CGFloat(selectedIndex) + 0.5)
            // 衬底中心：展开时在选中格中央，收缩时连续滑到容器圆心；
            // 横滑切 tab 时跟随手指（只在接近展开态时，父级那时才
            // 放行本视图的触摸）。
            let restX = expandedRestX + (geo.size.width / 2 - expandedRestX) * progress
            let pillX = isDragging
                ? min(max(dragX ?? restX, cellW / 2), max(geo.size.width, cellW) - cellW / 2)
                : restX
            let pillWidth = (cellW - 8) + (52 - (cellW - 8)) * progress

            ZStack(alignment: .leading) {
                // 衬底要能收到触摸，交互液态玻璃的高光/形变才跟得上
                // 手指；横滑期间微微放大浮起（原生透镜的幅度，别放
                // 太大像缩放），松手落定恢复原尺寸。收缩末段衬底
                // 淡出，圆按钮只剩容器玻璃 + 选中图标，不叠两层。
                selectionPill
                    .frame(width: pillWidth, height: contentHeight)
                    .scaleEffect(isDragging ? 1.05 : 1.0)
                    .opacity(1 - smoothstep(0.45, 0.9, progress))
                    .position(x: pillX, y: geo.size.height / 2)

                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    let expandedX = cellW * (CGFloat(index) + 0.5)
                    let centerX = expandedX + (geo.size.width / 2 - expandedX) * progress
                    itemLabel(item)
                        .frame(width: cellW, height: contentHeight)
                        // 文字淡出后图标要落在圆心：标签整体下移半个
                        // 文字行高，图标从“图标+文字”的上半部滑到中央。
                        .offset(y: 7 * progress)
                        .position(x: centerX, y: geo.size.height / 2)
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
        let isSelected = selection == item.tab
        return VStack(spacing: 3) {
            Image(systemName: item.icon)
                .font(.system(size: iconSize, weight: .semibold))
                .symbolVariant(.fill)
            Text(verbatim: item.title)
                .font(.system(size: 10, weight: .semibold))
                // 文字在收缩前段淡出，图标留到最后。
                .opacity(1 - smoothstep(0, 0.55, progress))
        }
        .foregroundStyle(isSelected
                         ? AnyShapeStyle(Theme.accent)
                         : AnyShapeStyle(Color.primary.opacity(0.8)))
        // 非选中标签在容器内部缩小淡出；选中图标全程不透明。
        .opacity(isSelected ? 1 : 1 - smoothstep(0.15, 0.7, progress))
        .scaleEffect(isSelected ? 1 : 1 - 0.18 * progress)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // 整格可点：不加的话只有图标和文字字形能点中，格子空白点不中。
        .contentShape(Rectangle())
        .accessibilityLabel(item.title)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
        .accessibilityAction {
            if isSelected {
                onReselect(item.tab)
            } else {
                withAnimation(settle) { selection = item.tab }
            }
        }
    }

    /// 选中项底下的胶囊衬底：浅 tint 填充保证静止时看得清是选中态，
    /// 材质走 liquidGlass 的 Beans 配方（基底填充 + container 包裹
    /// 的 .clear 交互玻璃，手指按下横滑时高光折射跟着走透镜感
    /// 明显；iOS 26 以下回落材质），细边 + 柔和阴影保留，是原生
    /// 底栏选中透镜的那块“阴影”。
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

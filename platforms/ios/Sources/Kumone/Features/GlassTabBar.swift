#if os(iOS)
import SwiftUI

extension View {
    /// 底栏专用液态玻璃：iOS 26 用原生 `.regular` 玻璃材质
    /// （interactive 时按压/横滑高光折射跟着手指走），边缘
    /// 高光与折射全交给系统渲染，不垫自绘基底填充——上一版
    /// 垫半透明白基底 + .clear 玻璃，浅色模式下发奶白发糊，
    /// 就是“廉价感”的来源。每个元素独立一个
    /// GlassEffectContainer，相邻元素静止时不融合粘连。
    /// iOS 16–25 回落到材质。
    ///
    /// 跟 `Theme.compatGlass` 的区别：那套在壁纸开启时会把玻璃退化成全透明
    /// （`CompatGlassModifier.flatTint`），底栏在真机上就“不是玻璃”了；
    /// 液态玻璃本来就该折射身后的壁纸，所以底栏这里不跟那套逻辑。
    @ViewBuilder
    func liquidGlass(interactive: Bool = false, in shape: some Shape) -> some View {
        if #available(iOS 26.0, *) {
            GlassEffectContainer {
                self.glassEffect(interactive ? .regular.interactive() : .regular, in: shape)
            }
        } else {
            self.background(.regularMaterial, in: shape)
        }
    }
}

/// 悬浮底栏胶囊（四个 tab，图标 + 文字），复刻 Apple Music
/// 的底栏：选中项底下是一块内嵌的阴影胶囊（沉在玻璃内部、
/// 图标文字在它上面），不凸起、不浮起。点按切换 tab 时
/// 阴影胶囊平滑滑到新 tab 落定（无放大、无过冲弹跳）；
/// 长按横滑时胶囊跟随手指，滑到哪个 tab 就实时切到哪个
/// （跨格轻震动），松手平滑落定。整格都可点。
///
///   • 56pt 内容 + 4pt 内边 = 64pt 高，跟底栏行高一致；
///   • 原生 .regular 液态玻璃容器 + 阴影，边缘高光交给系统；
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
    /// 形变时代表当前页面的 tab：搜索态 selection 是 .search（不在
    /// items 里），圆按钮要显示打开搜索前的那个 tab 图标，靠这个
    /// 传进来；平时与 selection 相同。
    var focusTab: IOSTab? = nil
    var onReselect: (IOSTab) -> Void = { _ in }
    /// 收缩形变进度：0 是展开的四 tab 胶囊，1 是左侧圆按钮。
    /// 父级按这个进度插值本视图的 frame（宽→52、
    /// 高 64→52，下沉与搜索同为 52），这里负责内部：
    /// 四个标签的中心连续聚拢到容器中央，非代表标签在容器
    /// 内部缩小淡出，代表图标全程可见、最后停在圆心；
    /// 选中衬底随之收成圆并在末段淡出，圆按钮只剩玻璃 + 图标。
    var collapseProgress: CGFloat = 0
    /// 展开态胶囊宽度（父级算好的上限宽），标签展开位置按它排，
    /// 形变中容器变窄时标签位置才有稳定的出发点。
    var expandedWidth: CGFloat = 348
    /// 父级当前给本容器的高度。内部内容高始终是它减去上下
    /// 内边距，下沉与搜索圆按钮同为 52pt，都严丝合缝。
    var containerHeight: CGFloat = 64
    /// 形变完成时代表图标的尺寸：下沉与搜索圆按钮同为
    /// 18pt，由父级按两种进度算好传进来。
    var collapsedIconSize: CGFloat = 20

    @Environment(\.colorScheme) private var colorScheme

    /// 横滑时手指在底栏内容坐标里的 x；不在滑动时为 nil。
    @State private var dragX: CGFloat?
    @State private var isDragging = false

    private let innerInset: CGFloat = 4
    /// 选中衬底的行进弹簧：临界阻尼、无过冲——点按切换时
    /// 衬底平滑滑到新 tab 落定，松手落定同理，全程不弹。
    private let slideSpring = Animation.spring(response: 0.38, dampingFraction: 1.0)
    /// 收缩/搜索形变弹簧：与底栏收缩、搜索展开共用同一条
    /// 曲线，三处形变同步顺滑（略欠阻尼、时长够，不闪跳）。
    private let morphSpring = Animation.spring(response: 0.45, dampingFraction: 0.9)

    private var progress: CGFloat { min(max(collapseProgress, 0), 1) }
    private var contentHeight: CGFloat {
        max(containerHeight - innerInset * 2, 0)
    }

    var body: some View {
        GeometryReader { geo in
            let count = max(items.count, 1)
            // 标签的展开格宽按展开态宽度算，不随容器变窄而挤压变形。
            let cellW = max(expandedWidth - innerInset * 2, 0) / CGFloat(count)
            // 衬底出发点和形变后留下的图标都认代表 tab：搜索态
            // selection 是 .search，代表 tab 是打开搜索前的页面。
            let focusIndex = items.firstIndex { $0.tab == (focusTab ?? selection) }
                ?? items.firstIndex { $0.tab == selection } ?? 0
            let expandedRestX = cellW * (CGFloat(focusIndex) + 0.5)
            // 衬底中心：展开时在代表格中央，收缩时连续滑到容器圆心；
            // 横滑切 tab 时跟随手指（只在接近展开态时，父级那时才
            // 放行本视图的触摸）。
            let restX = expandedRestX + (geo.size.width / 2 - expandedRestX) * progress
            // 衬底目标中心：横滑时是手指位置，平时是代表格中央
            // （收缩时连续滑到容器圆心）。舞台以可插值的动画值
            // 渲染实际中心，点按切换时平滑滑过去。
            let dragCenter = min(max(dragX ?? restX, cellW / 2), max(geo.size.width, cellW) - cellW / 2)
            let targetCenter = isDragging ? dragCenter : restX

            TabBarStage(
                items: items,
                selection: selection,
                focusTab: focusTab,
                focusIndex: focusIndex,
                cellW: cellW,
                barWidth: geo.size.width,
                barHeight: geo.size.height,
                contentHeight: contentHeight,
                containerHeight: containerHeight,
                collapsedIconSize: collapsedIconSize,
                progress: progress,
                isDragging: isDragging,
                targetX: targetCenter,
                centerX: targetCenter,
                onAccessibilitySelect: { tab in
                    if tab == selection {
                        onReselect(tab)
                    } else {
                        withAnimation(slideSpring) { selection = tab }
                    }
                }
            )
            .frame(width: geo.size.width, height: geo.size.height)
            // 点按切换/松手落定：衬底中心平滑滑向目标 tab
            // （临界阻尼、无过冲）；收缩/搜索形变期间衬底中心
            // 与形变进度一起走形变弹簧逐帧插值（进度是舞台的
            // animatableData 之一），标签聚拢、衬底收圆全程
            // 跟随，不先跳终点；横滑跟手直跟，不叠加弹簧。
            .animation(isDragging ? nil : (progress > 0.02 ? morphSpring : slideSpring),
                       value: targetCenter)
            .animation(isDragging ? nil : morphSpring, value: progress)
            // 整条底栏一个手势管点按 + 横滑：点哪切哪（整格可点，
            // 灵敏度跟上一轮修好的一致），滑到哪切到哪。不能保留
            // Button 再叠拖动手势——松手时 Button 的点按还会触发，
            // 会把滑动切好的 tab 又切回去。
            .contentShape(Rectangle())
            .gesture(slideGesture(cellW: cellW, count: count))
            // 收缩/搜索形变接管触摸后，手势可能被取消而没有
            // onEnded；形变一开始就复位，避免滑动状态卡住。
            .onChange(of: progress) { newProgress in
                if newProgress > 0.05 {
                    isDragging = false
                    dragX = nil
                }
            }
            .onDisappear {
                isDragging = false
                dragX = nil
            }
        }
        .frame(height: contentHeight)
        .padding(innerInset)
        .liquidGlass(in: Capsule())
        // iOS 26 原生玻璃自带边缘高光，不再叠自绘描边（描边
        // 是上一版“廉价感”的一部分）；旧系统材质留一圈细边
        // 分清边界。
        .overlay {
            if #unavailable(iOS 26.0) {
                Capsule().strokeBorder(.white.opacity(colorScheme == .dark ? 0.16 : 0.22),
                                       lineWidth: 0.5)
            }
        }
        // 衬底完全收在胶囊边界内（内嵌阴影胶囊），不溢出；
        // 阴影随收缩收敛并按容器高度等比收放：52pt 圆按钮与
        // 同尺寸搜索元素一致，不显得更大更浮。
        .shadow(color: .black.opacity(colorScheme == .dark
                                      ? 0.28 - 0.18 * progress : 0.10),
                radius: (12 - 4 * progress) * min(containerHeight / 60, 1),
                y: (4 - progress) * min(containerHeight / 60, 1))
    }

    private func index(for x: CGFloat, cellW: CGFloat, count: Int) -> Int {
        min(max(Int(x / cellW), 0), count - 1)
    }

    private func slideGesture(cellW: CGFloat, count: Int) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard !items.isEmpty else { return }
                if !isDragging {
                    // 先确认是横滑意图再让衬底跟手，普通点按走
                    // onEnded 的滑动落定，不会瞬移到手指底下。
                    guard abs(value.translation.width) >= 8 else { return }
                    isDragging = true
                }
                dragX = value.location.x
                // 实时切换：衬底滑到哪个 tab，页面就切到哪个，
                // 跨格时给一记轻震动，和系统底栏的滑动反馈一致。
                let tab = items[index(for: value.location.x, cellW: cellW, count: count)].tab
                if tab != selection {
                    Haptics.tap()
                    selection = tab
                }
            }
            .onEnded { value in
                guard !items.isEmpty else { return }
                let tab = items[index(for: value.location.x, cellW: cellW, count: count)].tab
                if isDragging {
                    // 松手落定：衬底平滑滑回该 tab 中央，无弹跳。
                    withAnimation(slideSpring) {
                        selection = tab
                        dragX = nil
                        isDragging = false
                    }
                } else if tab == selection {
                    onReselect(tab)
                } else {
                    withAnimation(slideSpring) {
                        selection = tab
                    }
                }
            }
    }
}

/// 底栏内容舞台：衬底中心是可插值的动画值。点按切换时中心
/// 平滑滑向目标 tab（临界阻尼、无过冲），图标选中色随衬底
/// 实际位置同步过渡；横滑时中心直跟手指，收缩时直跟收缩
/// 进度（父级在那两种情况下关掉舞台动画）。衬底是沉在
/// tab 下方的内嵌阴影胶囊，完全收在底栏边界内。
private struct TabBarStage: View, Animatable {
    let items: [GlassTabBar.Item]
    let selection: IOSTab
    let focusTab: IOSTab?
    let focusIndex: Int
    let cellW: CGFloat
    let barWidth: CGFloat
    let barHeight: CGFloat
    let contentHeight: CGFloat
    let containerHeight: CGFloat
    let collapsedIconSize: CGFloat
    /// 收缩形变进度 0...1，可插值的动画值：形变时与衬底
    /// 中心一起逐帧插值，标签聚拢/淡出/衬底收圆全程跟随
    /// 同一条弹簧，不会先跳到终点再补动画（那是闪跳的病因）。
    var progress: CGFloat
    let isDragging: Bool
    /// 衬底最终要落定的中心（目标 tab 格心或横滑中的手指位）。
    let targetX: CGFloat
    /// 衬底当前渲染中心，动画插值驱动。
    var centerX: CGFloat
    let onAccessibilitySelect: (IOSTab) -> Void

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(centerX, progress) }
        set {
            centerX = newValue.first
            progress = newValue.second
        }
    }

    /// 展开 23pt，缩成圆按钮时按父级给的目标尺寸收（18pt）。
    private var iconSize: CGFloat {
        23 + (collapsedIconSize - 23) * progress
    }

    /// 衬底宽度随形变进度收成圆：展开时格宽减 8，收起时
    /// 等于内容高（正圆）。
    private var pillWidth: CGFloat {
        let target = max(containerHeight - 8, 0)
        return (cellW - 8) + (target - (cellW - 8)) * progress
    }

    @Environment(\.colorScheme) private var colorScheme

    /// 衬底正在行进（点按滑动/松手落定途中）或手指横滑时，
    /// 选中色按衬底实际位置连续过渡；静止时认代表 tab。
    private var live: Bool {
        isDragging || abs(centerX - targetX) > 0.5
    }

    private func smoothstep(_ from: CGFloat, _ to: CGFloat, _ value: CGFloat) -> CGFloat {
        let t = min(max((value - from) / max(to - from, 0.001), 0), 1)
        return t * t * (3 - 2 * t)
    }

    var body: some View {
        ZStack(alignment: .leading) {
            selectionLayer

            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                let expandedX = cellW * (CGFloat(index) + 0.5)
                let itemCenterX = expandedX + (barWidth / 2 - expandedX) * progress
                let coverage = live
                    ? min(max(1 - abs(centerX - itemCenterX) / max(cellW, 1), 0), 1)
                    : (index == focusIndex ? 1 : 0)
                itemLabel(item, coverage: coverage)
                    .frame(width: cellW, height: contentHeight)
                    // 文字淡出后图标要落在圆心：标签整体下移半个
                    // 文字行高，图标从“图标+文字”的上半部滑到中央。
                    .offset(y: 7 * progress)
                    .position(x: itemCenterX, y: barHeight / 2)
            }
            // 标签层不挡触摸：点按/横滑由整条底栏的容器手势
            // 处理，整格可点的灵敏度不变。
            .allowsHitTesting(false)
        }
    }

    /// 选中衬底层：Apple Music 式的内嵌阴影胶囊——一块比
    /// 底栏玻璃略暗的胶囊沉在 tab 下方，图标文字在它上面，
    /// 完全收在底栏边界内，不凸起、不浮起、不溢出。静止、
    /// 点按滑动、长按横滑全程同一块阴影胶囊：横滑时跟随
    /// 手指移动，点按时平滑滑到新 tab 落定；不放大、不
    /// 拉伸、不弹跳。收缩形变末段随进度淡出，圆按钮只剩
    /// 玻璃 + 图标。
    private var selectionLayer: some View {
        let fade = 1 - smoothstep(0.45, 0.9, progress)
        return selectionPill
            .frame(width: pillWidth, height: contentHeight)
            .opacity(fade)
            .position(x: centerX, y: barHeight / 2)
            .allowsHitTesting(false)
    }

    /// 内嵌阴影胶囊：底栏玻璃内部一块压暗的胶囊，顶部留一
    /// 线高光、底部一层柔和内影，读作「沉下去的阴影」而不是
    /// 浮起的玻璃块。深色模式压得更深（和 Apple Music 深色
    /// 底栏一致），浅色模式一层浅灰。
    private var selectionPill: some View {
        Capsule(style: .continuous)
            .fill(colorScheme == .dark
                  ? Color.black.opacity(0.38)
                  : Color.black.opacity(0.07))
            .overlay {
                Capsule(style: .continuous)
                    .strokeBorder(colorScheme == .dark
                                  ? Color.white.opacity(0.07)
                                  : Color.white.opacity(0.55),
                                  lineWidth: 0.5)
            }
            .shadow(color: .black.opacity(colorScheme == .dark ? 0.22 : 0.06),
                    radius: 3, y: 1)
    }

    private func itemLabel(_ item: GlassTabBar.Item, coverage: CGFloat) -> some View {
        let isSelected = selection == item.tab
        // 代表 tab（搜索态是打开搜索前的页面）图标全程保留，
        // 其余标签在容器内部缩小淡出。
        let isFocus = item.tab == (focusTab ?? selection)
        // 图标尺寸全程不变：选中态只变颜色，不放大、不弹跳。
        return ZStack {
            labelContent(item, style: AnyShapeStyle(Color.primary.opacity(0.85)))
            labelContent(item, style: AnyShapeStyle(Theme.accent))
                .opacity(coverage)
        }
        .opacity(isFocus ? 1 : 1 - smoothstep(0.15, 0.7, progress))
        .scaleEffect(isFocus ? 1 : 1 - 0.18 * progress)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // 整格可点：不加的话只有图标和文字字形能点中，格子空白点不中。
        .contentShape(Rectangle())
        .accessibilityLabel(item.title)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
        .accessibilityAction { onAccessibilitySelect(item.tab) }
    }

    private func labelContent(_ item: GlassTabBar.Item, style: AnyShapeStyle) -> some View {
        VStack(spacing: 3) {
            Image(systemName: item.icon)
                .font(.system(size: iconSize, weight: .semibold))
                .symbolVariant(.fill)
            Text(verbatim: item.title)
                .font(.system(size: 10, weight: .semibold))
                // 文字在收缩前段淡出，图标留到最后。
                .opacity(1 - smoothstep(0, 0.55, progress))
        }
        .foregroundStyle(style)
    }
}
#endif

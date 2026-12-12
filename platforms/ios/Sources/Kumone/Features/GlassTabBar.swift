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
/// 选中项图标文字变红，静止时底下有一块阴影型衬底（柔和压暗的
/// 胶囊，低调衬在选中 tab 下面，不浮起、不发亮）。点按切换 tab，
/// 整格都可点；手指按住横滑时，衬底切换成无基底、无 tint 的
/// 清透玻璃透镜，连续跟随手指，滑到哪个 tab 就实时切到哪个；
/// 松手后透镜收回成阴影型衬底，弹簧落定到该 tab 中央。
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
    /// 手指是否正按在底栏上：静止阴影衬底与清透透镜的切换开关。
    @State private var isPressing = false
    /// 透镜只在触摸及松手收回期间挂载，避免静止和页面滚动时
    /// 多一层玻璃参与渲染；收回动画结束后卸载。
    @State private var lensMounted = false

    private let innerInset: CGFloat = 4
    private let settle = Animation.spring(response: 0.35, dampingFraction: 0.82)
    private let lensAnimation = Animation.spring(response: 0.22, dampingFraction: 0.84)

    private var progress: CGFloat { min(max(collapseProgress, 0), 1) }
    private var contentHeight: CGFloat {
        max(containerHeight - innerInset * 2, 0)
    }
    /// 展开 23pt，缩成圆按钮时按父级给的目标尺寸收：
    /// 下沉与搜索同为 18pt。
    private var iconSize: CGFloat {
        23 + (collapsedIconSize - 23) * progress
    }

    private func smoothstep(_ from: CGFloat, _ to: CGFloat, _ value: CGFloat) -> CGFloat {
        let t = min(max((value - from) / max(to - from, 0.001), 0), 1)
        return t * t * (3 - 2 * t)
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
            let pillX = isDragging
                ? min(max(dragX ?? restX, cellW / 2), max(geo.size.width, cellW) - cellW / 2)
                : restX
            let pillTargetWidth = max(containerHeight - innerInset * 2, 0)
            let pillWidth = (cellW - 8) + (pillTargetWidth - (cellW - 8)) * progress

            ZStack(alignment: .leading) {
                // 静止阴影型衬底：不浮起、不放大；按住时快速
                // 让位给清透透镜，松手再随落定弹簧回来。收缩
                // 末段淡出，圆按钮只剩容器玻璃 + 代表图标。
                selectionPill
                    .frame(width: pillWidth, height: contentHeight)
                    .opacity((1 - smoothstep(0.45, 0.9, progress))
                             * (isPressing ? 0 : 1))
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
                // 标签层不挡触摸：点按/横滑由整条底栏的容器手势
                // 处理，整格可点的灵敏度不变。
                .allowsHitTesting(false)

                // 按住/横滑时的清透玻璃透镜：盖在标签上方折射
                // 图标与文字，宽约格子的 1.10 倍、高约内容区
                // 1.20 倍，上下微微溢出底栏胶囊；无基底填充、
                // 无 tint，只靠玻璃边缘折射和高光。只在触摸
                // 与松手收回期间挂载，滚动不参与渲染。
                if lensMounted {
                    selectionLens
                        .frame(width: pillWidth * 1.10,
                               height: contentHeight * 1.20)
                        .scaleEffect(isPressing ? 1 : 0.94)
                        .opacity((1 - smoothstep(0.45, 0.9, progress))
                                 * (isPressing ? 1 : 0))
                        .position(x: pillX, y: geo.size.height / 2)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
            // 整条底栏一个手势管点按 + 横滑：点哪切哪（整格可点，
            // 灵敏度跟上一轮修好的一致），滑到哪切到哪。不能保留
            // Button 再叠拖动手势——松手时 Button 的点按还会触发，
            // 会把滑动切好的 tab 又切回去。
            .contentShape(Rectangle())
            .gesture(slideGesture(cellW: cellW, count: count))
            // 收缩/搜索形变接管触摸后，手势可能被取消而没有
            // onEnded；形变一开始就复位，避免透镜状态卡住。
            .onChange(of: progress) { newProgress in
                if newProgress > 0.05 {
                    isPressing = false
                    isDragging = false
                    dragX = nil
                    lensMounted = false
                }
            }
            .onDisappear {
                isPressing = false
                isDragging = false
                dragX = nil
                lensMounted = false
            }
        }
        .frame(height: contentHeight)
        .padding(innerInset)
        .liquidGlass(in: Capsule())
        .overlay {
            Capsule().strokeBorder(.white.opacity(colorScheme == .dark ? 0.16 : 0.22),
                                   lineWidth: 0.5)
        }
        // 不裁剪到胶囊：按住横滑时透镜要上下微微溢出底栏边界，
        // 和系统底栏一致；静止内容本身都在胶囊范围内。
        // 阴影随收缩收敛并按容器高度等比收放：52pt 圆按钮与
        // 同尺寸搜索元素一致，不显得更大更浮。
        .shadow(color: .black.opacity(colorScheme == .dark
                                      ? 0.28 - 0.18 * progress : 0.10),
                radius: (12 - 4 * progress) * min(containerHeight / 60, 1),
                y: (4 - progress) * min(containerHeight / 60, 1))
    }

    private func itemLabel(_ item: GlassTabBar.Item) -> some View {
        let isSelected = selection == item.tab
        // 代表 tab（搜索态是打开搜索前的页面）图标全程保留并变红，
        // 其余标签在容器内部缩小淡出。
        let isFocus = item.tab == (focusTab ?? selection)
        return VStack(spacing: 3) {
            Image(systemName: item.icon)
                .font(.system(size: iconSize, weight: .semibold))
                .symbolVariant(.fill)
            Text(verbatim: item.title)
                .font(.system(size: 10, weight: .semibold))
                // 文字在收缩前段淡出，图标留到最后。
                .opacity(1 - smoothstep(0, 0.55, progress))
        }
        .foregroundStyle(isFocus
                         ? AnyShapeStyle(Theme.accent)
                         : AnyShapeStyle(Color.primary.opacity(0.8)))
        .opacity(isFocus ? 1 : 1 - smoothstep(0.15, 0.7, progress))
        .scaleEffect(isFocus ? 1 : 1 - 0.18 * progress)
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

    /// 静止时选中项底下的阴影型衬底：比底栏玻璃略压暗的柔和
    /// 胶囊，像一块沉下去的阴影衬在选中 tab 下面——不发亮、
    /// 不浮起、没有玻璃透镜高光。选中态靠红色图标/文字 +
    /// 这块阴影区分。按住时它淡出，换成下面的清透透镜。
    private var selectionPill: some View {
        Capsule(style: .continuous)
            .fill(colorScheme == .dark
                  ? Color.black.opacity(0.22)
                  : Color.black.opacity(0.055))
            .overlay {
                Capsule(style: .continuous)
                    .strokeBorder(colorScheme == .dark
                                  ? Color.white.opacity(0.06)
                                  : Color.white.opacity(0.65),
                                  lineWidth: 0.5)
            }
            .shadow(color: .black.opacity(colorScheme == .dark ? 0.28 : 0.10),
                    radius: 5, y: 2)
    }

    /// 按住/横滑时的清透玻璃透镜，复刻系统底栏：完全透明、
    /// 能看透到底下图标和页面内容，边缘靠玻璃本身的折射与
    /// 色散高光显形。关键是不垫 LiquidGlassBase 基底、也不加
    /// tint——上一版亮透镜发亮发糊正是垫了基底和浅色填充。
    /// iOS 26 以下没有液态玻璃，退化为近乎透明的细边胶囊，
    /// 只保留形态切换，不冒充折射。
    @ViewBuilder
    private var selectionLens: some View {
        if #available(iOS 26.0, *) {
            GlassEffectContainer {
                Capsule(style: .continuous)
                    .fill(Color.clear)
                    .glassEffect(.clear.interactive(),
                                 in: Capsule(style: .continuous))
            }
        } else {
            Capsule(style: .continuous)
                .fill(Color.white.opacity(0.04))
                .overlay {
                    Capsule(style: .continuous)
                        .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5)
                }
        }
    }

    private func index(for x: CGFloat, cellW: CGFloat, count: Int) -> Int {
        min(max(Int(x / cellW), 0), count - 1)
    }

    private func slideGesture(cellW: CGFloat, count: Int) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard !items.isEmpty else { return }
                if !isPressing {
                    // 手指一落下就挂载透镜并快速交叉切换：阴影
                    // 衬底淡出，清透透镜放大显形。点按也会短暂
                    // 出现，和系统底栏按压反馈一致。
                    lensMounted = true
                    withAnimation(lensAnimation) {
                        isPressing = true
                    }
                }
                if !isDragging {
                    // 先确认是横滑意图再让衬底跟手，普通点按走
                    // onEnded 的滑动落定，不会瞬移到手指底下。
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
                    // 松手落定：透镜随同一根弹簧滑回该 tab 中央，
                    // 同时缩小淡出，阴影衬底在原地接回来。
                    withAnimation(settle) {
                        selection = tab
                        dragX = nil
                        isDragging = false
                        isPressing = false
                    }
                } else if tab == selection {
                    withAnimation(lensAnimation) { isPressing = false }
                    onReselect(tab)
                } else {
                    withAnimation(settle) {
                        selection = tab
                        isPressing = false
                    }
                }
                // 收回动画结束后卸载透镜；若期间又按下，守卫会
                // 保留它，下一次松手再重新计时。
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                    if !isPressing {
                        lensMounted = false
                    }
                }
            }
    }
}
#endif

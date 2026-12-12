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

    /// 原生玻璃按压弹性：手指按下瞬间玻璃体 scale 微放大
    /// （弹簧带轻微过冲），按住维持，松手弹回原尺寸。用
    /// simultaneous 手势只跟踪按压、不消费触摸，原有按钮/
    /// 拖动手势照常工作。`enabled` 只门控放大效果、不切换
    /// 视图身份：搜索球点按展开搜索条时 enabled 由真变假，
    /// 放大平滑收回、形变弹簧不受打断（身份切换会重建
    /// 子树、吞掉形变动画，是搜索球展开的硬伤）。旧系统
    /// 同样生效，给等效的 scale 弹簧反馈。
    func pressSwell(scale: CGFloat = 1.06, enabled: Bool = true) -> some View {
        modifier(PressSwellModifier(swellScale: scale, enabled: enabled))
    }
}

private struct PressSwellModifier: ViewModifier {
    var swellScale: CGFloat
    var enabled: Bool
    @GestureState private var pressed = false

    func body(content: Content) -> some View {
        content
            .scaleEffect(enabled && pressed ? swellScale : 1.0)
            .animation(.spring(response: 0.32, dampingFraction: 0.7), value: pressed)
            .animation(.spring(response: 0.32, dampingFraction: 0.7), value: enabled)
            .simultaneousGesture(
                DragGesture(minimumDistance: 0)
                    .updating($pressed) { _, state, _ in state = true }
            )
    }
}

/// 悬浮底栏胶囊（四个 tab，图标 + 文字），复刻 iOS 26 系统
/// 底栏的液态玻璃手感：静止时选中项底下是原生玻璃胶囊
/// （极轻 tint 分出选中态，图标文字变红）。点按切换 tab，
/// 整格都可点；手指按下瞬间胶囊微放大（弹簧带过冲）并
/// 形变成无 tint 的 clear 透镜，横滑时在放大状态连续跟随
/// 手指，滑到哪个 tab 就实时切到哪个（跨格轻震动），透镜
/// 盖住的图标变选中色并轻微放大、保持清晰；松手后透镜
/// 弹回原尺寸、形变回胶囊，弹簧落定到该 tab 中央。
///
///   • 56pt 内容 + 4pt 内边 = 64pt 高，跟底栏行高一致；
///   • 原生 .regular 液态玻璃胶囊 + 阴影，边缘高光交给系统；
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
    /// 按压形变弹簧：阻尼压到 0.7 带轻微过冲，胶囊按下时
    /// 微微膨胀、松手弹回，是原生玻璃的按压弹性（靠曲线
    /// 不靠幅度）。
    private let lensAnimation = Animation.spring(response: 0.32, dampingFraction: 0.7)
    /// 点按切换时衬底滑动的弹簧：行程长一档、阻尼 0.72，
    /// 到达时微微过冲再弹回落定，和按压弹性同一手感家族。
    private let travelSpring = Animation.spring(response: 0.42, dampingFraction: 0.72)

    private var progress: CGFloat { min(max(collapseProgress, 0), 1) }
    private var contentHeight: CGFloat {
        max(containerHeight - innerInset * 2, 0)
    }
    /// 展开 23pt，缩成圆按钮时按父级给的目标尺寸收：
    /// 下沉与搜索同为 18pt。
    private var iconSize: CGFloat {
        23 + (collapsedIconSize - 23) * progress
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
            // 渲染实际中心，点按切换时弹簧过冲滑过去。
            let dragCenter = min(max(dragX ?? restX, cellW / 2), max(geo.size.width, cellW) - cellW / 2)
            let targetCenter = isDragging ? dragCenter : restX
            let pillTargetWidth = max(containerHeight - innerInset * 2, 0)
            let pillWidth = (cellW - 8) + (pillTargetWidth - (cellW - 8)) * progress

            TabBarStage(
                items: items,
                selection: selection,
                focusTab: focusTab,
                focusIndex: focusIndex,
                cellW: cellW,
                barWidth: geo.size.width,
                barHeight: geo.size.height,
                contentHeight: contentHeight,
                pillWidth: pillWidth,
                progress: progress,
                iconSize: iconSize,
                isPressing: isPressing,
                lensMounted: lensMounted,
                targetX: targetCenter,
                centerX: targetCenter,
                onAccessibilitySelect: { tab in
                    if tab == selection {
                        onReselect(tab)
                    } else {
                        withAnimation(settle) { selection = tab }
                    }
                }
            )
            .frame(width: geo.size.width, height: geo.size.height)
            // 点按切换/松手落定：衬底中心带过冲的弹簧滑向
            // 目标；横滑跟手与收缩形变期间直跟，不叠加弹簧。
            .animation(isDragging || progress > 0.02 ? nil : travelSpring,
                       value: targetCenter)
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
        // iOS 26 原生玻璃自带边缘高光，不再叠自绘描边（描边
        // 是上一版“廉价感”的一部分）；旧系统材质留一圈细边
        // 分清边界。
        .overlay {
            if #unavailable(iOS 26.0) {
                Capsule().strokeBorder(.white.opacity(colorScheme == .dark ? 0.16 : 0.22),
                                       lineWidth: 0.5)
            }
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
                // 实时切换：透镜滑到哪个 tab，页面就切到哪个，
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
                    // 松手落定：透镜随落定弹簧滑回该 tab 中央，
                    // 同时弹回原尺寸、形变回静止胶囊。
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

/// 底栏内容舞台：衬底中心是可插值的动画值。点按切换时中心
/// 以带过冲的弹簧滑向目标 tab，途中衬底按剩余距离液态
/// 拉伸（朝行进方向伸展、过冲后回弹落定），图标选中色随
/// 衬底实际位置同步过渡；横滑时中心直跟手指，收缩时直跟
/// 收缩进度（父级在那两种情况下关掉舞台动画）。衬底玻璃
/// 带 glassEffectID，移动/形变全程是同一个玻璃元素。
private struct TabBarStage: View, Animatable {
    let items: [GlassTabBar.Item]
    let selection: IOSTab
    let focusTab: IOSTab?
    let focusIndex: Int
    let cellW: CGFloat
    let barWidth: CGFloat
    let barHeight: CGFloat
    let contentHeight: CGFloat
    let pillWidth: CGFloat
    let progress: CGFloat
    let iconSize: CGFloat
    let isPressing: Bool
    let lensMounted: Bool
    /// 衬底最终要落定的中心（目标 tab 格心或横滑中的手指位）。
    let targetX: CGFloat
    /// 衬底当前渲染中心，动画插值驱动。
    var centerX: CGFloat
    let onAccessibilitySelect: (IOSTab) -> Void

    var animatableData: CGFloat {
        get { centerX }
        set { centerX = newValue }
    }

    @Environment(\.colorScheme) private var colorScheme
    @Namespace private var glassNamespace

    /// 按压膨胀弹簧，与底栏按压弹性同一参数。
    private let swellAnimation = Animation.spring(response: 0.32, dampingFraction: 0.7)

    /// 衬底正在行进（点按滑动/松手落定途中）或手指按住时，
    /// 选中色按衬底实际位置连续过渡；静止时认代表 tab。
    private var live: Bool {
        isPressing || abs(centerX - targetX) > 0.5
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

    /// 选中衬底层。iOS 26：静止胶囊与按住透镜是同一个玻璃
    /// 元素——静止 `.regular` 玻璃带一层极轻的主色 tint（深色
    /// 提亮、浅色压暗，和系统 tab bar 的选中胶囊一致），按住
    /// 形变成 `.clear` 透镜（无 tint、无基底，只靠玻璃边缘
    /// 折射显形）。按压弹性：按下瞬间玻璃体 scale 微放大
    /// 1.07（弹簧带过冲），按住维持，横滑时在放大状态跟随
    /// 手指，松手弹回。行进拉伸：离目标越远衬底拉得越长
    /// （上限 +20%），朝行进方向伸展、纵向略收，过冲越过
    /// 目标后拉伸反向收小，随弹簧落定归零。玻璃在自己的
    /// 容器里，不与底栏容器玻璃融合，静止边界始终看得见。
    /// iOS 26 以下：阴影衬底 + 近透明透镜，拉伸与膨胀同样给。
    @ViewBuilder
    private var selectionLayer: some View {
        let fade = 1 - smoothstep(0.45, 0.9, progress)
        let travel = targetX - centerX
        let stretch = min(abs(travel) / max(cellW, 1), 1) * 0.20
        let stretchAnchor: UnitPoint = travel >= 0 ? .leading : .trailing
        let swell: CGFloat = isPressing ? 1.07 : 1.0
        if #available(iOS 26.0, *) {
            GlassEffectContainer {
                Capsule(style: .continuous)
                    .fill(Color.clear)
                    .glassEffect(isPressing ? .clear : .regular.tint(restTint),
                                 in: Capsule(style: .continuous))
                    .glassEffectID("tabSelection", in: glassNamespace)
            }
            .frame(width: pillWidth, height: contentHeight)
            .scaleEffect(x: 1 + stretch, y: 1 - stretch * 0.3, anchor: stretchAnchor)
            .scaleEffect(swell)
            .opacity(fade)
            .position(x: centerX, y: barHeight / 2)
            .animation(swellAnimation, value: isPressing)
            .allowsHitTesting(false)
        } else {
            selectionPill
                .frame(width: pillWidth, height: contentHeight)
                .scaleEffect(x: 1 + stretch, y: 1 - stretch * 0.3, anchor: stretchAnchor)
                .opacity(fade * (isPressing ? 0 : 1))
                .position(x: centerX, y: barHeight / 2)
                .allowsHitTesting(false)

            if lensMounted {
                selectionLens
                    .frame(width: pillWidth, height: contentHeight)
                    .scaleEffect(x: 1 + stretch, y: 1 - stretch * 0.3, anchor: stretchAnchor)
                    .scaleEffect(swell)
                    .opacity(fade * (isPressing ? 1 : 0))
                    .position(x: centerX, y: barHeight / 2)
                    .animation(swellAnimation, value: isPressing)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
    }

    /// 静止胶囊的极轻 tint：深色模式提亮、浅色模式压暗，
    /// 只够把选中胶囊从底栏玻璃里分出来，不发亮不发糊。
    private var restTint: Color {
        colorScheme == .dark
            ? Color.white.opacity(0.14)
            : Color.black.opacity(0.06)
    }

    private func itemLabel(_ item: GlassTabBar.Item, coverage: CGFloat) -> some View {
        let isSelected = selection == item.tab
        // 代表 tab（搜索态是打开搜索前的页面）图标全程保留，
        // 其余标签在容器内部缩小淡出。
        let isFocus = item.tab == (focusTab ?? selection)
        // 衬底盖住时图标轻微放大（透镜的放大感），但图标
        // 本身在玻璃上方渲染、保持清晰，不靠折射放大——
        // 上一版靠透镜折射图标，红色图标被折射成一团红糊。
        let lensScale = 1 + 0.12 * coverage * (live ? 1 : 0)
        return ZStack {
            labelContent(item, style: AnyShapeStyle(Color.primary.opacity(0.85)))
            labelContent(item, style: AnyShapeStyle(Theme.accent))
                .opacity(coverage)
        }
        .opacity(isFocus ? 1 : 1 - smoothstep(0.15, 0.7, progress))
        .scaleEffect((isFocus ? 1 : 1 - 0.18 * progress) * lensScale)
        .animation(swellAnimation, value: isPressing)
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

    /// iOS 26 以下静止时选中项底下的阴影型衬底：比底栏材质
    /// 略压暗的柔和胶囊。按住时它淡出，换成下面的透镜。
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

    /// iOS 26 以下按住/横滑时的透镜：没有液态玻璃，退化为
    /// 近乎透明的细边胶囊，只保留形态切换，不冒充折射。
    private var selectionLens: some View {
        Capsule(style: .continuous)
            .fill(Color.white.opacity(0.04))
            .overlay {
                Capsule(style: .continuous)
                    .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5)
            }
    }
}
#endif

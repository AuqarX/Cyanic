import SwiftUI

#if os(iOS)
/// tab 根页自绘大标题头：大标题行贴状态栏下方（原顶栏按钮
/// 所在行位），随滚动上移折叠为居中小标题栏，行为对齐系统
/// 大标题，但位置不再被系统导航栏的工具栏行顶下去。
///
/// 系统导航栏整条隐藏，`navigationTitle` 只保留给下级页返回
/// 按钮文案与无障碍。顶部定位锚状态栏 inset（主窗口在导航
/// 栈外注入的 `detailTopBarInset`）：隐藏导航栏后页面安全区
/// 顶仍带着导航栏的 44pt（TabView 迁移后实测，见详情页
/// DetailTopBarAnchorModifier），大标题行与折叠栏都按两者
/// 差值上移，正文顶部再以 safeAreaInset 补齐标题行高度，
/// 内容不被状态栏遮挡，折叠后的小标题栏位于状态栏下方
/// 一行，天然避开灵动岛。
struct TabRootHeaderModifier<Trailing: View>: ViewModifier {
    let title: String
    /// 内容身份变化时把折叠状态立即复位到展开态（资料库切
    /// 分区用）：切段同时正文跳回顶部，头部若还停在上一段
    /// 的折叠进度上，会出现大标题与小标题同框的中间态。
    var resetID: Int = 0
    /// 无尾随控件的根页（推荐/发现/搜索）为 false：
    /// 侧栏展开时不给正文加胶囊行留白。
    var hasTrailing: Bool = true
    let trailing: () -> Trailing

    @State private var scrollOffset: CGFloat = 0
    @Environment(\.detailTopBarInset) private var statusBarInset

    /// 大标题行高（largeTitle 字行 + 上下留白）。
    private let headerHeight: CGFloat = 54
    /// 折叠后小标题栏行高，与系统导航栏行一致。
    private let barHeight: CGFloat = 44
    /// 大标题行与正文首项之间的间距（页面自有顶部留白之外）。
    private let contentGap: CGFloat = 6
    /// 折叠栏毛玻璃底向下渐隐的深度：内容滚到栏下时溶进
    /// 毛玻璃再淡出，交界处没有硬线。对齐系统设置页的
    /// soft scroll edge：渐隐带拉长、材质更透，栏下内容
    /// 仍能看清轮廓（#85 按真机反馈调淡）。
    private let fadeDepth: CGFloat = 46
    /// 折叠栏材质不透明度：系统设置页顶栏是轻雾面，内容
    /// 在栏下隐约可见；整块 ultraThinMaterial 偏闷，压到
    /// 约一半与系统观感一致。
    private let materialOpacity: Double = 0.55

    private var isPad: Bool {
        UIDevice.current.userInterfaceIdiom == .pad
    }

    /// 折叠进度：正文上滚约 28pt 内完成大标题→小标题栏
    /// 交叉淡化（系统大标题折叠同款节奏）。
    private var collapseProgress: CGFloat {
        isPad ? 0 : min(1, max(0, (scrollOffset - 2) / 26))
    }

    /// 大标题淡出曲线：进度过半前完全淡出，避免与居中小
    /// 标题同框成双标题。
    private var largeTitleOpacity: Double {
        1 - smoothstep(0, 0.55, collapseProgress)
    }

    /// 小标题淡入曲线：大标题基本退场后才渐显，并带 6pt
    /// 上浮落位（系统小标题交叉淡化同款）。
    private var smallTitleOpacity: Double {
        smoothstep(0.4, 1, collapseProgress)
    }

    private func smoothstep(_ edge0: CGFloat, _ edge1: CGFloat, _ x: CGFloat) -> Double {
        let t = min(1, max(0, (x - edge0) / (edge1 - edge0)))
        return Double(t * t * (3 - 2 * t))
    }

    init(
        title: String,
        resetID: Int = 0,
        hasTrailing: Bool = true,
        trailing: @escaping () -> Trailing
    ) {
        self.title = title
        self.resetID = resetID
        self.hasTrailing = hasTrailing
        self.trailing = trailing
    }

    func body(content: Content) -> some View {
        GeometryReader { proxy in
            let statusTop = statusBarInset ?? proxy.safeAreaInsets.top
            // 隐藏导航栏后安全区顶多出的导航栏高度；无多出时为 0，
            // 两种环境下标题行都贴状态栏下方。
            let phantom = max(0, proxy.safeAreaInsets.top - statusTop)
            let progress = collapseProgress
            // iPad 侧栏展开：内容区被侧栏挤到右侧（全局
            // minX 明显大于 0），顶部无悬浮栏行，尾随
            // 胶囊仍钉 top 30 行，正文须让出胶囊行高，
            // 否则胶囊压住分段条/账号卡（2026-12-25
            // 真机图）。收起侧栏 minX 回 0，胶囊与
            // 悬浮栏同行、正文不加留白。
            let padSidebar = isPad && hasTrailing
                && proxy.size.width >= 760
                && proxy.frame(in: .global).minX > 80
            // iPad 横屏大标题（2026-12-30 用户定版三项）：
            // 横屏按窗口宽判定（内容区 minX+宽），不用内容
            // 区宽>高——拉宽侧边栏后内容区变窄会误判竖屏、
            // 大标题消失（真机视频）。侧栏展开（minX>80）
            // 才渲染大标题且随页面滚动上移、不钉住；收起
            // 侧栏不渲染大标题、不加标题留白，正文自动
            // 补位上移。竖屏维持原口径不渲染。
            let padLandscape = isPad
                && proxy.frame(in: .global).minX + proxy.size.width > proxy.size.height
            let padSidebarExpanded = isPad
                && proxy.frame(in: .global).minX > 80
            let padShowTitle = padLandscape && padSidebarExpanded
            ZStack(alignment: .top) {
                content
                    .safeAreaInset(edge: .top, spacing: Theme.Spacing.none) {
                        if !isPad {
                            Color.clear.frame(height: max(0, headerHeight + contentGap - phantom))
                        } else if padShowTitle {
                            Color.clear.frame(height: max(0, headerHeight + contentGap - phantom))
                        } else if padSidebar && !padLandscape {
                            Color.clear.frame(height: barHeight + contentGap)
                        }
                    }
                    .onScrollGeometryChange(
                        for: CGFloat.self,
                        of: { $0.contentOffset.y + $0.contentInsets.top }
                    ) { _, newValue in
                        if abs(scrollOffset - newValue) > 0.5 {
                            scrollOffset = newValue
                        }
                    }
                if !isPad {
                    largeTitle(phantom: phantom, progress: progress)
                    collapsedBar(statusTop: statusTop, phantom: phantom, progress: progress)
                } else if padShowTitle {
                    // 随滚动上移（pinned=false 走 -scrollOffset），
                    // 与正文同步，不固定钉住。
                    largeTitle(phantom: phantom, progress: progress)
                }
                // iPad regular（页宽 ≥760，与详情页
                // DetailPadLayout 同门）：尾随胶囊钉
                // 悬浮栏行，不随正文滚动；分屏窄窗
                // 回退原落点。无尾随控件的 tab 根页
                // （推荐/发现/搜索）渲染空视图，无影响。
                trailingBar(
                    phantom: phantom,
                    progress: progress,
                    padAligned: isPad && (proxy.size.width >= 760 || padLandscape),
                    globalTop: proxy.frame(in: .global).minY)
            }
        }
        .onChange(of: resetID) { _, _ in
            // 内容身份切换（资料库切分区）：头部立即复位展开
            // 态，与正文跳回顶部同帧，不经中间折叠进度。
            scrollOffset = 0
        }
        .navigationTitle(title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar(.hidden, for: .navigationBar)
    }

    /// 大标题行：只有左大标题，随滚动与正文同步上移（含
    /// 下拉回弹），折叠后淡出。尾随控件不在这里渲染——
    /// 见 trailingBar 单实例。
    private func largeTitle(phantom: CGFloat, progress: CGFloat, pinned: Bool = false) -> some View {
        HStack(alignment: .center, spacing: Theme.Spacing.xl) {
            Text(title)
                // build130：tab 大标题固定系统苹方粗体，
                // 豁免导入字体全局覆盖，显眼且与折叠
                // 小标题同族。
                .font(AppFont.systemFont(.largeTitle, weight: .bold))
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: Theme.Spacing.xl)
        }
        .padding(.horizontal, Theme.Spacing.page)
        .frame(height: headerHeight)
        .frame(maxWidth: .infinity)
        .offset(y: pinned ? -phantom : -phantom - scrollOffset)
        .opacity(largeTitleOpacity)
        .allowsHitTesting(false)
        .accessibilityHidden(progress >= 0.5)
    }

    /// 折叠后的小标题栏：居中小标题，毛玻璃底延伸到状态
    /// 栏区并在下沿渐隐（底边不切硬线，内容溶进毛玻璃）。
    private func collapsedBar(statusTop: CGFloat, phantom: CGFloat, progress: CGFloat) -> some View {
        VStack(spacing: Theme.Spacing.none) {
            Color.clear.frame(height: statusTop)
            Text(title)
                // build130：折叠小标题与大标题同口径，
                // 固定系统苹方 semibold。
                .font(AppFont.systemFont(.headline, weight: .semibold))
                .frame(maxWidth: .infinity)
                .frame(height: barHeight)
                .opacity(smallTitleOpacity)
                .offset(y: (1 - CGFloat(smallTitleOpacity)) * 6)
        }
        .frame(maxWidth: .infinity)
        .background(alignment: .top) {
            // 毛玻璃底比栏体多向下延 fadeDepth，并以渐变遮罩
            // 淡出：遮罩在栏体中段就开始变淡，内容滚到栏下
            // 半段仍能看清、再在交界处溶掉（系统设置页同款
            // soft edge）。材质本身再压一层不透明度，整体
            // 更透。
            Rectangle()
                .fill(Theme.Glass.staticMaterial)
                .opacity(materialOpacity)
                .frame(height: statusTop + barHeight + fadeDepth)
                .mask {
                    LinearGradient(
                        stops: [
                            .init(color: .black, location: 0),
                            .init(color: .black, location: (statusTop + barHeight * 0.5) / (statusTop + barHeight + fadeDepth)),
                            .init(color: .clear, location: 1),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                }
        }
        .offset(y: -(statusTop + phantom))
        .opacity(progress)
        .allowsHitTesting(false)
        .accessibilityHidden(progress < 0.5)
    }

    /// 尾随控件单实例：大标题态随正文同步移动，折叠过程
    /// 中平滑落到小标题栏行位。此前大标题行与折叠栏各
    /// 渲染一份交叉淡入，两份液态玻璃叠加产生重影；改单
    /// 实例后任意时刻只有一份玻璃。
    private func trailingBar(
        phantom: CGFloat,
        progress: CGFloat,
        padAligned: Bool,
        globalTop: CGFloat
    ) -> some View {
        // 大标题行中心（随滚动上移）→ 折叠栏中心，按折叠
        // 进度插值；下拉回弹（scrollOffset 为负）时随正文
        // 一起下移。iPad regular 改按全局坐标钉悬浮栏行：
        // 顶边恒为屏幕 top 30（详情页顶栏与返回键同锚，
        // 真机图量测悬浮栏顶 30、高 44），右距走
        // Spacing.page=16 与详情页右上三键一致，滚动
        // 不再牵动胶囊。
        let largeCenter = headerHeight / 2 - scrollOffset
        let center = largeCenter * (1 - progress) + (barHeight / 2) * progress
        return HStack(spacing: Theme.Spacing.xl) {
            Spacer(minLength: Theme.Spacing.xl)
            trailing()
        }
        .padding(.horizontal, Theme.Spacing.page)
        .frame(height: barHeight)
        .frame(maxWidth: .infinity)
        .offset(y: padAligned ? 30 - globalTop : -phantom + center - barHeight / 2)
    }
}
#else
/// 非 iOS 无系统顶栏按钮行问题，保留系统大标题。
struct TabRootHeaderModifier<Trailing: View>: ViewModifier {
    let title: String
    var resetID: Int = 0
    /// 无尾随控件的根页（推荐/发现/搜索）为 false：
    /// 侧栏展开时不给正文加胶囊行留白。
    var hasTrailing: Bool = true
    let trailing: () -> Trailing

    func body(content: Content) -> some View {
        content
            .navigationTitle(title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.large)
            #endif
    }
}
#endif

extension View {
    /// tab 根页头部：自绘大标题（贴状态栏下方）+ 滚动折叠小标题栏。
    /// 尾随控件单实例渲染，折叠过程中从大标题行平滑落到
    /// 小标题栏行位；折叠栏毛玻璃底下沿渐隐，无硬交界线。
    func tabRootHeader<Trailing: View>(
        title: String,
        resetID: Int = 0,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) -> some View {
        modifier(TabRootHeaderModifier(title: title, resetID: resetID, trailing: trailing))
    }

    func tabRootHeader(title: String) -> some View {
        modifier(TabRootHeaderModifier(title: title, hasTrailing: false, trailing: { EmptyView() }))
    }
}

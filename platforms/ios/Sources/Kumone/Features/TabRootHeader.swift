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
    let trailing: () -> Trailing

    @State private var scrollOffset: CGFloat = 0
    @Environment(\.detailTopBarInset) private var statusBarInset

    /// 大标题行高（largeTitle 字行 + 上下留白）。
    private let headerHeight: CGFloat = 54
    /// 折叠后小标题栏行高，与系统导航栏行一致。
    private let barHeight: CGFloat = 44
    /// 大标题行与正文首项之间的间距（页面自有顶部留白之外）。
    private let contentGap: CGFloat = 6

    /// 折叠进度：正文上滚约 24pt 内完成大标题→小标题栏交叉淡入。
    private var collapseProgress: CGFloat {
        min(1, max(0, (scrollOffset - 4) / 20))
    }

    func body(content: Content) -> some View {
        GeometryReader { proxy in
            let statusTop = statusBarInset ?? proxy.safeAreaInsets.top
            // 隐藏导航栏后安全区顶多出的导航栏高度；无多出时为 0，
            // 两种环境下标题行都贴状态栏下方。
            let phantom = max(0, proxy.safeAreaInsets.top - statusTop)
            let progress = collapseProgress
            ZStack(alignment: .top) {
                content
                    .safeAreaInset(edge: .top, spacing: 0) {
                        Color.clear.frame(height: max(0, headerHeight + contentGap - phantom))
                    }
                    .onScrollGeometryChange(
                        for: CGFloat.self,
                        of: { $0.contentOffset.y + $0.contentInsets.top }
                    ) { _, newValue in
                        if abs(scrollOffset - newValue) > 0.5 {
                            scrollOffset = newValue
                        }
                    }
                largeHeader(phantom: phantom, progress: progress)
                collapsedBar(statusTop: statusTop, phantom: phantom, progress: progress)
            }
        }
        .navigationTitle(title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar(.hidden, for: .navigationBar)
    }

    /// 大标题行：左大标题、右尾随控件，随滚动与正文同步上移
    /// （含下拉回弹），折叠后淡出并交出点击。
    private func largeHeader(phantom: CGFloat, progress: CGFloat) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Text(title)
                .font(.largeTitle.weight(.bold))
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 12)
            trailing()
        }
        .padding(.horizontal, 16)
        .frame(height: headerHeight)
        .frame(maxWidth: .infinity)
        .offset(y: -phantom - scrollOffset)
        .opacity(1 - progress)
        .allowsHitTesting(progress < 0.5)
        .accessibilityHidden(progress >= 0.5)
    }

    /// 折叠后的小标题栏：居中小标题 + 右尾随控件，毛玻璃底
    /// 延伸到状态栏区，与系统导航栏折叠态一致。
    private func collapsedBar(statusTop: CGFloat, phantom: CGFloat, progress: CGFloat) -> some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: statusTop)
            ZStack {
                Text(title)
                    .font(.headline)
                HStack(spacing: 12) {
                    Spacer(minLength: 12)
                    trailing()
                }
            }
            .padding(.horizontal, 16)
            .frame(height: barHeight)
        }
        .frame(maxWidth: .infinity)
        .background(.ultraThinMaterial)
        .offset(y: -(statusTop + phantom))
        .opacity(progress)
        .allowsHitTesting(progress >= 0.5)
        .accessibilityHidden(progress < 0.5)
    }
}
#else
/// 非 iOS 无系统顶栏按钮行问题，保留系统大标题。
struct TabRootHeaderModifier<Trailing: View>: ViewModifier {
    let title: String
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
    /// 尾随控件在大标题行与折叠栏各一份、按折叠进度交叉淡入，
    /// 同一时刻只有一份可点。
    func tabRootHeader<Trailing: View>(
        title: String,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) -> some View {
        modifier(TabRootHeaderModifier(title: title, trailing: trailing))
    }

    func tabRootHeader(title: String) -> some View {
        modifier(TabRootHeaderModifier(title: title, trailing: { EmptyView() }))
    }
}

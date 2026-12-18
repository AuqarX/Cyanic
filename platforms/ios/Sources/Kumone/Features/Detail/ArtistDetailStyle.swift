import CoreImage
import Observation
import SwiftUI

// MARK: - Artist page glass surface
//
// 详情页控件的液态玻璃：iOS/macOS 26 用原生 Liquid Glass
// （.regular 清透玻璃，带边缘高光与折射，与系统控件一致），
// 旧系统回落材质。顶栏/操作行/Hero 圆钮在 26 上直接用原生
// .glass / .glassProminent 按钮样式与 GlassEffectContainer 形变，
// 这个修饰只服务回落路径和零散的玻璃面。

private struct ArtistGlassModifier<S: Shape>: ViewModifier {
    let interactive: Bool
    let shape: S

    // #138 玻璃收一：统一走 compatGlass（回落材质全仓
    // ultraThinMaterial；原 iOS 回落 regularMaterial 已并轨）。
    func body(content: Content) -> some View {
        content.compatGlass(interactive: interactive, flattenOnWallpaper: false, in: shape)
    }
}

extension View {
    func artistGlass(interactive: Bool = false, in shape: some Shape) -> some View {
        modifier(ArtistGlassModifier(interactive: interactive, shape: shape))
    }

    /// 歌手页用自绘顶栏（返回键与右侧控件同一行），系统导航栏整条隐藏，
    /// 照片才能铺到状态栏下面并和背景融为一体。
    @ViewBuilder
    func artistNavigationChromeHidden() -> some View {
        #if os(iOS)
        if #available(iOS 16.0, *) {
            self
                .navigationBarBackButtonHidden(true)
                .toolbar(.hidden, for: .navigationBar)
        } else {
            self
                .navigationBarBackButtonHidden(true)
                .navigationBarHidden(true)
        }
        #else
        self
        #endif
    }
}

// MARK: - Detail full-bleed layout

extension View {
    /// 详情页滚动区帧真全屏：滚动区帧延伸到屏幕上下沿（含状态栏区），
    /// Hero 才能顶到屏幕最上沿。顶部忽略全部安全区区域、底部忽略
    /// 容器安全区（键盘 inset 仍保留）。
    ///
    /// 只用于滚动区帧（经 detailFullBleedScroll），不得用于页面
    /// 根视图：根视图忽略安全区会把顶栏等控件一并顶进状态栏
    /// 与时间重叠。页面根视图保持尊重安全区、顶栏锚定安全区顶，
    /// 背景由 ArtistFusedBackground 自行忽略安全区铺满全屏。
    func detailFullBleedRoot() -> some View {
        ignoresSafeArea(.all, edges: .top)
            .ignoresSafeArea(.container, edges: .bottom)
    }

    /// 详情页滚动区真全屏：滚动区帧延伸到屏幕上下沿，并把系统实际
    /// 施加的顶部内容 inset 回报给页面（页面以等量负内边距补偿内容栈），
    /// 保证 Hero 在任何系统版本上都顶到屏幕最上沿；iOS 26 关掉顶部
    /// scroll edge 柔边，封面顶部不被一层白雾罩住。
    func detailFullBleedScroll(topInset: Binding<CGFloat>) -> some View {
        modifier(DetailFullBleedScrollModifier(topInset: topInset))
    }
}

private struct DetailFullBleedScrollModifier: ViewModifier {
    @Binding var topInset: CGFloat

    func body(content: Content) -> some View {
        content
            .detailFullBleedRoot()
            .detailTopScrollEdgeHidden()
            .detailTopInsetReporter(topInset: $topInset)
            #if os(iOS)
            // 滚动区帧忽略底部容器安全区后，内容底部 inset
            // 一并丢失，末尾分区会被底栏+迷你栏压住（#123
            // 专辑页「该歌手其他专辑」被遮）：以 scrollContent
            // 边距补回底栏与 accessory 的占位。
            .contentMargins(.bottom, 120, for: .scrollContent)
            #endif
    }
}

/// 状态栏本身的顶部 inset（不含导航栏贡献），由主窗口在导航
/// 栈外层量好后注入。详情页顶栏锚定它，而不是锚定页面自己
/// 的 safeAreaInsets.top：系统 TabView 迁移后，隐藏导航栏的
/// 详情页安全区顶多出了导航栏的 44pt（栏藏了、inset 没塌），
/// 直接锚安全区顶会把顶栏压到封面中部。未注入时（macOS 等）
/// 顶栏保持原锚定，不做偏移。
private struct DetailTopBarInsetKey: EnvironmentKey {
    static let defaultValue: CGFloat? = nil
}

extension EnvironmentValues {
    var detailTopBarInset: CGFloat? {
        get { self[DetailTopBarInsetKey.self] }
        set { self[DetailTopBarInsetKey.self] = newValue }
    }
}

private struct DetailTopBarAnchorModifier: ViewModifier {
    /// 页面根 GeometryReader 量到的安全区顶（含可能的导航栏贡献）。
    let safeAreaTop: CGFloat
    @Environment(\.detailTopBarInset) private var statusBarInset

    func body(content: Content) -> some View {
        // 把顶栏从「安全区顶」上移到「状态栏顶」：两者相等时
        // 偏移为 0（导航栏 inset 已塌陷的环境不受影响），
        // 安全区多出导航栏高度时正好抵消多出的那一段。
        content.offset(y: -(safeAreaTop - (statusBarInset ?? safeAreaTop)))
    }
}

extension View {
    /// 详情页顶栏锚定状态栏顶：与 `.padding(.top, Theme.Spacing.sm)` 叠加
    /// 使用，顶栏落在状态栏下方 6pt 的正常行位。
    func detailTopBarAnchored(safeAreaTop: CGFloat) -> some View {
        modifier(DetailTopBarAnchorModifier(safeAreaTop: safeAreaTop))
    }

    /// 详情页顶栏折叠宿主（性能治理，审计 #1）：折叠进度
    /// 收进修饰符内部 @State 并由修饰符自己以 overlay 渲染
    /// 顶栏，滚动每帧只重算顶栏子树，页面 body 与曲目列表
    /// 不再随滚动帧整页重算。进度计算式（三层联动时序，
    /// 官方录屏量测 2026-12-19）：以英雄标题顶边的静止
    /// 屏幕位置为锚，标题顶边到达 112pt 后起、54pt 内
    /// 渐完，与 DetailHeroTitleMorphModifier 的形变行程
    /// 严格同式，任意滚动位置不出现双标题。挂在详情页
    /// ScrollView 上，与 detailFullBleedScroll 叠加使用。
    /// positionsTopBar 为 true 时宿主负责顶栏定位：按
    /// 全局坐标把顶栏钉在状态栏顶 +6、水平 16、页宽
    /// （与 #120 前「安全区顶 +6 再锚定上移」的落点
    /// 一致）；false 时顶栏构建方自理定位，宿主只把其
    /// 上沿归零到屏幕上沿（每日推荐的渐隐背板）。
    func detailTopBarCollapseHost<TopBar: View>(
        pageWidth: CGFloat,
        safeAreaTop: CGFloat,
        positionsTopBar: Bool = true,
        heroTitleTop: CGFloat? = nil,
        onPullSearch: (() -> Void)? = nil,
        pullSearchPlaceholder: String = "搜索",
        @ViewBuilder topBar: @escaping (CGFloat) -> TopBar
    ) -> some View {
        modifier(DetailTopBarHostModifier(
            pageWidth: pageWidth,
            safeAreaTop: safeAreaTop,
            positionsTopBar: positionsTopBar,
            heroTitleTop: heroTitleTop,
            onPullSearch: onPullSearch,
            pullSearchPlaceholder: pullSearchPlaceholder,
            topBar: topBar))
    }

    /// 系统导航栏详情页（最近播放、社交列表等）的顶栏渐隐：
    /// iOS 26 用系统 soft scroll edge，内容在栏下渐隐溶入；
    /// 旧系统保持默认。挂在该页的 ScrollView/List 上。
    @ViewBuilder
    func detailSoftTopScrollEdge() -> some View {
        #if os(iOS)
        if #available(iOS 26.0, *) {
            scrollEdgeEffectStyle(.soft, for: .top)
        } else {
            self
        }
        #else
        self
        #endif
    }
}

/// 英雄标题静止顶边实测值（#137 C2）：形变修饰符在
/// 静止位量得标题顶边的全局 Y 后经 preference 上报，
/// 折叠宿主以它为进度锚，替代歌手页写死常量
/// （照片高 - 160）——标题顶边随名字行数/别名行
/// 浮动 38–88pt，常量锚会让宿主进度与形变脱节。
struct DetailHeroTitleRestingTopKey: PreferenceKey {
    static var defaultValue: CGFloat? { nil }
    static func reduce(value: inout CGFloat?, nextValue: () -> CGFloat?) {
        if let next = nextValue() { value = next }
    }
}

/// 顶栏折叠标题中心实测值（#137 C1）：折叠标题在
/// 返回钮与右侧胶囊间的自由空间内居中，其中心与
/// 屏幕中心差约 43pt；顶栏量出自身标题的全局中心
/// 上报，宿主经环境注入滚动内容，英雄标题形变以
/// 同一实测中心为落点，两标题同心交叉淡化。
struct DetailCollapsedTitleCenterKey: PreferenceKey {
    static var defaultValue: CGPoint? { nil }
    static func reduce(value: inout CGPoint?, nextValue: () -> CGPoint?) {
        if let next = nextValue() { value = next }
    }
}

private struct DetailCollapsedTitleCenterEnvironmentKey: EnvironmentKey {
    static let defaultValue: CGPoint? = nil
}

extension EnvironmentValues {
    var detailCollapsedTitleCenter: CGPoint? {
        get { self[DetailCollapsedTitleCenterEnvironmentKey.self] }
        set { self[DetailCollapsedTitleCenterEnvironmentKey.self] = newValue }
    }
}

private struct DetailTopBarHostModifier<TopBar: View>: ViewModifier {
    let pageWidth: CGFloat
    let safeAreaTop: CGFloat
    let positionsTopBar: Bool
    /// 英雄标题顶边的静止屏幕位置（三层联动时序，
    /// 官方录屏量测 2026-12-19）：折叠进度以它为
    /// 锚——标题顶边滚到 112pt 时进度起、54pt 内
    /// 渐完，与标题形变修饰符同式，交叉淡化同心
    /// 同位、任意位置不重影。优先级：显式传入 >
    /// 形变修饰符实测上报（#137 C2）> 封面页兜底
    /// min(pageWidth, 560) + 2（封面高 + 标题上边
    /// 距，实测到位前的首帧用）。
    let heroTitleTop: CGFloat?
    /// 下拉露搜索（三层联动，官方录屏量测）：过冲
    /// 0pt 起露、40pt 时全露，点按走页面既有搜索
    /// 展开状态（与右上胶囊同一 searchExpanded）。
    /// nil 时不露（每日推荐等无胶囊搜索的页面）。
    let onPullSearch: (() -> Void)?
    let pullSearchPlaceholder: String
    @ViewBuilder let topBar: (CGFloat) -> TopBar

    /// 折叠进度只活在宿主内部：滚动帧只失效顶栏子树。
    @State private var progress: CGFloat = 0
    /// 下拉过冲量（pt，正值），驱动搜索条露出。
    @State private var overscroll: CGFloat = 0
    /// 英雄标题静止顶边实测值（#137 C2）：形变修饰符
    /// 上报，变化时才写状态，不随滚动帧抖动。
    @State private var measuredHeroTitleTop: CGFloat?
    /// 折叠标题中心实测值（#137 C1）：顶栏上报后经
    /// 环境注入滚动内容，形变以它为落点。
    @State private var collapsedTitleCenter: CGPoint?
    @Environment(\.detailTopBarInset) private var statusBarInset
    @Environment(\.detailInk) private var ink

    /// 顶栏目标行位（屏幕坐标）：状态栏顶 +6。注入值
    /// 缺失时以页面安全区顶减导航栏高 44 兜底（隐藏
    /// 导航栏的详情页安全区顶含导航栏贡献）。
    private var targetTop: CGFloat {
        (statusBarInset ?? max(safeAreaTop - 44, 0)) + 6
    }

    func body(content: Content) -> some View {
        // 实测 preference 的接收点挂在 overlay 外层：
        // 折叠标题中心由 overlay 内的顶栏上报，
        // preference 只向祖先传播，挂在 overlay 内侧
        // 收不到（#137 C1）。
        scrollTracked(content.environment(\.detailCollapsedTitleCenter, collapsedTitleCenter))
            .overlay(alignment: .top) {
                // 按全局坐标定位，不依赖 overlay 的安全区
                // 语义：overlay 内容实际落点比滚动区帧上沿
                // 低一个导航栏高（44pt），直接 padding
                // 状态栏 inset 会把顶栏压低 44pt、与播放
                // 键行重叠（#121 真机错位根因）。量出
                // overlay 帧的全局上沿再补差，落点恒为
                // 状态栏顶 +6。
                GeometryReader { geometry in
                    if positionsTopBar {
                        // 顶栏定位与 build128 逐项一致（同一
                        // padding 表达式）；搜索条以独立
                        // ZStack 层挂在栏体下方 8pt，不参与
                        // 顶栏布局、不改变控件几何。
                        ZStack(alignment: .topLeading) {
                            topBar(progress)
                                .padding(.top, targetTop - geometry.frame(in: .global).minY)
                                .padding(.horizontal, Theme.Spacing.page)
                                .frame(width: pageWidth)
                            pullSearchBar
                                .padding(.top, targetTop - geometry.frame(in: .global).minY + 52)
                                .padding(.horizontal, Theme.Spacing.page)
                                .frame(width: pageWidth)
                        }
                    } else {
                        // 背板类顶栏（每日推荐）：背板顶须贴
                        // 屏幕上沿，同样按全局坐标归零。
                        topBar(progress)
                            .offset(y: -geometry.frame(in: .global).minY)
                    }
                }
            }
            .onPreferenceChange(DetailHeroTitleRestingTopKey.self) { value in
                guard let value else { return }
                if measuredHeroTitleTop == nil || abs(measuredHeroTitleTop! - value) > 0.5 {
                    measuredHeroTitleTop = value
                }
            }
            .onPreferenceChange(DetailCollapsedTitleCenterKey.self) { value in
                guard let value else { return }
                if let current = collapsedTitleCenter,
                   abs(current.x - value.x) <= 0.5, abs(current.y - value.y) <= 0.5 {
                    return
                }
                collapsedTitleCenter = value
            }
    }

    /// 下拉露出的搜索条：过冲 0pt 起露、40pt 全露
    /// （Apple Music 官方录屏量测 2026-12-19：搜索条
    /// 随过冲同步露出，过冲约 40pt 时全高 44pt 露出；
    /// 静止位完全隐藏）。点按走页面既有搜索展开，与
    /// 右上胶囊搜索同一状态、同一键盘路径。
    @ViewBuilder
    private var pullSearchBar: some View {
        if let onPullSearch {
            let reveal = min(max(overscroll / 40, 0), 1)
            Button(action: onPullSearch) {
                HStack(spacing: Theme.Spacing.md) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 15, weight: .medium))
                    Text(pullSearchPlaceholder)
                        .font(AppFont.font(size: 15))
                    Spacer()
                }
                .foregroundStyle(ink.opacity(0.75))
                .padding(.horizontal, Theme.Spacing.xxl)
                .frame(height: 44)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .artistGlass(interactive: true, in: Capsule())
            .opacity(reveal)
            .offset(y: -10 * (1 - reveal))
            .allowsHitTesting(reveal > 0.6)
            .accessibilityLabel(pullSearchPlaceholder)
            .accessibilityHidden(reveal <= 0.6)
        }
    }

    @ViewBuilder
    private func scrollTracked<Wrapped: View>(_ content: Wrapped) -> some View {
        if #available(iOS 18.0, macOS 15.0, *) {
            content.onScrollGeometryChange(for: CGFloat.self, of: { geometry in
                geometry.contentOffset.y + geometry.contentInsets.top
            }) { _, offset in
                // 三层联动时序（Apple Music 官方录屏
                // 量测 2026-12-19）：英雄标题全程以内容
                // 速度 1:1 上移，顶边到达 112pt 后才在
                // 54pt 行程内连续收进顶栏并交叉淡化，
                // 与标题形变修饰符同式（形变行程
                // 112→58pt），两标题同心同位、任意位置
                // 不重影。旧口径（175pt 起、190pt 渐完）
                // 让标题在屏幕中部就开始收缩，与官方
                // 「贴近顶栏才形变」不符，已替换。
                // #137 C2：锚点优先用形变修饰符实测的
                // 静止顶边（随名字行数/别名浮动），
                // 显式传入次之，封面页公式兜底首帧。
                let titleTop = heroTitleTop ?? measuredHeroTitleTop ?? (min(pageWidth, 560) + 2)
                let start = titleTop - 112
                let value = min(max((offset - start) / 54, 0), 1)
                if abs(progress - value) > 0.005 {
                    progress = value
                }
                let over = max(-offset, 0)
                if abs(overscroll - over) > 0.5 {
                    overscroll = over
                }
            }
        } else {
            // 旧系统无滚动几何上报：顶栏保持悬浮玻璃钮原样。
            content
        }
    }
}

private extension View {
    @ViewBuilder
    func detailTopScrollEdgeHidden() -> some View {
        if #available(iOS 26.0, *) {
            // ScrollEdgeEffectStyle 只有 .automatic/.soft/.hard，
            // 关柔边走专用修饰符 scrollEdgeEffectHidden。
            scrollEdgeEffectHidden(true, for: .top)
        } else {
            self
        }
    }

    @ViewBuilder
    func detailTopInsetReporter(topInset: Binding<CGFloat>) -> some View {
        if #available(iOS 18.0, macOS 15.0, *) {
            onScrollGeometryChange(for: CGFloat.self, of: { $0.contentInsets.top }) { _, newValue in
                if abs(topInset.wrappedValue - newValue) > 0.5 {
                    topInset.wrappedValue = newValue
                }
            }
        } else {
            self
        }
    }
}

// MARK: - Detail artwork layer (two-part seam linkage)

extension View {
    /// 详情页封面图层（两段式交界模型，用户
    /// 2026-12-19 06:29/06:51 定版）：背景上部是
    /// 封面高清图、下部是封面取色渐变，分界在按钮
    /// 行，交界处固定融合带渐隐模糊衔接（带掩码
    /// 由调用方按交界几何构建）。本修饰符只管滚动
    /// 联动：下拉过冲封面顶边钉定连续放大（静止时
    /// 原大小）；上滑模糊由标题位置驱动——标题离开
    /// 静止位上移后模糊渐重、标题贴近顶栏时全糊；
    /// 封面底边升入顶栏区时溶入渐变，标题与封面
    /// 都出视线后纯渐变主导。标题形变与按钮淡出
    /// 在标题层独立运动，不参与本层变换。
    /// 带模糊预烘焙（#138 P3 沿用）：封面就绪后后
    /// 台预渲染半径 22 模糊变体并缓存，滚动帧只做
    /// 清晰/模糊两层透明度交叉；blurredContent 收
    /// 到预烘焙位图与当前模糊进度，须复刻清晰层构
    /// 图（同帧、同压罩），并按进度构建融合带模糊
    /// 掩码（带内先模糊再渐隐）。
    func detailArtworkLayer<BlurredContent: View>(
        coverURL: URL?,
        titleRestingTop: CGFloat?,
        seamBandStart: CGFloat? = nil,
        @ViewBuilder blurredContent: @escaping (PlatformImage, CGFloat) -> BlurredContent
    ) -> some View {
        modifier(DetailArtworkLayerModifier(
            coverURL: coverURL,
            titleRestingTop: titleRestingTop,
            seamBandStart: seamBandStart,
            blurredContent: blurredContent))
    }
}

/// 英雄区模糊预烘焙缓存（#138 P3）：按封面身份键
/// （ImageCache 归一键）+ 渲染像素档缓存半径 22
/// 模糊变体，NSCache 内存上限 48MB、最多 16 条，
/// 内存压力下系统自动回收。渲染在 utility 后台
/// 任务完成（Core Image 高斯模糊，等效显示半径
/// 22pt），滚动路径只查缓存与调透明度。
final class HeroBlurCache: @unchecked Sendable {
    static let shared = HeroBlurCache()

    /// #129 定版模糊半径（pt）：预烘焙按显示尺寸
    /// 换算像素半径，交叉曲线不变。
    static let blurRadius: CGFloat = 22

    private let cache = NSCache<NSString, PlatformImage>()
    private let lock = NSLock()
    private var inflight: [String: Task<PlatformImage?, Never>] = [:]
    private let context = CIContext(options: [.cacheIntermediates: false])

    private init() {
        cache.totalCostLimit = 48 * 1024 * 1024
        cache.countLimit = 16
    }

    /// 缓存键：封面身份键 + 渲染长边像素档（64px
    /// 取整封顶 1600），同封面同档只渲染一份。
    func key(for url: URL, displaySize: CGSize, scale: CGFloat) -> String {
        let identity = ImageCache.shared.identityKey(for: url, maxPixelSize: 1024)
        let longEdge = Self.renderLongEdge(displaySize: displaySize, scale: scale)
        return "\(identity)|heroBlur22|\(longEdge)"
    }

    func cachedImage(forKey key: String) -> PlatformImage? {
        cache.object(forKey: key as NSString)
    }

    /// 后台预渲染：同键在途任务合并，渲染完成入
    /// 缓存。源图经 ImageCache 取 1024 档（与英雄
    /// 清晰层同源同档，下载去重）。
    func prepare(url: URL, displaySize: CGSize, scale: CGFloat) async -> PlatformImage? {
        let key = key(for: url, displaySize: displaySize, scale: scale)
        if let hit = cachedImage(forKey: key) { return hit }
        let task: Task<PlatformImage?, Never> = lock.withLock {
            if let existing = inflight[key] { return existing }
            let created = Task.detached(priority: .utility) { [self] in
                await render(url: url, displaySize: displaySize, scale: scale, key: key)
            }
            inflight[key] = created
            return created
        }
        let image = await task.value
        lock.withLock { inflight[key] = nil }
        return image
    }

    private func render(url: URL, displaySize: CGSize, scale: CGFloat,
                        key: String) async -> PlatformImage? {
        guard let source = await ImageCache.shared.image(for: url, maxPixelSize: 1024),
              let cgSource = source.cgImageRef else { return nil }
        var ciImage = CIImage(cgImage: cgSource)
        #if os(iOS)
        ciImage = ciImage.oriented(source.imageOrientation.cgOrientation)
        #endif
        let displayLongEdge = max(displaySize.width, displaySize.height)
        guard displayLongEdge > 0 else { return nil }
        let targetLongEdge = CGFloat(Self.renderLongEdge(displaySize: displaySize, scale: scale))
        let sourceLongEdge = max(ciImage.extent.width, ciImage.extent.height)
        guard sourceLongEdge > 0 else { return nil }
        if sourceLongEdge > targetLongEdge {
            let factor = targetLongEdge / sourceLongEdge
            ciImage = ciImage.transformed(by: CGAffineTransform(scaleX: factor, y: factor))
        }
        // 等效半径：22pt 占显示长边的比例不变，
        // 换算到渲染像素空间。
        let radiusPx = Self.blurRadius * targetLongEdge / displayLongEdge
        let blurred = ciImage.clampedToExtent()
            .applyingFilter("CIGaussianBlur",
                            parameters: [kCIInputRadiusKey: NSNumber(value: Double(radiusPx))])
            .cropped(to: ciImage.extent)
        guard let cgOutput = context.createCGImage(blurred, from: ciImage.extent) else {
            return nil
        }
        #if os(iOS)
        let image = PlatformImage(cgImage: cgOutput, scale: scale, orientation: .up)
        #else
        let image = PlatformImage(
            cgImage: cgOutput,
            size: NSSize(width: cgOutput.width, height: cgOutput.height))
        #endif
        cache.setObject(image, forKey: key as NSString,
                        cost: cgOutput.width * cgOutput.height * 4)
        return image
    }

    private static func renderLongEdge(displaySize: CGSize, scale: CGFloat) -> Int {
        let raw = max(displaySize.width, displaySize.height) * max(scale, 1)
        let bucketed = Int(ceil(raw / 64)) * 64
        return min(max(bucketed, 256), 1600)
    }
}

#if os(iOS)
extension UIImage.Orientation {
    var cgOrientation: CGImagePropertyOrientation {
        switch self {
        case .up: return .up
        case .down: return .down
        case .left: return .left
        case .right: return .right
        case .upMirrored: return .upMirrored
        case .downMirrored: return .downMirrored
        case .leftMirrored: return .leftMirrored
        case .rightMirrored: return .rightMirrored
        @unknown default: return .up
        }
    }
}
#endif

/// 封面图层（两段式交界模型）：滚动进度只活在本
/// 修饰符内部 @State（#120 性能口径），每帧只重算
/// 封面子树（图层变换），页面 body 与曲目列表不随
/// 滚动帧重算；背景层已 drawingGroup 栅格化，不重绘。
/// 联动口径（用户定版 + Apple Music 官方录屏量测
/// 2026-12-19）：下拉过冲顶边钉定连续放大（斜率
/// 1.12/图高、封顶 1.35，静止时原大小）；上滑封
/// 面以内容 80% 速度上移并随模糊进度轻微收缩
/// （下限 0.82）；模糊由标题行程驱动，标题走完
/// 静止位到顶栏行程约 42% 后起糊、约 55% 时全
/// 糊（量测：滚动 171pt 时高频带比开始下降、
/// 199pt 时贴底）；封面底边升入顶栏区
/// （390→270pt）时溶入渐变，标题与封面都出视线
/// 后纯渐变主导。
private struct DetailArtworkLayerModifier<BlurredContent: View>: ViewModifier {
    /// 预烘焙封面身份（#138 P3）：nil 时恒走降采样
    /// 实时模糊（无封面英雄区）。
    let coverURL: URL?
    /// 英雄标题静止顶边（屏幕坐标，形变修饰符实测
    /// 上报）：模糊进度的驱动锚。未到位时以封面几
    /// 何兜底（顶边 + 68% 图高）。
    let titleRestingTop: CGFloat?
    /// 融合带上沿比例（图层高占比）：预烘焙未就绪
    /// 的降采样回退也按此构建带掩码，静止帧带内
    /// 同样先模糊再渐隐，不等预烘焙。
    let seamBandStart: CGFloat?
    /// 预烘焙位图构图：调用方复刻清晰层帧与压罩，
    /// 并按模糊进度构建融合带掩码（带内先模糊再
    /// 渐隐，进度 0 时只在融合带内显形）。
    let blurredContent: ((PlatformImage, CGFloat) -> BlurredContent)?

    // Reduce Motion（#138 G8）：开时封面只随内容直滚，
    // 视差位移、缩放与模糊交叉全部关停，仅保留溶入
    // 背景的透明度交叉与过冲钉顶（位置驱动、无自主
    // 运动）。
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale
    /// 封面在滚动坐标系中的当前上沿与静止基线之差驱动
    /// 全部变换；基线在首帧量得（封面静止位置），与页面
    /// 顶部 inset 补偿无关。全局基线供底边屏幕位置与
    /// 标题兜底锚计算。
    @State private var minY: CGFloat?
    @State private var baseline: CGFloat?
    @State private var baselineGlobalMinY: CGFloat = 0
    @State private var height: CGFloat = 0
    @State private var width: CGFloat = 0
    /// 预烘焙模糊变体与其缓存键：键不匹配当前封面
    /// 与尺寸档时不使用（回退降采样模糊），防换封面
    /// 后旧图串帧。
    @State private var prebaked: PlatformImage?
    @State private var prebakedKey: String?
    /// 模糊缓存键的状态缓存（perf fix 12）：键构造含
    /// URL 身份归一（正则解析），改在几何量测落定与
    /// 封面变化时算一次存状态，滚动帧只读。
    @State private var resolvedBlurKey: String?

    private struct FrameSample: Equatable {
        var scrollMinY: CGFloat
        var globalMinY: CGFloat
        var width: CGFloat
        var height: CGFloat
    }

    private var blurKey: String? { resolvedBlurKey }

    private func refreshBlurKey() {
        guard let coverURL, width > 0, height > 0 else {
            resolvedBlurKey = nil
            return
        }
        resolvedBlurKey = HeroBlurCache.shared.key(
            for: coverURL,
            displaySize: CGSize(width: width, height: height),
            scale: displayScale)
    }

    private var usablePrebaked: PlatformImage? {
        guard let prebaked, let blurKey, prebakedKey == blurKey else {
            return nil
        }
        return prebaked
    }

    private var delta: CGFloat {
        guard let minY, let baseline else { return 0 }
        return minY - baseline
    }

    private var scrollDistance: CGFloat { max(-delta, 0) }

    private func smooth(_ t: CGFloat) -> CGFloat {
        let v = min(max(t, 0), 1)
        return v * v * (3 - 2 * v)
    }

    /// 标题静止顶边锚：实测优先，未到位时以封面
    /// 顶边 + 68% 图高兜底（封面页标题在封面下沿
    /// 附近、歌手页大名在照片下部，首帧近似足够，
    /// 实测到达后自动校正）。
    private var titleRestAnchor: CGFloat {
        titleRestingTop ?? (baselineGlobalMinY + height * 0.68)
    }

    /// 模糊进度（标题行程驱动）：标题自静止位向
    /// 顶栏（58pt）行进，行程约 42% 时起糊、约
    /// 55% 时全糊，smoothstep 缓入缓出。量测（官
    /// 方录屏三轮滚动合并、按 440pt 宽换算）：滚
    /// 动 171pt 时高频带比开始下降、180pt 时降
    /// 至约 56%、199pt 时贴底；标题行程占比与此
    /// 对齐（静止位 442pt 时起糊滚动约 161pt、
    /// 全糊约 211pt）。
    private var blurProgress: CGFloat {
        guard !reduceMotion else { return 0 }
        let travel = titleRestAnchor - 58
        guard travel > 1 else { return scrollDistance > 0 ? 1 : 0 }
        return smooth((scrollDistance - travel * 0.42) / (travel * 0.13))
    }

    /// 封面底边屏幕位置：顶边屏幕位（全局基线 +
    /// 滚动增量 + 视差补偿）加缩放后图高。溶入与
    /// 它绑定：底边升到 390pt 起溶、270pt 时溶完
    /// （量测：溶入在滚动约 180–320pt 内完成，与
    /// 标题形变完成时点对齐），标题与封面都出视
    /// 线后纯渐变。
    private var bottomScreenY: CGFloat {
        let anchorY: CGFloat = delta > 0 ? 67 : 0
        return baselineGlobalMinY + delta + offsetY
            + anchorY + (height - anchorY) * scale
    }

    private var fadeProgress: CGFloat {
        // 几何未落定（首帧）不溶入：底边位置无基线
        // 时按静止处理，避免首帧封面闪没。
        guard height > 0, baseline != nil else { return 0 }
        return smooth((390 - bottomScreenY) / 120)
    }

    private var scale: CGFloat {
        if reduceMotion { return 1 }
        if delta > 0 {
            // 下拉过冲：顶边钉定连续放大，斜率
            // 1.07/图高（量测拟合：过冲 136pt 时
            // 1.23，斜率约 0.00166/pt），封顶
            // 1.35；静止时 delta = 0、原大小。
            return 1 + min(delta / max(height, 1), 0.33) * 1.07
        }
        // 上滑收缩与模糊同步：量测中封面缩放比在
        // 起糊点仍约 0.99、全糊时约 0.84，收缩随
        // 模糊进度走，下限 0.82 后溶入接管。
        guard height > 0 else { return 1 }
        return 1 - 0.18 * blurProgress
    }

    private var offsetY: CGFloat {
        if delta > 0 {
            // 过冲：位移 -delta 抵消布局下移，缩放
            // 锚点恒在屏幕 67pt 处（量测锚点拟合
            // y=110px），封面顶边随放大升出屏幕
            // 上沿、任何过冲量不露背景底色。
            return -delta
        }
        if reduceMotion { return 0 }
        // 视差补偿 0.20：封面以内容 80% 速度移动；
        // 溶入完成（底边到 270pt）后补偿封顶，
        // 不再增长。
        guard delta < 0 else { return 0 }
        return min(scrollDistance * 0.20, height * 0.30)
    }

    /// 缩放锚点：上滑顶锚（底边加速上升溶入）；
    /// 过冲锚在屏幕 67pt 处（量测锚点拟合
    /// y=110px，封面内容随放大下移量与官方一
    /// 致、顶边升出屏幕不露底）。delta = 0 时
    /// scale = 1，两锚等价无跳变。
    private var scaleAnchor: UnitPoint {
        delta > 0
            ? UnitPoint(x: 0.5, y: 67 / max(height, 1))
            : .top
    }

    /// 联动快照（perf fix 12）：一帧内全部联动量只
    /// 算一次，body 各变换共用同一快照。
    private struct Linkage {
        var fadeProgress: CGFloat
        var blurProgress: CGFloat
        var scale: CGFloat
        var offsetY: CGFloat
        var anchor: UnitPoint
    }

    private var linkage: Linkage {
        Linkage(
            fadeProgress: fadeProgress,
            blurProgress: blurProgress,
            scale: scale,
            offsetY: offsetY,
            anchor: scaleAnchor)
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 18.0, macOS 15.0, *) {
            let link = linkage
            // 先量后变换：几何量测挂在变换之前，
            // 量得的恒为布局帧，不被自身缩放/偏移污染。
            content
                .onGeometryChange(for: FrameSample.self) { proxy in
                    FrameSample(
                        scrollMinY: proxy.frame(in: .scrollView(axis: .vertical)).minY,
                        globalMinY: proxy.frame(in: .global).minY,
                        width: proxy.size.width,
                        height: proxy.size.height)
                } action: { sample in
                    if baseline == nil {
                        baseline = sample.scrollMinY
                        baselineGlobalMinY = sample.globalMinY
                    } else if let baseline, abs(sample.scrollMinY - baseline) < 0.5 {
                        // 静止位持续校准全局基线：zoom 转
                        // 场中全局位置动画到落点，取静止
                        // 期最后一次量测为真基线，底边屏
                        // 幕位置与标题兜底锚不带转场偏移。
                        baselineGlobalMinY = sample.globalMinY
                    }
                    var sizeChanged = false
                    if abs(height - sample.height) > 0.5 {
                        height = sample.height
                        sizeChanged = true
                        // 布局落定（封面加载、旋转）时重采
                        // 基线：高度变化伴随的顶边位移不是
                        // 滚动位移，基线须跟随新布局，否则
                        // delta 带恒定偏移、过冲段被吃掉。
                        baseline = sample.scrollMinY
                        baselineGlobalMinY = sample.globalMinY
                        minY = sample.scrollMinY
                    }
                    if abs(width - sample.width) > 0.5 {
                        width = sample.width
                        sizeChanged = true
                    }
                    if sizeChanged { refreshBlurKey() }
                    // 写入饱和钳制（详情页滑动治理）：变换在
                    // 滚动 1.6 图高内全部饱和（模糊在标题
                    // 行程内完成、溶入在底边到 270pt 时完
                    // 成），过冲侧在 0.45 图高封顶（放大
                    // 1.35 在 0.31 已封顶）；钳制后封面滚
                    // 出屏幕的整段列表滚动不再逐帧写状态
                    // 失效本子树，视觉数值逐项不变。
                    var storedMinY = sample.scrollMinY
                    if let baseline, height > 0 {
                        storedMinY = min(
                            max(storedMinY, baseline - height * 1.6),
                            baseline + height * 0.45)
                    }
                    if minY == nil || abs(minY! - storedMinY) > 0.5 {
                        minY = storedMinY
                    }
                }
                // 清晰层与模糊层交叉（#138 P3 预烘焙）：
                // 模糊变体封面就绪后后台预渲染并缓存，
                // 滚动帧只调两层不透明度（图层合成），
                // 不逐帧模糊采样；缓存未命中回退降采样
                // 实时模糊（半径 22 不变）。两层同乘
                // (1 - fadeProgress) 溶入渐变背景。模糊
                // 层静止时也挂载：融合带内先模糊再渐
                // 隐由带掩码按进度构建，静止时只在带
                // 内显形；预烘焙未就绪时降采样回退同
                // 样带掩码，首帧静止观感与就绪后一致。
                .opacity((1 - link.blurProgress) * (1 - link.fadeProgress))
                .overlay {
                    // 溶入完成（fadeProgress = 1）后两层
                    // 不透明度恒 0，模糊层整层卸下，不再
                    // 参与后续滚动帧的图层合成。
                    if link.fadeProgress < 0.999,
                       usablePrebaked != nil || seamBandStart != nil
                        || link.blurProgress > 0.001 {
                        Group {
                            if let usablePrebaked, let blurredContent {
                                blurredContent(usablePrebaked, link.blurProgress)
                            } else if width > 0, height > 0 {
                                // 预烘焙未就绪的回退也降采样
                                // （Coda 借鉴 #4）：1/3 分辨率
                                // 渲染 + 半径/3 模糊栅格化再
                                // 放大，滚动帧不全幅滤波；带
                                // 掩码与预烘焙路径同构图。
                                content
                                    .frame(width: width / 3, height: height / 3)
                                    .clipped()
                                    .blur(radius: HeroBlurCache.blurRadius / 3)
                                    .drawingGroup()
                                    .scaleEffect(3)
                                    .frame(width: width, height: height)
                                    .mask {
                                        if let seamBandStart {
                                            DetailSeamMask.blurred(
                                                bandStart: seamBandStart,
                                                progress: link.blurProgress)
                                        } else {
                                            Color.black
                                        }
                                    }
                            } else {
                                content.blur(radius: HeroBlurCache.blurRadius)
                            }
                        }
                        // 带掩码路径（预烘焙与带掩码回退）
                        // 的进度已进掩码，本层只乘溶入；
                        // 无带掩码的纯回退进度在此乘入。
                        .opacity((usablePrebaked != nil || seamBandStart != nil
                            ? 1 : link.blurProgress)
                            * (1 - link.fadeProgress))
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    }
                }
                .onChange(of: coverURL) { _, _ in refreshBlurKey() }
                .task(id: blurKey) {
                    guard let coverURL, let blurKey else { return }
                    if let hit = HeroBlurCache.shared.cachedImage(forKey: blurKey) {
                        prebaked = hit
                        prebakedKey = blurKey
                        return
                    }
                    let size = CGSize(width: width, height: height)
                    let scale = displayScale
                    guard let image = await HeroBlurCache.shared.prepare(
                        url: coverURL, displaySize: size, scale: scale),
                        !Task.isCancelled else { return }
                    prebaked = image
                    prebakedKey = blurKey
                }
                .scaleEffect(link.scale, anchor: link.anchor)
                .offset(y: link.offsetY)
                .allowsHitTesting(link.fadeProgress < 0.5)
        } else {
            // 旧系统无滚动几何量测：封面保持原样随内容滚动。
            content
        }
    }
}

/// 交界融合带掩码（两段式交界模型）：封面下边缘
/// 与渐变的交界带内，清晰层按 smoothstep 渐隐、
/// 模糊层先升后降——封面底部高对比图案在带内先
/// 被模糊再渐隐，边缘不被切断；带宽取足、曲线平
/// 滑，静止时看不出分界线与明暗台阶。bandStart
/// 为融合带上沿占封面图高的比例，带下沿恒为封
/// 面底边（比例 1）。
enum DetailSeamMask {
    private static func smooth(_ t: CGFloat) -> CGFloat {
        let v = min(max(t, 0), 1)
        return v * v * (3 - 2 * v)
    }

    /// 清晰层掩码：带上全显，带内 smoothstep 渐隐
    /// 到封面底边全隐（五点采样逼近 smoothstep，
    /// 线性插值段间无可见台阶）。
    static func sharp(bandStart: CGFloat) -> LinearGradient {
        let start = min(max(bandStart, 0), 0.98)
        let width = 1 - start
        return LinearGradient(
            stops: [
                .init(color: .black, location: 0),
                .init(color: .black, location: start),
                .init(color: .black.opacity(1 - smooth(0.25)),
                      location: start + width * 0.25),
                .init(color: .black.opacity(1 - smooth(0.5)),
                      location: start + width * 0.5),
                .init(color: .black.opacity(1 - smooth(0.75)),
                      location: start + width * 0.75),
                .init(color: .clear, location: 1)
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    /// 模糊层掩码：带上 alpha = 进度；带内采样点
    /// alpha = 1 - smoothstep(t)（t = 带内相对位
    /// 置），带首采样点（t=0.4）前由进度线性升入
    /// 带曲线。进度 0（静止）时只在融合带内显形，
    /// 峰值在带首采样点约 0.65；进度 1 时整幅显
    /// 形且带内随渐隐收尾。与清晰层合成后总
    /// alpha 带内单调平滑（25%/50%/75% 处约
    /// 0.91/0.75/0.31），无台阶、无双影。
    static func blurred(bandStart: CGFloat, progress: CGFloat) -> LinearGradient {
        let start = min(max(bandStart, 0), 0.98)
        let width = 1 - start
        let p = min(max(progress, 0), 1)
        return LinearGradient(
            stops: [
                .init(color: .black.opacity(p), location: 0),
                .init(color: .black.opacity(p), location: start),
                .init(color: .black.opacity(1 - smooth(0.4)),
                      location: start + width * 0.4),
                .init(color: .black.opacity(1 - smooth(0.7)),
                      location: start + width * 0.7),
                .init(color: .clear, location: 1)
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }
}

// MARK: - Hero text / button scroll fade (build129)

extension View {
    /// 英雄区文字与按钮的滚动淡出（三层联动第 3 层）：
    /// 元素顶边进入淡出带后随滚动淡出并轻微上移，
    /// 顶边到达 endY（顶栏下沿上方）时全隐——标题
    /// 在折叠标题淡入前消失、按钮在进入顶栏区前
    /// 消失，任意滚动位置不重影、不撞栏。位置由
    /// 元素自身几何量测（滚动坐标系 + 全局坐标双
    /// 基线校准），不依赖页面布局常数，封面页与
    /// 歌手页同一口径。进度只活在本修饰符内部
    /// @State（#120 性能口径），每帧只重算被挂
    /// 元素子树。
    func detailHeroFade(startY: CGFloat, endY: CGFloat, lift: CGFloat) -> some View {
        modifier(DetailHeroFadeModifier(startY: startY, endY: endY, lift: lift))
    }
}

/// 双基线校准：首帧同时量滚动坐标系与全局坐标系的
/// 顶边，全局顶边即静止屏幕位置；此后屏幕顶边 =
/// 静止全局顶边 + 滚动坐标顶边增量（增量即负滚动
/// 距离），与内容 inset 补偿、zoom 转场都无关——
/// 转场中滚动增量为 0，不会误触发淡出。宽度变化
/// （旋转/分屏）时重采基线。
private struct DetailHeroFadeModifier: ViewModifier {
    let startY: CGFloat
    let endY: CGFloat
    let lift: CGFloat

    @State private var baselineScrollMinY: CGFloat?
    @State private var baselineGlobalMinY: CGFloat = 0
    @State private var baselineWidth: CGFloat = 0
    @State private var scrollMinY: CGFloat?

    private struct FrameSample: Equatable {
        var scrollMinY: CGFloat
        var globalMinY: CGFloat
        var width: CGFloat
    }

    private var screenTop: CGFloat {
        guard let baselineScrollMinY, let scrollMinY else { return .greatestFiniteMagnitude }
        return baselineGlobalMinY + (scrollMinY - baselineScrollMinY)
    }

    /// 淡出进度：顶边在 startY 以上全显、到 endY 全隐，
    /// smoothstep 缓出与折叠标题的淡入曲线同族。
    private var fadeProgress: CGFloat {
        let span = startY - endY
        guard span > 0 else { return 0 }
        let t = min(max((startY - screenTop) / span, 0), 1)
        return t * t * (3 - 2 * t)
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 18.0, macOS 15.0, *) {
            // 淡出进度一帧只算一次（perf fix 12）。
            let fade = fadeProgress
            content
                .onGeometryChange(for: FrameSample.self) { proxy in
                    FrameSample(
                        scrollMinY: proxy.frame(in: .scrollView(axis: .vertical)).minY,
                        globalMinY: proxy.frame(in: .global).minY,
                        width: proxy.size.width)
                } action: { sample in
                    if baselineScrollMinY == nil || abs(sample.width - baselineWidth) > 1 {
                        baselineScrollMinY = sample.scrollMinY
                        baselineGlobalMinY = sample.globalMinY
                        baselineWidth = sample.width
                    } else if let baseline = baselineScrollMinY,
                              abs(sample.scrollMinY - baseline) < 0.5 {
                        // 滚动静止时持续校准全局基线：zoom
                        // 转场中全局位置会动画到落点，取
                        // 静止期最后一次量测为真基线，
                        // 避免转场中途采样造成淡出时序偏移。
                        baselineGlobalMinY = sample.globalMinY
                    }
                    // 写入饱和钳制（详情页滑动治理）：
                    // 淡出进度在屏幕顶边 ≤ endY 时恒 1、
                    // ≥ startY 时恒 0，钳制带外不再逐帧
                    // 写状态；基线校准仍用原始采样。
                    var storedScrollMinY = sample.scrollMinY
                    if let baseline = baselineScrollMinY {
                        let rawScreenTop = baselineGlobalMinY
                            + (sample.scrollMinY - baseline)
                        let clampedScreenTop = min(
                            max(rawScreenTop, endY - 40), startY + 160)
                        storedScrollMinY = baseline
                            + (clampedScreenTop - baselineGlobalMinY)
                    }
                    if scrollMinY == nil || abs(scrollMinY! - storedScrollMinY) > 0.5 {
                        scrollMinY = storedScrollMinY
                    }
                }
                .opacity(1 - fade)
                .offset(y: -lift * fade)
                .allowsHitTesting(fade < 0.4)
        } else {
            // 旧系统无滚动几何量测：保持原样随内容滚动。
            content
        }
    }
}

// MARK: - Hero title morph into top bar (build129)

extension View {
    /// 英雄大标题连续收进顶栏（三层联动第 3 层，
    /// Apple Music 官方录屏量测 2026-12-19）：标题
    /// 全程以内容速度 1:1 上移（不提前收缩），顶边
    /// 到达 112pt 后才在 54pt 行程内中心连续移向
    /// 顶栏标题中心、字号缩向顶栏标题字号并交叉
    /// 淡化（两标题同心同位，无静止叠字），与折叠
    /// 宿主进度同式（宿主 progress = (112 - 标题
    /// 顶边) / 54），两端曲线严格互补。
    func detailHeroTitleMorph(targetScale: CGFloat) -> some View {
        modifier(DetailHeroTitleMorphModifier(targetScale: targetScale))
    }
}

private struct DetailHeroTitleMorphModifier: ViewModifier {
    let targetScale: CGFloat

    @Environment(\.detailTopBarInset) private var statusBarInset
    /// 折叠标题中心实测值（#137 C1）：宿主注入，
    /// 形变横向落点与纵向中心都以它为准，与折叠
    /// 标题同源实测、真正同心；未到位时回退旧公式。
    @Environment(\.detailCollapsedTitleCenter) private var collapsedTitleCenter
    @State private var baselineScrollMinY: CGFloat?
    @State private var baselineGlobalMinY: CGFloat = 0
    @State private var baselineGlobalMidX: CGFloat = 0
    @State private var baselineWidth: CGFloat = 0
    @State private var scrollMinY: CGFloat?
    @State private var height: CGFloat = 0
    /// 滚动偏移（与宿主同式）：静止位（≤0.5）时
    /// 重测基线——别名行迟到插入会把标题顶边顶移
    /// 约 30pt，旧基线只认宽度变化会把版式位移
    /// 误读成滚动（#137 C2）。
    @State private var scrollOffset: CGFloat = 0

    private struct FrameSample: Equatable {
        var scrollMinY: CGFloat
        var globalMinY: CGFloat
        var globalMidX: CGFloat
        var width: CGFloat
        var height: CGFloat
    }

    private var screenTop: CGFloat {
        guard let baselineScrollMinY, let scrollMinY else { return .greatestFiniteMagnitude }
        return baselineGlobalMinY + (scrollMinY - baselineScrollMinY)
    }

    private func smooth(_ t: CGFloat) -> CGFloat {
        let v = min(max(t, 0), 1)
        return v * v * (3 - 2 * v)
    }

    /// 形变行程：顶边 112→58pt（量测：标题顶边
    /// 108pt 时仍全字号、54pt 时形变完成）。位移
    /// 与缩放先行（行程前 70% 完成），交叉淡化
    /// 后行（55% 起、100% 完成）：中途停住时只见
    /// 一份已缩到近顶栏字号的标题，不双影。
    private var travel: CGFloat { smooth(((112 - screenTop) / 54) / 0.7) }

    /// 交叉淡化：形变行程 55% 起、100% 完成，与
    /// 顶栏折叠标题同心同字号交叉。
    private var crossfade: CGFloat { smooth((((112 - screenTop) / 54) - 0.55) / 0.45) }

    /// 顶栏标题中心（屏幕坐标）：优先折叠标题实测
    /// 中心（#137 C1）；未实测时回退状态栏顶 +6
    /// 锚定、栏高 44 的中心公式。
    private var navCenterY: CGFloat { collapsedTitleCenter?.y ?? (statusBarInset ?? 59) + 28 }

    private var offsetY: CGFloat {
        let centerY = screenTop + height / 2
        return (navCenterY - centerY) * travel
    }

    /// 横向落点（#137 C1）：英雄标题静止中心在屏幕
    /// 中心，折叠标题中心在返回钮与 132pt 胶囊间
    /// 自由空间（402pt 机型左移约 43pt）；形变行程
    /// 内把标题中心连续移到折叠标题实测中心，
    /// 交叉淡化全程同心，不再横跳/双影。
    private var offsetX: CGFloat {
        guard let targetX = collapsedTitleCenter?.x, baselineScrollMinY != nil else { return 0 }
        return (targetX - baselineGlobalMidX) * travel
    }

    /// 形变快照（perf fix 12）：一帧只算一次
    /// screenTop/travel，body 四处变换共用。
    private struct Morph {
        var travel: CGFloat
        var crossfade: CGFloat
        var offsetX: CGFloat
        var offsetY: CGFloat
    }

    private var morph: Morph {
        Morph(travel: travel, crossfade: crossfade, offsetX: offsetX, offsetY: offsetY)
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 18.0, macOS 15.0, *) {
            let morphSnapshot = morph
            content
                .onScrollGeometryChange(for: CGFloat.self, of: { geometry in
                    geometry.contentOffset.y + geometry.contentInsets.top
                }) { _, offset in
                    // scrollOffset 只作静止位判定（≤0.5），
                    // 跨阈才写：滚动全程不再逐帧失效本
                    // 子树（详情页滑动治理）。
                    let atRest = offset <= 0.5
                    if (scrollOffset <= 0.5) != atRest {
                        scrollOffset = atRest ? 0 : 1
                    }
                }
                .onGeometryChange(for: FrameSample.self) { proxy in
                    FrameSample(
                        scrollMinY: proxy.frame(in: .scrollView(axis: .vertical)).minY,
                        globalMinY: proxy.frame(in: .global).minY,
                        globalMidX: proxy.frame(in: .global).midX,
                        width: proxy.size.width,
                        height: proxy.size.height)
                } action: { sample in
                    if scrollOffset <= 0.5 {
                        // 静止位重测基线（#137 C2）：zoom
                        // 转场落定、别名/副信息迟到插入
                        // 后的真实静止几何在此刷新，宿主
                        // 锚点随 preference 同步。
                        baselineScrollMinY = sample.scrollMinY
                        baselineGlobalMinY = sample.globalMinY
                        baselineGlobalMidX = sample.globalMidX
                        baselineWidth = sample.width
                    } else if baselineScrollMinY == nil || abs(sample.width - baselineWidth) > 1 {
                        baselineScrollMinY = sample.scrollMinY
                        baselineGlobalMinY = sample.globalMinY
                        baselineGlobalMidX = sample.globalMidX
                        baselineWidth = sample.width
                    } else if let baseline = baselineScrollMinY,
                              abs(sample.scrollMinY - baseline) < 0.5 {
                        baselineGlobalMinY = sample.globalMinY
                        baselineGlobalMidX = sample.globalMidX
                    }
                    // 写入饱和钳制（详情页滑动治理）：形变
                    // 与交叉淡化在屏幕顶边 ≤58 饱和、顶边
                    // ≥112 时行程恒 0；钳制带 [10, 140]
                    // 外不再逐帧写状态，基线校准仍用原始
                    // 采样，视觉不变。
                    var storedScrollMinY = sample.scrollMinY
                    if let baseline = baselineScrollMinY {
                        let rawScreenTop = baselineGlobalMinY
                            + (sample.scrollMinY - baseline)
                        let clampedScreenTop = min(
                            max(rawScreenTop, 10), 140)
                        storedScrollMinY = baseline
                            + (clampedScreenTop - baselineGlobalMinY)
                    }
                    if scrollMinY == nil || abs(scrollMinY! - storedScrollMinY) > 0.5 {
                        scrollMinY = storedScrollMinY
                    }
                    if abs(height - sample.height) > 0.5 {
                        height = sample.height
                    }
                }
                .preference(key: DetailHeroTitleRestingTopKey.self,
                            value: baselineScrollMinY == nil ? nil : baselineGlobalMinY)
                .scaleEffect(1 - (1 - targetScale) * morphSnapshot.travel, anchor: .center)
                .offset(x: morphSnapshot.offsetX, y: morphSnapshot.offsetY)
                .opacity(1 - morphSnapshot.crossfade)
                .allowsHitTesting(morphSnapshot.crossfade < 0.4)
                // 交叉淡化过半后英雄标题退出无障碍树，
                // 与折叠标题的 a11y 可见点对齐，VoiceOver
                // 不双读（复核 W3）。
                .accessibilityHidden(morphSnapshot.crossfade > 0.5)
        } else {
            content
        }
    }
}

// MARK: - Detail ink (immersive background foreground)

/// 沉浸背景上的前景色：浅色封面为黑、深色封面为白，
/// 由各详情页按取色亮度注入，共享组件统一读它，
/// 不再各处写死白色。
private struct DetailInkKey: EnvironmentKey {
    static let defaultValue: Color = .white
}

extension EnvironmentValues {
    var detailInk: Color {
        get { self[DetailInkKey.self] }
        set { self[DetailInkKey.self] = newValue }
    }
}

/// 当前可见详情页沉浸背景明暗的共享状态（G6）：各详情页
/// 出现时发布、消失时撤下，TabView 层迷你栏读栈顶信号
/// 同步墨色（accessory 不在详情页环境子树内，detailInk
/// 环境值传不到迷你栏，与「我的」页 ProfileBackdrop 同
/// 一路线）。栈按发布顺序维护：push 新详情时旧页消失
/// 撤下、新页发布登顶；pop 时反之；切 tab 时旧 tab
/// 顶页消失撤下、新 tab 顶页出现发布。任一顺序下栈顶
/// 恒为当前可见详情页；栈空表示当前无详情页可见，
/// 迷你栏回落「我的」tab 背景与 App 外观逻辑。
@MainActor
@Observable
final class DetailBackdropLightState {
    static let shared = DetailBackdropLightState()
    /// 栈顶（当前可见）详情页背景是否浅色；nil 为无详情页。
    private(set) var topIsLight: Bool?
    @ObservationIgnored private var stack: [(id: UUID, isLight: Bool)] = []

    /// 页面出现：登顶发布（重复出现先撤旧位再登顶）。
    func publish(id: UUID, isLight: Bool) {
        stack.removeAll { $0.id == id }
        stack.append((id: id, isLight: isLight))
        refreshTop()
    }

    /// 页面背景明暗变化（封面取色落地翻转）：原地更新，
    /// 不改变栈序——被覆盖页的迟到翻转不抢栈顶。
    func update(id: UUID, isLight: Bool) {
        guard let index = stack.firstIndex(where: { $0.id == id }) else { return }
        stack[index].isLight = isLight
        refreshTop()
    }

    /// 页面消失：撤下其发布。
    func remove(id: UUID) {
        stack.removeAll { $0.id == id }
        refreshTop()
    }

    private func refreshTop() {
        let top = stack.last?.isLight
        if topIsLight != top {
            topIsLight = top
        }
    }
}

/// 详情页沉浸明暗发布（G6）：挂在各详情页根部，与同页
/// `.environment(\.detailInk, ...)` 同源同值，只发布信号、
/// 不改布局。出现发布、明暗变化更新、消失撤下。
private struct DetailBackdropPublishModifier: ViewModifier {
    let isLight: Bool
    @State private var publishID = UUID()

    func body(content: Content) -> some View {
        content
            .onAppear {
                DetailBackdropLightState.shared.publish(
                    id: publishID, isLight: isLight
                )
            }
            .onChange(of: isLight) { _, newValue in
                DetailBackdropLightState.shared.update(
                    id: publishID, isLight: newValue
                )
            }
            .onDisappear {
                DetailBackdropLightState.shared.remove(id: publishID)
            }
    }
}

extension View {
    func publishDetailBackdrop(isLight: Bool) -> some View {
        modifier(DetailBackdropPublishModifier(isLight: isLight))
    }
}

// MARK: - Photo-fused page background

/// 所有歌手详情页共用的背景（三层联动第 1 层）：
/// 封面调色板渐变全屏常驻，照片只作强模糊色场垫
/// 在渐变上（无可辨图像），封面图层溶入时露出的
/// 就是这层色场，任何滚动进度不露底、不双影。取
/// 色走同色相同步种子（#123 zoom 口径：已驻留变
/// 体先行取色，形变首帧即封面色调）。网易版与 LX
/// 版（QQ 等）都走这里，入口不同、背景规则一致。
struct ArtistFusedBackground: View {
    let imageURL: URL?
    /// 背景明暗回报给页面：浅色封面为 true，
    /// 页面据此切 colorScheme 与 detailInk。
    @Binding var isLight: Bool
    /// 交界锚定（详情页两段式背景）：渐变改用封面
    /// 底部条带实际色、照片色场在交界带下方收尾，
    /// 与封面图层底部同源衔接，静止时看不出分界。
    /// 「我的」页等无交界页面保持 false（原口径）。
    var seamAnchored: Bool = false
    /// 交界锚定时照片色场的图层高（与封面图层同
    /// 高，色场行与封面行对齐、交界无色阶）：歌手
    /// 页传照片高 580/560；nil 时按封面页估算
    /// （封面方形区 + 标题区 + 交界延伸）。
    var seamFieldHeight: CGFloat? = nil

    @State private var colors: ArtworkColors = .fallback

    init(imageURL: URL?, isLight: Binding<Bool> = .constant(false),
         seamAnchored: Bool = false, seamFieldHeight: CGFloat? = nil) {
        self.imageURL = imageURL
        self._isLight = isLight
        self.seamAnchored = seamAnchored
        self.seamFieldHeight = seamFieldHeight
    }

    /// 全页一条连续渐变：顶部封面色浓、向下渐淡融入，
    /// 但全页保持封面色调，不切回纯黑/纯灰，也没有色阶断层。
    /// 交界锚定时色相/饱和/亮度取封面底部条带实际色：
    /// 交界处渐变与封面下边缘同源，融合带内同色过渡。
    private var gradientStops: [Gradient.Stop] {
        let anchored = seamAnchored && colors.hasBottomColor
        let h = anchored ? colors.bottomHue : colors.hue
        let sat = anchored ? colors.bottomSaturation : colors.saturation
        if colors.isLight {
            // 交界锚定时顶部亮度同样取底部条带亮度
            // 钳制（浅封面+深下沿时渐变顶部向底部
            // 实际色靠拢，融合带内不爬明暗坡）。
            let topBase = anchored ? colors.bottomBrightness : colors.brightness
            let top = min(max(topBase, 0.72), 0.94)
            return [
                .init(color: Color(hue: h, saturation: sat * 0.9, brightness: top), location: 0),
                .init(color: Color(hue: h, saturation: sat * 0.5, brightness: 0.96), location: 0.55),
                .init(color: Color(hue: h, saturation: sat * 0.22, brightness: 0.985), location: 1)
            ]
        }
        // 深色/中等亮度封面：顶部封顶压到 0.44，下半部再压深一档，
        // 保证白色小字（元数据、歌名副行）在整页都够对比度。
        // 交界锚定时顶部亮度取底部条带亮度钳制值，与
        // 封面底部压罩后的实际观感衔接。
        let topBase = anchored ? colors.bottomBrightness : colors.brightness
        let top = min(max(topBase, 0.28), 0.44)
        return [
            .init(color: Color(hue: h, saturation: min(sat * 1.1, 0.9), brightness: top), location: 0),
            .init(color: Color(hue: h, saturation: sat * 0.8, brightness: top * 0.68), location: 0.5),
            .init(color: Color(hue: h, saturation: sat * 0.55, brightness: top * 0.42), location: 1)
        ]
    }

    /// 色场源图：首帧种子图（#123 zoom 口径）作占位，
    /// 源卡片已驻留的同图位图先行模糊上屏，主图就绪
    /// 后占位自动移出，不与主图双层叠加不透明度。
    private func fieldImage(url: URL) -> some View {
        CachedAsyncImage(
            url: url.absoluteString.resizedImageURL(1024) ?? url,
            animated: false
        ) {
            if let seed = ImageCache.shared.cachedImageVariant(for: url) {
                Image(platformImage: seed)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Color.clear
            }
        }
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                LinearGradient(
                    stops: gradientStops,
                    startPoint: .top,
                    endPoint: .bottom
                )

                if let imageURL {
                    // The backdrop is blurred at radius 90, so a
                    // 1024px source is visually identical to the
                    // full-resolution photo while decoding far less;
                    // drawingGroup rasterizes the blur once instead of
                    // re-filtering the full-screen layer while the
                    // page scrolls over it.
                    if seamAnchored {
                        // 交界锚定色场：色场图层按封面图
                        // 层最坏高留足（封面方形区 + 3 行
                        // 标题块 + 交界延伸 ≈ +275），底
                        // 边 70pt 平滑收尾进底部取色渐变
                        // ——交界处色场与封面底部同源，收
                        // 尾后纯渐变主导，不留色场硬边。
                        // 1/12 降采样强模糊栅格化后按 12
                        // 倍顶锚放大，滚动帧不全屏滤波；
                        // 强模糊下色场与封面行差数十 pt
                        // 不可辨。
                        let fieldHeight = seamFieldHeight
                            ?? (min(geometry.size.width, 560) + 275)
                        fieldImage(url: imageURL)
                            .frame(width: geometry.size.width / 12,
                                   height: fieldHeight / 12)
                            .clipped()
                            .blur(radius: 15)
                            .drawingGroup()
                            .scaleEffect(12, anchor: .top)
                            .frame(width: geometry.size.width,
                                   height: fieldHeight, alignment: .top)
                            .mask {
                                LinearGradient(
                                    stops: [
                                        .init(color: .black, location: 0),
                                        .init(color: .black,
                                              location: max(fieldHeight - 70, 0) / fieldHeight),
                                        .init(color: .clear, location: 1)
                                    ],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            }
                            .saturation(1.2)
                            .opacity(0.5)
                            .frame(width: geometry.size.width,
                                   height: geometry.size.height, alignment: .top)
                    } else {
                        // 降采样强模糊色场（三层联动第 1 层）：
                        // 1/12 分辨率渲染 + 半径 15 模糊 +
                        // drawingGroup 栅格化再放大，等效半径
                        // 180 的全屏色场，只留封面色调不留
                        // 可辨图像——封面图层溶入时与色场同
                        // 色衔接，不产生双影。滚动帧不再全屏
                        // 滤波。
                        fieldImage(url: imageURL)
                            .frame(width: geometry.size.width / 12, height: geometry.size.height / 12)
                            .clipped()
                            .blur(radius: 15)
                            .drawingGroup()
                            .scaleEffect(12 * 1.3)
                            .saturation(1.2)
                            .opacity(0.5)
                    }
                }

                // 只留一层极轻的融合罩，不再压黑：
                // 浅色封面罩白、深色封面罩黑，整页均匀，
                // 不产生任何横向分界。
                LinearGradient(
                    stops: colors.isLight
                        ? [.init(color: .white.opacity(0.10), location: 0),
                           .init(color: .white.opacity(0.04), location: 1)]
                        : [.init(color: .black.opacity(0.20), location: 0),
                           .init(color: .black.opacity(0.10), location: 1)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipped()
        }
        // 背景层单独忽略安全区：渐变与模糊照片铺满屏幕四边、
        // 顶部不留白边；内容层与顶栏不受影响、留在安全区内。
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .gatedAnimation(Theme.Animation.emphasis, value: colors)
        .gatedAnimation(Theme.Animation.emphasis, value: isLight)
        .task(id: imageURL) {
            colors = .fallback
            isLight = false
            guard let imageURL else { return }
            // 已驻留变体先行取色：形变首帧背景即封面色调，
            // 不先灰后彩（#123 zoom 口径）。
            if let seed = ImageCache.shared.cachedImageVariant(for: imageURL) {
                let palette = ArtworkPalette.extract(from: seed, cacheKey: imageURL.absoluteString)
                colors = palette
                isLight = palette.isLight
            }
            guard let image = await ImageCache.shared.image(for: imageURL),
                  !Task.isCancelled else { return }
            let palette = ArtworkPalette.extract(from: image, cacheKey: imageURL.absoluteString)
            // 动画由视图层 gatedAnimation 驱动（Reduce
            // Motion 开时近瞬时），此处只赋值。
            colors = palette
            isLight = palette.isLight
        }
    }
}

// MARK: - Hero

struct ArtistHeroButton: Identifiable {
    let id: String
    let systemImage: String
    var isProminent: Bool = false
    var isDisabled: Bool = false
    let accessibilityLabel: String
    let action: () -> Void
}

/// 歌手页头图：全幅写真，底部居中大名 + 玻璃圆钮行。
/// 视觉形态参照 Apple Music 式歌手页（MeloX 同款布局），
/// 组件与接线全部用 Echo 自己的。
struct ArtistHeroView: View {
    let imageURL: URL?
    /// Hero 的确切宽度（由页面 GeometryReader 给出）。
    /// 照片只按这个宽度裁切填充，绝不让图片的固有尺寸
    /// （scaledToFill 按高度推出宽度）参与布局——否则竖图会把
    /// 整页画布撑宽，内容整体右移出屏。
    let width: CGFloat
    let name: String
    var subtitle: String?
    var detailLine: String?
    let buttons: [ArtistHeroButton]
    var isCompact: Bool = true
    var onTapPhoto: (() -> Void)?

    @Environment(\.detailInk) private var ink
    @Environment(\.colorScheme) private var colorScheme

    /// 42pt 单行自然行高与大名实测高度（#137 C3）：
    /// minimumScaleFactor 0.6 使长名实际字号小于
    /// 42pt，形变 targetScale 须按实际字号标定，
    /// 否则交叉淡化末端字号跳变。实际缩放比由
    /// 「实测高 / 自然行高」反推行数与缩放（缩放
    /// 恒 ∈ [0.6, 1]，两候选至多一个落入区间）。
    @State private var naturalLineHeight: CGFloat = 0
    @State private var nameHeight: CGFloat = 0
    /// 大名静止顶边实测值（形变修饰符上报）：封面
    /// 模糊由标题位置驱动的锚，未到位时修饰符内
    /// 以封面几何兜底。
    @State private var titleRestingTop: CGFloat?

    /// 交界融合带：带下沿为照片底边，带高 120pt
    /// （带中心距底边 60pt，与三圆钮行中心对齐：
    /// 底部内距 30 + 行半高 30），带上沿比例供清
    /// 晰/模糊两层掩码共用。
    private var seamBandStart: CGFloat {
        1 - 120 / photoHeight
    }

    private var nameEffectiveScale: CGFloat {
        guard naturalLineHeight > 0, nameHeight > 0 else { return 1 }
        let ratio = nameHeight / naturalLineHeight
        let scale = ratio <= 1.1 ? ratio : ratio / 2
        return min(max(scale, 0.6), 1)
    }

    /// 形变终点缩放：15pt 折叠标题字号除以实际
    /// 字号（42 × 实际缩放比）。
    private var nameMorphTargetScale: CGFloat {
        15 / (42 * nameEffectiveScale)
    }

    /// 突出播放钮前景：永远与钮面色（ink）反着来，
    /// 浅底黑钮白图标、深底白钮黑图标，不出现同色不可读。
    private var onInk: Color { colorScheme == .light ? .white : .black }

    /// 照片压罩色：浅色照片罩白、深色罩黑，
    /// 让大名与顶栏图标在照片上也可读，且底部与背景同调融合。
    private var scrim: Color { colorScheme == .light ? .white : .black }

    private var photoHeight: CGFloat { isCompact ? 580 : 560 }

    var body: some View {
        ZStack(alignment: .bottom) {
            photo
            VStack(spacing: Theme.Spacing.md) {
                // 三层联动第 3 层：大名全程 1:1 上移、
                // 顶边到 112pt 后连续形变收进顶栏标题
                // 位（实际字号→15pt，#137 C3 按
                // minimumScaleFactor 实际缩放标定），
                // 副信息在形变完成前淡出（215→150pt），
                // 三圆钮在撞栏前淡完（190→120pt）；
                // 分组只为分别挂联动，间距与原单组
                // 布局逐项一致（8+10）。
                Text(name)
                    .font(AppFont.font(size: 42, weight: .black))
                    .lineLimit(2)
                    .minimumScaleFactor(0.6)
                    .multilineTextAlignment(.center)
                    // #137 C3：量实测高反推实际缩放比，
                    // 形变终点按实际字号标定（长名不再
                    // 在交叉淡化末端跳字号）。
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        proxy.size.height
                    } action: { newHeight in
                        if abs(nameHeight - newHeight) > 0.5 {
                            nameHeight = newHeight
                        }
                    }
                    .background {
                        Text(verbatim: "Ag")
                            .font(AppFont.font(size: 42, weight: .black))
                            .fixedSize()
                            .hidden()
                            .onGeometryChange(for: CGFloat.self) { proxy in
                                proxy.size.height
                            } action: { newHeight in
                                if abs(naturalLineHeight - newHeight) > 0.5 {
                                    naturalLineHeight = newHeight
                                }
                            }
                    }
                    .detailHeroTitleMorph(targetScale: nameMorphTargetScale)
                if (subtitle?.isEmpty == false) || (detailLine?.isEmpty == false) {
                    VStack(spacing: Theme.Spacing.md) {
                        if let subtitle, !subtitle.isEmpty {
                            Text(subtitle)
                                .font(AppFont.font(size: 14, weight: .medium))
                                .foregroundColor(ink.opacity(0.78))
                                .lineLimit(1)
                        }
                        if let detailLine, !detailLine.isEmpty {
                            Text(detailLine)
                                .font(AppFont.font(size: 12))
                                .foregroundColor(ink.opacity(0.64))
                        }
                    }
                    .detailHeroFade(startY: 215, endY: 150, lift: 4)
                }
                heroButtonRow
                    .padding(.top, Theme.Spacing.lg)
                    .detailHeroFade(startY: 190, endY: 120, lift: 6)
            }
            .frame(width: max(0, min(620, width) - 48))
            .padding(.horizontal, Theme.Spacing.wide)
            .padding(.bottom, 30)
        }
        .frame(width: width, height: photoHeight)
        .foregroundStyle(ink)
        .onPreferenceChange(DetailHeroTitleRestingTopKey.self) { value in
            guard let value else { return }
            if titleRestingTop == nil || abs(titleRestingTop! - value) > 0.5 {
                titleRestingTop = value
            }
        }
    }

    private var photo: some View {
        Button {
            onTapPhoto?()
        } label: {
            ZStack {
                if imageURL == nil {
                    Image(systemName: "music.note")
                        .font(.system(size: 72, weight: .light))
                        .foregroundColor(ink.opacity(0.45))
                        .offset(y: -70)
                }

                // 清晰照片全幅铺开，底部用 alpha 渐隐融进
                // ArtistFusedBackground，不留矩形下边缘。
                CachedAsyncImage(url: imageURL, animated: false) {
                    Color.clear
                }
                .frame(width: width, height: photoHeight)
                .clipped()

                photoScrims()
            }
            .frame(width: width, height: photoHeight)
            .clipped()
            // 照片与压暗渐变整组一起渐隐：任何一层单独
            // 留下硬下边缘，都会在 Hero 与内容区之间
            // 形成一条看得见的分界线。
            .mask { DetailSeamMask.sharp(bandStart: seamBandStart) }
            .contentShape(Rectangle())
            // 两段式交界联动：只变换封面图层，下拉
            // 过冲顶边钉定放大，上滑模糊由大名位置
            // 驱动、底边升入顶栏区溶入渐变；大名与
            // 三圆钮在外层 ZStack 独立运动，不随封
            // 面变换。模糊层走预烘焙变体（#138 P3），
            // 掩码按进度构建（融合带内先模糊再渐
            // 隐），压罩随进度衰减、带内等效单层。
            .detailArtworkLayer(
                coverURL: imageURL,
                titleRestingTop: titleRestingTop,
                seamBandStart: seamBandStart
            ) { blurred, progress in
                ZStack {
                    Image(platformImage: blurred)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: width, height: photoHeight)
                        .clipped()

                    photoScrims(opacityScale: progress)
                }
                .frame(width: width, height: photoHeight)
                .clipped()
                .mask { DetailSeamMask.blurred(bandStart: seamBandStart, progress: progress) }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("查看艺人封面")
    }

    /// 照片压罩组：顶部压罩保证状态栏/顶栏可读，
    /// 底部再压一层让大名和玻璃圆钮从照片里浮出
    /// 来；压罩色随照片明暗自适应（浅照片罩白、
    /// 深照片罩黑），不再一律压黑把浅色照片底部
    /// 弄脏。左右边缘轻微压罩，照片两侧也和背景
    /// 融合。清晰层全量、模糊层按进度衰减，合成
    /// 后带内压罩等效单层（#138 P3）。
    private func photoScrims(opacityScale: CGFloat = 1) -> some View {
        Group {
            LinearGradient(
                stops: [
                    .init(color: scrim.opacity(0.30 * opacityScale), location: 0),
                    .init(color: .clear, location: 0.30),
                    .init(color: .clear, location: 0.54),
                    .init(color: scrim.opacity(0.42 * opacityScale), location: 1)
                ],
                startPoint: .top,
                endPoint: .bottom
            )

            LinearGradient(
                stops: [
                    .init(color: scrim.opacity(0.18 * opacityScale), location: 0),
                    .init(color: .clear, location: 0.16),
                    .init(color: .clear, location: 0.84),
                    .init(color: scrim.opacity(0.18 * opacityScale), location: 1)
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
        }
    }

    /// 三圆钮行：26 上放进 GlassEffectContainer，三颗原生玻璃
    /// 按钮彼此协调（按压形变、边缘融合），旧系统走原实现。
    @ViewBuilder
    private var heroButtonRow: some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            GlassEffectContainer(spacing: 18) {
                HStack(spacing: 18) {
                    ForEach(buttons) { button in
                        heroButton(button)
                    }
                }
            }
        } else {
            HStack(spacing: 18) {
                ForEach(buttons) { button in
                    heroButton(button)
                }
            }
        }
    }

    @ViewBuilder
    private func heroButton(_ button: ArtistHeroButton) -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            nativeHeroButton(button)
        } else {
            legacyHeroButton(button)
        }
    }

    /// 原生液态玻璃圆钮：播放钮 glassProminent（钮面 ink 色、
    /// 图标反色，高对比），其余 .glass 清透玻璃。
    @available(iOS 26.0, macOS 26.0, *)
    @ViewBuilder
    private func nativeHeroButton(_ button: ArtistHeroButton) -> some View {
        if button.isProminent {
            Button(action: button.action) {
                Image(systemName: button.systemImage)
                    .font(.system(size: 24, weight: .bold))
                    .foregroundStyle(onInk)
                    .frame(width: 60, height: 60)
            }
            .buttonStyle(.glassProminent)
            .buttonBorderShape(.circle)
            .tint(ink)
            .disabled(button.isDisabled)
            .opacity(button.isDisabled ? 0.45 : 1)
            .accessibilityLabel(button.accessibilityLabel)
        } else {
            Button(action: button.action) {
                Image(systemName: button.systemImage)
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(ink)
                    .frame(width: 46, height: 46)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .disabled(button.isDisabled)
            .opacity(button.isDisabled ? 0.45 : 1)
            .accessibilityLabel(button.accessibilityLabel)
        }
    }

    @ViewBuilder
    private func legacyHeroButton(_ button: ArtistHeroButton) -> some View {
        if button.isProminent {
            Button(action: button.action) {
                Image(systemName: button.systemImage)
                    .font(.system(size: 24, weight: .bold))
                    .foregroundColor(onInk)
                    .frame(width: 60, height: 60)
                    .background(ink, in: Circle())
                    .shadow(color: .black.opacity(0.25), radius: 12, y: 6)
                    .contentShape(Circle())
            }
            .buttonStyle(.pressable)
            .disabled(button.isDisabled)
            .opacity(button.isDisabled ? 0.45 : 1)
            .accessibilityLabel(button.accessibilityLabel)
        } else {
            Button(action: button.action) {
                Image(systemName: button.systemImage)
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundColor(ink)
                    .frame(width: 46, height: 46)
                    .artistGlass(interactive: true, in: Circle())
                    .overlay(Circle().strokeBorder(ink.opacity(0.16), lineWidth: 0.8))
                    .contentShape(Circle())
            }
            .buttonStyle(.pressable)
            .disabled(button.isDisabled)
            .opacity(button.isDisabled ? 0.45 : 1)
            .accessibilityLabel(button.accessibilityLabel)
        }
    }
}

// MARK: - Section title

struct ArtistSectionTitle: View {
    @Environment(\.detailInk) private var ink

    let title: String
    var action: (() -> Void)?
    /// value 导航目标（#123 栈序统一）：非空时标题行走
    /// NavigationLink 进当前栈，不再用 item 型呈现。
    var destination: Destination? = nil

    private var label: some View {
        HStack(spacing: Theme.Spacing.xs) {
            Text(title)
                .font(AppFont.font(size: 22, weight: .bold))
                .foregroundColor(ink)
            Image(systemName: "chevron.right")
                .font(.system(size: 14, weight: .bold))
                .foregroundColor(ink.opacity(0.45))
        }
        .contentShape(Rectangle())
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.xs) {
            if let destination {
                NavigationLink(value: destination) { label }
                    .buttonStyle(.plain)
            } else if let action {
                Button(action: action) { label }
                    .buttonStyle(.plain)
            } else {
                Text(title)
                    .font(AppFont.font(size: 22, weight: .bold))
                    .foregroundColor(ink)
            }
            Spacer()
        }
    }
}

/// 「全部 N 首歌曲 / 全部 N 张专辑」入口条（build128）：
/// 居中文字 + 磨砂胶囊背景，文字色走 detailInk（随详情页
/// 背景明暗自适应，与迷你栏同源亮度口径），材质自带
/// 背景取色、亮暗封面下都可读。点按行为由调用方
/// NavigationLink 决定，本组件只呈现。
struct DetailAllCountBar: View {
    @Environment(\.detailInk) private var ink

    let text: String

    var body: some View {
        HStack(spacing: 5) {
            Text(verbatim: text)
                .font(AppFont.font(size: 15, weight: .medium))
            Image(systemName: "chevron.right")
                .font(.system(size: 12, weight: .semibold))
        }
        .foregroundStyle(ink)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 11)
        .compatGlass(interactive: true, flattenOnWallpaper: false, in: Capsule())
        .overlay(Capsule().strokeBorder(ink.opacity(0.14), lineWidth: 0.8))
        .contentShape(Capsule())
    }
}

// MARK: - Latest release card

struct ArtistLatestReleaseCard: View {
    @Environment(\.detailInk) private var ink

    let album: AlbumSummary
    /// 长按菜单「前往艺人」目标（歌手页传入；未知时不给）。
    var artistDestination: Destination? = nil

    /// 真实曲目总数（build128）：size 取不到时以官方
    /// 专辑详情回填，失败不显示。
    @State private var resolvedCount: Int?

    private var displayCount: Int? {
        album.size > 0 ? album.size : resolvedCount
    }

    var body: some View {
        NavigationLink(value: Destination.album(album.id)) {
            HStack(spacing: Theme.Spacing.xxl) {
                CachedAsyncImage(url: album.picUrl?.resizedImageURL(256))
                    .frame(width: 96, height: 96)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.thumb, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: Theme.Radius.thumb, style: .continuous)
                            .strokeBorder(ink.opacity(0.12), lineWidth: 0.8)
                    )
                    .libraryZoomSource(Destination.album(album.id).zoomSourceID)
                VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                    Text("最新发行")
                        .font(AppFont.font(size: 12, weight: .semibold))
                        .foregroundColor(ink.opacity(0.62))
                    if album.publishTime > 0 {
                        Text(Formatters.date(fromMS: album.publishTime))
                            .font(AppFont.font(size: 12))
                            .foregroundColor(ink.opacity(0.62))
                    }
                    Text(album.name)
                        .font(AppFont.font(size: 17, weight: .semibold))
                        .foregroundColor(ink)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    if let count = displayCount {
                        Text("\(count) 首歌曲")
                            .font(AppFont.font(size: 12))
                            .foregroundColor(ink.opacity(0.62))
                    }
                }
                Spacer(minLength: Theme.Spacing.none)
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(ink.opacity(0.45))
            }
            .padding(Theme.Spacing.xxl)
            .background(ink.opacity(0.08), in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                    .strokeBorder(ink.opacity(0.08), lineWidth: 0.8)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.interactiveCard)
        .collectionContextMenu(.netEaseAlbum(album, artistDestination: artistDestination))
        .task(id: album.id) {
            guard album.size <= 0 else { return }
            resolvedCount = await NeteaseAPI.albumSongCount(id: album.id)
        }
    }
}

// MARK: - Album shelf card

struct ArtistAlbumShelfCard: View {
    @Environment(\.detailInk) private var ink

    let album: AlbumSummary
    var size: CGFloat = 152
    /// 长按菜单「前往艺人」目标（歌手页传入；未知时不给）。
    var artistDestination: Destination? = nil

    /// 真实曲目总数（build128）：列表 size>0 直接用；
    /// size 取不到时以官方专辑详情回填，失败不显示。
    @State private var resolvedCount: Int?

    private var displayCount: Int? {
        album.size > 0 ? album.size : resolvedCount
    }

    var body: some View {
        NavigationLink(value: Destination.album(album.id)) {
            VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                CachedAsyncImage(url: album.picUrl?.resizedImageURL(384))
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous)
                            .strokeBorder(ink.opacity(0.10), lineWidth: 0.8)
                    )
                    .shadow(color: .black.opacity(0.25), radius: 10, y: 6)
                    .libraryZoomSource(Destination.album(album.id).zoomSourceID)
                Text(album.name)
                    .font(AppFont.font(size: 14, weight: .medium))
                    .foregroundColor(ink)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                if !album.publishYear.isEmpty {
                    Text(album.publishYear)
                        .font(AppFont.font(size: 12))
                        .foregroundColor(ink.opacity(0.58))
                }
                if let count = displayCount {
                    Text("\(count) 首歌曲")
                        .font(AppFont.font(size: 12))
                        .foregroundColor(ink.opacity(0.58))
                }
            }
            .frame(width: size, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.interactiveCard)
        .collectionContextMenu(.netEaseAlbum(album, artistDestination: artistDestination))
        .task(id: album.id) {
            guard album.size <= 0 else { return }
            resolvedCount = await NeteaseAPI.albumSongCount(id: album.id)
        }
    }
}

// MARK: - Info sheet

struct ArtistInfoSheet: View {
    let name: String
    let imageURL: URL?
    var alias: String?
    var detailLine: String?
    var brief: String?

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(spacing: Theme.Spacing.xxl) {
                    CachedAsyncImage(url: imageURL)
                        .frame(width: 110, height: 110)
                        .clipShape(Circle())
                        .overlay(Circle().strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.8))
                    Text(name)
                        .font(AppFont.font(size: 24, weight: .bold))
                        .multilineTextAlignment(.center)
                    if let alias, !alias.isEmpty {
                        Text(alias)
                            .font(AppFont.font(size: 14))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    if let detailLine, !detailLine.isEmpty {
                        Text(detailLine)
                            .font(AppFont.font(size: 13))
                            .foregroundStyle(.secondary)
                    }
                    Divider()
                        .padding(.vertical, Theme.Spacing.xs)
                    Text(brief?.isEmpty == false ? brief! : String(localized: "暂无艺人简介"))
                        .font(AppFont.font(size: 15))
                        .lineSpacing(5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(Theme.Spacing.wide)
            }
            .navigationTitle("艺人简介")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .artistInfoDetents()
    }
}

private extension View {
    @ViewBuilder
    func artistInfoDetents() -> some View {
        if #available(iOS 16.0, macOS 13.0, *) {
            presentationDetents([.medium, .large])
        } else {
            self
        }
    }
}

// MARK: - Top bar (back / search ball / share / glass menu card)

struct ArtistMenuItem: Identifiable {
    let id: String
    let title: String
    let systemImage: String
    var isEnabled: Bool = true
    var showsDividerBefore: Bool = false
    /// 删除类动作：原生 Menu 走 destructive 角色（系统红字），
    /// 回落菜单卡文字变红，与系统删除项一致。
    var isDestructive: Bool = false
    /// value 导航目标（#123 栈序统一）：非空时菜单项走
    /// NavigationLink 进当前栈，action 不执行。
    var destination: Destination? = nil
    let action: () -> Void
}

/// 歌手页顶栏：返回键在左，搜索小球、分享、… 在右，同一水平线、
/// 同为 44pt。分享与 … 收进一个玻璃胶囊，搜索小球紧挨胶囊左侧。
/// 搜索展开时整行变成全宽玻璃搜索框 + 右侧圆形 × 关闭钮
/// （同高并齐），键盘随之弹出；点 × 收起并清空过滤，恢复
/// 返回键 + 三控件。顶栏固定在页面顶部，不与迷你播放器/底栏重叠。
///
/// iOS/macOS 26 走原生 Liquid Glass：控件是系统玻璃按钮，
/// … 用系统 Menu，菜单从胶囊液态形变展开（清透玻璃、红色图标）；
/// 搜索小球与搜索框同一 glassEffectID，在 GlassEffectContainer
/// 里形变过渡。旧系统回落到自绘玻璃 + 玻璃菜单卡。
struct ArtistTopBar: View {
    @Environment(\.detailInk) private var ink
    @Environment(\.detailTopBarInset) private var statusBarInset

    @Binding var searchQuery: String
    @Binding var searchExpanded: Bool
    let pageWidth: CGFloat
    /// 折叠标题：滚过封面区后居中渐显（歌单名/歌手名/专辑名）。
    var title: String = ""
    /// 顶栏折叠进度（0 在顶部、1 已滚过封面区）：驱动渐隐
    /// 背景层与折叠标题的渐入，由页面滚动上报。
    var collapseProgress: CGFloat = 0
    var showsActions: Bool = true
    /// 分享内容：官方链接 + 富预览标题/封面，无链接时文本回退。
    let shareContent: OfficialShareContent
    let menuItems: [ArtistMenuItem]
    let onBack: () -> Void
    /// 搜索框占位文字与无障碍标签（歌单/专辑页复用同一顶栏时替换）。
    var searchPlaceholder: String = "在歌手页中搜索"
    var searchAccessibilityLabel: String = "搜索歌手页内容"
    var shareAccessibilityLabel: String = "分享歌手"
    var shareCopiedToast: String = "歌手信息已复制"

    @State private var showMenu = false
    @FocusState private var searchFocused: Bool
    @Namespace private var glassNamespace

    private var spring: Animation { Theme.Animation.springGentle }

    var body: some View {
        // 渐隐背景挂 .background（不参与布局尺寸）：旧实现
        // 把 pageWidth 宽的背景作 ZStack 子视图，会把整栏
        // 撑到整屏宽、顶出调用方的 16pt 水平边距，左右
        // 控件被屏幕边缘切掉一半（#85 第 2 项根因）。挂
        // background 后栏宽回到边距内，背景仍以整屏宽居中
        // 溢出绘制、视觉全幅。
        Group {
            if #available(iOS 26.0, macOS 26.0, *) {
                nativeTopBar
            } else {
                legacyTopBar
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(alignment: .top) { collapseBackdrop }
        // 下拉露搜索等外部路径把 searchExpanded 置 true
        // 时同样聚焦键盘（与点胶囊搜索同一路径）。
        .onChange(of: searchExpanded) { _, expanded in
            if expanded {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    searchFocused = true
                }
            }
        }
    }

    /// 渐隐顶栏背景：滚动越过封面区后渐入一层磨砂，背景
    /// 向上盖满状态栏区、向下延展一段后用渐变遮罩淡出，
    /// 内容滚到顶栏下方时在交界处渐隐溶入，没有硬线、没有
    /// 实色块切边（与 tab 页头部渐隐同口径）。在页面顶部时
    /// 完全透明，封面照常顶到最上沿。
    private var collapseBackdrop: some View {
        let topExtension = (statusBarInset ?? 0) + 6
        // 与 tab 头部同口径调淡：材质更透、渐隐带更长、
        // 实色段在栏体中部就开始淡，底下内容更看得清。
        let fadeDepth: CGFloat = 52
        let totalHeight = topExtension + 44 + fadeDepth
        return Rectangle()
            .fill(Theme.Glass.staticMaterial.opacity(0.55))
            .frame(width: pageWidth, height: totalHeight)
            .mask {
                LinearGradient(
                    stops: [
                        .init(color: .black, location: 0),
                        .init(color: .black, location: (topExtension + 22) / totalHeight),
                        .init(color: .clear, location: 1)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
            // 三层联动：背板在形变行程前段快速到位
            // （行内容滚到栏下之前磨砂已全），标题
            // 形变收进顶栏位后再交叉淡入。
            .opacity(min(collapseProgress * 1.4, 1))
            .offset(y: -topExtension)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    /// 折叠标题：滚过封面区后居中渐显（与英雄标题
    /// 形变同行程交叉淡化，末段才完全显现），搜索
    /// 展开时让位搜索框。标题入流排在返回钮与右侧
    /// 胶囊之间、占满中间自由空间，长标题自动折到
    /// 第二行（最多两行、居中），与两侧玻璃控件各
    /// 留 8pt 间距，永不被控件遮挡或截断（#85 第
    /// 7 项）。两行总高约 38pt，仍在 44pt 栏高内，
    /// 渐隐带无需适配。
    private var collapsedTitle: some View {
        // 三层联动：与英雄标题形变后段交叉淡化
        // （进度 55% 后开始、100% 完成），两标题
        // 同心同字号交叉，中途停住只见一份标题。
        let t = min(max((collapseProgress - 0.55) / 0.45, 0), 1)
        let eased = t * t * (3 - 2 * t)
        return Text(title)
            .font(AppFont.font(size: 15, weight: .semibold))
            .foregroundStyle(ink)
            .lineLimit(2)
            .multilineTextAlignment(.center)
            .lineSpacing(1)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, Theme.Spacing.md)
            // #137 C1：上报自身全局中心，英雄标题形变
            // 以此为落点（自由空间中心与屏幕中心差
            // 约 43pt，双中心在此合一）。
            .background {
                GeometryReader { proxy in
                    Color.clear.preference(
                        key: DetailCollapsedTitleCenterKey.self,
                        value: CGPoint(x: proxy.frame(in: .global).midX,
                                       y: proxy.frame(in: .global).midY))
                }
            }
            .opacity(searchExpanded ? 0 : eased)
            .allowsHitTesting(false)
            .accessibilityHidden(collapseProgress < 0.5)
    }

    // MARK: Native Liquid Glass top bar (iOS/macOS 26)

    @available(iOS 26.0, macOS 26.0, *)
    private var nativeTopBar: some View {
        GlassEffectContainer(spacing: Theme.Spacing.lg) {
            HStack(spacing: Theme.Spacing.lg) {
                if searchExpanded {
                    nativeSearchField
                    nativeCloseSearchButton
                } else {
                    nativeBackButton
                    collapsedTitle
                    if showsActions {
                        nativeActionCapsule
                    }
                }
            }
            .frame(height: 44)
        }
        .animation(spring, value: searchExpanded)
    }

    @available(iOS 26.0, macOS 26.0, *)
    private var nativeBackButton: some View {
        // 不用 .buttonStyle(.glass)：系统玻璃按钮自带内边距，
        // 会把 44pt 的图标框撑大一圈，和搜索小球/胶囊对不齐。
        // 与搜索小球同一做法（plain + glassEffect 钉 44pt 圆），
        // 顶栏所有控件同为 44pt。
        Button(action: onBack) {
            Image(systemName: "chevron.left")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(ink)
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: Circle())
        .glassEffectID("detailBack", in: glassNamespace)
        .accessibilityLabel("返回")
    }

    /// 右侧三合一胶囊（#85 第 8 项）：搜索、分享、•••
    /// 同装一个液态玻璃胶囊，不再单独显示搜索球。胶囊与
    /// 展开后的搜索框共用 glassEffectID "detailSearch"：
    /// 点搜索时整颗胶囊液态拉长成搜索条（键盘弹出），
    /// 取消后缩回胶囊；••• 是系统 Menu，从胶囊形变
    /// 展开。三个控件各 44×44 命中区、互不串扰。
    @available(iOS 26.0, macOS 26.0, *)
    private var nativeActionCapsule: some View {
        HStack(spacing: Theme.Spacing.none) {
            nativeSearchButton
            nativeShareButton
            Menu {
                nativeMenuContent
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(ink)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("更多操作")
        }
        .frame(width: 132, height: 44)
        .glassEffect(.regular.interactive(), in: Capsule())
        .glassEffectID("detailSearch", in: glassNamespace)
    }

    @available(iOS 26.0, macOS 26.0, *)
    private var nativeSearchButton: some View {
        Button {
            withAnimation(spring) { searchExpanded = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                searchFocused = true
            }
        } label: {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(ink)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("展开搜索")
    }

    @available(iOS 26.0, macOS 26.0, *)
    private var nativeSearchField: some View {
        HStack(spacing: Theme.Spacing.md) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(ink.opacity(0.85))
            TextField(searchPlaceholder, text: $searchQuery)
                .textFieldStyle(.plain)
                .font(AppFont.font(size: 15))
                .foregroundStyle(ink)
                .tint(ink)
                .focused($searchFocused)
                .submitLabel(.search)
                .onSubmit { searchFocused = false }
                #if os(iOS)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                #endif
        }
        .padding(.horizontal, Theme.Spacing.xxl)
        .frame(maxWidth: .infinity)
        .frame(height: 44)
        .glassEffect(.regular.interactive(), in: Capsule())
        .glassEffectID("detailSearch", in: glassNamespace)
        .accessibilityLabel(searchAccessibilityLabel)
    }

    @available(iOS 26.0, macOS 26.0, *)
    private var nativeCloseSearchButton: some View {
        // 同返回键：plain + glassEffect 钉 44pt 圆，与搜索框同高，
        // 不用自带内边距的 .glass 按钮样式。
        Button { collapseSearch() } label: {
            Image(systemName: "xmark")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(ink)
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: Circle())
        .glassEffectID("detailSearchClose", in: glassNamespace)
        .accessibilityLabel("关闭搜索")
    }

    @available(iOS 26.0, macOS 26.0, *)
    private var nativeShareButton: some View {
        OfficialShareLink(content: shareContent) {
            Image(systemName: "square.and.arrow.up")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(ink)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(shareAccessibilityLabel)
    }

    /// 系统 Menu 内容：红色图标 + 白色文字（详情页深色背景），
    /// 分组用原生分隔线。每项都接真实逻辑；动作稍延迟执行，
    /// 等菜单形变收起后再呈现 Sheet 等，避免同帧抢呈现。
    @available(iOS 26.0, macOS 26.0, *)
    @ViewBuilder
    private var nativeMenuContent: some View {
        ForEach(menuItems) { item in
            if item.showsDividerBefore {
                Divider()
            }
            if let destination = item.destination {
                NavigationLink(value: destination) {
                    Label {
                        Text(item.title)
                    } icon: {
                        Image(systemName: item.systemImage)
                            .foregroundStyle(Theme.accent)
                    }
                }
                .disabled(!item.isEnabled)
            } else {
                Button(role: item.isDestructive ? .destructive : nil) {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        item.action()
                    }
                } label: {
                    Label {
                        Text(item.title)
                    } icon: {
                        Image(systemName: item.systemImage)
                            .foregroundStyle(Theme.accent)
                    }
                }
                .disabled(!item.isEnabled)
            }
        }
    }

    // MARK: Legacy top bar (pre-26 fallback)

    private var legacyTopBar: some View {
        ZStack(alignment: .top) {
            if showMenu {
                Color.black.opacity(0.001)
                    .ignoresSafeArea()
                    .onTapGesture { closeMenu() }
            }

            VStack(alignment: .trailing, spacing: Theme.Spacing.lg) {
                bar
                if showMenu {
                    menuCard
                        .transition(
                            .opacity.combined(
                                with: .scale(scale: 0.92, anchor: .topTrailing)
                            )
                        )
                }
            }
        }
    }

    private var bar: some View {
        HStack(spacing: Theme.Spacing.lg) {
            if searchExpanded {
                searchField
                closeSearchButton
                    .transition(.opacity.combined(with: .scale(scale: 0.8)))
            } else {
                backButton
                collapsedTitle
                if showsActions {
                    actionCapsule
                }
            }
        }
        .frame(height: 44)
        .animation(spring, value: searchExpanded)
        .animation(Theme.Animation.springStandard, value: showMenu)
    }

    private var closeSearchButton: some View {
        Button { collapseSearch() } label: {
            Image(systemName: "xmark")
                .font(.system(size: 16, weight: .semibold))
                .foregroundColor(ink)
                .frame(width: 44, height: 44)
                .artistGlass(interactive: true, in: Circle())
                .overlay(Circle().strokeBorder(ink.opacity(0.16), lineWidth: 0.8))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("关闭搜索")
    }

    private var backButton: some View {
        Button(action: onBack) {
            Image(systemName: "chevron.left")
                .font(.system(size: 17, weight: .semibold))
                .foregroundColor(ink)
                .frame(width: 44, height: 44)
                .artistGlass(interactive: true, in: Circle())
                .overlay(Circle().strokeBorder(ink.opacity(0.16), lineWidth: 0.8))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("返回")
    }

    /// 右侧三合一胶囊（旧系统同口径）：搜索、分享、•••
    /// 同装一个玻璃胶囊；点搜索整栏换成搜索条（原展开
    /// 行为），取消收回胶囊。
    private var actionCapsule: some View {
        HStack(spacing: Theme.Spacing.none) {
            searchButton
            shareButton
            Button {
                withAnimation(Theme.Animation.springStandard) {
                    showMenu.toggle()
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(ink)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("更多操作")
        }
        .frame(width: 132, height: 44)
        .artistGlass(interactive: true, in: Capsule())
        .overlay(Capsule().strokeBorder(ink.opacity(0.16), lineWidth: 0.8))
    }

    private var searchButton: some View {
        Button {
            closeMenu()
            withAnimation(spring) { searchExpanded = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                searchFocused = true
            }
        } label: {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 17, weight: .semibold))
                .foregroundColor(ink)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("展开搜索")
    }

    private var searchField: some View {
        HStack(spacing: Theme.Spacing.md) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 16, weight: .semibold))
                .foregroundColor(ink.opacity(0.85))
            TextField(searchPlaceholder, text: $searchQuery)
                .textFieldStyle(.plain)
                .font(AppFont.font(size: 15))
                .foregroundColor(ink)
                .tint(ink)
                .focused($searchFocused)
                .submitLabel(.search)
                .onSubmit { searchFocused = false }
                #if os(iOS)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                #endif
        }
        .padding(.leading, Theme.Spacing.xxl)
        .padding(.trailing, Theme.Spacing.xxl)
        .frame(maxWidth: .infinity)
        .frame(height: 44)
        .artistGlass(interactive: true, in: Capsule())
        .overlay(Capsule().strokeBorder(ink.opacity(0.16), lineWidth: 0.8))
        .contentShape(Capsule())
        .accessibilityLabel(searchAccessibilityLabel)
    }

    @ViewBuilder
    private var shareButton: some View {
        if #available(iOS 16.0, macOS 13.0, *) {
            OfficialShareLink(content: shareContent) {
                Image(systemName: "square.and.arrow.up")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(ink)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(shareAccessibilityLabel)
        } else {
            Button {
                Platform.copyToPasteboard(string: shareContent.copyText)
                FeedbackCenter.shared.show(shareContent.hasOfficialLink ? "链接已复制" : shareCopiedToast, kind: .success)
            } label: {
                Image(systemName: "square.and.arrow.up")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(ink)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(shareAccessibilityLabel)
        }
    }

    private var menuCard: some View {
        VStack(spacing: Theme.Spacing.none) {
            ForEach(menuItems) { item in
                if item.showsDividerBefore {
                    Divider()
                        .overlay(ink.opacity(0.14))
                        .padding(.horizontal, 22)
                        .padding(.vertical, Theme.Spacing.sm)
                }
                Group {
                    if let destination = item.destination {
                        NavigationLink(value: destination) { menuRowLabel(item) }
                            .simultaneousGesture(TapGesture().onEnded { closeMenu() })
                    } else {
                        Button {
                            closeMenu()
                            // 先收菜单再执行，避免简介 Sheet 与菜单同帧抢呈现。
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
                                item.action()
                            }
                        } label: {
                            menuRowLabel(item)
                        }
                    }
                }
                .buttonStyle(.plain)
                .disabled(!item.isEnabled)
                .opacity(item.isEnabled ? 1 : 0.45)
            }
        }
        .padding(.vertical, Theme.Spacing.lg)
        .frame(width: min(320, max(240, pageWidth - 32)))
        .cyanStaticSurface(in: RoundedRectangle(cornerRadius: Theme.Radius.sheet, style: .continuous))
        .background(
            ink.opacity(0.06),
            in: RoundedRectangle(cornerRadius: Theme.Radius.sheet, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.sheet, style: .continuous)
                .strokeBorder(ink.opacity(0.14), lineWidth: 0.8)
        )
        .shadow(color: .black.opacity(0.35), radius: 24, y: 12)
    }

    private func menuRowLabel(_ item: ArtistMenuItem) -> some View {
        HStack(spacing: Theme.Spacing.page) {
            Image(systemName: item.systemImage)
                .font(.system(size: 19, weight: .medium))
                .foregroundColor(Theme.accent)
                .frame(width: 26)
            Text(item.title)
                .font(AppFont.font(size: 17))
                .foregroundColor(item.isDestructive ? .red : ink)
            Spacer(minLength: Theme.Spacing.none)
        }
        .padding(.horizontal, 22)
        .frame(height: 54)
        .contentShape(Rectangle())
    }

    private func closeMenu() {
        guard showMenu else { return }
        withAnimation(Theme.Animation.springStandard) {
            showMenu = false
        }
    }

    private func collapseSearch() {
        searchFocused = false
        searchQuery = ""
        withAnimation(spring) { searchExpanded = false }
    }
}

// MARK: - Full song list / album grid subpages

struct ArtistAllSongsView: View {
    @State private var immersiveIsLight = false
    let title: String
    let tracks: [Track]
    var source: PlaySource = .none
    var context: PlayContext?
    var backgroundURL: URL?
    /// 官方总量（build126）：标题下计数与耗尽判定用；
    /// nil 表示平台未给总量，按已加载数呈现。
    var totalCount: Int?
    /// 分页加载器（build126/127）：入参为已请求偏移
    /// （offset），返回下一页、官方总量、是否耗尽与
    /// 服务端原始行数 rawCount（偏移按原始行数推进，
    /// 解析/去重丢弃不造成跳页或重复页）；nil 时为
    /// 静态全量列表。
    var pageLoader: ((Int) async -> (tracks: [Track], total: Int?, exhausted: Bool, rawCount: Int))?

    @State private var allTracks: [Track] = []
    /// Incremental dedup set (perf fix 2.16): seeded once
    /// and extended per page, instead of rebuilding a Set
    /// over every loaded track on each page (O(n²) key
    /// constructions across pages).
    @State private var seenTrackKeys: Set<String> = []
    @State private var loadedTotal: Int?
    @State private var isLoadingMore = false
    @State private var exhausted = false
    @State private var didSeed = false
    /// 分页偏移独立累计（build126 复核）：按已请求页的
    /// 原始条数推进，不与去重后的展示计数绑定——页内
    /// 重复曲目被去重后 offset 变非整页倍数会重拉
    /// 第一页并误判耗尽。
    @State private var nextOffset = 0

    private var player: PlayerService { PlayerService.shared }
    private var favorites = FavoritesStore.shared
    private var cloudFavorites = CloudFavoriteStore.shared

    private var displayTracks: [Track] { didSeed ? allTracks : tracks }
    private var displayTotal: Int? { loadedTotal ?? totalCount }

    init(
        title: String,
        tracks: [Track],
        source: PlaySource = .none,
        context: PlayContext? = nil,
        backgroundURL: URL? = nil,
        totalCount: Int? = nil,
        pageLoader: ((Int) async -> (tracks: [Track], total: Int?, exhausted: Bool, rawCount: Int))? = nil
    ) {
        self.title = title
        self.tracks = tracks
        self.source = source
        self.context = context
        self.backgroundURL = backgroundURL
        self.totalCount = totalCount
        self.pageLoader = pageLoader
    }

    var body: some View {
        ZStack {
            ScrollView {
                LazyVStack(spacing: Theme.Spacing.none) {
                    HStack {
                        // 计数口径（build127）：分页未耗尽显示
                        // 官方总量；耗尽后显示实际加载数
                        // （列表含版本行与官方 songcount
                        // 口径差时以实际为准，不编数）；无
                        // 官方总量显示已加载数。
                        Text(verbatim: exhausted
                             ? "共 \(displayTracks.count) 首歌曲"
                             : (displayTotal.map { "共 \($0) 首歌曲" }
                                ?? "已加载 \(displayTracks.count) 首歌曲"))
                            .font(AppFont.font(.subheadline))
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .padding(.horizontal, Theme.Spacing.page)
                    .padding(.bottom, Theme.Spacing.md)
                    // #137 C4：行身份/高亮/点播起点全部
                    // 按出现序（点播改 startAtIndex 直达
                    // 被点那一处，不再恒落首个出现）。
                    let rowIDs = occurrenceRowIDs(for: displayTracks)
                    let rowOrdinals = occurrenceOrdinals(for: displayTracks)
                    let currentOrdinal = currentOccurrenceOrdinal(queue: displayTracks)
                    let currentKey = player.currentTrack?.playbackKey
                    ForEach(Array(rowIDs.enumerated()), id: \.element) { pair in
                        let index = pair.offset
                        let track = displayTracks[index]
                        let rowKey = track.playbackKey
                        let rowOrdinal = rowOrdinals[index]
                        let isCurrent = rowKey == currentKey
                            && rowOrdinal == currentOrdinal
                        TrackRow(
                            track: track, playbackKey: rowKey, index: index + 1, style: .artist,
                            isCurrent: isCurrent,
                            isPlayingCurrent: isCurrent && player.isPlaying && !player.showNowPlaying,
                            servedQuality: isCurrent ? player.servedQuality : nil,
                            isLocallyFavorite: favorites.contains(key: rowKey),
                            isCloudFavorite: cloudFavorites.displayContains(playbackKey: rowKey, track: track),
                            onToggleFavorite: { toggleTrackFavoriteWithToast(track) }
                        ) {
                            player.play(tracks: displayTracks, source: source, startAtIndex: index, context: context)
                        }
                        .equatable()
                        if index < displayTracks.count - 1 {
                            Divider()
                                .padding(.leading, 86)
                                .padding(.trailing, Theme.Spacing.page)
                        }
                    }
                    if pageLoader != nil {
                        loadMoreSentinel
                    }
                    PlayerClearanceSpacer()
                }
                .padding(.horizontal, Theme.Spacing.sm)
                .padding(.top, Theme.Spacing.md)
                .frame(maxWidth: .infinity)
            }
            .background { ArtistFusedBackground(imageURL: backgroundURL, isLight: $immersiveIsLight) }
        }
        .environment(\.colorScheme, immersiveIsLight ? .light : .dark)
        .environment(\.detailInk, immersiveIsLight ? .black : .white)
        .publishDetailBackdrop(isLight: immersiveIsLight)
        .navigationTitle(title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task {
            guard !didSeed else { return }
            allTracks = tracks
            seenTrackKeys = Set(tracks.map(\.playbackKey))
            loadedTotal = totalCount
            nextOffset = tracks.count
            didSeed = true
            if let totalCount, tracks.count >= totalCount { exhausted = true }
            if pageLoader != nil, allTracks.isEmpty, !exhausted {
                await loadMore()
            }
        }
    }

    @ViewBuilder
    private var loadMoreSentinel: some View {
        if isLoadingMore {
            HStack(spacing: Theme.Spacing.md) {
                ProgressView()
                Text("正在加载更多歌曲…")
                    .font(AppFont.font(.footnote))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, Theme.Spacing.page)
        } else if displayTracks.isEmpty, exhausted {
            // 首屏拉取失败（build126 复核）：空页给重试
            // 入口，不留无路可走的「已加载 0 首」。
            VStack(spacing: Theme.Spacing.lg) {
                Text("歌曲加载失败")
                    .font(AppFont.font(.subheadline))
                    .foregroundStyle(.secondary)
                Button("重新加载") {
                    exhausted = false
                    nextOffset = 0
                    Task { await loadMore() }
                }
                .buttonStyle(.borderedProminent)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, Theme.Spacing.wide)
        } else if !exhausted {
            Color.clear
                .frame(height: 1)
                .onAppear { Task { await loadMore() } }
        }
    }

    private func loadMore() async {
        guard let pageLoader, !isLoadingMore, !exhausted else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        let page = await pageLoader(nextOffset)
        // 偏移按服务端原始行数推进（build127）：QQ
        // 页大小参数修复前每页只回 30 条、按解析条数
        // 判耗尽会第二页误停；rawCount==0 但有曲目时
        // 回退解析条数防死循环。耗尽只认加载器判定
        // （空页/不足页/more=false），不再以 nextOffset
        // >= total 强制截断（列表行数可多于官方
        // songcount，截断会丢版本行尾部）。
        nextOffset += page.rawCount > 0 ? page.rawCount : page.tracks.count
        if let total = page.total { loadedTotal = total }
        let fresh = page.tracks.filter { seenTrackKeys.insert($0.playbackKey).inserted }
        allTracks.append(contentsOf: fresh)
        if page.exhausted || page.tracks.isEmpty {
            exhausted = true
        }
    }
}

struct ArtistAlbumGridView: View {
    @State private var immersiveIsLight = false
    let title: String
    let albums: [AlbumSummary]
    var backgroundURL: URL?
    var artistDestination: Destination? = nil
    /// 本分类官方计数（build128）：歌手页分页拉全后的
    /// 分类计数；nil 时按已加载数呈现。
    var totalCount: Int? = nil
    /// 种子已请求的原始偏移（build128）：续拉从此推进，
    /// 不重复请求种子页。
    var seedRawOffset: Int = 0
    /// 分页加载器（build128）：入参原始偏移，返回本
    /// 分类下一页、官方总量（分类总量平台不单给时
    /// nil）、是否耗尽与原始行数；nil 时静态全量。
    var pageLoader: ((Int) async -> (albums: [AlbumSummary], total: Int?, exhausted: Bool, rawCount: Int))? = nil

    @State private var allAlbums: [AlbumSummary] = []
    /// Incremental dedup set (perf fix 2.16), album twin
    /// of the track page's `seenTrackKeys`.
    @State private var seenAlbumIDs: Set<Int> = []
    @State private var loadedTotal: Int?
    @State private var isLoadingMore = false
    @State private var exhausted = false
    @State private var didSeed = false
    @State private var nextOffset = 0

    private let columns = [GridItem(.adaptive(minimum: 152), spacing: 18)]

    private var displayAlbums: [AlbumSummary] { didSeed ? allAlbums : albums }
    private var displayTotal: Int? { loadedTotal ?? totalCount }

    init(
        title: String,
        albums: [AlbumSummary],
        backgroundURL: URL? = nil,
        artistDestination: Destination? = nil,
        totalCount: Int? = nil,
        seedRawOffset: Int = 0,
        pageLoader: ((Int) async -> (albums: [AlbumSummary], total: Int?, exhausted: Bool, rawCount: Int))? = nil
    ) {
        self.title = title
        self.albums = albums
        self.backgroundURL = backgroundURL
        self.artistDestination = artistDestination
        self.totalCount = totalCount
        self.seedRawOffset = seedRawOffset
        self.pageLoader = pageLoader
    }

    var body: some View {
        ZStack {
            ScrollView {
                LazyVStack(spacing: Theme.Spacing.none) {
                    HStack {
                        // 计数口径同全部歌曲页：耗尽后显示
                        // 实际加载数，未耗尽显示官方计数，
                        // 无官方计数显示已加载数。
                        Text(verbatim: exhausted
                             ? "共 \(displayAlbums.count) 张"
                             : (displayTotal.map { "共 \($0) 张" }
                                ?? "已加载 \(displayAlbums.count) 张"))
                            .font(AppFont.font(.subheadline))
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .padding(.horizontal, Theme.Spacing.page)
                    .padding(.top, Theme.Spacing.xl)
                    .padding(.bottom, Theme.Spacing.xs)

                    LazyVGrid(columns: columns, spacing: 22) {
                        ForEach(displayAlbums) { album in
                            ArtistAlbumShelfCard(album: album, artistDestination: artistDestination)
                        }
                    }
                    .padding(.horizontal, Theme.Spacing.page)
                    .padding(.top, Theme.Spacing.md)
                    .frame(maxWidth: .infinity)

                    if pageLoader != nil {
                        loadMoreSentinel
                    }
                    PlayerClearanceSpacer()
                }
            }
            .background { ArtistFusedBackground(imageURL: backgroundURL, isLight: $immersiveIsLight) }
        }
        .environment(\.colorScheme, immersiveIsLight ? .light : .dark)
        .environment(\.detailInk, immersiveIsLight ? .black : .white)
        .publishDetailBackdrop(isLight: immersiveIsLight)
        .navigationTitle(title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task {
            guard !didSeed else { return }
            allAlbums = albums
            seenAlbumIDs = Set(albums.map(\.id))
            loadedTotal = totalCount
            nextOffset = seedRawOffset
            didSeed = true
            if pageLoader == nil {
                exhausted = true
            } else if let totalCount, albums.count >= totalCount {
                exhausted = true
            }
            if pageLoader != nil, allAlbums.isEmpty, !exhausted {
                await loadMore()
            }
        }
    }

    @ViewBuilder
    private var loadMoreSentinel: some View {
        if isLoadingMore {
            HStack(spacing: Theme.Spacing.md) {
                ProgressView()
                Text("正在加载更多专辑…")
                    .font(AppFont.font(.footnote))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, Theme.Spacing.page)
        } else if displayAlbums.isEmpty, exhausted {
            VStack(spacing: Theme.Spacing.lg) {
                Text("专辑加载失败")
                    .font(AppFont.font(.subheadline))
                    .foregroundStyle(.secondary)
                Button("重新加载") {
                    exhausted = false
                    nextOffset = 0
                    Task { await loadMore() }
                }
                .buttonStyle(.borderedProminent)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, Theme.Spacing.wide)
        } else if !exhausted {
            Color.clear
                .frame(height: 1)
                .onAppear { Task { await loadMore() } }
        }
    }

    private func loadMore() async {
        guard let pageLoader, !isLoadingMore, !exhausted else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        let page = await pageLoader(nextOffset)
        // 偏移按原始行数推进（build127 口径）：分类
        // 过滤丢弃的行不造成跳页或重复页。
        nextOffset += page.rawCount > 0 ? page.rawCount : page.albums.count
        if let total = page.total { loadedTotal = total }
        let fresh = page.albums.filter { seenAlbumIDs.insert($0.id).inserted }
        allAlbums.append(contentsOf: fresh)
        if page.exhausted || page.rawCount == 0 {
            exhausted = true
        }
    }
}

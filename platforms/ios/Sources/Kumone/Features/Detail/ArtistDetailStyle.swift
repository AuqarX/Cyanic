import CoreImage
import Observation
import SwiftUI
#if os(iOS)
import UIKit
#endif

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
    @Environment(\.detailScrollAuraState) private var scrollAura

    func body(content: Content) -> some View {
        content
            .detailFullBleedRoot()
            .detailTopScrollEdgeHidden()
            // 内容不足一屏时也给回弹反馈（2026-12-19
            // 详情页滚动治理）：短歌单/短专辑页任意
            // 位置起手纵滑都有跟手反馈，不再像滑不动。
            .scrollBounceBehavior(.always)
            .detailTopInsetReporter(topInset: $topInset)
            .detailScrollOffsetReporter(scrollAura: scrollAura)
            #if os(iOS)
            // 滚动区帧忽略底部容器安全区后，内容底部 inset
            // 一并丢失，末尾分区会被底栏+迷你栏压住（#123
            // 专辑页「该歌手其他专辑」被遮）：以 scrollContent
            // 边距补回底栏与 accessory 的占位。
            .contentMargins(.bottom, 120, for: .scrollContent)
            #endif
    }
}

@MainActor
@Observable
final class DetailScrollAuraState {
    var offsetY: CGFloat = 0
}

private struct DetailScrollAuraStateKey: EnvironmentKey {
    static let defaultValue: DetailScrollAuraState? = nil
}

extension EnvironmentValues {
    var detailScrollAuraState: DetailScrollAuraState? {
        get { self[DetailScrollAuraStateKey.self] }
        set { self[DetailScrollAuraStateKey.self] = newValue }
    }
}

private struct DetailScrollAuraHostModifier: ViewModifier {
    @State private var scrollAura = DetailScrollAuraState()

    func body(content: Content) -> some View {
        content.environment(\.detailScrollAuraState, scrollAura)
    }
}

extension View {
    func detailScrollAuraHost() -> some View {
        modifier(DetailScrollAuraHostModifier())
    }
}

private extension View {
    @ViewBuilder
    func detailScrollOffsetReporter(scrollAura: DetailScrollAuraState?) -> some View {
        if #available(iOS 18.0, macOS 15.0, *), let scrollAura {
            onScrollGeometryChange(for: CGFloat.self, of: { geometry in
                geometry.contentOffset.y + geometry.contentInsets.top
            }) { _, offset in
                if abs(scrollAura.offsetY - offset) > 0.5 {
                    scrollAura.offsetY = offset
                }
            }
        } else {
            self
        }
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

    /// 详情页顶栏折叠宿主：折叠进度收进修饰符内部
    /// @State 并由修饰符自己以 overlay 渲染顶栏，滚动
    /// 每帧只重算顶栏子树，页面 body 与曲目列表不再随
    /// 滚动帧整页重算。进度只驱动顶栏小标题与磨砂
    /// 背板的渐入（系统大标题收进导航栏的同款行为）：
    /// 英雄标题随内容正常滚出，顶边进入顶栏区后小
    /// 标题在 60pt 行程内渐完。挂在详情页 ScrollView
    /// 上，与 detailFullBleedScroll 叠加使用。
    /// positionsTopBar 为 true 时宿主负责顶栏定位：按
    /// 全局坐标把顶栏钉在状态栏顶 +6、水平 16、页宽；
    /// false 时顶栏构建方自理定位，宿主只把其上沿归
    /// 零到屏幕上沿（每日推荐的渐隐背板）。heroTitleTop
    /// 为英雄标题静止顶边的屏幕位置（进度锚）：封面页
    /// 缺省取封面高 + 标题上边距，歌手页由页面按照片
    /// 高传入。
    func detailTopBarCollapseHost<TopBar: View>(
        pageWidth: CGFloat,
        safeAreaTop: CGFloat,
        positionsTopBar: Bool = true,
        heroTitleTop: CGFloat? = nil,
        @ViewBuilder topBar: @escaping (CGFloat) -> TopBar
    ) -> some View {
        modifier(DetailTopBarHostModifier(
            pageWidth: pageWidth,
            safeAreaTop: safeAreaTop,
            positionsTopBar: positionsTopBar,
            heroTitleTop: heroTitleTop,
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

private struct DetailTopBarHostModifier<TopBar: View>: ViewModifier {
    let pageWidth: CGFloat
    let safeAreaTop: CGFloat
    let positionsTopBar: Bool
    /// 英雄标题顶边的静止屏幕位置：折叠进度以它为
    /// 锚——标题顶边滚到 140pt 时进度起、60pt 内渐
    /// 完（标题进入顶栏区后小标题接管）。缺省取封面
    /// 页公式 min(pageWidth, 560) + 2（封面高 + 标题
    /// 上边距）；歌手页由页面按照片高显式传入。
    let heroTitleTop: CGFloat?
    @ViewBuilder let topBar: (CGFloat) -> TopBar

    /// 折叠进度只活在宿主内部：滚动帧只失效顶栏子树。
    @State private var progress: CGFloat = 0
    @Environment(\.detailTopBarInset) private var statusBarInset

    /// 顶栏目标行位（屏幕坐标）：状态栏顶 +6。注入值
    /// 缺失时以页面安全区顶减导航栏高 44 兜底（隐藏
    /// 导航栏的详情页安全区顶含导航栏贡献）。
    private var targetTop: CGFloat {
        #if os(iOS)
        // iPad：安全区顶含顶部悬浮栏高度，照用会把
        // 返回/右上三键压到悬浮栏下一行（2026-12-25
        // 真机图）；锚状态栏行（24+6），与悬浮栏同行。
        if UIDevice.current.userInterfaceIdiom == .pad {
            return 30
        }
        #endif
        return (statusBarInset ?? max(safeAreaTop - 44, 0)) + 6
    }

    func body(content: Content) -> some View {
        scrollTracked(content)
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
                        topBar(progress)
                            .padding(.top, targetTop - geometry.frame(in: .global).minY)
                            .padding(.horizontal, Theme.Spacing.page)
                            .frame(width: pageWidth)
                    } else {
                        // 背板类顶栏（每日推荐）：背板顶须贴
                        // 屏幕上沿，同样按全局坐标归零。
                        topBar(progress)
                            .offset(y: -geometry.frame(in: .global).minY)
                    }
                }
            }
    }

    @ViewBuilder
    private func scrollTracked<Wrapped: View>(_ content: Wrapped) -> some View {
        if #available(iOS 18.0, macOS 15.0, *) {
            content.onScrollGeometryChange(for: CGFloat.self, of: { geometry in
                geometry.contentOffset.y + geometry.contentInsets.top
            }) { _, offset in
                // 英雄标题随内容 1:1 上移、滚出顶栏区后
                // 由顶栏小标题接管：标题顶边到达 140pt
                // 后起、60pt 行程内渐完，与系统大标题
                // 收进导航栏的时序一致。
                let titleTop = heroTitleTop ?? (min(pageWidth, 560) + 2)
                let start = titleTop - 140
                let value = min(max((offset - start) / 60, 0), 1)
                if abs(progress - value) > 0.005 {
                    progress = value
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

// MARK: - Immersive cover background

/// 详情页共用的沉浸背景（最初版口径）：第一首歌
/// 封面（歌手页为歌手图）全屏铺满、强模糊后压一
/// 层与明暗反向的罩保证文字可读，静态不动——滚
/// 动时背景不视差、不变模糊、不溶入，内容在它上
/// 面正常滚动。取色走同步种子（已驻留变体先行取
/// 色，首帧即封面色调；封面变化时 task 重新播种，
/// 背景与前景墨色同帧切换、不出两态不一致）。
/// 无封面时回退调色板渐变。网易版与 LX 版（QQ
/// 等）都走这里，入口不同、背景规则一致。「我的」
/// 页可要求强制深色或浅色背板：仍取封面色相与
/// 饱和度生成渐变，但亮度压入目标明暗区间并配
/// 同族压罩，同时回报同族前景；详情页默认不启用。
struct ArtistFusedBackground: View {
    let imageURL: URL?
    /// 背景明暗回报给页面：浅色封面为 true，
    /// 页面据此切 colorScheme 与 detailInk。
    @Binding var isLight: Bool
    /// 深色模式专用压暗（fix180，仅「我的」页传入）：
    /// 封面本身再浅也只生成深色渐变与深色压罩，
    /// 避免深色模式切入「我的」页时整页闪白。
    let forcesDarkBackdrop: Bool
    /// 浅色模式专用提亮（fix180，仅「我的」页传入）：
    /// 封面本身再深也只生成浅色渐变与浅色压罩，
    /// 与其它 tab 的浅色背板同明暗族，互切不跳变。
    let forcesLightBackdrop: Bool

    /// tab 过渡背板抵消位移（fix186）：本背板是
    /// 全部详情/推送页与「我的」页共用的封面渐变
    /// 背板，抵消下沉到本体一处收口——整栈微移
    /// 时背板反向抵消保持静止、只有内容层过渡；
    /// 非 tab 栈内呈现时环境默认 0、无影响。
    @Environment(\.tabBackdropCounterOffsetX) private var backdropCounterOffsetX

    @State private var colors: ArtworkColors = .fallback
    /// colors 当前对应的图片 URL：深浅切换只改
    /// forcesDarkBackdrop 时不重置调色板，避免种子
    /// 未驻留时短暂去饱和（fix180 复核建议）。
    @State private var paletteImageURL: URL?

    init(
        imageURL: URL?,
        isLight: Binding<Bool> = .constant(false),
        forcesDarkBackdrop: Bool = false,
        forcesLightBackdrop: Bool = false
    ) {
        self.imageURL = imageURL
        self._isLight = isLight
        self.forcesDarkBackdrop = forcesDarkBackdrop
        self.forcesLightBackdrop = forcesLightBackdrop
    }

    /// 实际参与渐变、压罩与前景回报的明暗。强制
    /// 深/浅时不看封面原始亮度，首帧即为目标明暗
    /// 族背板；两者同传时深色优先（调用方互斥传入）。
    /// QQ 式详情页背景（fix263）：详情页（未强制明暗）
    /// 用封面取色纯色底，列表直接排在取色底上，不再
    /// 叠全屏强模糊图；「我的」页强制明暗时保留原
    /// 模糊融合背板，不随本轮变化。
    private var isQQSolidStyle: Bool {
        !forcesDarkBackdrop && !forcesLightBackdrop
    }

    private var effectiveIsLight: Bool {
        if forcesDarkBackdrop { return false }
        if forcesLightBackdrop { return true }
        return colors.isLight
    }

    /// 回报给页面的明暗值：与 effectiveIsLight 同源，
    /// 强制深/浅时不回封面原始判定。
    private func reportedIsLight(paletteIsLight: Bool) -> Bool {
        if forcesDarkBackdrop { return false }
        if forcesLightBackdrop { return true }
        return paletteIsLight
    }

    /// 无封面（或封面未到）时的回退渐变：全页一条
    /// 连续封面色调渐变，顶部浓、向下渐淡，不切回
    /// 纯黑/纯灰，也没有色阶断层。
    private var gradientStops: [Gradient.Stop] {
        let h = colors.hue
        let sat = colors.saturation
        if effectiveIsLight {
            // 浅色模式强制提亮时，深色封面的原始亮度映射
            // 到 0.78–0.94 并收一档饱和度，再由下方浅色
            // 压罩继续提亮；色相仍来自封面。
            let top = forcesLightBackdrop
                ? min(max(colors.brightness * 0.55 + 0.45, 0.78), 0.94)
                : min(max(colors.brightness, 0.72), 0.94)
            let topSaturation = sat * (forcesLightBackdrop ? 0.72 : 0.9)
            let middleSaturation = sat * (forcesLightBackdrop ? 0.42 : 0.5)
            let bottomSaturation = sat * (forcesLightBackdrop ? 0.18 : 0.22)
            return [
                .init(color: Color(hue: h, saturation: topSaturation, brightness: top), location: 0),
                .init(color: Color(hue: h, saturation: middleSaturation, brightness: 0.96), location: 0.55),
                .init(color: Color(hue: h, saturation: bottomSaturation, brightness: 0.985), location: 1)
            ]
        }
        // 深色/中等亮度封面：顶部封顶压到 0.44，下半部再压深一档，
        // 保证白色小字（元数据、歌名副行）在整页都够对比度。
        // 「我的」页深色模式强制压暗时，浅色封面的原始亮度先
        // 映射到 0.24–0.36，再由下方深色压罩继续压暗；色相
        // 与饱和度仍来自封面，不退化成无色黑底。
        let top = forcesDarkBackdrop
            ? min(max(colors.brightness * 0.42, 0.24), 0.36)
            : min(max(colors.brightness, 0.28), 0.44)
        let topSaturation = forcesDarkBackdrop
            ? min(sat * 0.95, 0.82)
            : min(sat * 1.1, 0.9)
        let middleSaturation = sat * (forcesDarkBackdrop ? 0.78 : 0.8)
        let bottomSaturation = sat * (forcesDarkBackdrop ? 0.58 : 0.55)
        let middleBrightness = top * (forcesDarkBackdrop ? 0.72 : (isQQSolidStyle ? 0.84 : 0.68))
        let bottomBrightness = top * (forcesDarkBackdrop ? 0.48 : (isQQSolidStyle ? 0.70 : 0.42))
        return [
            .init(color: Color(hue: h, saturation: topSaturation, brightness: top), location: 0),
            .init(color: Color(hue: h, saturation: middleSaturation, brightness: middleBrightness), location: 0.5),
            .init(color: Color(hue: h, saturation: bottomSaturation, brightness: bottomBrightness), location: 1)
        ]
    }

    /// 可读性压罩。强制深色时比普通深色封面再深
    /// 一层，浅色封面图本身也不会把背板顶回近白。
    private var scrimStops: [Gradient.Stop] {
        if effectiveIsLight {
            if forcesLightBackdrop {
                return [
                    .init(color: .white.opacity(0.52), location: 0),
                    .init(color: .white.opacity(0.68), location: 1)
                ]
            }
            return [
                .init(color: .white.opacity(0.40), location: 0),
                .init(color: .white.opacity(0.58), location: 1)
            ]
        }
        if forcesDarkBackdrop {
            return [
                .init(color: .black.opacity(0.60), location: 0),
                .init(color: .black.opacity(0.74), location: 1)
            ]
        }
        return [
            .init(color: .black.opacity(0.36), location: 0),
            .init(color: .black.opacity(0.56), location: 1)
        ]
    }

    /// 背景源图：首帧种子图（#123 zoom 口径）作占位，
    /// 源卡片已驻留的同图位图先行模糊上屏，主图就绪
    /// 后占位自动移出，不与主图双层叠加不透明度。
    private func fieldImage(url: URL) -> some View {
        // 解码档 256（build-164 内存削减）：背景以 1/12 尺寸
        // 渲染+强模糊再放大，256px 源图与 1024px 无视觉差，
        // 本档解码与栅格成本显著下降；取色仍走默认档，
        // 其驻留不变（多档并存，净增本档小图）。
        CachedAsyncImage(
            url: url.absoluteString.resizedImageURL(1024) ?? url,
            animated: false, maxPixelSize: 256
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

                if let imageURL, !isQQSolidStyle {
                    // 封面全屏强模糊：1/12 分辨率渲染 +
                    // 半径 15 模糊 + drawingGroup 栅格化
                    // 再放大，等效半径 180，只留封面色
                    // 调不留可辨图像；1024px 源图在该
                    // 模糊下与全分辨率无视觉差，解码与
                    // 滚动帧成本都低。背景静态栅格化，
                    // 滚动时不重绘、不滤波。
                    fieldImage(url: imageURL)
                        .frame(width: geometry.size.width / 12, height: geometry.size.height / 12)
                        .clipped()
                        .blur(radius: 15)
                        .drawingGroup()
                        .scaleEffect(12 * 1.3)
                        .brightness(forcesDarkBackdrop ? -0.12 : (forcesLightBackdrop ? 0.12 : 0))
                        .saturation(forcesDarkBackdrop || forcesLightBackdrop ? 1.05 : 1.15)
                } else if let imageURL, isQQSolidStyle {
                    DetailScrollBlurAura(
                        imageURL: imageURL,
                        isLight: effectiveIsLight,
                        size: geometry.size
                    )
                }

                // QQ 纯色底不叠压罩：取色渐变本身已按
                // 明暗封顶保证对比度，列表区保持纯色。
                if !isQQSolidStyle {
                // 可读性压罩：浅色封面罩白、深色封面罩
                // 黑，向下渐重，整页文字（标题、元数
                // 据、歌名副行）都有足够对比度；不产
                // 生任何横向分界。
                LinearGradient(
                    stops: scrimStops,
                    startPoint: .top,
                    endPoint: .bottom
                )
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipped()
        }
        // 背景层单独忽略安全区：封面图铺满屏幕四边、
        // 顶部不留白边；内容层与顶栏不受影响、留在安全区内。
        .ignoresSafeArea()
        // 背板抵消位移（fix186）：先横向扩边 20pt
        // （≥ 整栈最大微移 16pt）再反向抵消，位移
        // 全程不露底色边带；渐变纵向分布、封面强
        // 模糊，扩边无视觉差。
        .padding(.horizontal, -20)
        .offset(x: backdropCounterOffsetX)
        .allowsHitTesting(false)
        .gatedAnimation(Theme.Animation.emphasis, value: colors)
        .gatedAnimation(Theme.Animation.emphasis, value: isLight)
        .gatedAnimation(Theme.Animation.emphasis, value: forcesDarkBackdrop)
        .gatedAnimation(Theme.Animation.emphasis, value: forcesLightBackdrop)
        .onChange(of: forcesDarkBackdrop) { _, _ in
            // App 深浅切换同帧同步回报值（下方 task 也会
            // 因 id 变化重跑取色，但回报先行一步，页面与
            // 迷你栏不残留上一外观的前景判定）。
            isLight = reportedIsLight(paletteIsLight: colors.isLight)
        }
        .onChange(of: forcesLightBackdrop) { _, _ in
            isLight = reportedIsLight(paletteIsLight: colors.isLight)
        }
        // task id 纳入两个强制标记：App 深浅切换时取消
        // 旧取色任务重跑，旧任务 await 后不会用切换前
        // 捕获的标记覆盖 onChange 刚同步的回报值。
        .task(id: "\(imageURL?.absoluteString ?? "none")-\(forcesDarkBackdrop)-\(forcesLightBackdrop)") {
            // 仅图片变化时重置调色板；深浅切换时 colors
            // 仍是当前封面的取色，直接按新明暗口径重算
            // 渐变，不短暂去饱和。
            if paletteImageURL != imageURL {
                colors = .fallback
            }
            isLight = reportedIsLight(paletteIsLight: colors.isLight)
            guard let imageURL else {
                paletteImageURL = nil
                return
            }
            // 已驻留变体先行取色：转场首帧背景即封面色调，
            // 不先灰后彩（#123 zoom 口径）。
            if let seed = ImageCache.shared.cachedImageVariant(for: imageURL) {
                let palette = ArtworkPalette.extract(from: seed, cacheKey: imageURL.absoluteString)
                colors = palette
                paletteImageURL = imageURL
                isLight = reportedIsLight(paletteIsLight: palette.isLight)
            }
            guard let image = await ImageCache.shared.image(for: imageURL),
                  !Task.isCancelled else { return }
            let palette = ArtworkPalette.extract(from: image, cacheKey: imageURL.absoluteString)
            // 动画由视图层 gatedAnimation 驱动（Reduce
            // Motion 开时近瞬时），此处只赋值。
            colors = palette
            paletteImageURL = imageURL
            isLight = reportedIsLight(paletteIsLight: palette.isLight)
        }
    }
}

/// 详情页随滚动联动的顶部模糊光晕（Apple Music 式）：
/// - 静止/微滑时在顶部保留封面强模糊光晕并向下渐融进取色底；
/// - 下拉时同步弹性放大，不露白边；
/// - 上滑进入列表区（100–360pt）后平滑淡出，只留干净底色。
/// 仅本子视图读取 DetailScrollAuraState，详情页 body 与曲目列表不随滚动重算。
private struct DetailScrollBlurAura: View {
    let imageURL: URL
    let isLight: Bool
    let size: CGSize

    @Environment(\.detailScrollAuraState) private var scrollAura

    var body: some View {
        let offsetY = scrollAura?.offsetY ?? 0
        let fade = 1 - min(max((offsetY - 100) / 260, 0), 1)
        if fade > 0.002 {
            let pullScale: CGFloat = offsetY < 0 ? 1 + min(-offsetY / 360, 0.25) : 1
            let driftY: CGFloat = offsetY > 0 ? -min(offsetY * 0.18, 56) : 0

            ZStack {
                CachedAsyncImage(
                    url: imageURL.absoluteString.resizedImageURL(1024) ?? imageURL,
                    animated: false,
                    maxPixelSize: 256
                ) {
                    if let seed = ImageCache.shared.cachedImageVariant(for: imageURL) {
                        Image(platformImage: seed)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    } else {
                        Color.clear
                    }
                }
                .frame(width: max(size.width / 12, 1), height: max(size.height / 12, 1))
                .clipped()
                .blur(radius: 15)
                .drawingGroup()
                .scaleEffect(12 * 1.3)
                .saturation(1.22)
            }
            .frame(width: size.width, height: size.height)
            .overlay(isLight ? Color.white.opacity(0.22) : Color.black.opacity(0.20))
            .scaleEffect(pullScale, anchor: .top)
            .clipped()
            .offset(y: driftY)
            .mask {
                LinearGradient(
                    stops: [
                        .init(color: .black, location: 0),
                        .init(color: .black.opacity(0.78), location: 0.28),
                        .init(color: .black.opacity(0.22), location: 0.56),
                        .init(color: .clear, location: 0.76)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
            .opacity(fade)
        }
    }
}

// MARK: - Hero

/// 下拉封面放大回弹（fix263，QQ 式）：Hero 顶边被
/// 下拉过顶时按过顶距离等比放大（锚点顶部），松手
/// 随滚动回弹自然恢复；正常滚动不放大。只读全局
/// 帧位置，不参与布局，不拦截手势。
struct DetailOverscrollZoomModifier: ViewModifier {
    @Environment(\.detailScrollAuraState) private var scrollAura
    @State private var height: CGFloat = 400

    func body(content: Content) -> some View {
        let pull = min(max(-(scrollAura?.offsetY ?? 0), 0), 220)
        let scale = 1 + pull / max(height, 1)
        content
            .scaleEffect(scale, anchor: .top)
            .offset(y: -pull)
            .background {
                GeometryReader { geometry in
                    Color.clear
                        .onAppear { height = geometry.size.height }
                        .onChange(of: geometry.size.height) { _, newValue in
                            height = newValue
                        }
                }
            }
    }
}

extension View {
    func detailOverscrollZoom() -> some View {
        modifier(DetailOverscrollZoomModifier())
    }
}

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

    @Environment(\.detailInk) private var ink
    @Environment(\.colorScheme) private var colorScheme

    /// 突出播放钮前景：永远与钮面色（ink）反着来，
    /// 浅底黑钮白图标、深底白钮黑图标，不出现同色不可读。
    private var onInk: Color { colorScheme == .light ? .white : .black }

    /// 照片压罩色：浅色照片罩白、深色罩黑，
    /// 让大名与顶栏图标在照片上也可读，且底部与背景同调融合。
    private var scrim: Color { colorScheme == .light ? .white : .black }

    private var photoHeight: CGFloat { isCompact ? 530 : 520 }

    var body: some View {
        if isCompact {
            compactBody
        } else {
            padBody
        }
    }

    /// iPad regular（照 Apple Music 图1）：歌手大图全幅
    /// 通顶渐隐，歌手名居中压图，i + 大播放圆钮 + 星星
    /// 居中一行；副信息/计数不压图（简介 sheet 内可见）。
    private var padBody: some View {
        ZStack(alignment: .bottom) {
            photo
            VStack(spacing: Theme.Spacing.md) {
                Text(name)
                    .font(AppFont.font(size: 34, weight: .black))
                    .lineLimit(2)
                    .minimumScaleFactor(0.6)
                    .multilineTextAlignment(.center)
                heroButtonRow
                    .padding(.top, Theme.Spacing.lg)
            }
            .frame(width: max(0, min(620, width) - 48))
            .padding(.horizontal, Theme.Spacing.wide)
            .padding(.bottom, 36)
        }
        .frame(width: width, height: photoHeight)
        .foregroundStyle(ink)
    }

    private var compactBody: some View {
        ZStack(alignment: .bottom) {
            photo
            // 大名、副信息与三圆钮在正常位置随内容
            // 一起滚动（无形变、无位置淡出联动）：
            // 滚出顶栏区后由顶栏小标题接管。
            VStack(spacing: Theme.Spacing.md) {
                Text(name)
                    .font(AppFont.font(size: 42, weight: .black))
                    .lineLimit(2)
                    .minimumScaleFactor(0.6)
                    .multilineTextAlignment(.center)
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
                }
                heroButtonRow
                    .padding(.top, Theme.Spacing.lg)
            }
            .frame(width: max(0, min(620, width) - 48))
            .padding(.horizontal, Theme.Spacing.wide)
            .padding(.bottom, 30)
        }
        .frame(width: width, height: photoHeight)
        .foregroundStyle(ink)
    }

    /// 头图纯展示（fix184）：不再点按查看大图。
    private var photo: some View {
        ZStack {
            if imageURL == nil {
                Image(systemName: "music.note")
                    .font(.system(size: 72, weight: .light))
                    .foregroundColor(ink.opacity(0.45))
                    .offset(y: -70)
            }

            // 清晰照片全幅铺开，静态不动，底部用
            // alpha 渐隐融进沉浸背景，不留矩形下
            // 边缘；滚动时照片随内容正常滚出。
            CachedAsyncImage(url: imageURL, animated: false) {
                Color.clear
            }
            .frame(width: width, height: photoHeight)
            .clipped()

            photoScrims
        }
        .frame(width: width, height: photoHeight)
        .clipped()
        // 照片与压暗渐变整组一起渐隐：任何一层单独
        // 留下硬下边缘，都会在 Hero 与内容区之间
        // 形成一条看得见的分界线。
            .mask { photoMask }
            .contentShape(Rectangle())
            .detailOverscrollZoom()
    }

    /// 照片底部融合 mask：多段缓出渐隐融进沉浸背景，
    /// 消除底边横向分界线。
    private var photoMask: some View {
        LinearGradient(
            stops: [
                .init(color: .black, location: 0),
                .init(color: .black, location: 0.48),
                .init(color: .black.opacity(0.68), location: 0.66),
                .init(color: .black.opacity(0.28), location: 0.82),
                .init(color: .black.opacity(0.07), location: 0.92),
                .init(color: .clear, location: 0.985)
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    /// 照片压罩组：顶部压罩保证状态栏/顶栏可读，
    /// 底部再压一层让大名和玻璃圆钮从照片里浮出
    /// 来；压罩色随照片明暗自适应（浅照片罩白、
    /// 深照片罩黑），不再一律压黑把浅色照片底部
    /// 弄脏。左右边缘轻微压罩，照片两侧也和背景
    /// 融合。
    private var photoScrims: some View {
        Group {
            LinearGradient(
                stops: [
                    .init(color: scrim.opacity(0.30), location: 0),
                    .init(color: .clear, location: 0.30),
                    .init(color: .clear, location: 0.54),
                    .init(color: scrim.opacity(0.42), location: 1)
                ],
                startPoint: .top,
                endPoint: .bottom
            )

            LinearGradient(
                stops: [
                    .init(color: scrim.opacity(0.18), location: 0),
                    .init(color: .clear, location: 0.16),
                    .init(color: .clear, location: 0.84),
                    .init(color: scrim.opacity(0.18), location: 1)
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
                    .font(.system(size: isCompact ? 24 : 28, weight: .bold))
                    .foregroundStyle(onInk)
                    .frame(width: isCompact ? 60 : 72, height: isCompact ? 60 : 72)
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
                    .font(.system(size: isCompact ? 19 : 21, weight: .semibold))
                    .foregroundStyle(ink)
                    .frame(width: isCompact ? 46 : 52, height: isCompact ? 46 : 52)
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
                    .font(.system(size: isCompact ? 24 : 28, weight: .bold))
                    .foregroundColor(onInk)
                    .frame(width: isCompact ? 60 : 72, height: isCompact ? 60 : 72)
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
                    .font(.system(size: isCompact ? 19 : 21, weight: .semibold))
                    .foregroundColor(ink)
                    .frame(width: isCompact ? 46 : 52, height: isCompact ? 46 : 52)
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
            resolvedCount = await LXCatalogService.albumSongCount(source: .wy, albumID: String(album.id))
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
            resolvedCount = await LXCatalogService.albumSongCount(source: .wy, albumID: String(album.id))
        }
    }
}


// MARK: - iPad latest release + ranking (Apple Music 图1)

/// iPad「最新发行」左列：标题 + 大封面 + 日期/专辑名/
/// 曲目数。日期与曲目数取不到不显示，不编。
struct ArtistPadLatestRelease: View {
    @Environment(\.detailInk) private var ink

    let album: AlbumSummary
    var artistDestination: Destination? = nil

    @State private var resolvedCount: Int?

    private var displayCount: Int? {
        album.size > 0 ? album.size : resolvedCount
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
            Text("最新发行")
                .font(AppFont.font(size: 17, weight: .bold))
                .foregroundColor(ink)
            NavigationLink(value: Destination.album(album.id)) {
                HStack(alignment: .top, spacing: Theme.Spacing.xl) {
                    CachedAsyncImage(url: album.picUrl?.resizedImageURL(384))
                        .frame(width: 152, height: 152)
                        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous)
                                .strokeBorder(ink.opacity(0.10), lineWidth: 0.8)
                        )
                        .shadow(color: .black.opacity(0.25), radius: 10, y: 6)
                        .libraryZoomSource(Destination.album(album.id).zoomSourceID)
                    VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                        if album.publishTime > 0 {
                            Text(Formatters.date(fromMS: album.publishTime))
                                .font(AppFont.font(size: 12))
                                .foregroundColor(ink.opacity(0.62))
                        }
                        Text(album.name)
                            .font(AppFont.font(size: 14, weight: .semibold))
                            .foregroundColor(ink)
                            .lineLimit(3)
                            .multilineTextAlignment(.leading)
                        if let count = displayCount {
                            Text("\(count) 首歌曲")
                                .font(AppFont.font(size: 12))
                                .foregroundColor(ink.opacity(0.62))
                        }
                    }
                    .padding(.top, Theme.Spacing.sm)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.interactiveCard)
            .collectionContextMenu(.netEaseAlbum(album, artistDestination: artistDestination))
        }
        .task(id: album.id) {
            guard album.size <= 0 else { return }
            resolvedCount = await LXCatalogService.albumSongCount(source: .wy, albumID: String(album.id))
        }
    }
}

/// iPad「歌曲排行」横滑：三行一列横向滚动，行面为
/// 封面 + 歌名 + 专辑·年份 + •••（年份由调用方按
/// 专辑数据匹配，取不到只显示专辑名，不编年份）。
struct ArtistPadRankingSection: View {
    @Environment(\.detailInk) private var ink

    let tracks: [Track]
    /// 与 tracks 等长的行副标题（专辑名或专辑·年份）。
    let subtitles: [String]
    var destination: Destination? = nil
    var currentKey: String? = nil
    let onPlay: (Int) -> Void
    let onToggleFavorite: (Track) -> Void

    private var columns: [[Int]] {
        stride(from: 0, to: tracks.count, by: 3).map { start in
            Array(start..<min(start + 3, tracks.count))
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
            ArtistSectionTitle(title: "歌曲排行", destination: destination)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: Theme.Spacing.xxl) {
                    ForEach(Array(columns.enumerated()), id: \.offset) { column in
                        VStack(spacing: 0) {
                            ForEach(column.element, id: \.self) { index in
                                ArtistPadRankingRow(
                                    track: tracks[index],
                                    subtitle: index < subtitles.count ? subtitles[index] : tracks[index].album.name,
                                    isCurrent: tracks[index].playbackKey == currentKey,
                                    onPlay: { onPlay(index) },
                                    onToggleFavorite: { onToggleFavorite(tracks[index]) }
                                )
                                if index != column.element.last {
                                    Divider()
                                        .padding(.leading, 56)
                                }
                            }
                        }
                        .frame(width: 360)
                    }
                }
                .padding(.trailing, Theme.Spacing.page)
            }
        }
    }
}

private struct ArtistPadRankingRow: View {
    @Environment(\.detailInk) private var ink

    let track: Track
    let subtitle: String
    var isCurrent = false
    let onPlay: () -> Void
    let onToggleFavorite: () -> Void

    @State private var showCredits = false
    @State private var showDownloadOptions = false

    var body: some View {
        HStack(spacing: Theme.Spacing.md) {
            CachedAsyncImage(url: track.album.picUrl?.resizedImageURL(160), animated: false, maxPixelSize: 160)
                .frame(width: 44, height: 44)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(track.name)
                    .font(AppFont.font(size: 15, weight: isCurrent ? .bold : .medium))
                    .foregroundColor(isCurrent ? .accentColor : ink)
                    .lineLimit(1)
                if !subtitle.isEmpty {
                    Text(subtitle)
                        .font(AppFont.font(size: 12))
                        .foregroundColor(ink.opacity(0.58))
                        .lineLimit(1)
                }
            }
            Spacer(minLength: Theme.Spacing.sm)
            Menu {
                TrackMenuContent(
                    track: track,
                    isFavorite: { TrackFavoriteAction.isLiked(track) },
                    onToggleFavorite: { onToggleFavorite() },
                    onAddToPlaylist: { PlayerService.shared.addToQueue([track]) },
                    onShowCredits: { showCredits = true },
                    onDownload: downloadAction
                ) {
                    EmptyView()
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(ink.opacity(0.55))
                    .frame(width: 36, height: 44)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
        }
        .frame(height: 56)
        .contentShape(Rectangle())
        .onTapGesture { onPlay() }
        .sheet(isPresented: $showCredits) {
            TrackCreditsSheet(track: track)
        }
        .sheet(isPresented: $showDownloadOptions) {
            DownloadOptionsSheet(tracks: [track])
        }
    }

    private var downloadAction: (@MainActor () -> Void)? {
        #if os(iOS)
        return { showDownloadOptions = true }
        #else
        return nil
        #endif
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
                    CachedAsyncImage(url: imageURL, maxPixelSize: 384)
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
    /// nil 时顶栏不渲染分享键（听歌排行/推荐详情等无分享
    /// 内容的页面，2026-12-28）。
    var shareContent: OfficialShareContent? = nil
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

    /// iPad 下滑不出现顶部小标题（2026-12-25 定版）。
    private var isPadIdiom: Bool {
        #if os(iOS)
        return UIDevice.current.userInterfaceIdiom == .pad
        #else
        return false
        #endif
    }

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
        // 命中区只收栏体本身（2026-12-19 详情页滚动
        // 治理）：旧写法 maxHeight .infinity 把顶栏
        // 帧撑满整屏，overlay 命中范围随之放大，栏
        // 下区域起手纵滑有被顶栏层吃掉的风险；栏体
        // 高 44（legacy 菜单展开时随内容增高），背板
        // 仍以 background 对齐栏顶向上溢出绘制，视觉
        // 与顶栏几何不变。
        .frame(maxWidth: .infinity, alignment: .top)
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
            // 背板在折叠行程前段快速到位（行内容滚到
            // 栏下之前磨砂已全），小标题随后渐入。
            .opacity(min(collapseProgress * 1.4, 1))
            .offset(y: -topExtension)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    /// 折叠标题：英雄标题滚出顶栏区后居中渐显，
    /// 搜索展开时让位搜索框。标题入流排在返回钮与
    /// 右侧胶囊之间、占满中间自由空间，长标题自动
    /// 折到第二行（最多两行、居中），与两侧玻璃控
    /// 件各留 8pt 间距，永不被控件遮挡或截断
    /// （#85 第 7 项）。两行总高约 38pt，仍在 44pt
    /// 栏高内，渐隐带无需适配。
    private var collapsedTitle: some View {
        let t = min(max((collapseProgress - 0.3) / 0.7, 0), 1)
        let eased = t * t * (3 - 2 * t)
        return Text(title)
            .font(AppFont.font(size: 15, weight: .semibold))
            .foregroundStyle(ink)
            .lineLimit(2)
            .multilineTextAlignment(.center)
            .lineSpacing(1)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, Theme.Spacing.md)
            .opacity(searchExpanded || isPadIdiom ? 0 : eased)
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
            if shareContent != nil {
                nativeShareButton
            }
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
        .frame(width: shareContent == nil ? 88 : 132, height: 44)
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
    @ViewBuilder
    private var nativeShareButton: some View {
        if let shareContent {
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
            if shareContent != nil {
                shareButton
            }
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
        .frame(width: shareContent == nil ? 88 : 132, height: 44)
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
        if let shareContent {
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
            .scrollBounceBehavior(.always)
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
            .scrollBounceBehavior(.always)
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

#if os(iOS)
/// UIImage.Orientation 到 CGImagePropertyOrientation 的
/// 映射，供 ArtworkPalette 取色时校正图片方向（原定义
/// 随联动块误删后恢复，定义全仓仅此一处）。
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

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

    @ViewBuilder
    func body(content: Content) -> some View {
        #if os(iOS)
        if #available(iOS 26.0, *) {
            GlassEffectContainer {
                content
                    .glassEffect(interactive ? .regular.interactive() : .regular, in: shape)
            }
        } else {
            content.background(.regularMaterial, in: shape)
        }
        #elseif os(macOS)
        if #available(macOS 26.0, *) {
            GlassEffectContainer {
                content
                    .glassEffect(interactive ? .regular.interactive() : .regular, in: shape)
            }
        } else {
            content.background(.ultraThinMaterial, in: shape)
        }
        #else
        content.background(.ultraThinMaterial, in: shape)
        #endif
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
    /// 详情页顶栏锚定状态栏顶：与 `.padding(.top, 6)` 叠加
    /// 使用，顶栏落在状态栏下方 6pt 的正常行位。
    func detailTopBarAnchored(safeAreaTop: CGFloat) -> some View {
        modifier(DetailTopBarAnchorModifier(safeAreaTop: safeAreaTop))
    }

    /// 详情页顶栏折叠宿主（性能治理，审计 #1）：折叠进度
    /// 收进修饰符内部 @State 并由修饰符自己以 overlay 渲染
    /// 顶栏，滚动每帧只重算顶栏子树，页面 body 与曲目列表
    /// 不再随滚动帧整页重算。进度计算式与原口径一致：以
    /// 封面高度（min(pageWidth, 560)）为标尺，滚到封面
    /// 45% 起、190pt 内渐完。挂在详情页 ScrollView 上，
    /// 与 detailFullBleedScroll 叠加使用。positionsTopBar
    /// 为 true 时宿主负责顶栏定位：按全局坐标把顶栏钉在
    /// 状态栏顶 +6、水平 16、页宽（与 #120 前「安全区
    /// 顶 +6 再锚定上移」的落点一致）；false 时顶栏
    /// 构建方自理定位，宿主只把其上沿归零到屏幕上沿
    /// （每日推荐的渐隐背板）。
    func detailTopBarCollapseHost<TopBar: View>(
        pageWidth: CGFloat,
        safeAreaTop: CGFloat,
        positionsTopBar: Bool = true,
        @ViewBuilder topBar: @escaping (CGFloat) -> TopBar
    ) -> some View {
        modifier(DetailTopBarHostModifier(
            pageWidth: pageWidth,
            safeAreaTop: safeAreaTop,
            positionsTopBar: positionsTopBar,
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
    @ViewBuilder let topBar: (CGFloat) -> TopBar

    /// 折叠进度只活在宿主内部：滚动帧只失效顶栏子树。
    @State private var progress: CGFloat = 0
    @Environment(\.detailTopBarInset) private var statusBarInset

    /// 顶栏目标行位（屏幕坐标）：状态栏顶 +6。注入值
    /// 缺失时以页面安全区顶减导航栏高 44 兜底（隐藏
    /// 导航栏的详情页安全区顶含导航栏贡献）。
    private var targetTop: CGFloat {
        (statusBarInset ?? max(safeAreaTop - 44, 0)) + 6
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
                            .padding(.horizontal, 16)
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
    private func scrollTracked(_ content: Content) -> some View {
        if #available(iOS 18.0, macOS 15.0, *) {
            content.onScrollGeometryChange(for: CGFloat.self, of: { geometry in
                geometry.contentOffset.y + geometry.contentInsets.top
            }) { _, offset in
                let coverHeight = min(pageWidth, 560)
                // 完成区间放宽：滚到封面 45% 起、190pt 内
                // 渐完，交叉淡化更从容（系统设置式口径）。
                let start = coverHeight * 0.45
                let value = min(max((offset - start) / 190, 0), 1)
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

// MARK: - Hero scroll parallax (build128)

extension View {
    /// 详情页头部大图滚动视差（build128，照用户 Apple Music
    /// 视频量测）：背景层（ArtistFusedBackground）固定不动，
    /// 头部大图随上滑以慢于内容的速度上移、缩小并淡入背景，
    /// 下拉过冲时大图拉伸放大。只变换大图层本身，标题、
    /// 按钮等控件不参与（只动背景不动控件）。
    func detailHeroParallax() -> some View {
        modifier(DetailHeroParallaxModifier())
    }
}

/// 滚动进度只活在本修饰符内部 @State（#120 性能口径）：
/// 每帧只重算大图子树（图层变换），页面 body 与曲目列表
/// 不随滚动帧重算；背景层已 drawingGroup 栅格化，不重绘。
private struct DetailHeroParallaxModifier: ViewModifier {
    /// 大图在滚动坐标系中的当前上沿与静止基线之差驱动
    /// 全部变换；基线在首帧量得（大图静止位置），与页面
    /// 顶部 inset 补偿无关。
    @State private var minY: CGFloat?
    @State private var baseline: CGFloat?
    @State private var height: CGFloat = 0

    private var delta: CGFloat {
        guard let minY, let baseline else { return 0 }
        return minY - baseline
    }

    /// 上滑淡出进度：滚过约 62% 大图高时完全淡入背景
    /// （视频中大图在标题折叠完成前已消失）。
    private var fadeProgress: CGFloat {
        guard height > 0, delta < 0 else { return 0 }
        return min(-delta / (height * 0.62), 1)
    }

    private var scale: CGFloat {
        if delta > 0 {
            // 下拉过冲：大图拉伸放大（视频 f024/f030），
            // 过冲量封顶防失控。
            return 1 + min(delta / max(height, 1), 0.55) * 0.9
        }
        return 1 - 0.16 * fadeProgress
    }

    private var offsetY: CGFloat {
        // 视差补偿：大图上移速度约为内容 58%，
        // 补偿量封顶避免大图与标题区脱节重叠。
        guard delta < 0 else { return 0 }
        return min(-delta * 0.42, height * 0.30)
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 18.0, macOS 15.0, *) {
            // 先量后变换：几何量测挂在变换之前，
            // 量得的恒为布局帧，不被自身缩放/偏移污染。
            content
                .onGeometryChange(for: CGRect.self) { proxy in
                    proxy.frame(in: .scrollView(axis: .vertical))
                } action: { frame in
                    if baseline == nil { baseline = frame.minY }
                    if abs((minY ?? frame.minY) - frame.minY) > 0.5 {
                        minY = frame.minY
                    }
                    if abs(height - frame.height) > 0.5 {
                        height = frame.height
                    }
                }
                .scaleEffect(scale, anchor: UnitPoint(x: 0.5, y: 0.32))
                .offset(y: offsetY)
                .opacity(1 - fadeProgress)
                .allowsHitTesting(fadeProgress < 0.5)
        } else {
            // 旧系统无滚动几何量测：大图保持原样随内容滚动。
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

// MARK: - Photo-fused page background

/// 所有歌手详情页共用的背景：由当前歌手照片生成。
/// 照片模糊铺满整页给页面染色，取色渐变垫底，再压一层深色融合，
/// Hero 里的清晰照片底部渐隐到这层背景上，没有矩形边界、
/// 没有固定色背景。网易版与 LX 版（QQ 等）
/// 都走这里，入口不同、背景规则一致。
struct ArtistFusedBackground: View {
    let imageURL: URL?
    /// 背景明暗回报给页面：浅色封面为 true，
    /// 页面据此切 colorScheme 与 detailInk。
    @Binding var isLight: Bool

    @State private var colors: ArtworkColors = .fallback

    init(imageURL: URL?, isLight: Binding<Bool> = .constant(false)) {
        self.imageURL = imageURL
        self._isLight = isLight
    }

    /// 全页一条连续渐变：顶部封面色浓、向下渐淡融入，
    /// 但全页保持封面色调，不切回纯黑/纯灰，也没有色阶断层。
    private var gradientStops: [Gradient.Stop] {
        let h = colors.hue
        let sat = colors.saturation
        if colors.isLight {
            let top = min(max(colors.brightness, 0.72), 0.94)
            return [
                .init(color: Color(hue: h, saturation: sat * 0.9, brightness: top), location: 0),
                .init(color: Color(hue: h, saturation: sat * 0.5, brightness: 0.96), location: 0.55),
                .init(color: Color(hue: h, saturation: sat * 0.22, brightness: 0.985), location: 1)
            ]
        }
        // 深色/中等亮度封面：顶部封顶压到 0.44，下半部再压深一档，
        // 保证白色小字（元数据、歌名副行）在整页都够对比度。
        let top = min(max(colors.brightness, 0.28), 0.44)
        return [
            .init(color: Color(hue: h, saturation: min(sat * 1.1, 0.9), brightness: top), location: 0),
            .init(color: Color(hue: h, saturation: sat * 0.8, brightness: top * 0.68), location: 0.5),
            .init(color: Color(hue: h, saturation: sat * 0.55, brightness: top * 0.42), location: 1)
        ]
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
                    // 首帧种子图（#123 zoom 口径）作占位：源卡片
                    // 已驻留的同图位图先行模糊上屏，主图就绪后
                    // 占位自动移出，不与主图双层叠加不透明度。
                    CachedAsyncImage(
                        url: imageURL.absoluteString.resizedImageURL(1024) ?? imageURL,
                        animated: false
                    ) {
                        if let seed = ImageCache.shared.cachedImageVariant(for: imageURL) {
                            Image(platformImage: seed)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                        } else {
                            Color.clear
                        }
                    }
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .clipped()
                    .blur(radius: 90)
                    .saturation(1.15)
                    .opacity(0.62)
                    .drawingGroup()
                    .scaleEffect(1.3)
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
        .animation(.easeInOut(duration: 0.5), value: colors)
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
            withAnimation(.easeInOut(duration: 0.5)) {
                colors = palette
                isLight = palette.isLight
            }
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
            VStack(spacing: 8) {
                Text(name)
                    .font(AppFont.font(size: 42, weight: .black))
                    .lineLimit(2)
                    .minimumScaleFactor(0.6)
                    .multilineTextAlignment(.center)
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
                heroButtonRow
                .padding(.top, 10)
            }
            .frame(width: max(0, min(620, width) - 48))
            .padding(.horizontal, 24)
            .padding(.bottom, 30)
        }
        .frame(width: width, height: photoHeight)
        .foregroundStyle(ink)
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

                // 顶部压罩保证状态栏/顶栏可读，底部再压一层
                // 让大名和玻璃圆钮从照片里浮出来；压罩色随
                // 照片明暗自适应（浅照片罩白、深照片罩黑），
                // 不再一律压黑把浅色照片底部弄脏。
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

                // 左右边缘轻微压罩，照片两侧也和背景融合。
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
            .frame(width: width, height: photoHeight)
            .clipped()
            // 照片与压暗渐变整组一起渐隐：任何一层单独
            // 留下硬下边缘，都会在 Hero 与内容区之间
            // 形成一条看得见的分界线。
            .mask {
                LinearGradient(
                    stops: [
                        .init(color: .black, location: 0),
                        .init(color: .black, location: 0.55),
                        .init(color: .black.opacity(0.45), location: 0.78),
                        .init(color: .clear, location: 1)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
            .contentShape(Rectangle())
            // build128 滚动视差：只变换照片层，上滑缩小
            // 淡入固定背景、下拉过冲拉伸；大名与三圆钮
            // 在外层 ZStack，不随照片变换（只动背景
            // 不动控件）。
            .detailHeroParallax()
        }
        .buttonStyle(.plain)
        .accessibilityLabel("查看艺人封面")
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
        HStack(spacing: 4) {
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
        HStack(alignment: .firstTextBaseline, spacing: 4) {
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
        .background(.ultraThinMaterial, in: Capsule())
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
            HStack(spacing: 14) {
                CachedAsyncImage(url: album.picUrl?.resizedImageURL(256))
                    .frame(width: 96, height: 96)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(ink.opacity(0.12), lineWidth: 0.8)
                    )
                    .libraryZoomSource(Destination.album(album.id).zoomSourceID)
                VStack(alignment: .leading, spacing: 4) {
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
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(ink.opacity(0.45))
            }
            .padding(14)
            .background(ink.opacity(0.08), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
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
            VStack(alignment: .leading, spacing: 8) {
                CachedAsyncImage(url: album.picUrl?.resizedImageURL(384))
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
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
                VStack(spacing: 14) {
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
                        .padding(.vertical, 4)
                    Text(brief?.isEmpty == false ? brief! : String(localized: "暂无艺人简介"))
                        .font(AppFont.font(size: 15))
                        .lineSpacing(5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(24)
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

    private var spring: Animation { .spring(response: 0.45, dampingFraction: 0.85) }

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
            .fill(.ultraThinMaterial.opacity(0.55))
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
            .opacity(collapseProgress)
            .offset(y: -topExtension)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    /// 折叠标题：滚过封面区后居中渐显（smoothstep 交叉
    /// 淡化、末段才完全显现，与 tab 头部同曲线），搜索
    /// 展开时让位搜索框。标题入流排在返回钮与右侧胶囊
    /// 之间、占满中间自由空间，长标题自动折到第二行
    /// （最多两行、居中），与两侧玻璃控件各留 8pt 间距，
    /// 永不被控件遮挡或截断（#85 第 7 项）。两行总高
    /// 约 38pt，仍在 44pt 栏高内，渐隐带无需适配。
    private var collapsedTitle: some View {
        let t = min(max((collapseProgress - 0.35) / 0.65, 0), 1)
        let eased = t * t * (3 - 2 * t)
        return Text(title)
            .font(AppFont.font(size: 15, weight: .semibold))
            .foregroundStyle(ink)
            .lineLimit(2)
            .multilineTextAlignment(.center)
            .lineSpacing(1)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 8)
            .opacity(searchExpanded ? 0 : eased)
            .allowsHitTesting(false)
            .accessibilityHidden(collapseProgress < 0.5)
    }

    // MARK: Native Liquid Glass top bar (iOS/macOS 26)

    @available(iOS 26.0, macOS 26.0, *)
    private var nativeTopBar: some View {
        GlassEffectContainer(spacing: 10) {
            HStack(spacing: 10) {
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
        HStack(spacing: 0) {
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
        HStack(spacing: 8) {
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
        .padding(.horizontal, 14)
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

            VStack(alignment: .trailing, spacing: 10) {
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
        HStack(spacing: 10) {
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
        .animation(.spring(response: 0.32, dampingFraction: 0.86), value: showMenu)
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
        HStack(spacing: 0) {
            searchButton
            shareButton
            Button {
                withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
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
        HStack(spacing: 8) {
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
        .padding(.leading, 14)
        .padding(.trailing, 14)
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
        VStack(spacing: 0) {
            ForEach(menuItems) { item in
                if item.showsDividerBefore {
                    Divider()
                        .overlay(ink.opacity(0.14))
                        .padding(.horizontal, 22)
                        .padding(.vertical, 6)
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
        .padding(.vertical, 10)
        .frame(width: min(320, max(240, pageWidth - 32)))
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .background(
            ink.opacity(0.06),
            in: RoundedRectangle(cornerRadius: 28, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .strokeBorder(ink.opacity(0.14), lineWidth: 0.8)
        )
        .shadow(color: .black.opacity(0.35), radius: 24, y: 12)
    }

    private func menuRowLabel(_ item: ArtistMenuItem) -> some View {
        HStack(spacing: 16) {
            Image(systemName: item.systemImage)
                .font(.system(size: 19, weight: .medium))
                .foregroundColor(Theme.accent)
                .frame(width: 26)
            Text(item.title)
                .font(AppFont.font(size: 17))
                .foregroundColor(item.isDestructive ? .red : ink)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 22)
        .frame(height: 54)
        .contentShape(Rectangle())
    }

    private func closeMenu() {
        guard showMenu else { return }
        withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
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
    @State private var loadedTotal: Int?
    @State private var isLoadingMore = false
    @State private var exhausted = false
    @State private var didSeed = false
    /// 分页偏移独立累计（build126 复核）：按已请求页的
    /// 原始条数推进，不与去重后的展示计数绑定——页内
    /// 重复曲目被去重后 offset 变非整页倍数会重拉
    /// 第一页并误判耗尽。
    @State private var nextOffset = 0

    @ObservedObject private var playback = PlaybackSnapshot.shared
    private var player: PlayerService { PlayerService.shared }
    @ObservedObject private var favorites = FavoritesStore.shared
    @ObservedObject private var cloudFavorites = CloudFavoriteStore.shared

    private var displayTracks: [Track] { didSeed ? allTracks : tracks }
    private var displayTotal: Int? { loadedTotal ?? totalCount }

    var body: some View {
        ZStack {
            ScrollView {
                LazyVStack(spacing: 0) {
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
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
                    ForEach(Array(displayTracks.enumerated()), id: \.element.playbackKey) { index, track in
                        let rowKey = track.playbackKey
                        let isCurrent = rowKey == playback.currentKey
                        TrackRow(
                            track: track, playbackKey: rowKey, index: index + 1, style: .artist,
                            isCurrent: isCurrent,
                            isPlayingCurrent: isCurrent && playback.isPlaying && !playback.showNowPlaying,
                            servedQuality: isCurrent ? playback.servedQuality : nil,
                            isLocallyFavorite: favorites.contains(key: rowKey),
                            isCloudFavorite: cloudFavorites.displayContains(playbackKey: rowKey, track: track),
                            onToggleFavorite: { toggleTrackFavoriteWithToast(track) }
                        ) {
                            player.play(tracks: displayTracks, source: source, startAt: track, context: context)
                        }
                        .equatable()
                        if index < displayTracks.count - 1 {
                            Divider()
                                .padding(.leading, 86)
                                .padding(.trailing, 16)
                        }
                    }
                    if pageLoader != nil {
                        loadMoreSentinel
                    }
                    PlayerClearanceSpacer()
                }
                .padding(.horizontal, 6)
                .padding(.top, 8)
                .frame(maxWidth: .infinity)
            }
            .background { ArtistFusedBackground(imageURL: backgroundURL, isLight: $immersiveIsLight) }
        }
        .environment(\.colorScheme, immersiveIsLight ? .light : .dark)
        .environment(\.detailInk, immersiveIsLight ? .black : .white)
        .navigationTitle(title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task {
            guard !didSeed else { return }
            allTracks = tracks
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
            HStack(spacing: 8) {
                ProgressView()
                Text("正在加载更多歌曲…")
                    .font(AppFont.font(.footnote))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 16)
        } else if displayTracks.isEmpty, exhausted {
            // 首屏拉取失败（build126 复核）：空页给重试
            // 入口，不留无路可走的「已加载 0 首」。
            VStack(spacing: 10) {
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
            .padding(.vertical, 24)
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
        var seen = Set(allTracks.map(\.playbackKey))
        let fresh = page.tracks.filter { seen.insert($0.playbackKey).inserted }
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
    @State private var loadedTotal: Int?
    @State private var isLoadingMore = false
    @State private var exhausted = false
    @State private var didSeed = false
    @State private var nextOffset = 0

    private let columns = [GridItem(.adaptive(minimum: 152), spacing: 18)]

    private var displayAlbums: [AlbumSummary] { didSeed ? allAlbums : albums }
    private var displayTotal: Int? { loadedTotal ?? totalCount }

    var body: some View {
        ZStack {
            ScrollView {
                LazyVStack(spacing: 0) {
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
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .padding(.bottom, 4)

                    LazyVGrid(columns: columns, spacing: 22) {
                        ForEach(displayAlbums) { album in
                            ArtistAlbumShelfCard(album: album, artistDestination: artistDestination)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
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
        .navigationTitle(title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task {
            guard !didSeed else { return }
            allAlbums = albums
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
            HStack(spacing: 8) {
                ProgressView()
                Text("正在加载更多专辑…")
                    .font(AppFont.font(.footnote))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 16)
        } else if displayAlbums.isEmpty, exhausted {
            VStack(spacing: 10) {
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
            .padding(.vertical, 24)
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
        var seen = Set(allAlbums.map(\.id))
        let fresh = page.albums.filter { seen.insert($0.id).inserted }
        allAlbums.append(contentsOf: fresh)
        if page.exhausted || page.rawCount == 0 {
            exhausted = true
        }
    }
}

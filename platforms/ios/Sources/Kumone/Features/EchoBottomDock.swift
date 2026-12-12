#if os(iOS)
import SwiftUI

/// 搜索框和搜索页之间的共享状态：底下那条 dock 负责输入，搜索页负责出结果。
final class SearchDockStore: ObservableObject {
    static let shared = SearchDockStore()

    @Published var query: String = ""

    private init() {}
}

/// 底栏 + 迷你播放器的一体化 dock，复刻 Apple Music 的三态形变：
///
///   1. **展开**：胶囊底栏（四个 tab）+ 右侧搜索球，迷你播放器浮在
///      底栏上方，与底栏行等宽、左右边缘齐平；
///   2. **下沉**（页面往下滚过阈值）：tab 胶囊连续缩成左侧圆按钮，
///      迷你播放器明显往下掉、变窄，落进圆按钮与搜索球之间同一行，
///      三个元素同高 52pt、间距均匀；往回滚保持下沉，滚回顶部
///      才展开；
///   3. **搜索**：迷你播放器浮在上面，底下一行是当前 tab 的圆形
///      按钮（点它退出搜索）+ 整宽搜索框，搜索球连续拉长成搜索条；
///      圆按钮与搜索条同为 52pt，与下沉态一致。
///
/// 形变不是视图增删 + 渐隐：迷你播放器、tab 胶囊、搜索球从头到尾
/// 都是同一个视图实例，frame（位置/宽/高）由连续进度插值——
/// 收缩/展开和搜索形变都由弹簧驱动（见 `BottomBarCollapseStore`），
/// 滚动本身不逐帧写进度，动画和搜索展开同一条路径、同样丝滑。
/// 容器 opacity 恒为 1，内部次要元素（tab 文字、下一首）才在
/// 容器内部收窄/淡出。名称、图标、每个 tab 的页面沿用原配置；
/// 搜索页是同级页面（`page(.search)`），不是叠加层。
struct EchoBottomDock: View {
    let items: [GlassTabBar.Item]
    @Binding var selection: IOSTab
    /// 代表当前页面的 tab：搜索态是打开搜索前的页面，圆按钮显示
    /// 它的图标；平时与 selection 相同。
    var representativeTab: IOSTab
    @Binding var searching: Bool
    var onReselect: (IOSTab) -> Void
    var onSearchTap: () -> Void
    var onCloseSearch: () -> Void

    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var collapse = BottomBarCollapseStore.shared
    @ObservedObject private var dock = SearchDockStore.shared
    @AppStorage("moumusic.tabBarMinimize") private var tabBarMinimizes = true

    @FocusState private var fieldFocused: Bool
    /// 搜索球↔搜索条的玻璃形变身份：同一容器内同一
    /// glassEffectID，小球胀开成搜索条、收起缩回小球。
    @Namespace private var searchGlassNamespace
    /// 搜索形变进度 0...1：0 是搜索球，1 是整宽搜索条，弹簧驱动。
    @State private var searchProgress: CGFloat = 0

    private let rowHeight: CGFloat = 64
    /// 展开态搜索球直径：60pt 给搜索图标存在感，行高 64pt 里
    /// 垂直居中。展开态保持构建 #10 的尺寸，不随下沉态一起缩小。
    private let ballSize: CGFloat = 60
    /// 下沉态三元素与搜索态圆按钮/搜索条的统一高度/直径。
    /// 比展开态小一圈，但仍有舒适的点击区域；底边与展开态
    /// 搜索球对齐，收缩或展开搜索时像整体落低一截，而不是
    /// 悬在行中间。
    private let dockedSize: CGFloat = 52
    /// tab 栏胶囊的上限宽度。展开态整行（胶囊 + 间距 + 搜索球）
    /// 与浮动态迷你播放器等宽、左右边缘齐平：手机宽度上胶囊
    /// 正好填满剩余空间（440pt 屏上 348pt），更宽的屏上整组
    /// 居中、迷你播放器跟着整组宽度走，始终并齐。
    private let tabBarMaxWidth: CGFloat = 348
    private let sideInset: CGFloat = 12
    private let spacing: CGFloat = 8
    private let miniHeight: CGFloat = 52

    /// 有效收缩进度：「随滚动收起」关掉时恒为展开。
    private var collapseProgress: CGFloat {
        tabBarMinimizes ? collapse.collapseProgress : 0
    }

    private var currentItem: GlassTabBar.Item? {
        items.first { $0.tab == representativeTab }
            ?? items.first { $0.tab == selection } ?? items.first
    }

    /// 一帧的完整布局：三个容器的 frame 全部由进度插值算出。
    private struct DockLayout {
        var tabRect: CGRect
        var searchRect: CGRect
        var miniRect: CGRect
        var expandedTabWidth: CGFloat
        var searchFieldWidth: CGFloat
        /// tab 胶囊→圆按钮的形变进度（收缩或搜索任一触发）。
        var morphProgress: CGFloat
        /// 迷你播放器下沉进度（搜索时回到浮动态）。
        var miniProgress: CGFloat
    }

    private func lerp(_ from: CGFloat, _ to: CGFloat, _ progress: CGFloat) -> CGFloat {
        from + (to - from) * progress
    }

    private func lerp(_ from: CGRect, _ to: CGRect, _ progress: CGFloat) -> CGRect {
        CGRect(
            x: lerp(from.origin.x, to.origin.x, progress),
            y: lerp(from.origin.y, to.origin.y, progress),
            width: lerp(from.width, to.width, progress),
            height: lerp(from.height, to.height, progress)
        )
    }

    private func makeLayout(width: CGFloat) -> DockLayout {
        let available = max(width - sideInset * 2, 0)
        // 整组宽度：展开态底栏行与浮动态迷你播放器共用，左右
        // 边缘齐平；下沉/搜索态的圆按钮、搜索球、搜索条也都
        // 落在整组范围内，任何宽度下都对齐。
        let groupWidth = min(available, tabBarMaxWidth + spacing + ballSize)
        let groupX = (width - groupWidth) / 2
        let expandedTabWidth = max(groupWidth - ballSize - spacing, 0)
        let rowY: CGFloat = player.hasCurrentTrack ? miniHeight + spacing : 0

        // 下沉行与展开态搜索球共用底边：52pt 三元素落在
        // rowY + 10，底边同为 rowY + 62。
        let dockedY = rowY + rowHeight - 2 - dockedSize

        // tab 胶囊：展开时占整组左侧；下沉与搜索时都缩到
        // 52pt 圆按钮。从下沉态点搜索时圆按钮尺寸不变，
        // 从展开态点搜索时随搜索进度平滑收至 52pt。
        let tabExpanded = CGRect(x: groupX, y: rowY,
                                 width: expandedTabWidth, height: rowHeight)
        let tabDocked = CGRect(x: groupX, y: dockedY,
                               width: dockedSize, height: dockedSize)
        let tabSearchCircle = tabDocked
        let tabNonSearch = lerp(tabExpanded, tabDocked, collapseProgress)
        let morphProgress = max(collapseProgress, searchProgress)

        // 搜索球：展开时 60pt 贴整组右边缘，下沉时缩到 52pt
        // 仍贴右边缘；搜索时从当前尺寸往左拉长成 52pt 高的
        // 搜索条，52pt 圆按钮留在左侧。整行总宽不变，圆按钮
        // 缩小腾出的宽度全部由搜索条吸收。
        let ballExpanded = CGRect(x: groupX + groupWidth - ballSize, y: rowY + 2,
                                  width: ballSize, height: ballSize)
        let ballDocked = CGRect(x: groupX + groupWidth - dockedSize, y: dockedY,
                                width: dockedSize, height: dockedSize)
        let ballNonSearch = lerp(ballExpanded, ballDocked, collapseProgress)
        let fieldWidth = max(groupWidth - dockedSize - spacing, 0)
        let fieldRect = CGRect(x: groupX + dockedSize + spacing, y: dockedY,
                               width: fieldWidth, height: dockedSize)

        // 迷你播放器：浮动态与底栏行等宽在上方，下沉态落进行内、
        // 圆按钮与搜索球之间，高度收至 52pt 与两者同高同线。
        // 同一实例 frame 插值，明显看到它往下掉并变窄。
        // 搜索时进度归零，升回浮动态。
        let miniProgress = collapseProgress * (1 - searchProgress)
        let miniFloating = CGRect(x: groupX, y: 0, width: groupWidth, height: miniHeight)
        let miniDocked = CGRect(x: groupX + dockedSize + spacing,
                                y: dockedY,
                                width: max(groupWidth - (dockedSize + spacing) * 2, 0),
                                height: dockedSize)

        return DockLayout(
            tabRect: lerp(tabNonSearch, tabSearchCircle, searchProgress),
            searchRect: lerp(ballNonSearch, fieldRect, searchProgress),
            miniRect: lerp(miniFloating, miniDocked, miniProgress),
            expandedTabWidth: expandedTabWidth,
            searchFieldWidth: fieldWidth,
            morphProgress: morphProgress,
            miniProgress: miniProgress
        )
    }

    var body: some View {
        GeometryReader { geo in
            let layout = makeLayout(width: geo.size.width)
            ZStack(alignment: .topLeading) {
                tabContainer(layout)
                searchElement(layout)
                if player.hasCurrentTrack {
                    miniPlayer(layout)
                }
            }
        }
        // 有歌时预留迷你播放器那一行高度：下沉时它落进底栏行，
        // 上方留空（透明，不挡页面触摸），容器运动行程完整可见，
        // 页面内容不跟着跳。
        .frame(height: player.hasCurrentTrack ? miniHeight + spacing + rowHeight : rowHeight)
        .padding(.bottom, 6)
        // 把 dock 的实际 frame（窗口坐标）上报给全屏返回手势，
        // 让它排除这块区域：展开态含迷你播放器行、下沉/搜索态
        // 同一 frame 覆盖整行，三态都以布局实测为准。
        .background {
            GeometryReader { proxy in
                Color.clear
                    .onAppear { BottomDockFrameStore.shared.frame = proxy.frame(in: .global) }
                    .onChange(of: proxy.frame(in: .global)) { BottomDockFrameStore.shared.frame = $0 }
            }
        }
        // 「随滚动收起」开关切换时几何弹簧过渡，不瞬跳。
        .animation(.spring(response: 0.45, dampingFraction: 0.85), value: tabBarMinimizes)
        .onAppear { searchProgress = searching ? 1 : 0 }
        .onChange(of: searching) { isOn in
            // 搜索球胀开成搜索条 / 缩回圆球：与底栏收缩同一条
            // 形变弹簧（略欠阻尼、时长够），tab 胶囊收圆、
            // 玻璃胀开、迷你播放器升回浮动态全程同步顺滑，
            // 不闪跳；衬底本身不放大不弹跳。
            withAnimation(.spring(response: 0.45, dampingFraction: 0.9)) {
                searchProgress = isOn ? 1 : 0
            }
            // 打开搜索页不自动弹键盘，用户点搜索框才聚焦；退出搜索时收键盘。
            if !isOn {
                fieldFocused = false
            }
        }
    }

    /// tab 胶囊容器：frame 随形变进度缩成左侧圆按钮，内部标签
    /// 聚拢、选中图标停在圆心（见 GlassTabBar）。接近展开态时
    /// 整格点按/横滑切 tab；一旦开始收缩，点它展开底栏（搜索态
    /// 点它退出搜索），和原生点已收起的底栏一致。
    private func tabContainer(_ layout: DockLayout) -> some View {
        ZStack {
            GlassTabBar(
                items: items,
                selection: $selection,
                focusTab: representativeTab,
                onReselect: { tab in onReselect(tab) },
                collapseProgress: layout.morphProgress,
                expandedWidth: layout.expandedTabWidth,
                containerHeight: layout.tabRect.height,
                // 下沉与搜索圆按钮同为 52pt，图标都收至 18pt；
                // 从展开态进搜索时随形变平滑缩小，不跳变。
                collapsedIconSize: lerp(lerp(20, 18, collapseProgress),
                                        18, searchProgress)
            )
            .allowsHitTesting(layout.morphProgress < 0.05)
            .accessibilityHidden(layout.morphProgress > 0.5)

            Button {
                Haptics.tap()
                if searching {
                    onCloseSearch()
                } else if collapse.collapseProgress > 0.05 {
                    collapse.expandByUser()
                }
            } label: {
                Color.clear.contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .allowsHitTesting(layout.morphProgress >= 0.05)
            .accessibilityLabel(currentItem?.title ?? "展开底栏")
            .accessibilityHidden(layout.morphProgress < 0.05)
        }
        .frame(width: layout.tabRect.width, height: layout.tabRect.height)
        .position(x: layout.tabRect.midX, y: layout.tabRect.midY)
    }

    /// 迷你播放器：同一个实例，frame 在浮动态与下沉态之间插值，
    /// 内部布局随 miniProgress 连续形变（见 IOSMiniPlayerBar）。
    /// 全局 frame 上报给播放器形变层做展开起点/收回落点：浮动
    /// 态与下沉态起点不同，展开瞬间取当前实测值。
    private func miniPlayer(_ layout: DockLayout) -> some View {
        IOSMiniPlayerBar(presentation: .legacyOverlay,
                         dockMorphProgress: layout.miniProgress)
            .frame(width: layout.miniRect.width, height: layout.miniRect.height)
            .position(x: layout.miniRect.midX, y: layout.miniRect.midY)
            .background {
                GeometryReader { proxy in
                    Color.clear
                        .onAppear { reportMiniRect(proxy.frame(in: .global)) }
                        .onChange(of: proxy.frame(in: .global)) { reportMiniRect($0) }
                }
            }
    }

    /// 形变活跃时冻结上报：dock 淡出下移会把实测 frame 带偏，
    /// 形变落点必须静止在展开瞬间的原位。
    private func reportMiniRect(_ rect: CGRect) {
        guard !NowPlayingMorphStore.shared.isActive else { return }
        NowPlayingMorphStore.shared.reportMiniRect(rect)
    }

    /// 搜索元素：同一个容器，frame 从搜索球连续拉长成搜索条。
    /// 放大镜随框左边缘滑到左端并缩小，输入框在裁剪内逐步露出，
    /// 内容不被缩放变形；退出搜索时反向缩回圆球。
    private func searchElement(_ layout: DockLayout) -> some View {
        let rect = layout.searchRect
        // 放大镜随球一起缩小：展开 27pt、下沉 23pt，拉长成
        // 52pt 搜索条时再等比收到 15pt；从下沉进搜索全程连续。
        let ballIconSize = lerp(27, 23, collapseProgress)
        let iconSize = lerp(ballIconSize, 15, searchProgress)
        let iconX = lerp(rect.width / 2, 23, searchProgress)
        return ZStack(alignment: .topLeading) {
            HStack(spacing: 8) {
                // 放大镜的位置占位，图标本身在上层单独形变。
                Color.clear.frame(width: 16, height: 16)

                TextField("搜索音乐", text: $dock.query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .submitLabel(.search)
                    .focused($fieldFocused)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onSubmit { fieldFocused = false }

                if !dock.query.isEmpty {
                    clearButton
                }
            }
            .padding(.horizontal, 15)
            .frame(width: layout.searchFieldWidth, height: dockedSize)
            // 搜索条内部保持 52pt 布局，只随容器高度居中；
            // 从展开态 60pt 球收至搜索条时文字不逐帧重排。
            .offset(y: (rect.height - dockedSize) / 2)
            .opacity(searchProgress)
            .allowsHitTesting(searching)

            // 放大镜：展开球态 27pt、下沉球态 23pt 红色居中，
            // 条态 15pt 灰色靠左，尺寸/位置连续插值，颜色
            // 双层交叉淡化。
            ZStack {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: iconSize, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                    .opacity(1 - searchProgress)
                Image(systemName: "magnifyingglass")
                    .font(.system(size: iconSize, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .opacity(searchProgress)
            }
            .frame(width: 32, height: 32)
            .position(x: iconX, y: rect.height / 2)
            .allowsHitTesting(false)
        }
        .frame(width: rect.width, height: rect.height, alignment: .topLeading)
        .modifier(SearchGlassModifier(namespace: searchGlassNamespace))
        // 拉长时把输入框裁在胶囊里逐步露出，不溢出。
        .clipShape(Capsule())
        .contentShape(Capsule())
        // iOS 26 原生玻璃自带边缘高光，不叠自绘描边；旧系统
        // 材质留一圈细边分清边界。
        .overlay {
            if #unavailable(iOS 26.0) {
                Capsule().strokeBorder(.white.opacity(0.16), lineWidth: 0.5)
            }
        }
        // 阴影随元素高度等比收放，下沉小球不显得更浮。
        .shadow(color: .black.opacity(0.10),
                radius: 8 * rect.height / ballSize,
                y: 3 * rect.height / ballSize)
        .overlay {
            // 球态整颗可点切到同级搜索页；搜索态让位给输入框。
            Button {
                Haptics.tap()
                onSearchTap()
            } label: {
                Color.clear.contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .allowsHitTesting(!searching)
            .accessibilityLabel("搜索")
            .accessibilityHidden(searching)
        }
        .position(x: rect.midX, y: rect.midY)
    }

    /// 搜索条里的 × 清空钮：iOS 26 用原生玻璃圆钮（.glass
    /// 按钮样式，圆形边框），旧系统回落到原来的填充圆钮。
    @ViewBuilder
    private var clearButton: some View {
        if #available(iOS 26.0, *) {
            Button {
                dock.query = ""
                fieldFocused = true
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .frame(width: 26, height: 26)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .accessibilityLabel("清空搜索")
        } else {
            Button {
                dock.query = ""
                fieldFocused = true
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                    .frame(width: 30, height: 30)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("清空搜索")
        }
    }
}

/// 搜索元素玻璃：搜索球与搜索条是同一个玻璃元素，同一
/// GlassEffectContainer 内带同一 glassEffectID，frame 随
/// 搜索进度弹簧插值时玻璃液态胀开/缩回。条体用 `.regular`
/// 玻璃保证输入文字清晰（.clear 太透、文字压不住）；
/// interactive 让按压高光跟手。旧系统回落材质。
private struct SearchGlassModifier: ViewModifier {
    let namespace: Namespace.ID

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            GlassEffectContainer {
                content
                    .glassEffect(.regular.interactive(), in: Capsule())
                    .glassEffectID("searchDock", in: namespace)
            }
        } else {
            content.background(.regularMaterial, in: Capsule())
        }
    }
}
#endif

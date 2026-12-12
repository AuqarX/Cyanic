#if os(iOS)
import SwiftUI

/// 搜索框和搜索页之间的共享状态：底下那条 dock 负责输入，搜索页负责出结果。
final class SearchDockStore: ObservableObject {
    static let shared = SearchDockStore()

    @Published var query: String = ""

    private init() {}
}

/// 底栏 + 迷你播放器的一体化 dock，复刻参考视频的三态：
///
///   1. **展开**：胶囊底栏（四个 tab）+ 右侧搜索球，迷你播放器浮在底栏上方；
///   2. **下沉**（页面往下滚）：tab 栏整个收掉，只剩一颗当前 tab 的圆形按钮
///      （点它重新展开底栏），迷你播放器落下来跟它和搜索球排在同一行，
///      只有暂停键、没有下一首（左右滑照样切歌）；
///   3. **搜索**：迷你播放器浮在上面，底下一行是圆形首页按钮（点它退出搜索）
///      + 整宽搜索框。
///
/// 三种形态的底栏高度完全一致（`rowHeight`），切换时页面内容不会跟着跳；
/// 名称、图标、每个 tab 点进去的页面都沿用原来的配置。
/// 搜索页是同级页面（`page(.search)`），不是叠加层；底栏只负责搜索框。
struct EchoBottomDock: View {
    let items: [GlassTabBar.Item]
    @Binding var selection: IOSTab
    @Binding var searching: Bool
    var transitionNamespace: Namespace.ID
    var onReselect: (IOSTab) -> Void
    var onSearchTap: () -> Void
    var onCloseSearch: () -> Void

    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var collapse = BottomBarCollapseStore.shared
    @ObservedObject private var dock = SearchDockStore.shared
    @AppStorage("moumusic.tabBarMinimize") private var tabBarMinimizes = true

    @FocusState private var fieldFocused: Bool

    /// 迷你播放器浮动形态和下沉形态之间的几何配对：下沉/展开时
    /// 同一个框连续移动+缩放进出底栏行，而不是两个视图渐隐渐显。
    /// 专用 namespace，不复用 transitionNamespace（那是全屏播放器
    /// 转场用的 nowPlayingTransitionSource）。
    @Namespace private var miniPlayerNamespace

    /// 底栏行内元素的几何配对：搜索球和搜索条是同一个 id，点搜索时
    /// 右侧圆球连续拉长成整宽搜索条，退出时连续缩回圆球；tab 圆按钮
    /// 跨下沉/搜索两态也是同一个 id，原地保持不闪烁。
    @Namespace private var dockMorphNamespace

    private let rowHeight: CGFloat = 64
    /// 搜索球 / tab 圆按钮 / 搜索条的直径（搜索条同高）：放大到
    /// 60pt 给搜索图标存在感，行高 64pt 里垂直居中。
    private let ballSize: CGFloat = 60
    /// tab 栏胶囊的上限宽度：不再占满剩余宽度，每格约 76pt，
    /// 给搜索球腾空间；整行（tab 栏 + 间距 + 搜索球）作为一组
    /// 居中，左右边距均衡。窄屏上胶囊会自动再收窄，球尺寸不变。
    private let tabBarMaxWidth: CGFloat = 312
    private let sideInset: CGFloat = 12

    /// 底栏是不是收起来了（页面往下滚且「随滚动收起」开着）。
    private var isCollapsed: Bool {
        tabBarMinimizes && collapse.isCollapsed
    }

    /// 只有正在放歌、且底栏收起来的时候，迷你播放器才落到行里。
    /// 搜索态不算：搜索时迷你播放器始终浮在上面。
    private var isDocked: Bool {
        isCollapsed && player.hasCurrentTrack
    }

    private var currentItem: GlassTabBar.Item? {
        items.first { $0.tab == selection } ?? items.first
    }

    var body: some View {
        VStack(spacing: 8) {
            // 展开态和搜索态：迷你播放器浮在底栏上方；只有下沉态才落到行里。
            // 两种形态用 matchedGeometryEffect 配对，靠 isDocked / searching
            // 的弹簧动画让框连续移动+缩放，不做渐隐转场。
            if player.hasCurrentTrack && (!isDocked || searching) {
                IOSMiniPlayerBar(presentation: .legacyOverlay)
                    .nowPlayingTransitionSource(in: transitionNamespace)
                    .matchedGeometryEffect(id: "miniPlayer", in: miniPlayerNamespace)
                    .padding(.horizontal, sideInset)
                    .transition(.identity)
            }

            row
                .frame(height: rowHeight)
                .padding(.horizontal, sideInset)
        }
        .padding(.bottom, 6)
        .animation(.spring(response: 0.38, dampingFraction: 0.86), value: isDocked)
        // 搜索展开/收回放慢一点：搜索球拉长成搜索条的行程要看得清、
        // 明显。迷你播放器在搜索态的上移/落回共用这根弹簧，同步走。
        .animation(.spring(response: 0.45, dampingFraction: 0.85), value: searching)
        .onChange(of: searching) { isOn in
            // 打开搜索页不自动弹键盘，用户点搜索框才聚焦；退出搜索时收键盘。
            if !isOn {
                fieldFocused = false
            }
        }
    }

    /// 一行里放什么由形态定；HStack 本身始终是同一个，靠子视图的增删做转场。
    /// 搜索球和搜索条用 matchedGeometryEffect 配对（id "search"）：点搜索时
    /// 右侧圆球连续拉长成整宽搜索条，退出时连续缩回，不做缩放/渐隐转场。
    /// tab 圆按钮跨下沉/搜索两态配对（id "tabCircle"）原地保持；tab 栏
    /// 内容是四格标签，形变会挤压变形，只做快速渐隐，不跟搜索形变打架。
    private var row: some View {
        HStack(spacing: 8) {
            if searching {
                // 搜索态：圆形首页按钮 + 搜索框，迷你播放器在上面浮着。
                tabCircle(action: onCloseSearch, label: currentItem?.title ?? "返回")
                    .matchedGeometryEffect(id: "tabCircle", in: dockMorphNamespace)
                    .transition(.opacity.animation(.easeOut(duration: 0.2)))
                searchField
                    .matchedGeometryEffect(id: "search", in: dockMorphNamespace)
                    .transition(.identity)
            } else if isCollapsed {
                // 下沉态：tab 栏整个收掉，只留一颗当前 tab 的圆按钮。
                tabCircle(action: { collapse.expandByUser() },
                          label: currentItem?.title ?? "展开底栏")
                    .matchedGeometryEffect(id: "tabCircle", in: dockMorphNamespace)
                    .transition(.opacity.animation(.easeOut(duration: 0.2)))
                if player.hasCurrentTrack {
                    IOSMiniPlayerBar(presentation: .docked)
                        .nowPlayingTransitionSource(in: transitionNamespace)
                        .matchedGeometryEffect(id: "miniPlayer", in: miniPlayerNamespace)
                        .transition(.identity)
                } else {
                    Spacer(minLength: 0)
                }
                // 搜索球在展开/下沉两态位置尺寸不变，配对后原地保持；
                // 点搜索时从这里连续拉长成搜索条。
                searchBall
                    .matchedGeometryEffect(id: "search", in: dockMorphNamespace)
                    .transition(.identity)
            } else {
                GlassTabBar(items: items, selection: $selection) { tab in
                    onReselect(tab)
                }
                .frame(maxWidth: tabBarMaxWidth)
                .transition(.opacity.animation(.easeOut(duration: 0.2)))
                // 搜索球在展开/下沉两态位置尺寸不变，配对后原地保持；
                // 点搜索时从这里连续拉长成搜索条。
                searchBall
                    .matchedGeometryEffect(id: "search", in: dockMorphNamespace)
                    .transition(.identity)
            }
        }
    }

    /// 当前 tab 的圆形按钮：搜索态点它退出搜索，下沉态点它重新展开底栏。
    private func tabCircle(action: @escaping () -> Void, label: String) -> some View {
        Button {
            Haptics.tap()
            action()
        } label: {
            Image(systemName: currentItem?.icon ?? "house")
                .font(.system(size: 22, weight: .semibold))
                .symbolVariant(.fill)
                .foregroundStyle(Theme.accent)
                .frame(width: ballSize, height: ballSize)
                .liquidGlass(interactive: true, in: Circle())
                // 整颗球可点：不加的话只有图标字形能点中。
                .contentShape(Circle())
                .overlay { Circle().strokeBorder(.white.opacity(0.16), lineWidth: 0.5) }
                .shadow(color: .black.opacity(0.10), radius: 8, y: 3)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    /// 展开态 / 下沉态的搜索球：点一下切到同级搜索页。
    private var searchBall: some View {
        Button {
            Haptics.tap()
            onSearchTap()
        } label: {
            Image(systemName: "magnifyingglass")
                // 放大镜是描边字形，同 pt 数比 tab 的填充图标（23pt）显小；
                // 球放大到 60pt 后图标给到 27pt，存在感才够。
                .font(.system(size: 27, weight: .semibold))
                .foregroundStyle(Theme.accent)
                .frame(width: ballSize, height: ballSize)
                .liquidGlass(interactive: true, in: Circle())
                // 整颗球可点：不加的话只有放大镜字形能点中，搜索会点不开。
                .contentShape(Circle())
                .overlay { Circle().strokeBorder(.white.opacity(0.16), lineWidth: 0.5) }
                .shadow(color: .black.opacity(0.10), radius: 8, y: 3)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("搜索")
    }

    /// 搜索横条：和搜索球几何配对，点搜索时从右侧圆球连续拉长成整宽
    /// 胶囊。内部始终按最终尺寸布局，靠胶囊裁剪让 placeholder 在拉长
    /// 过程中逐步露出，放大镜随框左边缘滑到左端，内容不被缩放变形。
    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.secondary)

            TextField("搜索音乐", text: $dock.query)
                .textFieldStyle(.plain)
                .font(.system(size: 15))
                .submitLabel(.search)
                .focused($fieldFocused)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .onSubmit { fieldFocused = false }

            if !dock.query.isEmpty {
                Button {
                    dock.query = ""
                    fieldFocused = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 15))
                        .foregroundStyle(.secondary)
                        .frame(width: 32, height: 32)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清空搜索")
            }
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity)
        .frame(height: ballSize)
        .liquidGlass(interactive: true, in: Capsule())
        // 形变拉长时把内容裁在胶囊里：placeholder 逐步露出，
        // 不溢出、不跟着框缩放变形。
        .clipShape(Capsule())
        .contentShape(Capsule())
        .overlay { Capsule().strokeBorder(.white.opacity(0.16), lineWidth: 0.5) }
        .shadow(color: .black.opacity(0.08), radius: 8, y: 3)
    }
}
#endif

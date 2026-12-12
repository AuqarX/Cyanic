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

    private let rowHeight: CGFloat = 64
    private let ballSize: CGFloat = 52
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
        .animation(.spring(response: 0.32, dampingFraction: 0.9), value: searching)
        .onChange(of: searching) { isOn in
            if isOn {
                // 先让展开动画跑完再要焦点，否则键盘一弹会把动画打断。
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) {
                    guard searching else { return }
                    fieldFocused = true
                }
            } else {
                fieldFocused = false
            }
        }
    }

    /// 一行里放什么由形态定；HStack 本身始终是同一个，靠子视图的增删做转场。
    private var row: some View {
        HStack(spacing: 8) {
            if searching {
                // 搜索态：圆形首页按钮 + 搜索框，迷你播放器在上面浮着。
                tabCircle(action: onCloseSearch, label: currentItem?.title ?? "返回")
                    .transition(.opacity)
                searchField
                    // 从右边那颗球的位置往左长出来
                    .transition(.scale(scale: 0.14, anchor: .trailing).combined(with: .opacity))
            } else if isCollapsed {
                // 下沉态：tab 栏整个收掉，只留一颗当前 tab 的圆按钮。
                tabCircle(action: { collapse.expandByUser() },
                          label: currentItem?.title ?? "展开底栏")
                    .transition(.opacity)
                if player.hasCurrentTrack {
                    IOSMiniPlayerBar(presentation: .docked)
                        .nowPlayingTransitionSource(in: transitionNamespace)
                        .matchedGeometryEffect(id: "miniPlayer", in: miniPlayerNamespace)
                        .transition(.identity)
                } else {
                    Spacer(minLength: 0)
                }
                // 搜索球在展开/下沉两态位置尺寸不变，不做渐隐，原地保持。
                searchBall
                    .transition(.identity)
            } else {
                GlassTabBar(items: items, selection: $selection) { tab in
                    onReselect(tab)
                }
                .transition(.opacity)
                // 搜索球在展开/下沉两态位置尺寸不变，不做渐隐，原地保持。
                searchBall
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
                .font(.system(size: 20, weight: .semibold))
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
                // 放大镜是描边字形，同 pt 数比 tab 的填充图标（23pt）显小，
                // 24pt 视觉上才和 tab 图标差不多大。
                .font(.system(size: 24, weight: .semibold))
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

    /// 搜索横条：从搜索球的位置向左展开，圆角始终是高度的一半。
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
        .contentShape(Capsule())
        .overlay { Capsule().strokeBorder(.white.opacity(0.16), lineWidth: 0.5) }
        .shadow(color: .black.opacity(0.08), radius: 8, y: 3)
    }
}
#endif

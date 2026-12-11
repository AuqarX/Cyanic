#if os(iOS)
import SwiftUI

/// 搜索框和搜索页之间的共享状态：底下那条 dock 负责输入，搜索页负责出结果。
final class SearchDockStore: ObservableObject {
    static let shared = SearchDockStore()

    @Published var query: String = ""

    private init() {}
}

/// 底栏 + 迷你播放器的一体化 dock，三种形态：
///
///   1. **展开**：胶囊底栏（四个 tab）+ 右侧搜索球，迷你播放器浮在底栏上方；
///   2. **下沉**（页面往下滚）：tab 收成纯图标，迷你播放器落下来跟 tab 排在同一行；
///   3. **搜索**：搜索球向左长成整宽搜索框，tab 收成一颗方形图标（点它退出搜索），
///      迷你播放器留在这同一行里。
///
/// 三种形态的底栏高度完全一致（`rowHeight`），切换时页面内容不会跟着跳；
/// 名称、图标、每个 tab 点进去的页面都沿用原来的配置。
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

    private let rowHeight: CGFloat = 64
    private let ballSize: CGFloat = 52
    private let compactTabWidth: CGFloat = 152
    private let sideInset: CGFloat = 12

    /// 只有正在放歌、且「随滚动收起」开着的时候，迷你播放器才有下沉这一说。
    private var isDocked: Bool {
        tabBarMinimizes && collapse.isCollapsed && player.hasCurrentTrack
    }

    private var currentItem: GlassTabBar.Item? {
        items.first { $0.tab == selection } ?? items.first
    }

    var body: some View {
        VStack(spacing: 8) {
            if player.hasCurrentTrack && !isDocked && !searching {
                IOSMiniPlayerBar(presentation: .legacyOverlay)
                    .nowPlayingTransitionSource(in: transitionNamespace)
                    .padding(.horizontal, sideInset)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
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

    /// 一行里放：左边（tab 条 / 搜索态下是方形图标 + 搜索框）、中间迷你播放器、
    /// 右边搜索球。HStack 本身始终是同一个，靠子视图的增删做转场。
    private var row: some View {
        HStack(spacing: 8) {
            if searching {
                tabSquare
                    .transition(.opacity)
                searchField
                    // 从右边那颗球的位置往左长出来
                    .transition(.scale(scale: 0.14, anchor: .trailing).combined(with: .opacity))
            } else {
                GlassTabBar(items: items, selection: $selection, compact: isDocked) { tab in
                    onReselect(tab)
                }
                .frame(width: isDocked ? compactTabWidth : nil)
                .transition(.opacity)
            }

            if player.hasCurrentTrack && (searching || isDocked) {
                IOSMiniPlayerBar(presentation: .docked)
                    .frame(maxWidth: searching ? 170 : .infinity)
                    .nowPlayingTransitionSource(in: transitionNamespace)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }

            if !searching {
                searchBall
                    .transition(.opacity)
            }
        }
    }

    /// 展开态的搜索球：点一下长成搜索框。
    private var searchBall: some View {
        Button {
            Haptics.tap()
            onSearchTap()
        } label: {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(Theme.accent)
                .frame(width: ballSize, height: ballSize)
                .compatGlass(interactive: true, in: Circle())
                .overlay { Circle().strokeBorder(.white.opacity(0.16), lineWidth: 0.5) }
                .shadow(color: .black.opacity(0.10), radius: 8, y: 3)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("搜索")
    }

    /// 搜索态左侧的方形图标：就是当前 tab 的图标，点它退出搜索。
    private var tabSquare: some View {
        Button {
            Haptics.tap()
            onCloseSearch()
        } label: {
            Image(systemName: currentItem?.icon ?? "house")
                .font(.system(size: 20, weight: .semibold))
                .symbolVariant(.fill)
                .foregroundStyle(Theme.accent)
                .frame(width: ballSize, height: ballSize)
                .compatGlass(interactive: true,
                             in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(.white.opacity(0.16), lineWidth: 0.5)
                }
                .shadow(color: .black.opacity(0.10), radius: 8, y: 3)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(currentItem?.title ?? "返回")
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
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清空搜索")
            }
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity)
        .frame(height: ballSize)
        .compatGlass(interactive: true, in: Capsule())
        .overlay { Capsule().strokeBorder(.white.opacity(0.16), lineWidth: 0.5) }
        .shadow(color: .black.opacity(0.08), radius: 8, y: 3)
    }
}
#endif

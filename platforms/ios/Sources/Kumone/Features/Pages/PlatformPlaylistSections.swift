#if os(iOS)
import SwiftUI

/// 「我的」页平台分区歌单：每个已登录平台一区，纵向堆叠。
/// 区头 = 平台标（直接画、无玻璃容器，页面主墨色）+ 平台名 +
/// 红色箭头 + 歌单数，右侧「收起/展开」胶囊与「+」
/// （仅支持新建歌单的平台）。
/// 区内横向滑动大封面歌单卡，点卡进歌单详情页。
/// 未登录平台整区不出现；只要平台已登录就列出其分区，
/// 与当前平台是哪一个无关（平台切换入口在发现/推荐页）。
struct PlatformPlaylistSection: View {
    let platform: LXCatalogPlatform

    @EnvironmentObject private var account: AccountStore
    @EnvironmentObject private var qqMusic: QQMusicSessionStore
    @EnvironmentObject private var kugou: KugouSessionStore
    @ObservedObject private var qishui = QishuiSessionStore.shared

    @State private var items: [ProfilePlaylistItem] = []
    @State private var isLoading = true
    @State private var loadFailed = false
    @State private var reloadNonce = 0
    @State private var collapsed = false
    @State private var showAll = false
    @State private var showCreate = false
    @State private var newPlaylistName = ""

    private var isLoggedIn: Bool {
        switch platform {
        case .wy: return account.isLoggedIn
        case .tx: return qqMusic.isLoggedIn
        case .kg: return kugou.isLoggedIn
        case .sd: return qishui.isLoggedIn
        default: return false
        }
    }

    private var title: String {
        switch platform {
        case .wy: return "网易云音乐"
        case .tx: return "QQ音乐"
        case .kg: return "酷狗音乐"
        case .sd: return "汽水音乐"
        default: return platform.displayName
        }
    }

    /// 只有网易云有现成的新建歌单接口，其余平台不显示「+」。
    private var supportsCreate: Bool { platform == .wy }

    /// Reload trigger. The section's own login flag is part of the
    /// key: a store flipping `isLoggedIn` after its async profile
    /// refresh must restart the load even when it does not bump its
    /// session revision (Kugou's success path did not), otherwise the
    /// pre-login load (guarded out, `isLoading` already false) is the
    /// last one that ever runs.
    private var loadKey: String {
        "\(platform.rawValue)-\(isLoggedIn)-\(account.isLoggedIn)-\(kugou.sessionRevision)-\(qqMusic.sessionRevision)-\(qishui.sessionRevision)-\(reloadNonce)"
    }

    var body: some View {
        Group {
            // A logged-in platform always gets its section. Load
            // failures and empty libraries render as in-section
            // states, never as a missing section: disappearance is
            // reserved for logged-out platforms.
            if isLoggedIn {
                VStack(alignment: .leading, spacing: 12) {
                    header
                    if !collapsed {
                        if isLoading, items.isEmpty {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("正在读取歌单…")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .frame(height: 44)
                        } else if loadFailed, items.isEmpty {
                            Button { reloadNonce &+= 1 } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "arrow.clockwise")
                                        .font(.caption.weight(.semibold))
                                    Text("歌单读取失败，点击重试")
                                        .font(.caption)
                                }
                                .foregroundStyle(.secondary)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .frame(height: 44)
                            .accessibilityLabel("\(title)歌单读取失败，点击重试")
                        } else if items.isEmpty {
                            Text("暂无歌单")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .frame(height: 44)
                        } else {
                            cardRow
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .animation(.spring(response: 0.4, dampingFraction: 0.88), value: collapsed)
            }
        }
        .task(id: loadKey) { await load() }
        .navigationDestination(isPresented: $showAll) {
            ProfilePlaylistAllView(title: "\(title)歌单", items: items)
        }
        .alert("新建歌单", isPresented: $showCreate) {
            TextField("歌单名称", text: $newPlaylistName)
            Button("取消", role: .cancel) { newPlaylistName = "" }
            Button("创建") { createPlaylist() }
        }
    }

    /// 卡片定宽 150pt（约屏宽 42%），所有尺寸钉死，
    /// 图片固有尺寸不参与布局（歌手页错位事故教训）。
    private var cardWidth: CGFloat { 150 }

    // MARK: - Header

    private var headerCountText: String {
        if isLoading, items.isEmpty { return "读取中" }
        if loadFailed, items.isEmpty { return "读取失败" }
        return "\(items.count) 个歌单"
    }

    private var header: some View {
        HStack(spacing: 10) {
            Button { showAll = true } label: {
                HStack(spacing: 10) {
                    PlatformSectionGlyph(platform: platform)
                        .frame(width: 28, height: 28)
                    Text(title)
                        .font(.system(size: 19, weight: .bold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(Theme.accent)
                    Text(headerCountText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(title)，\(items.count) 个歌单，查看全部")

            Spacer(minLength: 8)

            collapseButton
            if supportsCreate {
                createButton
            }
        }
        .frame(height: 44)
    }

    private var collapseButton: some View {
        Button {
            withAnimation(.spring(response: 0.4, dampingFraction: 0.88)) {
                collapsed.toggle()
            }
        } label: {
            Text(collapsed ? "展开" : "收起")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary)
                .padding(.horizontal, 14)
                .frame(height: 32)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .artistGlass(interactive: true, in: Capsule())
        .accessibilityLabel(collapsed ? "展开\(title)歌单" : "收起\(title)歌单")
    }

    private var createButton: some View {
        Button { showCreate = true } label: {
            Image(systemName: "plus")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: 32, height: 32)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .artistGlass(interactive: true, in: Circle())
        .accessibilityLabel("新建\(title)歌单")
    }

    // MARK: - Cards

    private var cardRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: 14) {
                ForEach(items) { item in
                    ProfilePlaylistCard(item: item, width: cardWidth)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 2)
        }
        // 横滑只在卡片行内，并向两侧出血到屏幕边，下一张卡露边。
        .padding(.horizontal, -16)
        .frame(height: cardWidth + 64)
    }

    // MARK: - Data

    @MainActor
    private func load() async {
        guard isLoggedIn else {
            items = []
            loadFailed = false
            isLoading = false
            return
        }
        isLoading = true
        defer { isLoading = false }
        // Failures are recorded, not swallowed into an empty list:
        // the section stays visible with a retry row instead of
        // vanishing as if the platform were logged out.
        do {
            switch platform {
            case .wy:
                await account.refreshLibrary()
                items = account.userPlaylists.map { playlist in
                    ProfilePlaylistItem(
                        id: "wy-\(playlist.id)",
                        name: playlist.name,
                        coverURL: playlist.coverURL,
                        trackCount: playlist.trackCount
                    ) {
                        AnyView(PlaylistDetailView(playlistID: playlist.id))
                    }
                }
            case .tx:
                guard let cookie = qqMusic.cookie else {
                    throw SectionLoadError.missingCredential
                }
                let lists = try await QQMusicAPI.shared.userPlaylists(cookie: cookie)
                items = Self.unique(lists, by: \.id).map { list in
                    ProfilePlaylistItem(
                        id: "tx-\(list.id)",
                        name: list.name,
                        coverURL: list.coverURL,
                        trackCount: list.count
                    ) {
                        AnyView(LXPlaylistDetailView(source: .tx, playlistID: list.id))
                    }
                }
            case .kg:
                guard let cookie = await kugou.cookieWithDevice() else {
                    throw SectionLoadError.missingCredential
                }
                let lists = try await KugouAPI.shared.userPlaylists(cookie: cookie)
                items = Self.unique(lists, by: \.id).map { list in
                    ProfilePlaylistItem(
                        id: "kg-\(list.id)",
                        name: list.name,
                        coverURL: list.coverURL,
                        trackCount: list.count
                    ) {
                        AnyView(AccountPlaylistTracksView(
                            title: list.name,
                            coverURL: list.coverURL?.resizedImageURL(1024),
                            platformName: "酷狗音乐",
                            isLikedList: list.name.contains("我喜欢")
                        ) {
                            let rows = try await KugouAPI.shared.cloudPlaylistSongs(
                                id: list.id, cookie: cookie)
                            return rows.compactMap { AccountPlaylistsView.kugouTrack($0) }
                        })
                    }
                }
            case .sd:
                guard let credential = qishui.credential else {
                    throw SectionLoadError.missingCredential
                }
                let lists = try await QishuiCatalogService.myPlaylists(credential: credential)
                items = Self.unique(lists, by: \.id).map { list in
                    ProfilePlaylistItem(
                        id: "sd-\(list.id)",
                        name: list.name,
                        coverURL: list.coverURL,
                        trackCount: list.trackCount
                    ) {
                        AnyView(AccountPlaylistTracksView(
                            title: list.name,
                            coverURL: list.coverURL?.resizedImageURL(1024),
                            platformName: "汽水音乐",
                            isLikedList: list.isLiked
                        ) {
                            let credential = await MainActor.run { QishuiSessionStore.shared.credential }
                            return try await QishuiCatalogService.playlistDetail(
                                id: list.id, ownerId: list.ownerId, limit: 1000,
                                credential: credential
                            ).tracks
                        })
                    }
                }
            default:
                items = []
            }
            loadFailed = false
            DiagnosticLogStore.shared.append(
                level: .info, category: "我的页分区",
                message: "\(title)分区已加载",
                detail: "歌单数：\(items.count)")
        } catch {
            if Task.isCancelled { return }
            items = []
            loadFailed = true
            DiagnosticLogStore.shared.append(
                level: .warning, category: "我的页分区",
                message: "\(title)分区读取失败",
                detail: error.localizedDescription)
        }
    }

    private enum SectionLoadError: LocalizedError {
        case missingCredential

        var errorDescription: String? { "登录凭证缺失" }
    }

    private func createPlaylist() {
        let name = newPlaylistName.trimmingCharacters(in: .whitespacesAndNewlines)
        newPlaylistName = ""
        guard !name.isEmpty else { return }
        Task {
            do {
                try await NeteaseAPI.createPlaylist(name: name, isPrivate: false)
                await account.refreshLibrary()
                await load()
                ToastCenter.shared.show("歌单已创建")
            } catch {
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

    private static func unique<T>(_ items: [T], by key: KeyPath<T, String>) -> [T] {
        var seen = Set<String>()
        return items.filter { seen.insert($0[keyPath: key]).inserted }
    }
}

// MARK: - Item & card

struct ProfilePlaylistItem: Identifiable {
    let id: String
    let name: String
    let coverURL: String?
    let trackCount: Int
    let destination: () -> AnyView
}

private struct ProfilePlaylistCard: View {
    let item: ProfilePlaylistItem
    let width: CGFloat

    var body: some View {
        NavigationLink {
            item.destination()
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                CachedAsyncImage(url: item.coverURL?.resizedImageURL(384)) {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(.secondary.opacity(0.18))
                        .overlay {
                            Image(systemName: "music.note.list")
                                .foregroundStyle(.secondary)
                        }
                }
                .frame(width: width, height: width)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                Text(item.name)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(width: width, height: 36, alignment: .topLeading)
                Text(item.trackCount > 0 ? "\(item.trackCount) 首歌曲" : "歌单")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(width: width, alignment: .leading)
            }
            .frame(width: width, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(item.name)，\(item.trackCount) 首歌曲")
    }
}

/// 区头箭头点开的全部歌单网格页。
private struct ProfilePlaylistAllView: View {
    let title: String
    let items: [ProfilePlaylistItem]

    var body: some View {
        ScrollView {
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 150), spacing: 16, alignment: .top)],
                spacing: 20
            ) {
                ForEach(items) { item in
                    ProfilePlaylistCard(item: item, width: 150)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            PlayerClearanceSpacer()
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Platform section glyph

/// 区头平台标：直接画在页面背景上，不套玻璃容器，
/// 用页面主墨色（浅色模式黑、深色模式白，Color.primary），
/// 所有平台一致、两种模式都看得清。网易与 QQ 用 Simple Icons
/// （CC0）轮廓路径；酷狗没有现成开源路径，用描边 K 字标；
/// 汽水用音符。彩色品牌图直接模板渲染会变方块，不走那条路。
struct PlatformSectionGlyph: View {
    let platform: LXCatalogPlatform

    private static let qqPath = "M21.395 15.035a40 40 0 0 0-.803-2.264l-1.079-2.695c.001-.032.014-.562.014-.836C19.526 4.632 17.351 0 12 0S4.474 4.632 4.474 9.241c0 .274.013.804.014.836l-1.08 2.695a39 39 0 0 0-.802 2.264c-1.021 3.283-.69 4.643-.438 4.673c.54.065 2.103-2.472 2.103-2.472c0 1.469.756 3.387 2.394 4.771c-.612.188-1.363.479-1.845.835c-.434.32-.379.646-.301.778c.343.578 5.883.369 7.482.189c1.6.18 7.14.389 7.483-.189c.078-.132.132-.458-.301-.778c-.483-.356-1.233-.646-1.846-.836c1.637-1.384 2.393-3.302 2.393-4.771c0 0 1.563 2.537 2.103 2.472c.251-.03.581-1.39-.438-4.673"

    var body: some View {
        Group {
            switch platform {
            case .wy:
                SVGPathShape(data: PlatformGlyph.neteasePath)
                    .fill(Color.primary)
                    .padding(3)
            case .tx:
                SVGPathShape(data: Self.qqPath)
                    .fill(Color.primary)
                    .padding(3)
            case .kg:
                KugouMarkShape()
                    .stroke(Color.primary, style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round))
                    .padding(3)
            case .sd:
                Image(systemName: "music.note")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(Color.primary)
            default:
                Image(systemName: "music.note.list")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(Color.primary)
            }
        }
        .accessibilityHidden(true)
    }
}

/// 酷狗 K 字标：竖笔 + 两条斜笔，24 网格描边。
private struct KugouMarkShape: Shape {
    func path(in rect: CGRect) -> Path {
        let scale = min(rect.width, rect.height) / 24
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * scale, y: rect.minY + y * scale)
        }
        var path = Path()
        path.move(to: point(7, 4))
        path.addLine(to: point(7, 20))
        path.move(to: point(17.5, 4))
        path.addLine(to: point(8, 12))
        path.move(to: point(9.5, 13))
        path.addLine(to: point(18, 20))
        return path
    }
}
#endif

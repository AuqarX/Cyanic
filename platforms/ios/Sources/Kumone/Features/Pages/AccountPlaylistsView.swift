#if os(iOS)
import SwiftUI

struct NeteaseAccountPlaylistsView: View {
    @EnvironmentObject private var account: AccountStore

    var body: some View {
        List {
            if account.userPlaylists.isEmpty {
                Text(account.isLoggedIn ? "暂无网易云歌单" : "登录网易云后查看歌单")
                    .foregroundStyle(.secondary)
            }
            ForEach(account.userPlaylists) { playlist in
                NavigationLink(value: Destination.playlist(playlist.id)) {
                    HStack(spacing: 12) {
                        CachedAsyncImage(url: playlist.coverURL?.resizedImageURL(160)) {
                            Color.secondary.opacity(0.15)
                        }
                        .frame(width: 52, height: 52)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        VStack(alignment: .leading, spacing: 4) {
                            Text(playlist.name).font(.body.weight(.semibold)).lineLimit(1)
                            Text("\(playlist.trackCount) 首").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .navigationTitle("网易云歌单")
        .navigationBarTitleDisplayMode(.inline)
        .task { if account.isLoggedIn { await account.refreshLibrary() } }
        .refreshable { if account.isLoggedIn { await account.refreshLibrary() } }
    }
}

/// Playlists of the signed-in Kugou and QQ Music accounts.
struct AccountPlaylistsView: View {
    @EnvironmentObject private var qqMusic: QQMusicSessionStore
    @EnvironmentObject private var kugou: KugouSessionStore

    @State private var kugouLists: [KugouAPI.CloudPlaylist] = []
    @State private var qqLists: [QQMusicAPI.AccountPlaylist] = []
    @State private var isLoading = false
    @State private var kugouError: String?
    @State private var qqError: String?

    var body: some View {
        List {
            if !kugou.isLoggedIn && !qqMusic.isLoggedIn {
                Text("登录酷狗音乐或 QQ 音乐后，这里会显示你的歌单。")
                    .foregroundStyle(.secondary)
            }
            if kugou.isLoggedIn {
                Section {
                    if let kugouError, kugouLists.isEmpty {
                        Text(kugouError).font(.footnote).foregroundStyle(.secondary)
                    }
                    ForEach(kugouLists) { list in
                        NavigationLink {
                            AccountPlaylistTracksView(title: list.name) {
                                let rows = try await KugouAPI.shared.cloudPlaylistSongs(
                                    id: list.id, cookie: kugou.cookie ?? "")
                                return rows.compactMap { Self.kugouTrack($0) }
                            }
                        } label: {
                            row(name: list.name, count: list.count, cover: list.coverURL)
                        }
                    }
                } header: {
                    HStack(spacing: 8) {
                        BrandIconView(name: "BrandKugou").frame(width: 20, height: 20)
                        Text("酷狗音乐")
                    }
                }
            }
            if qqMusic.isLoggedIn {
                Section {
                    if let qqError, qqLists.isEmpty {
                        Text(qqError).font(.footnote).foregroundStyle(.secondary)
                    }
                    ForEach(qqLists) { list in
                        NavigationLink {
                            AccountPlaylistTracksView(title: list.name) {
                                try await LXCatalogService.playlistDetail(source: .tx, id: list.id).tracks
                            }
                        } label: {
                            row(name: list.name, count: list.count, cover: list.coverURL)
                        }
                    }
                } header: {
                    HStack(spacing: 8) {
                        BrandIconView(name: "BrandQQ").frame(width: 20, height: 20)
                        Text("QQ 音乐")
                    }
                }
            }
        }
        .navigationTitle("账号歌单")
        .navigationBarTitleDisplayMode(.inline)
        .overlay {
            if isLoading && kugouLists.isEmpty && qqLists.isEmpty { ProgressView() }
        }
        .task { await load() }
        .refreshable { await load() }
    }

    private func row(name: String, count: Int, cover: String?) -> some View {
        HStack(spacing: 12) {
            CachedAsyncImage(url: cover?.resizedImageURL(160), animated: false) {
                Color.secondary.opacity(0.15)
            }
            .frame(width: 52, height: 52)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                Text(name).font(.body.weight(.semibold)).lineLimit(1)
                if count > 0 {
                    Text("\(count) 首").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    @MainActor
    private func load() async {
        isLoading = true
        defer { isLoading = false }
        if kugou.isLoggedIn, let cookie = await kugou.cookieWithDevice() {
            do {
                kugouLists = try await KugouAPI.shared.userPlaylists(cookie: cookie)
                kugouError = kugouLists.isEmpty ? "没有读取到歌单，详情见 设置 → 诊断日志" : nil
            } catch {
                kugouError = "酷狗歌单读取失败：\(error.localizedDescription)"
                DiagnosticLogStore.shared.append(level: .error, category: "Kugou", message: "云歌单读取失败", detail: "\(error)")
            }
        }
        if qqMusic.isLoggedIn, let cookie = qqMusic.cookie {
            do {
                qqLists = try await QQMusicAPI.shared.userPlaylists(cookie: cookie)
                qqError = qqLists.isEmpty ? "没有读取到歌单，详情见 设置 → 诊断日志" : nil
            } catch {
                qqError = "QQ 音乐歌单读取失败：\(error.localizedDescription)"
                DiagnosticLogStore.shared.append(level: .error, category: "QQ 音乐", message: "账号歌单读取失败", detail: "\(error)")
            }
        }
    }

    /// Cloud-playlist rows name the song "歌手 - 歌名"; split it for the shared track parser.
    static func kugouTrack(_ raw: [String: Any]) -> Track? {
        var item = raw
        if item["songname"] == nil, let full = (raw["name"] ?? raw["filename"]) as? String {
            let parts = full.components(separatedBy: " - ")
            if parts.count >= 2 {
                item["singername"] = item["singername"] ?? parts[0]
                item["songname"] = parts.dropFirst().joined(separator: " - ")
            } else {
                item["songname"] = full
            }
        }
        if item["timelength"] == nil, let seconds = raw["timelen"] as? Int { item["timelength"] = seconds }
        return LXCatalogService.parseTrack(item, source: .kg)
    }
}

struct AccountPlaylistTracksView: View {
    let title: String
    let load: () async throws -> [Track]

    @State private var tracks: [Track] = []
    @State private var isLoading = true
    @State private var errorMessage: String?

    var body: some View {
        ScrollView {
            Color.clear.frame(height: 0).bottomDockScrollProbe()
            if isLoading {
                ProgressView().frame(maxWidth: .infinity, minHeight: 240)
            } else if let errorMessage, tracks.isEmpty {
                Text(errorMessage)
                    .foregroundStyle(.secondary)
                    .padding(24)
            } else {
                TrackListView(tracks: tracks)
                PlayerClearanceSpacer()
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .playlistChainEntry()
        .task {
            do {
                tracks = try await load()
                if tracks.isEmpty { errorMessage = "这个歌单暂时读取不到歌曲" }
            } catch {
                errorMessage = "读取失败：\(error.localizedDescription)"
            }
            isLoading = false
        }
    }
}

/// "我的歌单" shelf shown at the top of a platform's own home page (Kugou / QQ Music / Qishui).
struct PlatformAccountPlaylists: View {
    let platform: LXCatalogPlatform

    @EnvironmentObject private var qqMusic: QQMusicSessionStore
    @EnvironmentObject private var kugou: KugouSessionStore
    @ObservedObject private var qishui = QishuiSessionStore.shared
    @State private var kugouLists: [KugouAPI.CloudPlaylist] = []
    @State private var qqLists: [QQMusicAPI.AccountPlaylist] = []
    @State private var qishuiLists: [QishuiCatalogService.PlaylistSummary] = []
    @State private var showAll = false

    private var isLoggedIn: Bool {
        switch platform {
        case .kg: return kugou.isLoggedIn
        case .tx: return qqMusic.isLoggedIn
        case .sd: return qishui.isLoggedIn
        default: return false
        }
    }

    private var platformTitle: String {
        switch platform {
        case .kg: return "酷狗音乐"
        case .tx: return "QQ 音乐"
        case .sd: return "汽水音乐"
        default: return platform.displayName
        }
    }

    private var cloudSource: (key: String, name: String) {
        switch platform {
        case .kg: return ("kugou", "酷狗音乐")
        case .tx: return ("qq", "QQ 音乐")
        case .sd: return ("qishui", "汽水音乐")
        default: return (platform.rawValue, platform.displayName)
        }
    }

    private var cloudItems: [CloudPlaylistItem] {
        if platform == .kg {
            let cookie = kugou.cookie ?? ""
            return kugouLists.map { list in
                CloudPlaylistItem(id: list.id, name: list.name, coverURL: list.coverURL, count: list.count) {
                    let rows = try await KugouAPI.shared.cloudPlaylistSongs(id: list.id, cookie: cookie)
                    return rows.compactMap { AccountPlaylistsView.kugouTrack($0) }
                }
            }
        }
        if platform == .sd {
            return qishuiLists.map { list in
                CloudPlaylistItem(id: list.id, name: list.name, coverURL: list.coverURL, count: list.trackCount) {
                    let credential = await MainActor.run { QishuiSessionStore.shared.credential }
                    return try await QishuiCatalogService.playlistDetail(
                        id: list.id, ownerId: list.ownerId, limit: 1000,
                        credential: credential
                    ).tracks
                }
            }
        }
        return qqLists.map { list in
            CloudPlaylistItem(id: list.id, name: list.name, coverURL: list.coverURL, count: list.count) {
                try await LXCatalogService.playlistDetail(source: .tx, id: list.id).tracks
            }
        }
    }

    private var hasContent: Bool {
        !kugouLists.isEmpty || !qqLists.isEmpty || !qishuiLists.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            if isLoggedIn, hasContent {
                VStack(alignment: .leading, spacing: 6) {
                    SectionHeader(title: "我的歌单", action: { showAll = true })
                        .padding(.horizontal, 14)
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(alignment: .top, spacing: 16) {
                            if platform == .kg {
                                ForEach(kugouLists) { list in kugouCard(list) }
                            } else if platform == .sd {
                                ForEach(qishuiLists) { list in qishuiCard(list) }
                            } else {
                                ForEach(qqLists) { list in qqCard(list) }
                            }
                        }
                        .frame(height: Theme.Layout.coverShelfHeight)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                    }
                }
                .padding(.vertical, 14)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18))
                .clipShape(RoundedRectangle(cornerRadius: 18))
            }
        }
        .navigationDestination(isPresented: $showAll) {
            ScrollView {
                PlatformCloudPlaylistsCard(source: cloudSource.key, sourceName: cloudSource.name, items: cloudItems)
                    .padding(.top, 8)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: 16, alignment: .top)], spacing: 18) {
                    if platform == .kg {
                        ForEach(kugouLists) { list in kugouCard(list) }
                    } else if platform == .sd {
                        ForEach(qishuiLists) { list in qishuiCard(list) }
                    } else {
                        ForEach(qqLists) { list in qqCard(list) }
                    }
                }
                .padding(.horizontal, Theme.Layout.contentInset)
                .padding(.top, 8)
                PlayerClearanceSpacer()
            }
            .navigationTitle("\(platformTitle)歌单")
            .navigationBarTitleDisplayMode(.inline)
        }
        .task(id: "\(platform.rawValue)-\(kugou.sessionRevision)-\(qqMusic.sessionRevision)-\(qishui.sessionRevision)") {
            if platform == .kg, kugou.isLoggedIn, let cookie = await kugou.cookieWithDevice() {
                kugouLists = Self.unique((try? await KugouAPI.shared.userPlaylists(cookie: cookie)) ?? [], by: \.id)
            } else if platform == .tx, qqMusic.isLoggedIn, let cookie = qqMusic.cookie {
                qqLists = Self.unique((try? await QQMusicAPI.shared.userPlaylists(cookie: cookie)) ?? [], by: \.id)
            } else if platform == .sd {
                if qishui.isLoggedIn, let credential = qishui.credential {
                    qishuiLists = Self.unique(
                        (try? await QishuiCatalogService.myPlaylists(credential: credential)) ?? [],
                        by: \.id)
                } else {
                    // 退出登录后不能留着旧账号的歌单：点进去只会提示「登录已失效」。
                    qishuiLists = []
                }
            }
            // Keep playlists the user already added up to date every time the page opens.
            if platform != .sd {
                await CloudPlaylistSync.refreshMirrored(source: cloudSource.key, sourceName: cloudSource.name, items: cloudItems)
            }
        }
    }

    /// Duplicate ids make lazy SwiftUI containers misbehave; keep the first of each.
    private static func unique<T>(_ items: [T], by key: KeyPath<T, String>) -> [T] {
        var seen = Set<String>()
        return items.filter { seen.insert($0[keyPath: key]).inserted }
    }

    private func qishuiCard(_ list: QishuiCatalogService.PlaylistSummary) -> some View {
        NavigationLink {
            AccountPlaylistTracksView(title: list.name) {
                let credential = await MainActor.run { QishuiSessionStore.shared.credential }
                return try await QishuiCatalogService.playlistDetail(
                    id: list.id, ownerId: list.ownerId, limit: 1000,
                    credential: credential
                ).tracks
            }
        } label: {
            CoverCardBody(coverURL: list.coverURL?.resizedImageURL(384),
                          title: list.name,
                          subtitle: nil)
        }
        .buttonStyle(.plain)
    }

    private func kugouCard(_ list: KugouAPI.CloudPlaylist) -> some View {
        NavigationLink {
            AccountPlaylistTracksView(title: list.name) {
                let rows = try await KugouAPI.shared.cloudPlaylistSongs(
                    id: list.id, cookie: kugou.cookie ?? "")
                return rows.compactMap { AccountPlaylistsView.kugouTrack($0) }
            }
        } label: {
            CoverCardBody(coverURL: list.coverURL?.resizedImageURL(384),
                          title: list.name, subtitle: "\(list.count) 首")
        }
        .buttonStyle(.plain)
    }

    private func qqCard(_ list: QQMusicAPI.AccountPlaylist) -> some View {
        NavigationLink {
            AccountPlaylistTracksView(title: list.name) {
                try await LXCatalogService.playlistDetail(source: .tx, id: list.id).tracks
            }
        } label: {
            CoverCardBody(coverURL: list.coverURL?.resizedImageURL(384),
                          title: list.name, subtitle: "\(list.count) 首")
        }
        .buttonStyle(.plain)
    }
}#endif
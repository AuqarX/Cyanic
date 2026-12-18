#if os(iOS)
import SwiftUI

/// Cached: creating a RelativeDateTimeFormatter per render is wasteful;
/// the formatter is never mutated after creation.
private let sharedRelativeDateFormatter = RelativeDateTimeFormatter()

/// One account playlist of QQ 音乐 that can be
/// mirrored into the local playlist page, exactly like the NetEase cloud playlists.
struct CloudPlaylistItem: Identifiable, Sendable {
    let id: String
    let name: String
    let coverURL: String?
    let count: Int
    let load: @Sendable () async throws -> [Track]
}

enum CloudPlaylistSync {
    private struct FetchOutcome: Sendable {
        let tracks: [Track]?
        let failed: Bool
    }

    /// Fetches track lists bounded-parallel (three playlists at a
    /// time instead of one sequential round-trip after another).
    /// Results keep input order so upserts and failure reports stay
    /// deterministic.
    private static func fetchAll(_ items: [CloudPlaylistItem]) async -> [FetchOutcome] {
        await PlaylistLoadConcurrency.map(items, maxConcurrent: 3) { item in
            do {
                return FetchOutcome(tracks: try await item.load(), failed: false)
            } catch {
                return FetchOutcome(tracks: nil, failed: true)
            }
        }
    }

    /// Re-fetches every already-added playlist of `source` so the local copies stay current.
    @MainActor
    static func refreshMirrored(source: String, sourceName: String, items: [CloudPlaylistItem]) async {
        let started = Date()
        let store = LocalPlaylistStore.shared
        let mirrored = items.filter { store.containsRemotePlaylist(source: source, key: $0.id) }
        let outcomes = await fetchAll(mirrored)
        for (item, outcome) in zip(mirrored, outcomes) {
            guard let tracks = outcome.tracks, !tracks.isEmpty else { continue }
            store.upsertRemotePlaylist(source: source, remoteKey: item.id, name: item.name,
                                       coverURL: item.coverURL, sourceName: sourceName,
                                       revision: item.count, tracks: tracks)
        }
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "moumusic.cloudsync.\(source)")
        PlaylistLoadTiming.log(
            category: "我的页分区", message: "\(sourceName)镜像歌单已刷新",
            detail: "歌单数：\(mirrored.count) · 耗时：\(PlaylistLoadTiming.milliseconds(since: started))ms")
    }

    /// Imports the selected playlists; returns (added or updated, failed names).
    @MainActor
    static func importSelected(source: String, sourceName: String, items: [CloudPlaylistItem],
                               selected: Set<String>) async -> (changed: Int, failed: [String]) {
        let chosen = items.filter { selected.contains($0.id) }
        let outcomes = await fetchAll(chosen)
        var changed = 0
        var failed: [String] = []
        for (item, outcome) in zip(chosen, outcomes) {
            guard !outcome.failed, let tracks = outcome.tracks else {
                failed.append(item.name)
                continue
            }
            guard !tracks.isEmpty else {
                failed.append("\(item.name)：没有可同步的歌曲")
                continue
            }
            let result = LocalPlaylistStore.shared.upsertRemotePlaylist(
                source: source, remoteKey: item.id, name: item.name, coverURL: item.coverURL,
                sourceName: sourceName, revision: item.count, tracks: tracks)
            if result.inserted || result.changed { changed += 1 }
        }
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "moumusic.cloudsync.\(source)")
        return (changed, failed)
    }
}

/// "云端歌单" card for a platform page: count, last sync, refresh and the picker entry.
struct PlatformCloudPlaylistsCard: View {
    let source: String
    let sourceName: String
    let items: [CloudPlaylistItem]
    /// 账号与平台页要求与设置页分区卡片同款卡面（抬升的
    /// secondarySystemGroupedBackground、圆角 26）；其余页面
    /// 保持原 thinMaterial 卡面。
    var usesSettingsCardStyle = false
    var onRefresh: (() async -> Void)? = nil

    private var local = LocalPlaylistStore.shared
    @AppStorage private var lastSyncTime: Double
    @State private var showPicker = false
    @State private var isRefreshing = false

    init(source: String, sourceName: String, items: [CloudPlaylistItem], usesSettingsCardStyle: Bool = false, onRefresh: (() async -> Void)? = nil) {
        self.source = source
        self.sourceName = sourceName
        self.items = items
        self.usesSettingsCardStyle = usesSettingsCardStyle
        self.onRefresh = onRefresh
        _lastSyncTime = AppStorage(wrappedValue: 0, "moumusic.cloudsync.\(source)")
    }

    private var importedCount: Int {
        items.filter { local.containsRemotePlaylist(source: source, key: $0.id) }.count
    }

    private var lastSyncText: String {
        guard lastSyncTime > 0 else { return "尚未同步云端歌单" }
        let date = Date(timeIntervalSince1970: lastSyncTime)
        return "上次同步 \(sharedRelativeDateFormatter.localizedString(for: date, relativeTo: .now))"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xxl) {
            HStack(spacing: Theme.Spacing.md) {
                Label("云端歌单", systemImage: "music.note.list")
                    .font(AppFont.font(.headline))
                Spacer()
                if isRefreshing { ProgressView().controlSize(.small) }
            }

            Text("已获取 \(items.count) 个\(sourceName)歌单，其中 \(importedCount) 个已加入本地歌单。选择后才会加入本地歌单；已加入的歌单会在每次打开应用时检查更新。")
                .font(AppFont.font(.subheadline))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: Theme.Spacing.md) {
                Image(systemName: lastSyncTime == 0 ? "clock" : "checkmark.circle.fill")
                    .foregroundStyle(lastSyncTime == 0 ? Color.secondary : Color.green)
                Text(lastSyncText)
                    .font(AppFont.font(.caption))
                    .foregroundStyle(.secondary)
                Spacer(minLength: Theme.Spacing.none)
                Button("刷新") {
                    Task {
                        isRefreshing = true
                        await onRefresh?()
                        await CloudPlaylistSync.refreshMirrored(source: source, sourceName: sourceName, items: items)
                        isRefreshing = false
                    }
                }
                .font(AppFont.font(.caption, weight: .semibold))
                .disabled(isRefreshing)
            }

            Button {
                showPicker = true
            } label: {
                Label("选择要加入的歌单（支持全选）", systemImage: "checklist")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(Theme.Spacing.page)
        .modifier(PlatformCloudCardBackground(usesSettingsCardStyle: usesSettingsCardStyle))
        .padding(.horizontal, Theme.Layout.contentInset)
        .sheet(isPresented: $showPicker) {
            NavigationStack {
                PlatformCloudPlaylistPicker(source: source, sourceName: sourceName, items: items)
            }
            .presentationDetents([.large])
        }
    }
}

/// 云端歌单卡背景：默认 thinMaterial 磨砂（圆角 20）；
/// 账号与平台页切设置页同款抬升卡面（圆角 26、无描边）。
private struct PlatformCloudCardBackground: ViewModifier {
    let usesSettingsCardStyle: Bool

    func body(content: Content) -> some View {
        if usesSettingsCardStyle {
            content.background(
                Color(uiColor: .secondarySystemGroupedBackground),
                in: RoundedRectangle(cornerRadius: Theme.Radius.sheet, style: .continuous)
            )
        } else {
            content.cyanStaticSurface(
                in: RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous)
            )
        }
    }
}

struct PlatformCloudPlaylistPicker: View {
    let source: String
    let sourceName: String
    let items: [CloudPlaylistItem]

    private var local = LocalPlaylistStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var selected = Set<String>()
    @State private var isImporting = false

    private var allSelected: Bool {
        !items.isEmpty && Set(items.map(\.id)).isSubset(of: selected)
    }

    init(
        source: String,
        sourceName: String,
        items: [CloudPlaylistItem]
    ) {
        self.source = source
        self.sourceName = sourceName
        self.items = items
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.xxl) {
                VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                    Label("选择要同步的歌单", systemImage: "arrow.down.circle")
                        .font(AppFont.font(.title3, weight: .semibold))
                    Text("只会导入你勾选的歌单。之后应用每次打开都会检查已加入歌单的更新，有变化时自动更新本地副本。")
                        .font(AppFont.font(.subheadline))
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: Theme.Spacing.xl) {
                    Text("已选择 \(selected.count) / \(items.count)")
                        .font(AppFont.font(.caption, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: Theme.Spacing.none)
                    Button(allSelected ? "取消全选" : "全选") {
                        if allSelected { selected.removeAll() } else { selected = Set(items.map(\.id)) }
                    }
                    .font(AppFont.font(.subheadline, weight: .semibold))
                    .disabled(items.isEmpty || isImporting)
                }

                if items.isEmpty {
                    EmptyStateView(icon: "music.note.list", title: "暂时没有云端歌单",
                                   subtitle: "请先刷新，或确认当前账号有可见歌单。")
                        .frame(maxWidth: .infinity, minHeight: 240)
                }

                VStack(spacing: Theme.Spacing.md) {
                    ForEach(items) { item in row(item) }
                }
                PlayerClearanceSpacer()
            }
            .padding(.horizontal, Theme.Spacing.page)
            .padding(.top, Theme.Spacing.page)
        }
        .scrollIndicators(.hidden)
        .navigationTitle("同步歌单")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button {
                    importSelected()
                } label: {
                    if isImporting { ProgressView() } else { Text("添加 \(selected.count)") }
                }
                .disabled(isImporting || selected.isEmpty)
            }
        }
        .task {
            selected = Set(items.filter { local.containsRemotePlaylist(source: source, key: $0.id) }.map(\.id))
        }
    }

    private func row(_ item: CloudPlaylistItem) -> some View {
        let isSelected = selected.contains(item.id)
        let isImported = local.containsRemotePlaylist(source: source, key: item.id)
        return Button {
            if isSelected { selected.remove(item.id) } else { selected.insert(item.id) }
        } label: {
            HStack(spacing: Theme.Spacing.xl) {
                CachedAsyncImage(url: item.coverURL?.resizedImageURL(128), animated: false)
                    .frame(width: 52, height: 52)
                    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous))
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous))
                VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                    HStack(spacing: Theme.Spacing.sm) {
                        Text(item.name)
                            .font(AppFont.font(.body, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if isImported {
                            Text("已加入")
                                .font(AppFont.font(.caption2, weight: .semibold))
                                .foregroundStyle(Theme.accent)
                        }
                    }
                    Text("\(item.count) 首 · \(sourceName)")
                        .font(AppFont.font(.caption))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: Theme.Spacing.none)
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isSelected ? Theme.accent : .secondary)
                    .frame(width: 44, height: 44)
            }
            .padding(Theme.Spacing.lg)
            .background(isSelected ? Theme.accent.opacity(0.10) : Color.primary.opacity(0.045),
                        in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        }
        .buttonStyle(.plain)
        .collectionContextMenu(CollectionMenuModel(
            title: item.name,
            detail: "\(item.count) 首",
            coverURL: item.coverURL?.resizedImageURL(256),
            shareContent: OfficialShareLinkBuilder.playlistContent(
                platform: LXCatalogPlatform(rawValue: source.lowercased()) ?? .aggregate,
                id: item.id, title: item.name,
                coverURL: item.coverURL?.resizedImageURL(512)),
            fetchTracks: { (try? await item.load()) ?? [] },
            emptyTracksMessage: String(localized: "暂时无法读取这张歌单的歌曲")))
    }

    private func importSelected() {
        isImporting = true
        Task {
            let report = await CloudPlaylistSync.importSelected(source: source, sourceName: sourceName,
                                                                items: items, selected: selected)
            isImporting = false
            if report.failed.isEmpty {
                FeedbackCenter.shared.show("已添加 \(report.changed) 个歌单，后续会自动同步更新", kind: .success)
            } else {
                FeedbackCenter.shared.show("已完成部分同步，\(report.failed.count) 个歌单稍后重试", kind: .info)
            }
            dismiss()
        }
    }
}

#endif
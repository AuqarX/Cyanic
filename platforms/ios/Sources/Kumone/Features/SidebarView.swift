#if os(macOS)
import SwiftUI

struct SidebarView: View {
    @Binding var selection: SidebarItem
    @Binding var showLogin: Bool

    @Environment(AccountStore.self) private var account
    @State private var showNewPlaylist = false
    @State private var newPlaylistName = ""
    @State private var avatarImage: PlatformImage?

    var body: some View {
        List {
            Section {
                row(.home, title: "推荐", icon: "house.fill")
                row(.explore, title: "发现", icon: "dot.radiowaves.left.and.right")
                row(.fm, title: "漫游", icon: "wave.3.right.circle.fill")
            }

            if account.hasAuthCookie {
                Section("我的") {
                    row(.likedSongs, title: "我喜欢的音乐", icon: "heart.fill")
                    row(.daily, title: "每日推荐", icon: "calendar")
                    row(.recents, title: "最近播放", icon: "clock.fill")
                    row(.collections, title: "资料库", icon: "music.note.square.stack.fill")
                    row(.cloud, title: "音乐云盘", icon: "icloud.fill")
                }

                if !account.createdPlaylists.isEmpty {
                    Section {
                        ForEach(account.createdPlaylists) { playlist in
                            playlistRow(playlist)
                        }
                    } header: {
                        HStack {
                            Text("创建的歌单")
                            Spacer()
                            Button {
                                showNewPlaylist = true
                            } label: {
                                Image(systemName: "plus")
                                    .font(.system(size: 10, weight: .semibold))
                                    .frame(width: 16, height: 16)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                            // Align with the trailing edge of the playlist rows
                            // (rows carry 6pt list inset + 8pt inner padding).
                            .padding(.trailing, Theme.Spacing.xxl)
                        }
                    }
                }

                if !account.subscribedPlaylists.isEmpty {
                    Section("收藏的歌单") {
                        ForEach(account.subscribedPlaylists) { playlist in
                            playlistRow(playlist)
                        }
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .safeAreaInset(edge: .bottom, spacing: Theme.Spacing.none) {
            accountFooter
        }
        .task(id: account.profile?.avatarUrl) {
            if let url = account.profile?.avatarUrl?.resizedImageURL(96) {
                avatarImage = await ImageCache.shared.image(for: url)
            } else {
                avatarImage = nil
            }
        }
        .alert("新建歌单", isPresented: $showNewPlaylist) {
            TextField("歌单名称", text: $newPlaylistName)
            Button("创建") {
                let name = newPlaylistName.trimmingCharacters(in: .whitespaces)
                newPlaylistName = ""
                guard !name.isEmpty else { return }
                Task {
                    do {
                        // 阶段4 插件单路：经网易云插件建歌单，
                        // 无插件明确报错不静默。
                        guard let plugin = PluginManager.shared.platform(for: .netease) else {
                            throw SidebarPlaylistError.pluginUnavailable
                        }
                        _ = try await plugin.createPlaylist(name: name, isPrivate: false)
                        await account.refreshLibrary()
                        FeedbackCenter.shared.show(String(localized: "歌单已创建"), kind: .success)
                    } catch {
                        FeedbackCenter.shared.show(error.localizedDescription, kind: .failure)
                    }
                }
            }
            Button("取消", role: .cancel) { newPlaylistName = "" }
        }
    }

    private func row(_ item: SidebarItem, title: LocalizedStringKey, icon: String) -> some View {
        SidebarRow(
            title: title, icon: icon, isSelected: selection == item,
            action: { selection = item }
        )
    }

    /// 侧栏歌单菜单模型：收藏切换后刷新账号歌单列表，
    /// 与统一菜单前的「取消收藏」行为一致（列表即时更新）。
    @MainActor
    private func sidebarPlaylistModel(_ playlist: PlaylistSummary) -> CollectionMenuModel {
        var model = CollectionMenuModel.netEasePlaylist(playlist)
        if let toggle = model.toggleCollect {
            model.toggleCollect = {
                toggle()
                Task { await account.refreshLibrary() }
            }
        }
        return model
    }

    @MainActor
    private func playlistRow(_ playlist: PlaylistSummary) -> some View {
        SidebarPlaylistRow(
            playlist: playlist,
            isSelected: selection == .playlist(playlist.id),
            action: { selection = .playlist(playlist.id) }
        )
        .collectionContextMenu(sidebarPlaylistModel(playlist)) {
            if playlist.creator?.userId == account.profile?.userId {
                Divider()
                Button("删除歌单", role: .destructive) {
                    Task {
                        do {
                            guard let plugin = PluginManager.shared.platform(for: .netease) else {
                                throw SidebarPlaylistError.pluginUnavailable
                            }
                            try await plugin.deletePlaylist(id: playlist.id)
                            await account.refreshLibrary()
                            FeedbackCenter.shared.show("已删除歌单", kind: .success)
                        } catch {
                            FeedbackCenter.shared.show("删除歌单失败：\(error.localizedDescription)", kind: .failure)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var accountFooter: some View {
        VStack(spacing: Theme.Spacing.none) {
            Divider().opacity(0.35)
            if let profile = account.profile {
                AccountChip(profile: profile, avatarImage: avatarImage)
                    .padding(.horizontal, Theme.Spacing.lg)
                    .padding(.vertical, Theme.Spacing.sm)
            } else {
                Button {
                    showLogin = true
                } label: {
                    HStack(spacing: Theme.Spacing.md) {
                        Image(systemName: "person.crop.circle")
                            .font(.system(size: 18))
                            .foregroundStyle(.secondary)
                        Text("登录网易云音乐")
                            .font(AppFont.font(size: 12.5, weight: .medium))
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, Theme.Spacing.xxl)
                .padding(.vertical, Theme.Spacing.lg)
            }
        }
        .background(Theme.Glass.staticMaterial)
    }
}

// MARK: - Account chip

private struct AccountChip: View {
    let profile: UserProfile
    let avatarImage: PlatformImage?

    @Environment(AccountStore.self) private var account
    @State private var showPopover = false
    @State private var isHovering = false

    var body: some View {
        Button {
            showPopover.toggle()
        } label: {
            HStack(spacing: Theme.Spacing.md) {
                avatar(diameter: 26)
                VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                    Text(profile.nickname)
                        .font(AppFont.font(size: 12.5, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if profile.vipType > 0 {
                        Text("黑胶 VIP")
                            .font(AppFont.font(size: 9.5, weight: .medium))
                            .foregroundStyle(Theme.accent)
                    }
                }
                Spacer(minLength: Theme.Spacing.none)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, Theme.Spacing.md)
            .padding(.vertical, Theme.Spacing.sm)
            .background(
                RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous)
                    .fill(isHovering ? Color.primary.opacity(0.06) : .clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(AppAnimation.quick) { isHovering = hovering }
        }
        .popover(isPresented: $showPopover, arrowEdge: .top) {
            accountCard
        }
    }

    @ViewBuilder
    private func avatar(diameter: CGFloat) -> some View {
        if let avatarImage {
            Image(platformImage: avatarImage.circularCropped(diameter: diameter))
                .resizable()
                .frame(width: diameter, height: diameter)
        } else {
            Image(systemName: "person.crop.circle.fill")
                .font(.system(size: diameter - 2))
                .foregroundStyle(.tertiary)
                .frame(width: diameter, height: diameter)
        }
    }

    private var accountCard: some View {
        VStack(spacing: Theme.Spacing.xl) {
            avatar(diameter: 56)
                .shadow(color: .black.opacity(0.15), radius: 6, y: 2)
            VStack(spacing: Theme.Spacing.xs) {
                HStack(spacing: Theme.Spacing.sm) {
                    Text(profile.nickname)
                        .font(AppFont.font(size: 14, weight: .semibold))
                    if profile.vipType > 0 {
                        VIPBadge()
                    }
                }
                if let signature = profile.signature, !signature.isEmpty {
                    Text(signature)
                        .font(AppFont.font(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                }
            }
            Divider().opacity(0.4)
            Button {
                showPopover = false
                Task { await account.logout() }
            } label: {
                Text("退出登录")
                    .font(AppFont.font(size: 12.5, weight: .medium))
                    .foregroundStyle(Theme.accent)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, Theme.Spacing.md)
                    .background(Theme.accent.opacity(0.1), in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.pressable)
        }
        .padding(Theme.Spacing.page)
        .frame(width: 220)
    }
}

// MARK: - Rows

private struct SidebarRow: View {
    let title: LocalizedStringKey
    let icon: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label {
                Text(title)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            } icon: {
                Image(systemName: icon)
                    .foregroundStyle(Theme.accent)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Theme.Spacing.md)
            .padding(.vertical, Theme.Spacing.sm)
            .background(selectionBackground)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowInsets(EdgeInsets(top: 1, leading: 0, bottom: 1, trailing: 6))
    }

    @ViewBuilder
    private var selectionBackground: some View {
        if isSelected {
            RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous)
                .fill(Color.secondary.opacity(0.22))
        }
    }
}
#endif

#if os(macOS)
private struct SidebarPlaylistRow: View {
    let playlist: PlaylistSummary
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: Theme.Spacing.md) {
                CachedAsyncImage(url: playlist.coverURL?.resizedImageURL(64), animated: false)
                    .frame(width: 22, height: 22)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.badge, style: .continuous))
                Text(playlist.name)
                    .font(AppFont.font(size: 12.5))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: Theme.Spacing.none)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Theme.Spacing.md)
            .padding(.vertical, Theme.Spacing.xs)
            .background(selectionBackground)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowInsets(EdgeInsets(top: 1, leading: 0, bottom: 1, trailing: 6))
    }

    @ViewBuilder
    private var selectionBackground: some View {
        if isSelected {
            RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous)
                .fill(Color.secondary.opacity(0.22))
        }
    }
}
private enum SidebarPlaylistError: LocalizedError {
    case pluginUnavailable

    var errorDescription: String? { "网易云插件未启用，无法操作歌单" }
}

#endif

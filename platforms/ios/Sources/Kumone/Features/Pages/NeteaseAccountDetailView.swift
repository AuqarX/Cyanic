#if os(iOS)
import SwiftUI

/// 网易云账号详情页（fix173）：与 QQ 账号页同设计
/// 语言。数据走插件统计（profile）+ 宿主徽标等级
/// 读侧；关注歌手进现行关注页，粉丝只有官方计数
/// （插件无粉丝列表能力，如实呈现不编列表），
/// 歌单与听歌排行进现行页面。
struct NeteaseAccountDetailView: View {
    let initialSection: ProviderProfileSection

    @Environment(AccountStore.self) private var account
    @ObservedObject private var pluginManager = PluginManager.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.section) {
                if account.isLoggedIn, let profile = account.profile {
                    headerCard(profile)
                    entryCard(profile)
                } else if PluginLoginRouting.isPluginManaged(.wy) {
                    EmptyStateView(
                        icon: "person.crop.circle.badge.plus",
                        title: "尚未登录网易云音乐",
                        subtitle: "返回「我的」页登录后查看账号资料")
                        .frame(minHeight: 320)
                } else {
                    VStack(spacing: Theme.Spacing.xxl) {
                        EmptyStateView(
                            icon: "puzzlepiece.extension",
                            title: "网易云插件未启用",
                            subtitle: "启用插件后可查看账号资料")
                            .frame(minHeight: 260)
                        NavigationLink(value: Destination.pluginManager) {
                            Text("去插件管理")
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                PlayerClearanceSpacer()
            }
            .padding(.vertical, Theme.Spacing.page)
        }
        .navigationTitle("网易云账号")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await account.bootstrap()
            await account.refreshMembershipBadge()
        }
        .refreshable { await account.bootstrap() }
    }

    private func headerCard(_ profile: UserProfile) -> some View {
        ZStack(alignment: .bottomLeading) {
            Group {
                if let background = profile.backgroundUrl ?? profile.avatarUrl {
                    CachedAsyncImage(url: background.resizedImageURL(1024), animated: false) {
                        Color.black.opacity(0.55)
                    }
                    .scaledToFill()
                    .blur(radius: 18)
                    .clipped()
                    .overlay(Color.black.opacity(0.38))
                } else {
                    Color.black.opacity(0.55)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(minHeight: 190)

            VStack(alignment: .leading, spacing: Theme.Spacing.page) {
                HStack(alignment: .center, spacing: Theme.Spacing.xxl) {
                    CachedAsyncImage(url: profile.avatarUrl?.resizedImageURL(384)) {
                        Image(systemName: "person.crop.circle.fill")
                            .resizable().scaledToFit().foregroundStyle(.white.opacity(0.8))
                    }
                    .frame(width: 72, height: 72)
                    .clipShape(Circle())
                    .overlay(Circle().strokeBorder(.white.opacity(0.35), lineWidth: 1))
                    VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                        HStack(spacing: Theme.Spacing.sm) {
                            Text(profile.nickname)
                                .font(AppFont.font(size: 19, weight: .bold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            if profile.level > 0 {
                                Text("Lv.\(profile.level)")
                                    .font(AppFont.font(size: 11, weight: .bold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, Theme.Spacing.sm)
                                    .padding(.vertical, Theme.Spacing.micro)
                                    .background(.white.opacity(0.22), in: Capsule())
                            }
                        }
                        Text("网易云音乐 · 已登录")
                            .font(AppFont.font(size: 12.5))
                            .foregroundStyle(.white.opacity(0.85))
                        if let badge = OfficialMembershipBadge.netease(
                            name: account.pluginMembership?.name,
                            vipType: account.vipType,
                            isMember: account.hasActiveVIP,
                            level: account.membershipLevel,
                            iconURL: account.membershipIconURL) {
                            ProfileCardMembershipBadge(badge: badge)
                        } else if !account.hasActiveVIP {
                            Text("非会员")
                                .font(AppFont.font(size: 12))
                                .foregroundStyle(.white.opacity(0.85))
                        }
                        if let signature = profile.signature, !signature.isEmpty {
                            Text(signature)
                                .font(AppFont.font(size: 12.5))
                                .foregroundStyle(.white.opacity(0.85))
                                .lineLimit(2)
                        }
                    }
                    Spacer(minLength: Theme.Spacing.none)
                }
                HStack(spacing: Theme.Spacing.none) {
                    statCell(label: "关注", value: profile.follows)
                    statCell(label: "粉丝", value: profile.followeds)
                    statCell(label: "歌单", value: account.userPlaylists.count)
                    statCell(label: "听歌", value: profile.listenSongs)
                }
            }
            .padding(Theme.Spacing.page)
        }
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        .padding(.horizontal, Theme.Spacing.page)
    }

    private func statCell(label: String, value: Int) -> some View {
        VStack(spacing: Theme.Spacing.sm) {
            Text("\(value)")
                .font(AppFont.font(size: 18, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(label)
                .font(AppFont.font(.caption))
                .foregroundStyle(.white.opacity(0.85))
        }
        .frame(maxWidth: .infinity)
        .accessibilityLabel("\(label) \(value)")
    }

    private func entryCard(_ profile: UserProfile) -> some View {
        VStack(spacing: Theme.Spacing.none) {
            NavigationLink(value: Destination.followedArtistsAll(.wy)) {
                entryRow(icon: "music.mic", title: "关注的歌手", value: "\(profile.follows)")
            }
            .buttonStyle(.plain)
            Divider().padding(.leading, Theme.Spacing.xxl)
            NavigationLink(value: Destination.neteaseAccountPlaylists) {
                entryRow(icon: "music.note.list", title: "我的歌单", value: "\(account.userPlaylists.count)")
            }
            .buttonStyle(.plain)
            Divider().padding(.leading, Theme.Spacing.xxl)
            NavigationLink(value: Destination.listeningRank(.wy)) {
                entryRow(icon: "chart.bar.fill", title: "听歌排行", value: "\(profile.listenSongs) 首")
            }
            .buttonStyle(.plain)
            Divider().padding(.leading, Theme.Spacing.xxl)
            entryRow(icon: "person.2.fill", title: "粉丝", value: "\(profile.followeds)")
            Text("粉丝列表暂无官方读取通道，仅显示官方计数")
                .font(AppFont.font(.caption))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Theme.Spacing.xxl)
                .padding(.bottom, Theme.Spacing.lg)
        }
        .cyanStaticSurface(in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        .padding(.horizontal, Theme.Spacing.page)
    }

    private func entryRow(icon: String, title: String, value: String) -> some View {
        HStack(spacing: Theme.Spacing.xl) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Theme.accent)
                .frame(width: 24)
            Text(title)
                .font(AppFont.font(.body))
                .foregroundStyle(.primary)
            Spacer()
            Text(value)
                .font(AppFont.font(.body, weight: .semibold, design: .rounded))
                .foregroundStyle(.primary)
            Image(systemName: "chevron.right")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, Theme.Spacing.xxl)
        .padding(.vertical, Theme.Spacing.lg)
        .contentShape(Rectangle())
    }
}
#endif

#if os(iOS)
import SwiftUI

/// Account page of QQ 音乐, opened from that platform's own
/// home page. Login, membership and cloud playlists live here, not in a mixed account list.
struct PlatformAccountPage: View {
    let platform: LXCatalogPlatform

    @Environment(QQMusicSessionStore.self) private var qqMusic
    @Environment(\.dismiss) private var dismiss
    /// 观察插件启停：状态文案与按钮三态随插件在场翻转。
    @ObservedObject private var pluginManager = PluginManager.shared
    /// 插件登录呈现（非 nil 时走 PluginLoginSheet，
    /// 阶段4 唯一登录呈现）。
    @State private var pluginLoginTarget: PluginLoginTarget?
    /// 本页发起登录后武装：登录态翻转时才弹成功反馈。
    @State private var loginArmed = false
    @State private var confirmSignOut = false

    private var title: String { "QQ 音乐" }
    private var isLoggedIn: Bool { qqMusic.isLoggedIn }
    private var avatarURL: String? { qqMusic.avatarURL }

    private var statusText: String {
        guard isLoggedIn else {
            return PluginLoginRouting.isPluginManaged(platform)
                ? "未登录 · 点击登录"
                : "未启用 · 需安装 QQ 音乐插件"
        }
        let vip = qqMusic.isVIP.map { $0 ? " · 会员" : " · 非会员" } ?? ""
        return (qqMusic.profileName ?? "已登录") + vip
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Spacing.section) {
                    MouGlassCard {
                        VStack(alignment: .leading, spacing: Theme.Spacing.xxl) {
                            HStack(spacing: Theme.Spacing.xxl) {
                                accountAvatar
                                VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                                    Text(title).font(AppFont.font(.title3, weight: .semibold))
                                    Text(statusText)
                                        .font(AppFont.font(.subheadline))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                                Spacer(minLength: Theme.Spacing.none)
                                if isLoggedIn {
                                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).font(.title3)
                                }
                            }
                            if isLoggedIn {
                                Button(role: .destructive) { confirmSignOut = true } label: {
                                    Text("退出登录").frame(maxWidth: .infinity, minHeight: 40)
                                }
                                .buttonStyle(.bordered)
                            } else if PluginLoginRouting.isPluginManaged(platform) {
                                Button { presentLogin() } label: {
                                    Text("登录\(title)").frame(maxWidth: .infinity, minHeight: 44)
                                }
                                .buttonStyle(.borderedProminent)
                            } else {
                                NavigationLink(value: Destination.pluginManager) {
                                    Text("去插件管理").frame(maxWidth: .infinity, minHeight: 44)
                                }
                                .buttonStyle(.borderedProminent)
                            }
                            Text("账号登录只用于同步资料、歌单和播放记录；播放来源由设置里的播放来源决定。")
                                .font(AppFont.font(.caption))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)

                    if isLoggedIn {
                        PlatformAccountPlaylists(platform: platform)
                    }
                    PlayerClearanceSpacer()
                }
                .padding(.top, Theme.Spacing.xl)
            }
            // 货架卡片走 Destination value 导航（#123 栈序
            // 统一），本 sheet 栈须注册同一套目标承接。
            .appDestinations()
            .navigationTitle("\(title)账号")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
            .sheet(item: $pluginLoginTarget) { target in
                PluginLoginRouting.sheetContent(for: target)
            }
            // 登录成功反馈只在本页发起过登录时庆祝：冷启动
            // 会话恢复的翻转不误报。
            .onChange(of: isLoggedIn) { _, loggedIn in
                if loggedIn, loginArmed {
                    loginArmed = false
                    FeedbackCenter.shared.show("\(title)登录成功", kind: .success)
                }
            }
            .confirmationDialog("退出\(title)登录？", isPresented: $confirmSignOut, titleVisibility: .visible) {
                Button("退出登录", role: .destructive) { performSignOut() }
                Button("取消", role: .cancel) {}
            }
        }
    }

    /// 登录入口分发（阶段4 插件单路）：插件在场弹
    /// 插件登录页；未启用时按钮区已改走插件管理。
    private func presentLogin() {
        loginArmed = true
        if let target = PluginLoginRouting.target(for: platform) {
            pluginLoginTarget = target
        }
    }

    /// 退出登录：恒经 PluginAccountBridge 登出
    /// （插件 revoke/clear + 同步清凭证存储）。
    private func performSignOut() {
        guard let provider = PluginLoginRouting.provider(for: platform) else { return }
        Task {
            await PluginLoginRouting.signOut(provider: provider)
            FeedbackCenter.shared.show("已退出\(title)登录", kind: .success)
        }
    }

    @ViewBuilder
    private var accountAvatar: some View {
        if isLoggedIn, let avatarURL {
            CachedAsyncImage(url: avatarURL.resizedImageURL(160)) {
                PlatformMarkPlaceholder(platform: platform, size: 52)
            }
            .frame(width: 52, height: 52)
            .clipShape(Circle())
        } else {
            PlatformMarkPlaceholder(platform: platform, size: 52)
        }
    }
}
#endif
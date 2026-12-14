#if os(iOS)
import SwiftUI

/// 汽水账号在「我的」页的官方最近播放。收藏专辑、关注歌手与
/// 账号歌单已统一迁到资料库 tab（歌手/专辑/歌单段），这里
/// 只保留汽水官方最近播放，不再重复呈现收藏数据。
struct QishuiAccountLibrary: View {
    @ObservedObject private var session = QishuiSessionStore.shared
    @State private var recentTracks: [Track] = []
    @State private var isLoading = false
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 8) {
                Text("汽水最近播放")
                    .font(.headline.weight(.semibold))
                Spacer(minLength: 0)
                if isLoading { ProgressView().controlSize(.small) }
            }

            if !session.isLoggedIn {
                Text("登录汽水音乐后，这里会显示官方最近播放。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if isLoading && recentTracks.isEmpty {
                Text("正在读取汽水账号…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else if recentTracks.isEmpty {
                Text(errorMessage ?? "汽水账号暂时没有最近播放")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                shortcutRow(title: "最近播放",
                            subtitle: "\(recentTracks.count) 首",
                            cover: recentTracks.first?.album.picUrl,
                            systemImage: "clock.fill",
                            tint: .orange) {
                    AccountPlaylistTracksView(title: "最近播放", platformName: "汽水音乐") {
                        () async throws -> [Track] in recentTracks
                    }
                }
            }

            if let errorMessage, !recentTracks.isEmpty {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .task(id: session.sessionRevision) { await load() }
    }

    private func shortcutRow<Destination: View>(
        title: String, subtitle: String, cover: String?, systemImage: String, tint: Color,
        @ViewBuilder destination: @escaping () -> Destination
    ) -> some View {
        NavigationLink {
            destination()
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    if let cover {
                        CachedAsyncImage(url: cover.resizedImageURL(160)) {
                            tint.opacity(0.18)
                        }
                    } else {
                        LinearGradient(colors: [tint.opacity(0.85), tint.opacity(0.5)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing)
                    }
                    Image(systemName: systemImage)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.22), radius: 3, y: 1)
                }
                .frame(width: 44, height: 44)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.subheadline.weight(.semibold)).lineLimit(1)
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func load() async {
        guard session.isLoggedIn, let credential = session.credential else {
            recentTracks = []
            errorMessage = nil
            return
        }
        errorMessage = nil
        isLoading = recentTracks.isEmpty
        defer { isLoading = false }
        do {
            recentTracks = try await QishuiCatalogService.recentPlayed(limit: 60, credential: credential)
        } catch {
            if recentTracks.isEmpty {
                errorMessage = "最近播放读取失败：\(error.localizedDescription)"
            }
            DiagnosticLogStore.shared.append(level: .error, category: "汽水",
                                             message: "最近播放读取失败",
                                             detail: error.localizedDescription)
        }
    }
}
#endif

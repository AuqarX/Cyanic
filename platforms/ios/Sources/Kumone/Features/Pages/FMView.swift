import SwiftUI

/// 私人漫游 — immersive personal FM page.
struct FMView: View {
    // 状态隔离（性能治理，审计 #2）：只观察变化才发布的
    // 直读，播放进度/歌词发布不触发本页 body 重算；
    // 播放动作走 PlayerService.shared。
    private var player: PlayerService { PlayerService.shared }
    @Environment(AccountStore.self) private var account
    @Environment(\.openLogin) private var openLogin
    @Environment(\.colorScheme) private var colorScheme
    /// tab 过渡背板抵消位移（fix186）：整栈微移
    /// 时封面背板反向抵消保持静止。
    @Environment(\.tabBackdropCounterOffsetX) private var backdropCounterOffsetX

    var body: some View {
        ZStack {
            backdrop
            if account.hasAuthCookie {
                content
            } else {
                loginPrompt
            }
        }
        .navigationTitle("漫游")
        .compatHiddenToolbarBackground()
    }

    private var track: Track? {
        player.isFMMode ? player.currentTrack : nil
    }

    // MARK: - Backdrop

    private var backdrop: some View {
        ZStack {
            Platform.windowBackgroundColor
            if let cover = track?.album.picUrl?.resizedImageURL(384) {
                // 降采样后模糊（Coda 借鉴 #4）：1/5 分辨率
                // 渲染 + 半径 16 模糊栅格化再放大，等效
                // 半径 80 全屏实时模糊。
                GeometryReader { proxy in
                    CachedAsyncImage(url: cover, maxPixelSize: 384)
                        .scaledToFill()
                        .frame(width: proxy.size.width / 5, height: proxy.size.height / 5)
                        .clipped()
                        .blur(radius: 16)
                        .drawingGroup()
                        .scaleEffect(5 * 1.2)
                        .frame(width: proxy.size.width, height: proxy.size.height)
                }
                .opacity(colorScheme == .dark ? 0.45 : 0.3)
                .saturation(1.4)
            }
            LinearGradient(
                colors: [.clear, Platform.windowBackgroundColor.opacity(0.6)],
                startPoint: .top, endPoint: .bottom
            )
        }
        .ignoresSafeArea()
        // 背板抵消位移（fix186）：横向扩边 20pt
        // 后反向抵消整栈微移，背板静止且不露边带。
        .padding(.horizontal, -20)
        .offset(x: backdropCounterOffsetX)
        .animation(AppAnimation.smooth, value: track?.id)
    }

    // MARK: - Content

    private var content: some View {
        VStack(spacing: Theme.Spacing.wide) {
            Spacer()

            coverArt
                .scaleEffect(player.isPlaying && player.isFMMode ? 1 : 0.94)
                .animation(AppAnimation.bouncy, value: player.isPlaying && player.isFMMode)

            VStack(spacing: Theme.Spacing.sm) {
                HStack(spacing: Theme.Spacing.md) {
                    // 左侧等宽占位让歌名文字本身居中，VIP 只跟在文字后面。
                    if track?.isVIP == true {
                        VIPBadge(level: track?.vipLevel ?? 1).hidden()
                    }
                    Text(track?.name ?? String(localized: "私人漫游"))
                        .font(AppFont.font(size: 22, weight: .bold))
                        .lineLimit(1)
                    if track?.isVIP == true {
                        VIPBadge(level: track?.vipLevel ?? 1)
                    }
                }
                Text(track?.artistNames ?? String(localized: "根据你的口味漫游好音乐"))
                    .font(AppFont.font(size: 14))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: 420)

            if player.isFMMode {
                controls
            } else {
                Button {
                    player.startFM()
                } label: {
                    Label("开始漫游", systemImage: "wave.3.right")
                        .font(AppFont.font(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, Theme.Spacing.wide)
                        .padding(.vertical, Theme.Spacing.xl)
                        .background(Theme.accentGradient, in: Capsule())
                        .shadow(color: Theme.accent.opacity(0.35), radius: 10, y: 3)
                }
                .buttonStyle(.pressable)
            }

            Spacer()
            Spacer()
        }
        .padding(.horizontal, 40)
    }

    /// 封面区：有当前曲目时挂统一单曲长按菜单。
    @ViewBuilder
    private var coverArt: some View {
        if let track {
            coverStack.trackContextMenu(track: track)
        } else {
            coverStack
        }
    }

    private var coverStack: some View {
        ZStack {
            if let cover = track?.album.picUrl?.resizedImageURL(768) {
                CachedAsyncImage(url: cover, maxPixelSize: 768)
                    .frame(width: 300, height: 300)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
                    .shadow(color: .black.opacity(0.35), radius: 28, y: 14)
            } else {
                RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                    .fill(.quaternary.opacity(0.4))
                    .frame(width: 300, height: 300)
                    .overlay(
                        Image(systemName: "wave.3.right.circle")
                            .font(.system(size: 56, weight: .light))
                            .foregroundStyle(.tertiary)
                    )
            }
        }
    }

    private var controls: some View {
        HStack(spacing: Theme.Spacing.wide) {
            Button {
                player.fmTrash()
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 48, height: 48)
                    .background(.primary.opacity(0.06), in: Circle())
            }
            .buttonStyle(.pressable)
            .help("不喜欢，换一首")

            Button {
                player.togglePlayPause()
            } label: {
                ZStack {
                    Circle()
                        .fill(Theme.accentGradient)
                        .frame(width: 64, height: 64)
                        .shadow(color: Theme.accent.opacity(0.4), radius: 12, y: 4)
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 24, weight: .bold))
                        .foregroundStyle(.white)
                        .contentTransition(.opacity)
                }
            }
            .buttonStyle(.pressable)

            Button {
                player.fmNext()
            } label: {
                Image(systemName: "forward.fill")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 48, height: 48)
                    .background(.primary.opacity(0.06), in: Circle())
            }
            .buttonStyle(.pressable)
            .help("下一首")

            if let track {
                LikeButton(trackID: track.id, size: 16)
                    .frame(width: 48, height: 48)
                    .background(.primary.opacity(0.06), in: Circle())
            }
        }
    }

    private var loginPrompt: some View {
        VStack(spacing: Theme.Spacing.page) {
            Image(systemName: "wave.3.right.circle")
                .font(.system(size: 52, weight: .light))
                .foregroundStyle(.tertiary)
            Text("登录后开启私人漫游")
                .font(AppFont.font(.headline))
            Text("网易云会根据你的听歌口味推荐音乐")
                .font(AppFont.font(.subheadline))
                .foregroundStyle(.secondary)
            Button("登录") { openLogin() }
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
        }
    }
}

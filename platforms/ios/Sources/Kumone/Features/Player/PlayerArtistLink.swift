import SwiftUI

/// 播放页内歌手链接与呈现动作（#139 自 NowPlayingView.swift 机械拆分，
/// 行为不变）。

/// 播放页内打开歌手页的动作：由 NowPlayingView 注入，歌手
/// 页盖在播放页之上呈现、播放页不收起。未注入时（iPad 双
/// 栏嵌入、macOS）回退到 PlayerService.openArtist 的 tab
/// 栈 push 语义。
private struct OpenPlayerArtistActionKey: EnvironmentKey {
    static let defaultValue: ((ArtistRef, Track) -> Void)? = nil
}

private struct OpenPlayerDestinationActionKey: EnvironmentKey {
    static let defaultValue: ((Destination) -> Void)? = nil
}

extension EnvironmentValues {
    var openPlayerArtistAction: ((ArtistRef, Track) -> Void)? {
        get { self[OpenPlayerArtistActionKey.self] }
        set { self[OpenPlayerArtistActionKey.self] = newValue }
    }

    /// 队列菜单前往专辑/艺人的呈现动作：由 NowPlayingView
    /// 注入（播放页内盖详情栈 / 嵌入回退 tab 栈），
    /// CompactQueueContent 等子视图经环境读取。
    var openPlayerDestinationAction: ((Destination) -> Void)? {
        get { self[OpenPlayerDestinationActionKey.self] }
        set { self[OpenPlayerDestinationActionKey.self] = newValue }
    }
}

/// 播放页内歌手页呈现的载体（fullScreenCover item）。
struct PlayerArtistPresentation: Identifiable {
    let destination: Destination
    var id: Destination { destination }
}

struct PlayerArtistLink: View {
    private var player = PlayerService.shared
    @Environment(\.openPlayerArtistAction) private var openPlayerArtistAction
    let font: Font
    let opacity: Double
    /// 跑马灯量测字体（与 font 同字号）。
    var uiFont: PlatformFont = AppFont.uiFont(size: 15)
    /// 指定歌手行对应的曲目；不传时用当前播放曲目。
    var track: Track? = nil
    var centered = false
    /// 形变期冻结跑马灯（F4-16）。
    var marqueeFrozen: Bool = false

    private func open(_ artist: ArtistRef, for track: Track) {
        if let openPlayerArtistAction {
            openPlayerArtistAction(artist, track)
        } else {
            PlayerService.shared.openArtist(artist, for: track)
        }
    }

    init(
        font: Font,
        opacity: Double,
        uiFont: PlatformFont = AppFont.uiFont(size: 15),
        track: Track? = nil,
        centered: Bool = false,
        marqueeFrozen: Bool = false
    ) {
        self.font = font
        self.opacity = opacity
        self.uiFont = uiFont
        self.track = track
        self.centered = centered
        self.marqueeFrozen = marqueeFrozen
    }

    var body: some View {
        if let track = track ?? player.currentTrack, !track.artists.isEmpty {
            // contentShape 把整行歌手名都算作点按区（跑马灯文
            // 字本身只有字形命中），点按优先于头部下滑收回：
            // 点按触发按钮、下滑拖动取消点按并走形变收回。
            // 长歌手名溢出跑马灯（#106：字号恒定、不缩字
            // 号、不省略号截断）。
            let label = LoopMarqueeText(
                text: track.artistNames,
                font: font,
                uiFont: uiFont,
                color: .white.opacity(opacity),
                centered: centered,
                frozen: marqueeFrozen,
                resetToken: track.playbackKey
            )
            .contentShape(Rectangle())
            if track.artists.count == 1 {
                Button { open(track.artists[0], for: track) } label: { label }
                    .buttonStyle(.plain)
                    .accessibilityHint("打开歌手页")
            } else {
                Menu {
                    ForEach(track.artists) { artist in
                        Button(artist.name) { open(artist, for: track) }
                    }
                } label: { label }
                .accessibilityHint("选择歌手并打开歌手页")
            }
        } else {
            // 无歌手信息（本地曲等）：不可点、无动作，也不误
            // 收起播放页。
            Text("")
        }
    }
}

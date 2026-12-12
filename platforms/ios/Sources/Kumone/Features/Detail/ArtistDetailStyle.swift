import SwiftUI

// MARK: - Artist page glass surface
//
// 歌手页专用的液态玻璃：半透明基底填充打底 + .clear 玻璃（与底栏
// liquidGlass 同一配方，但那套只在 iOS 编译，歌手页 macOS 也要用，
// 所以这里写一份跨平台版）。iOS/macOS 26 用真玻璃，旧系统回落材质。

private struct ArtistGlassModifier<S: Shape>: ViewModifier {
    let interactive: Bool
    let shape: S
    @Environment(\.colorScheme) private var colorScheme

    private var baseFill: Color {
        colorScheme == .dark
            ? Color(white: 0.07, opacity: 0.55)
            : Color(white: 0.96, opacity: 0.55)
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        #if os(iOS)
        if #available(iOS 26.0, *) {
            GlassEffectContainer {
                content
                    .background { shape.fill(baseFill) }
                    .glassEffect(interactive ? .clear.interactive() : .clear, in: shape)
            }
        } else {
            content.background(.regularMaterial, in: shape)
        }
        #elseif os(macOS)
        if #available(macOS 26.0, *) {
            GlassEffectContainer {
                content
                    .background { shape.fill(baseFill) }
                    .glassEffect(interactive ? .clear.interactive() : .clear, in: shape)
            }
        } else {
            content.background(.ultraThinMaterial, in: shape)
        }
        #else
        content.background(.ultraThinMaterial, in: shape)
        #endif
    }
}

extension View {
    func artistGlass(interactive: Bool = false, in shape: some Shape) -> some View {
        modifier(ArtistGlassModifier(interactive: interactive, shape: shape))
    }
}

// MARK: - Hero

struct ArtistHeroButton: Identifiable {
    let id: String
    let systemImage: String
    var isProminent: Bool = false
    var isDisabled: Bool = false
    let accessibilityLabel: String
    let action: () -> Void
}

/// 歌手页头图：全幅写真，底部居中大名 + 玻璃圆钮行。
/// 视觉形态参照 Apple Music 式歌手页（MeloX 同款布局），
/// 组件与接线全部用 Echo 自己的。
struct ArtistHeroView: View {
    let imageURL: URL?
    let name: String
    var subtitle: String?
    var detailLine: String?
    let buttons: [ArtistHeroButton]
    var isCompact: Bool = true
    var onTapPhoto: (() -> Void)?

    private var photoHeight: CGFloat { isCompact ? 456 : 500 }

    var body: some View {
        ZStack(alignment: .bottom) {
            photo
            VStack(spacing: 8) {
                Text(name)
                    .font(.system(size: 42, weight: .black))
                    .lineLimit(2)
                    .minimumScaleFactor(0.6)
                    .multilineTextAlignment(.center)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundColor(.white.opacity(0.78))
                        .lineLimit(1)
                }
                if let detailLine, !detailLine.isEmpty {
                    Text(detailLine)
                        .font(.system(size: 12))
                        .foregroundColor(.white.opacity(0.64))
                }
                HStack(spacing: 18) {
                    ForEach(buttons) { button in
                        heroButton(button)
                    }
                }
                .padding(.top, 10)
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 24)
            .frame(maxWidth: 620)
        }
        .frame(maxWidth: isCompact ? .infinity : 820)
        .clipShape(RoundedRectangle(cornerRadius: isCompact ? 0 : 24, style: .continuous))
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
    }

    private var photo: some View {
        Button {
            onTapPhoto?()
        } label: {
            ZStack {
                LinearGradient(
                    colors: [Color(red: 0.20, green: 0.25, blue: 0.29), Color.black.opacity(0.35)],
                    startPoint: .top, endPoint: .bottom
                )
                Image(systemName: "music.note")
                    .font(.system(size: 72, weight: .light))
                    .foregroundColor(.white.opacity(0.5))
                    .offset(y: -60)
                CachedAsyncImage(url: imageURL, animated: false) {
                    Color.clear
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                LinearGradient(
                    stops: [
                        .init(color: .black.opacity(0.28), location: 0),
                        .init(color: .clear, location: 0.3),
                        .init(color: .clear, location: 0.52),
                        .init(color: .black.opacity(0.62), location: 1)
                    ],
                    startPoint: .top, endPoint: .bottom
                )
            }
            .frame(height: photoHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("查看艺人封面")
    }

    @ViewBuilder
    private func heroButton(_ button: ArtistHeroButton) -> some View {
        if button.isProminent {
            Button(action: button.action) {
                Image(systemName: button.systemImage)
                    .font(.system(size: 24, weight: .bold))
                    .foregroundColor(.black)
                    .frame(width: 60, height: 60)
                    .background(Color.white, in: Circle())
                    .shadow(color: .black.opacity(0.25), radius: 12, y: 6)
                    .contentShape(Circle())
            }
            .buttonStyle(.pressable)
            .disabled(button.isDisabled)
            .opacity(button.isDisabled ? 0.45 : 1)
            .accessibilityLabel(button.accessibilityLabel)
        } else {
            Button(action: button.action) {
                Image(systemName: button.systemImage)
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 46, height: 46)
                    .artistGlass(interactive: true, in: Circle())
                    .overlay(Circle().strokeBorder(Color.white.opacity(0.16), lineWidth: 0.8))
                    .contentShape(Circle())
            }
            .buttonStyle(.pressable)
            .disabled(button.isDisabled)
            .opacity(button.isDisabled ? 0.45 : 1)
            .accessibilityLabel(button.accessibilityLabel)
        }
    }
}

// MARK: - Section title

struct ArtistSectionTitle: View {
    let title: String
    var action: (() -> Void)?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            if let action {
                Button(action: action) {
                    HStack(spacing: 4) {
                        Text(title)
                            .font(.system(size: 22, weight: .bold))
                        Image(systemName: "chevron.right")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else {
                Text(title)
                    .font(.system(size: 22, weight: .bold))
            }
            Spacer()
        }
    }
}

// MARK: - Latest release card

struct ArtistLatestReleaseCard: View {
    let album: AlbumSummary

    var body: some View {
        NavigationLink(value: Destination.album(album.id)) {
            HStack(spacing: 14) {
                CachedAsyncImage(url: album.picUrl?.resizedImageURL(256))
                    .frame(width: 96, height: 96)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.8)
                    )
                VStack(alignment: .leading, spacing: 4) {
                    Text("最新发行")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                    if album.publishTime > 0 {
                        Text(Formatters.date(fromMS: album.publishTime))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    Text(album.name)
                        .font(.system(size: 17, weight: .semibold))
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    if album.size > 0 {
                        Text("\(album.size) 首歌曲")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(14)
            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.8)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.interactiveCard)
    }
}

// MARK: - Album shelf card

struct ArtistAlbumShelfCard: View {
    let album: AlbumSummary
    var size: CGFloat = 152

    var body: some View {
        NavigationLink(value: Destination.album(album.id)) {
            VStack(alignment: .leading, spacing: 8) {
                CachedAsyncImage(url: album.picUrl?.resizedImageURL(384))
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.8)
                    )
                    .shadow(color: .black.opacity(0.25), radius: 10, y: 6)
                Text(album.name)
                    .font(.system(size: 14, weight: .medium))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                if !album.publishYear.isEmpty {
                    Text(album.publishYear)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: size, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.interactiveCard)
    }
}

// MARK: - Info sheet

struct ArtistInfoSheet: View {
    let name: String
    let imageURL: URL?
    var alias: String?
    var detailLine: String?
    var brief: String?

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(spacing: 14) {
                    CachedAsyncImage(url: imageURL)
                        .frame(width: 110, height: 110)
                        .clipShape(Circle())
                        .overlay(Circle().strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.8))
                    Text(name)
                        .font(.system(size: 24, weight: .bold))
                        .multilineTextAlignment(.center)
                    if let alias, !alias.isEmpty {
                        Text(alias)
                            .font(.system(size: 14))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    if let detailLine, !detailLine.isEmpty {
                        Text(detailLine)
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                    Divider()
                        .padding(.vertical, 4)
                    Text(brief?.isEmpty == false ? brief! : String(localized: "暂无歌手简介"))
                        .font(.system(size: 15))
                        .lineSpacing(5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(24)
            }
            .navigationTitle("歌手信息")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .artistInfoDetents()
    }
}

private extension View {
    @ViewBuilder
    func artistInfoDetents() -> some View {
        if #available(iOS 16.0, macOS 13.0, *) {
            presentationDetents([.medium, .large])
        } else {
            self
        }
    }
}

// MARK: - Expanding search ball

/// 右上角液态玻璃搜索小球：点按形变展开成搜索框（同一胶囊容器
/// 拉长，弹簧与底栏搜索展开同一条），取消/× 收起回小球。
/// 进页面不聚焦，展开后才聚焦输入。
struct ArtistSearchControl: View {
    @Binding var query: String
    @Binding var isExpanded: Bool
    var expandedWidth: CGFloat = 300

    @FocusState private var isFocused: Bool

    private var spring: Animation { .spring(response: 0.45, dampingFraction: 0.85) }

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(.white)
                if isExpanded {
                    TextField("搜索歌曲、专辑", text: $query)
                        .textFieldStyle(.plain)
                        .font(.system(size: 15))
                        .foregroundColor(.white)
                        .tint(.white)
                        .focused($isFocused)
                        .submitLabel(.search)
                        .onSubmit { isFocused = false }
                        #if os(iOS)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        #endif
                    if !query.isEmpty {
                        Button {
                            query = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 16))
                                .foregroundColor(.white.opacity(0.55))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("清空搜索")
                    }
                }
            }
            .padding(.horizontal, isExpanded ? 14 : 0)
            .frame(width: isExpanded ? expandedWidth : 44, height: 44)
            .artistGlass(interactive: true, in: Capsule())
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.16), lineWidth: 0.8))
            .contentShape(Capsule())
            .onTapGesture {
                if !isExpanded { expand() }
            }
            .accessibilityLabel(isExpanded ? "搜索歌手页内容" : "展开搜索")

            if isExpanded {
                Button("取消") { collapse() }
                    .font(.system(size: 15, weight: .medium))
                    .foregroundColor(.white)
                    .buttonStyle(.plain)
                    .transition(.opacity)
            }
        }
        .environment(\.colorScheme, .dark)
    }

    private func expand() {
        withAnimation(spring) { isExpanded = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            isFocused = true
        }
    }

    private func collapse() {
        isFocused = false
        query = ""
        withAnimation(spring) { isExpanded = false }
    }
}

// MARK: - Top-right glass icon button (share / menu)

struct ArtistGlassIconButton<Content: View>: View {
    let systemImage: String
    let accessibilityLabel: String
    @ViewBuilder var content: () -> Content

    var body: some View {
        content()
            .font(.system(size: 17, weight: .semibold))
            .foregroundColor(.white)
            .frame(width: 44, height: 44)
            .artistGlass(interactive: true, in: Circle())
            .overlay(Circle().strokeBorder(Color.white.opacity(0.16), lineWidth: 0.8))
            .contentShape(Circle())
            .accessibilityLabel(accessibilityLabel)
            .environment(\.colorScheme, .dark)
    }
}

// MARK: - Full song list / album grid subpages

struct ArtistAllSongsView: View {
    let title: String
    let tracks: [Track]
    var source: PlaySource = .none
    var context: PlayContext?
    var backgroundURL: URL?

    @EnvironmentObject private var player: PlayerService

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                Color.clear.frame(height: 0).bottomDockScrollProbe()
                LazyVStack(spacing: 0) {
                    ForEach(Array(tracks.enumerated()), id: \.element.playbackKey) { index, track in
                        TrackRow(track: track, index: index + 1, style: .artist) {
                            player.play(tracks: tracks, source: source, startAt: track, context: context)
                        }
                        if index < tracks.count - 1 {
                            Divider()
                                .padding(.leading, 78)
                                .padding(.trailing, 16)
                        }
                    }
                    PlayerClearanceSpacer()
                }
                .padding(.horizontal, 6)
                .padding(.top, 8)
            }
            .background {
                DetailArtworkBackground(
                    url: backgroundURL,
                    headerHeight: 0,
                    viewportHeight: geometry.size.height,
                    topInset: geometry.safeAreaInsets.top
                )
            }
        }
        .environment(\.colorScheme, .dark)
        .navigationTitle(title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }
}

struct ArtistAlbumGridView: View {
    let title: String
    let albums: [AlbumSummary]
    var backgroundURL: URL?

    private let columns = [GridItem(.adaptive(minimum: 152), spacing: 18)]

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                Color.clear.frame(height: 0).bottomDockScrollProbe()
                LazyVGrid(columns: columns, spacing: 22) {
                    ForEach(albums) { album in
                        ArtistAlbumShelfCard(album: album)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 16)
                PlayerClearanceSpacer()
            }
            .background {
                DetailArtworkBackground(
                    url: backgroundURL,
                    headerHeight: 0,
                    viewportHeight: geometry.size.height,
                    topInset: geometry.safeAreaInsets.top
                )
            }
        }
        .environment(\.colorScheme, .dark)
        .navigationTitle(title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }
}

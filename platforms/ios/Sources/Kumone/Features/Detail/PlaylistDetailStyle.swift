import SwiftUI

// MARK: - Playlist / album / toplist detail shared style
//
// 歌单、专辑、排行榜详情页共用的 MeloX 式组件：封面融合背景
// （ArtistFusedBackground）、居中大封面 Hero、玻璃操作行、可展开简介。
// 背景与顶栏直接复用歌手页已定型的 ArtistFusedBackground / ArtistTopBar，
// 保证全 App 详情页一致。所有图片都钉确切宽高参与布局，
// 绝不让图片固有尺寸撑宽画布（歌手页错位事故的教训）。

/// 居中大封面 Hero：封面（屏宽约 68%、最大 300pt、圆角 12、投影）+
/// 居中标题 + 创建者/歌手行 + 元数据行。歌单页与专辑页共用。
struct DetailCoverHero: View {
    @Environment(\.detailInk) private var ink

    let coverURL: URL?
    /// 页面确切宽度（由页面 GeometryReader 给出）。
    let pageWidth: CGFloat
    let title: String
    /// 创建者/歌手行（头像 + 名字），歌单页传创建者、专辑页传歌手。
    var creatorName: String?
    var creatorAvatarURL: URL?
    var onTapCreator: (() -> Void)?
    var metadataLine: String?
    var onTapCover: (() -> Void)?

    private var coverSize: CGFloat {
        min(300, max(160, min(pageWidth, 780) * 0.68))
    }

    var body: some View {
        VStack(spacing: 16) {
            cover

            VStack(spacing: 7) {
                Text(title)
                    .font(.system(size: 24, weight: .bold))
                    .lineLimit(3)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)

                if let creatorName, !creatorName.isEmpty {
                    creatorRow(creatorName)
                }

                if let metadataLine, !metadataLine.isEmpty {
                    Text(metadataLine)
                        .font(.system(size: 12))
                        .foregroundColor(ink.opacity(0.66))
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                }
            }
            .frame(width: max(0, min(620, pageWidth) - 48))
        }
        .frame(width: pageWidth)
        .foregroundStyle(ink)
    }

    private var cover: some View {
        Group {
            if let onTapCover {
                Button(action: onTapCover) { coverImage }
                    .buttonStyle(.plain)
                    .accessibilityLabel("查看封面")
            } else {
                coverImage
            }
        }
    }

    private var coverImage: some View {
        CachedAsyncImage(url: coverURL)
            .frame(width: coverSize, height: coverSize)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(ink.opacity(0.14), lineWidth: 0.8)
            )
            .shadow(color: .black.opacity(0.42), radius: 22, y: 16)
    }

    @ViewBuilder
    private func creatorRow(_ name: String) -> some View {
        let row = HStack(spacing: 6) {
            if let creatorAvatarURL {
                CachedAsyncImage(url: creatorAvatarURL, animated: false)
                    .frame(width: 20, height: 20)
                    .clipShape(Circle())
                    .overlay(Circle().strokeBorder(ink.opacity(0.16), lineWidth: 0.6))
            }
            Text(name)
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(ink.opacity(0.85))
                .lineLimit(1)
        }
        if let onTapCreator {
            Button(action: onTapCreator) { row }
                .buttonStyle(.plain)
                .accessibilityLabel("查看 \(name)")
        } else {
            row
        }
    }
}

/// 排行榜 Hero 变体：全宽方形封面、圆角 0、顶到顶栏下，
/// 底部渐变融入背景，榜名与元数据压在渐变上。
struct ToplistHeroView: View {
    @Environment(\.detailInk) private var ink

    let coverURL: URL?
    let pageWidth: CGFloat
    let title: String
    var metadataLine: String?
    var onTapCover: (() -> Void)?

    private var coverHeight: CGFloat { min(pageWidth, 460) }

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            cover

            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(.system(size: 28, weight: .bold))
                    .lineLimit(2)
                if let metadataLine, !metadataLine.isEmpty {
                    Text(metadataLine)
                        .font(.system(size: 12.5))
                        .foregroundColor(ink.opacity(0.72))
                        .lineLimit(2)
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 18)
            .frame(width: max(0, pageWidth - 40), alignment: .leading)
        }
        .frame(width: pageWidth, height: coverHeight)
        .foregroundStyle(ink)
    }

    private var cover: some View {
        Group {
            if let onTapCover {
                Button(action: onTapCover) { coverImage }
                    .buttonStyle(.plain)
                    .accessibilityLabel("查看封面")
            } else {
                coverImage
            }
        }
    }

    private var coverImage: some View {
        ZStack {
            CachedAsyncImage(url: coverURL, animated: false) {
                Color.clear
            }
            .frame(width: pageWidth, height: coverHeight)
            .clipped()

            LinearGradient(
                stops: [
                    .init(color: .black.opacity(0.34), location: 0),
                    .init(color: .clear, location: 0.32),
                    .init(color: .clear, location: 0.52),
                    .init(color: .black.opacity(0.50), location: 1)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        .frame(width: pageWidth, height: coverHeight)
        .clipped()
        // 封面与压暗渐变整组渐隐，底边不留分界线。
        .mask {
            LinearGradient(
                stops: [
                    .init(color: .black, location: 0),
                    .init(color: .black, location: 0.62),
                    .init(color: .black.opacity(0.4), location: 0.85),
                    .init(color: .clear, location: 1)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        .contentShape(Rectangle())
    }
}

/// 玻璃操作行：随机播放圆钮 + 播放胶囊（突出样式）+ 收藏圆钮。
/// iOS/macOS 26 用原生 Liquid Glass 按钮（.glass / .glassProminent，
/// 放进 GlassEffectContainer 协调形变），旧系统回落自绘玻璃。
struct DetailActionRow: View {
    @Environment(\.detailInk) private var ink

    let isPlayEnabled: Bool
    let isFavorite: Bool
    var favoriteSystemImage: String = "star"
    var favoriteFilledSystemImage: String = "star.fill"
    var favoriteLabel: String = "收藏"
    let onShuffle: () -> Void
    let onPlay: () -> Void
    let onToggleFavorite: () -> Void

    var body: some View {
        Group {
            if #available(iOS 26.0, macOS 26.0, *) {
                GlassEffectContainer(spacing: 16) {
                    nativeRow
                }
            } else {
                legacyRow
            }
        }
        .frame(maxWidth: 430)
        .padding(.horizontal, 20)
        .frame(maxWidth: .infinity)
    }

    @available(iOS 26.0, macOS 26.0, *)
    private var nativeRow: some View {
        HStack(spacing: 16) {
            Button(action: onShuffle) {
                Image(systemName: "shuffle")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(ink)
                    .frame(width: 48, height: 48)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .disabled(!isPlayEnabled)
            .opacity(isPlayEnabled ? 1 : 0.45)
            .accessibilityLabel("随机播放")

            Button(action: onPlay) {
                HStack(spacing: 8) {
                    Image(systemName: "play.fill")
                        .font(.system(size: 16, weight: .bold))
                    Text("播放")
                        .font(.system(size: 15, weight: .bold))
                }
                .foregroundStyle(.black)
                .frame(maxWidth: .infinity)
                .frame(height: 48)
            }
            .buttonStyle(.glassProminent)
            .buttonBorderShape(.capsule)
            .tint(ink)
            .disabled(!isPlayEnabled)
            .opacity(isPlayEnabled ? 1 : 0.45)
            .accessibilityLabel("播放全部")

            Button(action: onToggleFavorite) {
                Image(systemName: isFavorite ? favoriteFilledSystemImage : favoriteSystemImage)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(ink)
                    .frame(width: 48, height: 48)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .accessibilityLabel(isFavorite ? "取消\(favoriteLabel)" : favoriteLabel)
        }
    }

    private var legacyRow: some View {
        HStack(spacing: 16) {
            Button(action: onShuffle) {
                Image(systemName: "shuffle")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundColor(ink)
                    .frame(width: 48, height: 48)
                    .artistGlass(interactive: true, in: Circle())
                    .overlay(Circle().strokeBorder(ink.opacity(0.16), lineWidth: 0.8))
                    .contentShape(Circle())
            }
            .buttonStyle(.pressable)
            .disabled(!isPlayEnabled)
            .opacity(isPlayEnabled ? 1 : 0.45)
            .accessibilityLabel("随机播放")

            Button(action: onPlay) {
                HStack(spacing: 8) {
                    Image(systemName: "play.fill")
                        .font(.system(size: 16, weight: .bold))
                    Text("播放")
                        .font(.system(size: 15, weight: .bold))
                }
                .foregroundColor(.black)
                .frame(maxWidth: .infinity)
                .frame(height: 48)
                .background(Color.white, in: Capsule())
                .shadow(color: .black.opacity(0.22), radius: 12, y: 6)
                .contentShape(Capsule())
            }
            .buttonStyle(.pressable)
            .disabled(!isPlayEnabled)
            .opacity(isPlayEnabled ? 1 : 0.45)
            .accessibilityLabel("播放全部")

            Button(action: onToggleFavorite) {
                Image(systemName: isFavorite ? favoriteFilledSystemImage : favoriteSystemImage)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundColor(ink)
                    .frame(width: 48, height: 48)
                    .artistGlass(interactive: true, in: Circle())
                    .overlay(Circle().strokeBorder(ink.opacity(0.16), lineWidth: 0.8))
                    .contentShape(Circle())
            }
            .buttonStyle(.pressable)
            .accessibilityLabel(isFavorite ? "取消\(favoriteLabel)" : favoriteLabel)
        }
    }
}

/// 可展开简介：默认两行，点开看全文，再点收起。
struct DetailExpandableDescription: View {
    @Environment(\.detailInk) private var ink

    let text: String
    @State private var expanded = false

    var body: some View {
        Button {
            withAnimation(.spring(response: 0.38, dampingFraction: 0.88)) {
                expanded.toggle()
            }
        } label: {
            VStack(spacing: 5) {
                Text(text.replacingOccurrences(of: "\n", with: expanded ? "\n" : " "))
                    .font(.system(size: 12.5))
                    .foregroundColor(ink.opacity(0.7))
                    .lineSpacing(3)
                    .lineLimit(expanded ? nil : 2)
                    .multilineTextAlignment(.center)
                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(ink.opacity(0.45))
            }
            .padding(.horizontal, 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(expanded ? "收起简介" : "展开简介")
    }
}

/// 详情页歌曲区标题行：「歌曲」+ 数量。
struct DetailTracksHeader: View {
    @Environment(\.detailInk) private var ink

    let count: Int

    var body: some View {
        HStack(spacing: 8) {
            Text("歌曲")
                .font(.system(size: 20, weight: .bold))
                .foregroundColor(ink)
            Text("\(count)")
                .font(.system(size: 13))
                .foregroundColor(ink.opacity(0.55))
            Spacer()
        }
        .padding(.horizontal, 16)
    }
}

/// 详情页载入态（与歌手页一致的深色底 + 转圈）。
struct DetailLoadingState: View {
    @Environment(\.detailInk) private var ink

    var text: String = "正在载入"

    var body: some View {
        VStack(spacing: 14) {
            ProgressView()
                .tint(ink)
            Text(text)
                .font(.system(size: 14, weight: .medium))
                .foregroundColor(ink.opacity(0.72))
        }
        .frame(maxWidth: .infinity, minHeight: 520)
    }
}

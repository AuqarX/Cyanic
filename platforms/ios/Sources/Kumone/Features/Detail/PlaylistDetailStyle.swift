import SwiftUI

// MARK: - Playlist / album / toplist detail shared style
//
// 歌单、专辑、排行榜详情页共用的 MeloX 式组件：封面融合背景
// （ArtistFusedBackground）、居中大封面 Hero、玻璃操作行、可展开简介。
// 背景与顶栏直接复用歌手页已定型的 ArtistFusedBackground / ArtistTopBar，
// 保证全 App 详情页一致。所有图片都钉确切宽高参与布局，
// 绝不让图片固有尺寸撑宽画布（歌手页错位事故的教训）。

/// 全幅封面 Hero：封面 edge-to-edge 铺满顶部区域（无边距、无圆角、
/// 无投影），下半部渐变无缝融进页面沉浸背景，封面与背景是同一块
/// 连续表面；标题、创建者/歌手行、元数据居中浮在融合区下方的
/// 背景上。歌单、专辑、排行榜共用（榜单无创建者行）。
struct ImmersiveCoverHero: View {
    @Environment(\.detailInk) private var ink
    @Environment(\.colorScheme) private var colorScheme

    let coverURL: URL?
    /// 页面确切宽度（由页面 GeometryReader 给出）。
    let pageWidth: CGFloat
    let title: String
    /// 创建者/歌手行（头像 + 名字），歌单页传创建者、专辑页传歌手。
    var creatorName: String?
    var creatorAvatarURL: URL?
    /// 创建者行点按目标（歌手页）：走 value 导航进当前栈
    /// （#123 栈序统一，不再用 item 型呈现）；nil 时行
    /// 不可点。
    var creatorDestination: Destination? = nil
    /// 创建者头像的 zoom 转场源 ID（点创建者进歌手页时
    /// 头像形变展开）；nil 时不登记。
    var creatorZoomID: String? = nil
    var metadataLine: String?
    var onTapCover: (() -> Void)?
    /// 交界线（按钮行中心）到 Hero 底边的距离：
    /// 栈间距 20 + 操作行半高 24 = 44；每日推荐隔
    /// 一层分段条，传 96。
    var seamBelowHero: CGFloat = 44

    /// 标题块实测高：交界线随标题行数浮动，量测
    /// 落定后封面图层高度与融合带随之校正。初值
    /// 按单行标题估算，首帧量测即替换。
    @State private var titleBlockHeight: CGFloat = 92
    /// 标题静止顶边实测值（形变修饰符上报）：封面
    /// 模糊由标题位置驱动的锚。
    @State private var titleRestingTop: CGFloat?

    /// 封面方形区高度：方形封面按屏宽铺满，宽屏时
    /// 封顶，保证下方的标题区不被推出首屏太多。封
    /// 面图层总高在此之上向下延伸到交界带下沿。
    private var coverHeight: CGFloat { min(pageWidth, 560) }

    /// 交界融合带高（官方量测下限）：带中心在按钮
    /// 行中心，带上沿在按钮行上方、带下沿即封面
    /// 图层底边。
    private var seamBandHeight: CGFloat { 150 }

    /// 交界线在封面图层坐标中的 y（按钮行中心）。
    private var seamY: CGFloat {
        coverHeight + Theme.Spacing.micro + titleBlockHeight + seamBelowHero
    }

    /// 封面图层总高：交界线 + 带下半。
    private var artworkHeight: CGFloat {
        seamY + seamBandHeight * 0.45
    }

    /// 融合带上沿占图层高的比例（两层掩码共用）。
    private var seamBandStart: CGFloat {
        (seamY - seamBandHeight * 0.55) / artworkHeight
    }

    /// Hero 布局高：封面方形区 + 标题块（图层向下
    /// 延伸的部分只渲染、不占布局，操作行位置不
    /// 随图层高度漂移）。
    private var layoutHeight: CGFloat {
        coverHeight + Theme.Spacing.micro + titleBlockHeight
    }

    /// 压罩颜色：与背景明暗反着来，只为让状态栏与
    /// 顶栏图标、标题与按钮在封面上也可读；浅色封
    /// 面罩白、深色罩黑。
    private var scrim: Color { colorScheme == .light ? .white : .black }

    var body: some View {
        ZStack(alignment: .top) {
            artworkLayer

            VStack(spacing: 0) {
                Color.clear.frame(height: coverHeight)
                    .allowsHitTesting(false)
                titleBlock
                    .padding(.top, Theme.Spacing.micro)
            }
        }
        .frame(width: pageWidth, height: layoutHeight, alignment: .top)
        .foregroundStyle(ink)
        .onPreferenceChange(DetailHeroTitleRestingTopKey.self) { value in
            guard let value else { return }
            if titleRestingTop == nil || abs(titleRestingTop! - value) > 0.5 {
                titleRestingTop = value
            }
        }
    }

    private var titleBlock: some View {
        VStack(spacing: 7) {
            // 标题层：标题全程 1:1 上移、顶边到
            // 112pt 后连续形变收进顶栏标题位
            // （26→15pt，缩放比 0.577），创建者与
            // 元数据在形变完成前淡出（215→150pt）。
            // 标题块浮在封面图层下部与融合带上方，
            // 封面底部压罩保证可读。
            Text(title)
                .font(AppFont.font(size: 26, weight: .bold))
                .lineLimit(3)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .detailHeroTitleMorph(targetScale: 0.577)

            if (creatorName?.isEmpty == false) || (metadataLine?.isEmpty == false) {
                VStack(spacing: 7) {
                    if let creatorName, !creatorName.isEmpty {
                        creatorRow(creatorName)
                    }

                    if let metadataLine, !metadataLine.isEmpty {
                        Text(metadataLine)
                            .font(AppFont.font(size: 12.5))
                            .foregroundColor(ink.opacity(0.66))
                            .lineLimit(2)
                            .multilineTextAlignment(.center)
                    }
                }
                .detailHeroFade(startY: 215, endY: 150, lift: 4)
            }
        }
        .frame(width: max(0, min(620, pageWidth) - 48))
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.height
        } action: { newHeight in
            if abs(titleBlockHeight - newHeight) > 0.5 {
                titleBlockHeight = newHeight
            }
        }
    }

    /// 封面图层：方形封面整图顶锚（不裁边），底边
    /// 70pt 内渐隐进背景色场（同图模糊行对齐，先
    /// 模糊再渐隐）；图层帧向下延伸到交界带下沿，
    /// 预烘焙模糊层在融合带内显形，与背景底部取
    /// 色渐变同源衔接。点按只认封面方形区（标题
    /// 与按钮区点按不触发看封面）。
    private var artworkLayer: some View {
        ZStack(alignment: .top) {
            ZStack {
                // 首帧种子图（#123 zoom 口径）：源卡片已
                // 驻留的同图位图同帧上屏，形变全程封面
                // 不空缺；1024 档就绪后无动画替换（同图
                // 只变清晰）。
                if let seed = ImageCache.shared.cachedImageVariant(for: coverURL) {
                    Image(platformImage: seed)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: pageWidth, height: coverHeight)
                        .clipped()
                }

                CachedAsyncImage(url: coverURL, animated: false) {
                    Color.clear
                }
                .frame(width: pageWidth, height: coverHeight)
                .clipped()
            }
            .frame(width: pageWidth, height: coverHeight)
            .clipped()
            .mask { DetailSeamMask.sharp(bandStart: 1 - 70 / coverHeight) }

            coverScrim()
        }
        .frame(width: pageWidth, height: artworkHeight)
        .clipped()
        .overlay(alignment: .top) {
            if let onTapCover {
                Button(action: onTapCover) {
                    Color.clear
                        .frame(width: pageWidth, height: coverHeight)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("查看封面")
            }
        }
        // 两段式交界联动：下拉过冲顶边钉定放大，
        // 上滑模糊由标题位置驱动、底边升入顶栏区
        // 溶入渐变；标题与操作行独立运动，不参与
        // 本层变换。模糊层走预烘焙变体（#138
        // P3），融合带内先模糊再渐隐；模糊层压罩
        // 随进度衰减，带内压罩恒等效单层。
        .detailArtworkLayer(
            coverURL: coverURL,
            titleRestingTop: titleRestingTop,
            seamBandStart: seamBandStart
        ) { blurred, progress in
            ZStack(alignment: .top) {
                Image(platformImage: blurred)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: pageWidth, height: artworkHeight)
                    .clipped()

                coverScrim(opacityScale: progress)
            }
            .frame(width: pageWidth, height: artworkHeight)
            .clipped()
            .mask { DetailSeamMask.blurred(bandStart: seamBandStart, progress: progress) }
        }
    }

    /// 压罩组：顶部轻压罩让顶栏图标在封面上也可
    /// 读；交界带上方起底部压罩，标题与玻璃按钮
    /// 从封面里浮出来，压罩底色与背景渐变同调衔
    /// 接。清晰层全量、模糊层按进度衰减，合成后
    /// 带内压罩等效单层、不出明暗隆起。
    private func coverScrim(opacityScale: CGFloat = 1) -> some View {
        LinearGradient(
            stops: [
                .init(color: scrim.opacity(0.22 * opacityScale), location: 0),
                .init(color: .clear, location: 0.26),
                .init(color: .clear, location: max(seamBandStart - 0.06, 0.3)),
                .init(color: scrim.opacity(0.36 * opacityScale), location: 1)
            ],
            startPoint: .top,
            endPoint: .bottom
        )
        .frame(width: pageWidth, height: artworkHeight)
    }

    @ViewBuilder
    private func creatorRow(_ name: String) -> some View {
        let row = HStack(spacing: Theme.Spacing.sm) {
            if let creatorAvatarURL {
                CachedAsyncImage(url: creatorAvatarURL, animated: false)
                    .frame(width: 20, height: 20)
                    .clipShape(Circle())
                    .overlay(Circle().strokeBorder(ink.opacity(0.16), lineWidth: 0.6))
            }
            Text(name)
                .font(AppFont.font(size: 13.5, weight: .medium))
                .foregroundColor(ink.opacity(0.85))
                .lineLimit(1)
        }
        .libraryZoomSource(creatorZoomID)
        if let creatorDestination {
            NavigationLink(value: creatorDestination) { row }
                .buttonStyle(.plain)
                .accessibilityLabel("查看 \(name)")
        } else {
            row
        }
    }
}

/// 歌单/专辑/EP/单曲 Hero：全幅封面融入沉浸背景。
struct DetailCoverHero: View {
    let coverURL: URL?
    let pageWidth: CGFloat
    let title: String
    var creatorName: String?
    var creatorAvatarURL: URL?
    var creatorDestination: Destination? = nil
    var creatorZoomID: String? = nil
    var metadataLine: String?
    var onTapCover: (() -> Void)?
    var seamBelowHero: CGFloat = 44

    var body: some View {
        ImmersiveCoverHero(
            coverURL: coverURL,
            pageWidth: pageWidth,
            title: title,
            creatorName: creatorName,
            creatorAvatarURL: creatorAvatarURL,
            creatorDestination: creatorDestination,
            creatorZoomID: creatorZoomID,
            metadataLine: metadataLine,
            onTapCover: onTapCover,
            seamBelowHero: seamBelowHero
        )
    }
}

/// 排行榜 Hero：与歌单页同一全幅封面形态（参考 MeloX 热歌榜），
/// 榜名与元数据居中浮在封面融合区下方的背景上。
struct ToplistHeroView: View {
    let coverURL: URL?
    let pageWidth: CGFloat
    let title: String
    var metadataLine: String?
    var onTapCover: (() -> Void)?

    var body: some View {
        ImmersiveCoverHero(
            coverURL: coverURL,
            pageWidth: pageWidth,
            title: title,
            metadataLine: metadataLine,
            onTapCover: onTapCover
        )
    }
}

/// 官方「我喜欢」歌单的沉浸背景：第一首歌曲封面的融合背景
/// （与普通沉浸详情页同款真全屏）；歌单为空或首曲无封面时
/// 回退红心渐变（深底，页面前景恒为白色，口径同
/// LikedSongsView）。各平台喜欢歌单详情共用。
struct LikedPlaylistBackground: View {
    let coverURL: URL?
    @Binding var isLight: Bool

    var body: some View {
        if let coverURL {
            ArtistFusedBackground(imageURL: coverURL, isLight: $isLight, seamAnchored: true)
        } else {
            LinearGradient(
                stops: [
                    .init(color: Theme.accent.opacity(0.88), location: 0),
                    .init(color: Theme.accent.opacity(0.52), location: 0.45),
                    .init(color: Color.black.opacity(0.88), location: 1)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()
            .allowsHitTesting(false)
        }
    }
}

/// 无封面回退时 Hero 区的红心标记（同 LikedSongsView）。
struct LikedHeartHeroMark: View {
    let pageWidth: CGFloat

    var body: some View {
        Image(systemName: "heart.fill")
            .font(.system(size: 84, weight: .semibold))
            .foregroundStyle(.white.opacity(0.9))
            .padding(.top, min(pageWidth, 560) * 0.34)
            .accessibilityHidden(true)
    }
}

/// 玻璃操作行：随机播放圆钮 + 播放胶囊（突出样式）+ 收藏圆钮。
/// iOS/macOS 26 用原生 Liquid Glass 按钮（.glass / .glassProminent，
/// 放进 GlassEffectContainer 协调形变），旧系统回落自绘玻璃。
struct DetailActionRow: View {
    @Environment(\.detailInk) private var ink
    @Environment(\.colorScheme) private var colorScheme

    /// 突出播放钮的前景色：永远与胶囊色（ink）反着来——
    /// 浅色背景上黑胶囊白字、深色背景上白胶囊黑字，
    /// 不允许出现黑胶囊黑字这种同色不可读组合。
    private var onInk: Color { colorScheme == .light ? .white : .black }

    let isPlayEnabled: Bool
    let isFavorite: Bool
    var favoriteSystemImage: String = "star"
    var favoriteFilledSystemImage: String = "star.fill"
    var favoriteLabel: String = "收藏"
    /// 非空时第三钮换成分享（导出歌单等场景）：同一玻璃圆钮
    /// 形态，点开系统分享面板，收藏钮不出现。音乐实体带
    /// 官方链接，导出类场景只带回退文本。
    var shareContent: OfficialShareContent? = nil
    var shareLabel: String = "分享"
    let onShuffle: () -> Void
    let onPlay: () -> Void
    let onToggleFavorite: () -> Void

    var body: some View {
        Group {
            if #available(iOS 26.0, macOS 26.0, *) {
                GlassEffectContainer(spacing: Theme.Spacing.page) {
                    nativeRow
                }
            } else {
                legacyRow
            }
        }
        .frame(maxWidth: 430)
        .padding(.horizontal, Theme.Spacing.section)
        .frame(maxWidth: .infinity)
        // 三层联动第 3 层：操作行按位置淡出（顶边
        // 190→120pt），在撞顶栏前全隐且禁点，不与
        // 顶栏胶囊和列表行撞叠。
        .detailHeroFade(startY: 190, endY: 120, lift: 6)
    }

    @available(iOS 26.0, macOS 26.0, *)
    private var nativeRow: some View {
        HStack(spacing: Theme.Spacing.page) {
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
                HStack(spacing: Theme.Spacing.md) {
                    Image(systemName: "play.fill")
                        .font(.system(size: 16, weight: .bold))
                    Text("播放")
                        .font(AppFont.font(size: 15, weight: .bold))
                }
                .foregroundStyle(onInk)
                .frame(maxWidth: .infinity)
                .frame(height: 48)
            }
            .buttonStyle(.glassProminent)
            .buttonBorderShape(.capsule)
            .tint(ink)
            .disabled(!isPlayEnabled)
            .opacity(isPlayEnabled ? 1 : 0.45)
            .accessibilityLabel("播放全部")

            if let shareContent {
                OfficialShareLink(content: shareContent) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(ink)
                        .frame(width: 48, height: 48)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .compatGlass(interactive: true, flattenOnWallpaper: false, in: Circle())
                .accessibilityLabel(shareLabel)
            } else {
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
    }

    private var legacyRow: some View {
        HStack(spacing: Theme.Spacing.page) {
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
                HStack(spacing: Theme.Spacing.md) {
                    Image(systemName: "play.fill")
                        .font(.system(size: 16, weight: .bold))
                    Text("播放")
                        .font(AppFont.font(size: 15, weight: .bold))
                }
                .foregroundColor(onInk)
                .frame(maxWidth: .infinity)
                .frame(height: 48)
                .background(ink, in: Capsule())
                .shadow(color: .black.opacity(0.22), radius: 12, y: 6)
                .contentShape(Capsule())
            }
            .buttonStyle(.pressable)
            .disabled(!isPlayEnabled)
            .opacity(isPlayEnabled ? 1 : 0.45)
            .accessibilityLabel("播放全部")

            if let shareContent {
                OfficialShareLink(content: shareContent) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundColor(ink)
                        .frame(width: 48, height: 48)
                        .artistGlass(interactive: true, in: Circle())
                        .overlay(Circle().strokeBorder(ink.opacity(0.16), lineWidth: 0.8))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(shareLabel)
            } else {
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
}

/// 可展开简介：默认两行，点开看全文，再点收起。
struct DetailExpandableDescription: View {
    @Environment(\.detailInk) private var ink

    let text: String
    @State private var expanded = false

    var body: some View {
        Button {
            withAnimation(Theme.Animation.springStandard) {
                expanded.toggle()
            }
        } label: {
            VStack(spacing: 5) {
                Text(text.replacingOccurrences(of: "\n", with: expanded ? "\n" : " "))
                    .font(AppFont.font(size: 12.5))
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
        HStack(spacing: Theme.Spacing.md) {
            Text("歌曲")
                .font(AppFont.font(size: 20, weight: .bold))
                .foregroundColor(ink)
            Text("\(count)")
                .font(AppFont.font(size: 13))
                .foregroundColor(ink.opacity(0.55))
            Spacer()
        }
        .padding(.horizontal, Theme.Spacing.page)
    }
}

/// 详情页载入态（与歌手页一致的深色底 + 转圈）。
struct DetailLoadingState: View {
    @Environment(\.detailInk) private var ink

    var text: String = "正在载入"

    var body: some View {
        VStack(spacing: Theme.Spacing.xxl) {
            ProgressView()
                .tint(ink)
            Text(text)
                .font(AppFont.font(size: 14, weight: .medium))
                .foregroundColor(ink.opacity(0.72))
        }
        .frame(maxWidth: .infinity, minHeight: 520)
    }
}

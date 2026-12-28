import SwiftUI
#if os(iOS)
import UIKit
#endif

// MARK: - Playlist / album / toplist detail shared style
//
// 歌单、专辑、排行榜详情页共用的 MeloX 式组件：封面沉浸背景
// （ArtistFusedBackground）、居中大封面 Hero、玻璃操作行、可展开简介。
// 背景与顶栏直接复用歌手页已定型的 ArtistFusedBackground / ArtistTopBar，
// 保证全 App 详情页一致。所有图片都钉确切宽高参与布局，
// 绝不让图片固有尺寸撑宽画布（歌手页错位事故的教训）。

/// iPad regular 详情页判定（2026-12-25 定版）：iPad 且
/// 页宽 ≥760 才走 Apple Music 式左封面右标题形态；
/// 分屏窄窗（compact 或页宽 <760）回退现有形态，
/// iPhone 恒不进入。
enum DetailPadLayout {
    static func isRegular(pageWidth: CGFloat) -> Bool {
        #if os(iOS)
        return UIDevice.current.userInterfaceIdiom == .pad && pageWidth >= 760
        #else
        return false
        #endif
    }
    /// 页边距与栏间距（2026-12-25 真机图量测：Apple Music
    /// 封面左缘约屏宽 3%、封面宽约 28%、右栏始于约 34%）。
    static let pageMargin: CGFloat = 40
    static let columnGap: CGFloat = 36

    static func coverSide(pageWidth: CGFloat) -> CGFloat {
        min(pageWidth * 0.28, 340)
    }
    /// 右栏（标题/简介/播放行）左缘：页边距 + 封面 + 栏间距。
    static func rightColumnLeading(pageWidth: CGFloat) -> CGFloat {
        pageMargin + coverSide(pageWidth: pageWidth) + columnGap
    }
    /// 无页宽上下文的组件（播放行/简介独立出现时）以
    /// 屏幕宽估算右栏左缘，横屏全屏时与页宽一致。
    static var estimatedRightColumnLeading: CGFloat {
        #if os(iOS)
        return rightColumnLeading(pageWidth: UIScreen.main.bounds.width)
        #else
        return 412
        #endif
    }
}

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
    /// iPad regular 时收进右栏的简介与播放行（Apple Music
    /// 同构：简介在播放行上方、播放行贴封面底边左对齐）；
    /// compact 时忽略，仍由页面在 Hero 下方渲染。
    var padDescription: String? = nil
    var padActionRow: DetailActionRow? = nil

    /// 封面方形区高度：方形封面按屏宽铺满，宽屏时
    /// 封顶，保证下方的标题区不被推出首屏太多。
    /// 2026-12-28 详情页主内容整体上移：高度适当收小
    /// （屏宽 0.9 倍、封顶 520）。
    private var coverHeight: CGFloat { min(pageWidth * 0.9, 520) }

    /// 顶部压罩颜色：与背景明暗反着来，只为让状态栏与
    /// 顶栏图标在封面顶部也可读；浅色封面罩白、深色罩黑。
    private var scrim: Color { colorScheme == .light ? .white : .black }

    var body: some View {
        if DetailPadLayout.isRegular(pageWidth: pageWidth) {
            padBody
        } else {
            compactBody
        }
    }

    /// iPad regular：左封面方块（约屏宽 28%、圆角），
    /// 右栏标题/创建者/元数据/简介/播放行左对齐，播放行
    /// 底边与封面底边齐平（2026-12-25 Apple Music 真机
    /// 图量测：标题下沉约 54、播放行高 46）。
    private var padBody: some View {
        HStack(alignment: .top, spacing: DetailPadLayout.columnGap) {
            CachedAsyncImage(url: coverURL, animated: false) {
                Color.clear
            }
            .frame(width: DetailPadLayout.coverSide(pageWidth: pageWidth),
                   height: DetailPadLayout.coverSide(pageWidth: pageWidth))
            .clipped()
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .shadow(color: .black.opacity(0.25), radius: 16, y: 8)

            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(AppFont.font(size: 25, weight: .bold))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                if let creatorName, !creatorName.isEmpty {
                    creatorRow(creatorName)
                }
                if let metadataLine, !metadataLine.isEmpty {
                    Text(metadataLine)
                        .font(AppFont.font(size: 13.5))
                        .foregroundColor(ink.opacity(0.66))
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                if let padDescription, !padDescription.isEmpty {
                    DetailExpandableDescription(text: padDescription, padInline: true)
                }
                if let padActionRow {
                    padActionRow
                        .padding(.top, 10)
                }
            }
            // 侧栏展开内容变窄、封面随之变小，右栏
            // 标题下沉同步收小，简介两行 + 播放行
            // 仍落在封面底边内，不被顶偏。
            .padding(.top, pageWidth >= 1000 ? 54 : 16)
            .frame(maxWidth: .infinity,
                   minHeight: DetailPadLayout.coverSide(pageWidth: pageWidth),
                   alignment: .topLeading)
        }
        .padding(.horizontal, DetailPadLayout.pageMargin)
        .padding(.top, 72)
        .frame(width: pageWidth)
        .foregroundStyle(ink)
    }

    private var compactBody: some View {
        VStack(spacing: Theme.Spacing.none) {
            cover

            // 标题、创建者与元数据在正常位置随内容
            // 一起滚动（无形变、无位置淡出联动）：
            // 滚出顶栏区后由顶栏小标题接管。
            VStack(spacing: 7) {
                Text(title)
                    .font(AppFont.font(size: 26, weight: .bold))
                    .lineLimit(3)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)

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
                }
            }
            .frame(width: max(0, min(620, pageWidth) - 48))
            // 2026-12-28 主内容上移：标题区向上叠入封面
            // 下半部渐隐过渡区（该处封面 alpha 已很淡，
            // 不遮挡封面主体），标题/创建者/元数据及下方
            // 按钮排、简介、列表整体跟着上移。
            .padding(.top, -coverHeight * 0.12)
        }
        .frame(width: pageWidth)
        .foregroundStyle(ink)
    }

    /// 封面纯展示（fix184）：不再点按查看大图。
    private var cover: some View {
        coverImage
    }

    private var coverImage: some View {
        ZStack {
            // 首帧种子图（#123 zoom 口径）：源卡片已驻留的
            // 同图位图同帧上屏，转场全程封面不空缺；1024
            // 档就绪后无动画替换（同图只变清晰）。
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

            coverScrim
        }
        .frame(width: pageWidth, height: coverHeight)
        .clipped()
        // 封面与压罩整组渐隐：下半部 alpha 渐变融进
        // 沉浸背景的同图强模糊底，封面与背景连成一
        // 片，任何位置都没有分界线。封面静态不动，
        // 滚动时随内容正常滚出。
        .mask { coverMask }
        .contentShape(Rectangle())
        .detailOverscrollZoom()
    }

    /// 顶部轻压罩：顶栏图标在封面上也可读；中下部
    /// 不压色，封面本色直接渐隐进背景。
    private var coverScrim: some View {
        LinearGradient(
            stops: [
                .init(color: scrim.opacity(0.22), location: 0),
                .init(color: .clear, location: 0.26)
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    /// 封面底部融合 mask：多段缓出渐隐融进沉浸背景，
    /// 底部边缘斜率趋近于零，消除横向分界线。
    private var coverMask: some View {
        LinearGradient(
            stops: [
                .init(color: .black, location: 0),
                .init(color: .black, location: 0.45),
                .init(color: .black.opacity(0.68), location: 0.64),
                .init(color: .black.opacity(0.30), location: 0.80),
                .init(color: .black.opacity(0.08), location: 0.91),
                .init(color: .clear, location: 0.985)
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    @ViewBuilder
    private func creatorRow(_ name: String) -> some View {
        let row = HStack(spacing: Theme.Spacing.sm) {
            if let creatorAvatarURL {
                CachedAsyncImage(url: creatorAvatarURL, animated: false, maxPixelSize: 64)
                    .frame(width: 20, height: 20)
                    .clipShape(Circle())
                    .overlay(Circle().strokeBorder(ink.opacity(0.16), lineWidth: 0.6))
            }
            Text(name)
                .font(AppFont.font(size: DetailPadLayout.isRegular(pageWidth: pageWidth) ? 16 : 13.5, weight: .medium))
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
    var padDescription: String? = nil
    var padActionRow: DetailActionRow? = nil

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
            padDescription: padDescription,
            padActionRow: padActionRow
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
    var padDescription: String? = nil
    var padActionRow: DetailActionRow? = nil

    var body: some View {
        ImmersiveCoverHero(
            coverURL: coverURL,
            pageWidth: pageWidth,
            title: title,
            metadataLine: metadataLine,
            padDescription: padDescription,
            padActionRow: padActionRow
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
    /// tab 过渡背板抵消位移（fix186）：回退渐变
    /// 背板与封面背板同口径静止（封面分支的抵消
    /// 已在 ArtistFusedBackground 本体内）。
    @Environment(\.tabBackdropCounterOffsetX) private var backdropCounterOffsetX

    var body: some View {
        if let coverURL {
            ArtistFusedBackground(imageURL: coverURL, isLight: $isLight)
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
            // 背板抵消位移（fix186）：横向扩边 20pt
            // 后反向抵消整栈微移，不露边带；渐变纵
            // 向分布，扩边无视觉差。
            .padding(.horizontal, -20)
            .offset(x: backdropCounterOffsetX)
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
            .padding(.top, min(pageWidth * 0.9, 520) * 0.34)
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
    /// 非 nil 时第三钮换成「切换音乐平台」菜单（圆钮内显当前
    /// 平台字形，点按展开网易云/QQ 平台菜单）：听歌排行与
    /// 推荐详情页用，收藏/分享钮不出现。
    var switchPlatformCurrent: LXCatalogPlatform? = nil
    var onSwitchPlatform: ((LXCatalogPlatform) -> Void)? = nil
    /// 已收进 Hero 右栏时为 true：不再加右栏左缘内缩。
    var padInline: Bool = false
    /// 实测页宽：侧栏展开时内容宽小于屏宽，右栏左缘
    /// 按实测宽算，不再按屏宽估算（估算会把播放行
    /// 推过右栏左缘错位）。
    @State private var measuredWidth: CGFloat = 0

    private var padLeading: CGFloat {
        if padInline { return 0 }
        return measuredWidth > 0
            ? DetailPadLayout.rightColumnLeading(pageWidth: measuredWidth)
            : DetailPadLayout.estimatedRightColumnLeading
    }

    var body: some View {
        if isPadRegular {
            padRow
                .padding(.leading, padLeading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.width
                } action: { width in
                    measuredWidth = width
                }
        } else {
            compactRow
        }
    }

    private var compactRow: some View {
        legacyRow
            .frame(maxWidth: .infinity, alignment: .center)
    }

    /// iPad regular 播放行（2026-12-25 Apple Music 真机图
    /// 量测）：左对齐右栏，圆钮 46、播放胶囊 176×46、
    /// 间距 12。自绘定尺寸，不用原生玻璃按钮样式——
    /// 其内边距会把 48 框撑成约 80（真机图巨大圆钮根源）。
    private var padRow: some View {
        HStack(spacing: 12) {
            Button(action: onShuffle) {
                Image(systemName: "shuffle")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(ink)
                    .frame(width: 46, height: 46)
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
                        .font(.system(size: 15, weight: .bold))
                    Text("播放")
                        .font(AppFont.font(size: 15, weight: .bold))
                }
                .foregroundColor(onInk)
                .frame(width: 176, height: 46)
                .background(ink, in: Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(.pressable)
            .disabled(!isPlayEnabled)
            .opacity(isPlayEnabled ? 1 : 0.45)
            .accessibilityLabel("播放全部")

            if switchPlatformCurrent != nil {
                platformSwitchButton(size: 46)
            } else if let shareContent {
                OfficialShareLink(content: shareContent) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundColor(ink)
                        .frame(width: 46, height: 46)
                        .artistGlass(interactive: true, in: Circle())
                        .overlay(Circle().strokeBorder(ink.opacity(0.16), lineWidth: 0.8))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(shareLabel)
            } else {
                Button(action: onToggleFavorite) {
                    Image(systemName: isFavorite ? favoriteFilledSystemImage : favoriteSystemImage)
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundColor(ink)
                        .frame(width: 46, height: 46)
                        .artistGlass(interactive: true, in: Circle())
                        .overlay(Circle().strokeBorder(ink.opacity(0.16), lineWidth: 0.8))
                        .contentShape(Circle())
                }
                .buttonStyle(.pressable)
                .accessibilityLabel(isFavorite ? "取消\(favoriteLabel)" : favoriteLabel)
            }
        }
    }

    /// 「切换音乐平台」圆钮：与收藏/分享同尺寸的玻璃圆钮，
    /// 内显当前平台字形，点按展开平台菜单。
    @ViewBuilder
    private func platformSwitchButton(size: CGFloat) -> some View {
        if let current = switchPlatformCurrent, let onSwitchPlatform {
            Menu {
                ForEach(LXCatalogPlatform.switcherCases) { candidate in
                    Button {
                        onSwitchPlatform(candidate)
                    } label: {
                        if candidate == current {
                            Label {
                                Text(candidate.displayName).fontWeight(.semibold)
                            } icon: {
                                PlatformGlyph(platform: candidate, size: 18)
                            }
                        } else {
                            Label {
                                Text(candidate.displayName)
                            } icon: {
                                PlatformGlyph(platform: candidate, size: 18)
                            }
                        }
                    }
                }
            } label: {
                PlatformGlyph(platform: current, size: 18)
                    .foregroundColor(ink)
                    .frame(width: size, height: size)
                    .artistGlass(interactive: true, in: Circle())
                    .overlay(Circle().strokeBorder(ink.opacity(0.16), lineWidth: 0.8))
                    .contentShape(Circle())
            }
            .accessibilityLabel(Text(verbatim: "切换音乐平台，当前\(current.displayName)"))
            .accessibilityHint("点按展开平台菜单")
        }
    }

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    private var isPadRegular: Bool {
        #if os(iOS)
        return UIDevice.current.userInterfaceIdiom == .pad && horizontalSizeClass == .regular
        #else
        return false
        #endif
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
        HStack(spacing: 16) {
            Button(action: onShuffle) {
                Image(systemName: "shuffle")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(ink)
                    .frame(width: 44, height: 44)
                    .artistGlass(interactive: true, in: Circle())
                    .overlay(Circle().strokeBorder(ink.opacity(0.16), lineWidth: 0.8))
                    .contentShape(Circle())
            }
            .buttonStyle(.pressable)
            .disabled(!isPlayEnabled)
            .opacity(isPlayEnabled ? 1 : 0.45)
            .accessibilityLabel("随机播放")

            Button(action: onPlay) {
                HStack(spacing: Theme.Spacing.sm) {
                    Image(systemName: "play.fill")
                        .font(.system(size: 14, weight: .bold))
                    Text("播放")
                        .font(AppFont.font(size: 15, weight: .bold))
                }
                .foregroundColor(onInk)
                .frame(width: 156, height: 44)
                .background(ink, in: Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(.pressable)
            .disabled(!isPlayEnabled)
            .opacity(isPlayEnabled ? 1 : 0.45)
            .accessibilityLabel("播放全部")

            if switchPlatformCurrent != nil {
                platformSwitchButton(size: 44)
            } else if let shareContent {
                OfficialShareLink(content: shareContent) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(ink)
                        .frame(width: 44, height: 44)
                        .artistGlass(interactive: true, in: Circle())
                        .overlay(Circle().strokeBorder(ink.opacity(0.16), lineWidth: 0.8))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(shareLabel)
            } else {
                Button(action: onToggleFavorite) {
                    Image(systemName: isFavorite ? favoriteFilledSystemImage : favoriteSystemImage)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(ink)
                        .frame(width: 44, height: 44)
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
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    private var isPadRegular: Bool {
        #if os(iOS)
        return UIDevice.current.userInterfaceIdiom == .pad && horizontalSizeClass == .regular
        #else
        return false
        #endif
    }

    let text: String
    /// 已收进 Hero 右栏时为 true：不加右栏左缘内缩。
    var padInline: Bool = false
    @State private var expanded = false
    /// 实测页宽（同 DetailActionRow）：侧栏展开时
    /// 简介左缘按内容宽对齐右栏，不按屏宽估算。
    @State private var measuredWidth: CGFloat = 0

    private var padLeading: CGFloat {
        if padInline { return 0 }
        return measuredWidth > 0
            ? DetailPadLayout.rightColumnLeading(pageWidth: measuredWidth)
            : DetailPadLayout.estimatedRightColumnLeading
    }

    var body: some View {
        Button {
            withAnimation(Theme.Animation.springStandard) {
                expanded.toggle()
            }
        } label: {
            VStack(alignment: isPadRegular ? .leading : .center, spacing: 5) {
                Text(text.replacingOccurrences(of: "\n", with: expanded ? "\n" : " "))
                    .font(AppFont.font(size: isPadRegular ? 13.5 : 12.5))
                    .foregroundColor(ink.opacity(0.7))
                    .lineSpacing(3)
                    .lineLimit(expanded ? nil : 2)
                    .multilineTextAlignment(isPadRegular ? .leading : .center)
                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(ink.opacity(0.45))
            }
            .padding(.leading, isPadRegular ? padLeading : 28)
            .padding(.trailing, padInline ? 0 : (isPadRegular ? DetailPadLayout.pageMargin : 28))
            .frame(maxWidth: .infinity, alignment: isPadRegular ? .leading : .center)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            measuredWidth = width
        }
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

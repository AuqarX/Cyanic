import SwiftUI
#if os(iOS)
import UIKit
#endif

/// 播放页歌词列与紧凑沉浸布局（#139 自 NowPlayingView.swift 机械拆分，
/// 行为不变）：高度实测、Apple Music 紧凑布局、歌词列与紧凑标题头。

extension NowPlayingView {

    /// 实测高度（无实测时用估算兜底：首帧控件可见、4 秒后才收起，
    /// 收起前必有实测值，估算只覆盖极端首帧）。
    func measuredHeight(_ slot: PlayerHeightSlot, fallback: CGFloat) -> CGFloat {
        playerMeasuredHeights[slot] ?? fallback
    }

    /// 封顶下沉的顶部留白：控件可见时返回原布局的顶部留白；
    /// 控件收起后，封面组（封面+歌名/歌手/•••）只下沉到组
    /// 中心位于屏高 57% 处（中间偏下），不再被无上限的弹性
    /// 留白推到贴底。钳制保证：不高于可见时位置（只下沉不
    /// 上浮）、组底不越出屏底（标题完整可见）。恢复显示时
    /// 随 controlsHidden 的动画平滑回到原位。
    private func sinkCappedTopSpace(
        screenHeight: CGFloat,
        fixedTop: CGFloat,
        groupHeight: CGFloat,
        shownTopSpace: CGFloat
    ) -> CGFloat {
        guard controlsHidden else { return shownTopSpace }
        let target = screenHeight * 0.57 - groupHeight / 2 - fixedTop
        let maxTop = max(shownTopSpace, screenHeight - fixedTop - groupHeight)
        return min(max(target, shownTopSpace), maxTop)
    }

    /// 把实测高度上报到 playerMeasuredHeights 的修饰。
    func measureHeight(_ slot: PlayerHeightSlot) -> some ViewModifier {
        PlayerHeightMeasureModifier(slot: slot)
    }

    /// 接收各槽位实测高度并合并（消失的槽位保留旧值）。
    /// 评论态控件簇只剩四功能键、实测高骤减（fix256）：
    /// 控件槽位在评论态不吸收小高度，保留完整簇实测值。
    /// 否则返回封面页首帧 topSpace 按小高度计算、封面组
    /// 最小高与回插的完整控件簇叠加溢出整屏，呈现层
    /// .resizes 把整卡缩放露底（顶部白带+底部 tab 栏
    /// 闪现、封面与控件重影、四功能键被顶移）。保留完整
    /// 值后开合两向布局总高恒定，四功能键底锚零位移；
    /// 评论态内旋转/字号变化的高度更新延到退出评论后
    /// 首帧吸收（兜底值覆盖冷启动直达评论的极端情形）。
    func absorbMeasuredHeights(_ values: [PlayerHeightSlot: CGFloat]) {
        for (slot, height) in values where height > 0 {
            if showCommentsOnMobile,
               slot == .appleMusicControls
                || slot == .landscapeControls {
                continue
            }
            playerMeasuredHeights[slot] = height
        }
    }

    /// iPad 全屏时右上角按钮与左侧展开按钮齐平。
    var chromeTopPadding: CGFloat {
        #if os(iOS)
        if UIDevice.current.userInterfaceIdiom == .pad, fillsWindow { return 26 }
        #endif
        return 20
    }

    #if os(iOS)
    /// Apple Music/AMLL 样式（原沉浸模式）：按官方 Apple Music
    /// 播放页排布——大封面居中，歌名/歌手居左、••• 在歌名行
    /// 右侧，进度条（已播/剩余小字，音质在进度行中部），播放
    /// 控件居中，音量条，底部功能行（歌词、评论、AirPlay、
    /// 队列）。点封面或底部歌词按钮进入现有歌词视图，歌词态
    /// 封面缩到歌名行左侧（官方同款形变），点小封面返回大
    /// 封面。背景为 MeloX 播放器背景（见 MeloXPlayerBackgroundView）。
    /// 下滑/左边缘侧滑收回、控件静置自动收起、点歌手名进
    /// 歌手页均沿用原机制。
    func appleMusicCompactLayout(size: CGSize) -> some View {
        // 左右边距对齐 Apple Music 参考图约 32pt：
        // 歌名/歌手/星星/···、进度条、音量条与功能行
        // 整体缩短并与封面左右缘齐平。
        let contentWidth = max(size.width - 64, 0)
        // 官方量测：播放态封面宽 = 屏宽×0.853（440pt 屏 375pt），
        // 暂停态为其 0.733 倍绕中心缩放（暂停缩小关闭时不缩，
        // #131）；屏高不足时按
        // 「封面底边→歌名块顶边 42pt」等比收（歌名以下锚定）。
        let topInsetForArtwork = NowPlayingPresentationMetrics.immersiveHeaderTopInset
        let controlsHeightForArtwork = measuredHeight(.appleMusicControls, fallback: 282)
        let heightCap = size.height - topInsetForArtwork - controlsHeightForArtwork - 88
        let artworkDimension = max(120, min(size.width * 0.853, heightCap, contentWidth))
        let showsExpandedArtwork = !showLyricsOnMobile && !showQueueOnMobile && !showCommentsOnMobile

        return VStack(spacing: Theme.Spacing.none) {
            // 纯占位顶距：不挡命中，背景层点按恢复
            // 控件可穿透到这一带。
            Color.clear.frame(
                height: NowPlayingPresentationMetrics.immersiveHeaderTopInset
            )
            .allowsHitTesting(false)

            Group {
                if showsExpandedArtwork {
                    // 官方同款紧凑组：弹性留白全部放在封面上方，
                    // 封面→歌名/歌手→进度条→时间贴紧成组，不再
                    // 在歌名与进度条之间留大片空白。顶部留白改为
                    // 按实测高度计算：控件收起后封面组只下沉到
                    // 中间偏下（组中心约屏高 57%），不再贴底。
                    let topInset = NowPlayingPresentationMetrics.immersiveHeaderTopInset
                    let groupHeight = measuredHeight(
                        .appleMusicGroup,
                        fallback: artworkDimension + 18 + 62
                    )
                    let controlsHeight = measuredHeight(.appleMusicControls, fallback: 282)
                    let shownTopSpace = max(
                        8,
                        size.height - topInset - controlsHeight - groupHeight
                    )
                    let topSpace = sinkCappedTopSpace(
                        screenHeight: size.height,
                        fixedTop: topInset,
                        groupHeight: groupHeight,
                        shownTopSpace: shownTopSpace
                    )
                    VStack(spacing: Theme.Spacing.none) {
                        // 纯占位：不挡命中，背景层点按
                        // 恢复控件可穿透到这一带。
                        Color.clear.frame(height: topSpace)
                            .allowsHitTesting(false)
                        VStack(spacing: Theme.Spacing.none) {
                            Color.clear
                                .frame(width: artworkDimension, height: artworkDimension)
                                .anchorPreference(
                                    key: ImmersiveArtworkFramePreferenceKey.self,
                                    value: .bounds
                                ) { [.expanded: $0] }
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    if controlsHidden {
                                        noteControlsInteraction()
                                    } else {
                                        showAppleMusicLyrics()
                                    }
                                }
                                .accessibilityLabel("显示歌词")
                                .accessibilityAddTraits(.isButton)

                            CompactTrackHeader(
                                showsExpandedArtwork: true,
                                menuOpen: $moreMenuOpen,
                                sheetOpen: $headerSheetOpen,
                                controlsHidden: controlsHidden,
                                onControlsInteraction: { noteControlsInteraction() },
                                morphNamespace: headerMorphNamespace,
                                marqueeFrozen: marqueeMorphFrozen
                            )
                            .contentShape(Rectangle())
                            .padding(.top, 12)
                        }
                        .modifier(measureHeight(.appleMusicGroup))
                        Spacer(minLength: Theme.Spacing.none)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    VStack(spacing: Theme.Spacing.xl) {
                        CompactTrackHeader(
                            showsExpandedArtwork: false,
                            menuOpen: $moreMenuOpen,
                            sheetOpen: $headerSheetOpen,
                            controlsHidden: controlsHidden,
                            onControlsInteraction: { noteControlsInteraction() },
                            morphNamespace: headerMorphNamespace,
                            marqueeFrozen: marqueeMorphFrozen,
                            onArtworkTap: {
                                if controlsHidden {
                                    noteControlsInteraction()
                                } else {
                                    showAppleMusicArtwork()
                                }
                            }
                        )
                        .contentShape(Rectangle())

                        // 展开锚点在歌词/队列态也要挂载（高度为零、
                        // 不可见）：封面形变靠它与小封面锚点两帧
                        // 定位，缺了它封面层会整帧消失。
                        Color.clear
                            .frame(width: artworkDimension, height: 0)
                            .anchorPreference(
                                key: ImmersiveArtworkFramePreferenceKey.self,
                                value: .bounds
                            ) { [.expanded: $0] }
                            .accessibilityHidden(true)

                        if showCommentsOnMobile, let track = player.currentTrack {
                            // 评论区渐隐浮现（fix239）：
                            // 与播放控件渐隐同事务（见
                            // toggleAppleMusicComments 与
                            // appleMusicControls）。
                            SongCommentsView(track: track)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .transition(.opacity)
                        } else if showQueueOnMobile {
                            CompactQueueContent()
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .simultaneousGesture(
                                    TapGesture().onEnded { noteControlsInteraction() }
                                )
                                .transition(.asymmetric(
                                    insertion: .opacity
                                        .combined(with: .offset(y: 14))
                                        .animation(Theme.Animation.springStandard.delay(0.06)),
                                    removal: .opacity.animation(Theme.Animation.micro)
                                ))
                        } else {
                            IOSImmersiveLyricsColumn(
                                isInterfaceHidden: controlsHidden,
                                stageActive: melismaStageActive,
                                onInterfaceInteraction: { noteControlsInteraction() }
                            )
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }

            autoHideControls {
                appleMusicControls
            }
        }
        .frame(width: contentWidth)
        .padding(.horizontal, 32)
        .onPreferenceChange(PlayerHeightPreferenceKey.self) { values in
            absorbMeasuredHeights(values)
        }
        .overlayPreferenceValue(ImmersiveArtworkFramePreferenceKey.self) { frames in
            GeometryReader { proxy in
                if let compactAnchor = frames[.compact],
                   let expandedAnchor = frames[.expanded] {
                    let compactFrame = proxy[compactAnchor]
                    let expandedFrame = proxy[expandedAnchor]
                    let targetFrame = showsExpandedArtwork ? expandedFrame : compactFrame
                    let targetCenterX = showsExpandedArtwork
                        ? size.width / 2
                        : compactFrame.midX

                    immersiveArtworkSurface(isExpanded: showsExpandedArtwork)
                        .frame(width: targetFrame.width, height: targetFrame.height)
                        .position(x: targetCenterX, y: targetFrame.midY)
                        // 沉浸封面（zoom 形变源为迷你栏
                        // 封面，系统缩放本页呈现）。
                        .accessibilityIdentifier("immersiveArtwork")
                }
            }
            .allowsHitTesting(false)
        }
    }

    /// 底部控件簇（官方顺序）：进度条、播放控件、音量条、
    /// 功能行（歌词、评论、AirPlay、队列）。
    private var appleMusicControls: some View {
        VStack(spacing: Theme.Spacing.lg) {
            // 评论态播放控件渐隐消失（fix239），
            // 下方四功能键不动；渐隐与评论区淡入
            // 同一 withAnimation 事务。
            if !showCommentsOnMobile {
            NowPlayingScrubber(
                onShowQuality: { openQualityPicker() },
                onInteraction: { noteControlsInteraction() },
                onMenuOpenChange: { open in
                    moreMenuOpen = open
                    if !open { lastControlsInteraction = Date() }
                },
                qualityCapsuleOffsetY: -16
            )
            .transition(.opacity)
            CompactTransportControls(onInteraction: { noteControlsInteraction() })
                // 三键与音质胶囊整体上移 16，居进度/音量中间（2026-12-30）
                .offset(y: -16)
                .transition(.opacity)
            CompactVolumeControl(onInteraction: { noteControlsInteraction() })
                .transition(.opacity)
            }
            CompactSecondaryControls(
                showsLyrics: showLyricsOnMobile,
                showsQueue: showQueueOnMobile,
                showsComments: showCommentsOnMobile,
                onToggleLyrics: {
                    noteControlsInteraction()
                    toggleAppleMusicLyrics()
                },
                onToggleQueue: {
                    noteControlsInteraction()
                    toggleAppleMusicQueue()
                },
                onComments: {
                    noteControlsInteraction()
                    toggleAppleMusicComments()
                },
                onInteraction: { noteControlsInteraction() }
            )
        }
        // 顶距保持 8：歌手→轨道 = 8 + 轨道顶距 7 =
        // 15pt。底距 28→40，控件簇（音量条及以上含
        // 歌名/封面组，经实测簇高回扣 topSpace）整体
        // 上移 12pt 对齐 Apple 参考图；评论态四功能
        // 键同底距，开合仍零位移。
        .padding(.top, Theme.Spacing.md)
        .padding(.bottom, 44)
        .modifier(measureHeight(.appleMusicControls))
        .accessibilityIdentifier("immersiveControls")
    }

    /// iPad 竖屏单栏版式（照 Apple Music iPad 竖屏
    /// 量测，基准 834×1194pt）：左右边距为屏宽
    /// 9.6%（约 80pt），封面页播放态大方封面近满宽、
    /// 暂停态缩至0.733倍居中（图1/图2），歌名歌手
    /// 左下、星星与 ••• 右，进度/控件/音量（AirPlay
    /// 在音量行右端）之下底部居中歌词·评论·队列
    /// 三键；歌词页
    /// 小封面（74pt）+歌名歌手左上、星星与 •••
    /// 右上，大歌词占中，翻译键随歌词列左下；
    /// 评论/队列与 iPhone 同为单栏（头部在上、
    /// 内容占中、控件簇在下）。点封面进歌词、点
    /// 小封面回封面，与紧凑版式同口径。横屏双栏
    /// 与 iPhone 不走此版式（见 isPadPortrait）。
    func padPortraitLayout(size: CGSize, topSafeInset: CGFloat) -> some View {
        let margin = size.width >= 600 ? size.width * 0.096 : 24
        let contentWidth = max(size.width - margin * 2, 0)
        let smallArtwork = max(56, min(74, size.width * 0.089))
        let showsExpandedArtwork = !showLyricsOnMobile
            && !showQueueOnMobile && !showCommentsOnMobile
        // 控件簇固定高：进度 82+间距 8+传输 72+间距
        // 8+音量 44+间距 8+三键 44+底距 8=274；评论
        // 态只剩三键 52。固定高使控件自动收起时头部
        // 位置不动、歌词区不跳。
        let clusterHeight: CGFloat = showCommentsOnMobile ? 52 : 274

        return ZStack(alignment: .top) {
            // 展开封面锚点（2026-12-30 AM 竖屏图3
            // 量测，1430px 截图÷1.714）：播放态封面
            // 587pt（内容宽 674 的 0.871）、顶距
            // 86pt（屏高 7.2%）、中心 380pt；暂停态
            // 形变层绕中心缩 0.733 得 430pt（图1
            // 量测 428）。歌名与控件两态同位。封面
            // 本体由下方 overlayPreferenceValue 的
            // 形变层绘制。
            Color.clear
                .frame(width: contentWidth * 0.871,
                       height: contentWidth * 0.871)
                .anchorPreference(
                    key: ImmersiveArtworkFramePreferenceKey.self,
                    value: .bounds
                ) { [.expanded: $0] }
                .offset(y: max(0, size.height * 0.072 - topSafeInset))
                .accessibilityHidden(true)

            VStack(spacing: Theme.Spacing.none) {
                if showsExpandedArtwork {
                    // 封面以上整片点按进歌词（控件收起时
                    // 只恢复控件，与紧凑版式同口径）。
                    Color.clear
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if controlsHidden {
                                noteControlsInteraction()
                            } else {
                                showAppleMusicLyrics()
                                padShowsLyrics = true
                            }
                        }
                        .accessibilityLabel("显示歌词")
                        .accessibilityAddTraits(.isButton)

                    CompactTrackHeader(
                        showsExpandedArtwork: true,
                        menuOpen: $moreMenuOpen,
                        sheetOpen: $headerSheetOpen,
                        controlsHidden: controlsHidden,
                        onControlsInteraction: { noteControlsInteraction() },
                        morphNamespace: headerMorphNamespace,
                        marqueeFrozen: marqueeMorphFrozen,
                        compactArtworkDimension: smallArtwork,
                        // AM 图1/3 量测：歌名字高约
                        // 21pt、歌手约 17pt（原 24/20
                        // 偏大且标题行高 22pt）。
                        titleFontSize: 21,
                        artistFontSize: 17
                    )
                    .offset(y: 12)
                    .contentShape(Rectangle())
                } else {
                    // 头部顶边距屏顶约 92pt（量测小封面
                    // 顶 95）；本层坐标原点已在安全区下，
                    // 扣掉 topSafeInset。
                    Color.clear
                        .frame(height: max(24, 92 - topSafeInset))
                        .allowsHitTesting(false)

                    CompactTrackHeader(
                        showsExpandedArtwork: false,
                        menuOpen: $moreMenuOpen,
                        sheetOpen: $headerSheetOpen,
                        controlsHidden: controlsHidden,
                        onControlsInteraction: { noteControlsInteraction() },
                        morphNamespace: headerMorphNamespace,
                        marqueeFrozen: marqueeMorphFrozen,
                        onArtworkTap: {
                            if controlsHidden {
                                noteControlsInteraction()
                            } else {
                                showAppleMusicArtwork()
                                padShowsLyrics = false
                            }
                        },
                        compactArtworkDimension: smallArtwork,
                        titleFontSize: 20,
                        artistFontSize: 16
                    )
                    .contentShape(Rectangle())

                    Group {
                        if showCommentsOnMobile, let track = player.currentTrack {
                            SongCommentsView(track: track)
                                .transition(.opacity)
                        } else if showQueueOnMobile {
                            CompactQueueContent()
                                .simultaneousGesture(
                                    TapGesture().onEnded {
                                        noteControlsInteraction()
                                    }
                                )
                                .transition(.opacity)
                        } else {
                            IOSImmersiveLyricsColumn(
                                isInterfaceHidden: controlsHidden,
                                stageActive: melismaStageActive,
                                onInterfaceInteraction: {
                                    noteControlsInteraction()
                                }
                            )
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.top, 12)
                }

                ZStack(alignment: .bottom) {
                    Color.clear.frame(height: clusterHeight)
                    autoHideControls {
                        padPortraitControls(size: size)
                    }
                }
            }
            .frame(width: contentWidth)
            .frame(maxHeight: .infinity)
        }
        .frame(width: size.width, height: size.height)
        .overlayPreferenceValue(ImmersiveArtworkFramePreferenceKey.self) { frames in
            GeometryReader { proxy in
                if let compactAnchor = frames[.compact],
                   let expandedAnchor = frames[.expanded] {
                    let compactFrame = proxy[compactAnchor]
                    let expandedFrame = proxy[expandedAnchor]
                    let targetFrame = showsExpandedArtwork
                        ? expandedFrame : compactFrame
                    let targetCenterX = showsExpandedArtwork
                        ? size.width / 2
                        : compactFrame.midX

                    immersiveArtworkSurface(isExpanded: showsExpandedArtwork)
                    .frame(width: targetFrame.width, height: targetFrame.height)
                    .position(x: targetCenterX, y: targetFrame.midY)
                    .accessibilityIdentifier("immersiveArtwork")
                }
            }
            .allowsHitTesting(false)
        }
    }

    /// iPad 竖屏底部控件簇：进度、传输、音量
    /// （轨道与进度条同宽对齐）、歌词·评论·
    /// AirPlay·队列四键（2026-12-30 用户令）。
    private func padPortraitControls(size: CGSize) -> some View {
        VStack(spacing: 8) {
            if !showCommentsOnMobile {
                NowPlayingScrubber(
                    onShowQuality: { openQualityPicker() },
                    onInteraction: { noteControlsInteraction() },
                    onMenuOpenChange: { open in
                        moreMenuOpen = open
                        if !open { lastControlsInteraction = Date() }
                    },
                    qualityCapsuleOffsetY: -24,
                    trackHeight: 7
                )
                .transition(.opacity)
                CompactTransportControls(
                    onInteraction: { noteControlsInteraction() },
                    // AM 图1/3 量测：三键圆心距
                    // 110pt（原 98）、跳曲字形宽约
                    // 40、播放字形约 36，与横屏同
                    // 口径传 58/38/39/65。
                    keySpacing: size.width >= 600 ? 58 : 24,
                    playSymbolSize: size.width >= 600 ? 38 : 42,
                    skipSymbolSize: size.width >= 600 ? 39 : 28,
                    melismaSkipStage: size.width >= 600 ? 65 : 47
                )
                // 音量上移 24 后三键按新区间居中（总上移 34，胶囊上移 24 防压进度条）
                .offset(y: -34)
                .transition(.opacity)
                CompactVolumeControl(
                    onInteraction: { noteControlsInteraction() },
                    alignTrackToEdges: true
                )
                // AM 量测：竖屏音量轨道较进度条两侧各
                // 内收约 26（喇叭图标落在进度条两端
                // 竖线上），长度对齐图4。
                .padding(.horizontal, 26)
                // 音量条与底排整体上移 24，不贴底（2026-12-30）
                .offset(y: -24)
                .transition(.opacity)
            }
            padPortraitBottomRow(size: size)
                .offset(y: -24)
        }
        .padding(.bottom, 8)
        .accessibilityIdentifier("immersiveControls")
    }

    /// 底部四键（圆心距 120pt、居中成簇，位置在
    /// 封面/歌词/评论/队列各态恒定）：歌词、评论、
    /// AirPlay、队列（2026-12-30 用户令 AirPlay
    /// 自音量条右端移底排第三）。歌词键与横屏
    /// padShowsLyrics 同状态（点进歌词页、再点回
    /// 封面页）。激活态白圆深字形，与队列键既有
    /// 口径一致；队列模式徽标照挂右上。
    private func padPortraitBottomRow(size: CGSize) -> some View {
        HStack(spacing: size.width >= 600 ? 76 : 40) {
            Button {
                noteControlsInteraction()
                toggleAppleMusicLyrics()
                padShowsLyrics = showLyricsOnMobile
            } label: {
                Image(
                    systemName: showLyricsOnMobile && !showQueueOnMobile
                        && !showCommentsOnMobile
                        ? "quote.bubble.fill" : "quote.bubble"
                )
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(
                    showLyricsOnMobile && !showQueueOnMobile
                        && !showCommentsOnMobile
                        ? Color.black.opacity(0.85)
                        : .white.opacity(0.65)
                )
                .frame(width: 36, height: 36)
                .background(
                    showLyricsOnMobile && !showQueueOnMobile
                        && !showCommentsOnMobile
                        ? Color.white : Color.clear,
                    in: Circle()
                )
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.pressable)
            .accessibilityLabel(showLyricsOnMobile ? "显示封面" : "显示歌词")
            .accessibilityAddTraits(
                showLyricsOnMobile && !showQueueOnMobile
                    && !showCommentsOnMobile ? .isSelected : []
            )

            Button {
                noteControlsInteraction()
                toggleAppleMusicComments()
                padShowsLyrics = showLyricsOnMobile
            } label: {
                Image(systemName: "text.bubble")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(
                        showCommentsOnMobile
                            ? Color.black.opacity(0.85)
                            : .white.opacity(0.65)
                    )
                    .frame(width: 36, height: 36)
                    .background(
                        showCommentsOnMobile ? Color.white : Color.clear,
                        in: Circle()
                    )
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.pressable)
            .accessibilityLabel(showCommentsOnMobile ? "关闭评论" : "评论")
            .accessibilityAddTraits(showCommentsOnMobile ? .isSelected : [])

            // AirPlay 底排第三键（2026-12-30）：与邻键
            // 同 44 框、等距，字形色与未激活键一致。
            RoutePickerButton(
                diameter: 44,
                glyphSize: 20,
                tint: .white.opacity(0.65),
                onInteraction: { noteControlsInteraction() }
            )

            Button {
                noteControlsInteraction()
                toggleAppleMusicQueue()
                padShowsLyrics = showLyricsOnMobile
            } label: {
                Image(systemName: "list.bullet")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(
                        showQueueOnMobile
                            ? Color.black.opacity(0.85)
                            : .white.opacity(0.65)
                    )
                    .frame(width: 36, height: 36)
                    .background(
                        showQueueOnMobile ? Color.white : Color.clear,
                        in: Circle()
                    )
                    .overlay(alignment: .topTrailing) {
                        if let badgeSymbol = QueueModeBadge.symbol(
                            shuffleEnabled: player.shuffleEnabled,
                            repeatMode: player.repeatMode,
                            autoPlayEnabled: player.autoPlayEnabled
                        ) {
                            QueueModeBadge(
                                symbol: badgeSymbol,
                                showsQueue: showQueueOnMobile
                            )
                            .offset(x: 13, y: -9)
                        }
                    }
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.pressable)
            .accessibilityLabel(showQueueOnMobile ? "关闭播放队列" : "显示播放队列")
            .accessibilityAddTraits(showQueueOnMobile ? .isSelected : [])
        }
        .frame(maxWidth: .infinity)
    }

    /// `fullBleed` 为 iPad 竖屏封面页：展开态封面全幅
    /// 通顶（直角、无阴影、暂停不缩小），收起态小封面
    /// 与紧凑版式同口径。
    private func immersiveArtworkSurface(
        isExpanded: Bool, fullBleed: Bool = false
    ) -> some View {
        Group {
            if let artworkImage {
                Image(platformImage: artworkImage)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Rectangle()
                    .fill(.white.opacity(isExpanded ? 0.06 : 0.1))
                    .overlay {
                        Image(systemName: "music.note")
                            .font(.system(size: isExpanded ? 48 : 18, weight: .light))
                            .foregroundStyle(.white.opacity(isExpanded ? 0.3 : 0.45))
                    }
            }
        }
        .clipShape(
            RoundedRectangle(
                cornerRadius: fullBleed && isExpanded
                    ? 0
                    : (isExpanded ? Theme.Radius.large : Theme.Radius.standard),
                style: .continuous
            )
        )
        .shadow(
            color: .black.opacity(
                fullBleed && isExpanded ? 0 : shadowOpacity(isExpanded: isExpanded)
            ),
            radius: fullBleed && isExpanded ? 0 : shadowRadius(isExpanded: isExpanded),
            y: fullBleed && isExpanded ? 0 : shadowOffsetY(isExpanded: isExpanded)
        )
        // 官方量测：暂停/播放宽比 0.733，绕封面中心缩放
        // （布局帧不变，歌名与控件两态同位）；弹簧
        // response 0.45 / damping 0.78，放大带一次过冲。
        // 尺寸状态与队列形变（帧插值）正交叠乘，形变中
        // 点播放/暂停只改缩放目标、不跳变。
        .scaleEffect(!fullBleed && isExpanded && !player.isPlaying && appSettings.shrinksPausedArtwork ? 0.733 : 1)
        .animation(Theme.Animation.springGentle, value: player.isPlaying)
        .animation(Theme.Animation.springGentle, value: appSettings.shrinksPausedArtwork)
    }

    private func shadowOpacity(isExpanded: Bool) -> Double {
        guard isExpanded else { return 0.22 }
        return player.isPlaying ? 0.38 : 0.28
    }

    private func shadowRadius(isExpanded: Bool) -> CGFloat {
        guard isExpanded else { return 10 }
        return player.isPlaying ? 30 : 20
    }

    private func shadowOffsetY(isExpanded: Bool) -> CGFloat {
        guard isExpanded else { return 4 }
        return player.isPlaying ? 14 : 9
    }

    private func toggleAppleMusicLyrics() {
        withAnimation(ImmersiveArtworkTransition.animation) {
            if showQueueOnMobile || showCommentsOnMobile {
                showQueueOnMobile = false
                showCommentsOnMobile = false
                showLyricsOnMobile = true
            } else {
                showLyricsOnMobile.toggle()
            }
        }
    }

    /// 评论开合（fix239）：评论区渐隐浮现/淡出，
    /// 播放控件渐隐消失/恢复，同一动画事务；
    /// 封面/歌名行形变与歌词态同口径。动画曲线与
    /// 歌词/队列开合同用形变曲线（fix256）：此前
    /// 独用 smooth，与封面/头部隐式形变曲线不一致，
    /// 返回时评论淡出与封面展开两速叠加成重影。
    func toggleAppleMusicComments() {
        withAnimation(ImmersiveArtworkTransition.animation) {
            if showCommentsOnMobile {
                showCommentsOnMobile = false
            } else {
                showQueueOnMobile = false
                showLyricsOnMobile = false
                showCommentsOnMobile = true
            }
        }
    }

    private func showAppleMusicLyrics() {
        withAnimation(ImmersiveArtworkTransition.animation) {
            showQueueOnMobile = false
            showCommentsOnMobile = false
            showLyricsOnMobile = true
        }
    }

    private func showAppleMusicArtwork() {
        withAnimation(ImmersiveArtworkTransition.animation) {
            showQueueOnMobile = false
            showLyricsOnMobile = false
            showCommentsOnMobile = false
        }
    }

    func toggleAppleMusicQueue() {
        withAnimation(ImmersiveArtworkTransition.animation) {
            if showCommentsOnMobile {
                showCommentsOnMobile = false
                showQueueOnMobile = true
            } else {
                showQueueOnMobile.toggle()
            }
        }
    }

    func syncModePresentation() {
        // 进入播放页回到封面页：Apple Music/AMLL 默认显示大
        // 封面（官方同款），歌词与队列由底部功能行进入。
        // 横屏歌词列恢复默认显示（横屏旧口径恒显示）。
        showLyricsOnMobile = false
        showQueueOnMobile = false
        showCommentsOnMobile = false
        landscapeShowsLyrics = true
    }

    var compactTitleTopPadding: CGFloat {
        #if os(iOS)
        // iPad 全屏时左上角浮着功能栏展开按钮，标题行跟着它一起往下让一点，
        // 之前贴在最顶部会和圆角按钮错位。
        let padExtra: CGFloat = (UIDevice.current.userInterfaceIdiom == .pad && fillsWindow) ? 12 : 0
        return NowPlayingPresentationMetrics.immersiveHeaderTopInset + padExtra
        #else
        return 18
        #endif
    }

    #endif

    // MARK: - Lyrics column

    var lyricsColumn: some View {
        // MeloX's lyric page owns scrolling, focus cascade, browsing and
        // tap-to-seek; Echo only hosts it.
        MeloXLyricsHost(
            presentation: .portrait,
            isInterfaceHidden: controlsHidden,
            stageActive: melismaStageActive,
            onInterfaceInteraction: { noteControlsInteraction() }
        )
            .equatable()
            .onLongPressGesture(minimumDuration: 0.45) {
                if controlsHidden {
                    noteControlsInteraction()
                    return
                }
                withAnimation(Theme.Animation.springStandard) {
                    AppSettings.shared.lyricsStyle = AppSettings.shared.lyricsStyle.next
                }
                FeedbackCenter.shared.show(AppSettings.shared.lyricsStyle.title, kind: .info)
            }
            .overlay(alignment: .bottomLeading) {
                LyricsTranslationToggleButton(
                    onControlsInteraction: { noteControlsInteraction() }
                )
                    .padding(.leading, Theme.Spacing.xs)
                    .padding(.bottom, Theme.Spacing.xl)
            }
    }

}

/// Player-page lyric settings: MeloX's own settings hub (style, word
/// timing, translation, annotation, offset, colors, layout, source),
/// replacing the retired Coda presentation sheet.
struct LyricPresentationSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            LyricsSettingsView()
                .navigationTitle("歌词设置")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { dismiss() }
                    }
                }
        }
        // 环境挂在 NavigationStack 本身上（与设置总览 SettingsSheetView
        // 一致）：之前挂在根内容 LyricsSettingsView 上，push 出的二级页
        // 读不到 @Observable 环境，首次访问即触发 SwiftUI 运行时 fatal
        // 闪退（#47/#48 歌词设置点任意一项即崩）。App 根另有一份注入
        // 兜底，这里保留显式注入让 sheet 自带完整环境。
        .environment(AppSettings.shared)
        .environment(PlayerService.shared.meloPlayerStore)
        #if os(iOS)
        .environment(PlayerService.shared.lyricsNotificationController)
        .environment(PlayerService.shared.floatingLyricsController)
        #endif
        .preferredColorScheme(.dark)
        .presentationDetents([.medium, .large])
    }
}

/// 播放页 ··· 菜单「播放设置」半页弹窗：复用「设置 → 播放」页内容。
struct PlaybackSettingsSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            SettingsView(directPage: .playerInterface)
                .navigationTitle("播放设置")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { dismiss() }
                    }
                }
        }
        .environment(SettingsManager.shared)
        .environment(AppSettings.shared)
        .environment(PlayerService.shared)
        .environment(PlayerService.shared.meloPlayerStore)
        #if os(iOS)
        .environment(QQMusicSessionStore.shared)
        .environment(PlayerService.shared.lyricsNotificationController)
        .environment(PlayerService.shared.floatingLyricsController)
        #endif
        .preferredColorScheme(.dark)
        .presentationDetents([.medium, .large])
    }
}

#if os(iOS)
struct IOSImmersiveLyricsColumn: View {
    var isInterfaceHidden = false
    var stageActive = false
    var onInterfaceInteraction: (() -> Void)? = nil

    var body: some View {
        MeloXLyricsHost(
            presentation: .portrait,
            isInterfaceHidden: isInterfaceHidden,
            stageActive: stageActive,
            onInterfaceInteraction: onInterfaceInteraction
        )
            .equatable()
            .onLongPressGesture(minimumDuration: 0.45) {
                if isInterfaceHidden {
                    onInterfaceInteraction?()
                    return
                }
                withAnimation(Theme.Animation.springStandard) {
                    AppSettings.shared.lyricsStyle = AppSettings.shared.lyricsStyle.next
                }
                FeedbackCenter.shared.show(AppSettings.shared.lyricsStyle.title, kind: .info)
            }
            .accessibilityIdentifier("syncedLyricsScroll")
            .overlay(alignment: .bottomLeading) {
                LyricsTranslationToggleButton(
                    onControlsInteraction: onInterfaceInteraction
                )
                    .padding(.leading, Theme.Spacing.xs)
                    .padding(.bottom, Theme.Spacing.xl)
            }
    }
}

// MARK: - Compact now-playing sections

#endif

enum ImmersiveArtworkTransition {
    /// A time-based ease-out curve stays fluid at the display's native refresh rate.
    static let animation = Theme.Animation.springStandard
    static let compactArtworkDimension: CGFloat = 68
    static let compactHeaderSpacing: CGFloat = 13
}

/// internal：呈现层（NowPlayingPresentation）据展开封面锚点
/// 顶边定封面以上拖动收起区的高度（fix233）。
enum ImmersiveArtworkFrame: Hashable {
    case compact
    case expanded
}

struct ImmersiveArtworkFramePreferenceKey: PreferenceKey {
    static var defaultValue: [ImmersiveArtworkFrame: Anchor<CGRect>] = [:]

    static func reduce(
        value: inout [ImmersiveArtworkFrame: Anchor<CGRect>],
        nextValue: () -> [ImmersiveArtworkFrame: Anchor<CGRect>]
    ) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}

/// 封顶下沉计算要实测的高度槽位。
enum PlayerHeightSlot: Hashable {
    case appleMusicGroup
    case appleMusicControls
    case landscapeControls
}

struct PlayerHeightPreferenceKey: PreferenceKey {
    static var defaultValue: [PlayerHeightSlot: CGFloat] = [:]

    static func reduce(
        value: inout [PlayerHeightSlot: CGFloat],
        nextValue: () -> [PlayerHeightSlot: CGFloat]
    ) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}

/// 把视图自身高度上报为 PlayerHeightPreferenceKey 的修饰。
private struct PlayerHeightMeasureModifier: ViewModifier {
    let slot: PlayerHeightSlot

    func body(content: Content) -> some View {
        content.background(
            GeometryReader { proxy in
                Color.clear.preference(
                    key: PlayerHeightPreferenceKey.self,
                    value: [slot: proxy.size.height]
                )
            }
        )
    }
}

#if os(iOS)
/// 歌名行在「大封面下方」与「队列/歌词头部」两态间的连续
/// 形变：同一行视图按 matchedGeometry 插值位置，不交叉淡入。
private struct HeaderMorphModifier: ViewModifier {
    let namespace: Namespace.ID?

    func body(content: Content) -> some View {
        if let namespace {
            content.matchedGeometryEffect(
                id: "trackHeader", in: namespace, properties: .position
            )
        } else {
            content
        }
    }
}

struct CompactTrackHeader: View {
    private enum ActiveSheet: String, Identifiable {
        case addToPlaylist
        case lyricsOptions
        case playbackSettings
        case downloads
        case lyricPoster
        var id: String { rawValue }
    }

    private var player: PlayerService { PlayerService.shared }
    @State private var activeSheet: ActiveSheet?

    let showsExpandedArtwork: Bool
    /// 与播放页共享：菜单/弹窗打开期间暂停底部控件自动收起。
    var menuOpen: Binding<Bool>? = nil
    var sheetOpen: Binding<Bool>? = nil
    /// 控件收起时星星点按只恢复控件（与封面点按同口径）。
    var controlsHidden: Bool = false
    var onControlsInteraction: (() -> Void)? = nil
    /// 大封面态与队列/歌词态之间歌名行的连续形变命名空间。
    var morphNamespace: Namespace.ID? = nil
    /// 跑马灯形变冻结（F4-16，宿主形变窗驱动）。
    /// 声明序与调用点参数序一致（成员初始化器要求）。
    var marqueeFrozen: Bool = false
    /// 歌词/队列态点小封面返回大封面页（官方同款）；大封面
    /// 态小封面槽被歌名行盖住，不传即不响应。
    var onArtworkTap: (() -> Void)? = nil
    /// 紧凑态小封面边长（iPad 竖屏量测 74，默认 62）。
    var compactArtworkDimension: CGFloat =
        ImmersiveArtworkTransition.compactArtworkDimension
    /// 歌名/歌手字号覆盖（iPad 竖屏放大，默认按展开态）。
    var titleFontSize: CGFloat? = nil
    var artistFontSize: CGFloat? = nil

    var body: some View {
        // 文本列宽精确计算：内容宽 −（星星框 44 + 间距 13 +
        // ••• 框 44 + 星星-••• 间距 5）−（紧凑态封面槽
        // 62 + 间距 13）。展开态封面槽宽收为 0 把宽度还给
        // 文本列（此前靠 offset 视觉左移、布局仍预留槽宽，
        // 文本道被压窄 75pt 且跑马灯在窄道内滚动）。按钮
        // 位置两态不变（星星/••• 圆心距 49pt 与官方一致）。
        GeometryReader { geo in
            let textWidth = max(
                geo.size.width - 106
                    - (showsExpandedArtwork
                        ? 0
                        : compactArtworkDimension
                            + ImmersiveArtworkTransition.compactHeaderSpacing),
                60
            )
            let artistSize = artistFontSize ?? (showsExpandedArtwork ? 17 : 15)
            HStack(spacing: Theme.Spacing.none) {
                Color.clear
                    .frame(
                        width: showsExpandedArtwork
                            ? 0
                            : compactArtworkDimension,
                        height: compactArtworkDimension
                    )
                    .anchorPreference(
                        key: ImmersiveArtworkFramePreferenceKey.self,
                        value: .bounds
                    ) { [.compact: $0] }
                    .contentShape(Rectangle())
                    .onTapGesture { onArtworkTap?() }

                Color.clear.frame(
                    width: showsExpandedArtwork
                        ? 0
                        : ImmersiveArtworkTransition.compactHeaderSpacing,
                    height: 1
                )

                // 歌名/歌手行距按参考图收紧（4→2）；文本列
                // 硬性截断，文字不越出列外、不与按钮重叠。
                VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                    PlayerTitleRow(
                        name: player.currentTrack?.name ?? "",
                        vipLevel: player.currentTrack?.vipLevel ?? 0,
                        titleSize: titleFontSize ?? (showsExpandedArtwork ? 20 : 18),
                        centered: false,
                        resetToken: player.currentTrack?.playbackKey,
                        marqueeFrozen: marqueeFrozen
                    )
                    PlayerArtistLink(
                        font: AppFont.font(size: artistSize),
                        opacity: 0.6,
                        uiFont: AppFont.uiFont(size: artistSize),
                        marqueeFrozen: marqueeFrozen
                    )
                }
                .frame(width: textWidth, alignment: .leading)
                .clipped()
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("immersiveTrackMetadata")

                Color.clear.frame(width: 13, height: 1)

            if let track = player.currentTrack {
                TrackFavoriteStarButton(
                    onControlsInteraction: onControlsInteraction
                )
                Color.clear.frame(width: 5, height: 1)
                Menu {
                    Group {
                    // ••• 菜单布局与宽屏菜单同口径（#136 定版）：
                    // 首排三键 + Section 分组。
                    let liked = TrackFavoriteAction.isLiked(track)
                    ControlGroup {
                        Button {
                            Haptics.tap()
                            TrackFavoriteAction.toggle(track)
                        } label: {
                            Label(liked ? "已收藏" : "收藏", systemImage: liked ? "star.fill" : "star")
                        }
                        OfficialShareLink(content: OfficialShareLinkBuilder.trackContent(track)) {
                            Label("分享", systemImage: "square.and.arrow.up")
                        }
                        Button {
                            activeSheet = .addToPlaylist
                        } label: {
                            Label("加入歌单", systemImage: "music.note.list")
                        }
                    }

#if os(iOS)
                    Section {
                        Button {
                            activeSheet = .lyricPoster
                        } label: {
                            Label("分享歌词海报", systemImage: "text.quote")
                        }
                    }
#endif

                    Section {
                        MeloXLyricsSourceMenu()
#if os(iOS)
                        Button {
                            PlayerService.shared.floatingLyricsController.toggle()
                        } label: {
                            let active = PlayerService.shared.floatingLyricsController.isActive
                            Label(active ? "关闭悬浮歌词" : "悬浮歌词", systemImage: active ? "pip.exit" : "pip.enter")
                        }
#endif
                        Button {
                            activeSheet = .lyricsOptions
                        } label: {
                            Label("歌词设置", systemImage: "slider.horizontal.3")
                        }
                        Button {
                            activeSheet = .playbackSettings
                        } label: {
                            Label("播放设置", systemImage: "play.circle")
                        }
                    }

                    Section {
                        SleepTimerMenu()
                        Button { player.queueSimilarSongs() } label: { Label("播放相似歌曲", systemImage: "wand.and.stars") }
                    }

#if os(iOS)
                    Section {
                        Button {
                            activeSheet = .downloads
                        } label: {
                            Label("下载歌曲", systemImage: "arrow.down.circle")
                        }
                    }
#endif
                    }
                    .onAppear { menuOpen?.wrappedValue = true }
                    .onDisappear { menuOpen?.wrappedValue = false }
                } label: {
                    // 与星星同组件（裸字形，44pt 命中区）；展开菜单仍走系统 Menu 液态玻璃。
                    PlayerBareGlyph {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 20, weight: .medium))
                            .foregroundStyle(.white.opacity(0.88))
                    }
                }
                .buttonStyle(.pressable)
                .accessibilityLabel("更多操作")
                .accessibilityIdentifier("immersiveMoreMenu")
            }
            }
        }
        .frame(height: compactArtworkDimension)
        .modifier(HeaderMorphModifier(namespace: morphNamespace))
        .accessibilityElement(children: .contain)
        .contentShape(Rectangle())
        // 头部空白点按恢复控件（星星/菜单/歌手名各自
        // 按钮优先命中，互不抢占）。
        .onTapGesture { onControlsInteraction?() }
        .onLongPressGesture(minimumDuration: 0.45) {
            onControlsInteraction?()
            withAnimation(Theme.Animation.springStandard) {
                AppSettings.shared.lyricsStyle = AppSettings.shared.lyricsStyle.next
            }
            FeedbackCenter.shared.show(AppSettings.shared.lyricsStyle.title, kind: .info)
        }
        .accessibilityHint(String(localized: "长按歌曲信息切换歌词样式"))
        .onChange(of: activeSheet) { _, sheet in
            sheetOpen?.wrappedValue = sheet != nil
        }
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .addToPlaylist:
                if let track = player.currentTrack {
                    AddToPlaylistSheet(track: track)
                } else {
                    EmptyView()
                }
            case .lyricPoster:
                #if os(iOS)
                if let track = player.currentTrack {
                    LyricPosterSheet(track: track, lyrics: player.lyricsStore.lyrics, currentTime: player.karaokeTime)
                } else {
                    EmptyView()
                }
                #else
                EmptyView()
                #endif
            case .lyricsOptions:
                LyricPresentationSheet()
            case .playbackSettings:
                PlaybackSettingsSheet()
            case .downloads:
                #if os(iOS)
                if let track = player.currentTrack {
                    DownloadOptionsSheet(tracks: [track])
                } else {
                    EmptyView()
                }
                #else
                EmptyView()
                #endif
            }
        }
    }
}

#endif

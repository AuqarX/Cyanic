import SwiftUI
import MelismaKit

struct MelismaLyricsSurface {
    @Environment(\.self) private var environment
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let lines: [LyricLine]
    let player: PlayerStore
    let settings: AppSettings
    let active: Bool
    let foreground: Color
    var allowsBlur = true
    var horizontalPadding: Double? = nil
    var isInterfaceHidden = false
    var onInterfaceVisibilityChange: ((Bool) -> Void)? = nil
    var onShareLyric: ((LyricLine) -> Void)? = nil

    final class Coordinator {
        var lines: [LyricLine] = []
        var hasWordTiming = false
        var duration: TimeInterval = 0
        var seekRevision: Int?
        var lyricTapRevision: Int?
        var advance: Double = 0
        var reduceMotion = false
        var player: PlayerStore?
        var hasLineTapHandler = false
        // onLineTap 闭包在双端引用这两项（macOS 恒为默认 false/nil），
        // 故不放进 iOS 条件编译块。
        var isInterfaceHidden = false
        var onInterfaceVisibilityChange: ((Bool) -> Void)?
        #if os(iOS)
        var scrollTracker = LyricsScrollInterfaceVisibilityTracker()
        var hideThreshold: CGFloat = 18
        var onShareLyric: ((LyricLine) -> Void)?
        var hasUserScrollHandler = false
        var hasLongPressHandler = false
        #endif

        func hasSameLines(as candidate: [LyricLine]) -> Bool {
            guard lines.count == candidate.count else { return false }
            let sameStorage = lines.withUnsafeBufferPointer { lhs in
                candidate.withUnsafeBufferPointer { rhs in
                    lhs.baseAddress == rhs.baseAddress
                }
            }
            if sameStorage { return true }
            return lines == candidate
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    #if os(iOS)
    private static func melismaFontWeight(for weight: LyricsFontWeight) -> MelismaKit.LyricsFontWeight {
        switch weight {
        case .light: .light
        case .regular: .regular
        case .medium: .medium
        case .semibold: .semibold
        case .bold: .bold
        case .heavy: .heavy
        }
    }
    #endif

    @MainActor private func update(_ view: LyricsView, state: Coordinator) {
        let becameVisible = active && !view.automaticDisplayUpdates
        if active != view.automaticDisplayUpdates { view.automaticDisplayUpdates = active }
        guard active else { return }
        if becameVisible { view.prepareWakeEntryAnimation() }
        if view.reduceMotionOverride != reduceMotion { view.reduceMotionOverride = reduceMotion }
        // 翻译/罗马音开关由 Cyanic 设置单一事实源驱动，关闭 1.x
        // 内置菜单的副行开关项，避免菜单切换后被宿主配置覆盖回旧值。
        if view.showsRowVisibilityMenuItems { view.showsRowVisibilityMenuItems = false }
        let copyTitle = L10n.string("ui.lyrics.copy")
        if view.copyLyricsMenuTitle != copyTitle { view.copyLyricsMenuTitle = copyTitle }
        // 宿主层已施加 .plusLighter（NowPlayingLyricsPage），让
        // 1.x 表面混合交给宿主，避免 Metal 管线与 SwiftUI 双重混合。
        if !view.defersSurfaceBlendToHost { view.defersSurfaceBlendToHost = true }

        let color = foreground.resolve(in: environment)
        func ink(_ alpha: Double) -> LyricsColor {
            LyricsColor(Double(color.red), Double(color.green), Double(color.blue), alpha: alpha * Double(color.opacity))
        }
        var config = LyricsConfiguration()
        let profile = settings.appleMusicLyricsMotionProfile
        #if os(iOS)
        // The player already applies the lyric advance to the playback clock,
        // so MelismaKit's own lead-in preprocessing stays off (1.x
        // `isLeadInEnabled`); `bridgeShortGap` still applies. Follow the
        // authored intervals and release each voice when it ends, while
        // bridging brief inter-line breaths (<= 2.0s) so outgoing rows
        // transition directly into the next line instead of shrinking/blurring
        // in place before scrolling away.
        config.behavior.timing.isLeadInEnabled = false
        config.behavior.timing.bridgeShortGap = 1.8
        config.behavior.timing.preservesCompletedParallelHighlight = false
        config.layout.horizontalPadding = horizontalPadding
        config.layout.lineWrapping = .automatic
        config.behavior.interaction.showsTapHighlight = true
        config.typography.fontSize = max(20, (settings.effectiveAppleMusicLyricsPrimaryFontSize * 0.92).rounded())
        config.typography.fontWeight = profile != nil ? MelismaKit.LyricsFontWeight.bold : Self.melismaFontWeight(for: settings.lyricsFontWeight)
        // 0.5.2 的 translationFontWeight 0.55 按 css = 400 + w * 500 换算。
        config.typography.secondaryFontWeight = .css(675)
        // Match Apple Music's ~15pt interlude dots (rendered diameter is
        // `fontSize * 0.3 * interludeDotScale * 0.7`) and promote mid-song
        // interludes into the top focus slot.
        config.layout.interludeDotScale = 2.25
        // 背景行按自身首词时序排位（可位于主行之前），不恒排主行之后。
        config.layout.alwaysPostpositionsBackground = false
        config.motion.focusesInterludeSlot = true
        config.layout.focusAnchor = .top
        config.layout.focusPosition = 0.075
        // 1.x 默认 focusOffset 64pt 会把焦点行再上移；0.5.2 只有
        // alignPosition，归零以保持原焦点几何。
        config.layout.focusOffset = 0
        config.motion.springDuration = 0.50
        config.motion.springBounce = 0.34
        // Lower overall intensity slightly for `.plusLighter` additive blending
        // and recess non-focused rows to match Apple Music's depth hierarchy.
        config.appearance.contentOpacity = 0.88
        config.appearance.inactiveRowOpacity = 0.90
        // Give the progressive blur ladder enough duration to show
        // visible optical intermediate states on mobile.
        config.effects.blurTransition = 0.40
        #else
        config.typography.fontSize = settings.lyricsFontSize
        config.effects.blurTransition = profile?.focusBlurTransitionDuration ?? 0.12
        #endif
        let blurRadius = profile?.nonFocusedBlurRadius ?? settings.lyricsBlurIntensity
        let maxBlurRadius = profile?.maximumNonFocusedBlurRadius ?? (2 * settings.lyricsBlurIntensity)
        config.effects.blurRadius = blurRadius
        config.effects.maxBlurRadius = maxBlurRadius
        // 1.x 逐行模糊为 base + rowStep * 距离行数（钳制到 max）；
        // 取 step = max - base 复刻 0.5.2 的两档渐进（邻行 base、
        // 次行起达 max），并按距离模糊系数缩放。
        config.effects.blurRowStep = min(8, max(0, (maxBlurRadius - blurRadius) * settings.lyricsDistanceBlurScale))
        config.effects.inactiveRowScale = profile?.deselectedScale
            ?? min(1, max(0.8, 1 / max(1, settings.lyricsCurrentLineScale)))
        config.effects.wordFadeWidth = settings.lyricsHighlightGradientWidth
        config.effects.groupsEmphasisByWord = settings.lyricsLongSyllableDetectionMode == .word
        config.effects.glowExposure = min(6, max(0, settings.lyricsGlowIntensity * 5))
        // 宿主已在 NowPlayingLyricsPage 套了 viewportMask 羽化，
        // 关闭 1.x 内置上下边缘羽化避免双重裁淡。
        config.effects.topEdgeFadeFraction = 0
        config.effects.bottomEdgeFadeFraction = 0
        config.content.showsTranslation = settings.lyricsTranslationEnabled
        config.content.showsRomanization = settings.lyricsRomanizationEnabled
        config.content.preferredTranslationLanguage = "zh-Hans"
        config.effects.forcesLineTiming = !settings.lyricsWordByWord
        config.motion.isSpringEnabled = !reduceMotion
        config.effects.isInactiveRowScaleEnabled = !reduceMotion
        config.effects.isBlurEnabled = allowsBlur && !reduceMotion && blurRadius > 0
        config.effects.isGlowEnabled = settings.lyricsGlowEnabled && !reduceMotion
        #if os(iOS)
        config.typography.secondaryFontSize = (config.typography.fontSize ?? 30) * min(settings.lyricsTranslationFontScale * 0.89, 0.58)
        #else
        config.typography.secondaryFontSize = (config.typography.fontSize ?? 30) * settings.lyricsTranslationFontScale
        #endif
        // 手动浏览后恢复跟随的等待与 Cyanic 歌词设置同口径；
        // 长尾奏自动退场为 1.x 新增行为，保持 0.5.2 的末行停留。
        config.behavior.interaction.browseResumeDelay = settings.lyricsAutoFollow ? settings.lyricsFollowDelay : nil
        config.behavior.outro.autoHide = false
        // fps120 走设备原生 ProMotion（1.x fpsCap 0 = 跟随原生刷新率）。
        config.performance.fpsCap = settings.lyricsRefreshRate == .fps120 ? 0 : settings.lyricsRefreshRate.rawValue
        var palette = LyricsPalette()
        palette.mainActive = ink(1)
        #if os(iOS)
        palette.mainInactive = ink(0.26)
        palette.lineTimingInactive = ink(0.26)
        palette.secondary = ink(0.26)
        #else
        palette.mainInactive = ink(0.58)
        palette.lineTimingInactive = ink(0.58)
        palette.secondary = ink(settings.lyricsTranslationOpacity)
        #endif
        palette.lineTimingSecondary = ink(0.56)
        palette.backgroundActive = ink(0.86)
        palette.backgroundInactive = ink(0.55)
        palette.backgroundKaraoke = ink(0.9)
        palette.emphasisGlow = ink(1)
        config.appearance.palette = palette
        if view.configuration != config { view.configuration = config }
        // The renderer interpolates between the player's published clock samples.
        _ = player.progress
        let changed = !state.hasSameLines(as: lines)
        if changed { state.hasWordTiming = lines.contains(where: \.isSyllableSynced) }
        let advance = settings.effectiveLyricsAdvanceTime(hasSyllableSyncedLyrics: state.hasWordTiming)
        state.advance = advance
        state.reduceMotion = reduceMotion
        state.player = player
        #if os(iOS)
        state.hideThreshold = CGFloat(settings.appleMusicLyricsScrollHideThreshold)
        state.isInterfaceHidden = isInterfaceHidden
        state.onInterfaceVisibilityChange = onInterfaceVisibilityChange
        state.onShareLyric = onShareLyric
        let wantsUserScroll = onInterfaceVisibilityChange != nil
        if wantsUserScroll != state.hasUserScrollHandler {
            state.hasUserScrollHandler = wantsUserScroll
            view.onUserScroll = wantsUserScroll ? { [weak state] event in
                guard let state, let onVisibilityChange = state.onInterfaceVisibilityChange else { return }
                switch event.phase {
                case .began:
                    state.scrollTracker.begin(isInterfaceVisible: !state.isInterfaceHidden)
                case .changed:
                    if let shows = state.scrollTracker.update(
                        offsetDelta: CGFloat(event.delta),
                        hideThreshold: state.hideThreshold
                    ) {
                        onVisibilityChange(shows)
                    }
                case .ended:
                    state.scrollTracker.end()
                }
            } : nil
        }
        let wantsLongPress = settings.lyricsLongPressToShare && onShareLyric != nil
        if wantsLongPress != state.hasLongPressHandler {
            state.hasLongPressHandler = wantsLongPress
            view.onLongPress = wantsLongPress ? { [weak state] event in
                // 1.x 预处理会重排行序，groupIndex 不可直接索引原数组；
                // 用文档构建时写入的 sourceID（Cyanic 行下标）映射回原行。
                guard let state, let sourceID = event.sourceID,
                      let index = Int(sourceID), state.lines.indices.contains(index) else { return }
                let line = state.lines[index]
                guard line.text.count <= LyricsSelectionManager.defaultCharacterLimit else { return }
                state.onShareLyric?(line)
            } : nil
        }
        #endif
        let wantsSeek = settings.lyricsTapToSeek
        if wantsSeek != state.hasLineTapHandler {
            state.hasLineTapHandler = wantsSeek
            view.onLineTap = wantsSeek ? { [weak view, weak state] event in
                guard let state, let player = state.player else { return }
                // 控件收起状态下点按只恢复控件，不 seek。
                if state.isInterfaceHidden {
                    state.onInterfaceVisibilityChange?(true)
                    return
                }
                // Capture playing intent before `player.seek(to:)` transitions the
                // engine into `.loading` (which transiently flips `isPlaying` false).
                let wasPlaying = player.isPlaying || player.isLoading
                // seekTime 为源媒体时间（seekOffset 为 0，宿主自理提前量）。
                player.seek(to: event.seekTime)
                state.lyricTapRevision = player.seekRevision
                state.seekRevision = player.seekRevision
                let targetTime = max(0, event.seekTime + state.advance)
                if let view {
                    _ = view.synchronize(
                        time: targetTime,
                        playing: wasPlaying,
                        seek: true,
                        motion: state.reduceMotion ? .immediate : .cascade
                    )
                    if !wasPlaying && !view.bounds.isEmpty {
                        view.render(at: CACurrentMediaTime())
                    }
                }
            } : nil
        }
        let time = max(0, player.estimatedProgress() + advance)
        // Keep the lyric surface in playing presentation during the brief
        // `.loading` seek buffer after tapping a lyric so rows do not briefly
        // unscale/expand and snap back.
        let playing = player.isPlaying || (player.isLoading && state.lyricTapRevision == player.seekRevision)
        let duration = Double(player.currentSong?.durationMS ?? 0) / 1000
        if changed {
            state.lines = lines
            state.duration = duration
            view.install(document: LyricsDocument(lines: lines, duration: duration),
                         mediaDuration: duration > 0 ? duration : nil, time: time, playing: playing)
            if !playing && !view.bounds.isEmpty {
                _ = view.synchronize(time: time, playing: false, seek: true, motion: .immediate)
                view.render(at: CACurrentMediaTime())
            }
        } else {
            if state.duration != duration {
                // 1.x 可单独补总时长，不重装文档、不重置滚动位置。
                state.duration = duration
                view.setMediaDuration(duration > 0 ? duration : nil)
            }
            let seek = becameVisible || state.seekRevision != player.seekRevision
            let lyricTap = !becameVisible && seek && state.lyricTapRevision == player.seekRevision
            _ = view.synchronize(time: time, playing: playing, seek: seek, motion: lyricTap && !reduceMotion ? .cascade : .immediate)
            if seek && !playing && !view.bounds.isEmpty {
                view.render(at: CACurrentMediaTime())
            }
        }
        state.seekRevision = player.seekRevision
    }
}

#if os(iOS)
extension MelismaLyricsSurface: UIViewRepresentable {
    func makeUIView(context: Context) -> LyricsView { LyricsView(frame: .zero) }
    func updateUIView(_ view: LyricsView, context: Context) { update(view, state: context.coordinator) }
    static func dismantleUIView(_ view: LyricsView, coordinator: Coordinator) { view.releaseRenderingResources() }
}
#else
extension MelismaLyricsSurface: NSViewRepresentable {
    func makeNSView(context: Context) -> LyricsView { LyricsView(frame: .zero) }
    func updateNSView(_ view: LyricsView, context: Context) { update(view, state: context.coordinator) }
    static func dismantleNSView(_ view: LyricsView, coordinator: Coordinator) { view.releaseRenderingResources() }
}
#endif

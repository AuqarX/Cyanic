import SwiftUI

/// Standard lyrics style: centered line-by-line scrolling with the
/// current line emphasized, optional word-by-word coloring on the
/// current line, and translation / romanization annotations governed
/// by the shared lyrics settings.
struct StandardLyricsView: View {
    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
    @Environment(PlayerStore.self) private var player
    @Environment(LyricsStore.self) private var lyricsStore
    @Environment(AppSettings.self) private var settings

    let lyrics: [LyricLine]
    let errorMessage: String?
    let highlightedLyricID: LyricLine.ID?
    let onToggleInterface: (() -> Void)?
    let bottomOverlayHeight: CGFloat
    let onInitialFocusPrepared: (() -> Void)?
    /// 播放页控件收起状态：为真时点按只恢复控件、不 seek。
    var isInterfaceHidden = false

    @State private var scrolledLineID: LyricLine.ID?
    /// 滚动活动节流（F4-07）：与 Apple Music / Melisma
    /// 两路共用同一追踪器口径，浏览期间节流重置播放
    /// 页控件收起计时。
    @State private var activityTracker = LyricsScrollInterfaceVisibilityTracker()
    @State private var isUserBrowsing = false
    @State private var isAutoScrolling = false
    @State private var autoScrollGeneration = 0
    @State private var resumeFollowTask: Task<Void, Never>?

    init(
        lyrics: [LyricLine],
        errorMessage: String?,
        highlightedLyricID: LyricLine.ID?,
        onToggleInterface: (() -> Void)?,
        bottomOverlayHeight: CGFloat,
        onInitialFocusPrepared: (() -> Void)?,
        isInterfaceHidden: Bool = false
    ) {
        self.lyrics = lyrics
        self.errorMessage = errorMessage
        self.highlightedLyricID = highlightedLyricID
        self.onToggleInterface = onToggleInterface
        self.bottomOverlayHeight = bottomOverlayHeight
        self.onInitialFocusPrepared = onInitialFocusPrepared
        self.isInterfaceHidden = isInterfaceHidden
        _scrolledLineID = State(initialValue: highlightedLyricID)
    }

    var body: some View {
        Group {
            if lyrics.isEmpty {
                emptyState
            } else {
                scrollingLyrics
            }
        }
        .onAppear { onInitialFocusPrepared?() }
    }

    @ViewBuilder
    private var emptyState: some View {
        if lyricsStore.isLoading {
            ProgressView("ui.lyrics.loading")
                .tint(.primary)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(.rect)
                .onTapGesture { onToggleInterface?() }
        } else {
            Text(verbatim: errorMessage ?? L10n.string("ui.lyrics.empty"))
                .font(AppFont.font(.title3, weight: .semibold))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(.rect)
                .onTapGesture { onToggleInterface?() }
        }
    }

    private var scrollingLyrics: some View {
        GeometryReader { geometry in
            let viewportHeight = max(geometry.size.height, 1)
            let edgePadding = viewportHeight * 0.42
            let advanceTime = settings.effectiveLyricsAdvanceTime(for: lyrics)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: CGFloat(settings.lyricsLineSpacing)) {
                        Color.clear
                            .frame(height: edgePadding)

                        ForEach(lyrics) { line in
                            lyricRow(line, advanceTime: advanceTime)
                                .id(line.id)
                        }

                        Color.clear
                            .frame(height: edgePadding + bottomOverlayHeight)
                    }
                    .padding(.horizontal, 24)
                }
                .scrollPosition(id: $scrolledLineID, anchor: .center)
                .onScrollGeometryChange(
                    for: CGFloat.self,
                    of: { geometry in geometry.contentOffset.y }
                ) { _, _ in
                    // F4-07：手动浏览期间节流喂控件计时，
                    // 向下浏览不被 4 秒计时收起打断；控件
                    // 已收起时不喂（点按恢复为既有口径）。
                    guard isUserBrowsing, !isInterfaceHidden,
                          activityTracker.noteScrollActivity() else {
                        return
                    }
                    onToggleInterface?()
                }
                .onScrollPhaseChange { _, newPhase in
                    handleScrollPhase(newPhase, proxy: proxy)
                }
                .onChange(of: highlightedLyricID) { _, newID in
                    guard !isUserBrowsing else { return }
                    autoScroll(to: newID, animated: true, proxy: proxy)
                }
                .onAppear {
                    autoScroll(to: highlightedLyricID, animated: false, proxy: proxy)
                }
            }
        }
    }

    // MARK: - Scroll following

    private func handleScrollPhase(
        _ phase: ScrollPhase,
        proxy: ScrollViewProxy
    ) {
        // Our own animated scrollTo must not be mistaken for browsing.
        guard !isAutoScrolling else { return }
        switch phase {
        case .tracking, .interacting, .decelerating:
            if !isUserBrowsing {
                activityTracker.begin(
                    isInterfaceVisible: !isInterfaceHidden
                )
                // F4-07：手指落下即重置收起计时，后续位移
                // 由 onScrollGeometryChange 节流续喂。
                if !isInterfaceHidden {
                    onToggleInterface?()
                }
            }
            isUserBrowsing = true
            resumeFollowTask?.cancel()
            resumeFollowTask = nil
        case .idle:
            activityTracker.end()
            guard isUserBrowsing else { return }
            scheduleResumeFollow(proxy: proxy)
        case .animating:
            break
        @unknown default:
            break
        }
    }

    private func scheduleResumeFollow(proxy: ScrollViewProxy) {
        resumeFollowTask?.cancel()
        resumeFollowTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(3.5))
            guard !Task.isCancelled else { return }
            isUserBrowsing = false
            autoScroll(to: highlightedLyricID, animated: true, proxy: proxy)
        }
    }

    private func autoScroll(
        to id: LyricLine.ID?,
        animated: Bool,
        proxy: ScrollViewProxy
    ) {
        guard let id else { return }
        autoScrollGeneration += 1
        let generation = autoScrollGeneration
        isAutoScrolling = true
        if animated, !accessibilityReduceMotion {
            withAnimation(.smooth(duration: 0.45)) {
                proxy.scrollTo(id, anchor: .center)
            }
        } else {
            proxy.scrollTo(id, anchor: .center)
        }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(600))
            guard generation == autoScrollGeneration else { return }
            isAutoScrolling = false
        }
    }

    // MARK: - Rows

    private func isCurrent(_ line: LyricLine) -> Bool {
        line.id == highlightedLyricID
    }

    private var baseFontSize: CGFloat {
        min(max(CGFloat(settings.lyricsFontSize), 14), 44)
    }

    private var currentFontSize: CGFloat {
        let scaled = baseFontSize * CGFloat(settings.lyricsCurrentLineScale)
        return min(max(scaled, baseFontSize), 56)
    }

    private func annotationFontSize(scale: Double) -> CGFloat {
        min(max(baseFontSize * CGFloat(scale), 11), baseFontSize)
    }

    private func alignment(for line: LyricLine) -> SynchronizedLyricTextAlignment {
        guard settings.lyricsDuetLayoutEnabled, let agent = line.agent else {
            return .center
        }
        return agent.alignment == .flipped ? .trailing : .leading
    }

    private func showsTranslation(for line: LyricLine) -> Bool {
        guard settings.lyricsTranslationEnabled, line.hasTranslation else {
            return false
        }
        switch settings.lyricsTranslationDisplayMode {
        case .focusedLine: return isCurrent(line)
        case .allLines: return true
        }
    }

    private func showsRomanization(for line: LyricLine) -> Bool {
        guard settings.lyricsRomanizationEnabled, line.hasRomanization else {
            return false
        }
        switch settings.lyricsRomanizationDisplayMode {
        case .focusedLine: return isCurrent(line)
        case .allLines: return true
        }
    }

    private func lyricRow(_ line: LyricLine, advanceTime: TimeInterval) -> some View {
        let current = isCurrent(line)
        return StandardLyricRowView(
            line: line,
            isCurrent: current,
            baseFontSize: baseFontSize,
            currentFontSize: currentFontSize,
            alignment: alignment(for: line),
            showsTranslation: showsTranslation(for: line),
            showsRomanization: showsRomanization(for: line),
            translationFontSize: annotationFontSize(scale: settings.lyricsTranslationFontScale),
            romanizationFontSize: annotationFontSize(scale: settings.lyricsRomanizationFontScale),
            translationOpacity: settings.lyricsTranslationOpacity,
            romanizationOpacity: settings.lyricsRomanizationOpacity,
            wordByWordEnabled: settings.lyricsWordByWord,
            tapToSeekEnabled: settings.lyricsTapToSeek,
            includeTranslationInAccessibility: settings.lyricsTranslationEnabled,
            includeRomanizationInAccessibility: settings.lyricsRomanizationEnabled,
            // Only the current row consumes the advance time; passing 0
            // to the rest keeps their Equatable snapshot stable.
            advanceTime: current ? advanceTime : 0,
            onTap: { handleTap(on: line) }
        )
        .equatable()
    }

    private func handleTap(on line: LyricLine) {
        // 控件收起状态下点按只恢复控件，不 seek。
        guard !isInterfaceHidden else {
            onToggleInterface?()
            return
        }
        guard settings.lyricsTapToSeek else {
            onToggleInterface?()
            return
        }
        let target = max(
            line.time - settings.effectiveLyricsAdvanceTime(for: lyrics),
            0
        )
        player.seek(to: target)
    }
}

/// One standard-style lyric row. Equatable on value inputs so scroll
/// ticks and focus changes only re-render rows whose presentation
/// actually changed; the word-by-word TimelineView lives only on the
/// current row and non-current rows stay fully static.
private struct StandardLyricRowView: View, Equatable {
    var fontVersion: Int = AppFont.version
    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
    @Environment(\.effectiveLyricsRefreshRate) private var effectiveLyricsRefreshRate
    @Environment(\.scenePhase) private var scenePhase
    @Environment(PlayerStore.self) private var player

    let line: LyricLine
    let isCurrent: Bool
    let baseFontSize: CGFloat
    let currentFontSize: CGFloat
    let alignment: SynchronizedLyricTextAlignment
    let showsTranslation: Bool
    let showsRomanization: Bool
    let translationFontSize: CGFloat
    let romanizationFontSize: CGFloat
    let translationOpacity: Double
    let romanizationOpacity: Double
    let wordByWordEnabled: Bool
    let tapToSeekEnabled: Bool
    let includeTranslationInAccessibility: Bool
    let includeRomanizationInAccessibility: Bool
    let advanceTime: TimeInterval
    let onTap: () -> Void

    static func == (lhs: StandardLyricRowView, rhs: StandardLyricRowView) -> Bool {
        lhs.fontVersion == rhs.fontVersion
            && lhs.line == rhs.line
            && lhs.isCurrent == rhs.isCurrent
            && lhs.baseFontSize == rhs.baseFontSize
            && lhs.currentFontSize == rhs.currentFontSize
            && lhs.alignment == rhs.alignment
            && lhs.showsTranslation == rhs.showsTranslation
            && lhs.showsRomanization == rhs.showsRomanization
            && lhs.translationFontSize == rhs.translationFontSize
            && lhs.romanizationFontSize == rhs.romanizationFontSize
            && lhs.translationOpacity == rhs.translationOpacity
            && lhs.romanizationOpacity == rhs.romanizationOpacity
            && lhs.wordByWordEnabled == rhs.wordByWordEnabled
            && lhs.tapToSeekEnabled == rhs.tapToSeekEnabled
            && lhs.includeTranslationInAccessibility == rhs.includeTranslationInAccessibility
            && lhs.includeRomanizationInAccessibility == rhs.includeRomanizationInAccessibility
            && lhs.advanceTime == rhs.advanceTime
    }

    /// Colored-text variants keyed by played-syllable count. The played
    /// set only grows with playback time, so an equal count always
    /// means the same set and the same colors; frames between syllable
    /// boundaries reuse the cached AttributedString instead of
    /// rebuilding it at display rate.
    private final class WordByWordCache {
        var line: LyricLine?
        var variants: [Int: AttributedString] = [:]
    }

    @State private var wordCache = WordByWordCache()

    var body: some View {
        VStack(alignment: alignment.horizontalAlignment, spacing: 4) {
            if showsRomanization, let romanization = line.romanization {
                Text(verbatim: romanization)
                    .font(AppFont.font(size: romanizationFontSize))
                    .foregroundStyle(.secondary)
                    .opacity(romanizationOpacity)
                    .multilineTextAlignment(alignment.textAlignment)
                    .fixedSize(horizontal: false, vertical: true)
            }

            primaryText
                .multilineTextAlignment(alignment.textAlignment)
                .fixedSize(horizontal: false, vertical: true)

            if showsTranslation, let translation = line.translation {
                Text(verbatim: translation)
                    .font(AppFont.font(size: translationFontSize))
                    .foregroundStyle(.secondary)
                    .opacity(translationOpacity)
                    .multilineTextAlignment(alignment.textAlignment)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: alignment.frameAlignment)
        .contentShape(.rect)
        .onTapGesture { onTap() }
        .animation(
            accessibilityReduceMotion ? nil : .smooth(duration: 0.3),
            value: isCurrent
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            line.accessibilityText(
                includingTranslation: includeTranslationInAccessibility,
                includingRomanization: includeRomanizationInAccessibility
            )
        )
        .accessibilityAddTraits(tapToSeekEnabled ? .isButton : [])
        .accessibilityAction { onTap() }
    }

    @ViewBuilder
    private var primaryText: some View {
        if isCurrent, line.isSyllableSynced, wordByWordEnabled {
            TimelineView(
                .animation(
                    minimumInterval: effectiveLyricsRefreshRate.timelineMinimumInterval,
                    paused: !player.isPlaying || scenePhase != .active
                )
            ) { timeline in
                let playbackTime = player.estimatedProgress(at: timeline.date)
                    + advanceTime
                Text(wordByWordText(at: playbackTime))
                    .font(AppFont.font(size: currentFontSize, weight: .semibold))
            }
        } else {
            Text(verbatim: line.text)
                .font(
                    AppFont.font(
                        size: isCurrent ? currentFontSize : baseFontSize,
                        weight: isCurrent ? .semibold : .regular
                    )
                )
                .foregroundStyle(isCurrent ? Color.primary : Color.secondary)
        }
    }

    private func wordByWordText(at playbackTime: TimeInterval) -> AttributedString {
        if wordCache.line != line {
            wordCache.line = line
            wordCache.variants.removeAll()
        }
        let playedCount = line.syllables.reduce(0) {
            $0 + (playbackTime >= $1.startTime ? 1 : 0)
        }
        if let cached = wordCache.variants[playedCount] {
            return cached
        }
        var result = AttributedString()
        for syllable in line.syllables {
            var part = AttributedString(syllable.text)
            part.foregroundColor = playbackTime >= syllable.startTime
                ? Color.primary
                : Color.secondary
            result += part
        }
        if result.characters.isEmpty {
            var fallback = AttributedString(line.text)
            fallback.foregroundColor = Color.primary
            result = fallback
        }
        wordCache.variants[playedCount] = result
        return result
    }
}

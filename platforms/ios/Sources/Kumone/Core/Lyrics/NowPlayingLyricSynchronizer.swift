import SwiftUI

struct NowPlayingLyricSynchronizer: View {
    @Environment(PlayerStore.self) private var player
    @Environment(AppSettings.self) private var settings
    @Environment(\.scenePhase) private var scenePhase

    let lyrics: [LyricLine]
    @Binding var highlightedLyricID: LyricLine.ID?

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .onChange(of: player.progress, initial: true) {
                // In-player highlight only: behind the lock screen
                // the system surfaces run on PlayerService's own
                // transition sampler, so this view does no work
                // in the background at all.
                guard scenePhase == .active else { return }
                synchronizeImmediately()
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { synchronizeImmediately() }
            }
            .task(id: synchronizationTrigger) {
                await synchronizeAtLyricTransitions()
            }
    }

    // PlayerStore and AppSettings are @MainActor; View helpers are
    // not isolated by default, so these members are too. Every call
    // site is inside `body` (onChange / .task), which is main-actor.
    @MainActor
    private var synchronizationTrigger: LyricSynchronizationTrigger {
        let advanceTime = settings.effectiveLyricsAdvanceTime(
            for: lyrics
        )
        return LyricSynchronizationTrigger(
            songID: player.currentSong?.id,
            seekRevision: player.seekRevision,
            isPlaying: player.isPlaying,
            isSceneActive: scenePhase == .active,
            advanceTime: advanceTime,
            lyricCount: lyrics.count,
            firstLyricID: lyrics.first?.id,
            lastLyricID: lyrics.last?.id
        )
    }

    @MainActor
    private func synchronizeImmediately() {
        let advanceTime = settings.effectiveLyricsAdvanceTime(
            for: lyrics
        )
        let position = LyricPlaybackTimeline.position(
            at: player.estimatedProgress() + advanceTime,
            in: lyrics
        )
        updateHighlightedLyric(to: position.highlightedLyricID)
    }

    @MainActor
    private func synchronizeAtLyricTransitions() async {
        // Background: the loop exits instead of waking at every
        // line transition for an invisible highlight. The
        // scenePhase change re-triggers the task (it is part of
        // the trigger below) and the foreground resyncs at once.
        guard scenePhase == .active else { return }
        let synchronizedLyrics = lyrics
        let advanceTime = settings.effectiveLyricsAdvanceTime(
            for: synchronizedLyrics
        )

        while !Task.isCancelled {
            let adjustedProgress = player.estimatedProgress() + advanceTime
            let position = LyricPlaybackTimeline.position(
                at: adjustedProgress,
                in: synchronizedLyrics
            )
            updateHighlightedLyric(to: position.highlightedLyricID)

            guard player.isPlaying,
                  let nextTransitionTime = position.nextTransitionTime else {
                return
            }

            let remainingTime = nextTransitionTime
                - (player.estimatedProgress() + advanceTime)
            guard remainingTime > 0 else {
                await Task.yield()
                continue
            }

            do {
                try await Task.sleep(for: .seconds(remainingTime))
            } catch {
                return
            }
        }
    }

    private func updateHighlightedLyric(to lyricID: LyricLine.ID?) {
        guard highlightedLyricID != lyricID else { return }
        highlightedLyricID = lyricID
    }
}

private struct LyricSynchronizationTrigger: Hashable {
    let songID: Int?
    let seekRevision: Int
    let isPlaying: Bool
    let isSceneActive: Bool
    let advanceTime: TimeInterval
    let lyricCount: Int
    let firstLyricID: LyricLine.ID?
    let lastLyricID: LyricLine.ID?
}

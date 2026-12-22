// SPDX-License-Identifier: GPL-3.0-only
// Adapted from youshen2/MeloX, commit a41ea0e1e1fa69fb543d827b853fe3aff5420951.
// Source: MeloX/Core/LiveActivity/LyricsLiveActivityController.swift
// Adapted for Echo Music system lyrics. See ThirdPartyNotices/MeloX.md.
#if os(iOS)
import ActivityKit
import Foundation
import OSLog

struct LyricsLiveActivitySnapshot: Equatable {
    let songID: Int
    let title: String
    let subtitle: String
    let compactText: String
    let compactScrollDistance: Double
    let nextLyric: String?
    let artworkURL: URL?
    let presentation: LyricsLiveActivityPresentation
    let isPlaying: Bool
    /// fix235：位置是否真在推进（出声中）。冷启动点播后
    /// 音源解析/续播 seek 落地前 isPlaying 已为 true 但
    /// 位置冻结在恢复点；此时环不得按墙钟外推，否则
    /// 解析耗时整段算进进度、环领先声音数秒，落地推送
    /// 又被签名去重吞掉（签名不含位置），直到下一歌词
    /// 行才跳回。contentState 以 isPlaying && isAdvancing
    /// 决定环是否自走。
    let isAdvancing: Bool
    let playbackPosition: TimeInterval
    /// When `playbackPosition` was sampled. A snapshot can be
    /// republished later (artwork arrival re-synchronizes the
    /// latest snapshot); the content state must advance the
    /// position by the elapsed wall time or the widget's progress
    /// interval jumps backwards by the snapshot's age.
    let capturedAt: Date
    let duration: TimeInterval
    let staleDate: Date?

    func contentState(
        artworkData: Data?
    ) -> LyricsLiveActivityAttributes.ContentState {
        let now = Date.now
        let effectivePosition = isPlaying && isAdvancing
            ? playbackPosition + max(0, now.timeIntervalSince(capturedAt))
            : playbackPosition
        let safeDuration = max(duration, 0)
        let safePosition = safeDuration > 0
            ? min(max(effectivePosition, 0), safeDuration)
            : max(effectivePosition, 0)
        let safeCompactText = limited(compactText)
        let safeCompactScrollDistance = min(
            max(compactScrollDistance, 0),
            LyricsLiveActivityCompactLayout
                .scrollDistanceToRevealEnd(
                    text: safeCompactText,
                    pointSize:
                        presentation.compactTextSize.pointSize
                )
        )
        return LyricsLiveActivityAttributes.ContentState(
            title: limited(title),
            subtitle: limited(subtitle),
            compactText: safeCompactText,
            compactScrollOffset:
                LyricsLiveActivityCompactLayout.characterOffset(
                    text: safeCompactText,
                    pointSize:
                        presentation.compactTextSize.pointSize,
                    travelDistance: safeCompactScrollDistance
                ),
            compactScrollDistance: safeCompactScrollDistance,
            nextLyric: nextLyric.map(limited),
            artworkData: artworkData,
            presentation: presentation,
            isPlaying: isPlaying && isAdvancing,
            playbackPosition: safePosition,
            duration: safeDuration,
            updatedAt: now
        )
    }

    private func limited(_ value: String) -> String {
        String(
            value.prefix(
                LyricsLiveActivityArtworkPolicy
                    .maximumTextCharacterCount
            )
        )
    }
}

// Echo seam: MeloX deduplicates publications in PlayerStore before calling
// synchronize(with:). The signature types are ported here so the update
// entry point can dedupe identically without referencing PlayerStore.
private enum LyricsLiveActivityPublication: Equatable {
    case inactive
    case content(LyricsLiveActivityPublicationSignature)
}

private struct LyricsLiveActivityPublicationSignature: Equatable {
    let songID: Int
    let currentLyricID: LyricLine.ID?
    let nextLyricID: LyricLine.ID?
    let isPlaying: Bool
    let isAdvancing: Bool
    let title: String
    let subtitle: String
    let compactText: String
    let compactScrollDistancePoints: Int
    let artworkURL: URL?
    let artworkDataFingerprint: Int?
    let preferences: LyricsLiveActivityPreferences
    let durationMilliseconds: Int

    /// Everything except the compact-scroll distance: two signatures
    /// that differ only in scroll travel describe the same visible
    /// content at a different scroll position.
    func isEqualIgnoringScrollDistance(
        _ other: LyricsLiveActivityPublicationSignature
    ) -> Bool {
        songID == other.songID
            && currentLyricID == other.currentLyricID
            && nextLyricID == other.nextLyricID
            && isPlaying == other.isPlaying
            && isAdvancing == other.isAdvancing
            && title == other.title
            && subtitle == other.subtitle
            && compactText == other.compactText
            && artworkURL == other.artworkURL
            && artworkDataFingerprint == other.artworkDataFingerprint
            && preferences == other.preferences
            && durationMilliseconds == other.durationMilliseconds
    }
}

@MainActor
final class LyricsLiveActivityController {
    private static let failedRequestRetryInterval: TimeInterval = 10
    private static let logger = Logger(
        subsystem: "xiaxia.Auqarx.cyanic",
        category: "LyricsLiveActivity"
    )

    private enum PendingCommand {
        case synchronize(LyricsLiveActivitySnapshot?)
    }

    private var currentActivity:
        Activity<LyricsLiveActivityAttributes>?
    private var pendingCommand: PendingCommand?
    private var isSynchronizing = false
    private var lastFailedRequestDate: Date?
    private var latestSnapshot: LyricsLiveActivitySnapshot?
    private var publishedPublication:
        LyricsLiveActivityPublication?
    private let artworkStore = LyricsLiveActivityArtworkStore()

    /// True only while the current line's compact text overflows its
    /// region and has not finished travelling. The widget animates
    /// between pushed scroll distances but cannot advance the scroll
    /// itself, so the caller heartbeats pushes only while this is set.
    private(set) var needsCompactScrollHeartbeat = false

    init() {
        currentActivity =
            Activity<LyricsLiveActivityAttributes>.activities.first
    }

    // MARK: - Public entry points

    /// Echo entry point. `progress` should be the same (advance-adjusted)
    /// playback time the caller used to resolve `highlightedID`; MeloX
    /// applied its lyric advance time inside PlayerStore before both the
    /// highlight lookup and the compact-scroll calculation.
    func update(
        song: Song?,
        lyrics: [LyricLine],
        highlightedID: LyricLine.ID?,
        isPlaying: Bool,
        isAdvancing: Bool = true,
        progress: TimeInterval,
        duration: TimeInterval,
        artworkData: Data?,
        settings: AppSettings
    ) {
        guard let song,
              settings.lyricsLiveActivityEnabled,
              isPlaying else {
            needsCompactScrollHeartbeat = false
            publish(.inactive, snapshot: nil)
            return
        }

        let currentLyricIndex = highlightedID.flatMap { lyricID in
            lyrics.firstIndex(where: { $0.id == lyricID })
        }
        let currentLyric = currentLyricIndex.map { lyrics[$0] }
        let nextLyric: LyricLine? = if let currentLyricIndex {
            lyrics.indices.contains(currentLyricIndex + 1)
                ? lyrics[currentLyricIndex + 1]
                : nil
        } else {
            lyrics.first
        }
        let preferences = LyricsLiveActivityPreferences(
            settings: settings
        )
        let displayText = LyricsLiveActivityFormatter.text(
            songTitle: song.name,
            songArtist: song.artistText,
            currentLyric: currentLyric?.text,
            preferences: preferences
        )
        let artworkURL = preferences.showsArtwork
            ? systemLyricsArtworkURL(from: song)
            : nil
        let compactScrollDistance =
            compactScrollDistance(
                text: displayText.compact,
                currentLyric: currentLyric,
                nextLyric: nextLyric,
                progress: progress,
                preferences: preferences
            )
        needsCompactScrollHeartbeat =
            preferences.scrollsCompactText
            && currentLyric != nil
            && LyricsLiveActivityCompactLayout.requiresScrolling(
                text: displayText.compact,
                pointSize: preferences.compactTextSize.pointSize
            )
            && compactScrollDistance
                < LyricsLiveActivityCompactLayout
                    .scrollDistanceToRevealEnd(
                        text: displayText.compact,
                        pointSize:
                            preferences.compactTextSize.pointSize
                    )
        let signature = LyricsLiveActivityPublicationSignature(
            songID: song.id,
            currentLyricID: currentLyric?.id,
            nextLyricID: preferences.showsNextLyric
                ? nextLyric?.id
                : nil,
            isPlaying: isPlaying,
            isAdvancing: isAdvancing,
            title: displayText.title,
            subtitle: displayText.subtitle,
            compactText: displayText.compact,
            compactScrollDistancePoints:
                Int(compactScrollDistance.rounded()),
            artworkURL: artworkURL,
            artworkDataFingerprint: artworkData.map {
                $0.count ^ $0.hashValue
            },
            preferences: preferences,
            durationMilliseconds: Int((duration * 1_000).rounded())
        )
        let snapshot = LyricsLiveActivitySnapshot(
            songID: song.id,
            title: displayText.title,
            subtitle: displayText.subtitle,
            compactText: displayText.compact,
            compactScrollDistance: compactScrollDistance,
            nextLyric: preferences.showsNextLyric
                ? nextLyric?.text
                : nil,
            artworkURL: artworkURL,
            presentation: preferences.presentation,
            isPlaying: isPlaying,
            isAdvancing: isAdvancing,
            playbackPosition: progress,
            capturedAt: .now,
            duration: duration,
            staleDate: nil
        )
        if preferences.showsArtwork {
            artworkStore.ingest(
                songID: song.id,
                artworkData: artworkData
            ) { [weak self] in
                guard let self,
                      let latestSnapshot = self.latestSnapshot,
                      latestSnapshot.songID == song.id else {
                    return
                }
                self.synchronize(with: latestSnapshot)
            }
        }
        publish(.content(signature), snapshot: snapshot)
    }

    func stop() {
        needsCompactScrollHeartbeat = false
        publish(.inactive, snapshot: nil)
    }

    // MARK: - Publication dedup (ported from MeloX PlayerStore)

    /// Minimum scroll travel (points) worth an ActivityKit update on
    /// its own. Smaller heartbeat steps accumulate against the last
    /// published distance until they cross this threshold.
    // fix222 §3.1-2：阈值 4→12pt。心跳已降到 4s，
    // 单步滚动距离变大，12pt 仍能在每步跨过阈值
    // 推送，静止/微动步则继续累积不推。
    private static let scrollPublishThresholdPoints = 12

    /// fix235：签名不含位置，锚点漂移（续播落地、seek
    /// 落点、缓冲停滞后恢复）会被去重吞掉，环停在旧
    /// 锚点外推。已发布快照投影位置与新快照位置差
    /// 超过半秒即强制发布重锚。
    private var lastPublishedSnapshot:
        LyricsLiveActivitySnapshot?

    private func anchorDrifted(
        to snapshot: LyricsLiveActivitySnapshot?
    ) -> Bool {
        guard let snapshot,
              let last = lastPublishedSnapshot,
              last.songID == snapshot.songID else {
            return false
        }
        let projected = last.isPlaying && last.isAdvancing
            ? last.playbackPosition
                + max(0, Date.now.timeIntervalSince(last.capturedAt))
            : last.playbackPosition
        return abs(snapshot.playbackPosition - projected) > 0.5
    }

    private func publish(
        _ publication: LyricsLiveActivityPublication,
        snapshot: LyricsLiveActivitySnapshot?
    ) {
        if case .content(let new) = publication,
           case .content(let published) = publishedPublication,
           new.isEqualIgnoringScrollDistance(published),
           abs(new.compactScrollDistancePoints
               - published.compactScrollDistancePoints)
               < Self.scrollPublishThresholdPoints,
           !anchorDrifted(to: snapshot) {
            return
        }
        guard publication != publishedPublication
            || anchorDrifted(to: snapshot) else {
            return
        }
        publishedPublication = publication
        lastPublishedSnapshot = snapshot
        synchronize(with: snapshot)
    }

    private func compactScrollDistance(
        text: String,
        currentLyric: LyricLine?,
        nextLyric: LyricLine?,
        progress: TimeInterval,
        preferences: LyricsLiveActivityPreferences
    ) -> Double {
        let pointSize = preferences.compactTextSize.pointSize
        guard preferences.scrollsCompactText,
              LyricsLiveActivityCompactLayout.requiresScrolling(
                text: text,
                pointSize: pointSize
              )
        else {
            return 0
        }

        guard let currentLyric else { return 0 }
        let startTime = currentLyric.time
        let elapsed = max(progress - startTime, 0)
        let scrollDistance =
            LyricsLiveActivityCompactLayout
                .scrollDistanceToRevealEnd(
                    text: text,
                    pointSize: pointSize
                )
        guard scrollDistance > 0 else { return 0 }

        let configuredPause = max(
            preferences.scrollPause,
            0
        )
        // Echo seam: MeloX takes the next transition from
        // LyricPlaybackTimeline (earliest of next line start and active
        // line end). With highlightedID supplied by the caller, the next
        // line start (or this line's authored end) is equivalent for the
        // single highlighted line.
        let lineEndTime = nextLyric?.time
            ?? currentLyric.duration.map {
                currentLyric.time + $0
            }
        let timing: (pause: TimeInterval, speed: Double) = {
            guard let lineEndTime else {
                return (
                    configuredPause,
                    max(preferences.scrollSpeed, 1)
                )
            }

            let lineDuration = max(
                lineEndTime - currentLyric.time,
                0.25
            )
            let pause = min(
                configuredPause,
                lineDuration * 0.2
            )
            // ActivityKit updates are delivered asynchronously. Keep the
            // completed tail visible long enough for the last page to arrive
            // before the lyric transition.
            let endingHold = min(
                1.25,
                lineDuration * 0.25
            )
            let availableTravelTime = max(
                lineDuration - pause - endingHold,
                0.25
            )
            let requiredSpeed =
                scrollDistance / availableTravelTime
            return (
                pause,
                max(
                    max(preferences.scrollSpeed, requiredSpeed),
                    1
                )
            )
        }()

        let travelDistance = min(
            max(elapsed - timing.pause, 0) * timing.speed,
            scrollDistance
        )
        return travelDistance.rounded()
    }

    // MARK: - Activity synchronization (MeloX original)

    func synchronize(with snapshot: LyricsLiveActivitySnapshot?) {
        latestSnapshot = snapshot
        pendingCommand = .synchronize(snapshot)
        guard !isSynchronizing else { return }

        isSynchronizing = true
        Task { @MainActor [weak self] in
            await self?.drainPendingCommands()
        }
    }

    private func drainPendingCommands() async {
        while let command = pendingCommand {
            pendingCommand = nil
            switch command {
            case .synchronize(let snapshot):
                await apply(snapshot)
            }
        }
        isSynchronizing = false
    }

    private func apply(
        _ snapshot: LyricsLiveActivitySnapshot?
    ) async {
        guard let snapshot else {
            await endAllActivities()
            return
        }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            Self.logger.notice(
                "Live Activities are disabled by system authorization"
            )
            return
        }

        let artworkData = snapshot.presentation.showsArtwork
            ? artworkStore.cachedData(
                songID: snapshot.songID,
                url: snapshot.artworkURL
            )
            : nil
        let content = ActivityContent(
            state: snapshot.contentState(
                artworkData: artworkData
            ),
            staleDate: snapshot.staleDate,
            relevanceScore: 100
        )
        let allActivities = Activity<
            LyricsLiveActivityAttributes
        >.activities
        let activities = allActivities.filter(isUsable)
        for obsoleteActivity in allActivities
        where !isUsable(obsoleteActivity) {
            await obsoleteActivity.end(
                nil,
                dismissalPolicy: .immediate
            )
        }

        if let activity = activities.first
            ?? usableCurrentActivity {
            currentActivity = activity
            lastFailedRequestDate = nil
            await activity.update(content)
            guard isUsable(activity) else {
                currentActivity = nil
                await requestActivity(
                    content: content,
                    snapshot: snapshot,
                    artworkData: artworkData
                )
                return
            }

            for duplicate in activities.dropFirst() {
                await duplicate.end(
                    nil,
                    dismissalPolicy: .immediate
                )
            }
            prepareArtworkIfNeeded(
                for: snapshot,
                currentData: artworkData
            )
            return
        }

        currentActivity = nil
        await requestActivity(
            content: content,
            snapshot: snapshot,
            artworkData: artworkData
        )
    }

    private func requestActivity(
        content: ActivityContent<
            LyricsLiveActivityAttributes.ContentState
        >,
        snapshot: LyricsLiveActivitySnapshot,
        artworkData: Data?
    ) async {
        guard canAttemptActivityRequest() else { return }

        do {
            let activity = try Activity.request(
                attributes: LyricsLiveActivityAttributes(
                    sessionID: UUID(),
                    schemaVersion:
                        LyricsLiveActivityAttributes
                            .currentSchemaVersion
                ),
                content: content,
                pushType: nil,
                style: .standard
            )
            currentActivity = activity
            lastFailedRequestDate = nil
            Self.logger.notice(
                "Started Live Activity \(activity.id, privacy: .public)"
            )
            prepareArtworkIfNeeded(
                for: snapshot,
                currentData: artworkData
            )
        } catch {
            currentActivity = nil
            lastFailedRequestDate = .now
            Self.logger.error(
                "Failed to start Live Activity: \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    private func prepareArtworkIfNeeded(
        for snapshot: LyricsLiveActivitySnapshot,
        currentData: Data?
    ) {
        guard snapshot.presentation.showsArtwork,
              currentData == nil,
              !artworkStore.hasIngestedData(
                songID: snapshot.songID
              ) else { return }
        artworkStore.prepare(
            songID: snapshot.songID,
            url: snapshot.artworkURL
        ) { [weak self] _ in
            guard let self,
                  let latestSnapshot = self.latestSnapshot,
                  latestSnapshot.songID == snapshot.songID,
                  latestSnapshot.artworkURL == snapshot.artworkURL
            else {
                return
            }
            self.synchronize(with: latestSnapshot)
        }
    }

    private func endAllActivities() async {
        let activities =
            Activity<LyricsLiveActivityAttributes>.activities
        for activity in activities {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
        currentActivity = nil
        lastFailedRequestDate = nil
        artworkStore.clear()
    }

    private func canAttemptActivityRequest(
        at date: Date = .now
    ) -> Bool {
        guard let lastFailedRequestDate else { return true }
        return date.timeIntervalSince(lastFailedRequestDate)
            >= Self.failedRequestRetryInterval
    }

    private var usableCurrentActivity:
        Activity<LyricsLiveActivityAttributes>? {
        guard let currentActivity else { return nil }
        return isUsable(currentActivity)
            ? currentActivity
            : nil
    }

    private func isUsable(
        _ activity: Activity<LyricsLiveActivityAttributes>
    ) -> Bool {
        guard activity.attributes.schemaVersion
                == LyricsLiveActivityAttributes
                    .currentSchemaVersion else {
            return false
        }
        switch activity.activityState {
        case .pending, .active, .stale:
            return true
        case .ended, .dismissed:
            return false
        @unknown default:
            return false
        }
    }
}
#endif

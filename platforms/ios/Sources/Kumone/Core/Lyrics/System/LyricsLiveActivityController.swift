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
    // fix241-C ⑥：封面指纹缓存（count + 缓冲地址，
    // 并持有 Data 本身防地址复用误判：缓存持有期
    // 间该地址不可能被另一份数据占用，同址必同
    // 缓冲）。update 每歌词行/心跳都对整份封面
    // Data 求 hashValue 是逐字节哈希；同一 Data
    // （COW 同缓冲）直接复用指纹，换图才重算。
    private var artworkFingerprintCache: (
        data: Data, address: Int, fingerprint: Int)?
    private var publishedPublication:
        LyricsLiveActivityPublication?
    // fix249-C ①：已真正送达 Activity 的封面指纹
    // （apply/request 成功时记录，end 时清零）。
    // 封面 ingest/prepare 完成回调重同步前与之比对：
    // 相同说明 Activity 已带这份封面，回调的
    // synchronize 只是重复 update，跳过；不同（首
    // 次落图、换图）才重同步，封面到达时序不变。
    private var publishedArtworkFingerprint: Int?
    // fix249-C ①：已送达封面的缓冲身份（持有
    // Data 防地址复用）。apply 每行都记录指纹，
    // 同缓冲直接沿用已记录值，不逐行重哈希、亦
    // 不冲掉 artworkFingerprintCache 的原始封面
    // 指纹（两份 Data 交替入缓存会逐行双哈希）。
    private var publishedArtworkIdentity: (
        data: Data, address: Int)?
    /// fix249-C ①：是否已发布 inactive。调用方在
    /// LA 未启用且已 inactive 时跳过 update 调用；
    /// 首次（nil）仍须调用以结束残留活动。
    var hasPublishedInactive: Bool {
        publishedPublication == .inactive
    }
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
                artworkFingerprint(for: $0)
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
        // fix241-C ⑥：ingest 移到去重之后——签名未变
        // 的 update（心跳/重复采样）不再触碰封面
        // ingest；封面真变化时指纹进签名、publish
        // 必放行，ingest 随之执行不丢图。publish 先
        // 行也保证 latestSnapshot 已更新，ingest
        // 完成回调重同步的是本份快照。
        let didPublish = publish(
            .content(signature), snapshot: snapshot)
        if didPublish, preferences.showsArtwork {
            artworkStore.ingest(
                songID: song.id,
                artworkData: artworkData
            ) { [weak self] in
                guard let self,
                      let latestSnapshot = self.latestSnapshot,
                      latestSnapshot.songID == song.id,
                      !self.artworkAlreadyPublished(
                          for: latestSnapshot) else {
                    return
                }
                self.synchronize(with: latestSnapshot)
            }
        }
    }

    private func artworkFingerprint(for data: Data) -> Int {
        let address = data.withUnsafeBytes { buffer in
            buffer.baseAddress.map { Int(bitPattern: $0) } ?? 0
        }
        if let cache = artworkFingerprintCache,
           cache.data.count == data.count,
           cache.address == address, address != 0 {
            return cache.fingerprint
        }
        let fingerprint = data.count ^ data.hashValue
        artworkFingerprintCache = (
            data: data,
            address: address,
            fingerprint: fingerprint)
        return fingerprint
    }

    /// fix249-C ①：当前缓存封面（apply 将发送的
    /// 那份）指纹是否已送达 Activity。无封面时
    /// 两边同为 nil 亦算已发布——重同步不会带入
    /// 新图，只会重复 update。
    private func artworkAlreadyPublished(
        for snapshot: LyricsLiveActivitySnapshot
    ) -> Bool {
        let cached = snapshot.presentation.showsArtwork
            ? artworkStore.cachedData(
                songID: snapshot.songID,
                url: snapshot.artworkURL)
            : nil
        guard let cached else {
            return publishedArtworkFingerprint == nil
        }
        if let identity = publishedArtworkIdentity,
           identity.data.count == cached.count,
           identity.address == Self.bufferAddress(of: cached),
           identity.address != 0 {
            return true
        }
        return artworkFingerprint(for: cached)
            == publishedArtworkFingerprint
    }

    /// fix249-C ①：记录已送达 Activity 的封面
    /// （apply/request 成功时调用）。同缓冲沿用
    /// 已记录指纹零哈希；换缓冲才算一次。
    private func recordPublishedArtwork(_ data: Data?) {
        guard let data else {
            publishedArtworkFingerprint = nil
            publishedArtworkIdentity = nil
            return
        }
        let address = Self.bufferAddress(of: data)
        if let identity = publishedArtworkIdentity,
           identity.data.count == data.count,
           identity.address == address, address != 0 {
            return
        }
        publishedArtworkFingerprint =
            artworkFingerprint(for: data)
        publishedArtworkIdentity = (data: data, address: address)
    }

    private static func bufferAddress(of data: Data) -> Int {
        data.withUnsafeBytes { buffer in
            buffer.baseAddress.map { Int(bitPattern: $0) } ?? 0
        }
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
    // fix241-C ⑥：上次漂移强制发布时刻。缓冲停滞
    // 时投影差单调增大，旧逻辑每次 update 都绕过
    // 去重强制推；封顶为最小间隔（normal/fair
    // 4 秒，受限档逐级加宽，见 PowerConstraintPolicy
    // 分档表），停滞期至多按间隔重锚。行变化等
    // 签名变化发布不受封顶影响。
    private var lastDriftForcedPublishDate = Date.distantPast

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

    @discardableResult
    private func publish(
        _ publication: LyricsLiveActivityPublication,
        snapshot: LyricsLiveActivitySnapshot?
    ) -> Bool {
        let drifted = anchorDrifted(to: snapshot)
        let driftInterval = PowerConstraintPolicy.tierNow
            .liveActivityDriftMinInterval
        let driftAllowed = drifted
            && Date.now.timeIntervalSince(
                lastDriftForcedPublishDate) >= driftInterval
        if case .content(let new) = publication,
           case .content(let published) = publishedPublication,
           new.isEqualIgnoringScrollDistance(published),
           abs(new.compactScrollDistancePoints
               - published.compactScrollDistancePoints)
               < Self.scrollPublishThresholdPoints,
           !driftAllowed {
            return false
        }
        guard publication != publishedPublication
            || driftAllowed else {
            return false
        }
        // 本次发布已按新锚点重锚（无论签名变化还是
        // 漂移强制），漂移封顶计时从此刻起算，停滞
        // 期下一次强制推不早于最小间隔。
        if drifted {
            lastDriftForcedPublishDate = .now
        }
        publishedPublication = publication
        lastPublishedSnapshot = snapshot
        synchronize(with: snapshot)
        return true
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

            // fix249-C ①：update 已送达，记录封面
            // 指纹供完成回调去重比对。
            recordPublishedArtwork(artworkData)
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
            // fix249-C ①：request 已送达，记录封面
            // 指纹供完成回调去重比对。
            recordPublishedArtwork(artworkData)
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
                  latestSnapshot.artworkURL == snapshot.artworkURL,
                  !self.artworkAlreadyPublished(
                      for: latestSnapshot)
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
        // fix249-C ①：活动已结束，封面指纹清零，
        // 下次落图回调不得误判已发布。
        publishedArtworkFingerprint = nil
        publishedArtworkIdentity = nil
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

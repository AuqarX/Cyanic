import AVFoundation
import Combine
import Foundation
#if os(iOS)
import UIKit
#endif

enum RepeatMode: String, CaseIterable {
    case off, all, one

    var next: RepeatMode {
        switch self {
        case .off: return .all
        case .all: return .one
        case .one: return .off
        }
    }
}

/// User-facing playback modes. The two shuffle variants are kept separate so
/// users can choose either a one-pass random order or a random order that
/// loops when the queue is exhausted.
enum PlaybackMode: String, CaseIterable, Identifiable {
    case sequential
    case repeatAll
    case repeatOne
    case shuffle
    case shuffleRepeat

    var id: Self { self }

    var title: String {
        switch self {
        case .sequential: return "顺序播放"
        case .repeatAll: return "列表循环"
        case .repeatOne: return "单曲循环"
        case .shuffle: return "随机播放"
        case .shuffleRepeat: return "随机循环"
        }
    }

    var icon: String {
        switch self {
        case .sequential: return "arrow.right"
        case .repeatAll: return "repeat"
        case .repeatOne: return "repeat.1"
        case .shuffle, .shuffleRepeat: return "shuffle"
        }
    }

    var shuffleEnabled: Bool { self == .shuffle || self == .shuffleRepeat }

    var repeatMode: RepeatMode {
        switch self {
        case .sequential, .shuffle: return .off
        case .repeatAll, .shuffleRepeat: return .all
        case .repeatOne: return .one
        }
    }

    var next: PlaybackMode {
        let all = Self.allCases
        return all[(all.firstIndex(of: self)! + 1) % all.count]
    }
}

/// Where the current queue came from — used for scrobbling and UI affordances.
enum PlaySource: Equatable {
    case playlist(Int)
    case album(Int)
    case artist(Int)
    case daily
    case cloud
    case none

    var sourceID: Int {
        switch self {
        case .playlist(let id), .album(let id), .artist(let id): return id
        default: return 0
        }
    }
}

/// Where playback started from — listed under "Recently Played" in the Dock
/// menu, where picking one reloads it and starts playing again.
///
/// This is deliberately separate from `PlaySource`: heartbeat mode plays out
/// of the liked-songs playlist for scrobbling purposes, but as a *place* it is
/// its own thing, and the recents page has no source at all.
struct PlayContext: Codable, Hashable {
    enum Kind: String, Codable {
        /// Reloaded by id.
        case playlist, album, artist
        /// Fixed per-account entry points, each reloaded from its own API.
        case daily, cloud, recents, heartbeat, fm
    }

    let kind: Kind
    /// Zero for the fixed entry points, which have no id of their own.
    let id: Int
    let name: String

    static func playlist(id: Int, name: String) -> PlayContext {
        .init(kind: .playlist, id: id, name: name)
    }

    static func album(id: Int, name: String) -> PlayContext {
        .init(kind: .album, id: id, name: name)
    }

    static func artist(id: Int, name: String) -> PlayContext {
        .init(kind: .artist, id: id, name: name)
    }

    static var daily: PlayContext { .init(kind: .daily, id: 0, name: String(localized: "每日推荐")) }
    static var cloud: PlayContext { .init(kind: .cloud, id: 0, name: String(localized: "音乐云盘")) }
    static var recents: PlayContext { .init(kind: .recents, id: 0, name: String(localized: "最近播放")) }
    static var heartbeat: PlayContext { .init(kind: .heartbeat, id: 0, name: String(localized: "心动模式")) }
    static var fm: PlayContext { .init(kind: .fm, id: 0, name: String(localized: "私人漫游")) }

    /// Identity is the place, not its current title — a renamed playlist is
    /// still the same entry in the recents list.
    static func == (lhs: PlayContext, rhs: PlayContext) -> Bool {
        lhs.kind == rhs.kind && lhs.id == rhs.id
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(kind)
        hasher.combine(id)
    }
}

enum RightPanel {
    case lyrics, queue
}

/// The playback engine: queue, shuffle/repeat, personal FM, URL resolution,
/// lyrics, scrobbling. Modeled on YesPlayMusic's Player class, backed by AVPlayer.
/// High-frequency playback position, isolated so per-tick updates only
/// re-render the scrubbers/lyrics that observe it — not every view holding
/// the PlayerService.
@MainActor
final class PlaybackClock: ObservableObject {
    @Published var progress: TimeInterval = 0
}

// The lyric synchronization engine is Coda's `LyricsCursor`
// (Core/Player/LyricsCursor.swift): PlayerService is its only sample
// feeder, and lyric views read focus from it instead of deriving the
// current line themselves.

@MainActor
final class PlayerService: ObservableObject {
    static let shared = PlayerService()

    // MARK: - Observable state

    @Published private(set) var queue: [Track] = []
    @Published private(set) var shuffledQueue: [Track] = []
    @Published private(set) var playNextList: [Track] = []
    @Published private(set) var currentIndex = -1
    @Published private(set) var currentTrack: Track? {
        didSet {
            guard currentTrack?.playbackKey != oldValue?.playbackKey else { return }
            lyricsTimingSteps = currentTrack.map {
                UserDefaults.standard.integer(forKey: "lyrics.timing.\($0.playbackKey)")
            } ?? 0
        }
    }
    /// Per-track lyric timing adjustment in tenths of a second (Coda
    /// semantics, persisted as `lyrics.timing.<playbackKey>`; Echo keys by
    /// playbackKey because numeric ids collide across catalogues).
    /// Positive values display lyrics earlier.
    @Published private(set) var lyricsTimingSteps = 0 {
        didSet {
            updateLyricsCursor(at: livePlaybackTime)
            lyricsCursor.seekRevision &+= 1
        }
    }
    /// Total lyric time offset fed to the cursor: the user's global
    /// `lyricsOffset` setting plus this track's per-track adjustment. The
    /// 0.2 s line lead is separate (`advanceTime`), so the two never stack.
    var lyricsTimeOffset: TimeInterval {
        SettingsManager.shared.lyricsOffset + Double(lyricsTimingSteps) / 10
    }

    func adjustLyricsTiming(by steps: Int) {
        setLyricsTiming(steps: lyricsTimingSteps + steps)
    }

    func setLyricsTiming(steps: Int) {
        guard let track = currentTrack else { return }
        lyricsTimingSteps = steps
        scheduleLyricsResync()
        let key = "lyrics.timing.\(track.playbackKey)"
        if steps == 0 { UserDefaults.standard.removeObject(forKey: key) }
        else { UserDefaults.standard.set(steps, forKey: key) }
    }
    @Published private(set) var source: PlaySource = .none
    @Published private(set) var isPlaying = false {
        didSet {
            guard oldValue != isPlaying else { return }
            updateListeningTime()
            if isPlaying, engine.currentItem != nil, let track = currentTrack {
                beginListeningStart(track: track)
            }
#if os(iOS)
            if !isPlaying, UIApplication.shared.applicationState == .background {
                settlePausedListeningSession()
            }
#endif
            publishWidgetSnapshot()
            updateLyricsCursor(at: livePlaybackTime)
        }
    }
    @Published private(set) var isBuffering = false {
        didSet { updateLyricsCursor(at: livePlaybackTime) }
    }
    @Published private(set) var duration: TimeInterval = 0
    /// True when the shown tier was checked against the audio file itself (not just the source's label).
    @Published private(set) var servedQualityMeasured = false
    @Published private(set) var servedQuality: String?
    /// The route that supplied the playable URL for the current track. This
    /// is intentionally separate from `servedQuality`: a third-party source
    /// can advertise a tier that the logged-in account does not own.
    @Published private(set) var servedSourceLabel: String?
    /// The resolved quality belongs to one concrete track. Keeping the key
    /// next to the label prevents a late resolver from making the next song
    /// appear to have the previous song's quality.
    @Published private(set) var servedQualityTrackKey: String?
    /// A selection made from the now-playing quality picker applies only to
    /// this playing track. The Settings value remains the default for the
    /// next track and is never overwritten by an in-player tap.
    @Published private(set) var trackQualityOverride: AudioQuality?
    @Published private(set) var unblockSource: String?
    @Published private(set) var isTrial = false
    let clock = PlaybackClock()
    let lyricsCursor = LyricsCursor()
    let sleepTimer = SleepTimer()
    /// Passthrough to the clock so existing `progress` reads/writes keep working.
    var progress: TimeInterval {
        get { clock.progress }
        set { clock.progress = newValue }
    }
    @Published var repeatMode: RepeatMode = .off {
        didSet { UserDefaults.standard.set(repeatMode.rawValue, forKey: "player.repeat") }
    }

    @Published private(set) var shuffleEnabled = false {
        didSet { UserDefaults.standard.set(shuffleEnabled, forKey: "player.shuffle") }
    }

    var playbackMode: PlaybackMode {
        if shuffleEnabled {
            return repeatMode == .all ? .shuffleRepeat : .shuffle
        }
        switch repeatMode {
        case .off: return .sequential
        case .all: return .repeatAll
        case .one: return .repeatOne
        }
    }
    @Published var volume: Float = 1 {
        didSet {
#if os(iOS)
            // iOS output volume is owned by the system. The visible control
            // is MPVolumeView; keep AVPlayer at unity gain so it cannot cap
            // the system volume behind the user's back.
            engine.volume = 1
#else
            engine.volume = volume
            UserDefaults.standard.set(volume, forKey: "player.volume")
#endif
        }
    }

    /// Playback speed is owned by the player so it is consistent across the
    /// full-screen player, mini-player, CarPlay and interruption resume.
    @Published var playbackRate: Float = 1 {
        didSet {
            let clamped = min(max(playbackRate, 0.5), 2.0)
            if clamped != playbackRate {
                playbackRate = clamped
                return
            }
            UserDefaults.standard.set(Double(playbackRate), forKey: "player.playbackRate")
            guard isPlaying else { return }
            engine.rate = playbackRate
            updateLyricsCursor(at: lyricsSeekTarget?.target ?? livePlaybackTime)
            NowPlayingManager.shared.updateElapsed(progress, rate: Double(playbackRate))
        }
    }

    @Published private(set) var isFMMode = false
    @Published private(set) var fmUpcoming: [Track] = []
    /// Where playback was most recently started from, newest first —
    /// surfaced as "Recently Played" in the Dock menu.
    @Published private(set) var recentContexts: [PlayContext] = []
    /// Songs actually started on this device, newest first. Separate from the
    /// NetEase play-count ranking and from `recentContexts`, which stores places.
    @Published private(set) var recentTracks: [Track] = []
    @Published private(set) var lyrics: ParsedLyrics? {
        didSet { updateLyricsCursor(at: livePlaybackTime) }
    }
    /// Manual lyrics-source selection: the requested mode the checkmark
    /// follows, the provider that actually supplied the displayed lyrics,
    /// and whether a source load is in flight. The default automatic mode
    /// keeps the sequential supply waterfall; a concrete source (picked
    /// now or remembered for this track) loads through
    /// AlternativeLyricsAPI instead.
    @Published private(set) var lyricsSource: LyricsSource = .automatic
    @Published private(set) var resolvedLyricsSource: LyricsSource?
    @Published private(set) var lyricsSourceLoading = false
    /// Whether the current lyrics render word-timed (verbatim on and a real
    /// word axis exists); drives the cursor's 0 / 0.2 s lead.
    var lyricsWordTimed: Bool {
        SettingsManager.shared.verbatimLyrics && (lyrics?.hasVerbatimTimings ?? false)
    }
    /// The lyric line under the cursor focus, for the mini player and other
    /// compact surfaces. Nil before the first line or without lyrics.
    var currentLyricLine: LyricLine? {
        guard let index = lyricsCursor.activeIndex,
              let lines = lyrics?.lines, lines.indices.contains(index) else { return nil }
        return lines[index]
    }
    @Published var activePanel: RightPanel?
    @Published var showNowPlaying = false
    /// Set by the player screen (tap on the artist); the main window pushes it onto the current tab.
    @Published var pendingDestination: Destination?

    /// Opens the artist page of one of the current track's artists and closes the player.
    func openArtist(_ artist: ArtistRef, for track: Track) {
        let source = (track.source ?? track.sourceMetadata["source"] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let destination: Destination
        switch source {
        case "bili":
            ToastCenter.shared.show("哔哩哔哩 UP 主请在 B 站页面里查看")
            return
        case "", "wy", "163", "netease", "neteasecloudmusic", "cloudmusic":
            destination = artist.id > 0
                ? .artist(artist.id)
                : .lxArtist(source: .wy, name: artist.name, avatarURL: artist.picUrl)
        default:
            let key = ["qq", "qqmusic", "qq-music"].contains(source) ? "tx" : (source == "kugou" ? "kg" : source)
            guard let platform = LXCatalogPlatform(rawValue: key) else {
                ToastCenter.shared.show("暂不支持打开该平台的歌手页")
                return
            }
            destination = .lxArtist(source: platform, name: artist.name, avatarURL: artist.picUrl)
        }
        pendingDestination = destination
        showNowPlaying = false
    }

    /// The list the player is walking through (shuffled or ordered).
    var activeQueue: [Track] { shuffleEnabled ? shuffledQueue : queue }

    var upcomingTracks: [Track] {
        guard !activeQueue.isEmpty, currentIndex >= 0 else { return playNextList }
        let rest = activeQueue.suffix(from: min(currentIndex + 1, activeQueue.count))
        return playNextList + Array(rest.prefix(200))
    }

    func publishWidgetSnapshot(elapsed: Double? = nil, duration: Double? = nil) {
        WidgetPlaybackBridge.publish(
            title: currentTrack?.name ?? "",
            artist: currentTrack?.artistNames ?? "",
            playing: isPlaying,
            coverURL: currentTrack?.album.picUrl,
            elapsed: elapsed ?? progress,
            duration: duration ?? self.duration,
            queue: widgetQueueItems()
        )
        #if os(iOS)
        if let cover = currentTrack?.album.picUrl, let url = URL(string: cover) {
            Task { await WidgetPlaybackBridge.storeCover(from: url) }
        }
        #endif
    }

    func playQueueIndex(_ index: Int) {
        let list = activeQueue
        guard index >= 0, index < list.count else { return }
        if index == currentIndex {
            if !isPlaying { togglePlayPause() }
            return
        }
        currentIndex = index
        startPlaying(list[index])
    }

    private func widgetQueueItems() -> [WidgetQueueItem] {
        var items: [WidgetQueueItem] = []
        if let track = currentTrack {
            items.append(WidgetQueueItem(
                title: track.name,
                artist: track.artistNames,
                index: max(currentIndex, 0),
                current: true
            ))
        }
        for track in playNextList.prefix(3) {
            items.append(WidgetQueueItem(
                title: track.name,
                artist: track.artistNames,
                index: -1,
                current: false
            ))
        }
        if currentIndex >= 0 {
            let list = activeQueue
            let end = min(list.count, currentIndex + 1 + 6)
            if currentIndex + 1 < end {
                for idx in (currentIndex + 1)..<end {
                    let track = list[idx]
                    items.append(WidgetQueueItem(
                        title: track.name,
                        artist: track.artistNames,
                        index: idx,
                        current: false
                    ))
                }
            }
        }
        return Array(items.prefix(7))
    }

    var hasCurrentTrack: Bool { currentTrack != nil }

    /// Whether the system can restore something meaningful after the app has
    /// been terminated or the AVPlayer item has been released.
    var hasResumablePlayback: Bool {
        currentTrack != nil || !queue.isEmpty || !recentContexts.isEmpty
    }

    private var lastProgressPersistAt = Date.distantPast

    func savePlaybackProgress() {
        persistState()
        lastProgressPersistAt = Date()
    }

    var currentQuality: AudioQuality {
        trackQualityOverride ?? SettingsManager.shared.audioQuality
    }

#if os(iOS)
    /// 人声分离刚开启时，当前这首歌可能是无损流（没有挂音频 tap）。
    /// 按当前位置重新解析一次，改用可处理的 320k 流让分离立即生效。
    func restartCurrentForAudioProcessing() {
        guard let track = currentTrack, !AudioSpectrum.shared.isLive else { return }
        startPlaying(track, indexUnchanged: true, resumeAt: progress,
                     preserveTrackQualityOverride: true)
    }
#endif

    func availableQualitiesForCurrentTrack(forceRefresh: Bool = false) async -> [AudioQuality] {
        guard let track = currentTrack else { return [] }
        let trackKey = track.playbackKey
#if os(iOS)
        let playbackMode = SettingsManager.shared.playbackSourceMode
        let cacheKey = qualityAvailabilityCacheKey(for: track, mode: playbackMode)
        // Every tier a probe ever confirmed for this track stays on the list: a probe that times out or
        // fails once must not make a tier disappear (and the next open bring it back).
        let known = knownQualityTiers[cacheKey] ?? []
        let refuted: Set<String> = []
        // Never offer a tier the selected source / signed-in accounts cannot deliver at all.
        let allowed = QualitySupport.allowedTiers(for: playbackMode, track: track)
        if !forceRefresh, let cached = qualityAvailabilityCache[cacheKey], cached.expiresAt > Date() {
            // A probe can finish before playback resolves the real URL and
            // cache only the safe 128K fallback. Merge the verified result for
            // this exact track into that cache hit so the picker does not stay
            // stuck on the earlier, incomplete answer.
            var servedType: String?
            if servedQualityTrackKey == trackKey, let servedQuality,
               let actualQuality = AudioQuality(lxType: servedQuality) {
                servedType = actualQuality.lxType
            }
            return AudioQuality.allCases.filter {
                $0.lxType == servedType
                    || ((cached.qualities.contains($0) || known.contains($0.lxType))
                        && !refuted.contains($0.lxType) && allowed.contains($0.lxType))
            }
        }
        var names: Set<String> = []
        let source = (track.source ?? track.sourceMetadata["source"] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let isNativeNetease = source.isEmpty || ["wy", "163", "netease",
                                                  "neteasecloudmusic", "cloudmusic"].contains(source)
        let isQQMusic = ["tx", "qq", "qqmusic", "qq-music"].contains(source)
        let isKugou = ["kg", "kugou"].contains(source)
        let isMigu = ["mg", "migu"].contains(source)
        let isKuwo = ["kw", "kuwo"].contains(source)
        var qualityTasks: [Task<[String], Never>] = []
        if playbackMode != .official {
            qualityTasks.append(Task { @MainActor in
                await LXUserAPIService.shared.availableQualityNames(for: track)
            })
        }
        if playbackMode != .thirdParty,
           MeloXNeteaseDirectClient.shared.isLoggedIn,
           isNativeNetease {
            let allowNeteasePremium = AccountStore.shared.hasActiveVIP
            qualityTasks.append(Task {
                await NeteaseAPI.officialQualityNames(
                    for: track.id,
                    duration: track.duration,
                    allowPremium: allowNeteasePremium,
                    availability: track.audioAvailability
                )
            })
        }
        if playbackMode != .thirdParty,
           QQMusicSessionStore.shared.isLoggedIn,
           isQQMusic {
            qualityTasks.append(Task { @MainActor in
                await officialQualityNames(for: track)
            })
        }
        if playbackMode != .thirdParty,
           KugouSessionStore.shared.isLoggedIn,
           isKugou {
            qualityTasks.append(Task { @MainActor in
                await officialQualityNames(for: track)
            })
        }
        if playbackMode != .thirdParty, isMigu,
           let copyrightId = track.sourceMetadata["copyrightId"], !copyrightId.isEmpty {
            qualityTasks.append(Task {
                await MiguAPI.shared.availableQualities(copyrightId: copyrightId)
            })
        }
        if playbackMode != .thirdParty, isKuwo,
           let songID = track.sourceMetadata["songmid"], !songID.isEmpty {
            qualityTasks.append(Task {
                await KuwoAPI.shared.availableQualities(songID: songID)
            })
        }
        // The picker is a convenience probe, not a reason to hold the sheet
        // open while one dead source retries. Keep all already-started probes
        // concurrent and cap the aggregate wait for this concrete track.
        let probedNames: [String] = await Self.withQualityProbeTimeout(operation: {
            var values: [String] = []
            for task in qualityTasks {
                values.append(contentsOf: await task.value)
            }
            return values
        }) ?? []
        guard !Task.isCancelled, currentTrack?.playbackKey == trackKey else {
            return []
        }
        names.formUnion(probedNames)
        names.formUnion(known)
        // A provider may return the playable URL before its capability probe
        // finishes (or expose only a lower fallback tier in the probe). Keep
        // the quality actually served for this track visible in the picker,
        // but never borrow the previous track's value.
        if servedQualityTrackKey == trackKey,
           let servedQuality,
           let actualQuality = AudioQuality(lxType: servedQuality) {
            names.insert(actualQuality.lxType)
        }
        rememberQualityTiers(names, for: cacheKey)
        var seenTypes = Set<String>()
        let servedNow: String? = (servedQualityTrackKey == trackKey)
            ? servedQuality.flatMap(AudioQuality.init(lxType:))?.lxType : nil
        let available = AudioQuality.allCases.filter {
            names.contains($0.lxType)
                && ($0.lxType == servedNow || (!refuted.contains($0.lxType) && allowed.contains($0.lxType)))
                && seenTypes.insert($0.lxType).inserted
        }
        let result = available.isEmpty ? [.standard] : available
        // Do not cache a timeout/empty-source fallback as if it were a real
        // capability result; the source may finish initializing moments later.
        // A cold source often answers only some tiers: never cache a thin result as the final answer.
        if names.count >= 3 {
            qualityAvailabilityCache[cacheKey] = QualityAvailabilityCacheEntry(
                expiresAt: Date().addingTimeInterval(30),
                qualities: result
            )
        }
        return result
#else
        return AudioQuality.allCases
#endif
    }

#if os(iOS)
    private func qualityAvailabilityCacheKey(for track: Track,
                                             mode: PlaybackSourceMode) -> String {
        let sourceIDs = LXSourceStore.shared.playbackSources
            .map(\.id)
            .joined(separator: ",")
        let accountState = [
            MeloXNeteaseDirectClient.shared.isLoggedIn ? "wy1" : "wy0",
            AccountStore.shared.hasActiveVIP ? "wyvip1" : "wyvip0",
            QQMusicSessionStore.shared.isLoggedIn ? "tx1" : "tx0",
            KugouSessionStore.shared.isLoggedIn ? "kg1" : "kg0",
        ].joined(separator: ",")
        return [track.playbackKey, mode.rawValue, sourceIDs, accountState]
            .joined(separator: "|")
    }
#endif

    func selectQuality(_ quality: AudioQuality) {
        guard let track = currentTrack else { return }
        let resumeAt = progress
        trackQualityOverride = quality
        startPlaying(
            track,
            indexUnchanged: true,
            resumeAt: resumeAt,
            preserveTrackQualityOverride: true
        )
    }

    // MARK: - Engine

    private let engine = AVPlayer()

    /// Live playback position straight from the player, for smooth per-frame
    /// karaoke highlighting (the published `progress` is intentionally coarse).
    var livePlaybackTime: TimeInterval {
        let t = engine.currentTime().seconds
        return t.isFinite ? t : progress
    }

    // MARK: - Lyrics synchronization (Coda host wiring)
    //
    // PlayerService is the only feeder of `LyricsCursor`: a 33 ms sampling
    // loop plus immediate feeds on state changes call
    // `updateLyricsCursor(at:)`, which hands the cursor one engine sample
    // (position, rate, playing with buffering/seek/scrub gates applied,
    // duration, line lead, user offset). The cursor owns projection between
    // samples and publishes focus; nothing else computes lyric time.

    /// Seek target the engine has not landed on yet. While set, the cursor
    /// stays optimistically anchored at the target (playing gate closed) and
    /// engine samples are ignored, mirroring Coda's `pendingSeek`. The
    /// deadline is a backstop: a seek that never lands releases the target
    /// instead of pinning lyrics forever.
    private var lyricsSeekTarget: (target: TimeInterval, deadline: Date)?
    private var lyricsSamplingTask: Task<Void, Never>?
    private var lyricsResyncTask: Task<Void, Never>?
    private var lyricsSettingsCancellables: Set<AnyCancellable> = []
    private var lyricsFocusCancellable: AnyCancellable?
    /// Double guard with `resolveGeneration` for lyric loads: a superseded
    /// request may not publish even within the same track generation.
    private var lyricsRequestID = UUID()

    /// Recomputes the current lyric line, publishing only on a change.
    /// Uses the same media-time basis as karaoke word highlighting.
    private func updateLyricsCursor(at seconds: TimeInterval, wordByWord: Bool? = nil) {
        let wordTimed = (wordByWord ?? SettingsManager.shared.verbatimLyrics)
            && lyrics?.lines.contains(where: { $0.words?.isEmpty == false }) == true
        // Line lyrics lead by 0.2s. Authored word timing uses its original timestamps.
        lyricsCursor.synchronize(
            lyrics: lyrics, at: seconds,
            playing: isPlaying && !isBuffering && !isScrubbing
                && lyricsSeekTarget == nil && engine.currentItem != nil,
            rate: Double(playbackRate), duration: duration,
            advanceTime: wordTimed ? 0 : 0.2, timeOffset: lyricsTimeOffset)
    }

    /// 33 ms engine sampling: the cursor's projection smooths between
    /// samples, so this loop only re-anchors it.
    private func sampleLyricsClock() {
        guard !isScrubbing else { return }
        let seconds = engine.currentTime().seconds
        guard seconds.isFinite else { return }
        if let pending = lyricsSeekTarget {
            if Date() > pending.deadline {
                // The seek never landed: void its completion, hand time back
                // to the engine, and keep draining queued targets.
                lyricsSeekTarget = nil
                if seekInFlight {
                    seekGeneration &+= 1
                    seekInFlight = false
                    drainSeek()
                }
                updateLyricsCursor(at: seconds)
            } else if !seekInFlight, !isRestoringSeek, abs(seconds - pending.target) <= 0.35 {
                lyricsSeekTarget = nil
                updateLyricsCursor(at: seconds)
            }
            return
        }
        updateLyricsCursor(at: seconds)
    }

    /// After a user adjustment (seek, lyrics timing, quality switch), wait
    /// until the engine is actually rendering again, then re-anchor the
    /// lyrics to its media time. Follow-up checks at 0/400/1200/3000 ms
    /// catch a stream that settles late; they only force a redraw when the
    /// lyric clock has drifted more than 0.12 s.
    private func scheduleLyricsResync() {
        lyricsResyncTask?.cancel()
        lyricsResyncTask = Task { @MainActor [weak self] in
            let deadline = ContinuousClock.now + .seconds(20)
            while ContinuousClock.now < deadline {
                guard !Task.isCancelled, let self else { return }
                if self.lyricsSeekTarget == nil, !self.isBuffering, !self.isScrubbing,
                   self.engine.currentItem != nil { break }
                try? await Task.sleep(for: .milliseconds(50))
            }
            for (index, delay) in [0, 400, 1200, 3000].enumerated() {
                if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
                guard !Task.isCancelled, let self else { return }
                self.resyncLyricsToPlayback(force: index == 0)
            }
        }
    }

    private func resyncLyricsToPlayback(force: Bool) {
        guard !isScrubbing, lyricsSeekTarget == nil, !isBuffering,
              engine.currentItem != nil else { return }
        let seconds = livePlaybackTime
        let drift = abs(lyricsCursor.playbackTime - lyricsTimeOffset - seconds)
        updateLyricsCursor(at: seconds)
        if force || drift > 0.12 {
            lyricsCursor.seekRevision &+= 1
            NowPlayingManager.shared.updateElapsed(seconds, rate: isPlaying ? Double(playbackRate) : 0)
        }
    }

    /// Optimistic lyric alignment for a seek: anchor the cursor at the
    /// target now; the resync checks re-anchor once the engine lands.
    private func beginLyricsSeek(to seconds: TimeInterval) {
        guard seconds.isFinite, seconds >= 0 else { return }
        lyricsSeekTarget = (seconds, Date().addingTimeInterval(5))
        updateLyricsCursor(at: seconds)
        lyricsCursor.seekRevision &+= 1
        scheduleLyricsResync()
    }
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var statusObservation: NSKeyValueObservation?
    private var resolveGeneration = 0
    /// Only the newest track may own resolver/lyrics work.  Cancelling the
    /// previous tasks also prevents rapid next/previous taps from keeping
    /// several source requests, AVAsset probes and lyric parsers alive at once.
    private var resolveTask: Task<Void, Never>?
    private var lyricsTask: Task<Void, Never>?
    private var translationTask: Task<Void, Never>?
    private struct QualityAvailabilityCacheEntry {
        let expiresAt: Date
        let qualities: [AudioQuality]
    }
    private var qualityAvailabilityCache: [String: QualityAvailabilityCacheEntry] = [:]
    /// Tiers confirmed per track (and source / account state), kept across launches.
    private var knownQualityTiers: [String: Set<String>] = {
        let stored = UserDefaults.standard.dictionary(forKey: "moumusic.knownQualityTiers") as? [String: [String]] ?? [:]
        return stored.mapValues(Set.init)
    }()

    private func rememberQualityTiers(_ names: Set<String>, for key: String) {
        guard !names.isEmpty else { return }
        let before = knownQualityTiers[key] ?? []
        let after = before.union(names)
        guard after != before else { return }
        knownQualityTiers[key] = after
        if knownQualityTiers.count > 400 {
            for stale in knownQualityTiers.keys.prefix(100) where stale != key { knownQualityTiers[stale] = nil }
        }
        UserDefaults.standard.set(knownQualityTiers.mapValues { Array($0) }, forKey: "moumusic.knownQualityTiers")
    }
    private var pendingSeek: TimeInterval?
    /// 续播时正处在「先 seek 后放声」的窗口内：此时引擎时间还是 0，
    /// 歌词和进度都必须以 `progress`（恢复的位置）为准。
    private var isRestoringSeek = false
    /// URLs already found to be 30-second previews, per track, so the re-resolve asks for another one.
    private var previewRejects: [String: Set<String>] = [:]
    /// 同一首歌最近的解析时间。汽水试听/解密每次都会生成本地新地址，基于 URL 的去重拦不住，
    /// 这里用次数上限兜底，避免「解析 → 播放失败 → 再解析」的循环拖垮 CPU。
    private var resolveBursts: [String: [Date]] = [:]
    /// URLs that failed inside AVPlayer (HTTP error, HTML body, unreadable stream): excluded when re-resolving.
    private var playbackRejects: [String: Set<String>] = [:]
    /// Observes the current item; a failed item must trigger a source switch instead of a silent stop.
    private var itemFailureObserver: NSObjectProtocol?
    private var itemStatusObservation: NSKeyValueObservation?
    private var playbackWatchdog: Task<Void, Never>?
    private var consecutiveFailures = 0
    private var scrobbled = false
    private var startScrobbled = false
    private var listeningSeconds: TimeInterval = 0
    private var listeningAnchor: TimeInterval?
    private var listeningStartTask: Task<Int?, Never>?
    private var listeningFinishTask: Task<Void, Never>?
#if os(iOS)

    private struct OfficialAudio {
        let url: URL
        let quality: String
        let sourceLabel: String
        /// 官方接口只给试听片段（汽水会员歌）。这类结果可以临时兜底播放，
        /// 但不应挡住随后用第三方音源取完整版。
        var isPreview = false
    }
#endif
    private var runtimeStarted = false

    private init() {
        engine.actionAtItemEnd = .pause
        sleepTimer.onDeadlineReached = { [weak self] in
            self?.pause()
            // Bilibili videos / lives play through their own player.
            NotificationCenter.default.post(name: .moumusicSleepTimerFired, object: nil)
        }
#if os(iOS)
        volume = 1
        engine.volume = 1
#else
        volume = UserDefaults.standard.object(forKey: "player.volume") as? Float ?? 0.8
        engine.volume = volume
#endif
        if let storedRate = UserDefaults.standard.object(forKey: "player.playbackRate") as? Double {
            playbackRate = min(max(Float(storedRate), 0.5), 2.0)
        } else {
            playbackRate = 1
        }
        repeatMode = UserDefaults.standard.string(forKey: "player.repeat")
            .flatMap(RepeatMode.init) ?? .off
        shuffleEnabled = UserDefaults.standard.bool(forKey: "player.shuffle")
    }

    /// Starts the parts of the player that touch system audio and media
    /// services.  Keeping this out of the singleton initializer is important
    /// on iOS: SwiftUI creates shared observable objects while the app scene
    /// is still being brought up, and iOS 27 can terminate an app that calls
    /// into an audio session or remote-command center too early.
    func startRuntime() {
        guard !runtimeStarted else { return }
        runtimeStarted = true

        #if os(iOS)
        do {
            let mixOptions: AVAudioSession.CategoryOptions = UserDefaults.standard.bool(forKey: "moumusic.mixWithOthers") ? [.mixWithOthers] : []
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: mixOptions)
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            print("Failed to activate audio session: \(error)")
        }
        EchoWidgetCommands.start()

        // Republish on every foreground: a home-screen widget added later (or
        // one whose extension missed earlier reloads) then picks up the track
        // that is already loaded instead of staying on the empty placeholder.
        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.currentTrack != nil else { return }
                self.publishWidgetSnapshot()
                // Reanchor from the engine after background suspension; a
                // projected clock may span missed engine events.
                self.sampleLyricsClock()
                self.updateLyricsCursor(at: self.livePlaybackTime)
                self.lyricsCursor.seekRevision &+= 1
                // After suspension (e.g. LiveContainer) the lock-screen
                // lyric may lag the engine; rewrite the current line once
                // from the reanchored cursor.
                NowPlayingManager.shared.refreshLockScreenMetadata()
            }
        }

        for name in [UIApplication.didEnterBackgroundNotification, UIApplication.willTerminateNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.settlePausedListeningSession()
                }
            }
        }

        // Resume after interruptions (phone calls, WeChat voice messages, …).
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(), queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                self?.handleAudioInterruption(note)
            }
        }
        // Pause when the output route disappears (headphones unplugged).
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(), queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard SettingsManager.shared.autoPauseOnRouteChange,
                      let reasonValue = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                      let reason = AVAudioSession.RouteChangeReason(rawValue: reasonValue),
                      reason == .oldDeviceUnavailable, self.isPlaying else { return }
                self.pause()
            }
        }
        #endif

        // The 0.1 s observer owns only coarse UI state (progress thumb,
        // duration correction, fade self-healing). Lyric time is fed to the
        // cursor by the 33 ms sampling loop below; this observer never
        // rewrites a lyric sample.
        timeObserver = engine.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.1, preferredTimescale: 600), queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.sleepTimer.fireIfDue()
                self.updateListeningTime()
                if self.isScrubbing {
                    // 拖动手势被打断时 onEnded 可能不来：预览停滞超过 5 秒
                    // 视为拖动已结束，交还引擎，避免歌词时钟冻结在拖动位置。
                    guard Date().timeIntervalSince(self.lastScrubPreviewAt) > 5 else { return }
                    self.isScrubbing = false
                    self.updateLyricsCursor(at: self.livePlaybackTime)
                }
                let seconds = self.engine.currentTime().seconds
                guard seconds.isFinite else { return }

                // Self-healing: once no fade is running, the audible state must match what the UI says
                // (an interrupted fade used to leave the song playing after "pause", or silent after play).
                if Date() > self.fadeDeadline {
                    if !self.isPlaying, self.engine.timeControlStatus != .paused {
                        self.engine.pause()
                        self.engine.volume = 1
                        // 暂停落定后以引擎实际位置冻结歌词，避免停在淡出前的位置。
                        self.progress = self.livePlaybackTime
                        self.updateLyricsCursor(at: self.livePlaybackTime)
                    } else if self.isPlaying, self.engine.volume < 0.99 {
                        self.engine.volume = 1
                    }
                }

                // 音源给出的音频长度有时和曲库元数据不一致（例如解析到了另一版
                // 录音）。只信曲库时长会让「已播放」超过「总时长」，进度条也会溢出。
                // 真实音频更长时以它为准，更新一次即可。
                if let item = self.engine.currentItem {
                    let itemSeconds = item.duration.seconds
                    if itemSeconds.isFinite, itemSeconds > 1,
                       itemSeconds > self.duration + 0.75,
                       let track = self.currentTrack {
                        self.duration = itemSeconds
                        NowPlayingManager.shared.updateMetadata(for: track, duration: itemSeconds)
                        if self.progress > itemSeconds { self.progress = itemSeconds }
                    }
                }

                // The scrubber does not need per-tick publishes. Half a
                // second is still smoother than the eye needs. While a seek
                // is in flight the thumb stays at the requested target
                // instead of bouncing back to the pre-seek position.
                let displayPosition = self.lyricsSeekTarget?.target ?? seconds
                if abs(displayPosition - self.progress) > 0.45 {
                    self.progress = displayPosition
                    NowPlayingManager.shared.updateElapsed(
                        displayPosition,
                        rate: self.isPlaying ? Double(self.playbackRate) : 0
                    )
                    if self.isPlaying, Date().timeIntervalSince(self.lastProgressPersistAt) >= 1 {
                        self.savePlaybackProgress()
                    }
                }
            }
        }

        statusObservation = engine.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in
                guard let self else { return }
                self.updateListeningTime()
                self.isBuffering = self.engine.timeControlStatus == .waitingToPlayAtSpecifiedRate
                if self.engine.timeControlStatus == .playing, !self.isBuffering,
                   !self.isScrubbing, self.lyricsSeekTarget == nil {
                    self.scheduleLyricsResync()
                }
            }
        }

        lyricsSamplingTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(33))
                guard !Task.isCancelled else { return }
                self?.sampleLyricsClock()
            }
        }

        // Cursor focus is the lock-screen / Live Activity lyric source.
        // Before the first timed line starts, fall back to the first line so
        // the system surface never shows a stale placeholder.
        lyricsFocusCancellable = lyricsCursor.$activeIndex
            .sink { [weak self] index in
                guard let self else { return }
                let text = index.flatMap { idx -> String? in
                    guard let lines = self.lyrics?.lines, lines.indices.contains(idx) else { return nil }
                    return lines[idx].text
                } ?? self.lyrics?.lines.first?.text
                #if os(iOS)
                NowPlayingManager.shared.updateCurrentLyric(text)
                #endif
            }

        SettingsManager.shared.$verbatimLyrics
            .removeDuplicates().dropFirst().sink { [weak self] enabled in
                guard let self else { return }
                // This switch changes presentation and lead time, not the
                // authored source timeline. @Published delivers before the
                // setting is stored, so use its incoming value explicitly.
                self.updateLyricsCursor(at: self.livePlaybackTime, wordByWord: enabled)
                self.lyricsCursor.seekRevision &+= 1
            }
            .store(in: &lyricsSettingsCancellables)
        SettingsManager.shared.$lyricsOffset
            .removeDuplicates().dropFirst().sink { [weak self] _ in
                guard let self else { return }
                self.updateLyricsCursor(at: self.livePlaybackTime)
                self.lyricsCursor.seekRevision &+= 1
            }
            .store(in: &lyricsSettingsCancellables)

        NowPlayingManager.shared.attach(to: self)
        restoreState()
    }

    /// Set while the user drags the seek bar so the time observer doesn't fight the thumb.
    var isScrubbing = false
    /// 最近一次拖动预览的时间：手势被打断时靠它识别残留的 isScrubbing。
    private var lastScrubPreviewAt = Date.distantPast

    #if os(iOS)
    private var wasPlayingBeforeInterruption = false

    private func handleAudioInterruption(_ note: Notification) {
        guard let typeValue = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeValue) else { return }
        switch type {
        case .began:
            wasPlayingBeforeInterruption = isPlaying
            if isPlaying {
                // The system already silenced us; sync our state and UI.
                isPlaying = false
                NowPlayingManager.shared.updateElapsed(progress, rate: 0)
            }
        case .ended:
            let optionsValue = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let options = AVAudioSession.InterruptionOptions(rawValue: optionsValue)
            guard wasPlayingBeforeInterruption, options.contains(.shouldResume) else { return }
            wasPlayingBeforeInterruption = false
            try? AVAudioSession.sharedInstance().setActive(true)
            engine.play()
            engine.rate = playbackRate
            isPlaying = true
            updateLyricsCursor(at: lyricsSeekTarget?.target ?? livePlaybackTime)
            NowPlayingManager.shared.updateElapsed(progress, rate: Double(playbackRate))
        @unknown default:
            break
        }
    }
    #endif

    // MARK: - Entry points

    /// - Parameter context: the place these tracks came from. Supplying it
    ///   lists that place in the Dock menu's recently played section; callers
    ///   playing an ad-hoc selection (search results, a single track) omit it.
    func play(tracks: [Track], source: PlaySource, startAt track: Track? = nil,
              context: PlayContext? = nil) {
        guard !tracks.isEmpty else { return }
        if let context { recordRecent(context) }
        isFMMode = false
        queue = tracks
        self.source = source
        playNextList.removeAll()
        // When shuffle is already enabled, starting a playlist should not
        // silently pin the first catalogue item. An explicit `startAt` still
        // wins when the user tapped a particular song.
        let startTrack = track ?? (shuffleEnabled ? tracks.randomElement()! : tracks[0])
        if shuffleEnabled {
            reshuffle(keeping: startTrack)
            currentIndex = 0
        } else {
            currentIndex = tracks.firstIndex(where: { $0.playbackKey == startTrack.playbackKey }) ?? 0
        }
        startPlaying(activeQueue[currentIndex])
    }

    func playTrack(_ track: Track) {
        if let idx = activeQueue.firstIndex(where: { $0.playbackKey == track.playbackKey }) {
            currentIndex = idx
            startPlaying(track)
        } else {
            play(tracks: [track], source: .none)
        }
    }

    /// Insert a track right after the current one.
    func addToPlayNext(_ track: Track, playNow: Bool = false) {
        playNextList.append(track)
        if playNow || currentTrack == nil {
            advanceToNext(userInitiated: true)
        } else {
            ToastCenter.shared.show(String(localized: "已添加到下一首播放"))
            publishWidgetSnapshot()
        }
    }

    /// 长按拖动调整即将播放的顺序。`toOffset` 是即将播放列表里的目标位置。
    /// 重排后统一写回当前队列尾部，保证后续播放顺序与界面一致。
    func moveUpcoming(fromOffsets: IndexSet, toOffset: Int) {
        var list = upcomingTracks
        guard !list.isEmpty else { return }
        let moving = fromOffsets.sorted().map { list[$0] }
        guard !moving.isEmpty else { return }
        for index in fromOffsets.sorted(by: >) {
            list.remove(at: index)
        }
        let removed = fromOffsets.filter { $0 < toOffset }.count
        let target = min(max(toOffset - removed, 0), list.count)
        list.insert(contentsOf: moving, at: target)

        playNextList = []
        if shuffleEnabled {
            let head = Array(shuffledQueue.prefix(max(currentIndex + 1, 0)))
            shuffledQueue = head + list
        } else {
            let head = Array(queue.prefix(max(currentIndex + 1, 0)))
            queue = head + list
        }
        publishWidgetSnapshot()
    }

    /// 相似歌曲: queues NetEase's similar songs (`/v1/discovery/simiSong`) after the current track.
    func queueSimilarSongs() {
        guard let track = currentTrack else { return }
        Task { @MainActor in
            let source = (track.source ?? track.sourceMetadata["source"] ?? "").lowercased()
            var seedID: Int? = (source.isEmpty || ["wy", "163", "netease"].contains(source)) ? track.id : nil
            if seedID == nil { seedID = try? await NeteaseAPI.matchingSong(for: track, requireDuration: false)?.id }
            guard let seedID, let songs = try? await NeteaseAPI.similarSongs(id: seedID, limit: 20), !songs.isEmpty else {
                ToastCenter.shared.show("没有找到相似歌曲")
                return
            }
            let existing = Set((activeQueue + playNextList).map(\.playbackKey))
            let fresh = songs.map { $0.normalizedForLXPlayback() }.filter { !existing.contains($0.playbackKey) }
            playNextList.append(contentsOf: fresh)
            ToastCenter.shared.show("已添加 \(fresh.count) 首相似歌曲到下一首播放")
        }
    }

    @discardableResult
    func resumeLastPlayback() -> Bool {
        // The persisted queue normally restores `currentTrack` during
        // startRuntime(). Keep a defensive fallback for a remote command
        // arriving while that state is still being rebuilt.
        if currentTrack == nil, !activeQueue.isEmpty {
            let index = min(max(currentIndex, 0), activeQueue.count - 1)
            currentIndex = index
            currentTrack = activeQueue[index]
            duration = activeQueue[index].duration
            NowPlayingManager.shared.updateMetadata(for: activeQueue[index], duration: duration)
        }

        guard let track = currentTrack else {
            // A queue-less install can still have a recent playlist context.
            // Resolve it asynchronously rather than making the system Play
            // button appear broken.
            guard let context = recentContexts.first else { return false }
            play(context: context)
            return true
        }

        if isPlaying { return true }
        if engine.currentItem == nil {
            // Restored session: re-resolve the source.
            let resumeAt = SettingsManager.shared.resumePlaybackPosition ? pendingSeek : nil
            startPlaying(
                track,
                indexUnchanged: true,
                resumeAt: resumeAt,
                preserveTrackQualityOverride: true
            )
            return true
        }

        engine.play()
        engine.rate = playbackRate
        isPlaying = true
        updateLyricsCursor(at: lyricsSeekTarget?.target ?? livePlaybackTime)
        NowPlayingManager.shared.updateElapsed(progress, rate: Double(playbackRate))
        persistState()
        return true
    }

    // MARK: Fade in / out (设置 → 播放设置 → 播放暂停淡入淡出)

    private var fadeTask: Task<Void, Never>?
    /// Until this moment a fade owns the player gain; afterwards the gain / pause state must match `isPlaying`.
    private var fadeDeadline = Date.distantPast
    private var fadeEnabled: Bool {
        UserDefaults.standard.object(forKey: "moumusic.fadeEnabled") as? Bool ?? true
    }

    /// Ramps the player gain; `then` runs only if the ramp was not interrupted.
    private func fadeVolume(to target: Float, duration: Double, then: (@MainActor () -> Void)? = nil) {
        fadeTask?.cancel()
        fadeDeadline = Date().addingTimeInterval(duration + 0.3)
        guard fadeEnabled, duration > 0 else {
            engine.volume = target
            then?()
            return
        }
        let start = engine.volume
        fadeTask = Task { @MainActor [weak self] in
            let steps = 16
            for step in 1...steps {
                try? await Task.sleep(nanoseconds: UInt64(duration / Double(steps) * 1_000_000_000))
                guard let self, !Task.isCancelled else { return }
                self.engine.volume = start + (target - start) * Float(step) / Float(steps)
            }
            then?()
        }
    }

    private func pauseWithFade() {
        isPlaying = false
        AudioSpectrum.shared.reset()
        // 暂停即以当前位置冻结 lyric clock 的速率，避免歌词在暂停后继续外推。
        updateLyricsCursor(at: livePlaybackTime)
        fadeVolume(to: 0, duration: 0.25) { [weak self] in
            guard let self, !self.isPlaying else { return }
            self.engine.pause()
            self.engine.volume = 1
            // 淡出期间引擎还在走：暂停落定后以实际位置冻结歌词与进度，
            // 否则暂停状态下高亮停在淡出开始前的位置。
            self.progress = self.livePlaybackTime
            self.updateLyricsCursor(at: self.livePlaybackTime)
        }
    }

    private func resumeWithFade() {
        fadeTask?.cancel()
        if fadeEnabled { engine.volume = 0 }
        engine.play()
        engine.rate = playbackRate
        isPlaying = true
        // 恢复播放时以当前引擎位置重锚歌词时钟，避免用暂停前的旧锚点外推。
        updateLyricsCursor(at: livePlaybackTime)
        fadeVolume(to: 1, duration: 0.45)
    }

    func togglePlayPause() {
        guard let track = currentTrack else {
            _ = resumeLastPlayback()
            return
        }
        if isPlaying {
            pauseWithFade()
        } else if engine.currentItem == nil {
            // Restored session: re-resolve the source and keep the saved position.
            let resumeAt = SettingsManager.shared.resumePlaybackPosition ? pendingSeek : nil
            startPlaying(track, indexUnchanged: true, resumeAt: resumeAt,
                         preserveTrackQualityOverride: true)
            return
        } else {
            resumeWithFade()
        }
        NowPlayingManager.shared.updateElapsed(progress, rate: isPlaying ? Double(playbackRate) : 0)
    }

    func pause() {
        pauseWithFade()
        NowPlayingManager.shared.updateElapsed(progress, rate: 0)
    }

    func next() {
        advanceToNext(userInitiated: true)
    }

    func previous() {
        if isFMMode { return }
        if progress > 4 || activeQueue.isEmpty {
            seek(to: 0)
            return
        }
        var idx = currentIndex - 1
        if idx < 0 {
            guard repeatMode == .all else {
                seek(to: 0)
                return
            }
            idx = activeQueue.count - 1
        }
        currentIndex = idx
        startPlaying(activeQueue[idx])
    }

    /// Re-anchors the lyric cursor at the engine position and forces a
    /// redraw. Settings surfaces call this after offset changes; the
    /// settings subscriptions in `startRuntime` cover the same changes, so
    /// this remains as an explicit public entry point.
    func refreshLyricsCursor() {
        updateLyricsCursor(at: lyricsSeekTarget?.target ?? livePlaybackTime)
        lyricsCursor.seekRevision &+= 1
    }

    /// While the scrubber is dragged, the engine still reports the old media
    /// position. The preview position is fed to the cursor with the playing
    /// gate closed (see `updateLyricsCursor`), so focus and word progress
    /// preview the drag target and freeze there until the seek lands.
    func updateScrubPreview(_ seconds: TimeInterval) {
        guard seconds.isFinite, seconds >= 0 else { return }
        lastScrubPreviewAt = Date()
        let target = min(seconds, duration > 0 ? duration : seconds)
        progress = target
        updateLyricsCursor(at: target)
        lyricsCursor.seekRevision &+= 1
    }

    /// Seeks so the tapped lyric line becomes current. The cursor displays
    /// lyrics `lyricsTimeOffset` early, so the media target is
    /// `line.time - lyricsTimeOffset`; views must use this entry point (or
    /// replicate the subtraction) instead of seeking to `line.time`.
    func seek(toLyricLine line: LyricLine, completion: (@MainActor () -> Void)? = nil) {
        seek(to: max(line.time - lyricsTimeOffset, 0), completion: completion)
    }

    private var realignedLyricsGeneration: Int?

    private func publishLyrics(_ parsed: ParsedLyrics, for track: Track, generation: Int,
                               requestID: UUID? = nil, isRealignment: Bool = false,
                               force: Bool = false) {
        guard !Task.isCancelled, generation == resolveGeneration,
              requestID == nil || requestID == lyricsRequestID,
              currentTrack?.id == track.id, currentTrack?.source == track.source,
              currentTrack?.sourceMetadata == track.sourceMetadata else { return }
        // A manual source selection publishes with force: the user's pick
        // must replace even verbatim lyrics with a line-timed source, and
        // must not be held back by an earlier realignment. The requestID
        // guard above still voids every superseded load.
        if !force, !isRealignment, realignedLyricsGeneration == generation {
            if parsed.hasVerbatimTimings, let existing = lyrics, !existing.hasVerbatimTimings,
               let aligned = LyricsParser.alignVerbatim(parsed, to: existing) {
                publishLyrics(aligned, for: track, generation: generation, requestID: requestID, isRealignment: true)
            }
            return
        }
        if !force, let existing = lyrics, existing.hasVerbatimTimings, !parsed.hasVerbatimTimings { return }
        if force { realignedLyricsGeneration = nil }
        if isRealignment { realignedLyricsGeneration = generation }
        lyrics = parsed
        DiagnosticLogStore.shared.append(
            level: .info, category: "歌词", message: parsed.hasVerbatimTimings ? "逐字歌词" : "逐句歌词",
            detail: "\(track.name) · 来源 \(track.source ?? "wy") · \(parsed.lines.count) 行")

        // Many source adapters provide the original lyrics but omit the
        // translation field. Enrich the already-visible lyrics from a public
        // NetEase metadata match so English/Japanese songs can show a
        // translation when one exists, without delaying first paint.
        guard parsed.lines.contains(where: { $0.translation == nil }) else { return }
        translationTask?.cancel()
        // Pin the enrichment to this publish's request: a source switch
        // mints a new requestID, and a stale enrichment must never write
        // its old base back over the newly selected lyrics.
        let enrichmentRequestID = requestID ?? lyricsRequestID
        translationTask = Task { [weak self] in
            await self?.enrichTranslation(for: track, base: parsed, generation: generation,
                                          requestID: enrichmentRequestID)
        }
    }

    /// Lyric payloads of other catalogues that carry a translation for the same song.
    private func translationSources(for track: Track) async -> [ParsedLyrics] {
        var sources: [ParsedLyrics] = []
        let source = (track.source ?? track.sourceMetadata["source"] ?? "").lowercased()
        let neteaseTrack: Track? = ["wy", "netease", "163"].contains(source)
            ? track
            : (try? await NeteaseAPI.matchingSong(for: track, requireDuration: false))
        if let neteaseTrack, let response = try? await NeteaseAPI.lyric(id: neteaseTrack.id) {
            let metadata = LyricsParser.parse(response, track: neteaseTrack, includeVerbatim: false)
            if !metadata.isEmpty { sources.append(metadata) }
        }
        let qqTrack: Track? = ["tx", "qq", "qqmusic"].contains(source)
            ? track
            : await LXCatalogService.matchingTrack(track, on: "tx")
        if let qqTrack, let native = try? await LXCatalogService.nativeLyrics(for: qqTrack),
           let translated = native.tlyric, !translated.isEmpty {
            let parsed = LyricsParser.parseLX(lyric: native.lyric, tlyric: translated, track: qqTrack)
            if !parsed.isEmpty { sources.append(parsed) }
        }
        return sources
    }

    private func enrichTranslation(for track: Track, base: ParsedLyrics,
                                   generation: Int, requestID: UUID) async {
        let sources = await translationSources(for: track)
        guard !sources.isEmpty, generation == resolveGeneration,
              requestID == lyricsRequestID else { return }

        var merged = base
        var changed = false
        for index in merged.lines.indices where merged.lines[index].translation == nil {
            for metadata in sources {
                guard let nearest = metadata.lines.min(by: {
                    abs($0.time - merged.lines[index].time) < abs($1.time - merged.lines[index].time)
                }), abs(nearest.time - merged.lines[index].time) < 1.2,
                      let translation = nearest.translation, !translation.isEmpty else { continue }
                merged.setTranslation(translation, at: index)
                changed = true
                break
            }
        }
        guard changed, generation == resolveGeneration,
              requestID == lyricsRequestID else { return }
        // Assigning `lyrics` re-feeds the cursor via its didSet, so the
        // widget and Live Activity pick up the enriched line as well.
        lyrics = merged
    }

    private var seekInFlight = false
    /// 作废过期 seek 回调：看门狗或切歌后，旧回调不得再改状态。
    private var seekGeneration = 0
    private var seekRetryCount = 0
    private var lastSeekRequestAt = Date.distantPast
    private var queuedSeekTarget: TimeInterval?
    private var queuedSeekCompletions: [@MainActor () -> Void] = []

    /// Chase-style seeking: while one seek is running only the newest target is kept, so scrubbing quickly
    /// never piles up requests on a streaming asset.
    func seek(to seconds: TimeInterval, completion: (@MainActor () -> Void)? = nil) {
        guard seconds.isFinite, seconds >= 0 else { return }
        let seconds = duration > 0 ? min(seconds, duration) : seconds
        updateListeningTime()
        listeningAnchor = nil
        isScrubbing = false
        progress = seconds
        seekRetryCount = 0
        guard engine.currentItem != nil else {
            // 音源还在解析、引擎尚无条目：记下目标，条目就绪时由
            // resolveAndLoad 的续播定位执行，避免这次 seek 被吞掉；
            // 回调也排队，条目就绪放声时一并执行。歌词先乐观锚到目标，
            // 续播定位落地时再复核。
            pendingSeek = seconds
            updateLyricsCursor(at: seconds)
            lyricsCursor.seekRevision &+= 1
            NowPlayingManager.shared.updateElapsed(
                seconds,
                rate: isPlaying ? Double(playbackRate) : 0
            )
            if let completion { queuedSeekCompletions.append(completion) }
            return
        }
        // 引擎要过一会儿才真的跳过去：先让歌词乐观锚在目标时间，
        // 落地后由 resync 复核漂移。
        beginLyricsSeek(to: seconds)
        NowPlayingManager.shared.updateElapsed(
            seconds,
            rate: isPlaying ? Double(playbackRate) : 0
        )
        queuedSeekTarget = seconds
        lastSeekRequestAt = Date()
        if let completion { queuedSeekCompletions.append(completion) }
        drainSeek()
    }

    private func drainSeek() {
        guard !seekInFlight, let target = queuedSeekTarget else { return }
        queuedSeekTarget = nil
        seekInFlight = true
        let trackKey = currentTrack?.playbackKey
        let isLocalFile = (engine.currentItem?.asset as? AVURLAsset)?.url.isFileURL ?? false
        // 本地文件零容差精确落点；流媒体给 0.2s 小容差换取快速落地
        // （零容差在流上要等范围请求与解码就位，可卡数秒，期间歌词
        // 停在目标、声音还在旧位置）。落地后以下方读回的引擎位置
        // 为准重新锚定歌词，不按请求目标硬算。
        let tolerance = isLocalFile ? CMTime.zero : CMTime(seconds: 0.2, preferredTimescale: 600)
        seekGeneration &+= 1
        let generation = seekGeneration
        engine.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                    toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] finished in
            Task { @MainActor in
                guard let self, self.currentTrack?.playbackKey == trackKey,
                      generation == self.seekGeneration else { return }
                self.seekInFlight = false
                if !finished, self.queuedSeekTarget == nil, self.seekRetryCount < 1 {
                    // seek 被打断且没有更新的目标排队：重发一次，
                    // 避免歌词停在目标、声音停在原地。
                    self.seekRetryCount += 1
                    self.queuedSeekTarget = target
                    self.drainSeek()
                    return
                }
                self.seekRetryCount = 0
                if self.queuedSeekTarget == nil {
                    // seek 完成后歌词落回引擎实际位置；resync 检查已在
                    // seek 开始时排好，会按漂移决定是否强制重画。
                    if let pending = self.lyricsSeekTarget {
                        let landed = self.engine.currentTime().seconds
                        let resolved = landed.isFinite ? landed : pending.target
                        self.lyricsSeekTarget = nil
                        self.progress = resolved
                        self.updateLyricsCursor(at: resolved)
                    }
                    let completions = self.queuedSeekCompletions
                    self.queuedSeekCompletions = []
                    completions.forEach { $0() }
                    self.restoreAudioAfterSeek()
                }
                self.drainSeek()
                self.updateListeningTime()
            }
        }
    }

    /// A seek must never leave the player silent or paused behind the UI's back.
    private func restoreAudioAfterSeek() {
        guard isPlaying else { return }
        fadeTask?.cancel()
        fadeDeadline = .distantPast
        if engine.volume < 1 { engine.volume = 1 }
        if engine.timeControlStatus == .paused { engine.playImmediately(atRate: playbackRate) }
    }

    func toggleShuffle() {
        guard !isFMMode else { return }
        shuffleEnabled.toggle()
        if shuffleEnabled {
            if let current = currentTrack {
                reshuffle(keeping: current)
                currentIndex = 0
            } else if !queue.isEmpty {
                // A restored queue can exist before the current item is
                // resolved. Build the shuffled order now instead of leaving
                // `activeQueue` empty until the next play request.
                shuffledQueue = queue.shuffled()
                currentIndex = -1
            }
        } else {
            if let current = currentTrack {
                currentIndex = queue.firstIndex(where: { $0.playbackKey == current.playbackKey }) ?? 0
            } else {
                currentIndex = -1
            }
        }
        persistState()
    }

    func cycleRepeatMode() {
        guard !isFMMode else { return }
        repeatMode = repeatMode.next
    }

    /// Single-button mode cycle for the iOS minimal transport row:
    /// sequential → loop all → loop one → shuffle → sequential.
    func cyclePlaybackMode() {
        guard !isFMMode else { return }
        setPlaybackMode(playbackMode.next)
    }

    func setPlaybackMode(_ mode: PlaybackMode) {
        guard !isFMMode else { return }
        if mode.shuffleEnabled != shuffleEnabled {
            toggleShuffle()
        }
        repeatMode = mode.repeatMode
        if !queue.isEmpty { persistState() }
    }

    /// Jump to a track in the upcoming list (queue panel click).
    func jumpTo(_ track: Track) {
        if let idx = activeQueue.firstIndex(where: { $0.playbackKey == track.playbackKey }) {
            if idx == currentIndex { return }
            currentIndex = idx
            startPlaying(track)
            return
        }
        if let nextIdx = playNextList.firstIndex(where: { $0.playbackKey == track.playbackKey }) {
            playNextList.removeSubrange(0...nextIdx)
            startPlaying(track, indexUnchanged: true)
        }
    }

    func removeFromUpcoming(_ track: Track) {
        guard track.playbackKey != currentTrack?.playbackKey else { return }
        if let idx = playNextList.firstIndex(where: { $0.playbackKey == track.playbackKey }) {
            playNextList.remove(at: idx)
            return
        }
        if let idx = queue.firstIndex(where: { $0.playbackKey == track.playbackKey }), idx != currentIndex || shuffleEnabled {
            queue.remove(at: idx)
        }
        if let idx = shuffledQueue.firstIndex(where: { $0.playbackKey == track.playbackKey }) {
            shuffledQueue.remove(at: idx)
        }
    }

    // MARK: - Personal FM

    func startFM() {
        guard !isFMMode || !isPlaying else { return }
#if os(iOS)
        if SettingsManager.shared.homeRecommendationMode == .lx,
           LXSourceStore.shared.selectedSource == nil {
            ToastCenter.shared.show("请先在设置 → LX 音源中选择一个播放音源")
            return
        }
#endif
        recordRecent(.fm)
        isFMMode = true
        shuffleEnabled = false
        repeatMode = .off
        queue = []
        shuffledQueue = []
        playNextList = []
        currentIndex = -1
        source = .none
        Task { await fmAdvance() }
    }

    func fmNext() {
        guard isFMMode else { return }
        Task { await fmAdvance() }
    }

    func fmTrash() {
        guard isFMMode, let track = currentTrack else { return }
        Task {
            await fmAdvance()
#if os(iOS)
            guard SettingsManager.shared.homeRecommendationMode != .lx else { return }
#endif
            try? await NeteaseAPI.fmTrash(id: track.id)
        }
    }

    private func fmAdvance() async {
#if os(iOS)
        if SettingsManager.shared.homeRecommendationMode == .lx {
            guard LXSourceStore.shared.selectedSource != nil else {
                ToastCenter.shared.show("请先在设置 → LX 音源中选择一个播放音源")
                return
            }
            if fmUpcoming.isEmpty {
                let platform = SettingsManager.shared.homeRecommendationPlatform
                // 刚启动时推荐流偶尔返回空（登录态 / 网络尚未就绪），
                // 之前只能「换个平台再回来」才恢复，这里补几次短重试。
                for attempt in 0..<3 {
                    let tracks = (try? await LXCatalogService.recommendedTracks(platform: platform, limit: 30)) ?? []
                    if !tracks.isEmpty {
                        fmUpcoming = tracks
                        break
                    }
                    if attempt < 2 { try? await Task.sleep(for: .seconds(1)) }
                }
            }
            guard !fmUpcoming.isEmpty else {
                ToastCenter.shared.show("LX 漫游暂时没有歌曲，请检查网络或更换推荐平台")
                return
            }
            let track = fmUpcoming.removeFirst()
            startPlaying(track, indexUnchanged: true)
            return
        }
#endif
        if fmUpcoming.isEmpty {
            for attempt in 0..<3 {
                if let tracks = try? await NeteaseAPI.personalFM(), !tracks.isEmpty {
                    fmUpcoming = tracks
                    break
                }
                if attempt == 2 {
                    ToastCenter.shared.show(String(localized: "获取私人漫游数据失败"))
                    return
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
        guard !fmUpcoming.isEmpty else { return }
        let track = fmUpcoming.removeFirst()
        startPlaying(track, indexUnchanged: true)
        if fmUpcoming.count < 1 {
            if let more = try? await NeteaseAPI.personalFM() {
                fmUpcoming.append(contentsOf: more)
            }
        }
    }

    // MARK: - Advancing

    private func advanceToNext(userInitiated: Bool) {
        if isFMMode {
            Task { await fmAdvance() }
            return
        }
        if !playNextList.isEmpty {
            let track = playNextList.removeFirst()
            startPlaying(track, indexUnchanged: true)
            return
        }
        guard !activeQueue.isEmpty else { return }
        var idx = currentIndex + 1
        if idx >= activeQueue.count {
            guard repeatMode == .all else {
                if userInitiated {
                    ToastCenter.shared.show(String(localized: "已经是最后一首了"))
                } else {
                    isPlaying = false
                    // 队列自然播完：把进度归零再持久化，下次启动不会又停在
                    // 结尾位置（否则会显示成上一次听完时的进度）。
                    progress = 0
                    updateLyricsCursor(at: 0)
                    NowPlayingManager.shared.updateElapsed(0, rate: 0)
                    savePlaybackProgress()
                }
                return
            }
            idx = 0
        }
        currentIndex = idx
        startPlaying(activeQueue[idx])
    }

    private func handleItemEnded() {
        scrobbleIfNeeded(completed: true)
        if sleepTimer.consumeEndOfCurrentTrack() {
            progress = duration
            updateLyricsCursor(at: duration)
            pause()
            engine.replaceCurrentItem(with: nil)
            return
        }
        if repeatMode == .one, !isFMMode {
            resetListeningSession()
            if let track = currentTrack { beginListeningStart(track: track) }
            seek(to: 0)
            engine.play()
            isPlaying = true
            return
        }
        advanceToNext(userInitiated: false)
    }

    /// 第三方音源有时只保证「有 URL」：地址可能是 403、HTML 页面或读不了的流。
    /// 解析阶段无法验证，只能在播放器这里确认；失败或长时间没有进度就换源。
    private func observePlaybackFailure(track: Track, item: AVPlayerItem, url: URL, generation: Int) {
        itemStatusObservation = item.observe(\.status, options: [.new, .initial]) { [weak self] observed, _ in
            guard observed.status == .failed else { return }
            let reason = observed.error?.localizedDescription ?? "AVPlayer 无法加载音频"
            Task { @MainActor in
                self?.retryAfterBadSource(track: track, url: url, generation: generation, reason: reason)
            }
        }
        itemFailureObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: item, queue: .main
        ) { [weak self] note in
            let reason = (note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)?.localizedDescription
                ?? "播放中断"
            Task { @MainActor in
                self?.retryAfterBadSource(track: track, url: url, generation: generation, reason: reason)
            }
        }
        // 有些坏地址不报错，只是一直停在 0:00。12 秒还没有任何进度就当作这个地址不可用。
        playbackWatchdog?.cancel()
        playbackWatchdog = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 12_000_000_000)
            guard let self, !Task.isCancelled, generation == self.resolveGeneration else { return }
            let seconds = self.engine.currentTime().seconds
            let stalled = !(seconds.isFinite && seconds > 0.3)
            if self.engine.currentItem === item, self.isPlaying, stalled,
               self.currentTrack?.playbackKey == track.playbackKey {
                self.retryAfterBadSource(track: track, url: url, generation: generation,
                                         reason: "12 秒没有音频进度")
            }
        }
    }

    private func retryAfterBadSource(track: Track, url: URL, generation: Int, reason: String) {
        guard generation == resolveGeneration,
              currentTrack?.playbackKey == track.playbackKey else { return }
        // 已经播到结尾的「失败」是正常的结束抖动，不能把整首从头再放一遍。
        let seconds = engine.currentTime().seconds
        if seconds.isFinite, duration > 30, seconds > duration - 3 { return }
        let key = track.playbackKey
        let rejected = playbackRejects[key] ?? []
        // 每个地址最多让四轮换源；全都不行时保留原本的播放失败提示，避免死循环。
        guard rejected.count < 4, !rejected.contains(url.absoluteString) else { return }
        playbackRejects[key, default: []].insert(url.absoluteString)
        DiagnosticLogStore.shared.append(
            level: .warning, category: "播放换源",
            message: "《\(track.name)》当前音源不可用，正在换源",
            detail: "\(reason)\n地址主机：\(url.host ?? "-")"
        )
        ToastCenter.shared.show("音源返回的地址无法播放，正在换源重试")
        let resumeAt = progress > 3 ? progress : nil
        startPlaying(track, indexUnchanged: true, resumeAt: resumeAt,
                     preserveTrackQualityOverride: true)
    }

    // MARK: - Source resolution

    private func startPlaying(_ track: Track, indexUnchanged: Bool = false,
                              resumeAt: TimeInterval? = nil,
                              preserveTrackQualityOverride: Bool = false) {
        resolveTask?.cancel()
        lyricsTask?.cancel()
        translationTask?.cancel()
        let track = track.normalizedForLXPlayback()
        if !preserveTrackQualityOverride {
            trackQualityOverride = nil
        }
        // Capture the request for this track before launching the async
        // resolver. Reading `currentQuality` inside that task is racy: a fast
        // next/previous tap can replace the current track and its override
        // before the old task gets scheduled, making the new song inherit the
        // previous song's lossless request.
        let requestedQuality: AudioQuality = {
            let selected = currentQuality
#if os(iOS)
            // 实时人声分离依赖可处理的 PCM 流。无损 / 杜比等流挂音频 tap 可能直接无声，
            // 开启分离时按 320k 播放，保证分离始终生效。
            if SettingsManager.shared.vocalSeparationEnabled,
               Self.qualityNeedsTapDowngrade(selected) {
                return .exhigh
            }
#endif
            return selected
        }()
        // Stop and detach the previous item before starting an asynchronous
        // URL/lyric resolution. Otherwise a fast next/previous tap leaves the
        // old AVPlayerItem audible until the new source responds.
        scrobbleIfNeeded(completed: false)
        listeningAnchor = nil
        engine.pause()
        engine.replaceCurrentItem(with: nil)
        if let old = endObserver {
            NotificationCenter.default.removeObserver(old)
            endObserver = nil
        }
        if let old = itemFailureObserver {
            NotificationCenter.default.removeObserver(old)
            itemFailureObserver = nil
        }
        itemStatusObservation?.invalidate()
        itemStatusObservation = nil
        playbackWatchdog?.cancel()
        playbackWatchdog = nil
        currentTrack = track
        if resumeAt == nil || !indexUnchanged {
            recordRecentTrack(track)
        }
        progress = resumeAt ?? 0
        pendingSeek = resumeAt
        isRestoringSeek = false
        duration = track.duration
        // 已经接近结尾的旧进度不再续播，避免一打开就停在末尾或立刻跳下一首。
        if let resumeAt, track.duration > 0, resumeAt >= track.duration - 3 {
            progress = 0
            pendingSeek = nil
        }
        // 换歌时清掉上一首的定位状态，并把歌词时钟归零（续播会重新锚到恢复位置）。
        lyricsResyncTask?.cancel()
        lyricsResyncTask = nil
        lyricsSeekTarget = nil
        lyricsRequestID = UUID()
        // Seek completions belong to the previous AVItem/track. Do not let a
        // late completion unlock or consume a target for the new song.
        queuedSeekTarget = nil
        // 上一首未落地的 seek 回调也要执行完（多为 UI 状态复位），
        // 否则调用方的抑制标志会卡住。
        let staleSeekCompletions = queuedSeekCompletions
        queuedSeekCompletions = []
        staleSeekCompletions.forEach { $0() }
        seekGeneration &+= 1
        seekRetryCount = 0
        seekInFlight = false
        isScrubbing = false
        servedQuality = nil
        servedSourceLabel = nil
        servedQualityTrackKey = nil
        unblockSource = nil
        isTrial = false
        lyrics = nil
        // The new track starts from its remembered source (automatic when
        // none was saved); the previous track's resolved provider and any
        // in-flight source load do not carry over.
        lyricsSource = LyricsSource.saved(for: track.playbackKey)
        resolvedLyricsSource = nil
        lyricsSourceLoading = false
        resetListeningSession()
        isPlaying = true
        // Clearing `lyrics` re-feeds the cursor with no lines, which drops
        // the focus; the revision bump forces word-timed views to redraw.
        lyricsCursor.seekRevision &+= 1
        // Before the URL is even resolved: holds the bars still rather than
        // letting them fall back to the decorative animation for the moment it
        // takes to find out whether this source can be tapped.
        AudioSpectrum.shared.beginPreparing()
        resolveGeneration += 1
        let generation = resolveGeneration

        NowPlayingManager.shared.updateMetadata(for: track, duration: track.duration)
        persistState()

        resolveTask = Task { [weak self] in
            guard let self else { return }
            await self.resolveAndLoad(
                track,
                generation: generation,
                requestedQuality: requestedQuality
            )
        }
        lyricsTask = Task { [weak self] in
            guard let self else { return }
            await self.loadLyrics(for: track, generation: generation)
            // A lyric lookup that came back empty is often just a failed request: try again twice more.
            for delay in [2_500_000_000, 6_000_000_000] as [UInt64] {
                guard !Task.isCancelled, generation == self.resolveGeneration,
                      self.lyrics == nil || self.lyrics?.isEmpty == true else { return }
                try? await Task.sleep(nanoseconds: delay)
                guard !Task.isCancelled, generation == self.resolveGeneration else { return }
                await self.loadLyrics(for: track, generation: generation)
            }
        }
    }

    /// MP3（尤其 VBR）没有样本表：不做精确扫描时 AVPlayer 按字节估算
    /// seek 落点，落点误差会一直留在上报时间里，歌词随之与声音偏掉，
    /// 且每次 seek 偏得不一样。第三方音源的 URL 常常不带 .mp3 后缀
    /// （无扩展名或藏在查询串里），只看 pathExtension 会漏掉这类 MP3。
    private static func needsPreciseTiming(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if ext == "mp3" { return true }
        let knownContainers: Set<String> = ["m4a", "mp4", "aac", "flac", "ogg", "opus",
                                            "wav", "aiff", "m3u8", "m4s", "ts"]
        if knownContainers.contains(ext) { return false }
        let text = url.absoluteString.lowercased()
        if text.contains(".mp3") { return true }
        guard ext.isEmpty else { return false }
        // 无扩展名且串里也没有已知容器后缀：按可能的 MP3 处理。
        return !knownContainers.contains { text.contains(".\($0)") }
    }

    private func resolveAndLoad(_ track: Track, generation: Int,
                                requestedQuality: AudioQuality) async {
        guard !Task.isCancelled, generation == resolveGeneration else { return }
        // 每次重新解析都从「未在续播窗口」开始，避免上一次失败的 seek 让标志位卡住。
        isRestoringSeek = false
        // 同一首歌 30 秒内被反复解析时强制停下：试听/解密每次都是新地址，URL 去重会失效。
        let burstKey = track.playbackKey
        let burstNow = Date()
        var recentResolves = resolveBursts[burstKey] ?? []
        recentResolves.removeAll { burstNow.timeIntervalSince($0) > 30 }
        recentResolves.append(burstNow)
        resolveBursts[burstKey] = recentResolves
        if resolveBursts.count > 50 {
            resolveBursts = resolveBursts.filter { _, stamps in
                stamps.contains { burstNow.timeIntervalSince($0) <= 30 }
            }
        }
        if recentResolves.count > 6 {
            DiagnosticLogStore.shared.append(
                level: .error, category: "播放音源",
                message: "《\(track.name)》30 秒内反复解析 \(recentResolves.count) 次，已停止自动换源",
                detail: "试听/解密地址每次都不同，URL 去重失效；请检查音源或稍后手动重播。"
            )
            ToastCenter.shared.show("音源反复返回试听片段，已停止自动换源")
            isPlaying = false
            return
        }
        let resolveStartedAt = Date()
        let quality = requestedQuality.rawValue
#if os(macOS)
        let isLXCatalogTrack = track.source != nil
#endif
        var resolvedURL: URL?
        var biliAudioDash: BiliDashTrack?
        var servedByLXQuality: String?
        var servedBySourceLabel: String?
        var servedByPlatform: String?
#if os(macOS)
        var data: SongURLData?
#endif

#if os(iOS)
        // Prefer a matching account source in automatic mode. If it fails,
        // automatic mode falls back to the enabled LX sources.
        if let local = DownloadManager.shared.record(for: track),
           FileManager.default.fileExists(atPath: local.fileURL.path) {
            resolvedURL = local.fileURL
            servedByLXQuality = local.quality
            servedBySourceLabel = "本地下载"
        } else if (track.source ?? "").lowercased() == "bili" {
            // Bilibili "listen" mode: the video's audio stream plays through the
            // same player as every other song.
            do {
                let cookie = BilibiliSessionStore.shared.cookie
                // Listening only needs the cid and the audio streams: two small requests instead of the full
                // video page plus its subtitle lookup.
                let bvid = track.sourceMetadata["bvid"] ?? ""
                let cid = try await BilibiliAPI.shared.firstCID(bvid: bvid, cookie: cookie)
                let audio = try await BilibiliAPI.shared.audioPlayback(bvid: bvid, cid: cid, cookie: cookie)
                resolvedURL = audio.url
                biliAudioDash = audio.dash
                servedByLXQuality = audio.quality.title
                servedBySourceLabel = "哔哩哔哩"
            } catch {
                guard !Task.isCancelled, generation == resolveGeneration else { return }
                ToastCenter.shared.show("《\(track.name)》音频读取失败：\(error.localizedDescription)")
                isPlaying = false
                return
            }
        } else {
            let sourceValue = (track.source ?? track.sourceMetadata["source"] ?? "")
                .lowercased()
            let isNativeNetease = sourceValue.isEmpty || ["wy", "163", "netease",
                                                           "neteasecloudmusic", "cloudmusic"].contains(sourceValue)
            let isQQMusic = ["tx", "qq", "qqmusic", "qq-music"].contains(sourceValue)
            let isKugou = ["kg", "kugou"].contains(sourceValue)
            // Migu's public listen route needs no account.
            let isMigu = ["mg", "migu"].contains(sourceValue)
            let isKuwo = ["kw", "kuwo"].contains(sourceValue)
            // Qishui uses its own car protocol. Public reads work anonymously;
            // a signed-in VIP account unlocks full tracks of protected songs.
            let isQishui = ["sd", "qishui", "soda", "sodamusic", "soda-music"].contains(sourceValue)
            let playbackMode = SettingsManager.shared.playbackSourceMode
            let hasOfficialAccount = (isNativeNetease && MeloXNeteaseDirectClient.shared.isLoggedIn)
                || (isQQMusic && QQMusicSessionStore.shared.isLoggedIn)
                || (isKugou && KugouSessionStore.shared.isLoggedIn)
                || isMigu
                || isKuwo
                || isQishui
            let hasLXSource = !LXSourceStore.shared.playbackSources.isEmpty
            // Automatic mode with an enabled LX source goes to the source first (one fast request); the account is
            // only the fallback. Probing the account first cost seconds and often could not deliver the top tiers.
            // Qishui is not an LX platform: its own resolver must run first.
            let thirdPartyFirst = playbackMode == .automatic && hasLXSource && !isQishui
            guard hasLXSource || (playbackMode != .thirdParty && hasOfficialAccount) else {
                guard generation == resolveGeneration else { return }
                ToastCenter.shared.show("请先登录账号或在设置 → LX 音源中选择播放音源")
                isPlaying = false
                return
            }
            // 自动模式：账号只能给出比所选音质低的档位（例如非会员选了环绕声 / 母带，只拿到 320k）时，
            // 先记下账号的结果，再向三方音源要所选音质；三方没有更好的才用回账号的结果。
            var officialFallback: OfficialAudio?
            if playbackMode != .thirdParty, hasOfficialAccount, !thirdPartyFirst,
               let official = await resolveOfficialAudio(
                for: track, quality: requestedQuality
               ) {
                if official.isPreview, hasLXSource {
                    // 汽水会员歌官方只给 60 秒试听：先留着兜底，优先向第三方要完整版。
                    officialFallback = official
                    servedByLXQuality = official.quality
                    servedBySourceLabel = official.sourceLabel
                    DiagnosticLogStore.shared.append(
                        level: .warning, category: "汽水音源",
                        message: "官方只有试听，尝试第三方完整音源",
                        detail: "《\(track.name)》\(track.artistNames) · 会员歌=\(track.isVIP)"
                    )
                } else {
                    resolvedURL = official.url
                    servedByLXQuality = official.quality
                    servedBySourceLabel = official.sourceLabel
                    if playbackMode == .automatic, hasLXSource,
                       let servedRank = Self.qualityRank(official.quality),
                       let wantedRank = Self.qualityRank(requestedQuality.lxType), servedRank > wantedRank {
                        officialFallback = official
                        resolvedURL = nil
                    }
                }
            }

            let previewFallback = officialFallback?.isPreview == true
            // Account-only mode normally never leaves the account. A free account playing a
            // VIP song may opt in (Settings) to a third-party source, with a notice.
            let isVIPSong = track.isVIP || track.fee == 4
            let accountIsVIP = isNativeNetease ? AccountStore.shared.hasActiveVIP
                : (isQQMusic ? (QQMusicSessionStore.shared.isVIP == true)
                   : (isKugou ? KugouSessionStore.shared.isVIP : false))
            let vipFallbackAllowed = playbackMode == .official && resolvedURL == nil && isVIPSong
                && !accountIsVIP && hasLXSource
                && UserDefaults.standard.bool(forKey: "moumusic.vipThirdPartyFallback")
            if vipFallbackAllowed {
                ToastCenter.shared.show("当前账号不是会员，正在使用第三方音源播放会员歌曲")
            } else if resolvedURL == nil, playbackMode == .official, isVIPSong, !accountIsVIP, !previewFallback {
                ToastCenter.shared.show("会员歌曲需要会员账号；可在设置里开启「账号模式下用第三方音源播放会员歌曲」")
            }

            if resolvedURL == nil, playbackMode != .official || vipFallbackAllowed || previewFallback, hasLXSource {
            do {
                var resolved: LXUserAPIService.ResolvedURL?
                var lastError: Error?
                var rejectedPreviewURLs = previewRejects[track.playbackKey] ?? []
                rejectedPreviewURLs.formUnion(playbackRejects[track.playbackKey] ?? [])
                // A signed source URL can expire or fail once while the
                // provider is waking up. Retry the same track once before
                // reporting a playback failure; advancing the queue here
                // would make an intermittent QQ result look like a wrong song.
                // A few third-party endpoints return a 30-second audition
                // URL even when asked for Atmos/Master. Probe the resulting
                // asset before handing it to AVPlayer, then ask the remaining
                // enabled source candidates for a full-length stream.
                for attempt in 0..<4 {
                    guard !Task.isCancelled, generation == resolveGeneration else { return }
                    do {
                        let candidate = try await LXUserAPIService.shared.resolveMusicURL(
                            for: track,
                            quality: quality,
                            excludingURLs: rejectedPreviewURLs,
                            forceThirdParty: vipFallbackAllowed || previewFallback
                        )
                        // Preview clips are caught after playback starts (see the duration check below), not by a
                        // network probe that used to delay every start by up to 4 s.
                        resolved = candidate
                        break
                    } catch {
                        lastError = error
                        if attempt < 3 {
                            try? await Task.sleep(for: .milliseconds(350))
                        }
                    }
                }
                guard let resolved else {
                    throw lastError ?? LXUserAPIService.LXError.resolveFailed([])
                }
                resolvedURL = resolved.url
                servedByLXQuality = resolved.quality
                servedBySourceLabel = "LX 第三方音源"
                servedByPlatform = resolved.platform
                if let officialFallback, !officialFallback.isPreview,
                   let officialRank = Self.qualityRank(officialFallback.quality),
                   let thirdRank = Self.qualityRank(resolved.quality), thirdRank >= officialRank {
                    // The third-party source did not beat the account's tier: keep the account stream.
                    resolvedURL = officialFallback.url
                    servedByLXQuality = officialFallback.quality
                    servedBySourceLabel = officialFallback.sourceLabel
                    servedByPlatform = nil
                }
                // Only the account-mode fallback is worth a notice: with a third-party source chosen
                // on purpose, "会员歌曲将通过第三方音源播放" is just noise.
                if previewFallback {
                    ToastCenter.shared.show("汽水只提供试听，已用第三方音源播放完整版")
                } else if vipFallbackAllowed, track.isVIP,
                   UserDefaults.standard.object(forKey: "moumusic.vipReminder") as? Bool ?? true {
                    ToastCenter.shared.show("会员歌曲，已通过第三方音源播放")
                }
            } catch {
                guard !Task.isCancelled, generation == resolveGeneration else { return }
                var rescue = officialFallback
                if rescue == nil, thirdPartyFirst, hasOfficialAccount {
                    rescue = await resolveOfficialAudio(for: track, quality: requestedQuality)
                }
                if let officialFallback = rescue {
                    // Nothing better than the account's own tier was found: play that.
                    resolvedURL = officialFallback.url
                    servedByLXQuality = officialFallback.quality
                    servedBySourceLabel = officialFallback.sourceLabel
                } else {
                consecutiveFailures += 1
                DiagnosticLogStore.shared.append(
                    level: .error,
                    category: "Playback",
                    message: "播放失败",
                    detail: error.localizedDescription
                )
                ToastCenter.shared.show("《\(track.name)》播放失败：\(error.localizedDescription)")
                // A source-level error is not fixed by immediately trying five
                // more queue entries. Keep the current song visible so the user
                // can adjust the source or retry after reading the real error.
                isPlaying = false
                return
                }
            }
            }
        }
#else
        if resolvedURL == nil, !isLXCatalogTrack {
            // MeloX playback chain: requested tier first, then lower tiers,
            // skipping tiers the song has no file for; signed-out playback
            // falls back to the official outer link inside the chain.
            data = try? await NeteaseAPI.officialPlaybackURL(
                for: track, quality: requestedQuality
            )
            if let urlString = data?.url {
                resolvedURL = URL(string: urlString.replacingOccurrences(of: "http://", with: "https://"))
            }
        }
        guard generation == resolveGeneration else { return }

        // Keep the legacy desktop-only fallback isolated from iOS. iOS must
        // never silently turn a failed source request into a Kuwo URL.
        if resolvedURL == nil || data?.freeTrialInfo != nil, SettingsManager.shared.enableUnblock {
            if let unblocked = await UnblockService.resolve(track) {
                guard generation == resolveGeneration else { return }
                resolvedURL = unblocked.url
                unblockSource = unblocked.source
                data = nil
                ToastCenter.shared.show(String(localized: "已使用第三方音源：\(unblocked.source)"))
            }
        }
#endif

        guard generation == resolveGeneration else { return }

        guard let url = resolvedURL else {
            consecutiveFailures += 1
            let reason = track.playability(privilege: nil,
                                           isLoggedIn: AccountStore.shared.isLoggedIn,
                                           vipType: AccountStore.shared.vipType).reason
            let detail = reason ?? (lastOfficialFailure.isEmpty ? nil : "账号音源未返回完整音频（\(String(lastOfficialFailure.prefix(80)))）")
            ToastCenter.shared.show(String(localized: "《\(track.name)》无法播放\(detail.map { "：\($0)" } ?? "")"))
            if consecutiveFailures < 5 {
                advanceToNext(userInitiated: false)
            } else {
                isPlaying = false
            }
            return
        }

        consecutiveFailures = 0
#if os(iOS)
        // Do not publish the requested/provider-advertised tier yet.  Some
        // sources return an Atmos/Master capability label for a URL that is
        // actually ordinary Hi-Res or even 320K.  The player UI will receive
        // the verified result after AVFoundation has loaded the audio track.
        servedQuality = nil
        servedSourceLabel = servedBySourceLabel
        servedQualityTrackKey = nil
#else
        servedQuality = servedByLXQuality ?? data?.level
        servedQualityTrackKey = track.playbackKey
        if data?.freeTrialInfo != nil {
            isTrial = true
            ToastCenter.shared.show(String(localized: "VIP 歌曲，当前为试听片段"))
        }
#endif

        // Resolve the asset's audio track before the item goes live: an audio mix
        // attached after playback starts is silently ignored, so the spectrum tap
        // has to be spliced in here or not at all. Sources that refuse byte-range
        // requests never resolve a track — those play untapped and the UI falls
        // back to its decorative animation.
        let asset: AVURLAsset
        if (track.source ?? "").lowercased() == "bili" {
            let biliUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"
#if os(iOS)
            // Listen mode plays the DASH audio as audio-only HLS (like the video player does): a raw .m4s URL
            // handed to AVPlayer often never loads (time stays at 0:00), and gives no real duration or seeking.
            if let biliAudioDash {
                asset = BiliHLSLoader.audioAsset(for: biliAudioDash, userAgent: biliUserAgent)
            } else {
                asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": [
                    "Referer": "https://www.bilibili.com/", "User-Agent": biliUserAgent]])
            }
#else
            asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": [
                "Referer": "https://www.bilibili.com/", "User-Agent": biliUserAgent]])
#endif
        } else {
            // Precise timing only for MP3 (VBR seeks otherwise land on an estimated byte offset and the
            // lyrics drift); on other remote formats it makes AVPlayer scan the stream first, which froze
            // loading and fast scrubbing.
            if Self.needsPreciseTiming(url) {
                asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            } else {
                asset = AVURLAsset(url: url)
            }
        }
        // Start streaming immediately: AVPlayer buffers while it plays. The audio track is
        // probed in the background afterwards (spectrum tap + verified quality) instead of
        // delaying the first sound.
        guard generation == resolveGeneration else { return }

#if os(iOS)
        servedQualityMeasured = false
        servedQuality = verifiedServedQuality(
            providerQuality: servedByLXQuality,
            audioTrack: nil
        )
        servedQualityTrackKey = track.playbackKey
        NowPlayingManager.shared.updateResolvedQuality(servedQuality, for: track)
#endif

        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 0
        AudioSpectrum.shared.markUntappable()

        if let old = endObserver {
            NotificationCenter.default.removeObserver(old)
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleItemEnded()
            }
        }
        // A pause fade still running from the previous track must not leave the gain low.
        fadeTask?.cancel()
        engine.volume = 1
        engine.replaceCurrentItem(with: item)
        let seekPosition = pendingSeek
        pendingSeek = nil
        if let seekPosition, seekPosition > 0 {
            // 续播/切音质后需要从保存的位置继续。先定位、后放声：如果先
            // playImmediately，在线流会先从 0 秒出声再跳到续播位置，歌词就会
            // 先跟着开头走再跳行，看起来正是「歌词和声音对不上」。
            // 定位用 0.5s 容差快速落地；落地后以引擎实际位置为准
            // 重新锚定歌词（无限容差的落点可与请求位置差数秒，
            // 按请求位置算歌词会整段偏掉）。
            engine.automaticallyWaitsToMinimizeStalling = false
            isRestoringSeek = true
            // 续播：引擎在 seek 生效前一直报 0 秒，先把歌词乐观锚在恢复位置，
            // 落地后由 resync 复核。
            beginLyricsSeek(to: seekPosition)
            let gate = PlaybackStartGate()
            let startPlayback: @MainActor (Bool) -> Void = { [weak self] seekLanded in
                guard let self, gate.take(),
                      generation == self.resolveGeneration,
                      self.engine.currentItem === item else { return }
                self.isRestoringSeek = false
                self.engine.playImmediately(atRate: self.playbackRate)
                if seekLanded {
                    let landed = self.engine.currentTime().seconds
                    if landed.isFinite {
                        self.lyricsSeekTarget = nil
                        self.progress = landed
                        self.updateLyricsCursor(at: landed)
                        self.scheduleLyricsResync()
                        return
                    }
                }
                // 兜底放声时 seek 可能还没落地：歌词继续停在恢复位置，
                // 采样环会在引擎走近目标（或兜底时限）后交还。
                self.updateLyricsCursor(at: self.lyricsSeekTarget?.target ?? self.progress)
            }
            engine.seek(to: CMTime(seconds: seekPosition, preferredTimescale: 600),
                        toleranceBefore: CMTime(seconds: 0.5, preferredTimescale: 600),
                        toleranceAfter: CMTime(seconds: 0.5, preferredTimescale: 600)) { finished in
                Task { @MainActor in startPlayback(finished) }
            }
            // 流尚未就绪时 seek 回调可能迟迟不来：到点兜底照常放声。
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                startPlayback(false)
            }
        } else {
            // Pure online streaming: start as soon as the first data arrives instead of
            // waiting for AVPlayer to buffer ahead; nothing is written to disk.
            engine.automaticallyWaitsToMinimizeStalling = false
            fadeTask?.cancel()
            if fadeEnabled { engine.volume = 0 }
            engine.playImmediately(atRate: playbackRate)
            fadeVolume(to: 1, duration: 0.6)
        }
        isPlaying = true
        // 条目就绪前排队的 seek 回调（无条目时 seek 记下的）在放声时执行完，
        // 避免调用方的抑制状态一直挂着。
        if !queuedSeekCompletions.isEmpty {
            let completions = queuedSeekCompletions
            queuedSeekCompletions = []
            completions.forEach { $0() }
        }
        observePlaybackFailure(track: track, item: item, url: url, generation: generation)

        let providerQualitySnapshot = servedByLXQuality
        let sourceLabelSnapshot = servedBySourceLabel
        let servedPlatformSnapshot = servedByPlatform
        let resolveSeconds = Date().timeIntervalSince(resolveStartedAt)
        let urlHost = url.host ?? "-"
        let urlExtension = url.pathExtension.isEmpty ? "-" : url.pathExtension.lowercased()
        Task { [weak self, weak item] in
            guard let self else { return }
            let probed = await self.loadAudioTrack(from: asset, timeout: 6)
            guard generation == self.resolveGeneration, let item, self.engine.currentItem === item else { return }
#if os(iOS)
            // The label comes from the stream itself: codec, sample rate, channel count and data rate of
            // the track AVFoundation decodes. A tier the source claims is only shown when those facts
            // support it; when the track cannot be read at all the source's own label stays (unverified).
            let measured = await Self.measuredQuality(claimed: providerQualitySnapshot, track: probed)
            // AVFoundation often cannot read a streamed FLAC in time: then read the file header itself.
            let fileTier: String? = measured == nil
                ? await RemoteAudioInspector.measuredQuality(of: url, duration: track.duration) : nil
            // When the file cannot be measured and the source gave no label, the file name still says a lot (QQ
            // prefixes every tier, .flac is lossless).
            let providerUnknown = providerQualitySnapshot == nil || AudioQuality.isUnknownResolvedQuality(providerQualitySnapshot ?? "")
            let urlTier = providerUnknown ? Self.tierFromURL(url) : nil
            let shown = measured ?? fileTier ?? urlTier ?? providerQualitySnapshot
            guard generation == self.resolveGeneration, self.engine.currentItem === item else { return }
            self.servedQualityMeasured = (measured != nil || fileTier != nil)
            self.servedQuality = shown
            self.servedQualityTrackKey = track.playbackKey
            // One log entry per played song: what was asked, what the source said, what the file really is.
            let facts: StreamFacts? = await {
                guard let probed else { return nil }
                return await Self.streamFacts(of: probed)
            }()
            func fourCC(_ value: UInt32) -> String {
                let bytes = [24, 16, 8, 0].map { UInt8((value >> UInt32($0)) & 0xFF) }
                let text = String(bytes: bytes, encoding: .ascii) ?? ""
                return text.trimmingCharacters(in: .whitespaces).isEmpty ? String(value) : text
            }
            let factsLine = facts.map {
                "\(fourCC($0.format)) · \(Int($0.sampleRate)) Hz · \($0.bits > 0 ? "\($0.bits) bit · " : "")\($0.channels) 声道 · \(Int($0.bitrate / 1000)) kbps"
            } ?? "无法读取（沿用音源标签）"
            let requestedLabel = requestedQuality.platformLabel(track.source)
            let usedLabel = shown.flatMap(AudioQuality.init(lxType:))?.platformLabel(track.source) ?? (shown ?? "未知")
            let wasDowngraded: Bool = {
                guard let wantedRank = Self.qualityRank(requestedQuality.lxType),
                      let gotRank = Self.qualityRank(shown) else { return false }
                return gotRank > wantedRank
            }()
            // A played file that is longer / shorter than the catalogue entry is another version of the song:
            // lyrics written for the original then run early or late. Say so in the log.
            let audioSeconds = (try? await asset.load(.duration))?.seconds ?? 0
            let audioLengthLine: String = {
                guard audioSeconds.isFinite, audioSeconds > 0 else { return "时长：音频未读到" }
                let catalogue = track.duration
                let gap = catalogue > 0 ? audioSeconds - catalogue : 0
                let note = abs(gap) > 2.5 ? "（相差 \(String(format: "%+.1f", gap)) 秒：可能是另一个版本，歌词可能对不上）" : ""
                return String(format: "时长：音频 %.1f 秒 / 歌曲信息 %.1f 秒", audioSeconds, catalogue) + note
            }()
            let ownPlatform = (track.source ?? track.sourceMetadata["source"] ?? "wy").lowercased()
            // A 30-second clip for a full-length song is a preview: remember the URL and resolve again.
            if audioSeconds.isFinite, audioSeconds > 0, audioSeconds <= 35, track.duration >= 60,
               (self.previewRejects[track.playbackKey]?.count ?? 0) < 3 {
                self.previewRejects[track.playbackKey, default: []].insert(url.absoluteString)
                DiagnosticLogStore.shared.append(
                    level: .warning, category: "播放音源",
                    message: "检测到试听片段，准备换源",
                    detail: [
                        "歌曲：\(track.name) · \(track.artistNames)",
                        String(format: "音频实际时长：%.1f 秒", audioSeconds),
                        "曲库时长：\(Int(track.duration)) 秒",
                        "来源：\(sourceLabelSnapshot ?? "-")",
                        "地址：\(urlHost) · .\(urlExtension)",
                    ].joined(separator: "\n")
                )
                ToastCenter.shared.show("音源返回的是试听片段，正在换源重试")
                self.startPlaying(track, indexUnchanged: true, resumeAt: nil, preserveTrackQualityOverride: true)
                return
            }
            // The audio came from another platform and is not the same length as this song's own entry: lyrics from
            // the song's platform are timed for a different cut. Take them from the platform that served the audio.
            if let served = servedPlatformSnapshot, served != ownPlatform, audioSeconds.isFinite, audioSeconds > 0,
               abs(audioSeconds - track.duration) > 0.25 {
                Task { [weak self] in await self?.realignLyrics(for: track, servedPlatform: served, generation: generation) }
            }
            let platformNote: String = {
                guard let served = servedPlatformSnapshot, served != ownPlatform else { return "" }
                return "（这首歌在\(ownPlatform)没有该音质，音频取自 \(served) 平台的同一首歌）"
            }()
            DiagnosticLogStore.shared.append(
                level: wasDowngraded ? .warning : .info,
                category: "播放音质",
                message: "\(track.name) → \(usedLabel)\(wasDowngraded ? "（已降级）" : "")",
                detail: [
                    "歌曲：\(track.name) · \(track.artistNames)",
                    "平台：\(track.source ?? "wy")　来源：\(sourceLabelSnapshot ?? "-")" + platformNote,
                    "播放模式：\(SettingsManager.shared.playbackSourceMode.rawValue)",
                    "请求音质：\(requestedLabel)",
                    "音源返回标签：\(providerQualitySnapshot ?? "无")",
                    "文件实测：\(factsLine)",
                    "文件头实测：\(fileTier ?? "无")",
                    "实际使用：\(usedLabel)",
                    "地址：\(urlHost) · .\(urlExtension)",
                    String(format: "解析耗时：%.2f 秒", resolveSeconds),
                    audioLengthLine,
                ].joined(separator: "\n")
            )
            let wanted = self.currentQuality
            let spatial: [AudioQuality] = [.master, .atmos, .dolby, .surround]
            let served = (self.servedQuality ?? "").lowercased()
            let servedSpatial = ["atmos", "dolby", "surround", "master", "sky", "jyeffect", "jymaster", "spatial"].contains { served.contains($0) }
            // "音质降级时提示" in settings turns this notice off (the log entry and the picker still say it).
            if spatial.contains(wanted), !served.isEmpty, !servedSpatial,
               UserDefaults.standard.object(forKey: "moumusic.qualityDowngradeNotice") as? Bool ?? true {
                ToastCenter.shared.show("这首歌没有「\(wanted.displayName)」音源（需歌曲本身提供且账号有对应会员），已按 \(served) 播放")
            }
            NowPlayingManager.shared.updateResolvedQuality(self.servedQuality, for: track)
#endif
            // The spectrum tap is decoration: attach it only to plain stereo lossy streams. On lossless /
            // hi-res / multichannel audio a tap can leave playback silent.
            if let probed, await Self.spectrumTapIsSafe(for: probed),
               let mix = AudioSpectrum.shared.makeAudioMix(for: probed) {
                item.audioMix = mix
            }
        }

        beginListeningStart(track: track)

#if os(macOS)
        if let time = data?.time, time > 0 {
            duration = TimeInterval(time) / 1000
            NowPlayingManager.shared.updateMetadata(for: track, duration: duration)
        }
#endif
    }

#if os(iOS)
    /// Quality probing is a UI hint, not playback itself. A stalled account
    /// endpoint must not keep the picker spinning for the full playback
    /// timeout. All callers also cancel the losing task after the first result.
    private nonisolated static func withQualityProbeTimeout<T: Sendable>(
        operation: @escaping @Sendable () async -> T?
    ) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            // No timeout: quality detection simply waits for the source to answer.
            group.addTask { await operation() }
            let result = await group.next() ?? nil
            group.cancelAll()
            return result
        }
    }

    /// Resolve a full-length provider URL using the account belonging to the
    /// track's catalogue. The returned quality is the provider's response.
    private var lastOfficialFailure = ""

    /// Position in the highest-to-lowest quality order (smaller = better); nil for unknown labels.
    private static func qualityRank(_ lxType: String?) -> Int? {
        guard let lxType, let quality = AudioQuality(lxType: lxType) else { return nil }
        return AudioQuality.allCases.firstIndex(of: quality)
    }

    private func resolveOfficialAudio(for track: Track, quality: AudioQuality) async -> OfficialAudio? {
        lastOfficialFailure = ""
        let source = (track.source ?? track.sourceMetadata["source"] ?? "").lowercased()
        let requestedCandidates = qualityCandidates(startingAt: quality)

        if ["sd", "qishui", "soda", "sodamusic", "soda-music"].contains(source) {
            let trackID = track.sourceMetadata["songmid"]
                ?? track.sourceMetadata["songId"]
                ?? String(track.id)
            do {
                let audio = try await QishuiPlayback.resolve(trackID: trackID,
                                                             lxQuality: quality.lxType,
                                                             expectedDuration: track.duration)
                // 汽水的每个档位都是 CENC 加密媒体，这里解密成本地文件再交给播放器。
                let playable = try await QishuiPlayback.playableURL(for: audio, trackID: trackID)
                if audio.needsDecryption {
                    let attributes = try? FileManager.default.attributesOfItem(atPath: playable.path)
                    let bytes = (attributes?[.size] as? Int) ?? 0
                    DiagnosticLogStore.shared.append(
                        level: .info, category: "汽水音源",
                        message: "《\(track.name)》已解密为本地音频",
                        detail: "\(audio.quality) \(bytes / 1024) KB"
                    )
                }
                return OfficialAudio(url: playable,
                                     quality: audio.quality,
                                     sourceLabel: audio.preview ? "汽水音乐（试听）" : "汽水音乐",
                                     isPreview: audio.preview)
            } catch {
                lastOfficialFailure = error.localizedDescription
                DiagnosticLogStore.shared.append(
                    level: .warning, category: "汽水音源",
                    message: "《\(track.name)》取流失败",
                    detail: "id=\(trackID) \(error.localizedDescription)"
                )
                return nil
            }
        }

        if source.isEmpty || ["wy", "163", "netease", "neteasecloudmusic", "cloudmusic"].contains(source),
           MeloXNeteaseDirectClient.shared.isLoggedIn {
            await AccountStore.shared.ensureVIPInfo()
            // MeloX playback chain: the requested tier first, then lower
            // tiers, skipping tiers the song's resource table rules out.
            // A tier counts only with a complete (non-trial) URL, so a
            // downgraded or preview answer never pre-empts the fallback
            // sources; the served tier is labeled from the response.
            do {
                if let data = try await NeteaseAPI.officialPlaybackURL(
                    for: track, quality: quality
                ), let rawURL = data.url, let url = validAudioURL(rawURL) {
                    guard data.time <= 0 || track.duration <= 0
                        || TimeInterval(data.time) / 1000 >= max(45, track.duration * 0.65) else {
                        lastOfficialFailure = "官方账号只返回试听片段（返回时长 \(data.time / 1000)s / 歌曲时长 \(Int(track.duration))s）"
                        return nil
                    }
                    return OfficialAudio(
                        url: url,
                        quality: NeteaseAPI.officialQuality(for: data)?.lxType ?? "unknown",
                        sourceLabel: "网易云官方账号音源"
                    )
                }
                lastOfficialFailure = "官方账号没有返回可播放地址"
            } catch {
                lastOfficialFailure = error.localizedDescription
            }
            return nil
        }

        if ["tx", "qq", "qqmusic", "qq-music"].contains(source),
           QQMusicSessionStore.shared.isLoggedIn,
           let cookie = QQMusicSessionStore.shared.cookie {
            let songMid = track.sourceMetadata["songmid"] ?? String(track.id)
            let mediaMid = track.sourceMetadata["strMediaMid"]?.isEmpty == false
                ? track.sourceMetadata["strMediaMid"]
                : track.sourceMetadata["media_mid"]
            var attempted = Set<String>()
            for candidate in requestedCandidates {
                let token = qqQualityToken(for: candidate)
                guard attempted.insert(token).inserted,
                      let resolved = try? await QQMusicAPI.shared.musicURL(
                        songMid: songMid, mediaMid: mediaMid, quality: token, cookie: cookie
                      ),
                      let actual = AudioQuality(lxType: resolved.quality) else { continue }
                return OfficialAudio(
                    url: resolved.url,
                    quality: actual.lxType,
                    sourceLabel: "QQ 音乐官方账号音源"
                )
            }
        }

        if ["kg", "kugou"].contains(source),
           KugouSessionStore.shared.isLoggedIn,
           let cookie = KugouSessionStore.shared.cookie,
           let hash = track.sourceMetadata["hash"] ?? track.sourceMetadata["Hash"], !hash.isEmpty {
            let albumID = track.sourceMetadata["albumId"]
            let albumAudioID = track.sourceMetadata["albumAudioId"]
                ?? track.sourceMetadata["albumAudioID"]
                ?? track.sourceMetadata["mixsongid"]
            var attempted = Set<String>()
            for candidate in requestedCandidates {
                let token = candidate.lxType
                guard attempted.insert(token).inserted,
                      let resolved = try? await KugouAPI.shared.musicURL(
                        hash: hash, quality: token, cookie: cookie,
                        albumID: albumID, albumAudioID: albumAudioID
                      ),
                      let actual = AudioQuality(lxType: resolved.quality) else { continue }
                return OfficialAudio(
                    url: resolved.url,
                    quality: actual.lxType,
                    sourceLabel: "酷狗音乐官方账号音源"
                )
            }
        }

        if ["mg", "migu"].contains(source) {
            let copyrightId = track.sourceMetadata["copyrightId"] ?? ""
            if !copyrightId.isEmpty {
                var attempted = Set<String>()
                for candidate in requestedCandidates {
                    let token = candidate.lxType
                    guard attempted.insert(token).inserted,
                          let resolved = try? await MiguAPI.shared.musicURL(
                            copyrightId: copyrightId, contentId: nil, quality: token
                          ),
                          let actual = AudioQuality(lxType: resolved.quality) else { continue }
                    return OfficialAudio(
                        url: resolved.url,
                        quality: actual.lxType,
                        sourceLabel: "咪咕音乐官方接口"
                    )
                }
            }
        }

        if ["kw", "kuwo"].contains(source),
           let songID = track.sourceMetadata["songmid"], !songID.isEmpty {
            var attempted = Set<String>()
            for candidate in requestedCandidates {
                let token = candidate.lxType
                guard attempted.insert(token).inserted,
                      let resolved = try? await KuwoAPI.shared.musicURL(songID: songID, quality: token),
                      let actual = AudioQuality(lxType: resolved.quality) else { continue }
                return OfficialAudio(
                    url: resolved.url,
                    quality: actual.lxType,
                    sourceLabel: "酷我音乐官方接口"
                )
            }
        }

        return nil
    }

    /// Probe the authenticated provider instead of advertising a fixed list
    /// of labels. This keeps the quality picker honest: VIP-only tiers and
    /// unavailable Hi-Res variants are omitted, and a provider downgrade is
    /// represented by the quality returned by its API.
    private func officialQualityNames(for track: Track) async -> [String] {
        let source = (track.source ?? track.sourceMetadata["source"] ?? "").lowercased()
        var available: [String] = []

        func append(_ quality: AudioQuality) {
            if !available.contains(quality.lxType) {
                available.append(quality.lxType)
            }
        }

        if ["tx", "qq", "qqmusic", "qq-music"].contains(source),
           let cookie = QQMusicSessionStore.shared.cookie {
            let songMid = track.sourceMetadata["songmid"] ?? String(track.id)
            let mediaMid = track.sourceMetadata["strMediaMid"]?.isEmpty == false
                ? track.sourceMetadata["strMediaMid"]
                : track.sourceMetadata["media_mid"]
            let results = await withTaskGroup(of: String?.self) { group in
                for requested in ["jymaster", "flac24bit", "atmos", "dolby", "flac", "320k", "128k"] {
                    group.addTask {
                        guard let resolved = await Self.withQualityProbeTimeout(operation: {
                            try? await QQMusicAPI.shared.musicURL(
                                songMid: songMid,
                                mediaMid: mediaMid,
                                quality: requested,
                                cookie: cookie
                            )
                        }),
                        ["http", "https"].contains(resolved.url.scheme?.lowercased()) else {
                            return nil
                        }
                        return AudioQuality(lxType: resolved.quality)?.lxType
                    }
                }
                var values: [String] = []
                for await value in group {
                    if let value { values.append(value) }
                }
                return values
            }
            for result in results {
                if let quality = AudioQuality(lxType: result) {
                    append(quality)
                }
            }
        }

        if ["kg", "kugou"].contains(source),
           let cookie = KugouSessionStore.shared.cookie,
           let hash = track.sourceMetadata["hash"] ?? track.sourceMetadata["Hash"], !hash.isEmpty {
            let albumID = track.sourceMetadata["albumId"]
            let albumAudioID = track.sourceMetadata["albumAudioId"]
                ?? track.sourceMetadata["albumAudioID"]
                ?? track.sourceMetadata["mixsongid"]
            let results = await withTaskGroup(of: String?.self) { group in
                for requested in ["jymaster", "atmos", "dolby", "flac24bit", "flac", "320k", "128k"] {
                    group.addTask {
                        guard let resolved = await Self.withQualityProbeTimeout(operation: {
                            try? await KugouAPI.shared.musicURL(
                                hash: hash,
                                quality: requested,
                                cookie: cookie,
                                albumID: albumID,
                                albumAudioID: albumAudioID
                            )
                        }),
                        ["http", "https"].contains(resolved.url.scheme?.lowercased()) else {
                            return nil
                        }
                        return AudioQuality(lxType: resolved.quality)?.lxType
                    }
                }
                var values: [String] = []
                for await value in group {
                    if let value { values.append(value) }
                }
                return values
            }
            for result in results {
                if let quality = AudioQuality(lxType: result) {
                    append(quality)
                }
            }
        }

        return available
    }

    private func qualityCandidates(startingAt quality: AudioQuality) -> [AudioQuality] {
        guard let index = AudioQuality.allCases.firstIndex(of: quality) else {
            return AudioQuality.allCases
        }
        return Array(AudioQuality.allCases[index...])
    }

    private func qqQualityToken(for quality: AudioQuality) -> String {
        switch quality {
        case .master: return "jymaster"
        case .hires: return "flac24bit"
        case .atmos: return "atmos"
        case .surround: return "surround"
        case .dolby: return "dolby"
        case .lossless: return "flac"
        case .exhigh, .higher: return "320k"
        case .standard: return "128k"
        }
    }

    private func validAudioURL(_ rawURL: String) -> URL? {
        guard let url = URL(string: rawURL.replacingOccurrences(of: "http://", with: "https://")),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return nil
        }
        return url
    }
#endif

    /// Resolves the asset's audio track, giving up after `timeout` so a slow or
    /// uncooperative source delays playback no longer than it would today.
    private func loadAudioTrack(from asset: AVURLAsset, timeout: TimeInterval) async -> AVAssetTrack? {
        await withTaskGroup(of: AVAssetTrack?.self) { group in
            group.addTask {
                try? await asset.loadTracks(withMediaType: .audio).first
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    /// Returns the quality of the bytes that AVFoundation is actually about
    /// to play.  Provider `type` fields are useful fallbacks, but they are
    /// frequently copied from a capability list; the track's estimated data
    /// rate is the safer source for the label shown beside the scrubber.
    private func verifiedServedQuality(
        providerQuality: String?,
        audioTrack: AVAssetTrack?
    ) -> String? {
        let normalizedProvider = providerQuality?.lowercased()
            .replacingOccurrences(of: " ", with: "")
        let requiresTechnicalVerification = [
            "master", "jymaster", "master_quality", "master-quality",
            "atmos", "immersive", "dolby", "dolby-atmos", "dolbyatmos",
            "surround", "spatial", "spatial-audio",
            "flac24bit", "flac24", "hires", "highres",
        ].contains(normalizedProvider ?? "")

        // A semantic tier such as Atmos or Master is not safe to display
        // until the actual audio track has been inspected.  If a source does
        // not expose track metadata, show "检测中" rather than repeating a
        // capability label that may not belong to this URL.
        guard let audioTrack else {
            return requiresTechnicalVerification ? nil : providerQuality
        }
        let rate = audioTrack.estimatedDataRate
        guard rate.isFinite, rate > 0 else {
            return requiresTechnicalVerification ? nil : providerQuality
        }

        // CD-quality FLAC is commonly around 1.4 Mbps. Do not call that
        // Hi-Res merely because it is lossless; use a higher conservative
        // threshold so an account/source cannot advertise Hi-Res for a plain
        // lossless URL. A source must provide a genuinely larger stream.
        switch Int(rate.rounded()) {
        case 1_800_000...:
            return "flac24bit"
        case 600_000..<1_800_000:
            return "flac"
        case 300_000..<600_000:
            return "320k"
        default:
            return "128k"
        }
    }

    /// What the decoder is actually going to get: codec, sample rate, bit depth, channels, data rate.
    private struct StreamFacts {
        let format: AudioFormatID
        let sampleRate: Double
        let channels: Int
        let bits: Int
        let bitrate: Double
    }

    private static func streamFacts(of track: AVAssetTrack) async -> StreamFacts? {
        guard let descriptions = try? await track.load(.formatDescriptions),
              let description = descriptions.first,
              let basic = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
              basic.mSampleRate > 0 else { return nil }
        let rate = (try? await track.load(.estimatedDataRate)) ?? 0
        return StreamFacts(format: basic.mFormatID, sampleRate: basic.mSampleRate,
                           channels: Int(basic.mChannelsPerFrame), bits: Int(basic.mBitsPerChannel),
                           bitrate: Double(rate))
    }

    private static func spectrumTapIsSafe(for track: AVAssetTrack) async -> Bool {
        guard let facts = await streamFacts(of: track) else { return false }
        let lossless = facts.format == kAudioFormatFLAC || facts.format == kAudioFormatAppleLossless
        return !lossless && facts.channels <= 2 && facts.sampleRate <= 48_000
    }

    /// 无损 / 高解析 / 多声道音质无法稳定挂音频 tap，人声分离时降到 320k。
    private static func qualityNeedsTapDowngrade(_ quality: AudioQuality) -> Bool {
        switch quality {
        case .master, .atmos, .dolby, .surround, .hires, .lossless: return true
        case .exhigh, .higher, .standard: return false
        }
    }

    /// Quality label derived from the stream's real properties (nil when the track cannot be read).
    /// A claimed tier is kept only if the measured stream satisfies it.
    private static func measuredQuality(claimed: String?, track: AVAssetTrack?) async -> String? {
        guard let track, let facts = await streamFacts(of: track) else { return nil }
        let lossless = facts.format == kAudioFormatFLAC || facts.format == kAudioFormatAppleLossless
        let dolby = facts.format == kAudioFormatEnhancedAC3 || facts.format == kAudioFormatAC3
        let hiRes = lossless && (facts.sampleRate >= 88_200 || facts.bits >= 24 || facts.bitrate >= 1_800_000)
        let claim = (claimed ?? "").lowercased().replacingOccurrences(of: " ", with: "")
        switch claim {
        case "master", "jymaster", "master_quality", "master-quality":
            if lossless, facts.sampleRate >= 176_400 { return "jymaster" }
        case "atmos", "immersive", "spatial", "spatial-audio", "jyeffect":
            // A Hi-Res stereo file is just Hi-Res: Spatial needs more than two channels.
            if facts.channels >= 3 { return "atmos" }
        case "dolby", "dolby-atmos", "dolbyatmos":
            if dolby { return "dolby" }
        case "surround", "sky":
            if facts.channels >= 6 { return "surround" }
        default:
            break
        }
        if dolby { return "dolby" }
        if facts.channels >= 6 { return "surround" }
        if lossless { return hiRes ? "flac24bit" : "flac" }
        return facts.bitrate >= 224_000 ? "320k" : "128k"
    }

    /// Lyrics of the same song from the platform that actually served the audio (its cut can differ in length).
    private func realignLyrics(for track: Track, servedPlatform: String, generation: Int) async {
#if os(iOS)
        // A concrete lyrics source is the user's explicit choice for this
        // track; aligning to the served platform must not override it.
        guard lyricsSource == .automatic,
              let matched = await LXCatalogService.matchingTrack(track, on: servedPlatform),
              let native = try? await LXCatalogService.nativeLyrics(for: matched) else { return }
        var parsed = LyricsParser.parseLX(lyric: native.lyric, tlyric: native.tlyric,
                                           rlyric: native.rlyric, lxlyric: native.lxlyric,
                                           track: matched)
        guard !parsed.isEmpty, !Task.isCancelled, generation == resolveGeneration,
              currentTrack?.id == track.id, currentTrack?.source == track.source,
              currentTrack?.sourceMetadata == track.sourceMetadata else { return }
        if let existing = lyrics, existing.hasVerbatimTimings, !parsed.hasVerbatimTimings {
            guard let aligned = LyricsParser.alignVerbatim(existing, to: parsed) else { return }
            parsed = aligned
        }
        // Realignment is guarded by generation + track identity rather than
        // one load attempt's requestID: it must supersede a retrying
        // loadLyrics for the same track, and realignedLyricsGeneration then
        // blocks later non-realignment publishes.
        publishLyrics(parsed, for: track, generation: generation, isRealignment: true)
        DiagnosticLogStore.shared.append(level: .info, category: "歌词", message: "\(track.name)：歌词改用 \(servedPlatform) 平台的版本",
                                         detail: "音频取自 \(servedPlatform)，与歌曲自身平台的版本时长不同，歌词按实际播放的版本对齐。")
#endif
    }

    private static func tierFromURL(_ url: URL) -> String? {
        let guess = QQMusicAPI.quality(forFilename: url.lastPathComponent)
        if guess != "unknown", guess != "192k" { return guess }
        return url.pathExtension.lowercased() == "flac" ? "flac" : nil
    }

    /// Manual lyrics-source selection: the choice is remembered for this
    /// track first, then loaded. Playback and stream resolution are
    /// untouched — only the lyric supply changes.
    func selectLyricsSource(_ source: LyricsSource) {
        guard let track = currentTrack else { return }
        lyricsTask?.cancel()
        translationTask?.cancel()
        source.save(for: track.playbackKey)
        let generation = resolveGeneration
        lyricsTask = Task { [weak self] in
            guard let self else { return }
            await self.loadLyricsFromSource(source, for: track, generation: generation, userInitiated: true)
            self.scheduleLyricsResync()
        }
    }

    /// Loads lyrics from one source (or the automatic race) through
    /// AlternativeLyricsAPI. With lyrics already on screen the checkmark
    /// stays on the old source until the new one delivers; a failure keeps
    /// the displayed lyrics, rolls the remembered choice back, and says so.
    private func loadLyricsFromSource(_ source: LyricsSource, for track: Track,
                                      generation: Int, userInitiated: Bool) async {
        guard generation == resolveGeneration,
              currentTrack?.playbackKey == track.playbackKey else { return }
        let requestID = UUID()
        lyricsRequestID = requestID
        if lyrics == nil { lyricsSource = source }
        lyricsSourceLoading = true
        defer { if lyricsRequestID == requestID { lyricsSourceLoading = false } }
        do {
            let selection = try await AlternativeLyricsAPI.resolve(track: track, source: source, onUpdate: { [weak self] interim in
                await MainActor.run {
                    guard let self, self.lyricsRequestID == requestID,
                          self.resolveGeneration == generation,
                          self.currentTrack?.playbackKey == track.playbackKey else { return }
                    self.publishLyrics(LyricsParser.parse(interim.response, track: track),
                                       for: track, generation: generation, requestID: requestID, force: true)
                    self.lyricsSource = source
                    self.resolvedLyricsSource = interim.source
                }
            })
            guard !Task.isCancelled, lyricsRequestID == requestID,
                  generation == resolveGeneration,
                  currentTrack?.playbackKey == track.playbackKey else { return }
            publishLyrics(LyricsParser.parse(selection.response, track: track),
                          for: track, generation: generation, requestID: requestID, force: true)
            lyricsSource = source
            resolvedLyricsSource = selection.source
        } catch {
            guard !Task.isCancelled, lyricsRequestID == requestID,
                  generation == resolveGeneration,
                  currentTrack?.playbackKey == track.playbackKey else { return }
            // Keep the displayed lyrics and their selection if a replacement fails.
            if lyrics != nil { lyricsSource.save(for: track.playbackKey) }
            if let message = source.failureToast(for: error, userInitiated: userInitiated,
                                                 keptLyrics: !(lyrics?.isEmpty ?? true)) {
                ToastCenter.shared.show(message)
            }
            if lyrics == nil {
                // Nothing was on screen: settle into the empty state instead
                // of leaving the lyric panel loading forever.
                publishLyrics(ParsedLyrics(), for: track, generation: generation,
                              requestID: requestID, force: true)
            }
        }
    }

    private func loadLyrics(for track: Track, generation: Int) async {
        guard generation == resolveGeneration else { return }
        // A remembered concrete source loads through AlternativeLyricsAPI;
        // automatic (or no memory) keeps the sequential waterfall below,
        // so the default behavior is unchanged.
        let savedSource = LyricsSource.saved(for: track.playbackKey)
        if savedSource != .automatic {
            await loadLyricsFromSource(savedSource, for: track, generation: generation, userInitiated: false)
            return
        }
        let requestID = UUID()
        lyricsRequestID = requestID
#if os(iOS)
        guard !Task.isCancelled, generation == resolveGeneration, requestID == lyricsRequestID else { return }
        let sourceKey = (track.source ?? track.sourceMetadata["source"] ?? "").lowercased()
        // Keep a usable line-timed result, but continue searching for a real
        // word-timed payload.  The latter is what AMLL needs; a line-only LRC
        // must never be split into invented per-character timings.
        var lineTimedFallback: ParsedLyrics?

        // Bilibili videos: use the video's own subtitle track as lyrics.
        if sourceKey == "bili" {
            let cookie = BilibiliSessionStore.shared.cookie
            let bvid = track.sourceMetadata["bvid"] ?? track.sourceMetadata["songmid"] ?? ""
            if let video = try? await BilibiliAPI.shared.videoDetail(bvid: bvid, cookie: cookie),
               let cid = video.cid {
                // The detail call already carries the subtitle list; ask the player API as well
                // (it is the one that lists AI subtitles) and merge, Chinese first.
                var tracks = video.subtitles
                if let extra = try? await BilibiliAPI.shared.subtitleTracks(bvid: video.bvid, aid: video.aid, cid: cid, cookie: cookie) {
                    for item in extra where !tracks.contains(where: { $0.language == item.language && $0.isAIGenerated == item.isAIGenerated && $0.isTranslated == item.isTranslated }) { tracks.append(item) }
                }
                let ranked = tracks.sorted { lhs, rhs in
                    func score(_ s: BilibiliAPI.Subtitle) -> Int {
                        (s.language.lowercased().contains("zh") ? 0 : 4) + (s.isAIGenerated ? 1 : 0) + (s.isTranslated ? 2 : 0)
                    }
                    return score(lhs) < score(rhs)
                }
                if ranked.isEmpty {
                    DiagnosticLogStore.shared.append(level: .info, category: "哔哩哔哩播放", message: "听视频：该视频没有字幕",
                                                     detail: video.bvid + (cookie == nil ? "（未登录，AI 字幕需要登录账号）" : ""))
                }
                for chosen in ranked {
                    guard let cues = try? await BilibiliAPI.shared.subtitleCues(for: chosen, cookie: cookie), !cues.isEmpty else { continue }
                    guard !Task.isCancelled, generation == resolveGeneration, requestID == lyricsRequestID else { return }
                    let parsed = LyricsSupplyAdapter.parsedLyrics(
                        fromCues: cues.map { (start: $0.start, text: $0.text) })
                    guard !parsed.isEmpty else { continue }
                    publishLyrics(parsed, for: track, generation: generation, requestID: requestID)
                    return
                }
            } else {
                DiagnosticLogStore.shared.append(level: .warning, category: "哔哩哔哩播放", message: "听视频：读取视频详情失败，无法获取字幕", detail: bvid)
            }
        }

        // Word-by-word lyrics come from QQ Music first (QRC), whatever platform the song is from.
        if SettingsManager.shared.verbatimLyrics {
            var qqID: String? = sourceKey == "tx" || sourceKey == "qq" ? track.sourceMetadata["id"] : nil
            if qqID == nil, let matched = await LXCatalogService.matchingTrack(track, on: "tx") {
                qqID = matched.sourceMetadata["id"]
            }
            guard !Task.isCancelled, generation == resolveGeneration, requestID == lyricsRequestID else { return }
            if let qqID, !qqID.isEmpty,
               let response = await QQQRCLyrics.lyricResponse(musicID: qqID) {
                guard !Task.isCancelled, generation == resolveGeneration, requestID == lyricsRequestID else { return }
                var parsed = LyricsParser.parse(response, track: track)
                if !parsed.isEmpty, !["tx", "qq"].contains(sourceKey) {
                    // Catalogue matches can have a different intro. Align only
                    // when repeated text anchors establish a stable shift.
                    if let native = try? await LXCatalogService.nativeLyrics(for: track) {
                        let reference = LyricsParser.parseLX(lyric: native.lyric, track: track)
                        parsed = LyricsParser.alignVerbatim(parsed, to: reference) ?? ParsedLyrics()
                    } else {
                        parsed = ParsedLyrics()
                    }
                }
                if !parsed.isEmpty {
                    publishLyrics(parsed, for: track, generation: generation, requestID: requestID)
                    return
                }
            }
        }

        if ["wy", "netease", "163"].contains(sourceKey),
           let response = try? await NeteaseAPI.lyric(id: track.id) {
            guard !Task.isCancelled, generation == resolveGeneration, requestID == lyricsRequestID else { return }
            let parsed = LyricsParser.parse(response, track: track)
            if !parsed.isEmpty {
                if parsed.hasVerbatimTimings {
                    publishLyrics(parsed, for: track, generation: generation, requestID: requestID)
                    return
                }
                lineTimedFallback = parsed
            }
        }

        // Prefer the selected LX source's own lyric action. It may expose
        // yrc/lxlyric word timings that the catalogue adapters do not have.
        if !sourceKey.isEmpty,
           LXSourceStore.shared.selectedSource != nil,
           let lx = try? await LXUserAPIService.shared.resolveLyrics(for: track) {
            guard !Task.isCancelled, generation == resolveGeneration, requestID == lyricsRequestID else { return }
            let parsed = LyricsParser.parseLX(lyric: lx.lyric, tlyric: lx.tlyric,
                                               rlyric: lx.rlyric, lxlyric: lx.lxlyric,
                                               yrc: lx.yrc, track: track)
            if !parsed.isEmpty {
                if parsed.hasVerbatimTimings {
                    publishLyrics(parsed, for: track, generation: generation, requestID: requestID)
                    return
                }
                lineTimedFallback = lineTimedFallback ?? parsed
            }
        }

        // Catalogue lyrics are metadata only. Playback is still resolved by
        // the selected LX User API source in resolveAndLoad(_:generation:requestedQuality:).
        if !sourceKey.isEmpty,
           let native = try? await LXCatalogService.nativeLyrics(for: track) {
            guard !Task.isCancelled, generation == resolveGeneration, requestID == lyricsRequestID else { return }
            let parsed = LyricsParser.parseLX(lyric: native.lyric, tlyric: native.tlyric,
                                               rlyric: native.rlyric, lxlyric: native.lxlyric,
                                               track: track)
            if !parsed.isEmpty {
                if parsed.hasVerbatimTimings {
                    publishLyrics(parsed, for: track, generation: generation, requestID: requestID)
                    return
                }
                lineTimedFallback = lineTimedFallback ?? parsed
            }
        }

        // If this platform has no lyric endpoint or no result, search every
        // supported catalogue platform by metadata. IDs are never reused
        // across platforms, so a matched track is required before fetching.
        let platformReference = lineTimedFallback
        let fallbackPlatforms = ["tx", "wy", "kw", "kg", "mg"]
        for platform in fallbackPlatforms where platform != sourceKey {
            guard !Task.isCancelled, generation == resolveGeneration, requestID == lyricsRequestID else { return }
            guard let matched = await LXCatalogService.matchingTrack(track, on: platform),
                  let native = try? await LXCatalogService.nativeLyrics(for: matched) else {
                continue
            }
            let parsed = LyricsParser.parseLX(lyric: native.lyric,
                                               tlyric: native.tlyric,
                                               rlyric: native.rlyric,
                                               lxlyric: native.lxlyric,
                                               track: matched)
            if !parsed.isEmpty {
                guard !Task.isCancelled, generation == resolveGeneration, requestID == lyricsRequestID else { return }
                if parsed.hasVerbatimTimings {
                    guard let platformReference,
                          let aligned = LyricsParser.alignVerbatim(parsed, to: platformReference) else { continue }
                    publishLyrics(aligned, for: track, generation: generation, requestID: requestID)
                    return
                }
                lineTimedFallback = lineTimedFallback ?? parsed
            }
        }

        // LX catalogue IDs are platform-specific. If the selected source has
        // no lyric implementation, use a public NetEase catalogue match only
        // for lyric metadata; audio still comes exclusively from LX.
        if !sourceKey.isEmpty {
            if let candidate = try? await NeteaseAPI.matchingSong(for: track),
               let response = try? await NeteaseAPI.lyric(id: candidate.id) {
                // NetEase YRC is the preferred cross-platform fallback for
                // real word timing.  AMLL renders it; it is not safe to
                // fabricate timings when only line-level LRC exists.
                let parsed = LyricsParser.parse(response, track: candidate, includeVerbatim: true)
                if !parsed.isEmpty {
                    guard !Task.isCancelled, generation == resolveGeneration, requestID == lyricsRequestID else { return }
                    if parsed.hasVerbatimTimings {
                        if let platformReference,
                           let aligned = LyricsParser.alignVerbatim(parsed, to: platformReference) {
                            publishLyrics(aligned, for: track, generation: generation, requestID: requestID)
                            return
                        }
                    } else {
                        lineTimedFallback = lineTimedFallback ?? parsed
                    }
                }
            }
        }

        // Do not leave the lyric panel in a permanent loading state when no
        // provider has lyrics for this track.
        guard generation == resolveGeneration, requestID == lyricsRequestID else { return }
        if let lineTimedFallback {
            publishLyrics(lineTimedFallback, for: track, generation: generation, requestID: requestID)
            return
        }
        publishLyrics(ParsedLyrics(), for: track, generation: generation, requestID: requestID)
        return
#else
        // macOS: the LX catalogue adapters are iOS-only in this target, so
        // lyrics come from NetEase directly for NetEase tracks and from a
        // NetEase metadata match otherwise. LX platform IDs are never sent
        // to NetEase directly.
        if track.source == nil {
            if let response = try? await NeteaseAPI.lyric(id: track.id) {
                guard !Task.isCancelled, generation == resolveGeneration, requestID == lyricsRequestID else { return }
                let parsed = LyricsParser.parse(response, track: track)
                if !parsed.isEmpty {
                    publishLyrics(parsed, for: track, generation: generation, requestID: requestID)
                    return
                }
            }
        } else if let candidate = try? await NeteaseAPI.matchingSong(for: track),
                  let response = try? await NeteaseAPI.lyric(id: candidate.id) {
            guard !Task.isCancelled, generation == resolveGeneration, requestID == lyricsRequestID else { return }
            let parsed = LyricsParser.parse(response, track: candidate)
            if !parsed.isEmpty {
                publishLyrics(parsed, for: track, generation: generation, requestID: requestID)
                return
            }
        }
#endif

        guard generation == resolveGeneration, requestID == lyricsRequestID else { return }
        // A completed lookup should render an empty state instead of leaving
        // the lyric panel in an infinite loading spinner.
        publishLyrics(ParsedLyrics(), for: track, generation: generation, requestID: requestID)
    }

    // MARK: - Scrobble

#if os(iOS)
    private func neteaseTrackID(for track: Track) async -> Int? {
        if (track.source ?? track.sourceMetadata["source"] ?? "wy") == "wy" {
            return track.id
        }
        let matched = try? await NeteaseAPI.matchingSong(
            for: track, limit: 12, requireDuration: false
        )
        return matched?.id
    }

    /// Reject obvious provider audition files before they become the active
    /// player item. A normal song's catalogue duration is available locally;
    /// a finite 30-second asset for a multi-minute track is never a valid
    /// high-quality fallback.
    private func isLikelyPreviewURL(_ url: URL, expectedDuration: TimeInterval) async -> Bool {
        guard expectedDuration >= 60 else { return false }
        let asset = AVURLAsset(url: url)
        let loadedDuration: TimeInterval? = await withTaskGroup(of: TimeInterval?.self) { group in
            group.addTask {
                guard let value = try? await asset.load(.duration) else { return nil }
                let seconds = value.seconds
                return seconds.isFinite && seconds > 0 ? seconds : nil
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(4))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        guard let loadedDuration else { return false }
        return loadedDuration <= 35 || loadedDuration < expectedDuration * 0.6
    }

#endif

    private func settlePausedListeningSession() {
        guard !isPlaying, currentTrack != nil, !scrobbled else { return }
        scrobbleIfNeeded(completed: true)
        resetListeningSession()
    }

    private func resetListeningSession() {
        scrobbled = false
        startScrobbled = false
        listeningSeconds = 0
        listeningAnchor = nil
    }

    private func updateListeningTime() {
        let now = ProcessInfo.processInfo.systemUptime
        if let anchor = listeningAnchor {
            listeningSeconds += max(0, now - anchor)
        }
        listeningAnchor = !scrobbled && isPlaying && !seekInFlight
            && engine.timeControlStatus == .playing ? now : nil
    }

    private func beginListeningStart(track: Track) {
        guard !startScrobbled else { return }
        guard AccountStore.shared.isLoggedIn else {
            ListeningSyncStore.shared.markSignedOut()
            return
        }
        startScrobbled = true
        let sourceID = source.sourceID
        let previousFinish = listeningFinishTask
        let previousStart = listeningStartTask
        listeningStartTask = Task { [weak self] in
            await previousFinish?.value
            _ = await previousStart?.value
#if os(iOS)
            guard let trackID = await self?.neteaseTrackID(for: track) else { return nil }
#else
            let trackID = track.id
#endif
            // A transport failure may follow a successful server write; do not retry.
            _ = await NeteaseAPI.scrobbleStart(trackID: trackID, sourceID: sourceID)
            return trackID
        }
    }

    private func syncListeningFinish(sourceID: Int, seconds: Int) {
        guard startScrobbled, let startTask = listeningStartTask else { return }
#if os(iOS)
        let backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "ListeningFinish", expirationHandler: nil)
#endif
        listeningFinishTask = Task {
#if os(iOS)
            defer {
                if backgroundTask != .invalid {
                    UIApplication.shared.endBackgroundTask(backgroundTask)
                }
            }
#endif
            guard let trackID = await startTask.value else {
                ListeningSyncStore.shared.recordFailure()
                return
            }
            guard AccountStore.shared.isLoggedIn else {
                ListeningSyncStore.shared.markSignedOut()
                return
            }
            if await NeteaseAPI.scrobbleFinish(trackID: trackID, sourceID: sourceID, seconds: seconds) {
                ListeningSyncStore.shared.record(seconds: seconds)
                if let uid = AccountStore.shared.profile?.userId {
                    await ListeningSyncStore.shared.refreshRemoteRecords(uid: uid)
                }
            } else {
                ListeningSyncStore.shared.recordFailure()
                ToastCenter.shared.show("网易云听歌时长上报未确认，本次不自动重试")
            }
        }
    }

    private func scrobbleIfNeeded(completed: Bool) {
        updateListeningTime()
        guard let track = currentTrack, !scrobbled else { return }
        let played = Int(listeningSeconds)
        let total = Int(duration.rounded())
        // 保留短时间切歌的本地上报门槛。
        if !completed {
            let threshold = total > 0 ? min(30, Int(Double(total) * 0.3)) : 30
            guard played >= max(5, threshold) else { return }
        }
        // 实际收听累计仍以当前媒体长度为上限，避免重复定位造成超长上报。
        let mediaSeconds = engine.currentItem?.duration.seconds ?? 0
        let cap = mediaSeconds.isFinite && mediaSeconds > 1 ? mediaSeconds : duration
        let reported: Int
        if cap > 0 {
            let ceiling = Int(cap.rounded())
            reported = min(played, ceiling)
        } else {
            reported = played
        }
        guard reported > 0, reported < 3 * 3600 else { return }
        // 把「曲库时长 / 实际音频时长 / 上报秒数」写进日志：用户反馈
        // 「时长没加」时，可以直接看出是媒体只有 30 秒还是上报被拒。
        DiagnosticLogStore.shared.append(
            level: .info, category: "网易云时长",
            message: "准备上报《\(track.name)》\(reported) 秒",
            detail: [
                "已播放：\(played) 秒",
                "曲库时长：\(total) 秒",
                String(format: "实际音频：%.1f 秒", mediaSeconds),
                "是否播完：\(completed ? "是" : "否")",
                "歌曲平台：\(track.source ?? "wy")",
            ].joined(separator: "\n")
        )
        scrobbled = true
        let sourceID = source.sourceID
        listeningAnchor = nil
        syncListeningFinish(sourceID: sourceID, seconds: reported)
    }

    // MARK: - Shuffle helpers

    private func reshuffle(keeping first: Track) {
        var rest = queue.filter { $0.playbackKey != first.playbackKey }
        rest.shuffle()
        shuffledQueue = [first] + rest
    }

    // MARK: - Persistence

    private static let recentContextsLimit = 6
    private static let recentTracksLimit = 100

    private func recordRecent(_ context: PlayContext) {
        recentContexts.removeAll { $0 == context }
        recentContexts.insert(context, at: 0)
        if recentContexts.count > Self.recentContextsLimit {
            recentContexts.removeLast(recentContexts.count - Self.recentContextsLimit)
        }
    }

    private func recordRecentTrack(_ track: Track) {
        recentTracks.removeAll { $0.playbackKey == track.playbackKey }
        recentTracks.insert(track, at: 0)
        if recentTracks.count > Self.recentTracksLimit {
            recentTracks.removeLast(recentTracks.count - Self.recentTracksLimit)
        }
    }

    /// Reloads a place from the recents list and starts playing it again.
    func play(context: PlayContext) {
        // Personal FM is a stream, not a fixed list — restart it in place.
        guard context.kind != .fm else { return startFM() }
        Task {
            do {
                guard let resolved = try await resolve(context) else { return }
                play(tracks: resolved.tracks, source: resolved.source, context: context)
            } catch {
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

    // CarPlay uses the same context resolver as the in-app queue. Keeping this
    // internal avoids a second playback pipeline while leaving the method out
    // of the public package API.
    func resolve(_ context: PlayContext) async throws -> (tracks: [Track], source: PlaySource)? {
        switch context.kind {
        case .fm:
            return nil
        case .album:
            return (try await NeteaseAPI.album(id: context.id).songs, .album(context.id))
        case .artist:
            return (try await NeteaseAPI.artist(id: context.id).hotSongs, .artist(context.id))
        case .daily:
            let tracks = try await NeteaseAPI.dailyRecommendSongs()
                .map { $0.normalizedForLXPlayback() }
            return (tracks, .daily)
        case .cloud:
            let songs = try await NeteaseAPI.cloudSongs().data?.compactMap(\.simpleSong) ?? []
            return (songs, .cloud)
        case .recents:
            return (recentTracks, .none)
        case .heartbeat:
            // Regenerated from a fresh seed, the same way the Home card does it.
            guard let liked = AccountStore.shared.likedSongsPlaylist,
                  let seed = AccountStore.shared.likedTrackIDs.randomElement() else { return nil }
            let tracks = try await NeteaseAPI.intelligenceList(songID: seed, playlistID: liked.id)
            return (tracks, .playlist(liked.id))
        case .playlist:
            let response = try await NeteaseAPI.playlistDetail(id: context.id)
            var tracks = response.playlist.tracks
            // MeloX playlist completion already fills every resolvable
            // track in trackIds order. Fetch only ids still missing
            // (entries the detail payload could not resolve) and merge
            // them back in trackIds order.
            let have = Set(tracks.map(\.id))
            let missing = response.playlist.trackIds.map(\.id).filter { !have.contains($0) }
            if !missing.isEmpty,
               let more = try? await NeteaseAPI.songDetails(ids: missing) {
                var byID = Dictionary(
                    tracks.map { ($0.id, $0) },
                    uniquingKeysWith: { first, _ in first }
                )
                for song in more.songs { byID[song.id] = song }
                tracks = response.playlist.trackIds.map(\.id).compactMap { byID[$0] }
            }
            return (tracks, .playlist(context.id))
        }
    }

    private struct PersistedState: Codable {
        var queue: [Track]
        var currentID: Int?
        var currentKey: String?
        var repeatMode: String
        var shuffle: Bool
        /// Optional so state files written before recents existed still decode.
        var recentContexts: [PlayContext]?
        var recentTracks: [Track]?
        var currentTime: TimeInterval?
    }

    private func persistState() {
        let state = PersistedState(
            queue: Array(queue.prefix(1000)),
            currentID: currentTrack?.id,
            currentKey: currentTrack?.playbackKey,
            repeatMode: repeatMode.rawValue,
            shuffle: shuffleEnabled,
            recentContexts: recentContexts,
            recentTracks: recentTracks,
            currentTime: progress
        )
        guard let data = try? JSONEncoder().encode(state) else { return }
        let url = Self.stateFileURL
        Task.detached {
            try? data.write(to: url, options: .atomic)
        }
    }

    private func restoreState() {
        guard let data = try? Data(contentsOf: Self.stateFileURL),
              let state = try? JSONDecoder().decode(PersistedState.self, from: data)
        else { return }
        // Recents outlive the queue: restore them before bailing out on an
        // empty queue, or the next played track persists an empty list over
        // them and the Dock menu loses its history for good.
        recentContexts = Array((state.recentContexts ?? []).prefix(Self.recentContextsLimit))
        recentTracks = Array((state.recentTracks ?? []).prefix(Self.recentTracksLimit))
        guard !state.queue.isEmpty else { return }
        queue = state.queue
        // Upgrading from a build that had no on-device recents: seed the list
        // from the last persisted queue so the page is not empty.
        if recentTracks.isEmpty {
            var seeded = state.queue
            if let index = state.currentKey.flatMap({ key in
                seeded.firstIndex(where: { $0.playbackKey == key })
            }) ?? state.currentID.flatMap({ id in
                seeded.firstIndex(where: { $0.id == id })
            }) {
                seeded.insert(seeded.remove(at: index), at: 0)
            }
            recentTracks = Array(seeded.prefix(Self.recentTracksLimit))
        }
        shuffleEnabled = state.shuffle
        if shuffleEnabled {
            shuffledQueue = queue.shuffled()
        }
        if let idx = state.currentKey.flatMap({ key in
            activeQueue.firstIndex(where: { $0.playbackKey == key })
        }) ?? state.currentID.flatMap({ id in
            activeQueue.firstIndex(where: { $0.id == id })
        }) {
            currentIndex = idx
            currentTrack = activeQueue[idx]
            duration = activeQueue[idx].duration
            let savedTime = SettingsManager.shared.resumePlaybackPosition
                ? max(0, state.currentTime ?? 0)
                : 0
            // 上次已经听到结尾的进度不再恢复：否则重新打开会停在末尾，
            // 看起来像是「记住了上上次的进度」。
            let resume = (savedTime > 1 && (duration <= 0 || savedTime < duration - 3))
                ? savedTime : 0
            progress = resume
            pendingSeek = resume > 0 ? resume : nil
            NowPlayingManager.shared.updateMetadata(for: activeQueue[idx], duration: duration)
            Task {
                await loadLyrics(for: activeQueue[idx], generation: resolveGeneration)
            }
        }
    }

    private static var stateFileURL: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Kumone", isDirectory: true)
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        return support.appendingPathComponent("player-state.json")
    }
}

/// 续播时「先定位、后播放」只执行一次：seek 回调和兜底计时器都会尝试放声。
@MainActor
private final class PlaybackStartGate {
    private var started = false

    func take() -> Bool {
        guard !started else { return false }
        started = true
        return true
    }
}
